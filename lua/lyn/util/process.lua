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
  uint32_t getuid(void);
  int posix_spawn_file_actions_init(void *actions);
  int posix_spawn_file_actions_addopen(void *actions, int fd, const char *path, int flags, uint32_t mode);
  int posix_spawn_file_actions_destroy(void *actions);
  int posix_spawnattr_init(void *attr);
  int posix_spawnattr_setflags(void *attr, short flags);
  int posix_spawnattr_setpgroup(void *attr, int pgroup);
  int posix_spawnattr_destroy(void *attr);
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

-- A C array of texts, ending in NULL. The second value keeps them alive: hold on to it until the call is done.
local function c_strings(list)
  local out, keep = ffi.new("char *[?]", #list + 1), {}
  for i, text in ipairs(list) do
    keep[i] = ffi.new("char[?]", #tostring(text) + 1, tostring(text))
    out[i - 1] = keep[i]
  end
  return out, keep
end

local SPAWN_SETPGROUP = 2

-- Starts argv[1] (a path, or looked up on PATH) apart from this process: with only the environment in opts.env, as the
-- leader of a process group of its own (stop it with kill_group), no input, and output and errors in the files
-- opts.stdout and opts.stderr. Returns its pid; raises when it can't be started.
function M.spawn_apart(argv, opts)
  local env = {}
  for name, value in pairs(opts.env or {}) do env[#env + 1] = name .. "=" .. value end
  local cargv, keep_argv = c_strings(argv)
  local cenv, keep_env = c_strings(env)
  -- (posix_spawn's own types: a pointer on macOS, structs of up to 336 bytes on Linux)
  local actions, attr = ffi.new("uint64_t[64]"), ffi.new("uint64_t[64]")
  local C, pid = ffi.C, ffi.new("int[1]")
  C.posix_spawn_file_actions_init(actions)
  C.posix_spawnattr_init(attr)
  local write_new = ffi.os == "OSX" and 0x601 or 0x241 -- O_WRONLY, O_CREAT, O_TRUNC
  C.posix_spawn_file_actions_addopen(actions, 0, "/dev/null", 0, 0)
  C.posix_spawn_file_actions_addopen(actions, 1, opts.stdout or "/dev/null", write_new, 0x180)
  C.posix_spawn_file_actions_addopen(actions, 2, opts.stderr or "/dev/null", write_new, 0x180)
  C.posix_spawnattr_setflags(attr, SPAWN_SETPGROUP)
  C.posix_spawnattr_setpgroup(attr, 0)
  local rc = C.posix_spawnp(pid, tostring(argv[1]), actions, attr, cargv, cenv)
  C.posix_spawn_file_actions_destroy(actions)
  C.posix_spawnattr_destroy(attr)
  if rc ~= 0 or not (keep_argv and keep_env) then error("Could not start " .. tostring(argv[1]) .. " (errno " .. rc .. ")", 2) end
  return pid[0]
end

-- Ends a process of spawn_apart() and everything it started, at once
function M.kill_group(pid)
  if pid and pid > 1 then ffi.C.kill(-pid, 9) end
end

-- The luajit program this process runs in, to start another one
function M.luajit()
  local i = 0
  while arg and arg[i - 1] do i = i - 1 end
  return i < 0 and arg[i] or "luajit"
end

-- Starts argv (argv[1] is looked up on PATH) with `env` ({ NAME = value }) added to this process's environment.
-- Returns its pid; raises when it can't be started.
function M.spawn(argv, env)
  local before = {}
  for k, v in pairs(env or {}) do
    before[k] = fs.getenv(k) or false
    fs.setenv(k, tostring(v))
  end
  local cargv, keep = c_strings(argv)
  local pid = ffi.new("int[1]")
  local rc = ffi.C.posix_spawnp(pid, tostring(argv[1]), nil, nil, cargv, environment())
  for k, v in pairs(before) do
    if v then fs.setenv(k, v) else fs.unsetenv(k) end
  end
  if rc ~= 0 or not keep then error("Could not start " .. tostring(argv[1]) .. " (errno " .. rc .. ")", 2) end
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
function M.user() return ffi.C.getuid() end

return M
