-- One folder for everything the tests write: TMPDIR of this process and of every program it starts. It goes when the
-- run ends, failed or not; what a run that was killed left behind goes with the next one.
local M = {}

local function quote(text) return "'" .. text:gsub("'", "'\\''") .. "'" end

local function remove(dir)
  -- (a test may have closed a folder it made)
  os.execute("chmod -R u+rwX " .. quote(dir) .. " 2>/dev/null; rm -rf " .. quote(dir))
end

-- Whether a process with this id is there
local function runs(pid)
  local status = os.execute("kill -0 " .. pid .. " 2>/dev/null")
  return status == 0 or status == true
end

-- Makes the folder and returns the function that removes it. Before the first require of lyn.util.fs's temp_dir().
function M.open()
  local fs = require("lyn.util.fs")
  local base = fs.temp_dir()
  for _, name in ipairs(fs.list_dir(base)) do
    local pid = name:match("^lyn%-tests%-(%d+)%-%x+$")
    if pid and not runs(pid) then remove(base .. "/" .. name) end
  end
  local dir, owner = fs.mkdtemp("lyn-tests"), fs.getpid()
  fs.setenv("TMPDIR", dir)
  return function()
    if fs.getpid() ~= owner then return end -- (a copy of this process)
    fs.setenv("TMPDIR", base)
    remove(dir)
  end
end

return M
