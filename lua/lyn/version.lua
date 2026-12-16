local M = {}

M.VERSION = "0.8.1"
M.EXTENSION = ".lynlua"
M.FRAMEWORK = "lyn-lua"

function M.runtime_version()
  if _G.jit and _G.jit.version then
    return _G.jit.version
  end
  return _VERSION or "Lua"
end

return M
