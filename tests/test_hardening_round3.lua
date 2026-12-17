-- Regression tests for the third hardening round: .env read before App.new's checks, and the follow-ups to round 2.
-- See feedback/hardening-round3.md. Each one fails on the code before it, unless its name says "check only".
local T = require("harness")
local Lyn = require("lyn")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local Env = require("lyn.config.env")
local Request = require("lyn.http.request")
local Response = require("lyn.http.response")
local Security = require("lyn.http.security")
local UploadedFile = require("lyn.http.uploaded_file")
local AppTester = require("lyn.testing.app_tester")
local FileCompiler = require("lyn.compiler.file_compiler")
local Db, Auth, Permissions, Queue, Live = Lyn.Db, Lyn.Auth, Lyn.Permissions, Lyn.Queue, Lyn.Live

-- ---------------------------------------------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------------------------------------------

-- The variables these tests touch. Each test starts with none of them set, and the process gets back what it had.
local ENV_KEYS = {
  "APP_ENV", "LYN_ENV", "APP_KEY", "LYN_APP_KEY", "LYN_TRUSTED_PROXIES", "LYN_PBKDF2_ITERATIONS", "LYN_REDIRECT_HOSTS",
  "LYN_ALLOWED_ORIGINS", "LYN_MAX_BODY_BYTES", "LYN_ROUND3_SEEN",
}

local function clean_env(fn)
  local saved = {}
  for _, k in ipairs(ENV_KEYS) do saved[k] = fs.getenv(k) or false; Env.unset(k) end
  Lyn.reset_all()
  local ok, err = pcall(fn)
  for _, k in ipairs(ENV_KEYS) do
    Env.unset(k)
    if saved[k] then fs.setenv(k, saved[k]) end
  end
  Lyn.reset_all()
  if not ok then error(err, 0) end
end

local PAGE = [[
-- @route('/')
function HomePage()
  return (<div>home</div>)
end
]]

local function make_project(files)
  local dir = fs.mkdtemp("lyn-round3")
  local all = { ["lyn.json"] = [[{ "name": "round3", "sourceDir": "ui", "cacheDir": ".lyn-cache" }]], ["ui/pages/index.lynl"] = PAGE }
  for rel, content in pairs(files or {}) do all[rel] = content end
  for rel, content in pairs(all) do
    if content then fs.write_file(fs.join(dir, rel), content) end
  end
  return Lyn.Project.from_config(fs.join(dir, "lyn.json")), dir
end

local function boot_error(project)
  local ok, err = pcall(Lyn.App.new, project)
  return (not ok) and tostring(err) or nil
end

local KEY = ("k"):rep(40)

-- ---------------------------------------------------------------------------------------------------------------
-- .env is read before App.new checks APP_KEY and reads the LYN_* options
-- ---------------------------------------------------------------------------------------------------------------

T.test("R3 production with APP_KEY only in .env boots (LYN_ENV from the real environment)", function()
  clean_env(function()
    fs.setenv("LYN_ENV", "production")
    local project = make_project({ [".env"] = "APP_KEY=" .. KEY .. "\n" })
    T.eq(boot_error(project), nil)
    T.eq(Env.raw("APP_KEY"), KEY)
  end)
end)

T.test("R3 LYN_TRUSTED_PROXIES, LYN_REDIRECT_HOSTS and the body limit from .env take effect", function()
  clean_env(function()
    local app = Lyn.App.new((make_project({ [".env"] = table.concat({
      "LYN_TRUSTED_PROXIES=10.0.0.0/8",
      "LYN_REDIRECT_HOSTS=pay.example.com",
      "LYN_MAX_BODY_BYTES=2048",
    }, "\n") })))
    T.ok(Security.is_trusted_proxy("10.1.2.3"), "the proxy from .env is trusted")
    local req = Request.new({ method = "GET", uri = "/", headers = { ["X-Forwarded-For"] = "203.0.113.9" },
      ip = "10.1.2.3", raw_peer = "10.1.2.3" })
    T.eq(req.ip, "203.0.113.9", "the client address behind the proxy")
    T.ok(Security.is_allowed_external_redirect("https://pay.example.com/x"))
    local res = app:handle(Request.new({ method = "POST", uri = "/", body = ("x"):rep(4096),
      headers = { ["Content-Type"] = "application/x-www-form-urlencoded" } }))
    T.eq(res.status, 413)
  end)
end)

T.test("R3 a variable in the real environment wins over .env (check only)", function()
  clean_env(function()
    fs.setenv("LYN_TRUSTED_PROXIES", "192.0.2.1")
    fs.setenv("APP_KEY", KEY)
    fs.setenv("LYN_ENV", "production")
    Lyn.App.new((make_project({ [".env"] = "LYN_TRUSTED_PROXIES=10.0.0.0/8\nAPP_KEY=short\n" })))
    T.ok(Security.is_trusted_proxy("192.0.2.1"))
    T.ok(not Security.is_trusted_proxy("10.1.2.3"), ".env replaced the real environment")
    T.eq(Env.raw("APP_KEY"), KEY)
  end)
end)

T.test("R3 a missing or short key still stops production, with the same messages", function()
  clean_env(function()
    T.contains(boot_error((make_project({ [".env"] = "LYN_ENV=production\n" }))),
      "APP_KEY is not set: production needs APP_KEY (at least 32 random bytes)")
  end)
  clean_env(function()
    T.contains(boot_error((make_project({ [".env"] = "APP_ENV=production\nAPP_KEY=too-short\n" }))),
      "APP_KEY must be at least 32 bytes in production")
  end)
  clean_env(function()
    -- bootstrap.lua that turns production on itself is checked too, after it ran
    T.contains(boot_error((make_project({ ["bootstrap.lua"] = 'require("lyn.config.env").set("LYN_ENV", "production")\n' }))),
      "APP_KEY is not set")
  end)
end)

T.test("R3 LYN_PBKDF2_ITERATIONS from .env is used: it is read when a password is hashed", function()
  clean_env(function()
    Lyn.App.new((make_project({ [".env"] = "LYN_PBKDF2_ITERATIONS=1000\n" })))
    T.contains(Auth.hash("pw"), "$pbkdf2-sha256$1000$")
    Auth.configure({ pbkdf2_iterations = 1500 })
    T.contains(Auth.hash("pw"), "$pbkdf2-sha256$1500$", "Auth.configure wins")
  end)
end)

T.test("R3 .env is loaded once before bootstrap.lua, loading it again changes nothing, lyn.json can name or turn it off", function()
  clean_env(function()
    local project, dir = make_project({
      [".env"] = "LYN_ROUND3_SEEN=from-file\n",
      ["bootstrap.lua"] = [[
local Env = require("lyn.config.env")
_G.__round3_seen = os.getenv("LYN_ROUND3_SEEN")
return function(project) Env.load(project.root .. "/.env") end
]],
    })
    project:boot() -- what CLI commands (migrate, queue:work, schedule:run) do
    T.eq(_G.__round3_seen, "from-file", "bootstrap.lua sees .env")
    fs.write_file(fs.join(dir, ".env"), "LYN_ROUND3_SEEN=changed\n")
    project:load_env()
    Lyn.App.new(project)
    Env.load(fs.join(dir, ".env"))
    T.eq(Env.get("LYN_ROUND3_SEEN"), "from-file")
    _G.__round3_seen = nil
  end)
  clean_env(function()
    local project = make_project({
      ["lyn.json"] = [[{ "name": "round3", "sourceDir": "ui", "env": false }]],
      [".env"] = "LYN_ROUND3_SEEN=yes\n",
    })
    Lyn.App.new(project)
    T.eq(Env.get("LYN_ROUND3_SEEN"), nil, '"env": false')
  end)
  clean_env(function()
    local project = make_project({
      ["lyn.json"] = [[{ "name": "round3", "sourceDir": "ui", "env": "config/app.env" }]],
      ["config/app.env"] = "LYN_ROUND3_SEEN=named\n",
    })
    Lyn.App.new(project)
    T.eq(Env.get("LYN_ROUND3_SEEN"), "named")
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- @auth(redirect=) must be a local path; a bad trusted proxy list changes nothing
-- ---------------------------------------------------------------------------------------------------------------

T.test("R3 @auth(redirect=) to another site is a compile error that lynlua check reports", function()
  local fn = "function Secret()\n  return (<div>x</div>)\nend\n"
  local route = "-- @route('/secret')\n"
  for _, target in ipairs({ "https://sso.example.com/login", "//evil.example", "/\\\\evil.example" }) do
    local ok, err = pcall(FileCompiler.compile, route .. "-- @auth(redirect='" .. target .. "')\n" .. fn, "a.lynl")
    T.ok(not ok, target .. " compiled")
    T.contains(err, "redirect must be a path on this site")
  end
  T.ok(FileCompiler.compile(route .. "-- @auth(redirect='/login?next=1')\n" .. fn, "a.lynl"))
  T.ok(FileCompiler.compile(route .. "-- @auth('admin', '/signin')\n" .. fn, "a.lynl"))
  local project = make_project({ ["ui/pages/secret.lynl"] = route .. "-- @auth('admin', 'https://sso.example.com')\n" .. fn })
  local problems = project:check()
  T.eq(#problems, 1)
  T.contains(tostring(problems[1]), "redirect must be a path on this site")
end)

T.test("R3 a bad trusted proxy entry leaves the list in force as it was", function()
  clean_env(function()
    Security.trust_proxies({ "10.0.0.0/8" })
    T.ok(not pcall(Security.trust_proxies, { "192.0.2.1", "not-an-ip" }))
    T.ok(Security.is_trusted_proxy("10.1.2.3"), "the old list is still there")
    T.ok(not Security.is_trusted_proxy("192.0.2.1"), "half of the new one isn't")
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- Queue: a retried job is the same job again
-- ---------------------------------------------------------------------------------------------------------------

T.test("R3 a retried failed job keeps its owner, unique key, priority and attempts", function()
  Lyn.reset_all()
  Db.connect("sqlite::memory:")
  Queue.register("boom", function() error("down") end)
  local id = Queue.dispatch("boom", { n = 1 }, { owner_id = "7", unique_key = "report:7", priority = 5, max_attempts = 1 })
  T.eq(Queue.work_next().status, "failed")
  local failed = Queue.failed()[1]
  T.eq(failed.owner_id, "7")
  T.eq(failed.unique_key, "report:7")
  -- The person who presses Retry (signed in as 9) doesn't become the owner
  Auth.set_propagated_user({ id = 9 })
  local nid = Queue.retry(failed.id)
  Auth.clear_propagated_user()
  T.ok(nid and nid ~= id)
  local p = Queue.progress(nid)
  T.eq(p.owner_id, "7")
  T.ok(Queue.can_view_job(p, { id = 7 }))
  local job = Queue.list()[1]
  T.eq(job.unique_key, "report:7")
  T.eq(job.priority, 5)
  T.eq(job.max_attempts, 1)
  T.eq(Queue.dispatch("boom", {}, { unique_key = "report:7" }), nid, "the unique key holds again")

  -- No owner stays no owner
  Db.execute("DELETE FROM _lyn_jobs")
  Db.execute("DELETE FROM _lyn_job_unique_keys")
  Queue.dispatch("boom", {}, { owner_id = false, max_attempts = 1 })
  Queue.work_next()
  Auth.set_propagated_user({ id = 9 })
  local orphan = Queue.retry(Queue.failed()[1].id)
  Auth.clear_propagated_user()
  T.eq(Queue.progress(orphan).owner_id, nil)
end)

T.test("R3 a failed-jobs table from an older version gets the new columns (check only)", function()
  Lyn.reset_all()
  Db.connect("sqlite::memory:")
  Db.execute([[CREATE TABLE _lyn_failed_jobs (id INTEGER PRIMARY KEY AUTOINCREMENT, queue TEXT NOT NULL, name TEXT NOT NULL,
    payload TEXT NOT NULL, error TEXT NOT NULL, attempts INTEGER NOT NULL, failed_at INTEGER NOT NULL)]])
  Db.execute("INSERT INTO _lyn_failed_jobs (queue, name, payload, error, attempts, failed_at) VALUES ('default', 'old', '{}', 'x', 3, 1)")
  Queue.ensure_tables()
  local nid = Queue.retry(Queue.failed()[1].id)
  T.ok(nid)
  T.eq(Queue.list()[1].max_attempts, 3)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- Live: _lyn_live_events stays bounded without a scheduled Live.prune
-- ---------------------------------------------------------------------------------------------------------------

T.test("R3 published live events are pruned automatically, by count and by age", function()
  Lyn.reset_all()
  Db.connect("sqlite::memory:")
  local function count() return Db.select_one("SELECT COUNT(*) AS c FROM _lyn_live_events").c end
  T.eq(Live.retention().max_events, 100000)
  Live.retention({ max_events = 20, every = 10 })
  for i = 1, 105 do Live.publish("feed", { i = i }) end
  T.ok(count() <= 30, "kept " .. count() .. " events")
  local last = Live.since({ "feed" }, 0, 100)
  T.eq(last.events[#last.events].payload.i, 105, "the newest event is kept")

  Db.execute("UPDATE _lyn_live_events SET created_at = created_at - 7200")
  Live.retention({ max_age = 3600, max_events = false, every = 1 })
  Live.publish("feed", { i = 106 })
  T.eq(count(), 1, "events older than max_age")

  Live.retention({ every = 0 })
  for i = 1, 30 do Live.publish("feed", { i = i }) end
  T.eq(count(), 31, "every = 0 turns it off")
  T.ok(not pcall(Live.retention, { max_eventz = 1 }), "a misspelled option")
  T.ok(not pcall(Live.retention, { max_age = "1h" }), "not a number")
  Lyn.reset_all()
  T.eq(Live.retention().every, 1000, "reset_all restores the defaults")
end)

-- ---------------------------------------------------------------------------------------------------------------
-- Uploads: allowed_mimes compares the type of the content
-- ---------------------------------------------------------------------------------------------------------------

T.test("R3 allowed_mimes checks the type found in the content, not the one the client sent", function()
  local html = UploadedFile.new({ name = "photo.png", data = "<html><script>alert(1)</script>", mime_type = "image/png" })
  local ok, err = pcall(html.validate, html, { allowed_mimes = { "image/png", "image/jpeg" } })
  T.ok(not ok, "an HTML page labelled image/png")
  T.contains(json.encode(err.errors or err), "application/octet-stream")
  local png = UploadedFile.new({ name = "x", data = "\137PNG\r\n\26\n....", mime_type = "application/octet-stream" })
  T.ok(png:validate({ allowed_mimes = { "image/png" } }), "a PNG the client didn't label")
  local csv = UploadedFile.new({ name = "list.csv", data = "a,b\n1,2\n", mime_type = "application/vnd.ms-excel" })
  T.ok(csv:validate({ allowed_mimes = { "text/csv; charset=utf-8" } }))
  local docx = UploadedFile.new({ name = "cv.docx", data = "PK\3\4rest", mime_type = "application/zip" })
  T.ok(docx:validate({ allowed_mimes = { "application/vnd.openxmlformats-officedocument.wordprocessingml.document" } }))
end)

-- ---------------------------------------------------------------------------------------------------------------
-- Admin console: the per-account limit can't lock the administrator out of a device they used before
-- ---------------------------------------------------------------------------------------------------------------

local AH = { ["X-Lyn-Admin"] = "1", Origin = "http://localhost:8000", ["Sec-Fetch-Site"] = "same-origin",
  Host = "localhost:8000", ["Content-Type"] = "application/json" }

local function login(t, email, password, ip)
  return t:request("POST", "/_lyn/admin/api/login", {
    body = json.encode({ email = email, password = password }), headers = AH, ip = ip, raw_peer = ip,
  })
end

T.test("R3 admin sign-in: guessing from many addresses doesn't lock the administrator's own device", function()
  clean_env(function()
    for _, k in ipairs({ "USER", "EMAIL", "PASSWORD", "PASSWORD_HASH" }) do Env.unset("LYN_ADMIN_" .. k) end
    local app = Lyn.App.new((make_project()))
    Db.connect("sqlite::memory:")
    Db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, password_hash TEXT, role TEXT)")
    Auth.configure({ pbkdf2_iterations = 1000 })
    Db.execute("INSERT INTO users (id, name, email, password_hash, role) VALUES (1, 'Root', 'u1@t.io', ?, 'admin')", { Auth.hash("rootpw") })
    app:admin({ ability = "console" })
    Permissions.assign_role_to_user(1, Permissions.save_role({ name = "Console", permissions = { "console" } }))

    local mine = AppTester.new(app)
    login(mine, "u1@t.io", "rootpw", "192.0.2.10"):assert_ok()
    T.ok(mine.cookies.lyn_admin_device, "the device is remembered")

    local attacker = AppTester.new(app)
    local last
    for i = 1, 40 do
      last = login(attacker, "u1@t.io", "guess" .. i, "198.51.100." .. i).status
      if last == 429 then break end
    end
    T.eq(last, 429, "guessing spread over many addresses is still limited")
    T.eq(login(AppTester.new(app), "u1@t.io", "rootpw", "203.0.113.5").status, 429, "a new device waits")
    login(mine, "u1@t.io", "rootpw", "192.0.2.10"):assert_ok()

    -- The device has a limit of its own, and its cookie is worth nothing for another account
    for i = 1, 10 do T.eq(login(mine, "u1@t.io", "typo" .. i, "192.0.2." .. (20 + i)).status, 401) end
    T.eq(login(mine, "u1@t.io", "rootpw", "192.0.2.40").status, 429)
    local stolen = AppTester.new(app)
    stolen.cookies.lyn_admin_device = mine.cookies.lyn_admin_device
    T.eq(login(stolen, "U1@t.io", "x", "198.51.100.200").status, 429, "same account, any spelling: shared limit")
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- RPC: a middleware's refusal keeps its text
-- ---------------------------------------------------------------------------------------------------------------

T.test("R3 a middleware that refuses an RPC is heard: its status and its message", function()
  clean_env(function()
    local app = Lyn.App.new((make_project({ ["ui/api/acts.lynl"] = [[
-- @middleware('plan')
function export_all()
  return { ok = true }
end

-- @middleware('busy')
function busy_one()
  return { ok = true }
end

-- @middleware('page')
function html_one()
  return { ok = true }
end
]], ["ui/pages/acts.lynl"] = [[
-- @route('/acts')
function ActsPage()
  local msg = ""
  local function go()
    msg = tostring(export_all()) .. tostring(busy_one()) .. tostring(html_one())
  end
  return (<div><button onClick={go}>go</button>{msg}</div>)
end
]] })))
    local Attributes = require("lyn.http.attributes")
    Attributes.register_middleware("plan", function() return Response.json({ error = "Upgrade to export" }, 402) end)
    Attributes.register_middleware("busy", function() return Response.text("Slow down", 429) end)
    Attributes.register_middleware("page", function() return Response.html("<h1>no</h1>", 403) end)
    local t = AppTester.new(app)
    local r = t:rpc("ui.api.acts.export_all", {})
    T.eq(r.status, 402)
    T.contains(r.body, "Upgrade to export")
    r = t:rpc("ui.api.acts.busy_one", {})
    T.eq(r.status, 429)
    T.contains(r.body, "Slow down")
    r = t:rpc("ui.api.acts.html_one", {})
    T.eq(r.status, 403)
    T.contains(r.body, "Forbidden")
    T.ok(not r.body:find("<h1>", 1, true), "HTML isn't a message")
  end)
end)
