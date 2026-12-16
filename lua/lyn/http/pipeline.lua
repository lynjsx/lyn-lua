-- Onion-style HTTP middleware pipeline.
local M = {}

function M.run(req, middlewares, destination)
  local list = middlewares or {}
  local function dispatch(idx, current_req)
    if idx > #list then
      return destination(current_req)
    end
    local mw = list[idx]
    local next_fn = function(r)
      return dispatch(idx + 1, r or current_req)
    end
    if type(mw) == "function" then
      return mw(current_req, next_fn)
    elseif type(mw) == "table" and type(mw.handle) == "function" then
      return mw:handle(current_req, next_fn)
    end
    return next_fn(current_req)
  end
  return dispatch(1, req)
end

return M
