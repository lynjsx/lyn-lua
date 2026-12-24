-- For tests that need the real thing: `lynlua serve` in a process of its own, and requests sent over TCP byte for byte.
local ffi = require("ffi")
local bit = require("bit")
local T = require("harness")
local DevServer = require("lyn.http.dev_server")
local Process = require("lyn.util.process")
local fs = require("lyn.util.fs")

pcall(ffi.cdef, "int connect(int sockfd, const void *addr, uint32_t addrlen);")
pcall(ffi.cdef, "long recv(int sockfd, void *buf, size_t len, int flags);")

local M = {}

-- A port nothing listens on now: from LYN_TEST_PORT_BASE + 60 on, or any
local next_port = 0
function M.free_port()
  local base = tonumber(os.getenv("LYN_TEST_PORT_BASE") or "")
  for _ = 1, 100 do
    next_port = next_port + 1
    local server = DevServer.new({}, { host = "127.0.0.1", port = base and base + 60 + next_port % 100 or 0, quiet = true })
    local ok, port = pcall(server.bind, server)
    server:stop()
    if ok then return port end
  end
  error("no free port")
end

-- A connection to ip:port on which these bytes were sent: { read(seconds, text) = what came until it was closed, this
-- text was there or the time was over; closed; close() }. nil when nothing listens there.
function M.open(ip, port, bytes)
  local fd = ffi.C.socket(2, 1, 0)
  local addr
  if ffi.os == "OSX" then
    addr = ffi.new("struct lyn_sockaddr_in_osx")
    addr.sin_len = ffi.sizeof(addr)
  else
    addr = ffi.new("struct lyn_sockaddr_in_linux")
  end
  addr.sin_family = 2
  addr.sin_port = bit.rshift(bit.bswap(port), 16)
  addr.sin_addr.s_addr = ffi.C.inet_addr(ip)
  if ffi.C.connect(fd, addr, ffi.sizeof(addr)) ~= 0 then
    ffi.C.close(fd)
    return nil
  end
  ffi.C.send(fd, bytes, #bytes, 0)
  local out, poll, buf = {}, ffi.new("struct lyn_pollfd[1]"), ffi.new("uint8_t[65536]")
  local self = { closed = false }
  poll[0].fd, poll[0].events = fd, 1
  function self.read(seconds, text)
    local deadline = fs.hrtime_ms() + seconds * 1000
    while not self.closed and not (text and table.concat(out):find(text, 1, true)) do
      local left = deadline - fs.hrtime_ms()
      if ffi.C.poll(poll, 1, math.max(0, math.min(100, left))) > 0 then
        local n = tonumber(ffi.C.recv(fd, buf, 65536, 0))
        if n > 0 then out[#out + 1] = ffi.string(buf, n) else self.closed = true end
      elseif left <= 0 then
        break
      end
    end
    return table.concat(out)
  end
  function self.close() ffi.C.close(fd) end
  return self
end

-- Everything a server at ip:port answers to these bytes until it closes the connection, or nil when none listens
function M.exchange(ip, port, bytes, seconds)
  local connection = M.open(ip, port, bytes)
  if not connection then return nil end
  local answer = connection.read(seconds or 15)
  connection.close()
  return answer
end

-- The status of a request with these header lines, sent as they are
function M.status(ip, port, method_and_path, ...)
  local answer = M.exchange(ip, port, method_and_path .. " HTTP/1.1\r\n" .. table.concat({ ... }, "\r\n") .. "\r\nConnection: close\r\n\r\n")
  return tonumber((answer or ""):match("^HTTP/1%.1 (%d+)")), answer
end

-- This computer's address in its network, or nil when it is in none
function M.lan_address()
  local p = io.popen("(ifconfig -a || ip -4 addr) 2>/dev/null")
  local out = p:read("*a")
  p:close()
  for ip in out:gmatch("inet %a*:?(%d+%.%d+%.%d+%.%d+)") do
    if not ip:find("^127%.") and not ip:find("^169%.254%.") then return ip end
  end
  return nil
end

-- Runs `lynlua` with these arguments in a folder, apart from this process: { pid, output(), stop(), wait(seconds) }.
-- With opts.port it is a server: returns when that answers, or raises.
function M.lynlua(dir, args, opts)
  opts = opts or {}
  local log = fs.join(fs.mkdtemp("lyn-serve"), "out")
  local env = { PATH = os.getenv("PATH"), HOME = dir, TMPDIR = os.getenv("TMPDIR"), LYN_SQLITE_LIB = os.getenv("LYN_SQLITE_LIB") }
  for k, v in pairs(opts.env or {}) do env[k] = v end
  local argv = { "sh", "-c", 'cd "$0" && exec "$@"', dir, Process.luajit(), fs.join(fs.realpath(T.root), "bin", "lynlua") }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  local self = { pid = Process.spawn_apart(argv, { env = env, stdout = log, stderr = log .. ".err" }) }
  function self.output() return (fs.read_file(log) or "") .. (fs.read_file(log .. ".err") or "") end
  local over, code
  function self.wait(seconds)
    local deadline = fs.hrtime_ms() + (seconds or 0) * 1000
    repeat
      if not over then code = Process.exited(self.pid); over = code ~= nil end
      if over then return code end
      fs.sleep_ms(20)
    until fs.hrtime_ms() > deadline
    return nil
  end
  function self.stop()
    if not over then
      Process.kill_group(self.pid)
      self.wait(5)
    end
    fs.rm_rf(fs.dirname(log))
  end
  if opts.port then
    local deadline = fs.hrtime_ms() + 20000
    while not M.exchange("127.0.0.1", opts.port, "GET /_lyn/none HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n") do
      if self.wait(0) or fs.hrtime_ms() > deadline then
        local said = self.output()
        self.stop()
        error("lynlua " .. table.concat(args, " ") .. " did not start: " .. said, 0)
      end
      fs.sleep_ms(50)
    end
  end
  return self
end

return M
