-- Zero-dependency native LuaJIT FFI POSIX TCP HTTP/1.1 + concurrent non-blocking SSE server.
-- Natively pushes HMR file-change events over GET /_lyn/hmr (Accept: text/event-stream)
-- AND serves concurrent HTTP requests without needing any external Go proxy binary!
local ffi = require("ffi")
local bit = require("bit")
local Request = require("lyn.http.request")
local Response = require("lyn.http.response")
local Pipeline = require("lyn.http.pipeline")
local Process = require("lyn.util.process")
local Security = require("lyn.http.security")
local ServerRegistry = require("lyn.runtime.server_registry")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}
M.__index = M

local is_osx = jit and jit.os == "OSX"

pcall(ffi.cdef, [[
  struct lyn_in_addr { uint32_t s_addr; };
  struct lyn_sockaddr_in_osx {
    uint8_t sin_len;
    uint8_t sin_family;
    uint16_t sin_port;
    struct lyn_in_addr sin_addr;
    char sin_zero[8];
  };
  struct lyn_sockaddr_in_linux {
    uint16_t sin_family;
    uint16_t sin_port;
    struct lyn_in_addr sin_addr;
    char sin_zero[8];
  };
  struct lyn_pollfd {
    int fd;
    short events;
    short revents;
  };
  int socket(int domain, int type, int protocol);
  int setsockopt(int sockfd, int level, int optname, const void *optval, uint32_t optlen);
  int bind(int sockfd, const void *addr, uint32_t addrlen);
  int listen(int sockfd, int backlog);
  int accept(int sockfd, void *addr, uint32_t *addrlen);
  int getsockname(int sockfd, void *addr, uint32_t *addrlen);
  long recv(int sockfd, void *buf, size_t len, int flags);
  long send(int sockfd, const void *buf, size_t len, int flags);
  int fcntl(int fd, int cmd, ...);
  int poll(struct lyn_pollfd *fds, unsigned long nfds, int timeout);
  uint32_t inet_addr(const char *cp);
  char *inet_ntoa(struct lyn_in_addr in_addr);
  int close(int fd);
  int fork(void);
  void _exit(int status);
]])

local AF_INET = 2
local SOCK_STREAM = 1
local SOL_SOCKET = is_osx and 65535 or 1
local SO_REUSEADDR = is_osx and 4 or 2
local F_GETFL = 3
local F_SETFL = 4
local O_NONBLOCK = is_osx and 4 or 2048
local F_SETFD = 2
local FD_CLOEXEC = 1
-- A peer that resets its connection must not kill the process with SIGPIPE: macOS has a socket option for it, Linux
-- a send() flag. (SIGPIPE itself is left alone: child processes would inherit an ignored signal.)
local SO_NOSIGPIPE = 0x1022
local SEND_FLAGS = is_osx and 0 or 0x4000
local EINTR = 4
local EADDRINUSE = is_osx and 48 or 98
local POLLIN = 1
local POLLOUT = 4
local POLLERR = 8
local POLLHUP = 16

local function htons(port)
  return bit.bor(bit.lshift(bit.band(port, 0xFF), 8), bit.rshift(bit.band(port, 0xFF00), 8))
end

local function ntohs(port)
  return htons(port)
end

local function set_nonblock(fd)
  local flags = ffi.C.fcntl(fd, F_GETFL, ffi.cast("int", 0))
  if flags >= 0 then
    ffi.C.fcntl(fd, F_SETFL, ffi.cast("int", bit.bor(flags, O_NONBLOCK)))
  end
  ffi.C.fcntl(fd, F_SETFD, ffi.cast("int", FD_CLOEXEC)) -- child processes don't inherit client sockets
end

local function no_sigpipe(fd)
  if is_osx then
    local one = ffi.new("int[1]", 1)
    ffi.C.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, one, ffi.sizeof("int"))
  end
end

local function is_again(err) return err == 35 or err == 11 end -- EAGAIN / EWOULDBLOCK

-- Sends what the socket takes now. Returns the new offset, or nil when the connection is gone. Never waits.
local function send_some(fd, data, off)
  local ptr = ffi.cast("const char*", data)
  local total = #data
  while off < total do
    local n = tonumber(ffi.C.send(fd, ptr + off, total - off, SEND_FLAGS))
    if n > 0 then
      off = off + n
    elseif n < 0 then
      local err = ffi.errno()
      if is_again(err) then return off end
      if err ~= EINTR then return nil end
    else
      return nil
    end
  end
  return off
end

-- Limits (H-37). Time limits are in milliseconds.
M.MAX_HEADER_BYTES = 65536
M.MAX_HEADERS = 100
M.MAX_TARGET_BYTES = 8192     -- the request target (path and query)
M.MAX_CONNECTIONS = 200       -- all client connections together (macOS gives a process 256 files by default)
M.MAX_SSE_CLIENTS = 100       -- live and HMR streams together
M.MAX_SSE_PER_ADDRESS = 50   -- of those, for one client address (IPv6: one /64)
M.MAX_STREAM_BACKLOG = 1048576 -- unsent bytes a stream may have before it is dropped
M.IDLE_TIMEOUT_MS = 2000      -- a connection that sent nothing (browser preconnects)
M.HEADER_TIMEOUT_MS = 10000   -- the whole request head
M.BODY_IDLE_TIMEOUT_MS = 10000 -- between two pieces of a body
M.REQUEST_TIMEOUT_MS = 60000  -- the whole request
M.WRITE_IDLE_TIMEOUT_MS = 10000 -- a response whose reader takes nothing
M.MAX_MISSED = 1000           -- events a Live stream begins with
M.MAX_COPIES = 4              -- requests answered apart at a time (answer_apart)

-- Only one of these may be sent; the others are lists and are joined.
local SINGLE_HEADERS = {
  ["host"] = true, ["content-length"] = true, ["content-type"] = true, ["authorization"] = true, ["origin"] = true,
  ["referer"] = true, ["sec-fetch-site"] = true, ["x-csrf-token"] = true, ["x-lyn-rpc"] = true, ["x-lyn-hop"] = true,
  ["x-lyn-service-token"] = true,
}

-- Parses a request head (everything before the blank line, lines separated by CRLF). Strict: anything two HTTP
-- parsers could read differently is refused, so a proxy in front and this server always agree on where a request
-- ends. Returns { method, uri, headers, body_len } or nil, status, message.
function M.parse_head(head)
  if head:find("[%z\1-\8\11\12\14-\31\127]") then return nil, 400, "Control character in request head" end
  local lines = str.split(head, "\r\n")
  for i = 1, #lines do
    if lines[i]:find("[\r\n]") then return nil, 400, "Bare CR or LF in request head" end
  end
  local method, uri = lines[1]:match("^([A-Z]+) ([^%s]+) HTTP/1%.[01]$")
  if not method or #method > 20 then return nil, 400, "Malformed request line" end
  if #uri > M.MAX_TARGET_BYTES then return nil, 414, "URI Too Long" end
  if #lines - 1 > M.MAX_HEADERS then return nil, 431, "Too many request headers" end

  local headers = {}
  for i = 2, #lines do
    local colon = lines[i]:find(":", 1, true)
    local name = colon and lines[i]:sub(1, colon - 1):lower() or ""
    if not Security.is_token(name) then return nil, 400, "Malformed header line" end -- also folded lines and "Name :"
    local value = str.trim(lines[i]:sub(colon + 1))
    if headers[name] == nil then
      headers[name] = value
    elseif SINGLE_HEADERS[name] then
      return nil, 400, "Duplicate " .. name .. " header"
    else
      headers[name] = headers[name] .. (name == "cookie" and "; " or ", ") .. value
    end
  end

  local host = headers["host"]
  if host and host ~= "" and not host:find("^[%w.%-_:%[%]]+$") then return nil, 400, "Invalid Host header" end
  local cl = headers["content-length"]
  if headers["transfer-encoding"] then
    if cl then return nil, 400, "Both Transfer-Encoding and Content-Length" end
    return nil, 501, "Transfer-Encoding is not supported: send a Content-Length"
  end
  local body_len = 0
  if cl then
    if #cl > 15 or not cl:find("^%d+$") then return nil, 400, "Invalid Content-Length" end
    body_len = tonumber(cl)
  end
  return { method = method, uri = uri, headers = headers, body_len = body_len }
end

-- Parse raw HTTP/1.1 request bytes into a Request, or nil and "incomplete" / an error message.
function M.parse_http_request(raw, peer_ip)
  local hdr_end = raw:find("\r\n\r\n", 1, true)
  if not hdr_end then return nil, "incomplete" end
  local head, _, err = M.parse_head(raw:sub(1, hdr_end - 1))
  if not head then return nil, err end
  local body_start = hdr_end + 4
  if #raw - body_start + 1 < head.body_len then return nil, "incomplete" end
  return Request.new({
    method = head.method,
    uri = head.uri,
    headers = head.headers,
    body = raw:sub(body_start, body_start + head.body_len - 1),
    raw_peer = peer_ip or "", -- (nobody's address isn't this computer's)
  }), nil
end

function M.new(app, opts)
  opts = opts or {}
  return setmetatable({
    app = app,
    host = opts.host or "127.0.0.1",
    port = tonumber(opts.port) or 8080,
    quiet = opts.quiet == true,
    on_tick = opts.on_tick, -- called between requests (at least every 50 ms); true ends start()
    hmr_interval_ms = tonumber(opts.hmr_interval_ms) or 120,
    listen_fd = nil,
    bound_port = nil,
    running = false,
    pending_clients = {},  -- fd -> { fd, peer_ip, chunks, started_ms } (non-blocking HTTP read)
    writers = {},          -- fd -> { data, off, close, last_ms } (bytes a client hasn't taken yet)
    sse_clients = {},      -- fd -> { fd, last_ping_ms } (HMR)
    live_sse_clients = {}, -- fd -> { fd, channels = { [ch]=true }, last_ping_ms } (Live push)
    copies = {},           -- pid -> true: this process's copies that are still answering a request
    unsub_live = nil,
    last_fp = nil,
    last_scan_ms = 0,
  }, M)
end

function M:bind()
  local fd = ffi.C.socket(AF_INET, SOCK_STREAM, 0)
  assert(fd >= 0, "socket() failed")
  local opt = ffi.new("int[1]", 1)
  ffi.C.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, opt, ffi.sizeof("int"))

  local addr_type = is_osx and "struct lyn_sockaddr_in_osx" or "struct lyn_sockaddr_in_linux"
  local addr = ffi.new(addr_type)
  if is_osx then addr.sin_len = ffi.sizeof(addr_type) end
  addr.sin_family = AF_INET
  addr.sin_port = htons(self.port)
  local ip_str = (self.host == "localhost" or self.host == "") and "127.0.0.1" or self.host
  if not tostring(ip_str):find("^%d+%.%d+%.%d+%.%d+$") then
    ffi.C.close(fd)
    error("Cannot bind to '" .. str.log_safe(self.host, 200) .. "': give an IPv4 address of this computer, or localhost", 0)
  end
  addr.sin_addr.s_addr = ffi.C.inet_addr(ip_str)

  if ffi.C.bind(fd, addr, ffi.sizeof(addr_type)) ~= 0 then
    local errno = ffi.errno()
    ffi.C.close(fd)
    self.port_in_use = errno == EADDRINUSE
    error("Cannot bind to " .. self.host .. ":" .. tostring(self.port) .. " (errno " .. errno .. ")", 0)
  end
  assert(ffi.C.listen(fd, 64) == 0, "listen() failed")

  -- Discover actual bound port (supports port = 0 for ephemeral test ports!)
  local actual = ffi.new(addr_type)
  local alen = ffi.new("uint32_t[1]", ffi.sizeof(addr_type))
  ffi.C.getsockname(fd, actual, alen)
  self.bound_port = ntohs(actual.sin_port)
  self.listen_fd = fd
  set_nonblock(fd)
  no_sigpipe(fd)
  local Live = require("lyn.live.live")
  if self.unsub_live then self.unsub_live() end
  self.unsub_live = Live.on_publish(function(ev)
    self:broadcast_live(ev)
  end)
  Live.count_streams(function()
    local counts = {}
    for _, cl in pairs(self.live_sse_clients) do
      for channel in pairs(cl.channels) do counts[channel] = (counts[channel] or 0) + 1 end
    end
    return counts
  end)
  return self.bound_port
end

function M:close_client(fd)
  self.pending_clients[fd] = nil
  self.writers[fd] = nil
  self.sse_clients[fd] = nil
  self.live_sse_clients[fd] = nil
  ffi.C.close(fd)
end

-- Queues bytes for a client and sends what it takes now; the rest goes out as poll() reports the socket writable, so
-- a client that reads slowly (or not at all) holds up nobody else. close_after: close once everything is sent.
-- Returns false when the client is gone (it is closed then).
function M:write(fd, data, close_after)
  local w = self.writers[fd]
  if w then
    if #w.data - w.off + #data > M.MAX_STREAM_BACKLOG and not close_after then
      self:close_client(fd)
      return false
    end
    w.data = w.data:sub(w.off + 1) .. data
    w.off = 0
    w.close = w.close or close_after
    return true
  end
  local off = send_some(fd, data, 0)
  if not off then
    self:close_client(fd)
    return false
  end
  if off < #data then
    self.writers[fd] = { data = data, off = off, close = close_after, last_ms = fs.hrtime_ms() }
  elseif close_after then
    self:close_client(fd)
  end
  return true
end

function M:flush_writer(fd)
  local w = self.writers[fd]
  if not w then return end
  local off = send_some(fd, w.data, w.off)
  if not off then return self:close_client(fd) end
  if off > w.off then w.last_ms = fs.hrtime_ms() end
  w.off = off
  if off >= #w.data then
    self.writers[fd] = nil
    if w.close then self:close_client(fd) end
  end
end

local function count(t)
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n
end

function M:connection_count()
  local n = count(self.pending_clients) + count(self.sse_clients) + count(self.live_sse_clients)
  for fd in pairs(self.writers) do
    if not self.sse_clients[fd] and not self.live_sse_clients[fd] then n = n + 1 end
  end
  return n
end

-- Whether a stream for client address `ip` must wait: all slots taken, or the address has its share of them. This
-- machine is not counted per address (a proxy that isn't in trusted proxies makes every visitor look local).
function M:streams_full(ip)
  if count(self.sse_clients) + count(self.live_sse_clients) >= M.MAX_SSE_CLIENTS then return true end
  if not ip or Security.is_loopback(ip) then return false end
  local key, n = Security.limit_key(ip), 0
  for _, set in ipairs({ self.sse_clients, self.live_sse_clients }) do
    for _, cl in pairs(set) do
      if cl.ip and Security.limit_key(cl.ip) == key then n = n + 1 end
    end
  end
  return n >= M.MAX_SSE_PER_ADDRESS
end

function M:broadcast_live(ev)
  if not ev or not ev.channel or next(self.live_sse_clients) == nil then return end
  local msg = "id: " .. tostring(ev.id or 0) .. "\ndata: " .. json.encode(ev) .. "\n\n"
  local now = fs.hrtime_ms()
  for _, fd in ipairs(str.keys(self.live_sse_clients)) do
    local cl = self.live_sse_clients[fd]
    if cl.channels[ev.channel] and self:write(fd, msg) then cl.last_ping_ms = now end
  end
end

function M:broadcast_hmr(fp)
  local msg = "data: " .. json.encode(fp) .. "\n\n"
  local now = fs.hrtime_ms()
  for _, fd in ipairs(str.keys(self.sse_clients)) do
    local cl = self.sse_clients[fd]
    if self:write(fd, msg) then cl.last_ping_ms = now end
  end
end

function M:tick_hmr()
  local hmr = self.app:hmr()
  if not hmr or next(self.sse_clients) == nil then return end
  local now = fs.hrtime_ms()
  if now - self.last_scan_ms < self.hmr_interval_ms then return end
  self.last_scan_ms = now

  local fp = hmr:fingerprint()
  if self.last_fp and (fp.code ~= self.last_fp.code or fp.css ~= self.last_fp.css) then
    self.last_fp = fp
    self:broadcast_hmr(fp)
  else
    self.last_fp = fp
    -- Heartbeat every 15 seconds
    for _, fd in ipairs(str.keys(self.sse_clients)) do
      local cl = self.sse_clients[fd]
      if now - cl.last_ping_ms >= 15000 and self:write(fd, ": ping\n\n") then cl.last_ping_ms = now end
    end
  end
end

local function full_response()
  return Response.json({ ok = false, error = "Too many open streams" }, 503, { ["Retry-After"] = "5" })
end

-- Loads the session of a stream's request (read-only: nothing is saved) and says whether it may still read every
-- channel. A guard that raises an error denies.
local function may_stream(req, channels)
  local Session = require("lyn.auth.session")
  local Auth = require("lyn.auth.auth")
  local Permissions = require("lyn.permissions")
  local Live = require("lyn.live.live")
  Session.start_from_request(req)
  Auth.clear_cache()
  Permissions.clear_cache()
  local user = Auth.user()
  for _, ch in ipairs(channels) do
    if not Live.can_subscribe(ch, user) then return false, ch end
  end
  return true
end

-- may_stream behind the app's middlewares, as for every other request. Returns true, or false and the response.
local function open_stream(app, req, channels)
  local allowed = false
  may_stream(req, {}) -- the middlewares see the session of this request
  local res = Pipeline.run(req, app.middlewares or {}, function(r)
    local user = require("lyn.auth.auth").user()
    for _, ch in ipairs(channels) do
      if not require("lyn.live.live").can_subscribe(ch, user) then
        return Response.json({ ok = false, error = "Forbidden channel: " .. ch }, 403)
      end
    end
    allowed = true
    return Response.new(200, {}, "")
  end)
  if allowed and res.status == 200 then return true end
  return false, res
end

-- Lets the request on `cfd` be answered by a copy of this process while the server goes on with the others: for what
-- waits for another computer, such as Studio's Remote Library. true in the server, which is done with the request; false
-- in the copy, which answers it and ends (dispatch_guarded), and when there can't be a copy now.
function M:answer_apart(cfd)
  if count(self.copies) >= M.MAX_COPIES then return false end
  io.stdout:flush()
  io.stderr:flush()
  local pid = ffi.C.fork()
  if pid > 0 then self.copies[pid] = true end
  if pid ~= 0 then return pid > 0 end
  -- The others' connections are the server's: one that is open here too would not end when the server closes it
  self.is_copy = true
  for _, set in ipairs({ self.pending_clients, self.writers, self.sse_clients, self.live_sse_clients }) do
    for fd in pairs(set) do if fd ~= cfd then self:close_client(fd) end end
  end
  ffi.C.close(self.listen_fd)
  return false
end

-- The copy's end, when its answer is sent or nobody takes it. (_exit: the open files and databases are the server's.)
function M:finish_copy(cfd)
  local pfd = ffi.new("struct lyn_pollfd[1]")
  while self.writers[cfd] do
    pfd[0].fd, pfd[0].events = cfd, POLLOUT
    if ffi.C.poll(pfd, 1, M.WRITE_IDLE_TIMEOUT_MS) <= 0 then break end
    self:flush_writer(cfd)
  end
  ffi.C._exit(0)
end

function M:dispatch_request(cfd, req)
  -- The node of one service has no streams (App:handle refuses them)
  if require("lyn.service.mesh").is_isolated_service() then
    return self:write(cfd, self.app:handle(req):to_http_bytes(req.method == "HEAD"), true)
  end

  -- Push-first SSE upgrade for GET /_lyn/hmr (Accept: text/event-stream)
  local hmr = self.app:hmr()
  if hmr and req.method == "GET" and req.path == "/_lyn/hmr" and req:is_sse() then
    local studio = self.app:studio_panel()
    local refused = studio and (studio:refuse_request(req) or studio:refuse_peer(req))
    if not refused and self:streams_full(req.ip) then refused = full_response() end
    if refused then
      self:write(cfd, refused:to_http_bytes(false), true)
      return
    end
    local fp = hmr:fingerprint()
    self.last_fp = fp
    local init_hdr = "HTTP/1.1 200 OK\r\n"
      .. "Content-Type: text/event-stream; charset=utf-8\r\n"
      .. "Cache-Control: no-store\r\n"
      .. "X-Accel-Buffering: no\r\n"
      .. "X-Content-Type-Options: nosniff\r\n"
      .. "Connection: close\r\n\r\n"
      .. "retry: 1000\ndata: " .. json.encode(fp) .. "\n\n"
    if self:write(cfd, init_hdr) then
      self.sse_clients[cfd] = { fd = cfd, ip = req.ip, last_ping_ms = fs.hrtime_ms() }
    end
    return
  end

  -- Push-first SSE upgrade for GET /_lyn/live (Accept: text/event-stream)
  if req.method == "GET" and req.path == self.app.live_path and req:is_sse() then
    local Live = require("lyn.live.live")
    local raw_ch = req.query.channels or ""
    local channels = {}
    local ch_set = {}
    for ch in raw_ch:gmatch("[^,]+") do
      local t = str.trim(ch)
      if t ~= "" and not ch_set[t] then
        ch_set[t] = true
        channels[#channels + 1] = t
      end
    end
    if #channels == 0 or #channels > 32 then
      self:write(cfd, Response.json({ ok = false, error = "Specify between 1 and 32 channels" }, 400):to_http_bytes(false), true)
      return
    end
    local allowed, refusal = open_stream(self.app, req, channels)
    if not allowed then
      self:write(cfd, refusal:to_http_bytes(false), true)
      return
    end
    if self:streams_full(req.ip) then
      self:write(cfd, full_response():to_http_bytes(false), true)
      return
    end
    -- (a stream that is opened again repeats its address and says in the header how far it came)
    local since = math.max(str.decimal(req.query.since) or 0, str.decimal(req:header("last-event-id")) or 0)
    -- All that was missed: the stream goes on with what is new. A page that missed more than this gets the first of it
    -- and no stream: it asks for the rest bit by bit, and the server has time for the others in between.
    local res_data = Live.since(channels, since, 50)
    local more, from = res_data, since
    while #more.events >= 50 and #res_data.events < self.MAX_MISSED and more.cursor ~= from do
      from = more.cursor
      more = Live.since(channels, from, 50)
      for _, ev in ipairs(more.events) do res_data.events[#res_data.events + 1] = ev end
      res_data.cursor = more.cursor
    end
    local too_many = #more.events >= 50
    local chunks = {
      "HTTP/1.1 200 OK\r\n",
      "Content-Type: text/event-stream; charset=utf-8\r\n",
      "Cache-Control: no-store\r\n",
      "X-Accel-Buffering: no\r\n",
      "X-Content-Type-Options: nosniff\r\n",
      "Connection: close\r\n\r\n",
      "retry: 1000\n",
    }
    if #res_data.events == 0 then
      chunks[#chunks + 1] = ": cursor " .. tostring(res_data.cursor or since) .. "\n\n"
    else
      for _, ev in ipairs(res_data.events) do
        chunks[#chunks + 1] = "id: " .. tostring(ev.id) .. "\ndata: " .. json.encode(ev) .. "\n\n"
      end
    end
    if self:write(cfd, table.concat(chunks), too_many) and not too_many then
      self.live_sse_clients[cfd] = { fd = cfd, channels = ch_set, names = channels, req = req, ip = req.ip, last_ping_ms = fs.hrtime_ms() }
    end
    return
  end

  local apart = false
  req.apart = function()
    apart = self:answer_apart(cfd)
    req.in_copy = self.is_copy -- (it holds nobody up)
    return apart
  end
  local res = self.app:handle(req)
  if apart then return self:close_client(cfd) end
  self:write(cfd, res:to_http_bytes(req.method == "HEAD"), true)
end

-- dispatch_request, with an error in it answered with a 500: one bad request never stops the server.
function M:dispatch_guarded(cfd, req)
  local ok, err = pcall(self.dispatch_request, self, cfd, req)
  if not ok then self:answer_error(cfd, req, err) end
  if self.is_copy then self:finish_copy(cfd) end
end

function M:answer_error(cfd, req, err)
  ServerRegistry.report(err, req.method .. " " .. req.path)
  if not self.writers[cfd] and not self.sse_clients[cfd] and not self.live_sse_clients[cfd] then
    self:write(cfd, Response.json({ ok = false, error = "Internal Server Error" }, 500, { ["Cache-Control"] = "no-store" })
      :to_http_bytes(req.method == "HEAD"), true)
  end
end

function M:handle_client(cfd, peer_ip)
  set_nonblock(cfd)
  no_sigpipe(cfd)
  if self:connection_count() >= M.MAX_CONNECTIONS then
    -- Make room by dropping the connection that has waited longest for its request; else refuse the new one.
    local oldest
    for _, cl in pairs(self.pending_clients) do
      if not oldest or cl.started_ms < oldest.started_ms then oldest = cl end
    end
    if not oldest then
      ffi.C.close(cfd)
      return
    end
    self:close_client(oldest.fd)
  end
  local now = fs.hrtime_ms()
  self.pending_clients[cfd] = {
    fd = cfd,
    peer_ip = peer_ip or "",
    chunks = {},
    total = 0,
    started_ms = now,
    last_ms = now,
  }
  self:read_pending(cfd)
end

function M:reject(cfd, status, msg)
  self.pending_clients[cfd] = nil
  self:write(cfd, Response.json({ ok = false, error = msg }, status):to_http_bytes(false), true)
end

-- Reads what is available on a pending connection. The head is parsed once, when its blank line is in (at most
-- MAX_HEADER_BYTES); then the Content-Length is checked against the body limit and an over-limit request gets 413
-- before its body is read (H-06). Chunks are joined only when the whole request is in, so reading stays linear.
function M:read_pending(cfd)
  local cl = self.pending_clients[cfd]
  if not cl then return end
  local buf = ffi.new("uint8_t[16384]")
  while true do
    local n = tonumber(ffi.C.recv(cfd, buf, 16384, 0))
    if n > 0 then
      cl.chunks[#cl.chunks + 1] = ffi.string(buf, n)
      cl.total = cl.total + n
      cl.last_ms = fs.hrtime_ms()
      if not cl.need then
        local scan_from = math.max(1, cl.total - n - 3)
        local head = table.concat(cl.chunks)
        cl.chunks = { head }
        local hdr_end = head:find("\r\n\r\n", scan_from, true)
        if (hdr_end or #head) > M.MAX_HEADER_BYTES then
          return self:reject(cfd, 431, "Request Header Fields Too Large")
        end
        if hdr_end then
          local parsed, status, msg = M.parse_head(head:sub(1, hdr_end - 1))
          if not parsed then return self:reject(cfd, status, msg) end
          if parsed.body_len > Request.body_limit_for(parsed.headers["content-type"]) then
            return self:reject(cfd, 413, "Payload Too Large")
          end
          cl.need = hdr_end + 3 + parsed.body_len
          -- A client that asked whether to send its body (curl does past 1 MiB) gets its answer now rather than
          -- waiting a second for it (RFC 9110 10.1.1). A small interim response: whatever the socket takes now.
          if cl.total < cl.need and (parsed.headers["expect"] or ""):lower() == "100-continue" then
            send_some(cfd, "HTTP/1.1 100 Continue\r\n\r\n", 0)
          end
        elseif head:find("\n\r?\n", scan_from) then
          return self:reject(cfd, 400, "Bare CR or LF in request head")
        end
      end
      if cl.need and cl.total >= cl.need then
        local ok, req, perr = pcall(M.parse_http_request, table.concat(cl.chunks), cl.peer_ip)
        if not ok or not req then
          return self:reject(cfd, 400, ok and perr or "Malformed request")
        end
        self.pending_clients[cfd] = nil
        self:dispatch_guarded(cfd, req)
        return
      end
    elseif n == 0 then
      self:close_client(cfd)
      return
    else
      local err = ffi.errno()
      if is_again(err) then return end -- wait for the next poll()
      if err ~= EINTR then
        self:close_client(cfd)
        return
      end
    end
  end
end

function M:expire_clients()
  local now = fs.hrtime_ms()
  local expired = {}
  for fd, cl in pairs(self.pending_clients) do
    local age, idle = now - cl.started_ms, now - cl.last_ms
    if age >= M.REQUEST_TIMEOUT_MS
      or (cl.total == 0 and age >= M.IDLE_TIMEOUT_MS) -- e.g. Chrome's speculative preconnects
      or (not cl.need and age >= M.HEADER_TIMEOUT_MS)
      or idle >= M.BODY_IDLE_TIMEOUT_MS then
      expired[#expired + 1] = fd
    end
  end
  for fd, w in pairs(self.writers) do
    if now - w.last_ms >= M.WRITE_IDLE_TIMEOUT_MS then expired[#expired + 1] = fd end
  end
  for _, fd in ipairs(expired) do self:close_client(fd) end
end

-- Run a single poll iteration (timeout_ms). Multiplexes listen, pending HTTP reads, HMR SSE, and Live SSE concurrently!
function M:step(timeout_ms)
  local fds = { self.listen_fd }
  for _, set in ipairs({ self.pending_clients, self.sse_clients, self.live_sse_clients }) do
    for fd in pairs(set) do fds[#fds + 1] = fd end
  end
  for fd in pairs(self.writers) do
    if not self.sse_clients[fd] and not self.live_sse_clients[fd] then fds[#fds + 1] = fd end
  end
  local pfds = ffi.new("struct lyn_pollfd[?]", #fds)
  for i, fd in ipairs(fds) do
    pfds[i - 1].fd = fd
    local w = self.writers[fd]
    -- a response being sent: only its progress matters, so unread request bytes don't wake poll() again and again
    pfds[i - 1].events = w and (w.close and POLLOUT or bit.bor(POLLIN, POLLOUT)) or POLLIN
    pfds[i - 1].revents = 0
  end
  -- Out of files (accept() failed): leave the listen socket out of poll() for a moment instead of spinning on it.
  if self.accept_paused_until and fs.hrtime_ms() < self.accept_paused_until then pfds[0].events = 0 end

  local ready = ffi.C.poll(pfds, #fds, timeout_ms or 50)
  if ready > 0 then
    -- Existing clients first: their descriptors may be closed and reused by the connections accepted below.
    for i = 2, #fds do
      local fd = fds[i]
      local rev = pfds[i - 1].revents
      if rev ~= 0 then
        if self.pending_clients[fd] then
          self:read_pending(fd)
        elseif self.sse_clients[fd] or self.live_sse_clients[fd] then
          local gone = bit.band(rev, bit.bor(POLLHUP, POLLERR)) ~= 0
          if not gone and bit.band(rev, POLLIN) ~= 0 then
            local probe = ffi.new("uint8_t[4096]")
            local n = tonumber(ffi.C.recv(fd, probe, 4096, 0))
            gone = n == 0 or (n < 0 and not is_again(ffi.errno()))
          end
          if gone then
            self:close_client(fd)
          elseif bit.band(rev, POLLOUT) ~= 0 then
            self:flush_writer(fd)
          end
        elseif self.writers[fd] then
          self:flush_writer(fd)
        end
      end
    end
    -- Drain waiting connections from the listen socket (non-blocking)
    if bit.band(pfds[0].revents, POLLIN) ~= 0 then
      local addr_type = is_osx and "struct lyn_sockaddr_in_osx" or "struct lyn_sockaddr_in_linux"
      for _ = 1, 64 do
        local caddr = ffi.new(addr_type)
        local clen = ffi.new("uint32_t[1]", ffi.sizeof(addr_type))
        local cfd = ffi.C.accept(self.listen_fd, caddr, clen)
        if cfd < 0 then
          local err = ffi.errno()
          if err == 23 or err == 24 then self.accept_paused_until = fs.hrtime_ms() + 100 end -- ENFILE / EMFILE
          break
        end
        local peer_ip = ffi.string(ffi.C.inet_ntoa(caddr.sin_addr))
        self:handle_client(cfd, peer_ip)
      end
    end
  end

  self:expire_clients()
  for pid in pairs(self.copies) do
    if Process.exited(pid) then self.copies[pid] = nil end
  end

  -- Profiler entries not yet written to disk (it writes at most once a second)
  local profiler = self.app and self.app.profiler and self.app:profiler()
  if profiler and profiler.flush then pcall(profiler.flush, profiler) end

  -- Every 15s: a keepalive for Live streams, and a fresh look at whether their user may still read the channels
  -- (logged out, deleted, permission taken away).
  if next(self.live_sse_clients) ~= nil then
    local now = fs.hrtime_ms()
    for _, fd in ipairs(str.keys(self.live_sse_clients)) do
      local cl = self.live_sse_clients[fd]
      if now - (cl.checked_ms or cl.last_ping_ms) >= 15000 then
        cl.checked_ms = now
        local ok, allowed = pcall(may_stream, cl.req, cl.names)
        -- A user that a middleware signed in (a bearer token) is known only behind the middlewares
        if ok and not allowed and #(self.app.middlewares or {}) > 0 then
          ok, allowed = pcall(open_stream, self.app, cl.req, cl.names)
        end
        if not ok or not allowed then
          self:close_client(fd)
        elseif self:write(fd, ": ping\n\n") then
          cl.last_ping_ms = now
        end
      end
    end
  end

  self:tick_hmr()
end

-- What to say once it listens. Studio and the console are for this computer: with 0.0.0.0 (a phone on the network),
-- open them at localhost.
function M:banner()
  local lines = { string.format("Lyn Lua listening on http://%s:%d", self.host, self.bound_port) }
  local here = self.host == "0.0.0.0" and "localhost" or self.host
  local studio, admin = self.app:studio_panel(), self.app:admin_panel()
  if studio then lines[#lines + 1] = string.format("  Lyn Studio: http://%s:%d/_lyn/studio", here, self.bound_port) end
  if admin then lines[#lines + 1] = string.format("  Lyn Admin:  http://%s:%d%s", here, self.bound_port, admin.prefix) end
  return table.concat(lines, "\n")
end

function M:start(max_steps)
  if not self.listen_fd then self:bind() end
  self.running = true
  if not self.quiet then io.stderr:write(self:banner() .. "\n") end
  local steps = 0
  while self.running do
    self:step(50)
    if self.on_tick and self.on_tick() then break end
    steps = steps + 1
    if max_steps and steps >= max_steps then break end
  end
end

function M:stop()
  self.running = false
  if self.unsub_live then
    self.unsub_live()
    self.unsub_live = nil
    require("lyn.live.live").count_streams(nil)
  end
  for _, set in ipairs({ self.pending_clients, self.writers, self.sse_clients, self.live_sse_clients }) do
    for _, fd in ipairs(str.keys(set)) do self:close_client(fd) end
  end
  if self.listen_fd then
    ffi.C.close(self.listen_fd)
    self.listen_fd = nil
  end
end

return M
