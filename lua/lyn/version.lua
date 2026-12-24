local M = {}

M.VERSION = "0.10.0"
M.EXTENSION = ".lynl"
M.FRAMEWORK = "lyn-lua"

function M.runtime_version()
  if _G.jit and _G.jit.version then
    return _G.jit.version
  end
  return _VERSION or "Lua"
end

return M
