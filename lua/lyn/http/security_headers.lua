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
  ["Cross-Origin-Opener-Policy"] = "same-origin",
}

M.HSTS_VALUE = "max-age=31536000; includeSubDomains"

-- overrides: header map (a value of "" removes a default). opts.hsts: true, or a header value, to send
-- Strict-Transport-Security; also on when LYN_HSTS is set (1/true or a header value). HSTS is opt-in (H-05) and only
-- sent on requests that are HTTPS (TLS socket, or X-Forwarded-Proto from a trusted proxy).
function M.new(overrides, opts)
  opts = opts or {}
  local headers = str.merge(M.DEFAULTS, overrides)
  local hsts = opts.hsts
  if hsts == nil then
    local env = os.getenv("LYN_HSTS")
    if env and env ~= "" and env ~= "0" and env:lower() ~= "false" then
      hsts = (env == "1" or env:lower() == "true") and true or env
    end
  end
  if hsts == true then hsts = M.HSTS_VALUE end
  return setmetatable({
    is_security_headers = true,
    headers = headers,
    hsts = type(hsts) == "string" and hsts or nil,
  }, M)
end

function M:handle(req, next_fn)
  local res = next_fn(req)
  for k, v in pairs(self.headers) do
    if v ~= "" and not res:header(k) then
      res = res:with_header(k, v)
    end
  end
  if self.hsts and req and req:is_https() and not res:header("Strict-Transport-Security") then
    res = res:with_header("Strict-Transport-Security", self.hsts)
  end
  return res
end

return M
