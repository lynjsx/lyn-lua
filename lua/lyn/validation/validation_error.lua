-- HTTP 422 ValidationError (compatible with RpcError.is_error).
local RpcError = require("lyn.runtime.rpc_error")

local M = {}
M.__index = M

function M.new(errors, message)
  errors = errors or {}
  local first_msg = message
  if not first_msg then
    for _, list in pairs(errors) do
      if type(list) == "table" and list[1] then
        first_msg = list[1]
        break
      end
    end
  end
  first_msg = first_msg or "Validation failed"
  local obj = RpcError.new(first_msg, 422, { errors = errors })
  obj.is_validation_error = true
  obj.errors = errors
  obj.first_by_field = M.first_by_field
  return obj
end

function M.raise(errors, message)
  error(M.new(errors, message), 0)
end

function M.is_validation_error(err)
  return RpcError.is_error(err) and err.is_validation_error == true
end

function M:first_by_field()
  local out = {}
  for field, list in pairs(self.errors or {}) do
    if type(list) == "table" and list[1] then
      out[field] = list[1]
    end
  end
  return out
end

return M
