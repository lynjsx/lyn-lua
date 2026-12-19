-- `lynlua serve --split`: one process per @service (or several, --replicas) behind this one, the gateway. The nodes
-- listen on 127.0.0.1 only, get the service secret through their environment, are started again when they stop, and
-- stop by themselves when the gateway is gone, however it ended.
local Mesh = require("lyn.service.mesh")
local ServiceAuth = require("lyn.service.service_auth")
local ServerRegistry = require("lyn.runtime.server_registry")
local Process = require("lyn.util.process")
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}
M.__index = M

M.MAX_REPLICAS = 8
M.PARENT_ENV = "LYN_SPLIT_PARENT"
M.HEALTH_PATH = "/_lyn/health"
local FIRST_PAUSE_MS, LONGEST_PAUSE_MS = 500, 30000

-- `count` free ports on 127.0.0.1: from `first` on, or any.
local function pick_ports(count, first, taken)
  local DevServer = require("lyn.http.dev_server")
  local ports, held = {}, {}
  local candidate = first
  while #ports < count do
    if first and candidate > 65535 then error("--split: no free ports from " .. first .. " on", 0) end
    local s = DevServer.new({}, { host = "127.0.0.1", port = candidate or 0, quiet = true })
    local ok, port = pcall(s.bind, s)
    if ok then
      held[#held + 1] = s
      if port ~= taken then ports[#ports + 1] = port end
    elseif not first then
      error(port, 0)
    end
    if candidate then candidate = candidate + 1 end
  end
  for _, s in ipairs(held) do s:stop() end -- held until now, so no port is picked twice
  return ports
end

-- opts: command (function(service, port) -> argv), replicas, first_port, taken (the gateway's port), out, err.
-- Registers the services in this process, so it becomes the gateway. nil when the app has no @service function.
function M.new(opts)
  local services = Mesh.discover_services(ServerRegistry.symbols())
  local names = str.keys(services)
  if #names == 0 then return nil end
  table.sort(names)
  for _, name in ipairs(names) do
    if not name:match("^[A-Za-z0-9_%-]+$") or name == "gateway" then
      error("--split: '" .. name .. "' can't be the name of a service (letters, digits, - and _; not gateway)", 0)
    end
  end
  local replicas = tonumber(opts.replicas) or 1
  if replicas ~= math.floor(replicas) or replicas < 1 or replicas > M.MAX_REPLICAS then
    error("--replicas is a whole number from 1 to " .. M.MAX_REPLICAS, 0)
  end
  local ports = pick_ports(#names * replicas, opts.first_port, opts.taken)
  local self = setmetatable({
    nodes = {}, command = opts.command, out = opts.out or print, err = opts.err or print,
    secret = ServiceAuth.secret() or ServiceAuth.keygen(),
  }, M)
  ServiceAuth.configure(self.secret)
  local map = {}
  for _, name in ipairs(names) do
    local urls = {}
    for _ = 1, replicas do
      local port = table.remove(ports, 1)
      urls[#urls + 1] = "http://127.0.0.1:" .. port
      self.nodes[#self.nodes + 1] = { service = name, port = port, url = urls[#urls], failures = 0 }
    end
    Mesh.register(name, urls)
    map[#map + 1] = name .. "=" .. table.concat(urls, ",")
    local n = #services[name]
    self.out(string.format("  %-12s %s (%d function%s)", name, table.concat(urls, ", "), n, n == 1 and "" or "s"))
  end
  self.map = table.concat(map, ";")
  return self
end

function M:_start(node)
  node.started_ms = fs.hrtime_ms()
  node.restart_at = nil
  local ok, pid = pcall(Process.spawn, self.command(node.service, node.port), {
    LYN_SERVICE_NAME = node.service,
    LYN_SERVICE_SECRET = self.secret,
    LYN_SERVICE_MAP = self.map,
    [M.PARENT_ENV] = fs.getpid(),
  })
  if ok then node.pid = pid else self:_failed(node, tostring(pid)) end
end

function M:_failed(node, why)
  node.pid = nil
  -- One that ran for a while starts afresh; one that stops again and again is tried less and less often
  if fs.hrtime_ms() - node.started_ms > LONGEST_PAUSE_MS then node.failures = 0 end
  local pause = math.min(LONGEST_PAUSE_MS, FIRST_PAUSE_MS * 2 ^ node.failures)
  node.failures = node.failures + 1
  node.restart_at = fs.hrtime_ms() + pause
  self.err(string.format("Service '%s' (port %d) stopped: %s. Starting it again in %.1f s.", node.service, node.port, why, pause / 1000))
end

-- Starts every node and waits (at most wait_ms) until they answer. Returns whether all did.
function M:start(wait_ms)
  for _, node in ipairs(self.nodes) do self:_start(node) end
  local Outbound = require("lyn.http.outbound")
  local till = fs.hrtime_ms() + (wait_ms or 15000)
  for _, node in ipairs(self.nodes) do
    while true do
      local res = Outbound.request("GET", node.url .. M.HEALTH_PATH, { allow_private = true, timeout = 2 })
      if res and res.status == 200 then break end
      if fs.hrtime_ms() > till then
        self.err("Service '" .. node.service .. "' (port " .. node.port .. ") doesn't answer yet")
        return false
      end
      self:tick()
      fs.sleep_ms(50)
    end
  end
  return true
end

-- Called by the gateway's server loop: notices nodes that stopped and starts them again.
function M:tick()
  local now = fs.hrtime_ms()
  if self.looked_ms and now - self.looked_ms < 200 then return end
  self.looked_ms = now
  for _, node in ipairs(self.nodes) do
    if node.pid then
      local code = Process.exited(node.pid)
      if code then self:_failed(node, "exit status " .. code) end
    elseif node.restart_at and now >= node.restart_at then
      self:_start(node)
    end
  end
end

function M:stop()
  for _, node in ipairs(self.nodes) do Process.signal(node.pid, 15) end
  for _, node in ipairs(self.nodes) do
    if node.pid then Process.stop(node.pid) end
    node.pid, node.restart_at = nil, nil
  end
end

-- For a node's server loop: true once the gateway that started it is gone. nil when no gateway did.
function M.orphan_check()
  local parent = tonumber(fs.getenv(M.PARENT_ENV) or "")
  if not parent then return nil end
  return function() return Process.parent() ~= parent end
end

return M
