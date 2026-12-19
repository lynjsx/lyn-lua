-- Holding back SIGINT, SIGTERM and SIGHUP while something must not be cut in half. A signal that arrives meanwhile
-- takes effect at release(). LuaJIT can't run Lua code in a signal handler, so there are no handlers here.
local ffi = require("ffi")

pcall(ffi.cdef, [[
  int sigemptyset(void *set);
  int sigaddset(void *set, int sig);
  int sigismember(const void *set, int sig);
  int sigprocmask(int how, const void *set, void *old);
  int sigpending(void *set);
]])

local M = {}
M.INT, M.TERM, M.HUP, M.KILL = 2, 15, 1, 9

local is_osx = ffi.os == "OSX"
local SIG_BLOCK = is_osx and 1 or 0
local SIG_UNBLOCK = is_osx and 2 or 1
local HELD = { M.INT, M.TERM, M.HUP }

-- Larger than any sigset_t (4 bytes on macOS, 128 on Linux)
local function new_set() return ffi.new("uint8_t[256]") end

local set = new_set()
ffi.C.sigemptyset(set)
for _, s in ipairs(HELD) do ffi.C.sigaddset(set, s) end

function M.hold() ffi.C.sigprocmask(SIG_BLOCK, set, nil) end
function M.release() ffi.C.sigprocmask(SIG_UNBLOCK, set, nil) end

-- The number of a held signal that has arrived, or nil.
function M.pending()
  local got = new_set()
  if ffi.C.sigpending(got) ~= 0 then return nil end
  for _, s in ipairs(HELD) do
    if ffi.C.sigismember(got, s) == 1 then return s end
  end
  return nil
end

return M
