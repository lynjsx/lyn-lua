-- Shuts the process of a demo in (lyn.dev.remote_demo_child): takes from it, for good, everything but what rendering a
-- page needs. Lua's own limits are one layer, and code gets around such lists sooner or later, so the operating system
-- refuses the rest, whatever the code does: opening a file, a folder or a connection, starting a program or a process,
-- changing or deleting a file, reading or signalling another process.
--
--   * macOS: its sandbox, with a profile that allows nothing.
--   * Linux: a filter of system calls (seccomp). A list of the calls that may go on, not of harmful ones.
--
-- Where there is neither, demos aren't run (kept_in_by).
local bit = require("bit")
local ffi = require("ffi")
require("lyn.util.fs") -- (it declares open())

local M = {}

pcall(ffi.cdef, [[
  struct lyn_rlimit { uint64_t cur; uint64_t max; };
  int setrlimit(int resource, const struct lyn_rlimit *limit);
]])
pcall(ffi.cdef, "int sandbox_init(const char *profile, uint64_t flags, char **error);")
pcall(ffi.cdef, "int prctl(int option, ...);")

-- What keeps a demo in on this system: "sandbox", "filter", or nil
function M.kept_in_by(os, arch)
  os, arch = os or ffi.os, arch or ffi.arch
  if os == "OSX" then return "sandbox" end
  if os == "Linux" and M.MACHINES[arch] then return "filter" end
  return nil
end

-- cpu: seconds; the others: bytes, files, processes
local LIMITS = {
  OSX = { cpu = 0, file_size = 1, core = 4, processes = 7, open_files = 8 }, -- (it keeps to no limit on memory)
  Linux = { cpu = 0, file_size = 1, core = 4, processes = 6, open_files = 7, memory = 9 },
}

function M.limit(what, value)
  local resource = LIMITS[ffi.os][what]
  if resource and ffi.C.setrlimit(resource, ffi.new("struct lyn_rlimit", value, value)) ~= 0 then
    error("Demos aren't run here: the limit on " .. what:gsub("_", " ") .. " can't be set", 0)
  end
end

-- ---------------------------------------------------------------------------------------------------------------
-- Linux
-- ---------------------------------------------------------------------------------------------------------------

-- LuaJIT's name of the processor -> which column of ALLOWED, and the kernel's number for it
M.MACHINES = { x64 = { 1, 0xC000003E }, arm64 = { 2, 0xC00000B7 } }

-- name = its number on x86-64 and on ARM64 (false: not there)
M.ALLOWED = {
  -- What is open already: the two pipes to the dev server
  read = { 0, 63 }, write = { 1, 64 }, readv = { 19, 65 }, writev = { 20, 66 }, close = { 3, 57 }, fstat = { 5, 80 },
  lseek = { 8, 62 },
  -- Memory (LuaJIT writes machine code, and makes it runnable)
  mmap = { 9, 222 }, mprotect = { 10, 226 }, munmap = { 11, 215 }, mremap = { 25, 216 }, brk = { 12, 214 }, madvise = { 28, 233 },
  -- Time, what it knows of itself, and its end
  clock_gettime = { 228, 113 }, clock_getres = { 229, 114 }, gettimeofday = { 96, 169 }, time = { 201, false },
  times = { 100, 153 }, getrusage = { 98, 165 }, getpid = { 39, 172 }, getrandom = { 318, 278 }, futex = { 202, 98 },
  sched_yield = { 24, 124 }, restart_syscall = { 219, 128 }, rt_sigprocmask = { 14, 135 }, rt_sigreturn = { 15, 139 },
  exit = { 60, 93 }, exit_group = { 231, 94 },
}

local LOAD, EQUAL, AT_LEAST, RETURN = 0x20, 0x15, 0x35, 0x06
local ALLOW, KILL, REFUSE = 0x7FFF0000, 0x80000000, 0x00050001 -- (1: EPERM, as if the user weren't allowed to)

-- The filter for a processor as { code, jump if so, jump if not, value } each: the kernel's struct sock_filter
function M.program(arch)
  local column, number = unpack(M.MACHINES[arch])
  local ops = { { LOAD, 0, 0, 4 }, { EQUAL, 1, 0, number }, { RETURN, 0, 0, KILL }, { LOAD, 0, 0, 0 } }
  if arch == "x64" then -- (the numbers from here on are x32's, and mean other calls)
    ops[#ops + 1] = { AT_LEAST, 0, 1, 0x40000000 }
    ops[#ops + 1] = { RETURN, 0, 0, REFUSE }
  end
  local names = {}
  for name in pairs(M.ALLOWED) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do
    local call = M.ALLOWED[name][column]
    if call then
      ops[#ops + 1] = { EQUAL, 0, 1, call }
      ops[#ops + 1] = { RETURN, 0, 0, ALLOW }
    end
  end
  ops[#ops + 1] = { RETURN, 0, 0, REFUSE }
  return ops
end

local function filter()
  pcall(ffi.cdef, [[
    struct lyn_sock_filter { uint16_t code; uint8_t jt; uint8_t jf; uint32_t k; };
    struct lyn_sock_fprog { unsigned short len; struct lyn_sock_filter *filter; };
  ]])
  local ops = M.program(ffi.arch)
  local code = ffi.new("struct lyn_sock_filter[?]", #ops)
  for i, op in ipairs(ops) do code[i - 1].code, code[i - 1].jt, code[i - 1].jf, code[i - 1].k = unpack(op) end
  local program = ffi.new("struct lyn_sock_fprog", #ops, code)
  local function long(v) return ffi.cast("unsigned long", v) end
  if ffi.C.prctl(38, long(1), long(0), long(0), long(0)) ~= 0 -- PR_SET_NO_NEW_PRIVS
    or ffi.C.prctl(22, long(2), ffi.cast("void *", program), long(0), long(0)) ~= 0 then -- PR_SET_SECCOMP, a filter
    error("Demos aren't run here: this system has no filter for system calls (seccomp)", 0)
  end
end

-- ---------------------------------------------------------------------------------------------------------------

-- From here on nothing can be opened or started. Raises when the system can't see to that: then no demo may run.
function M.shut_in()
  local by = M.kept_in_by()
  if by == "sandbox" then
    if ffi.C.sandbox_init("(version 1)(deny default)", 0, ffi.new("char *[1]")) ~= 0 then
      error("Demos aren't run here: macOS's sandbox can't be used", 0)
    end
  elseif by == "filter" then
    M.limit("open_files", 0) -- (first: the filter doesn't let a limit be set)
    filter()
  end
  -- A last look: whether a folder that everybody may open is refused now, and because it isn't allowed
  local fd = by and ffi.C.open("/", 0) or 0
  if fd >= 0 or ffi.errno() ~= 1 then error("Demos aren't run here: the system doesn't keep them in", 0) end
  if by == "sandbox" then M.limit("open_files", 0) end -- (after: the sandbox opens files of its own)
end

return M
