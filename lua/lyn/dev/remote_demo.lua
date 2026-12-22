-- Compiles and renders a component from a GitHub repository together with its demo, for Studio's Online Explorer.
--
-- That is somebody else's code, so it never runs in the dev server's process, which holds the app's secrets, database
-- and code. It runs in a LuaJIT process of its own (lyn.dev.remote_demo_child) that gets:
--
--   * a folder of its own, removed afterwards;
--   * only the environment variables in ENVIRONMENT: nothing from .env, no keys, no tokens;
--   * a Lua environment without files, programs, sockets, the FFI, the debug library or bytecode;
--   * and, because such a list is no wall, the operating system's word on top (lyn.dev.demo_sandbox): once its code runs,
--     it can't open a file or a connection, start a program or a process, or change anything. Where the system can't
--     see to that, demos aren't run;
--   * a limit on its time, output and memory; its whole process group is killed when it goes over. What it says comes
--     through pipes: in the place of a file there could be a link, or a pipe that never ends;
--   * one run at a time per demo.
--
-- It isn't a virtual machine: a hole in the system's kernel would be a way out. So Studio asks before it runs code from a
-- repository other than the default one, and the browser gets the result in a sandboxed frame (HEADERS, and the page's
-- <iframe sandbox="allow-scripts">) with no access to Studio or the app.
local Process = require("lyn.util.process")
local Sandbox = require("lyn.dev.demo_sandbox")
local crypto = require("lyn.util.crypto")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}

-- Response headers for whatever a demo answers: an opaque origin, also when the URL is opened on its own
M.HEADERS = {
  ["Cache-Control"] = "no-store",
  ["Content-Security-Policy"] = "sandbox allow-scripts; frame-ancestors 'self'; form-action 'none'; base-uri 'none'",
  ["Referrer-Policy"] = "no-referrer",
  ["X-Content-Type-Options"] = "nosniff",
  ["X-Frame-Options"] = "SAMEORIGIN",
}

M.SECONDS = 10
M.MAX_BYTES = 5000000
M.MAX_MEMORY = 1073741824

-- The variables the process gets from this one's environment, besides its own TMPDIR and HOME. (LUA_PATH and LUA_INIT
-- would let LuaJIT load and run other code before the limits are there; the library paths are where LuaJIT itself may be.)
local ENVIRONMENT = { "LANG", "LC_ALL", "TZ", "LD_LIBRARY_PATH", "DYLD_LIBRARY_PATH" }

local function environment(dir)
  local env = { HOME = dir, TMPDIR = dir }
  for _, name in ipairs(ENVIRONMENT) do env[name] = fs.getenv(name) end
  return env
end

local function child_script()
  return fs.join(fs.dirname((debug.getinfo(1, "S").source:gsub("^@", ""))), "remote_demo_child.lua")
end

-- Both files as one: the demo uses the component by its name
function M.source(component, demo)
  local function text(source) return str.trim((source:gsub("^\239\187\191", ""):gsub("\r\n", "\n"))) end
  return text(component) .. "\n\n" .. text(demo) .. "\n"
end

local STOPPED = {
  time = function(limits) return "took longer than " .. limits.seconds .. " seconds" end,
  output = function(limits) return "printed more than " .. limits.bytes .. " bytes" end,
  memory = function(limits) return "used more than " .. math.floor(limits.memory / 1048576) .. " MB of memory" end,
}

local function run(dir, limits)
  local pid, pipes = Process.spawn_apart({ Process.luajit(), child_script(), dir, tostring(limits.seconds) },
    { env = environment(dir), pipes = true })
  local said, over = Process.listen(pid, pipes, limits)
  if over then error("The demo was stopped: it " .. STOPPED[over](limits), 0) end
  if said.code ~= 0 then
    local why = str.trim(str.replace_all(said.errors:sub(1, 4000), dir, ""))
    if why:find("^Demos aren't run here") then error(why, 0) end
    error("The demo doesn't work: " .. (why ~= "" and why or "its process ended with code " .. said.code), 0)
  end
  return said.output
end

local function lock(path, seconds)
  local till = fs.hrtime_ms() + seconds * 1000
  while true do
    local fd = fs.flock_try(path)
    if fd then return fd end
    if fs.hrtime_ms() >= till then error("This demo is still running. Try again in a moment.", 0) end
    fs.sleep_ms(50)
  end
end

-- The HTML page of a demo, which declares a component named Demo. Raises when it can't be compiled or rendered, or goes
-- over a limit, and where the system can't keep it in; the message is for Studio. opts: seconds, max_bytes, max_memory,
-- wait (seconds to wait for a run of the same demo).
function M.render(component, demo, title, opts)
  opts = opts or {}
  if not Sandbox.kept_in_by() then
    error("Demos aren't run on this system: only on macOS, and on Linux with an x86-64 or ARM64 processor, can Lyn keep "
      .. "somebody else's code away from your files and network. Its source is in the Code tab.", 0)
  end
  local seconds = opts.seconds or M.SECONDS
  local dir = fs.mkdtemp("lyn-demo")
  dir = fs.realpath(dir) or dir
  local fd
  local ok, res = pcall(function()
    fd = lock(M.lock_file(component, demo), opts.wait or seconds)
    fs.write_file(fs.join(dir, "demo.json"), json.encode({ title = title }))
    fs.write_file(fs.join(dir, "demo.lynl"), M.source(component, demo))
    return run(dir, { seconds = seconds, bytes = opts.max_bytes or M.MAX_BYTES, memory = opts.max_memory or M.MAX_MEMORY })
  end)
  fs.flock_unlock(fd)
  fs.rm_rf(dir)
  if not ok then error(res, 0) end
  return res
end

function M.lock_file(component, demo)
  local dir = fs.join(fs.temp_dir(), "lyn-demos-" .. Process.user())
  fs.mkdir_private(dir)
  return fs.join(dir, crypto.sha256(component .. "\0" .. demo):sub(1, 16) .. ".lock")
end

return M
