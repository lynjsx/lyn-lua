-- Stateful HTTP & RPC AppTester with cookie jar and acting_as() user switching.
local Request = require("lyn.http.request")
local TestResponse = require("lyn.testing.test_response")
local Auth = require("lyn.auth.auth")
local Session = require("lyn.auth.session")
local json = require("lyn.util.json")

local M = {}
M.__index = M

function M.new(app)
  return setmetatable({
    app = app,
    cookies = {},
    default_headers = { Host = "localhost:8000" },
  }, M)
end

function M:_cookie_header()
  local parts = {}
  for k, v in pairs(self.cookies) do
    parts[#parts + 1] = k .. "=" .. v
  end
  return table.concat(parts, "; ")
end

function M:_capture_cookies(res)
  for _, raw in ipairs(res.cookies or {}) do
    local name, val = raw:match("^([^=]+)=([^;]*)")
    if name then
      if val == "" or raw:find("Max%-Age=0") then
        self.cookies[name] = nil
      else
        self.cookies[name] = val
      end
    end
  end
end

function M:request(method, uri, opts)
  opts = opts or {}
  local hdrs = {}
  for k, v in pairs(self.default_headers) do hdrs[k] = v end
  for k, v in pairs(opts.headers or {}) do hdrs[k] = v end
  local ch = self:_cookie_header()
  if ch ~= "" and not hdrs.Cookie and not hdrs.cookie then
    hdrs.Cookie = ch
  end
  local req = Request.new({
    method = method,
    uri = uri,
    headers = hdrs,
    body = opts.body or "",
    ip = opts.ip or "127.0.0.1",
    raw_peer = opts.raw_peer or opts.ip or "127.0.0.1",
  })
  local res = self.app:handle(req)
  self:_capture_cookies(res)
  return TestResponse.new(res)
end

function M:get(uri, headers)
  return self:request("GET", uri, { headers = headers })
end

function M:post(uri, body, headers)
  local hdrs = {}
  for k, v in pairs(headers or {}) do hdrs[k] = v end
  local raw = body
  if type(body) == "table" then
    raw = json.encode(body)
    hdrs["Content-Type"] = hdrs["Content-Type"] or "application/json"
  end
  return self:request("POST", uri, { body = raw or "", headers = hdrs })
end

function M:delete(uri, body, headers)
  local hdrs = {}
  for k, v in pairs(headers or {}) do hdrs[k] = v end
  local raw = type(body) == "table" and json.encode(body) or (body or "")
  if type(body) == "table" then hdrs["Content-Type"] = hdrs["Content-Type"] or "application/json" end
  return self:request("DELETE", uri, { body = raw, headers = hdrs })
end

function M:rpc(fn_name, args, headers)
  local hdrs = {
    ["Content-Type"] = "application/json",
    ["X-Lyn-Rpc"] = "1",
    ["Origin"] = "http://localhost:8000",
    ["Sec-Fetch-Site"] = "same-origin",
  }
  for k, v in pairs(headers or {}) do hdrs[k] = v end
  return self:request("POST", self.app.rpc_path or "/_lyn/rpc", {
    headers = hdrs,
    body = json.encode({ fn = fn_name, args = args or {} }),
  })
end

function M:acting_as(user)
  -- Establish a real signed session cookie for this user
  local req = Request.new({ method = "GET", uri = "/", headers = { Host = "localhost:8000" } })
  Session.start_from_request(req)
  Auth.login(user)
  local dummy = require("lyn.http.response").new(200, {}, "")
  dummy = Session.attach_cookie(dummy, req)
  self:_capture_cookies(dummy)
  return self
end

function M:clear_cookies()
  self.cookies = {}
  return self
end

return M
