-- Who counts as the developer at this computer. A tunnel (ngrok, cloudflared) or a proxy connects from 127.0.0.1 for
-- visitors anywhere: they must not get Studio, the Admin Console without a password, or its quick sign-in.
local T = require("harness")
local S = require("support")
local Sockets = require("sockets")
local AppTester = require("lyn.testing.app_tester")
local Lyn = require("lyn")
local LocalVisitor = require("lyn.http.local_visitor")
local OpenResty = require("lyn.integration.openresty")
local json = require("lyn.util.json")
local Db, Security = Lyn.Db, Lyn.Security

-- What visitors of a tunnel send: its own name, or the Host rewritten to localhost, with each kind of header
local TUNNELS = {
  ["its own name"] = { Host = "abc.example-tunnel.dev", ["X-Forwarded-For"] = "203.0.113.9", Origin = "https://abc.example-tunnel.dev" },
  ["Host rewritten"] = { Host = "localhost:8080", ["X-Forwarded-For"] = "203.0.113.9" },
  ["a visitor who says 127.0.0.1"] = { ["X-Forwarded-For"] = "127.0.0.1, 203.0.113.9" },
  ["IPv6"] = { ["X-Forwarded-For"] = "2001:db8::7" },
  ["X-Real-IP"] = { ["X-Real-IP"] = "203.0.113.9" },
  ["CF-Connecting-IP"] = { Host = "127.0.0.1:8080", ["CF-Connecting-IP"] = "203.0.113.9" },
  ["True-Client-IP"] = { ["True-Client-IP"] = "203.0.113.9" },
  ["X-Client-IP"] = { ["X-Client-IP"] = "203.0.113.9" },
  ["X-Cluster-Client-IP"] = { ["X-Cluster-Client-IP"] = "203.0.113.9" },
  ["Fly-Client-IP"] = { ["Fly-Client-IP"] = "203.0.113.9" },
  ["a tunnel in front of a local proxy"] = { ["X-Forwarded-For"] = "203.0.113.9:4000, 127.0.0.1" },
  ["Forwarded after a quote the visitor left open"] = { Forwarded = 'for="127.0.0.1:, for="203.0.113.9:4711";host="localhost:8080"' },
  ["the same with a bracket"] = { Forwarded = 'for="[::1], for="[2001:db8::7]:4711"' },
  ["the same without quotes of its own"] = { Forwarded = 'for="127.0.0.1:, for=203.0.113.9' },
  ["more than an address"] = { ["X-Forwarded-For"] = "127.0.0.1:80 203.0.113.9" },
  ["Forwarded"] = { Forwarded = 'for=127.0.0.1, for="[2001:db8::7]:4711";proto=https' },
  ["Forwarded: text after an address"] = { Forwarded = "for=127.0.0.1 for=203.0.113.9" },
  ["Forwarded: text after a quoted address"] = { Forwarded = 'for="127.0.0.1"x' },
  ["Forwarded: a second quoted address"] = { Forwarded = 'for="127.0.0.1""203.0.113.9"' },
  ["Forwarded: an open quote"] = { Forwarded = 'for="127.0.0.1' },
  ["Forwarded: an escaped quote"] = { Forwarded = 'for="127.0.0.1\\", for=203.0.113.9' },
  ["Forwarded: text after another value"] = { Forwarded = "proto=http for=203.0.113.9" },
  ["Forwarded: an address without for="] = { Forwarded = "203.0.113.9" },
  ["Forwarded: no address"] = { Forwarded = "for=;proto=https" },
  ["Forwarded: an address left empty"] = { Forwarded = 'for="";proto=https' },
  ["Forwarded: a quoted space"] = { Forwarded = 'for=" "' },
  ["Forwarded: a backslash in another value"] = { Forwarded = "for=127.0.0.1;proto=a\\b" },
  ["Forwarded: another value left empty"] = { Forwarded = "for=127.0.0.1;proto=" },
  ["Forwarded: a line break between"] = { Forwarded = "for=127.0.0.1;\nproto=http" },
  ["Forwarded: a name no pair can have"] = { Forwarded = "for=127.0.0.1;a(b=c" },
  ["an address with a line break"] = { ["X-Forwarded-For"] = "127.0.0.1\n" },
  ["an address with a NUL"] = { ["X-Forwarded-For"] = "127.0.0.1\0" },
  ["an address with a leading zero"] = { ["X-Forwarded-For"] = "127.0.0.01" },
  ["Forwarded: unknown"] = { Forwarded = "for=unknown" },
  ["Forwarded: only the name"] = { Host = "localhost", Forwarded = "for=127.0.0.1;host=abc.example-tunnel.dev" },
  ["an open quote"] = { ["X-Forwarded-For"] = '"127.0.0.1' },
  ["a name that begins like an address"] = { ["X-Forwarded-For"] = "127.evil.example" },
  ["brackets with a name after them"] = { ["X-Forwarded-For"] = "[::1].evil.example" },
  ["an address in short"] = { ["X-Forwarded-For"] = "127.1" },
  ["an octal address"] = { ["X-Forwarded-For"] = "0177.0.0.1" },
  ["a hexadecimal address"] = { ["X-Real-IP"] = "0x7f.0.0.1" },
  ["an address with a zone"] = { ["X-Forwarded-For"] = "::1%lo0" },
  ["the address nginx's ingress keeps"] = { ["X-Forwarded-For"] = "127.0.0.1", ["X-Original-Forwarded-For"] = "203.0.113.9" },
  ["another header that ends in an address's name"] = { ["My-Proxy-X-Real-IP"] = "203.0.113.9" },
  ["the client of another proxy"] = { ["Fastly-Client-IP"] = "203.0.113.9" },
  ["the name nginx's ingress keeps"] = { ["X-Original-Forwarded-Host"] = "abc.example-tunnel.dev" },
  ["a name no host can have"] = { ["X-Forwarded-Host"] = "localhost:80@evil.example" },
  ["the same without a Host"] = { ["X-Forwarded-Host"] = "[::1].evil.example" },
  ["Forwarded, for= not first"] = { Forwarded = "proto=https; FOR = 203.0.113.9" },
  ["an address it hides"] = { ["X-Forwarded-For"] = "unknown" },
  ["only the name"] = { ["X-Forwarded-Host"] = "abc.example-tunnel.dev" },
  ["a name after a local one"] = { ["X-Forwarded-Host"] = "localhost, abc.example-tunnel.dev" },
}
local LOCAL = {
  ["localhost"] = { Host = "localhost:8080", Origin = "http://localhost:8080", ["Sec-Fetch-Site"] = "same-origin" },
  ["127.0.0.1"] = { Host = "127.0.0.1:8080" },
  ["[::1]"] = { Host = "[::1]:8080" },
  ["app.localhost"] = { Host = "app.localhost" },
  ["no Host"] = {},
  ["behind a proxy here"] = { Host = "localhost:8080", ["X-Forwarded-For"] = "127.0.0.1", ["X-Forwarded-Host"] = "localhost:8080", ["X-Forwarded-Proto"] = "http" },
  ["a proxy that asks for an address"] = { Host = "127.0.0.1:8080", ["X-Forwarded-Host"] = "localhost:8080" },
  ["behind two"] = { ["X-Forwarded-For"] = "127.0.0.1:52011, ::1, [::1]:80" },
  ["a proxy that says it as the standard does"] = { Forwarded = 'for="[::1]:4711";proto=http', ["X-Real-IP"] = "::1" },
  ["Forwarded with what else it can say"] = { Host = "localhost", Forwarded = 'for=127.0.0.1:4711 ; by="_proxy";proto=http; host="localhost:8080" , FOR="[::1]",' },
  ["Forwarded with the name the app is known by"] = { Host = "app.localhost", Forwarded = "for=127.0.0.1;host=app.localhost" },
  ["the first address of a proxy here"] = { ["X-Original-Forwarded-For"] = "127.0.0.1" },
  ["an IPv4 address written as IPv6"] = { ["X-Forwarded-For"] = "::ffff:7f00:1, ::ffff:127.0.0.1" },
  ["Forwarded with empty parts"] = { Forwarded = " ;, for=127.0.0.1 ;; proto=http,\t" },
  ["an address between tabs, in quotes"] = { ["X-Forwarded-For"] = '\t" 127.0.0.1 " ' },
  ["an empty header"] = { ["X-Forwarded-For"] = "", ["X-Forwarded-Host"] = " , " },
}

T.test("addresses and names of this computer", function()
  for _, ip in ipairs({ "127.0.0.1", "127.8.9.10", "::1", "0:0:0:0:0:0:0:1", "::ffff:127.0.0.1", " 127.0.0.1 ", "localhost" }) do T.ok(LocalVisitor.is_loopback(ip), ip) end
  for _, ip in ipairs({ "", "128.0.0.1", "10.0.0.1", "0.0.0.0", "::", "::2", "::ffff:10.0.0.1", "2001:db8::1", "127.0.0.1.evil.test", "127.1", "2130706433", "unknown", "[::1]", "::1%lo0", "127.0.0.1:80",
    "127.0.0.1\0", "127.evil.example", "[::1].evil.example", "0177.0.0.1", "127.0.0.01", "0x7f000001", "0x7f.0.0.1", "127.0.0.1%lo0", "::ffff:127.1", "127.0.0.256" }) do
    T.same(LocalVisitor.is_loopback(ip), false, ip)
  end
  for _, host in ipairs({ "localhost", "LOCALHOST:8080", "a.localhost", "127.0.0.1:80", "[::1]", "[::1]:80", "::1" }) do T.ok(LocalVisitor.is_local_host(host), host) end
  for _, host in ipairs({ "", ":80", "[]", "[::1", "evil.test", "localhost.evil.test", "evillocalhost", "localhost@evil.test", "192.168.1.5", "0.0.0.0", "[2001:db8::1]", "localhost\0", "127.evil.example", "127.1",
    "0x7f.0.0.1", "0177.0.0.1", "[::1].evil.example", "[::1]:80.evil.example", "[::1%lo0]", "localhost:80@evil.example", "localhost:80:90", "localhost/", "localhost,evil.example", "127.0.0.1:x" }) do
    T.same(LocalVisitor.is_local_host(host), false, host)
  end
  T.same(LocalVisitor.host_name("Shop.test:8080"), "shop.test")
  T.same(LocalVisitor.host_name("[2001:DB8::1]:80"), "2001:db8::1")
  T.same({ LocalVisitor.host_name("[::1::]"), LocalVisitor.host_name("[1.2.3.4]"), LocalVisitor.host_name("1:2:3") }, {}, "no addresses")
  -- Headers never make someone who connects from elsewhere local
  T.same(LocalVisitor.is_local("192.168.1.20", { ["x-forwarded-for"] = "127.0.0.1", host = "localhost" }), false)
  T.same({ LocalVisitor.is_local("", {}), LocalVisitor.is_local(nil, {}), LocalVisitor.is_local("unix:", nil) }, { false, false, false }, "nobody's address")
  T.same(LocalVisitor.is_local("127.0.0.1", nil), true)
end)

T.test("every header that names a visitor, under every spelling", function()
  for case, headers in pairs(TUNNELS) do
    T.ok(LocalVisitor.remote_header(headers), case)
    T.same(LocalVisitor.is_local("127.0.0.1", headers), false, case)
  end
  for case, headers in pairs(LOCAL) do
    T.same(LocalVisitor.remote_header(headers), nil, case)
    T.same(LocalVisitor.is_local("::1", headers), true, case)
  end
  local told = LocalVisitor.remote_header
  T.same(told({ ["X-Forwarded-For"] = "203.0.113.9", ["X_Forwarded_For"] = "127.0.0.1" }), "X-Forwarded-For: 203.0.113.9")
  T.same(told({ ["X-Forwarded-For"] = "127.0.0.1", ["X_Forwarded_For"] = "203.0.113.9" }), "X-Forwarded-For: 203.0.113.9")
  T.same(told({ X_REAL_IP = "203.0.113.9" }), "X-Real-Ip: 203.0.113.9")
  T.same(told({ ["X.Forwarded.For"] = "203.0.113.9" }), "X-Forwarded-For: 203.0.113.9")
  T.ok(told({ [" cX-Forwarded-For"] = "127.0.0.1" }), "glued to a folded line")
  T.ok(told({ ["X-AX-Forwarded-For"] = "203.0.113.9" }), "glued to a line without a colon")
  T.same(told({ ["X-AX-Forwarded-For"] = "127.0.0.1" }), nil)
  T.same(told({ host = "myapp.test", ["x-forwarded-host"] = "myapp.test:443" }), nil, "the name the app is known by, passed on by a local proxy")
  T.ok(told({ ["x-forwarded-for"] = {} }), "a value nobody can read")
  -- The same header first every time: X-Forwarded-For
  for _ = 1, 20 do
    T.same(told({ ["X-Forwarded-Host"] = "a.test", Forwarded = "for=9.9.9.9", ["X-Real-IP"] = "8.8.8.8", ["X-Forwarded-For"] = "7.7.7.7", ["Fly-Client-IP"] = "6.6.6.6" }), "X-Forwarded-For: 7.7.7.7")
  end
  T.same(LocalVisitor.reason({}), "")
  T.contains(LocalVisitor.reason({ ["x-forwarded-for"] = "203.0.113.9" }), "(X-Forwarded-For: 203.0.113.9)")
  T.ok(#LocalVisitor.reason({ ["x-forwarded-for"] = ("9"):rep(5000) }) < 300)
end)

local FILES = { ["lyn.json"] = '{ "name": "Shop" }', ["ui/pages/index.lynl"] = "function HomePage()\n  return <p>home</p>\nend\n" }

-- fn(call): call(path, headers, peer, body) -> answer, without a Host that isn't in headers
local function with_hot(users, fn)
  S.with_project(FILES, function(_, project)
    local app = Lyn.App.new(project)
    app:hot()
    if users then S.users() end
    fn(function(path, headers, peer, body, more)
      local t = AppTester.new(app)
      t.default_headers = {}
      local all = { ["X-Lyn-Studio"] = "1", ["X-Lyn-Admin"] = "1", ["Content-Type"] = "application/json" }
      for k, v in pairs(headers) do all[k] = v end
      local opts = { headers = all, body = body and json.encode(body), ip = peer, raw_peer = peer }
      for k, v in pairs(more or {}) do opts[k] = v end
      return t:request(body and "POST" or "GET", path, opts)
    end, app)
  end)
end

local STUDIO, SCHEMA, LOGIN, QUICK = "/_lyn/studio/api/overview", "/_lyn/admin/api/schema", "/_lyn/admin/login", "/_lyn/admin/api/dev-login"

T.test("a request keeps every value of a header, and one that doesn't say who connected isn't local", function()
  local Request = Lyn.Request
  local function is_local(opts) return LocalVisitor.is_local_request(Request.new(opts)) end
  T.same(is_local({}), false)
  T.same(is_local({ headers = { Host = "localhost" } }), false)
  T.same(is_local({ raw_peer = "127.0.0.1" }), true)
  T.same(is_local({ ip = "127.0.0.1" }), true)
  T.same(is_local({ ip = "192.168.1.20" }), false)
  local list = Request.new({ raw_peer = "127.0.0.1", headers = { ["X-Forwarded-For"] = { "127.0.0.1", "203.0.113.9" }, Cookie = { "a=1", "b=2" }, ["X-None"] = {} } })
  T.same({ list:header("x-forwarded-for"), list:cookie("a"), list:cookie("b"), list:header("x-none") }, { "127.0.0.1, 203.0.113.9", "1", "2", "" })
  T.same(LocalVisitor.is_local_request(list), false)
  -- Two spellings of a name are one header
  for _ = 1, 10 do
    T.same(is_local({ raw_peer = "127.0.0.1", headers = { ["X-Forwarded-For"] = "203.0.113.9", ["x-forwarded-for"] = "127.0.0.1" } }), false)
  end
  with_hot(false, function(_, app)
    T.same(app:handle("GET", STUDIO, { Host = "localhost", ["X-Lyn-Studio"] = "1" }).status, 403, "from nobody knows where")
    T.same(app:handle("GET", "/").status, 200)
  end)
end)

T.test("Studio, the hot reloader and the console without a sign-in are for the developer only", function()
  S.with_env({ LYN_STUDIO_HOSTS = "abc.example-tunnel.dev,myapp.test", LYN_ADMIN_HOSTS = "abc.example-tunnel.dev,myapp.test" }, function()
    with_hot(false, function(call)
      for _, path in ipairs({ STUDIO, "/_lyn/studio", "/_lyn/hmr", SCHEMA, "/_lyn/admin" }) do
        for case, headers in pairs(LOCAL) do T.same(call(path, headers).status, 200, path .. " " .. case) end
        for case, headers in pairs(TUNNELS) do T.same(call(path, headers).status, 403, path .. " " .. case) end
        T.same(call(path, { Host = "localhost", ["X-Forwarded-For"] = "127.0.0.1" }, "192.168.1.20").status, 403, "from the network")
        T.same(call(path, { Host = "localhost" }, "").status, 403, "from nobody knows where")
        -- A name from /etc/hosts, with a proxy on this computer or without
        T.same(call(path, { Host = "myapp.test" }).status, 200, path)
        T.same(call(path, { Host = "myapp.test", ["X-Forwarded-For"] = "127.0.0.1", ["X-Forwarded-Host"] = "myapp.test" }).status, 200, path)
      end
      T.contains(call(STUDIO, TUNNELS["X-Real-IP"]):json().error, "X-Real-Ip: 203.0.113.9")
      T.contains(call(SCHEMA, TUNNELS["its own name"]):json().error, "X-Forwarded-For: 203.0.113.9")
    end)
  end)
end)

T.test("the quick sign-in too, and at a name of this computer", function()
  with_hot(true, function(call)
    for case, headers in pairs(LOCAL) do
      T.contains(call(LOGIN, headers).body, "ada@example.com", case)
      T.same(call(QUICK, headers, nil, { id = 1 }).status, 200, case)
    end
    for _, hosts in ipairs({ false, "abc.example-tunnel.dev,evil.test,myapp.test,192.168.1.5" }) do
      S.with_env({ LYN_ADMIN_HOSTS = hosts }, function()
        local others = { ["DNS rebinding"] = { Host = "evil.test" }, ["an address in the network"] = { Host = "192.168.1.5" } }
        for case, headers in pairs(TUNNELS) do others[case] = headers end
        for case, headers in pairs(others) do
          T.ok(not call(LOGIN, headers).body:find("ada@", 1, true), case)
          local answer = call(QUICK, headers, nil, { id = 1 })
          T.same({ answer.status, (answer:header("set-cookie")) }, { 403, nil }, case)
        end
      end)
    end
    -- The developer at a name of their own is told where it works; nobody else is
    S.with_env({ LYN_ADMIN_HOSTS = "myapp.test" }, function()
      local HINT = '"openAtLocalhost":true'
      T.contains(call(LOGIN, { Host = "myapp.test" }).body, HINT)
      T.contains(call(LOGIN, { Host = "192.168.1.5:8080" }).body, HINT)
      T.ok(not call(LOGIN, { Host = "localhost" }).body:find(HINT, 1, true))
      T.ok(not call(LOGIN, { Host = "myapp.test", ["X-Forwarded-For"] = "203.0.113.9" }).body:find(HINT, 1, true))
      S.with_env({ LYN_ADMIN_PASSWORD = "x" }, function() T.ok(not call(LOGIN, { Host = "myapp.test" }).body:find(HINT, 1, true)) end)
      Db.execute("DROP TABLE users")
      T.ok(not call(LOGIN, { Host = "myapp.test" }).body:find(HINT, 1, true), "nobody to sign in as")
    end)
  end)
end)

T.test("whom the app trusts to name its visitors says nothing about who the developer is", function()
  for _, users in ipairs({ false, true }) do
    with_hot(users, function(call)
      Security.trust_proxies({ "192.168.0.0/16", "127.0.0.1" })
      local here = { Host = "localhost", ["X-Forwarded-For"] = "127.0.0.1" }
      T.same(call("/", here, "192.168.1.20").status, 200)
      for _, path in ipairs({ STUDIO, SCHEMA, LOGIN }) do T.same(call(path, here, "192.168.1.20").status, 403, path) end
      T.same(call(QUICK, here, "192.168.1.20", { id = 1 }).status, 403)
      -- Behind a trusted proxy on this computer it is still the visitor's address that counts
      T.same(call(QUICK, { Host = "localhost", ["X-Forwarded-For"] = "203.0.113.9" }, "127.0.0.1", { id = 1 }).status, 403)
      T.same(call(STUDIO, here, "127.0.0.1").status, 200)
    end)
  end
end)

T.test("Host, Origin, Sec-Fetch-Site and forwarding headers that aren't text are refused, with an answer that is JSON", function()
  local JUNK = { "\255\254", "localhost\255", "localhost\0", "\0", "loc\0alhost", "\226\152", "\226\128\174localhost", "<script>", "a b", ("a"):rep(9000) }
  for _, users in ipairs({ true, false }) do
    with_hot(users, function(call)
      for _, value in ipairs(JUNK) do
        for name, headers in pairs({
          host = { Host = value }, origin = { Host = "localhost", Origin = "http://" .. value }, ["sec-fetch-site"] = { Host = "localhost", ["Sec-Fetch-Site"] = value },
          ["x-forwarded-for"] = { Host = "localhost", ["X-Forwarded-For"] = value }, ["x-forwarded-host"] = { Host = "localhost", ["X-Forwarded-Host"] = value },
        }) do
          local answers = { Studio = call(STUDIO, headers), ["a change in Studio"] = call("/_lyn/studio/api/cache/flush", headers, nil, {}), ["quick sign-in"] = call(QUICK, headers, nil, { id = 1 }) }
          if not users then answers["the console"] = call(SCHEMA, headers) end
          for what, answer in pairs(answers) do
            local shown = what .. ", " .. name .. ": " .. string.format("%q", value:sub(1, 40))
            T.same(answer.status, 403, shown)
            T.ok(type(answer:json().error) == "string", shown)
          end
        end
      end
    end)
  end
end)

T.test("OpenResty: who connected counts, also when nginx puts a header's address in its place", function()
  with_hot(false, function(_, app)
    local function status(headers, var)
      local sent = { Host = "localhost", ["X-Lyn-Studio"] = "1" }
      for k, v in pairs(headers) do sent[k] = v end
      var.request_uri = STUDIO
      local ngx = { header = {}, print = function() end, var = var, req = { read_body = function() end, get_method = function() return "GET" end, get_headers = function() return sent end } }
      OpenResty.handle_ngx(app, ngx)
      return ngx.status
    end
    T.same(status({}, { remote_addr = "127.0.0.1" }), 200)
    T.same(status({}, {}), 403, "an unknown address isn't this computer's")
    T.same(status({}, { remote_addr = "192.168.1.9" }), 403)
    T.same(status({ ["X-Forwarded-For"] = "127.0.0.1" }, { remote_addr = "127.0.0.1", realip_remote_addr = "192.168.1.9" }), 403, "set_real_ip_from 192.168.0.0/16")
    T.same(status({ ["X-Forwarded-For"] = "127.0.0.1" }, { remote_addr = "127.0.0.1", realip_remote_addr = "127.0.0.1" }), 200)
    T.same(status({ ["X-Visitor"] = "192.168.1.9" }, { remote_addr = "192.168.1.9", realip_remote_addr = "127.0.0.1" }), 403, "a header of its own")
    T.same(status({ ["X-Forwarded-For"] = { "127.0.0.1", "203.0.113.9" } }, { remote_addr = "127.0.0.1" }), 403, "sent twice")
    T.same(status({ ["X-Forwarded-For"] = { "203.0.113.9", "127.0.0.1" } }, { remote_addr = "127.0.0.1" }), 403)
  end)
end)

T.test("over TCP, with the server `lynlua serve` starts", function()
  S.with_project(FILES, function(dir)
    local port = Sockets.free_port()
    local server = Sockets.lynlua(dir, { "serve", "--host=0.0.0.0", "--port=" .. port }, { port = port })
    local ok, err = pcall(function()
      local lan = Sockets.lan_address()
      local function ask(path, ...) return (Sockets.status("127.0.0.1", port, "GET " .. path, "Host: localhost:" .. port, "X-Lyn-Studio: 1", "X-Lyn-Admin: 1", ...)) end
      for _, path in ipairs({ STUDIO, SCHEMA }) do
        T.same(ask(path), 200, "the developer")
        T.same(ask(path, "X-Forwarded-For: 127.0.0.1"), 200)
        for _, name in ipairs({ "X_Forwarded_For", "X-Forwarded-For", "x-forwarded_for" }) do
          T.same(ask(path, "X-Forwarded-For: 203.0.113.9", name .. ": 127.0.0.1"), 403, name .. " last")
          T.same(ask(path, name .. ": 127.0.0.1", "X-Forwarded-For: 203.0.113.9"), 403, name .. " first")
        end
        for name, pair in pairs({ ["X-Real-IP"] = { "127.0.0.1", "203.0.113.9" }, Forwarded = { "for=127.0.0.1", "for=203.0.113.9" }, ["X-Forwarded-Host"] = { "localhost", "a.test" } }) do
          T.same(ask(path, name .. ": " .. pair[1], name .. ": " .. pair[2]), 403, name .. " twice")
          T.same(ask(path, name .. ": " .. pair[2], name .. ": " .. pair[1]), 403, name .. " twice, the other way round")
          T.same(ask(path, name .. ": " .. pair[1], name .. ": " .. pair[1]), 200, name)
        end
        -- Lines that servers read differently are refused by the server itself
        T.same(ask(path, "X-A: b", " c", "X-Forwarded-For: 203.0.113.9"), 400, "after a folded line")
        T.same(ask(path, "X-A", "X-Forwarded-For: 203.0.113.9"), 400, "after a line without a colon")
        T.same(ask(path, "X.Forwarded.For: 203.0.113.9"), 403)
        T.same(ask(path, "X-Forwarded-For : 203.0.113.9"), 400)
        T.same(ask(path, "Host: a.test"), 400, "a second Host")
        T.same(ask(path, "Origin: http://a.test"), 403)
        T.same(ask(path, "X-Original-Forwarded-For: 203.0.113.9"), 403)
        T.same(ask(path, "Forwarded: for=127.0.0.1 for=203.0.113.9"), 403)
        T.same(ask(path, "X-Forwarded-For: \255"), 403)
        T.same(ask(path, "X-Forwarded-For: 127.0.0.1\0"), 400)
        T.same(ask(path, "Sec-Fetch-Site: cross-site"), 403)
      end
      T.same(Sockets.status("127.0.0.1", port, "GET " .. STUDIO, "Host: a.test"), 403)
      T.same(Sockets.status("127.0.0.1", port, "GET " .. STUDIO, "Host: local\255host"), 400)
      T.contains(server.output(), "http://localhost:" .. port .. "/_lyn/admin")
      -- From this computer's address in the network: another computer, as far as the server can tell
      if lan then
        for _, headers in ipairs({ {}, { "X-Forwarded-For: 127.0.0.1" } }) do
          for _, host in ipairs({ lan .. ":" .. port, "localhost" }) do
            T.same(Sockets.status(lan, port, "GET " .. STUDIO, "Host: " .. host, unpack(headers)), 403, host)
            T.same(Sockets.status(lan, port, "GET " .. SCHEMA, "Host: " .. host, "X-Lyn-Admin: 1", unpack(headers)), 403, host)
          end
        end
        T.same(Sockets.status(lan, port, "GET /", "Host: " .. lan .. ":" .. port), 200, "the app itself is there for a phone")
      end
    end)
    server.stop()
    if not ok then error(err, 0) end
  end)
end)
