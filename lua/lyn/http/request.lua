-- HTTP Request value object with query, lowercase headers, cookies, JSON body, multipart files, and client IP.
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local UploadedFile = require("lyn.http.uploaded_file")

local M = {}
M.__index = M

local trusted_proxies = {}

function M.trust_proxies(list)
  trusted_proxies = {}
  for _, ip in ipairs(list or {}) do
    trusted_proxies[str.trim(ip):lower()] = true
  end
end

function M.path_of(uri)
  local p = tostring(uri or "/"):match("^([^?#]*)") or "/"
  if p == "" then p = "/" end
  if p:sub(1, 1) ~= "/" then p = "/" .. p end
  return p
end

function M.parse_cookies(cookie_hdr)
  local out = {}
  if type(cookie_hdr) ~= "string" or cookie_hdr == "" then return out end
  for pair in cookie_hdr:gmatch("[^;]+") do
    local k, v = pair:match("^%s*([^=%s]+)%s*=%s*(.-)%s*$")
    if k then
      out[k] = str.url_decode(v)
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

  local headers = {}
  for k, v in pairs(opts.headers or {}) do
    headers[tostring(k):lower()] = tostring(v)
  end

  local body = tostring(opts.body or "")
  local raw_peer = tostring(opts.raw_peer or opts.ip or "127.0.0.1")
  local ip = raw_peer
  if trusted_proxies[raw_peer:lower()] and headers["x-forwarded-for"] then
    local first = headers["x-forwarded-for"]:match("^%s*([^,%s]+)")
    if first and first ~= "" then ip = first end
  end

  local cookies = opts.cookies or M.parse_cookies(headers["cookie"])
  local form_fields = opts.form or {}
  local files = opts.files or {}

  local ct = (headers["content-type"] or ""):lower()
  if ct:find("multipart/form-data", 1, true) and body ~= "" then
    local pf, pfiles = UploadedFile.parse_multipart(headers["content-type"], body)
    for k, v in pairs(pf) do form_fields[k] = v end
    for k, v in pairs(pfiles) do files[k] = v end
  elseif ct:find("application/x-www-form-urlencoded", 1, true) and body ~= "" then
    local pf = str.parse_query(body)
    for k, v in pairs(pf) do form_fields[k] = v end
  end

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

function M:json()
  if not self._json_parsed then
    self._json_parsed = true
    if self.body ~= "" then
      local val, err = json.decode(self.body)
      if not err and type(val) == "table" then
        self._json_val = val
      end
    end
  end
  return self._json_val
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

function M:is_https()
  return (self:header("x-forwarded-proto") or ""):lower() == "https"
end

return M
