-- Default security headers middleware matching Lyn\Http\SecurityHeaders.
local str = require("lyn.util.str")

local M = {}
M.__index = M
M.__name = "Lyn.Http.SecurityHeaders"

M.DEFAULTS = {
  ["X-Content-Type-Options"] = "nosniff",
  ["X-Frame-Options"] = "SAMEORIGIN",
  ["Referrer-Policy"] = "strict-origin-when-cross-origin",
  ["Permissions-Policy"] = "geolocation=(), microphone=(), camera=()",
}

function M.new(overrides)
  local headers = str.merge(M.DEFAULTS, overrides)
  return setmetatable({
    is_security_headers = true,
    headers = headers,
  }, M)
end

function M:handle(req, next_fn)
  local res = next_fn(req)
  for k, v in pairs(self.headers) do
    if v ~= "" and not res:header(k) then
      res = res:with_header(k, v)
    end
  end
  if req and req:is_https() and not res:header("Strict-Transport-Security") then
    res = res:with_header("Strict-Transport-Security", "max-age=31536000; includeSubDomains")
  end
  return res
end

return M
