-- Zero-dependency POSIX filesystem, env, process, clock, and file-locking utilities via LuaJIT FFI.
local ffi = require("ffi")
local bit = require("bit")

local M = {}

local is_osx = jit and jit.os == "OSX"
local is_arm64 = jit and jit.arch == "arm64"

pcall(ffi.cdef, [[
  int stat(const char *path, uint8_t *buf);
  int lstat(const char *path, uint8_t *buf);
  int mkdir(const char *path, uint32_t mode);
  int rmdir(const char *path);
  int unlink(const char *path);
  int rename(const char *oldpath, const char *newpath);
  int chmod(const char *path, uint32_t mode);
  char *realpath(const char *path, char *resolved_path);
  char *getcwd(char *buf, size_t size);
  int setenv(const char *name, const char *value, int overwrite);
  int unsetenv(const char *name);
  char *getenv(const char *name);
  int getpid(void);
  uint32_t geteuid(void);
  void *opendir(const char *name);
  uint8_t *readdir(void *dirp);
  int closedir(void *dirp);
  int open(const char *pathname, int flags, ...);
  int close(int fd);
  long write(int fd, const void *buf, size_t count);
  int __xstat(int ver, const char *path, uint8_t *buf);
  int __lxstat(int ver, const char *path, uint8_t *buf);
  int flock(int fd, int operation);
  int gethostname(char *name, size_t len);
  struct lyn_timeval { long tv_sec; int tv_usec; };
  int gettimeofday(struct lyn_timeval *tv, void *tz);
  int utimes(const char *filename, const struct lyn_timeval times[2]);
  int usleep(uint32_t usec);
  void free(void *ptr);
]])

-- Stat field offsets verified per platform ABI
local STAT_MODE_OFF, STAT_MTIME_OFF, STAT_SIZE_OFF, DIRENT_NAME_OFF
local O_CREAT, O_RDWR, LOCK_EX, LOCK_NB, LOCK_UN
local O_WRONLY, O_EXCL, O_NOFOLLOW = 1, nil, nil
local O_CLOEXEC = is_osx and 0x1000000 or 0x80000 -- (a program that is started doesn't get the file, nor its lock)
local STAT_UID_OFF = is_osx and 16 or is_arm64 and 24 or 28
local STAT_VER = 0
if is_osx then
  O_EXCL, O_NOFOLLOW = 0x800, 0x100
  STAT_MODE_OFF = 4
  STAT_MTIME_OFF = 48
  STAT_SIZE_OFF = 96
  DIRENT_NAME_OFF = 21
  O_CREAT = 512
  O_RDWR = 2
  LOCK_EX = 2
  LOCK_NB = 4
  LOCK_UN = 8
elseif is_arm64 then
  -- Linux arm64 generic struct stat
  O_EXCL, O_NOFOLLOW = 0x80, 0x8000
  STAT_VER = 0
  STAT_MODE_OFF = 16
  STAT_SIZE_OFF = 48
  STAT_MTIME_OFF = 88
  DIRENT_NAME_OFF = 19
  O_CREAT = 64
  O_RDWR = 2
  LOCK_EX = 2
  LOCK_NB = 4
  LOCK_UN = 8
else
  -- Linux x86_64 struct stat
  O_EXCL, O_NOFOLLOW = 0x80, 0x20000
  STAT_VER = 1
  STAT_MODE_OFF = 24
  STAT_SIZE_OFF = 48
  STAT_MTIME_OFF = 88
  DIRENT_NAME_OFF = 19
  O_CREAT = 64
  O_RDWR = 2
  LOCK_EX = 2
  LOCK_NB = 4
  LOCK_UN = 8
end

local S_IFMT = 0xF000
local S_IFDIR = 0x4000
local S_IFREG = 0x8000
local S_IFLNK = 0xA000

-- glibc before 2.33 exports no stat/lstat symbols, only __xstat/__lxstat (ubuntu 20.04, older distros).
local stat_fn, lstat_fn
do
  local ok_stat = pcall(function() return ffi.C.stat end)
  local ok_lstat = pcall(function() return ffi.C.lstat end)
  if ok_stat and ok_lstat then
    stat_fn, lstat_fn = ffi.C.stat, ffi.C.lstat
  else
    local ok_x = pcall(function() return ffi.C.__xstat end)
    if not ok_x then error("lyn.util.fs: neither stat() nor __xstat() is available in this C library") end
    stat_fn = function(p, buf) return ffi.C.__xstat(STAT_VER, p, buf) end
    lstat_fn = function(p, buf) return ffi.C.__lxstat(STAT_VER, p, buf) end
  end
end

local function read_stat(fn, path)
  if type(path) ~= "string" or path == "" then return nil end
  local buf = ffi.new("uint8_t[256]")
  if fn(path, buf) ~= 0 then return nil end
  local mode = is_osx and tonumber(ffi.cast("uint16_t*", buf + STAT_MODE_OFF)[0])
    or tonumber(ffi.cast("uint32_t*", buf + STAT_MODE_OFF)[0])
  local mtime = tonumber(ffi.cast("int64_t*", buf + STAT_MTIME_OFF)[0])
  local size = tonumber(ffi.cast("int64_t*", buf + STAT_SIZE_OFF)[0])
  local ftype = bit.band(mode, S_IFMT)
  return {
    id = ffi.string(buf, 4) .. ffi.string(buf + 8, 8), -- its device and inode: another file at this path has another one
    mode = mode,
    uid = tonumber(ffi.cast("uint32_t*", buf + STAT_UID_OFF)[0]),
    size = size,
    mtime = mtime,
    is_dir = ftype == S_IFDIR,
    is_file = ftype == S_IFREG,
    is_symlink = ftype == S_IFLNK,
  }
end

function M.stat(path)
  return read_stat(stat_fn, path)
end

function M.lstat(path)
  return read_stat(lstat_fn, path)
end

function M.exists(path)
  return M.stat(path) ~= nil
end

function M.is_file(path)
  local st = M.stat(path)
  return st ~= nil and st.is_file
end

function M.is_dir(path)
  local st = M.stat(path)
  return st ~= nil and st.is_dir
end

function M.is_symlink(path)
  local st = M.lstat(path)
  return st ~= nil and st.is_symlink
end

function M.realpath(path)
  if type(path) ~= "string" or path == "" then return nil end
  local ptr = ffi.C.realpath(path, nil)
  if ptr == nil then return nil end
  local res = ffi.string(ptr)
  ffi.C.free(ptr)
  return res
end

function M.getcwd()
  local buf = ffi.new("char[4096]")
  local ptr = ffi.C.getcwd(buf, 4096)
  if ptr == nil then return "." end
  return ffi.string(ptr)
end
M.cwd = M.getcwd

function M.getpid()
  return tonumber(ffi.C.getpid())
end

function M.getenv(key)
  local ptr = ffi.C.getenv(tostring(key))
  if ptr == nil then return nil end
  return ffi.string(ptr)
end

function M.setenv(key, value)
  if value == nil then
    return M.unsetenv(key)
  end
  return ffi.C.setenv(tostring(key), tostring(value), 1) == 0
end

function M.unsetenv(key)
  return ffi.C.unsetenv(tostring(key)) == 0
end

-- The name of this computer
function M.host_name()
  local buf = ffi.new("char[256]")
  return ffi.C.gethostname(buf, 255) == 0 and ffi.string(buf) or ""
end

-- A folder that only this user can open: made with its parents when it isn't there, its rights corrected when others
-- could. false when it can't be, or is a link or somebody else's.
function M.own_folder(path)
  if not M.lstat(path) then
    M.mkdir_p(M.dirname(path))
    ffi.C.mkdir(path, 0x1C0) -- 0700
  end
  local st = M.lstat(path)
  if not st or not st.is_dir or st.uid ~= ffi.C.geteuid() then return false end
  return bit.band(st.mode, 0x3F) == 0 or M.chmod(path, 0x1C0)
end

function M.hrtime_ms()
  local tv = ffi.new("struct lyn_timeval")
  ffi.C.gettimeofday(tv, nil)
  return tonumber(tv.tv_sec) * 1000.0 + tonumber(tv.tv_usec) / 1000.0
end

function M.sleep_ms(ms)
  if ms and ms > 0 then
    ffi.C.usleep(math.floor(ms * 1000))
  end
end

function M.touch(path, mtime)
  if not M.exists(path) then
    M.write_file(path, "")
  end
  local ts = mtime or os.time()
  local tv = ffi.new("struct lyn_timeval[2]")
  tv[0].tv_sec = ts; tv[0].tv_usec = 0
  tv[1].tv_sec = ts; tv[1].tv_usec = 0
  return ffi.C.utimes(path, tv) == 0
end

function M.chmod(path, mode)
  return ffi.C.chmod(path, mode) == 0
end

-- Path manipulation
function M.normalize(path)
  if type(path) ~= "string" or path == "" then return "." end
  local is_abs = path:sub(1, 1) == "/"
  local parts = {}
  for seg in path:gmatch("[^/\\]+") do
    if seg == ".." then
      if #parts > 0 and parts[#parts] ~= ".." then
        parts[#parts] = nil
      elseif not is_abs then
        parts[#parts + 1] = ".."
      end
    elseif seg ~= "." and seg ~= "" then
      parts[#parts + 1] = seg
    end
  end
  local res = table.concat(parts, "/")
  if is_abs then return "/" .. res end
  return res ~= "" and res or "."
end

function M.join(...)
  local parts = { ... }
  local clean = {}
  for i = 1, #parts do
    local p = parts[i]
    if type(p) == "string" and p ~= "" then
      if #clean == 0 then
        clean[#clean + 1] = p
      else
        clean[#clean + 1] = p:gsub("^[/\\]+", "")
      end
    end
  end
  if #clean == 0 then return "" end
  return M.normalize(table.concat(clean, "/"))
end

function M.dirname(path)
  local norm = M.normalize(path)
  if norm == "/" then return "/" end
  local dir = norm:match("^(.*)/[^/]+$")
  if not dir then return "." end
  return dir == "" and "/" or dir
end

function M.basename(path, ext)
  local norm = M.normalize(path)
  local base = norm:match("([^/]+)$") or norm
  if ext and ext ~= "" and base:sub(-#ext) == ext then
    base = base:sub(1, -#ext - 1)
  end
  return base
end

function M.extname(path)
  local base = M.basename(path)
  return base:match("(%.[^%.]+)$") or ""
end

function M.relpath(path, base)
  local rp = M.realpath(path) or M.normalize(path)
  local rb = M.realpath(base) or M.normalize(base)
  if rb:sub(-1) ~= "/" then rb = rb .. "/" end
  if rp:sub(1, #rb) == rb then
    return rp:sub(#rb + 1)
  end
  return rp
end

function M.mkdir(path, mode)
  return ffi.C.mkdir(path, mode or 0x1ED) == 0 -- 0755
end

function M.mkdir_p(path, mode)
  if type(path) ~= "string" or path == "" then return false end
  if M.is_dir(path) then return true end
  local parent = M.dirname(path)
  if parent ~= path and parent ~= "." and not M.is_dir(parent) then
    M.mkdir_p(parent, mode)
  end
  ffi.C.mkdir(path, mode or 0x1ED)
  return M.is_dir(path)
end

function M.read_file(path)
  local fh, err = io.open(path, "rb")
  if not fh then return nil, err end
  local content = fh:read("*a")
  fh:close()
  return content, nil
end

function M.write_file(path, content)
  local dir = M.dirname(path)
  if dir and dir ~= "." and dir ~= "/" and not M.is_dir(dir) then
    M.mkdir_p(dir)
  end
  local fh, err = io.open(path, "wb")
  if not fh then return false, err end
  fh:write(content or "")
  fh:close()
  return true, nil
end

function M.append_file(path, content)
  local dir = M.dirname(path)
  if dir and dir ~= "." and dir ~= "/" and not M.is_dir(dir) then
    M.mkdir_p(dir)
  end
  local fh, err = io.open(path, "ab")
  if not fh then return false, err end
  fh:write(content or "")
  fh:close()
  return true, nil
end

-- Creates a NEW file with `mode` (O_CREAT|O_EXCL|O_NOFOLLOW: never follows or reuses an existing path or link)
-- and writes `content`. The mode is set at creation, so the file is never readable by others, even briefly.
function M.write_new_file(path, content, mode)
  content = tostring(content or "")
  local fd = ffi.C.open(path, bit.bor(O_WRONLY, O_CREAT, O_EXCL, O_NOFOLLOW), ffi.cast("int", mode or 0x1A4))
  if fd < 0 then return false, "Cannot create " .. path .. " (exists or not writable)" end
  local off, len = 0, #content
  local buf = ffi.cast("const char*", content)
  while off < len do
    local n = tonumber(ffi.C.write(fd, buf + off, len - off))
    if n <= 0 then
      ffi.C.close(fd)
      ffi.C.unlink(path)
      return false, "Write failed: " .. path
    end
    off = off + n
  end
  ffi.C.close(fd)
  if mode then M.chmod(path, mode) end -- the umask may have cleared bits the caller asked for
  return true, nil
end

local atomic_counter = 0
function M.write_atomic(path, content, mode, dir_mode)
  local dir = M.dirname(path)
  if dir and dir ~= "." and dir ~= "/" and not M.is_dir(dir) then
    M.mkdir_p(dir, dir_mode)
  end
  local ok, err, tmp
  for _ = 1, 5 do
    atomic_counter = atomic_counter + 1
    tmp = string.format("%s.%d.%d.%d.tmp", path, M.getpid(), math.floor(M.hrtime_ms() * 1000), atomic_counter)
    ok, err = M.write_new_file(tmp, content, mode)
    if ok then break end
  end
  if not ok then return false, err end
  if ffi.C.rename(tmp, path) ~= 0 then
    ffi.C.unlink(tmp)
    return false, "Failed to rename temp file to " .. path
  end
  return true, nil
end

-- Framework-owned private data (sessions, rate limits, revocations, caches, storage): file 0600 in a 0700 dir (H-30).
M.PRIVATE_FILE_MODE = 0x180 -- 0600
M.PRIVATE_DIR_MODE = 0x1C0  -- 0700

function M.write_private(path, content)
  return M.write_atomic(path, content, M.PRIVATE_FILE_MODE, M.PRIVATE_DIR_MODE)
end

function M.mkdir_private(path)
  return M.mkdir_p(path, M.PRIVATE_DIR_MODE)
end

function M.remove(path)
  local st = M.lstat(path)
  if not st then return false end
  if st.is_dir then
    return ffi.C.rmdir(path) == 0
  end
  return ffi.C.unlink(path) == 0
end

function M.list_dir(path)
  local dirp = ffi.C.opendir(path)
  if dirp == nil then return {} end
  local entries = {}
  while true do
    local ent = ffi.C.readdir(dirp)
    if ent == nil then break end
    local name = ffi.string(ent + DIRENT_NAME_OFF)
    if name ~= "." and name ~= ".." then
      entries[#entries + 1] = name
    end
  end
  ffi.C.closedir(dirp)
  table.sort(entries)
  return entries
end

function M.readdir(path)
  local out = {}
  for _, name in ipairs(M.list_dir(path)) do
    out[#out + 1] = { name = name }
  end
  return out
end

function M.rm_rf(path)
  local st = M.lstat(path)
  if not st then return true end
  if st.is_dir then
    for _, name in ipairs(M.list_dir(path)) do
      M.rm_rf(path .. "/" .. name)
    end
    return ffi.C.rmdir(path) == 0
  end
  return ffi.C.unlink(path) == 0
end

function M.walk(root, opts)
  local pred = nil
  if type(opts) == "function" then
    pred = opts
    opts = {}
  end
  opts = opts or {}
  local skip = opts.skip_dirs or { node_modules = true, vendor = true, [".git"] = true, storage = true, [".lyn-cache"] = true }
  local exts = opts.extensions -- table like { lynl = true }
  local max_files = opts.max_files or 5000
  local out = {}

  local function recurse(dir)
    if #out >= max_files then return end
    for _, name in ipairs(M.list_dir(dir)) do
      if #out >= max_files then return end
      local full = dir .. "/" .. name
      local st = M.stat(full)
      if st then
        if st.is_dir then
          if not skip[name] then
            recurse(full)
          end
        elseif st.is_file then
          if pred then
            if pred(full) then out[#out + 1] = full end
          elseif not exts then
            out[#out + 1] = full
          else
            local ext = M.extname(name):sub(2):lower()
            if exts[ext] then
              out[#out + 1] = full
            end
          end
        end
      end
    end
  end

  if M.is_dir(root) then
    recurse(root)
  end
  return out
end

function M.temp_dir()
  local d = M.getenv("TMPDIR") or M.getenv("TEMP") or "/tmp"
  return d:gsub("/+$", "")
end

-- A new private (0700) directory with an unpredictable name; never reuses an existing path (shared /tmp).
function M.mkdtemp(prefix)
  local crypto = require("lyn.util.crypto")
  local base = M.temp_dir()
  for _ = 1, 10 do
    local path = string.format("%s/%s-%d-%s", base, prefix or "lyn", M.getpid(), crypto.random_hex(8))
    if ffi.C.mkdir(path, 0x1C0) == 0 then return path end
  end
  error("mkdtemp: could not create a directory in " .. base)
end

-- Non-blocking POSIX advisory file lock (for RateLimiter & Schedule overlap protection). nil when another has it; nil
-- and true when there can be no lock, because the file can't be opened.
function M.flock_try(path)
  local dir = M.dirname(path)
  if dir and dir ~= "." then M.mkdir_p(dir) end
  local fd = ffi.C.open(path, bit.bor(O_CREAT, O_RDWR, O_CLOEXEC), ffi.cast("int", 0x180)) -- 0600
  if fd < 0 then return nil, true end
  if ffi.C.flock(fd, bit.bor(LOCK_EX, LOCK_NB)) ~= 0 then
    ffi.C.close(fd)
    return nil
  end
  return fd
end

function M.flock_lock(path)
  local dir = M.dirname(path)
  if dir and dir ~= "." then M.mkdir_p(dir) end
  local fd = ffi.C.open(path, bit.bor(O_CREAT, O_RDWR, O_CLOEXEC), ffi.cast("int", 0x180))
  if fd < 0 then return nil end
  if ffi.C.flock(fd, LOCK_EX) ~= 0 then
    ffi.C.close(fd)
    return nil
  end
  return fd
end

-- The same, tried again for at most `ms`
function M.flock_within(path, ms)
  local fd = M.flock_try(path)
  local till = M.hrtime_ms() + ms
  while not fd and M.hrtime_ms() < till and M.is_dir(M.dirname(path)) do
    M.sleep_ms(5)
    fd = M.flock_try(path)
  end
  return fd
end

-- A new file (0600) that this process holds locked until flock_unlock() or its end; empty until the lock is there. nil
-- when it can't be made.
function M.flock_new(path)
  local fd = ffi.C.open(path, bit.bor(O_WRONLY, O_CREAT, O_EXCL, O_NOFOLLOW, O_CLOEXEC), ffi.cast("int", 0x180))
  if fd < 0 then return nil end
  ffi.C.flock(fd, LOCK_EX)
  ffi.C.write(fd, "1", 1)
  return fd
end

-- Whether another process, or another file handle, holds a lock on this file; nil when it can't be told: there is no
-- such file, or the disk knows no locks
function M.is_locked(path)
  local fd = ffi.C.open(path, bit.bor(O_NOFOLLOW, O_CLOEXEC))
  if fd < 0 then return nil end
  local free = ffi.C.flock(fd, bit.bor(1, LOCK_NB)) == 0 -- 1: LOCK_SH, so that two who look don't see each other
  local held = not free and ffi.errno() == (is_osx and 35 or 11) -- EWOULDBLOCK
  ffi.C.close(fd)
  if free then return false end
  return held or nil
end

function M.flock_unlock(fd)
  if not fd or fd < 0 then return end
  ffi.C.flock(fd, LOCK_UN)
  ffi.C.close(fd)
end

return M
