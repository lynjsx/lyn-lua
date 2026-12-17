-- Forwarded event handler reference passed from parent island to child component prop.
local M = {}
M.__index = M

function M.new(island_id, handler_id)
  return setmetatable({
    is_lyn_handler = true,
    island_id = tostring(island_id),
    handler_id = tostring(handler_id),
  }, M)
end

function M.is_handler(v)
  return type(v) == "table" and getmetatable(v) == M -- not a field: JSON could carry it
end

function M:attr_entry(dom_event)
  return self.island_id .. ":" .. self.handler_id .. ":" .. tostring(dom_event)
end

return M
