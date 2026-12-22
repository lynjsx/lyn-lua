-- HTTP Request value object with query, lowercase headers, cookies, JSON body, multipart files, and client IP.
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local UploadedFile = require("lyn.http.uploaded_file")
local Security = require("lyn.http.security")

local M = {}
M.__index = M

-- Body limits (H-06): bodies over the limit are not parsed and the app answers 413.
M.DEFAULT_MAX_BODY = 10 * 1048576 -- 10 MiB (forms, multipart uploads)
M.DEFAULT_MAX_JSON_BODY = 1048576 -- 1 MiB (application/json)
local limits = { max_body_bytes = M.DEFAULT_MAX_BODY, max_json_bytes = M.DEFAULT_MAX_JSON_BODY }

function M.configure_limits(opts)
  opts = opts or {}
  if opts.max_body_bytes ~= nil then limits.max_body_bytes = tonumber(opts.max_body_bytes) or M.DEFAULT_MAX_BODY end
  if opts.max_json_bytes ~= nil then limits.max_json_bytes = tonumber(opts.max_json_bytes) or M.DEFAULT_MAX_JSON_BODY end
end

function M.limits()
  return { max_body_bytes = limits.max_body_bytes, max_json_bytes = limits.max_json_bytes }
end

-- The largest body accepted for a Content-Type.
function M.body_limit_for(content_type)
  local ct = tostring(content_type or ""):lower()
  if ct:find("json", 1, true) then return math.min(limits.max_json_bytes, limits.max_body_bytes) end
  return limits.max_body_bytes
end

-- Trusted reverse proxies: IPs or CIDR ranges. X-Forwarded-For / X-Forwarded-Proto are ignored from anyone else.
function M.trust_proxies(list)
  Security.trust_proxies(list)
end

function M.reset_limits()
  limits = { max_body_bytes = M.DEFAULT_MAX_BODY, max_json_bytes = M.DEFAULT_MAX_JSON_BODY }
end
M.reset = M.reset_limits

function M.path_of(uri)
  local p = tostring(uri or "/"):match("^([^?#]*)") or "/"
  if p == "" then p = "/" end
  if p:sub(1, 1) ~= "/" then p = "/" .. p end
  -- One spelling per path: the router takes "/admin/" for "/admin", so a middleware that
  -- compares req.path must see the same. req.uri keeps what was sent.
  p = str.rtrim_char(p, "/")
  if p == "" then return "/" end
  return p
end

function M.parse_cookies(cookie_hdr)
  local out = {}
  if type(cookie_hdr) ~= "string" or cookie_hdr == "" then return out end
  for pair in cookie_hdr:gmatch("[^;]+") do
    local k, v = pair:match("^%s*([^=%s]+)%s*=(.*)$")
    if k then
      out[k] = str.url_decode(str.trim(v)) -- trim() is linear; "(.-)%s*$" was quadratic in spaces
    end
  end
  return out
end

function M.new(opts)
  opts = opts or {}
  local method = tostring(opts.method or "GET"):upper()
  local uri = tostring(opts.uri or opts.path or "/")
  local path = M.path_of(uri)
  local qs = uri:match("%?([^#]*)")
  local query = opts.query or str.parse_query(qs)

  -- (a header that came twice, as a list or under two spellings, keeps every value)
  local headers = {}
  for k, v in pairs(opts.headers or {}) do
    local name = tostring(k):lower()
    local sep = name == "cookie" and "; " or ", "
    if type(v) == "table" then
      local all = {}
      for i, one in ipairs(v) do all[i] = tostring(one) end
      v = table.concat(all, sep)
    end
    headers[name] = (headers[name] and headers[name] .. sep or "") .. tostring(v)
  end

  local body = tostring(opts.body or "")
  -- Who connected; "" when whoever made the request doesn't say (nobody's address isn't this computer's)
  local raw_peer = tostring(opts.raw_peer or opts.ip or "")
  local ip = Security.client_ip(raw_peer, headers["x-forwarded-for"])

  local cookies = opts.cookies or M.parse_cookies(headers["cookie"])
  local form_fields = opts.form or {}
  local files = opts.files or {}

  local ct = (headers["content-type"] or ""):lower()
  local too_large = #body > M.body_limit_for(ct)
  local body_error = nil
  if too_large then
    body = "" -- never parse (or keep) an over-limit body; App answers 413
  elseif ct:find("multipart/form-data", 1, true) and body ~= "" then
    local ok, pf, pfiles = pcall(UploadedFile.parse_multipart, headers["content-type"], body)
    if ok then
      for k, v in pairs(pf) do form_fields[k] = v end
      for k, v in pairs(pfiles) do files[k] = v end
    else
      -- Only our own messages: a Lua error text carries a file path
      body_error = (type(pf) == "string" and pf:match("^Too many multipart parts.*$")) or "Malformed multipart body"
    end
  elseif ct:find("application/x-www-form-urlencoded", 1, true) and body ~= "" then
    local pf = str.parse_query(body)
    for k, v in pairs(pf) do form_fields[k] = v end
  end

  -- Objects in JSON even when empty ({} rather than [])
  if getmetatable(query) == nil then json.object(query) end
  if getmetatable(form_fields) == nil then json.object(form_fields) end

  return setmetatable({
    is_lyn_request = true,
    method = method,
    uri = uri,
    path = path,
    query = query,
    headers = headers,
    body = body,
    cookies = cookies,
    form = form_fields,
    files = files,
    ip = ip,
    raw_peer = raw_peer,
    connected_from = opts.connected_from and tostring(opts.connected_from) or raw_peer,
    scheme = opts.scheme and tostring(opts.scheme):lower() or nil,
    body_too_large = too_large,
    body_error = body_error,
    route_params = opts.route_params or {},
    _json_parsed = false,
    _json_val = nil,
  }, M)
end

function M:header(name, default)
  local v = self.headers[tostring(name or ""):lower()]
  if v == nil then return default end
  return v
end

function M:cookie(name, default)
  local v = self.cookies[name]
  if v == nil then return default end
  return v
end

function M:bearer_token()
  local auth = self:header("authorization")
  if type(auth) ~= "string" then return nil end
  local tok = auth:match("^[Bb][Ee][Aa][Rr][Ee][Rr]%s+(.+)$")
  return tok and str.trim(tok) or nil
end

-- The body as JSON: a table, or nil when there is no body, it isn't a JSON object or array, or it is invalid.
-- For a JSON request (Content-Type: application/json, or +json) an invalid body never reaches a handler: App
-- answers 400 (see json_error).
function M:json()
  if not self._json_parsed then
    self._json_parsed = true
    if self.body ~= "" then
      local val, err = json.decode(self.body)
      if err then
        self._json_err = tostring(err):gsub("^JSON decode error at byte (%d+): ", "at byte %1: "):gsub("^JSON decode error: ", "")
      elseif type(val) == "table" then
        self._json_val = val
      end
    end
  end
  return self._json_val
end

-- Why the body of a JSON request isn't valid JSON (nil when it is, or the request isn't JSON)
function M:json_error()
  local ct = (self:header("content-type") or ""):lower()
  if not (ct:find("application/json", 1, true) or ct:find("+json", 1, true)) or (self.body or "") == "" then
    return nil
  end
  self:json()
  return self._json_err
end

function M:input(key, default)
  if self.route_params[key] ~= nil then return self.route_params[key] end
  local j = self:json()
  if j and j[key] ~= nil then return j[key] end
  if self.form[key] ~= nil then return self.form[key] end
  if self.query[key] ~= nil then return self.query[key] end
  return default
end

function M:file(name)
  return self.files[name]
end

function M:expects_json()
  local accept = (self:header("accept") or ""):lower()
  local ct = (self:header("content-type") or ""):lower()
  return accept:find("application/json", 1, true) ~= nil
    or ct:find("application/json", 1, true) ~= nil
    or self:header("x-lyn-rpc") == "1"
    or self:header("x-lyn-studio") == "1"
    or self:header("x-lyn-admin") == "1"
end

function M:is_nav()
  return self:header("x-lyn-navigate") == "1"
end

function M:is_sse()
  return (self:header("accept") or ""):lower():find("text/event-stream", 1, true) ~= nil
    or self.query.stream == "1"
end

-- HTTPS when the connection itself is TLS (opts.scheme = "https"), or a trusted proxy says so (H-11/H-12).
function M:is_https()
  if self.scheme == "https" then return true end
  if not Security.is_trusted_proxy(self.raw_peer) then return false end
  local proto = (self:header("x-forwarded-proto") or ""):match("^%s*([^,%s]+)")
  return proto ~= nil and proto:lower() == "https"
end

return M
