-- OpenResty / Nginx-Lua & generic Lua web framework adapter (equivalent to Lyn\Laravel in lyn-php).
local Request = require("lyn.http.request")

local Response = require("lyn.http.response")
local ServerRegistry = require("lyn.runtime.server_registry")

local M = {}

-- Lyn keeps the request being handled (session, signed-in user, permissions, page state) in module variables. In
-- OpenResty several requests run at once in one worker and change over whenever one waits (a cosocket, ngx.sleep,
-- a subrequest), so a handler that waits would continue with another visitor's session. One request at a time per
-- worker: the others wait here, and get a 503 after LOCK_TIMEOUT seconds. Workers are independent of each other.
M.LOCK_TIMEOUT = 10
-- A request that ended without giving the lock back (ngx.exit() inside a handler) loses it after this many seconds.
M.LOCK_EXPIRY = 60

local lock_owner = nil
local lock_since = 0

local function lock_now(ngx)
  if ngx.update_time then ngx.update_time() end
  return ngx.now and ngx.now() or os.time()
end

local function acquire(ngx)
  local me = {}
  local start = lock_now(ngx)
  while lock_owner do
    local t = lock_now(ngx)
    if t - lock_since >= M.LOCK_EXPIRY then break end
    if t - start >= M.LOCK_TIMEOUT or not ngx.sleep then return nil end
    ngx.sleep(0.005)
  end
  lock_owner = me
  lock_since = lock_now(ngx)
  return me
end

local function release(me)
  if lock_owner == me then lock_owner = nil end
end

M.MAX_HEADERS = 100

local function send(ngx, method, res)
  ngx.status = res.status
  for k, v in pairs(res.headers or {}) do
    ngx.header[k] = Response.header_value(k, v)
  end
  if res.cookies and #res.cookies > 0 then
    ngx.header["Set-Cookie"] = res.cookies
  end
  if method ~= "HEAD" and ngx.print then
    ngx.print(res.body)
  end
  return res
end

-- nginx gives a header that was sent twice as a list. Only lists may be repeated; a second Host, Origin or
-- Authorization is refused, so this code and whatever is in front never read different values.
local SINGLE_HEADERS = {
  host = true, origin = true, authorization = true, referer = true, ["content-type"] = true, ["content-length"] = true,
  ["sec-fetch-site"] = true, ["x-csrf-token"] = true, ["x-lyn-rpc"] = true, ["x-lyn-hop"] = true,
  ["x-lyn-service-token"] = true,
}

local function read_headers(ngx)
  local raw, err = ngx.req.get_headers(M.MAX_HEADERS)
  if err == "truncated" then return nil, 431, "Too many request headers" end
  local out = {}
  for k, v in pairs(raw or {}) do
    local name = tostring(k):lower()
    if type(v) == "table" then
      if SINGLE_HEADERS[name] then return nil, 400, "Duplicate " .. name .. " header" end
      local vals = {}
      for i = 1, #v do vals[i] = tostring(v[i]) end
      v = table.concat(vals, name == "cookie" and "; " or ", ")
    elseif v == true then
      v = ""
    end
    out[name] = v
  end
  return out
end

-- The body: from memory, or from the temporary file nginx writes one larger than client_body_buffer_size to.
local function read_body(ngx, limit)
  local body = ngx.req.get_body_data and ngx.req.get_body_data()
  if body then return body end
  local path = ngx.req.get_body_file and ngx.req.get_body_file()
  if not path then return "" end
  local f, err = io.open(path, "rb")
  if not f then error("cannot read the request body file: " .. tostring(err)) end
  local data = f:read(limit + 1) -- one byte over the limit is enough for App to answer 413
  f:close()
  return data or ""
end

-- Handle an OpenResty request (`ngx` global passed explicitly or read from _G.ngx).
function M.handle_ngx(app, ngx_obj)
  local ngx = ngx_obj or _G.ngx
  assert(type(ngx) == "table", "OpenResty ngx table is required")
  if ngx.req and ngx.req.read_body then ngx.req.read_body() end

  local method = ngx.req.get_method()
  local uri = ngx.var and ngx.var.request_uri or "/"
  local headers, status, msg = read_headers(ngx)
  if not headers then return send(ngx, method, Response.json({ ok = false, error = msg }, status)) end
  local body = read_body(ngx, Request.body_limit_for(headers["content-type"]))
  local remote = ngx.var and ngx.var.remote_addr or "" -- (nobody's address isn't this computer's)

  local req = Request.new({
    method = method,
    uri = uri,
    headers = headers,
    body = body,
    raw_peer = remote,
    -- With set_real_ip_from, remote_addr comes from a header: this is who really connected
    connected_from = ngx.var and ngx.var.realip_remote_addr or nil,
    scheme = ngx.var and ngx.var.scheme or nil,
  })
  local lock = acquire(ngx)
  if not lock then
    return send(ngx, method, Response.json({ ok = false, error = "Server busy" }, 503, { ["Retry-After"] = "1" }))
  end
  local ok, res = pcall(app.handle, app, req)
  release(lock)
  if not ok then
    ServerRegistry.report(res, "request handling")
    res = Response.json({ ok = false, error = "Internal Server Error" }, 500)
  end
  return send(ngx, method, res)
end

-- Render a single Lyn component island inside any external Lua template engine (e.g. Lapis / Sailor / Lustache)
function M.island(app, component_fqn, props)
  app.project:refresh()
  local ComponentRegistry = require("lyn.runtime.component_registry")
  return tostring(ComponentRegistry.render(component_fqn, props or {}))
end

return M
