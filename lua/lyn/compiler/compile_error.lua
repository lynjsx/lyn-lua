-- Structured compiler error with file:line:column location metadata.
local M = {}
M.__index = M

function M.new(message, path, line, col)
  return setmetatable({
    is_compile_error = true,
    message = tostring(message or "Compile error"),
    source_path = path or "",
    source_line = line or 1,
    source_column = col or 1,
  }, M)
end

function M:with_path(path)
  if self.source_path ~= "" then return self end
  return M.new(self.message, path, self.source_line, self.source_column)
end

function M:format()
  local loc = ""
  if self.source_path and self.source_path ~= "" then
    loc = string.format("%s:%d:%d: ", self.source_path, self.source_line, self.source_column)
  elseif self.source_line and self.source_line > 0 then
    loc = string.format("line %d:%d: ", self.source_line, self.source_column)
  end
  return loc .. self.message
end

function M:__tostring()
  return self:format()
end

function M.line_col(src, offset)
  offset = math.max(1, math.min(offset or 1, #src + 1))
  local line = 1
  local last_nl = 0
  local i = 1
  while i < offset do
    local nl = src:find("\n", i, true)
    if not nl or nl >= offset then break end
    line = line + 1
    last_nl = nl
    i = nl + 1
  end
  return line, offset - last_nl
end

function M.raise(message, src, offset, path)
  local line, col = M.line_col(src or "", offset or 1)
  error(M.new(message, path, line, col), 0)
end

function M.is_error(v)
  return type(v) == "table" and v.is_compile_error == true
end

return M
