-- Programs that run next to this one (the service nodes of `serve --split`): start, look, stop. Through
-- posix_spawnp, so without a shell.
local ffi = require("ffi")
local bit = require("bit")
local fs = require("lyn.util.fs")

pcall(ffi.cdef, [[
  int posix_spawnp(int *pid, const char *file, const void *actions, const void *attr, char *const argv[], char *const envp[]);
  int waitpid(int pid, int *status, int options);
  int kill(int pid, int sig);
  int getppid(void);
  char ***_NSGetEnviron(void);
  extern char **environ;
]])

local M = {}
local WNOHANG = 1
local EINTR = 4

local function environment()
  if ffi.os == "OSX" then return ffi.C._NSGetEnviron()[0] end
  return ffi.C.environ
end

-- Starts argv (argv[1] is looked up on PATH) with `env` ({ NAME = value }) added to this process's environment.
-- Returns its pid; raises when it can't be started.
function M.spawn(argv, env)
  local before = {}
  for k, v in pairs(env or {}) do
    before[k] = fs.getenv(k) or false
    fs.setenv(k, tostring(v))
  end
  local keep = {} -- the strings live until the call is done
  local cargv = ffi.new("char *[?]", #argv + 1)
  for i, a in ipairs(argv) do
    keep[i] = ffi.new("char[?]", #tostring(a) + 1, tostring(a))
    cargv[i - 1] = keep[i]
  end
  local pid = ffi.new("int[1]")
  local rc = ffi.C.posix_spawnp(pid, tostring(argv[1]), nil, nil, cargv, environment())
  for k, v in pairs(before) do
    if v then fs.setenv(k, v) else fs.unsetenv(k) end
  end
  if rc ~= 0 then error("Could not start " .. tostring(argv[1]) .. " (errno " .. rc .. ")", 2) end
  return pid[0]
end

-- nil while the child runs; then its exit status (128 + signal when a signal ended it). Ask once: it is gone then.
function M.exited(pid)
  local status = ffi.new("int[1]")
  local got
  repeat got = ffi.C.waitpid(pid, status, WNOHANG) until not (got == -1 and ffi.errno() == EINTR)
  if got == 0 then return nil end
  if got == -1 then return -1 end
  local sig = bit.band(status[0], 0x7f)
  return sig ~= 0 and 128 + sig or bit.band(bit.rshift(status[0], 8), 0xff)
end

function M.signal(pid, sig)
  if pid and pid > 1 then ffi.C.kill(pid, sig) end
end

-- Stops a child: SIGTERM, and SIGKILL when it is still there after `ms`.
function M.stop(pid, ms)
  M.signal(pid, 15)
  local till = fs.hrtime_ms() + (ms or 3000)
  while fs.hrtime_ms() < till do
    if M.exited(pid) then return end
    fs.sleep_ms(10)
  end
  M.signal(pid, 9)
  while not M.exited(pid) do fs.sleep_ms(10) end
end

function M.parent() return ffi.C.getppid() end

return M
