-- Trusted raw HTML wrapper (never double-escaped by Html.child).
local M = {}
M.__index = M

function M.new(html)
  return setmetatable({ html = tostring(html or ""), is_raw_html = true }, M)
end

-- Only values made by M.new() are trusted: a table that merely has an is_raw_html field can come from decoded JSON.
function M.is_raw(v)
  return type(v) == "table" and getmetatable(v) == M
end

function M:__tostring()
  return self.html
end

return M
