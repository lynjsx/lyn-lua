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

pcall(ffi.cdef, "int fcntl(int fd, int cmd, ...);")
pcall(ffi.cdef, "int pipe(int fds[2]); long read(int fd, void *buf, size_t count);")
pcall(ffi.cdef, "int posix_spawn_file_actions_adddup2(void *actions, int fd, int newfd);")
pcall(ffi.cdef, "int proc_pid_rusage(int pid, int flavor, void *buffer);")
pcall(ffi.cdef, "int getpagesize(void);")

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

-- A pipe whose ends no program gets that isn't given them; reading it doesn't wait
local function new_pipe()
  local fds = ffi.new("int[2]")
  if ffi.C.pipe(fds) ~= 0 then error("No pipe could be made (errno " .. ffi.errno() .. ")", 0) end
  for i = 0, 1 do ffi.C.fcntl(fds[i], 2, ffi.cast("int", 1)) end -- FD_CLOEXEC
  ffi.C.fcntl(fds[0], 4, ffi.cast("int", ffi.os == "OSX" and 0x4 or 0x800)) -- O_NONBLOCK
  return { read = fds[0], write = fds[1] }
end

-- Starts argv[1] (a path, or looked up on PATH) apart from this process: with only the environment in opts.env, as the
-- leader of a process group of its own (stop it with kill_group), no input, and output and errors in the files
-- opts.stdout and opts.stderr, or with opts.pipes in two pipes that listen() reads. Returns its pid, and with opts.pipes
-- the two; raises when it can't be started.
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
  local pipes = opts.pipes and { new_pipe(), new_pipe() }
  for i, path in ipairs({ opts.stdout or "/dev/null", opts.stderr or "/dev/null" }) do
    if pipes then
      C.posix_spawn_file_actions_adddup2(actions, pipes[i].write, i)
    else
      C.posix_spawn_file_actions_addopen(actions, i, path, write_new, 0x180)
    end
  end
  C.posix_spawnattr_setflags(attr, SPAWN_SETPGROUP)
  C.posix_spawnattr_setpgroup(attr, 0)
  local rc = C.posix_spawnp(pid, tostring(argv[1]), actions, attr, cargv, cenv)
  C.posix_spawn_file_actions_destroy(actions)
  C.posix_spawnattr_destroy(attr)
  for _, pipe in ipairs(pipes or {}) do C.close(pipe.write) end
  if rc ~= 0 or not (keep_argv and keep_env) then
    for _, pipe in ipairs(pipes or {}) do C.close(pipe.read) end
    error("Could not start " .. tostring(argv[1]) .. " (errno " .. rc .. ")", 2)
  end
  return pid[0], pipes and { pipes[1].read, pipes[2].read }
end

-- The bytes of memory a process uses, or 0 where the system doesn't say
function M.memory_of(pid)
  if ffi.os ~= "OSX" then
    local pages = (fs.read_file("/proc/" .. pid .. "/statm") or ""):match("^%d+ (%d+)")
    return tonumber(pages or 0) * ffi.C.getpagesize()
  end
  local usage = ffi.new("uint64_t[64]")
  return ffi.C.proc_pid_rusage(pid, 0, usage) == 0 and tonumber(usage[9]) or 0 -- (its footprint)
end

-- What a process of spawn_apart() prints to its pipes until it ends, and how it ended: { output, errors, code }, or nil
-- and why it was stopped: "time", "output" or "memory". limits: seconds, bytes (both pipes together), memory.
function M.listen(pid, pipes, limits)
  local said, open, total = { {}, {} }, { pipes[1], pipes[2] }, 0
  local buf, till = ffi.new("uint8_t[65536]"), fs.hrtime_ms() + limits.seconds * 1000
  local code, over
  repeat
    local got = false
    for i = 1, 2 do
      local n = open[i] and tonumber(ffi.C.read(open[i], buf, 65536))
      if n and n > 0 then
        said[i][#said[i] + 1] = ffi.string(buf, n)
        total, got = total + n, true
      elseif n == 0 then
        ffi.C.close(open[i])
        open[i] = false
      end
    end
    if total > limits.bytes then
      over = "output"
    elseif fs.hrtime_ms() >= till then
      over = "time"
    elseif limits.memory and M.memory_of(pid) > limits.memory then
      over = "memory"
    elseif not got then
      code = code or M.exited(pid)
      if not (code and not open[1] and not open[2]) then fs.sleep_ms(2) end
    end
  until over or (code and not open[1] and not open[2])
  for i = 1, 2 do if open[i] then ffi.C.close(open[i]) end end
  if not code then M.kill_group(pid) end
  while not code do
    fs.sleep_ms(1)
    code = M.exited(pid)
  end
  if over then return nil, over end
  return { output = table.concat(said[1]), errors = table.concat(said[2]), code = code }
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

-- Whether a process of this user with this id is there, a child of this one or not
function M.is_running(pid) return pid > 1 and ffi.C.kill(pid, 0) == 0 end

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
