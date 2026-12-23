-- The names of Lyn's source files. Card.lynl and Card.llua are the same kind of file: a project may use either
-- extension, or both side by side. "extension" in lyn.json says which one the generators write.
local fs = require("lyn.util.fs")

local M = {}

-- The extensions a source file may have, without the dot, the default first
M.EXTENSIONS = { "lynl", "llua" }

-- The same as { lynl = true, llua = true }, for fs.walk()
M.SET = {}
for _, ext in ipairs(M.EXTENSIONS) do M.SET[ext] = true end

local function split(path)
  local folder, name, ext = tostring(path):match("^(.-)([^/\\]+)%.(%a+)$")
  if ext and M.SET[ext:lower()] then return folder, name, ext end
  return nil
end

function M.is(path) return split(path) ~= nil end

-- Which of the two extensions a source file has, or nil
function M.extension(path)
  local ext = select(3, split(path))
  return ext and ext:lower()
end

-- A path without its extension when it is a source file's: ui/pages/index.llua => ui/pages/index
function M.without_extension(path)
  local folder, name = split(path)
  return folder and folder .. name or path
end

-- The file's name without its folder and extension
function M.name(path) return fs.basename(M.without_extension(path)) end

-- Where a generator writes `name` in dir: the file that is there with either extension (so a component never gets a
-- second file beside its first), else a new one with `extension`
function M.target(dir, name, extension)
  for _, ext in ipairs(M.EXTENSIONS) do
    local path = fs.join(dir, name .. "." .. ext)
    if fs.lstat(path) then return path end
  end
  return fs.join(dir, name .. "." .. (extension or M.EXTENSIONS[1]))
end

return M
