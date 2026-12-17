-- User-facing RPC / HTTP error with HTTP status code and optional structured data payload.
local M = {}
M.__index = M

function M.new(message, status, data)
  return setmetatable({
    is_rpc_error = true,
    message = tostring(message or "Error"),
    status = tonumber(status) or 400,
    data = data,
  }, M)
end

function M.is_error(v)
  return type(v) == "table" and getmetatable(v) == M -- not a field: JSON could carry it
end

function M.raise(message, status, data)
  error(M.new(message, status, data), 0)
end

function M:__tostring()
  return self.message
end

return M
