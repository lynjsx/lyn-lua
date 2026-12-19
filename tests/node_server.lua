-- Starts one of tests/js/fake-*.cjs (or any command) next to the tests, and stops it again.
-- Ports: ephemeral, or from $LYN_TEST_PORT_BASE on.
local fs = require("lyn.util.fs")
local T = require("harness")

local M = {}
local next_port = 0

function M.port()
  local base = tonumber(os.getenv("LYN_TEST_PORT_BASE") or "")
  if not base then return 0 end
  next_port = next_port + 1
  return base + next_port - 1
end

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

-- Returns { port =, dir =, log(), stop() } once the script has written its port
function M.start(script, args, env)
  local dir = fs.realpath(fs.mkdtemp("lyn-fake"))
  local ready = fs.join(dir, "port")
  local parts = { "LYN_TEST_PORT=" .. M.port() }
  for k, v in pairs(env or {}) do parts[#parts + 1] = k .. "=" .. q(v) end
  parts[#parts + 1] = "node " .. q(fs.join(T.root, "tests", "js", script)) .. " " .. q(ready)
  for _, a in ipairs(args or {}) do parts[#parts + 1] = q(a) end
  local p = io.popen(table.concat(parts, " ") .. " >" .. q(dir .. "/out") .. " 2>&1 & echo $!")
  local pid = p:read("*l")
  p:close()
  local self = { dir = dir, pid = pid, ready = ready }
  function self.log() return fs.read_file(ready .. ".log") or "" end
  function self.stop()
    os.execute("kill " .. pid .. " 2>/dev/null")
    fs.rm_rf(dir)
  end
  local deadline = fs.hrtime_ms() + 15000
  while not fs.is_file(ready) do
    if fs.hrtime_ms() > deadline then
      local out = fs.read_file(dir .. "/out") or ""
      self.stop()
      error(script .. " did not start: " .. out)
    end
    fs.sleep_ms(10)
  end
  self.port = tonumber(fs.read_file(ready))
  return self
end

return M
