-- Exhaustive tests for Studio (all 28 endpoints + DNS rebinding/CSRF), AdminPanel (all endpoints + login/403/RBAC),
-- Profiler secret redaction, ErrorPage, HMR fingerprinting, and live TCP DevServer HTTP + SSE push!
local T = require("harness")
local Lyn = require("lyn")
local Admin = require("lyn.admin.admin")
local Profiler = require("lyn.dev.profiler")
local ErrorPage = require("lyn.dev.error_page")
local Hmr = require("lyn.dev.hmr")
local RemoteRegistry = require("lyn.ui.remote_registry")
local AppTester = require("lyn.testing.app_tester")
local Scaffold = require("lyn.ui.scaffold")
local Request = require("lyn.http.request")
local Response = require("lyn.http.response")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

local SH = { ["X-Lyn-Studio"] = "1", Origin = "http://localhost:8000", ["Sec-Fetch-Site"] = "same-origin" }
local AH = { ["X-Lyn-Admin"] = "1", Origin = "http://localhost:8000", ["Sec-Fetch-Site"] = "same-origin" }

T.test("Studio all 28 API endpoints, DNS rebinding guard, CSRF guard, SQL read-only guard", function()
  Lyn.Db.reset(); Lyn.Auth.reset(); Lyn.Session.reset(); Lyn.Permissions.reset(); Lyn.Queue.reset(); Lyn.ComponentRegistry.reset(); Lyn.ServerRegistry.reset(); Admin.reset()
  local dir = fs.mkdtemp("lyn-studio-test")
  Scaffold.scaffold_app(dir, { preset = "saas" })
  local proj = Lyn.Project.from_config(fs.join(dir, "lyn.json"))
  local app = Lyn.App.new(proj):hot()
  Lyn.Migrator.migrate(fs.join(dir, "database", "migrations"))
  Lyn.Db.table("users"):insert({ name = "StudioAdmin", email = "s@t.io", password_hash = Lyn.Auth.hash("pw"), role = "admin" })
  Lyn.Queue.register("demo_job", function() return { ok = true } end)
  Lyn.Queue.dispatch("demo_job", { x = 1 })

  local t = AppTester.new(app)
  -- Security: DNS rebinding Host rejected; Cross-site rejected; missing X-Lyn-Studio rejected
  t:get("/_lyn/studio", { Host = "evil.example" }):assert_status(403)
  t:get("/_lyn/studio", { ["Sec-Fetch-Site"] = "cross-site" }):assert_status(403)
  t:post("/_lyn/studio/api/profiler/clear", {}):assert_status(403)
  t:get("/_lyn/studio/api/profiler/clear", SH):assert_status(405)

  -- HTML UI
  t:get("/_lyn/studio"):assert_ok():assert_see("Lyn Studio")
  t:get("/_lyn/studio/unknown"):assert_status(404)
  t:get("/_lyn/studio/api/nope", SH):assert_status(404)

  -- Core Studio endpoints
  t:get("/_lyn/studio/api/overview", SH):assert_ok():assert_json({ navigation = "spa" })

  -- .env: a secret's middle is hidden in the overview; Unmask and Copy fetch it with a POST from Studio's page only
  local secret = "sk_live_0123456789abcdef3f9a"
  Lyn.Env.set("LYN_STUDIO_T_SECRET", secret)
  Lyn.Env.set("LYN_STUDIO_T_NAME", "Board")
  fs.setenv("LYN_STUDIO_T_PROCESS_ONLY_KEY", "from-process")
  local ov = t:get("/_lyn/studio/api/overview", SH):assert_ok()
  local env_rows = {}
  for _, r in ipairs(ov:json().env) do env_rows[r.key] = r end
  T.eq(env_rows.LYN_STUDIO_T_SECRET.value, "sk_l••••••••3f9a")
  T.eq(env_rows.LYN_STUDIO_T_SECRET.masked, true)
  T.eq(env_rows.LYN_STUDIO_T_NAME.value, "Board")
  T.eq(env_rows.LYN_STUDIO_T_NAME.masked, false)
  T.ok(not ov.body:find(secret, 1, true), "the overview never carries the full secret")
  local reveal = "/_lyn/studio/api/env/reveal"
  t:post(reveal, { key = "LYN_STUDIO_T_SECRET" }, SH):assert_ok():assert_json({ key = "LYN_STUDIO_T_SECRET", value = secret })
  t:get(reveal, SH):assert_status(405)
  t:post(reveal, { key = "LYN_STUDIO_T_SECRET" }, { Origin = "http://localhost:8000", ["Sec-Fetch-Site"] = "same-origin" }):assert_status(403)
  t:post(reveal, { key = "LYN_STUDIO_T_SECRET" }, { ["X-Lyn-Studio"] = "1", ["Sec-Fetch-Site"] = "cross-site" }):assert_status(403)
  t:post(reveal, { key = "LYN_STUDIO_T_SECRET" }, { ["X-Lyn-Studio"] = "1", Origin = "https://evil.example" }):assert_status(403)
  t:post(reveal, { key = "LYN_STUDIO_T_PROCESS_ONLY_KEY" }, SH):assert_status(404)
  t:post(reveal, { key = "LYN_STUDIO_T_NOT_LOADED" }, SH):assert_status(404)
  Lyn.Env.unset("LYN_STUDIO_T_SECRET"); Lyn.Env.unset("LYN_STUDIO_T_NAME"); fs.unsetenv("LYN_STUDIO_T_PROCESS_ONLY_KEY")
  t:get("/_lyn/studio/api/routes", SH):assert_ok()
  t:get("/_lyn/studio/api/services", SH):assert_ok()
  t:get("/_lyn/studio/api/middlewares", SH):assert_ok()
  t:get("/_lyn/studio/api/diagnostics", SH):assert_ok()

  -- Impersonation
  t:get("/_lyn/studio/api/impersonation", SH):assert_ok()
  t:post("/_lyn/studio/api/impersonation/start", { email = "s@t.io" }, SH):assert_ok():assert_json({ ok = true, isImpersonating = true })
  t:post("/_lyn/studio/api/impersonation/stop", {}, SH):assert_ok():assert_json({ ok = true, isImpersonating = false })

  -- DB browser, SQL runner read-only guard & write mode, migrations
  t:get("/_lyn/studio/api/db/tables", SH):assert_ok():assert_json({ connected = true })
  t:get("/_lyn/studio/api/db/rows?table=users", SH):assert_ok()
  t:post("/_lyn/studio/api/db/query", { sql = "SELECT COUNT(*) AS c FROM users" }, SH):assert_ok():assert_json({ type = "select", count = 1 })
  t:post("/_lyn/studio/api/db/query", { sql = "DELETE FROM users" }, SH):assert_status(403)
  t:post("/_lyn/studio/api/db/query", { sql = "UPDATE users SET role='lead'", allowWrite = true }, SH):assert_ok():assert_json({ type = "statement", affected = 1 })
  t:get("/_lyn/studio/api/migrations", SH):assert_ok()
  t:post("/_lyn/studio/api/migrations/run", json.object({}), SH):assert_ok()
  t:post("/_lyn/studio/api/migrations/rollback", json.object({}), SH):assert_ok()
  t:post("/_lyn/studio/api/migrations/run", json.object({}), SH):assert_ok()

  -- Queue endpoints
  t:get("/_lyn/studio/api/queue", SH):assert_ok()
  t:post("/_lyn/studio/api/queue/work", "{}", SH):assert_ok():assert_json({ ok = true, processed = 1 })
  t:post("/_lyn/studio/api/queue/retry", { all = true }, SH):assert_ok()
  t:post("/_lyn/studio/api/queue/forget", { all = true }, SH):assert_ok()

  -- Profiler endpoints
  t:get("/"):assert_ok()
  t:get("/_lyn/studio/api/profiler", SH):assert_ok()
  t:post("/_lyn/studio/api/profiler/clear", {}, SH):assert_ok()

  -- UI Kit, CRUD generator, Export/Install bundle, and Remote Registry (mocked)
  t:get("/_lyn/studio/api/ui/catalog", SH):assert_ok()
  t:post("/_lyn/studio/api/ui/add", { name = "Pagination", force = true }, SH):assert_ok():assert_json({ ok = true })
  t:post("/_lyn/studio/api/ui/crud", { model = "Widget", fields = "title:string,price:float", force = true }, SH):assert_ok():assert_json({ ok = true })
  local exp = t:post("/_lyn/studio/api/ui/export", { file = "ui/components/Pagination.lynl", version = "9.0.0" }, SH):assert_ok():json()
  T.ok(exp.ok and exp.bundle.schema == "lyn-ui/v1")
  t:post("/_lyn/studio/api/ui/install", { bundle = json.encode(exp.bundle), force = true }, SH):assert_ok():assert_json({ ok = true })

  RemoteRegistry.clear_cache()
  RemoteRegistry.use_fetcher(function(url)
    if url:find("/commits/", 1, true) then return { status = 200, body = json.encode({ sha = ("a1"):rep(20) }) } end
    if url:find("registry.json", 1, true) then
      return { status = 200, body = json.encode({ components = { { name = "Badge", version = "1.0.0", category = "Display", tags = { "ui" }, file = "components/Badge.lynl", demo = "components/Demo.lynl" } } }) }
    end
    if url:find("Demo.lynl", 1, true) then
      return { status = 200, body = "function Demo()\n  return <p><Badge /></p>\nend\n" }
    end
    return { status = 200, body = "function Badge()\n  return <span>ok</span>\nend\n" }
  end)
  t:get("/_lyn/studio/api/ui/remote?repo=org/repo&branch=main", SH):assert_ok()
  t:get("/_lyn/studio/api/ui/remote/preview?repo=org/repo&branch=main&file=components/Badge.lynl", SH):assert_ok()
  t:get("/_lyn/studio/api/ui/remote/demo?repo=org/repo&branch=main&file=components/Badge.lynl&demo=components/Demo.lynl", { ["Sec-Fetch-Site"] = "same-origin" }):assert_ok()
  t:post("/_lyn/studio/api/ui/remote/install", { repo = "org/repo", branch = "main", file = "components/Badge.lynl", force = true }, SH):assert_ok():assert_json({ ok = true })
  RemoteRegistry.use_fetcher(nil)

  Lyn.Db.reset()
  fs.rm_rf(dir)
end)

T.test("AdminPanel login, localhost dev-login, rate limit, RBAC API, 403 page, invoke & validation errors", function()
  Lyn.Db.reset(); Lyn.Auth.reset(); Lyn.Session.reset(); Lyn.Permissions.reset(); Lyn.RateLimiter.reset(); Admin.reset()
  local dir = fs.mkdtemp("lyn-admin-test")
  Scaffold.scaffold_app(dir, { preset = "saas" })
  local proj = Lyn.Project.from_config(fs.join(dir, "lyn.json"))
  local app = Lyn.App.new(proj):admin({ title = "Test Admin", ability = "admin" })
  Lyn.Migrator.migrate(fs.join(dir, "database", "migrations"))
  local uid = Lyn.Db.table("users"):insert_get_id({ name = "Root", email = "root@t.io", password_hash = Lyn.Auth.hash("secret99"), role = "admin" })
  local m_id = Lyn.Db.table("users"):insert_get_id({ name = "Regular", email = "user@t.io", password_hash = Lyn.Auth.hash("user99"), role = "member" })
  Lyn.Auth.define_gate("admin", function(u) return u and u.role == "admin" end)

  Admin.group("Reports", { icon = "bar-chart", order = 10 })
  Admin.register("kpis", function() return { users = 2 } end, { group = "Reports", type = Admin.STATS, title = "KPIs" })
  Admin.register("bad_form", function() Lyn.ValidationError.raise({ title = { "Required" } }) end, { group = "Reports", type = Admin.FORM, title = "Fail Form" })

  local t = AppTester.new(app)
  -- Unauthenticated HTML gets built-in Login page; with a rule about who may come in it lists no accounts
  T.ok(not t:get("/_lyn/admin"):assert_ok():assert_see("Sign in to Test Admin").body:find("root@t.io", 1, true))
  t:get("/_lyn/admin/login"):assert_ok():assert_see("Admin Authentication")
  t:get("/_lyn/admin/api/schema", AH):assert_status(401)
  -- Non-admin user gets 403 on login
  t:post("/_lyn/admin/api/login", { email = "user@t.io", password = "user99" }, AH):assert_status(403)
  -- Wrong password gets 401
  t:post("/_lyn/admin/api/login", { email = "root@t.io", password = "wrong" }, AH):assert_status(401)
  -- Valid admin login succeeds
  t:post("/_lyn/admin/api/login", { email = "root@t.io", password = "secret99" }, AH):assert_ok():assert_json({ ok = true })
  t:get("/_lyn/admin"):assert_ok():assert_see("Application Admin Console")
  local sch = t:get("/_lyn/admin/api/schema", AH):assert_ok():json()
  T.ok(sch.ok and sch.loggedIn and sch.counts.total >= 2)
  t:post("/_lyn/admin/api/invoke", { id = "registered:kpis", args = {} }, AH):assert_ok()
  t:post("/_lyn/admin/api/invoke", { id = "registered:bad_form", args = {} }, AH):assert_status(422)

  -- RBAC API endpoints
  t:get("/_lyn/admin/api/rbac", AH):assert_ok():assert_json({ ok = true, dbAvailable = true })
  t:post("/_lyn/admin/api/rbac/permissions", { key = "reports.export", label = "Export Reports", category = "Reports" }, AH):assert_ok()
  local r_res = t:post("/_lyn/admin/api/rbac/roles", { name = "Analyst", permissions = { "reports.*" } }, AH):assert_ok():json()
  local g_res = t:post("/_lyn/admin/api/rbac/groups", { name = "BI Team", roleIds = { r_res.role.id }, memberIds = { tostring(uid) } }, AH):assert_ok():json()
  local insp = t:get("/_lyn/admin/api/rbac/inspect?userId=" .. uid .. "&check=reports.export", AH):assert_ok():json()
  T.ok(insp.check.allowed == true)
  t:delete("/_lyn/admin/api/rbac/groups", { id = g_res.group.id }, AH):assert_ok()
  t:delete("/_lyn/admin/api/rbac/roles", { id = r_res.role.id }, AH):assert_ok()
  t:delete("/_lyn/admin/api/rbac/permissions", { key = "reports.export" }, AH):assert_ok()

  -- Logout + Dev quick sign-in
  t:post("/_lyn/admin/api/logout", {}, AH):assert_ok()
  t:post("/_lyn/admin/api/dev-login", { id = uid }, AH):assert_status(403) -- the app has a rule of its own
  local open = AppTester.new(Lyn.App.new(proj):admin({ title = "Test Admin" }))
  open:get("/_lyn/admin"):assert_ok():assert_see("Quick Admin Sign-In"):assert_see("root@t.io")
  open:post("/_lyn/admin/api/dev-login", { id = uid }, AH):assert_ok():assert_json({ ok = true })

  -- 403 Forbidden HTML page when signed in as member without admin ability
  t:clear_cookies():acting_as({ id = m_id, name = "Regular", email = "user@t.io", role = "member" })
  t:get("/_lyn/admin"):assert_status(403):assert_see("403 — Access Denied")

  Lyn.Db.reset()
  fs.rm_rf(dir)
end)

T.test("Profiler secret redaction, ErrorPage rendering, and HMR fingerprinting change detection", function()
  local dir = fs.mkdtemp("lyn-dev-test")
  local prof = Profiler.new(dir)
  local req = Request.new({
    method = "POST", uri = "/login",
    headers = { Authorization = "Bearer topsecret", Cookie = "sid=abc", ["Content-Type"] = "application/json" },
    body = json.encode({ email = "a@b.c", password = "supersecretpassword", nested = { api_key = "k123" } }),
  })
  prof:record(req, Response.json({ ok = true }), { kind = "endpoint", pattern = "/login", handler = "login" }, {}, 4.5, nil)
  local ent = prof:entries()[1]
  T.eq(ent.headers.authorization, "••••••••")
  T.eq(ent.params.body.password, "••••••••")
  T.eq(ent.params.body.nested.api_key, "••••••••")
  prof:clear()
  T.eq(#prof:entries(), 0)

  -- ErrorPage HTML rendering
  local ep = ErrorPage.render("boom at line 1", nil, req, { { sql = "SELECT 1", durationMs = 0.2 } })
  T.eq(ep.status, 500)
  T.contains(ep.body, "boom at line 1")

  -- HMR fingerprinting detects code & CSS changes
  dir = fs.join(dir, "app") -- (a new app wants an empty folder)
  Scaffold.scaffold_app(dir, { preset = "default" })
  local proj = Lyn.Project.from_config(fs.join(dir, "lyn.json"))
  local hmr = Hmr.new(proj, proj:public_path())
  T.ok(#hmr:watch_list().code >= 1)
  local fp1 = hmr:fingerprint()
  fs.write_atomic(fs.join(dir, "public", "style.css"), "body { color: red; }\n")
  local fp2 = hmr:fingerprint()
  T.ok(fp1.css ~= fp2.css)
  T.ok(fp2.changed ~= nil and #fp2.changed >= 1)
  fs.rm_rf(dir)
end)

T.test("Live TCP DevServer serves HTTP and pushes HMR SSE on ephemeral port", function()
  local dir = fs.mkdtemp("lyn-srv-test")
  Scaffold.scaffold_app(dir, { preset = "default" })
  local script = fs.join(dir, "run_srv.lua")
  local port_file = fs.join(dir, "port.txt")
  fs.write_file(script, string.format([[
package.path = %q .. ";" .. package.path
local Lyn = require("lyn")
local DevServer = require("lyn.http.dev_server")
local fs = require("lyn.util.fs")
local proj = Lyn.Project.from_config(%q)
local app = Lyn.App.new(proj):hot()
local srv = DevServer.new(app, { host = "127.0.0.1", port = 0, quiet = true })
local port = srv:bind()
fs.write_atomic(%q, tostring(port))
local deadline = fs.hrtime_ms() + 120000 -- (until the test is done with it)
while fs.hrtime_ms() < deadline and not fs.exists(%q) do
  srv:step(20)
end
srv:stop()
]], T.root .. "/lua/?.lua;" .. T.root .. "/lua/?/init.lua", fs.join(dir, "lyn.json"), port_file, port_file .. ".done"))

  -- B3: run the same interpreter as this test (not whatever "luajit" is on PATH) and keep its stderr for the error.
  local ChildProcess = require("lyn.util.child_process")
  local interp = arg and arg[-1] or "luajit"
  local interp_path = ChildProcess.which(interp) or ChildProcess.which("luajit")
  T.ok(interp_path, "LuaJIT interpreter not found (tried '" .. tostring(interp) .. "' and 'luajit' on PATH)")
  local log_file = fs.join(dir, "server.log")
  os.execute(ChildProcess.quote(interp_path) .. " " .. ChildProcess.quote(script) .. " >" .. ChildProcess.quote(log_file) .. " 2>&1 &")
  local port = nil
  for _ = 1, 1500 do
    local raw = fs.read_file(port_file)
    if raw and tonumber(raw) then port = tonumber(raw); break end
    fs.sleep_ms(20)
  end
  T.ok(port and port > 0, "DevServer did not bind ephemeral port (" .. interp_path .. "): " .. tostring(fs.read_file(log_file) or ""))

  local c1 = io.popen("curl -sS -m 30 http://127.0.0.1:" .. port .. "/")
  local body1 = c1:read("*a"); c1:close()
  T.contains(body1, "Welcome to")

  local c2 = io.popen("curl -sS -m 30 http://127.0.0.1:" .. port .. "/_lyn/hmr")
  local body2 = c2:read("*a"); c2:close()
  T.contains(body2, '"code"')

  local stream = require("sockets").open("127.0.0.1", port, "GET /_lyn/hmr HTTP/1.1\r\nHost: localhost\r\nAccept: text/event-stream\r\n\r\n")
  local sse = stream.read(30, "data:")
  stream.close()
  T.contains(sse, "data:")
  fs.write_file(port_file .. ".done", "")

  -- Also exercise DevServer in-process directly for coverage!
  local proj2 = Lyn.Project.from_config(fs.join(dir, "lyn.json"))
  local app2 = Lyn.App.new(proj2):hot()
  local srv2 = require("lyn.http.dev_server").new(app2, { host = "127.0.0.1", port = 0, quiet = true })
  T.ok(srv2:bind() > 0)
  srv2:step(1)
  local parsed_req = require("lyn.http.dev_server").parse_http_request("GET /hello HTTP/1.1\r\nHost: localhost\r\n\r\n", "127.0.0.1")
  T.eq(parsed_req.path, "/hello")
  srv2:stop()
  fs.rm_rf(dir)
end)

T.test("AdminPanel env login accepts both LYN_ADMIN_USER and LYN_ADMIN_EMAIL", function()
  local Env = require("lyn.config.env")
  local dir = fs.mkdtemp("lyn-admin-dual")
  fs.mkdir_p(fs.join(dir, "ui/pages"))
  fs.write_file(fs.join(dir, "lyn.json"), '{"name":"dual-test","ui":"ui"}')
  fs.write_file(fs.join(dir, "ui/pages/index.lynl"), "-- @route('/')\nfunction Home() return <p>Hi</p> end\n")

  local old_u, old_e, old_p = Env.get("LYN_ADMIN_USER"), Env.get("LYN_ADMIN_EMAIL"), Env.get("LYN_ADMIN_PASSWORD")
  Env.set("LYN_ADMIN_USER", "admin")
  Env.set("LYN_ADMIN_EMAIL", "admin@lynjsx.com")
  Env.set("LYN_ADMIN_PASSWORD", "secret-pass")

  local proj = Lyn.Project.from_config(fs.join(dir, "lyn.json"))
  local app = Lyn.App.new(proj):admin({ title = "Dual Env Admin" })
  local t = AppTester.new(app)

  t:post("/_lyn/admin/api/login", { email = "admin", password = "secret-pass" }, AH):assert_ok():assert_json({ ok = true })
  t:clear_cookies()
  t:post("/_lyn/admin/api/login", { email = "admin@lynjsx.com", password = "secret-pass" }, AH):assert_ok():assert_json({ ok = true })
  t:clear_cookies()
  t:post("/_lyn/admin/api/login", { email = "wrong", password = "secret-pass" }, AH):assert_status(401)

  Env.set("LYN_ADMIN_USER", old_u)
  Env.set("LYN_ADMIN_EMAIL", old_e)
  Env.set("LYN_ADMIN_PASSWORD", old_p)
  fs.rm_rf(dir)
end)
