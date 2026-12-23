-- Immutable HTTP Response builder (html, json, text, redirect, sse, file, cookies).
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local Security = require("lyn.http.security")

local M = {}
M.__index = M

M.STATUS_TEXT = {
  [200] = "OK",
  [201] = "Created",
  [202] = "Accepted",
  [204] = "No Content",
  [301] = "Moved Permanently",
  [302] = "Found",
  [303] = "See Other",
  [304] = "Not Modified",
  [307] = "Temporary Redirect",
  [308] = "Permanent Redirect",
  [400] = "Bad Request",
  [401] = "Unauthorized",
  [403] = "Forbidden",
  [404] = "Not Found",
  [405] = "Method Not Allowed",
  [409] = "Conflict",
  [413] = "Payload Too Large",
  [414] = "URI Too Long",
  [415] = "Unsupported Media Type",
  [419] = "Page Expired",
  [422] = "Unprocessable Content",
  [429] = "Too Many Requests",
  [431] = "Request Header Fields Too Large",
  [500] = "Internal Server Error",
  [501] = "Not Implemented",
  [502] = "Bad Gateway",
  [503] = "Service Unavailable",
  [508] = "Loop Detected",
}

function M.new(status, headers, body, cookies)
  local norm_headers = {}
  for k, v in pairs(headers or {}) do
    norm_headers[k] = tostring(v)
  end
  return setmetatable({
    is_lyn_response = true,
    status = tonumber(status) or 200,
    headers = norm_headers,
    body = tostring(body or ""),
    cookies = cookies or {},
  }, M)
end

function M.is_response(v)
  return type(v) == "table" and getmetatable(v) == M -- not a field: an echoed JSON body could carry it
end

function M.make(body, status, headers)
  return M.new(status or 200, headers or {}, body or "")
end

function M.html(body, status, headers)
  local h = str.merge({ ["Content-Type"] = "text/html; charset=utf-8" }, headers)
  return M.new(status or 200, h, body or "")
end

function M.text(body, status, headers)
  local h = str.merge({ ["Content-Type"] = "text/plain; charset=utf-8" }, headers)
  return M.new(status or 200, h, body or "")
end

function M.json(data, status, headers)
  local h = str.merge({ ["Content-Type"] = "application/json; charset=utf-8" }, headers)
  return M.new(status or 200, h, json.encode(data))
end

-- Redirect on this origin (H-09). The target must be a local path ("/x"): "//host", "/\\host", absolute URLs and
-- control characters fall back to "/", unless the host is listed with Security.allow_redirect_hosts().
-- Use redirect_external() to leave the site on purpose.
function M.redirect(location, status, headers)
  local target = tostring(location or "/")
  if not Security.is_local_redirect(target) and not Security.is_allowed_external_redirect(target) then
    io.stderr:write("[lyn] refused redirect to a non-local URL: " .. str.log_safe(target, 200) .. "\n")
    target = "/"
  end
  local h = str.merge({ Location = target }, headers)
  return M.new(status or 302, h, "")
end

-- Redirect to another site on purpose (OAuth providers, payment pages): absolute http(s) URLs only,
-- without credentials or control characters.
function M.redirect_external(url, status, headers)
  local target = tostring(url or "")
  local scheme, authority = target:match("^([A-Za-z][A-Za-z0-9+%.%-]*)://([^/?#]*)")
  if Security.is_local_redirect(target) then
    return M.new(status or 302, str.merge({ Location = target }, headers), "")
  end
  if not scheme or (scheme:lower() ~= "http" and scheme:lower() ~= "https") or authority == ""
    or authority:find("@", 1, true) or target:find("[%z\1-\31\127\\%s]") then
    error("redirect_external needs an absolute http(s) URL without credentials: " .. target:sub(1, 200), 2)
  end
  return M.new(status or 302, str.merge({ Location = target }, headers), "")
end

function M.sse(body, headers)
  local h = str.merge({
    ["Content-Type"] = "text/event-stream; charset=utf-8",
    ["Cache-Control"] = "no-cache, no-store",
    ["X-Accel-Buffering"] = "no",
  }, headers)
  return M.new(200, h, body or "")
end

function M:header(name)
  local target = tostring(name or ""):lower()
  for k, v in pairs(self.headers) do
    if k:lower() == target then return v end
  end
  return nil
end

function M:with_header(name, value)
  local h = str.merge(self.headers, {})
  -- Remove any existing case-variant
  local target = name:lower()
  for k in pairs(h) do
    if k:lower() == target then h[k] = nil end
  end
  if value ~= nil and value ~= "" then
    h[name] = tostring(value)
  end
  return M.new(self.status, h, self.body, str.deep_copy(self.cookies))
end

function M:with_headers(extra)
  local res = self
  for k, v in pairs(extra or {}) do
    res = res:with_header(k, v)
  end
  return res
end

local SAME_SITE = { lax = true, strict = true, none = true }

function M:with_cookie(name_or_str, value, opts)
  local list = str.deep_copy(self.cookies)
  local cookie_str
  if value ~= nil then
    opts = opts or {}
    -- H-08: the name must be a token and the value cookie-octets, or ";" / "," could add attributes or cookies.
    if not Security.is_token(tostring(name_or_str)) then
      error("Invalid cookie name: " .. tostring(name_or_str), 2)
    end
    if not Security.is_cookie_value(tostring(value)) then
      error("Invalid cookie value for '" .. tostring(name_or_str) .. "' (encode it first)", 2)
    end
    local parts = { tostring(name_or_str) .. "=" .. tostring(value) }
    parts[#parts + 1] = "Path=" .. tostring(opts.path or "/")
    -- path and same_site go into the header as they are: ";" would add attributes (H-38)
    if parts[2]:find("[;%c]") then error("Invalid cookie path", 2) end
    if opts.same_site and not SAME_SITE[tostring(opts.same_site):lower()] then
      error("Invalid cookie same_site (Lax, Strict or None): " .. tostring(opts.same_site), 2)
    end
    if opts.max_age ~= nil and not tonumber(opts.max_age) then error("Invalid cookie max_age", 2) end
    if opts.max_age ~= nil then parts[#parts + 1] = "Max-Age=" .. tostring(opts.max_age) end
    if opts.http_only ~= false then parts[#parts + 1] = "HttpOnly" end
    if opts.secure then parts[#parts + 1] = "Secure" end
    if opts.same_site then parts[#parts + 1] = "SameSite=" .. tostring(opts.same_site) end
    cookie_str = table.concat(parts, "; ")
  else
    cookie_str = tostring(name_or_str)
  end
  list[#list + 1] = cookie_str
  return M.new(self.status, str.merge(self.headers, {}), self.body, list)
end

-- A header's value as it goes out: without CR, LF and NUL (H-08), and a redirect's address in ASCII, every other byte
-- percent-encoded, so that no program on the way reads /č or /į as something else
function M.header_value(name, value)
  value = tostring(value):gsub("[\r\n%z]", "")
  if tostring(name):lower() == "location" then
    value = value:gsub("[\128-\255]", function(c) return ("%%%02X"):format(c:byte()) end)
  end
  return value
end

function M:to_http_bytes(is_head)
  local reason = M.STATUS_TEXT[self.status] or (self.status >= 400 and "Error" or "OK")
  local lines = { string.format("HTTP/1.1 %d %s", self.status, reason) }
  local has_cl = false
  local keys = str.keys(self.headers)
  table.sort(keys)
  for _, k in ipairs(keys) do
    -- (header names must be RFC 7230 tokens)
    local v = M.header_value(k, self.headers[k])
    if Security.is_token(k) then
      if k:lower() == "content-length" then has_cl = true end
      lines[#lines + 1] = k .. ": " .. v
    end
  end
  for _, c in ipairs(self.cookies or {}) do
    lines[#lines + 1] = "Set-Cookie: " .. tostring(c):gsub("[\r\n%z]", "")
  end
  if not has_cl then
    lines[#lines + 1] = "Content-Length: " .. tostring(#self.body)
  end
  lines[#lines + 1] = "Connection: close"
  lines[#lines + 1] = ""
  lines[#lines + 1] = is_head and "" or self.body
  return table.concat(lines, "\r\n")
end

return M
