-- Compiles and renders a component from a GitHub repository together with its demo, for Studio's Online Explorer.
--
-- That is somebody else's code, so it never runs in the dev server's process, which holds the app's secrets, database
-- and code. It runs in a LuaJIT process of its own (lyn.dev.remote_demo_child) that gets:
--
--   * a folder of its own, removed afterwards;
--   * only the environment variables in ENVIRONMENT: nothing from .env, no keys, no tokens;
--   * a Lua environment without files, programs, sockets, the FFI, the debug library or bytecode;
--   * no way to open a file or a connection once its code runs, by the operating system's word too (and on macOS its
--     sandbox, which also refuses programs);
--   * a limit on its time, output, files and processes; its whole process group is killed when it goes over;
--   * one run at a time per demo.
--
-- This is not a container: the process runs as the same user, and a Lua environment is one layer, not a wall. So Studio
-- asks before it runs code from a repository other than the default one, and the browser gets the result in a sandboxed
-- frame (HEADERS, and the page's <iframe sandbox="allow-scripts">) with no access to Studio or the app.
local Process = require("lyn.util.process")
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

-- The variables the process gets from this one's environment, besides its own TMPDIR and HOME. (LUA_PATH and LUA_INIT
-- would let LuaJIT load and run other code before the limits are there.)
local ENVIRONMENT = { "LANG", "LC_ALL", "TZ", "PATH", "LD_LIBRARY_PATH", "DYLD_LIBRARY_PATH" }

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

local function run(dir, seconds, max_bytes)
  local out, errors = fs.join(dir, "out.html"), fs.join(dir, "err.txt")
  local pid = Process.spawn_apart({ Process.luajit(), child_script(), dir, tostring(seconds) },
    { env = environment(dir), stdout = out, stderr = errors })
  local function printed()
    return (fs.stat(out) or { size = 0 }).size + (fs.stat(errors) or { size = 0 }).size
  end
  local till, code, over = fs.hrtime_ms() + seconds * 1000, nil, nil
  repeat
    fs.sleep_ms(5)
    code = Process.exited(pid)
    if printed() > max_bytes then
      over = "printed more than " .. max_bytes .. " bytes"
    elseif not code and fs.hrtime_ms() >= till then
      over = "took longer than " .. seconds .. " seconds"
    end
  until code or over
  if not code then Process.kill_group(pid) end
  while not code do
    fs.sleep_ms(1)
    code = Process.exited(pid)
  end
  if over then error("The demo was stopped: it " .. over, 0) end
  if code ~= 0 then
    local why = str.trim((fs.read_file(errors) or ""):sub(1, 4000):gsub(str.lua_pattern(dir), ""))
    error("The demo doesn't work: " .. (why ~= "" and why or "its process ended with code " .. code), 0)
  end
  return fs.read_file(out) or ""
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
-- over a limit; the message is for Studio. opts: seconds, max_bytes, wait (seconds to wait for a run of the same demo).
function M.render(component, demo, title, opts)
  opts = opts or {}
  local seconds = opts.seconds or M.SECONDS
  local dir = fs.mkdtemp("lyn-demo")
  dir = fs.realpath(dir) or dir
  local fd
  local ok, res = pcall(function()
    fd = lock(M.lock_file(component, demo), opts.wait or seconds)
    fs.write_file(fs.join(dir, "demo.json"), json.encode({ title = title }))
    fs.write_file(fs.join(dir, "demo.lynl"), M.source(component, demo))
    return run(dir, seconds, opts.max_bytes or M.MAX_BYTES)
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
