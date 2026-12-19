-- A small blocking Redis client over a TCP socket (LuaJIT FFI), with the RESP2 codec of lyn.live.redis_transport.
-- One connection, opened on first use and opened again when it broke. Every wait has a deadline, so a Redis that
-- hangs costs a request at most `timeout_ms`. No TLS: keep Redis on this machine or a private network.
-- Under OpenResty this blocks the worker while it waits; pass `executor` (lua-resty-redis) there.
local ffi = require("ffi")
local bit = require("bit")
local Resp = require("lyn.live.redis_transport")
local fs = require("lyn.util.fs")
require("lyn.http.outbound")    -- declares getaddrinfo()
require("lyn.http.dev_server")  -- declares the socket functions

pcall(ffi.cdef, "int connect(int sockfd, const void *addr, uint32_t addrlen);")
pcall(ffi.cdef, "int getsockopt(int sockfd, int level, int optname, void *optval, uint32_t *optlen);")

local is_osx = jit and jit.os == "OSX"
local AI_T = is_osx and "struct lyn_addrinfo_bsd" or "struct lyn_addrinfo_linux"
local SOL_SOCKET = is_osx and 0xffff or 1
local SO_ERROR = is_osx and 0x1007 or 4
local SO_NOSIGPIPE = 0x1022
local SEND_FLAGS = is_osx and 0 or 0x4000 -- MSG_NOSIGNAL
local O_NONBLOCK = is_osx and 4 or 2048
local EINTR, EINPROGRESS = 4, is_osx and 36 or 115
local POLLIN, POLLOUT = 1, 4

local M = {}
M.__index = M

M.MAX_REPLY_BYTES = 64 * 1048576

-- opts: { host, port, username, password, db, timeout_ms, executor = fn(cmd, ...) }
function M.new(opts)
  opts = opts or {}
  return setmetatable({
    host = opts.host or "127.0.0.1",
    port = tonumber(opts.port) or 6379,
    username = opts.username,
    password = opts.password,
    db = tonumber(opts.db) or 0,
    timeout_ms = tonumber(opts.timeout_ms) or 1000,
    executor = opts.executor,
    fd = nil,
  }, M)
end

local function wait_for(fd, events, deadline)
  local p = ffi.new("struct lyn_pollfd[1]")
  while true do
    local left = deadline - fs.hrtime_ms()
    if left <= 0 then return false end
    p[0].fd, p[0].events, p[0].revents = fd, events, 0
    local n = ffi.C.poll(p, 1, math.ceil(left))
    if n > 0 then return true end
    if n == 0 or ffi.errno() ~= EINTR then return false end
  end
end

function M:close()
  if self.fd then ffi.C.close(self.fd) end
  self.fd = nil
end

local function open_socket(ai, deadline)
  local fd = ffi.C.socket(ai.ai_family, 1, 0)
  if fd < 0 then return nil end
  ffi.C.fcntl(fd, 2, ffi.cast("int", 1)) -- FD_CLOEXEC
  ffi.C.fcntl(fd, 4, ffi.cast("int", bit.bor(ffi.C.fcntl(fd, 3, ffi.cast("int", 0)), O_NONBLOCK)))
  if is_osx then
    ffi.C.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, ffi.new("int[1]", 1), 4)
  end
  local rc = ffi.C.connect(fd, ai.ai_addr, ai.ai_addrlen)
  if rc ~= 0 then
    local errno = ffi.errno()
    local failed = (errno ~= EINPROGRESS and errno ~= EINTR) or not wait_for(fd, POLLOUT, deadline)
    if not failed then
      local err, len = ffi.new("int[1]"), ffi.new("uint32_t[1]", 4)
      failed = ffi.C.getsockopt(fd, SOL_SOCKET, SO_ERROR, err, len) ~= 0 or err[0] ~= 0
    end
    if failed then
      ffi.C.close(fd)
      return nil
    end
  end
  return fd
end

function M:connect()
  local deadline = fs.hrtime_ms() + self.timeout_ms
  local hints = ffi.new(AI_T)
  hints.ai_socktype = 1
  local res = ffi.new("void*[1]")
  if ffi.C.getaddrinfo(self.host, tostring(self.port), hints, res) ~= 0 or res[0] == nil then
    return nil, "cannot resolve the Redis host " .. self.host
  end
  local ai = ffi.cast(AI_T .. "*", res[0])
  local fd
  while ai ~= nil and not fd do
    fd = open_socket(ai, deadline)
    ai = ai.ai_next
  end
  ffi.C.freeaddrinfo(res[0])
  if not fd then return nil, "cannot connect to Redis at " .. self.host .. ":" .. self.port end
  self.fd = fd
  if self.password and self.password ~= "" then
    local _, err
    if self.username and self.username ~= "" then
      _, err = self:roundtrip("AUTH", self.username, self.password)
    else
      _, err = self:roundtrip("AUTH", self.password)
    end
    if err then
      self:close()
      return nil, "Redis refused the username or password" -- (its reply could repeat them)
    end
  end
  if self.db ~= 0 then
    local _, err = self:roundtrip("SELECT", self.db)
    if err then
      self:close()
      return nil, "Redis: " .. err
    end
  end
  return true
end

-- One command on the open connection. Returns value, error, broken (the connection can't be used any more).
function M:roundtrip(...)
  local deadline = fs.hrtime_ms() + self.timeout_ms
  local data = Resp.encode_command(...)
  local ptr, off = ffi.cast("const char*", data), 0
  while off < #data do
    local n = tonumber(ffi.C.send(self.fd, ptr + off, #data - off, SEND_FLAGS))
    if n > 0 then
      off = off + n
    else
      local e = ffi.errno()
      if n < 0 and (e == 35 or e == 11) then
        if not wait_for(self.fd, POLLOUT, deadline) then return nil, "Redis timed out", true end
      elseif not (n < 0 and e == EINTR) then
        return nil, "the connection to Redis broke", true
      end
    end
  end

  local buf = ffi.new("uint8_t[65536]")
  local chunks, size, need = {}, 0, 0
  while true do
    local n = tonumber(ffi.C.recv(self.fd, buf, 65536, 0))
    if n > 0 then
      chunks[#chunks + 1] = ffi.string(buf, n)
      size = size + n
      if size > M.MAX_REPLY_BYTES then return nil, "Redis sent more than " .. M.MAX_REPLY_BYTES .. " bytes", true end
      if size >= need then
        local all = table.concat(chunks)
        chunks = { all }
        local value, next_pos, err = Resp.decode_reply(all)
        if err ~= "incomplete" then
          -- More than one reply, or bytes that aren't RESP: what follows can't be matched to a command any more
          local broken = next_pos ~= #all + 1 or (err ~= nil and err:find("^invalid RESP") ~= nil)
          return value, err, broken
        end
        local len = all:match("^%$(%d+)\r\n") -- a long value: no need to look again before it is all here
        if len then need = #len + 5 + tonumber(len) end
      end
    elseif n == 0 then
      return nil, "Redis closed the connection", true
    else
      local e = ffi.errno()
      if e == 35 or e == 11 then
        if not wait_for(self.fd, POLLIN, deadline) then return nil, "Redis timed out", true end
      elseif e ~= EINTR then
        return nil, "the connection to Redis broke", true
      end
    end
  end
end

-- command("SET", key, value, ...) -> value or nil, error. A connection that was open before and turns out to be
-- broken (Redis restarted, an idle timeout) is opened again once: only for commands that may run twice.
function M:command(...)
  if self.executor then return self.executor(...) end
  for attempt = 1, 2 do
    local reused = self.fd ~= nil
    if not reused then
      local ok, err = self:connect()
      if not ok then return nil, err, true end
    end
    local value, err, broken = self:roundtrip(...)
    if not broken then return value, err end
    self:close()
    if not reused or attempt == 2 or err == "Redis timed out" then
      if err == nil then err = "unexpected data from Redis" end
      return nil, err, true
    end
  end
end

return M
