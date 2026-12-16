-- Configurable CORS middleware with OPTIONS preflight support.
local Response = require("lyn.http.response")

local M = {}
M.__index = M
M.__name = "Lyn.Http.Cors"

function M.new(opts)
  opts = opts or {}
  return setmetatable({
    is_cors = true,
    allowed_origins = opts.allowed_origins or { "*" },
    allowed_methods = opts.allowed_methods or { "GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS" },
    allowed_headers = opts.allowed_headers or { "Content-Type", "Authorization", "X-Lyn-Rpc", "X-CSRF-TOKEN", "Accept" },
    credentials = opts.credentials == true,
    max_age = tonumber(opts.max_age) or 600,
  }, M)
end

function M:match_origin(origin)
  if not origin or origin == "" then return nil end
  for _, allowed in ipairs(self.allowed_origins) do
    if allowed == "*" then
      return self.credentials and origin or "*"
    elseif allowed:lower() == origin:lower() then
      return origin
    end
  end
  return nil
end

function M:handle(req, next_fn)
  local origin = req:header("origin")
  local matched = self:match_origin(origin)

  if req.method == "OPTIONS" and origin then
    local res = Response.new(204, {}, "")
    if matched then
      res = res:with_headers({
        ["Access-Control-Allow-Origin"] = matched,
        ["Access-Control-Allow-Methods"] = table.concat(self.allowed_methods, ", "),
        ["Access-Control-Allow-Headers"] = table.concat(self.allowed_headers, ", "),
        ["Access-Control-Max-Age"] = tostring(self.max_age),
        ["Vary"] = "Origin",
      })
      if self.credentials then
        res = res:with_header("Access-Control-Allow-Credentials", "true")
      end
    end
    return res
  end

  local res = next_fn(req)
  if matched then
    res = res:with_header("Access-Control-Allow-Origin", matched)
    res = res:with_header("Vary", "Origin")
    if self.credentials then
      res = res:with_header("Access-Control-Allow-Credentials", "true")
    end
  end
  return res
end

return M
