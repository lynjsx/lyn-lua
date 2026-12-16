-- Trusted raw HTML wrapper (never double-escaped by Html.child).
local M = {}
M.__index = M

function M.new(html)
  return setmetatable({ html = tostring(html or ""), is_raw_html = true }, M)
end

function M.is_raw(v)
  return type(v) == "table" and v.is_raw_html == true
end

function M:__tostring()
  return self.html
end

return M
