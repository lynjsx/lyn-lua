-- serve --split: the gateway, the nodes of the services, and what happens when one of them stops.
local T = require("harness")
local Lyn = require("lyn")
local AppTester = require("lyn.testing.app_tester")
local Mesh = require("lyn.service.mesh")
local ServiceAuth = require("lyn.service.service_auth")
local Process = require("lyn.util.process")
local Outbound = require("lyn.http.outbound")
local NodeServer = require("node_server")
local ChildProcess = require("lyn.util.child_process")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

local FILES = {
  ["lyn.json"] = "{}",
  ["ui/pages/index.lynl"] = "function HomePage()\n  return (<b onClick={function() whoami() report() plain() end}>home</b>)\nend\n",
  ["ui/billing.lynl"] = [[
-- @service('billing')
function whoami()
  return { service = require("lyn.service.mesh").self_name() or "monolith", pid = require("lyn.util.fs").getpid() }
end
]],
  ["ui/reports.lynl"] = "-- @service('reports')\nfunction report()\n  return require('lyn.service.mesh').self_name() or 'monolith'\nend\n"
    .. "function plain()\n  return require('lyn.service.mesh').self_name() or 'monolith'\nend\n",
}

local function app_dir()
  local dir = fs.realpath(fs.mkdtemp("lyn-split"))
  for rel, src in pairs(FILES) do fs.write_file(fs.join(dir, rel), src) end
  return dir
end

local function wait_for(cond, ms)
  local till = fs.hrtime_ms() + ms
  while fs.hrtime_ms() < till do
    local got = cond()
    if got then return got end
    fs.sleep_ms(50)
  end
  return cond()
end

T.test("The node of a service answers its own server functions only", function()
  Lyn.reset_all()
  ServiceAuth.configure(ServiceAuth.keygen())
  local app = Lyn.App.new(Lyn.Project.from_config(fs.join(app_dir(), "lyn.json"))):hot()
  Mesh.identify("billing")
  local t = AppTester.new(app)
  for _, uri in ipairs({ "/", "/_lyn/live?channels=x", "/_lyn/lyn.js", "/_lyn/studio", "/_lyn/admin", "/_lyn/hmr" }) do
    t:get(uri):assert_status(404)
  end
  t:get("/_lyn/health"):assert_ok()
  t:post("/_lyn/health", ""):assert_status(404)
  t:rpc("whoami"):assert_status(401)
  local function call(fn, audience)
    local body = json.encode({ fn = fn, args = {} })
    local token = ServiceAuth.issue({ audience = audience or "billing", method = "POST", path = "/_lyn/rpc", body = body })
    return t:post("/_lyn/rpc", body, { ["Content-Type"] = "application/json", Authorization = "Bearer " .. token })
  end
  T.eq(call("whoami"):assert_ok():json().result.service, "billing")
  call("report"):assert_status(403)
  call("plain"):assert_status(403)
  call("whoami", "reports"):assert_status(401)
  Lyn.reset_all()
end)

T.test("serve --split starts the services, starts a stopped one again, and takes them down with it", function()
  local dir = app_dir()
  local port = NodeServer.port()
  local argv = { arg and arg[-1] or "luajit", T.root .. "/bin/lynlua", "serve", "--dir=" .. dir, "--split", "--replicas=2",
    "--no-hot", "--port=" .. port }
  if port ~= 0 then
    argv[#argv + 1] = "--service-port=" .. NodeServer.port()
    for _ = 1, 3 do NodeServer.port() end
  end
  local out = dir .. "/out.txt"
  local cmd = {}
  for i, a in ipairs(argv) do cmd[i] = ChildProcess.quote(a) end
  local gateway = Process.spawn({ "sh", "-c", "exec " .. table.concat(cmd, " ") .. " >" .. ChildProcess.quote(out) .. " 2>&1" })
  local nodes = {}
  local ok, err = pcall(function()
    local base = wait_for(function()
      return (fs.read_file(out) or ""):match("gateway%s+(http://[%d%.:]+)")
    end, 20000)
    T.ok(base, "the gateway is up: " .. tostring(fs.read_file(out)))
    for url in fs.read_file(out):gmatch("http://127%.0%.0%.1:%d+") do
      if url ~= base and not nodes[url] then nodes[url] = true end
    end
    local function rpc(fn, url)
      local res = Outbound.request("POST", (url or base) .. "/_lyn/rpc", { allow_private = true, timeout = 5,
        headers = { ["Content-Type"] = "application/json", ["X-Lyn-Rpc"] = "1" }, body = json.encode({ fn = fn, args = {} }) })
      return res and json.decode(res.body) or {}, res and res.status
    end
    -- two replicas take turns, in processes of their own; the rest runs in the gateway
    local a, b = rpc("whoami").result, rpc("whoami").result
    T.eq(a.service, "billing")
    T.ok(a.pid ~= b.pid and a.pid ~= gateway and b.pid ~= gateway, "two processes")
    T.eq(rpc("report").result, "reports")
    T.eq(rpc("plain").result, "monolith")
    T.contains(Outbound.get(base .. "/", { allow_private = true }).body, "home")
    local n = 0
    for url in pairs(nodes) do
      n = n + 1
      local _, status = rpc("whoami", url)
      T.eq(status, 401, "a node asks for the service token")
    end
    T.eq(n, 4)
    -- the secret is in no command line
    local ps = ChildProcess.run({ "ps", "-o", "args=", "-p", tostring(math.floor(a.pid)) }).output
    T.contains(ps, "--service=billing")
    T.ok(not ps:find(("%x"):rep(40)), ps)
    -- one replica dies: calls go to the other one, and it comes back
    Process.signal(a.pid, 9)
    T.eq(rpc("whoami").result.service, "billing")
    T.eq(rpc("whoami").result.service, "billing")
    local back = wait_for(function()
      local r = rpc("whoami").result
      return r and r.pid ~= a.pid and r.pid ~= b.pid
    end, 15000)
    T.ok(back, "started again: " .. fs.read_file(out))
    T.contains(fs.read_file(out), "Service 'billing'")
  end)
  -- killed without a chance to clean up: the nodes notice
  Process.signal(gateway, 9)
  wait_for(function() return Process.exited(gateway) end, 5000)
  local left = wait_for(function()
    for url in pairs(nodes) do
      if Outbound.get(url .. "/_lyn/health", { allow_private = true, timeout = 1 }) then return false end
    end
    return true
  end, 10000)
  if not ok then error(err, 0) end
  T.ok(left, "no node outlives the gateway")
  fs.rm_rf(dir)
end)

T.test("serve --split checks its options and needs a secret on a node", function()
  Lyn.reset_all()
  local dir = app_dir()
  local lines = {}
  local function say(s) lines[#lines + 1] = tostring(s) end
  local cli = require("lyn.cli.application").new({ cwd = dir, out = say, err = say })
  T.eq(cli:run({ "serve", "--service=billing", "--port=0" }), 1)
  T.contains(table.concat(lines, "\n"), "LYN_SERVICE_SECRET")
  Lyn.reset_all()
  T.err(function() cli:run({ "serve", "--split", "--replicas=99", "--port=0" }) end, "--replicas")
  Lyn.reset_all()
  fs.rm_rf(dir)
end)
