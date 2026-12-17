-- Configurable CORS middleware with OPTIONS preflight support.
--
-- allowed_origins: exact origins ("https://app.example"), or "*" for any. "*" never goes together with credentials:
-- it would let every website read responses with the visitor's cookies, so cookies need a list of origins (H-46).
local Response = require("lyn.http.response")

local M = {}
M.__index = M
M.__name = "Lyn.Http.Cors"

-- Every option, with its short form. An unknown name is an error: a misspelled allowed_origins would otherwise leave
-- the default "*" in place without a word.
local OPTIONS = {
  allowed_origins = "allowed_origins", origins = "allowed_origins",
  allowed_methods = "allowed_methods", methods = "allowed_methods",
  allowed_headers = "allowed_headers", headers = "allowed_headers",
  credentials = "credentials", max_age = "max_age",
}

function M.new(given)
  local opts = {}
  for k, v in pairs(given or {}) do
    if not OPTIONS[k] then error("Cors.new: unknown option '" .. tostring(k) .. "'", 2) end
    opts[OPTIONS[k]] = v
  end
  local origins = opts.allowed_origins or { "*" }
  if opts.credentials == true then
    for _, o in ipairs(origins) do
      if o == "*" then
        error("Cors.new: credentials = true needs allowed_origins to list the origins; \"*\" would let any website read "
          .. "responses made with the visitor's cookies", 2)
      end
    end
  end
  return setmetatable({
    is_cors = true,
    allowed_origins = origins,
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
      return "*"
    elseif origin ~= "null" and allowed:lower() == origin:lower() then
      return origin
    end
  end
  return nil
end

-- The response depends on Origin whenever the answer isn't the same for everyone, also when there is none: a shared
-- cache must not give one origin's response to another. Adds to the response's own Vary.
function M:vary(res)
  if self:match_origin("https://any-origin.invalid") == "*" then return res end
  local cur = res:header("Vary")
  if not cur or cur == "" then return res:with_header("Vary", "Origin") end
  for name in cur:gmatch("[^,%s]+") do
    if name == "*" or name:lower() == "origin" then return res end
  end
  return res:with_header("Vary", cur .. ", Origin")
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
      })
      if self.credentials then
        res = res:with_header("Access-Control-Allow-Credentials", "true")
      end
    end
    return self:vary(res)
  end

  local res = next_fn(req)
  if matched then
    res = res:with_header("Access-Control-Allow-Origin", matched)
    if self.credentials then
      res = res:with_header("Access-Control-Allow-Credentials", "true")
    end
  end
  return self:vary(res)
end

return M
