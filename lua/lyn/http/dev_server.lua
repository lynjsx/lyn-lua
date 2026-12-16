-- Zero-dependency native LuaJIT FFI POSIX TCP HTTP/1.1 + concurrent non-blocking SSE server.
-- Natively pushes HMR file-change events over GET /_lyn/hmr (Accept: text/event-stream)
-- AND serves concurrent HTTP requests without needing any external Go proxy binary!
local ffi = require("ffi")
local bit = require("bit")
local Request = require("lyn.http.request")
local Response = require("lyn.http.response")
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
]])

local AF_INET = 2
local SOCK_STREAM = 1
local SOL_SOCKET = is_osx and 65535 or 1
local SO_REUSEADDR = is_osx and 4 or 2
local F_GETFL = 3
local F_SETFL = 4
local O_NONBLOCK = is_osx and 4 or 2048
local POLLIN = 1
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
end

local function send_all(fd, data)
  local total = #data
  local sent = 0
  local ptr = ffi.cast("const char*", data)
  while sent < total do
    local n = tonumber(ffi.C.send(fd, ptr + sent, total - sent, 0))
    if n < 0 then
      local err = ffi.errno()
      if err == 35 or err == 11 then -- EAGAIN / EWOULDBLOCK
        fs.sleep_ms(1)
      else
        return false
      end
    elseif n == 0 then
      return false
    else
      sent = sent + n
    end
  end
  return true
end

-- Parse raw HTTP/1.1 request bytes into Request (or nil if incomplete)
function M.parse_http_request(raw, peer_ip)
  local hdr_end = raw:find("\r\n\r\n", 1, true)
  local sep_len = 4
  if not hdr_end then
    hdr_end = raw:find("\n\n", 1, true)
    sep_len = 2
  end
  if not hdr_end then return nil, "incomplete" end

  local hdr_part = raw:sub(1, hdr_end - 1)
  local lines = str.split(hdr_part:gsub("\r\n", "\n"), "\n")
  local method, uri = (lines[1] or ""):match("^([A-Z]+)%s+([^%s]+)%s+HTTP/")
  if not method then return nil, "malformed" end

  local headers = {}
  for i = 2, #lines do
    local k, v = lines[i]:match("^([^:]+):%s*(.*)$")
    if k then headers[k:lower()] = str.trim(v) end
  end

  local cl = tonumber(headers["content-length"] or "0") or 0
  local body_start = hdr_end + sep_len
  if #raw - body_start + 1 < cl then
    return nil, "incomplete"
  end
  local body = cl > 0 and raw:sub(body_start, body_start + cl - 1) or ""

  return Request.new({
    method = method,
    uri = uri,
    headers = headers,
    body = body,
    ip = peer_ip or "127.0.0.1",
    raw_peer = peer_ip or "127.0.0.1",
  }), nil
end

function M.new(app, opts)
  opts = opts or {}
  return setmetatable({
    app = app,
    host = opts.host or "127.0.0.1",
    port = tonumber(opts.port) or 8080,
    quiet = opts.quiet == true,
    hmr_interval_ms = tonumber(opts.hmr_interval_ms) or 120,
    listen_fd = nil,
    bound_port = nil,
    running = false,
    pending_clients = {},  -- fd -> { fd, peer_ip, chunks, started_ms } (non-blocking HTTP read)
    sse_clients = {},      -- fd -> { fd, last_ping_ms } (HMR)
    live_sse_clients = {}, -- fd -> { fd, channels = { [ch]=true }, last_ping_ms } (Live push)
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
  addr.sin_addr.s_addr = ffi.C.inet_addr(ip_str)

  if ffi.C.bind(fd, addr, ffi.sizeof(addr_type)) ~= 0 then
    ffi.C.close(fd)
    error("Cannot bind to " .. self.host .. ":" .. tostring(self.port) .. " (errno " .. ffi.errno() .. ")")
  end
  assert(ffi.C.listen(fd, 64) == 0, "listen() failed")

  -- Discover actual bound port (supports port = 0 for ephemeral test ports!)
  local actual = ffi.new(addr_type)
  local alen = ffi.new("uint32_t[1]", ffi.sizeof(addr_type))
  ffi.C.getsockname(fd, actual, alen)
  self.bound_port = ntohs(actual.sin_port)
  self.listen_fd = fd
  set_nonblock(fd)
  local Live = require("lyn.live.live")
  if self.unsub_live then self.unsub_live() end
  self.unsub_live = Live.on_publish(function(ev)
    self:broadcast_live(ev)
  end)
  return self.bound_port
end

function M:broadcast_live(ev)
  if not ev or not ev.channel or next(self.live_sse_clients) == nil then return end
  local msg = "id: " .. tostring(ev.id or 0) .. "\ndata: " .. json.encode(ev) .. "\n\n"
  local dead = {}
  local now = fs.hrtime_ms()
  for fd, cl in pairs(self.live_sse_clients) do
    if cl.channels[ev.channel] then
      if not send_all(fd, msg) then
        dead[#dead + 1] = fd
      else
        cl.last_ping_ms = now
      end
    end
  end
  for _, fd in ipairs(dead) do
    ffi.C.close(fd)
    self.live_sse_clients[fd] = nil
  end
end

function M:broadcast_hmr(fp)
  local msg = "data: " .. json.encode(fp) .. "\n\n"
  local dead = {}
  for fd, cl in pairs(self.sse_clients) do
    if not send_all(fd, msg) then
      dead[#dead + 1] = fd
    else
      cl.last_ping_ms = fs.hrtime_ms()
    end
  end
  for _, fd in ipairs(dead) do
    ffi.C.close(fd)
    self.sse_clients[fd] = nil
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
    local dead = {}
    for fd, cl in pairs(self.sse_clients) do
      if now - cl.last_ping_ms >= 15000 then
        if not send_all(fd, ": ping\n\n") then
          dead[#dead + 1] = fd
        else
          cl.last_ping_ms = now
        end
      end
    end
    for _, fd in ipairs(dead) do
      ffi.C.close(fd)
      self.sse_clients[fd] = nil
    end
  end
end

function M:dispatch_request(cfd, req)
  -- Push-first SSE upgrade for GET /_lyn/hmr (Accept: text/event-stream)
  local hmr = self.app:hmr()
  if hmr and req.method == "GET" and req.path == "/_lyn/hmr" and req:is_sse() then
    local studio = self.app:studio_panel()
    local refused = studio and studio:refuse_request(req)
    if refused then
      send_all(cfd, refused:to_http_bytes(false))
      ffi.C.close(cfd)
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
    if send_all(cfd, init_hdr) then
      set_nonblock(cfd)
      self.sse_clients[cfd] = { fd = cfd, last_ping_ms = fs.hrtime_ms() }
    else
      ffi.C.close(cfd)
    end
    return
  end

  -- Push-first SSE upgrade for GET /_lyn/live (Accept: text/event-stream)
  if req.method == "GET" and req.path == self.app.live_path and req:is_sse() then
    local Session = require("lyn.auth.session")
    local Auth = require("lyn.auth.auth")
    local Permissions = require("lyn.permissions")
    local Live = require("lyn.live.live")
    Session.start_from_request(req)
    Auth.clear_cache()
    Permissions.clear_cache()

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
      send_all(cfd, Response.json({ ok = false, error = "Specify between 1 and 32 channels" }, 400):to_http_bytes(false))
      ffi.C.close(cfd)
      return
    end
    local user = Auth.user()
    for _, ch in ipairs(channels) do
      if not Live.can_subscribe(ch, user) then
        send_all(cfd, Response.json({ ok = false, error = "Forbidden channel: " .. ch }, 403):to_http_bytes(false))
        ffi.C.close(cfd)
        return
      end
    end
    local since = tonumber(req.query.since) or tonumber(req:header("last-event-id")) or 0
    local res_data = Live.since(channels, since, 50)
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
    if send_all(cfd, table.concat(chunks)) then
      set_nonblock(cfd)
      self.live_sse_clients[cfd] = { fd = cfd, channels = ch_set, last_ping_ms = fs.hrtime_ms() }
    else
      ffi.C.close(cfd)
    end
    return
  end

  local res = self.app:handle(req)
  send_all(cfd, res:to_http_bytes(req.method == "HEAD"))
  ffi.C.close(cfd)
end

function M:handle_client(cfd, peer_ip)
  set_nonblock(cfd)
  self.pending_clients[cfd] = {
    fd = cfd,
    peer_ip = peer_ip or "127.0.0.1",
    chunks = {},
    started_ms = fs.hrtime_ms(),
  }
  self:read_pending(cfd)
end

M.MAX_HEADER_BYTES = 65536

local function reject(cfd, status, msg)
  send_all(cfd, Response.json({ ok = false, error = msg }, status):to_http_bytes(false))
  ffi.C.close(cfd)
end

-- Reads what is available on a pending connection. Headers are parsed once (at most MAX_HEADER_BYTES); then the
-- Content-Length is checked against the body limit and an over-limit request gets 413 at once, before its body is
-- read (H-06). Chunks are joined only when the whole request is in, so reading stays linear.
function M:read_pending(cfd)
  local cl = self.pending_clients[cfd]
  if not cl then return end
  local buf = ffi.new("uint8_t[16384]")
  while true do
    local n = tonumber(ffi.C.recv(cfd, buf, 16384, 0))
    if n > 0 then
      cl.chunks[#cl.chunks + 1] = ffi.string(buf, n)
      cl.total = (cl.total or 0) + n
      if not cl.need then
        local head = table.concat(cl.chunks)
        cl.chunks = { head }
        local hdr_end, sep_len = head:find("\r\n\r\n", 1, true), 4
        if not hdr_end then hdr_end, sep_len = head:find("\n\n", 1, true), 2 end
        if not hdr_end then
          if #head > M.MAX_HEADER_BYTES then
            self.pending_clients[cfd] = nil
            return reject(cfd, 431, "Request Header Fields Too Large")
          end
        else
          local hdr = head:sub(1, hdr_end - 1):lower()
          local cl_raw = hdr:match("\ncontent%-length:%s*([^\r\n]*)")
          local body_len = 0
          if cl_raw then
            body_len = tonumber(str.trim(cl_raw):match("^%d+$") or "")
            if not body_len then
              self.pending_clients[cfd] = nil
              return reject(cfd, 400, "Invalid Content-Length")
            end
          end
          local ct = hdr:match("\ncontent%-type:%s*([^\r\n]*)") or ""
          if body_len > Request.body_limit_for(ct) then
            self.pending_clients[cfd] = nil
            return reject(cfd, 413, "Payload Too Large")
          end
          cl.need = hdr_end + sep_len - 1 + body_len
        end
      end
      if cl.need and cl.total >= cl.need then
        local req, perr = M.parse_http_request(table.concat(cl.chunks), cl.peer_ip)
        self.pending_clients[cfd] = nil
        if req then
          self:dispatch_request(cfd, req)
        else
          ffi.C.close(cfd)
        end
        return
      end
    elseif n == 0 then
      self.pending_clients[cfd] = nil
      ffi.C.close(cfd)
      return
    else
      local err = ffi.errno()
      if err == 35 or err == 11 then -- EAGAIN / EWOULDBLOCK: wait for next poll()
        return
      else
        self.pending_clients[cfd] = nil
        ffi.C.close(cfd)
        return
      end
    end
  end
end

-- Run a single poll iteration (timeout_ms). Multiplexes listen, pending HTTP reads, HMR SSE, and Live SSE concurrently!
function M:step(timeout_ms)
  local fds = { self.listen_fd }
  local fd_kind = { "listen" }
  for fd in pairs(self.pending_clients) do
    fds[#fds + 1] = fd
    fd_kind[#fd_kind + 1] = "pending"
  end
  for fd in pairs(self.sse_clients) do
    fds[#fds + 1] = fd
    fd_kind[#fd_kind + 1] = "hmr"
  end
  for fd in pairs(self.live_sse_clients) do
    fds[#fds + 1] = fd
    fd_kind[#fd_kind + 1] = "live"
  end
  local pfds = ffi.new("struct lyn_pollfd[?]", #fds)
  for i, fd in ipairs(fds) do
    pfds[i - 1].fd = fd
    pfds[i - 1].events = POLLIN
    pfds[i - 1].revents = 0
  end

  local ready = ffi.C.poll(pfds, #fds, timeout_ms or 50)
  if ready > 0 then
    -- Drain all waiting connections from listen socket (non-blocking)
    if bit.band(pfds[0].revents, POLLIN) ~= 0 then
      local addr_type = is_osx and "struct lyn_sockaddr_in_osx" or "struct lyn_sockaddr_in_linux"
      while true do
        local caddr = ffi.new(addr_type)
        local clen = ffi.new("uint32_t[1]", ffi.sizeof(addr_type))
        local cfd = ffi.C.accept(self.listen_fd, caddr, clen)
        if cfd < 0 then break end
        local peer_ip = ffi.string(ffi.C.inet_ntoa(caddr.sin_addr))
        self:handle_client(cfd, peer_ip)
      end
    end
    -- Process ready pending HTTP reads & disconnected SSE clients
    for i = 2, #fds do
      local rev = pfds[i - 1].revents
      if rev ~= 0 then
        local fd = fds[i]
        local kind = fd_kind[i]
        if kind == "pending" then
          self:read_pending(fd)
        else
          local probe = ffi.new("uint8_t[16]")
          local n = tonumber(ffi.C.recv(fd, probe, 16, 0))
          if n <= 0 or bit.band(rev, bit.bor(POLLHUP, POLLERR)) ~= 0 then
            ffi.C.close(fd)
            if kind == "hmr" then
              self.sse_clients[fd] = nil
            else
              self.live_sse_clients[fd] = nil
            end
          end
        end
      end
    end
  end

  -- Expire idle pending connections (e.g., Chrome speculative preconnect sockets) after 2s without blocking
  if next(self.pending_clients) ~= nil then
    local now = fs.hrtime_ms()
    local expired = {}
    for fd, cl in pairs(self.pending_clients) do
      if now - cl.started_ms >= 2000 then expired[#expired + 1] = fd end
    end
    for _, fd in ipairs(expired) do
      ffi.C.close(fd)
      self.pending_clients[fd] = nil
    end
  end

  -- Heartbeat keepalive for Live SSE streams every 15s
  if next(self.live_sse_clients) ~= nil then
    local now = fs.hrtime_ms()
    local dead = {}
    for fd, cl in pairs(self.live_sse_clients) do
      if now - cl.last_ping_ms >= 15000 then
        if not send_all(fd, ": ping\n\n") then
          dead[#dead + 1] = fd
        else
          cl.last_ping_ms = now
        end
      end
    end
    for _, fd in ipairs(dead) do
      ffi.C.close(fd)
      self.live_sse_clients[fd] = nil
    end
  end

  self:tick_hmr()
end

function M:start(max_steps)
  if not self.listen_fd then self:bind() end
  self.running = true
  if not self.quiet then
    io.stderr:write(string.format("Lyn Lua dev server listening on http://%s:%d\n", self.host, self.bound_port))
    if self.app:studio_panel() then
      io.stderr:write(string.format("  Lyn Studio: http://%s:%d/_lyn/studio\n", self.host, self.bound_port))
    end
    if self.app:admin_panel() then
      io.stderr:write(string.format("  Lyn Admin:  http://%s:%d/_lyn/admin\n", self.host, self.bound_port))
    end
  end
  local steps = 0
  while self.running do
    self:step(50)
    steps = steps + 1
    if max_steps and steps >= max_steps then break end
  end
end

function M:stop()
  self.running = false
  if self.unsub_live then
    self.unsub_live()
    self.unsub_live = nil
  end
  for fd in pairs(self.pending_clients) do
    ffi.C.close(fd)
  end
  self.pending_clients = {}
  for fd in pairs(self.sse_clients) do
    ffi.C.close(fd)
  end
  self.sse_clients = {}
  for fd in pairs(self.live_sse_clients) do
    ffi.C.close(fd)
  end
  self.live_sse_clients = {}
  if self.listen_fd then
    ffi.C.close(self.listen_fd)
    self.listen_fd = nil
  end
end

return M
