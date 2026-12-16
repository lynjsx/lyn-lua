-- Immutable HTTP Response builder (html, json, text, redirect, sse, file, cookies).
local json = require("lyn.util.json")
local str = require("lyn.util.str")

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
  [415] = "Unsupported Media Type",
  [419] = "Page Expired",
  [422] = "Unprocessable Content",
  [429] = "Too Many Requests",
  [500] = "Internal Server Error",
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
  return type(v) == "table" and v.is_lyn_response == true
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

function M.redirect(location, status, headers)
  local clean = tostring(location or "/"):gsub("[\r\n]", "")
  local h = str.merge({ Location = clean }, headers)
  return M.new(status or 302, h, "")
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

function M:with_cookie(name_or_str, value, opts)
  local list = str.deep_copy(self.cookies)
  local cookie_str
  if value ~= nil then
    opts = opts or {}
    local parts = { tostring(name_or_str) .. "=" .. tostring(value) }
    parts[#parts + 1] = "Path=" .. tostring(opts.path or "/")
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

function M:to_http_bytes(is_head)
  local reason = M.STATUS_TEXT[self.status] or "OK"
  local lines = { string.format("HTTP/1.1 %d %s", self.status, reason) }
  local has_cl = false
  local keys = str.keys(self.headers)
  table.sort(keys)
  for _, k in ipairs(keys) do
    local v = tostring(self.headers[k]):gsub("[\r\n]", "")
    if k:lower() == "content-length" then has_cl = true end
    lines[#lines + 1] = k .. ": " .. v
  end
  for _, c in ipairs(self.cookies or {}) do
    lines[#lines + 1] = "Set-Cookie: " .. tostring(c):gsub("[\r\n]", "")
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
