-- Lyn Studio's API as every Lyn port has it (lyn-php's docs/studio-api.md): each action's guard and the shape of its
-- answer, with the odd input people and databases come up with.
local T = require("harness")
local S = require("support")
local AppTester = require("lyn.testing.app_tester")
local Lyn = require("lyn")
local PortInfo = require("lyn.dev.port_info")
local SharedUi = require("lyn.dev.shared_ui")
local Studio = require("lyn.dev.studio")
local crypto = require("lyn.util.crypto")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local Db, Schema, Queue, Cache, Auth = Lyn.Db, Lyn.Schema, Lyn.Queue, Lyn.Cache, Lyn.Auth

local FILES = {
  ["ui/pages/Layout.lynl"] = "function Layout(children)\n  return <main>{children}</main>\nend\n",
  ["ui/pages/index.lynl"] = [[
-- @param id int
-- @param note string = "none"
function save_note(id, note)
  return { id = id, note = note }
end

-- @auth('admin')
-- @rate_limit(5, 60)
function wipe_notes()
  return true
end

function HomePage()
  local n = state(0)
  return (
    <section>
      <button type="button" onClick={function() save_note(1, "x") n = n + 1 end}>{n}</button>
      <button type="button" onClick={function() wipe_notes() end}>Wipe</button>
      <Badge text="new" />
    </section>
  )
end
]],
  ["ui/pages/secret.lynl"] = "-- @auth\nfunction SecretPage()\n  return <p>secret</p>\nend\n",
  ["ui/components/Badge.lynl"] = "-- @param text string\nfunction Badge(text)\n  return <b>{text}</b>\nend\n",
  ["ui/api/notes.lynl"] = "-- @route('GET', '/api/notes/{id}')\n-- @param id int\nfunction api_note(id)\n  return { id = id }\nend\n",
}

local function copy(files, more)
  local out = {}
  for k, v in pairs(files) do out[k] = v end
  for k, v in pairs(more or {}) do out[k] = v or nil end
  return out
end

local function with_studio(fn, more) S.with_app(copy(FILES, more), fn) end

local function with_database(fn, more)
  with_studio(function(t, app, dir)
    Db.connect("sqlite::memory:")
    fn(t, app, dir)
  end, more)
end

local function users()
  Schema.create("users", function(t)
    t:id()
    t:string("name")
    t:string("email")
    t:string("password_hash"):nullable()
    t:string("role"):default("member")
  end)
  Db.table("users"):insert({ name = "Ada", email = "Ada@Example.com", password_hash = "h1", role = "admin" })
  Db.table("users"):insert({ name = "Bob", email = "bob@example.com", password_hash = "h2", role = "member" })
end

-- ---------------------------------------------------------------------------------------------------------------
-- The shared files
-- ---------------------------------------------------------------------------------------------------------------

-- lyn-php's src/Dev/ui at the commit the files were copied from. A new copy: change these six lines, nothing else.
local SOURCE_COMMIT = "a04c1a2f4ab17e40840dfb42687a84640a9e8050"
local HASHES = {
  ["admin-forbidden.html"] = "0bed1b8ecdfe8ff33415ce8d042afc007ca486075eadeed1a5bd02b8ab32e16a",
  ["admin-login.html"] = "5220f7b6c6574481085bf999c6433bf12d7172de22af5c00d9eecd8f4c4ddc14",
  ["admin.html"] = "f9b534977f4673dbffa9e72bfd425f4fba7b3fb0e84acf7d586c30bf368269ec",
  ["studio-graph.js"] = "7fa92d536a4584e9d39c6a51505d993c2cf44e47338fc7f1133c532c4e035125",
  ["studio.html"] = "1af507295f019ce5d2013dccbcea52c4df0565350ab44c1b7bfd67b395355c7c",
}

T.test("the shared pages are lyn-php's files, byte for byte", function()
  T.same(#SOURCE_COMMIT, 40)
  local found = 0
  for _, name in ipairs(fs.list_dir(SharedUi.dir())) do
    found = found + 1
    T.same(crypto.sha256(assert(fs.read_file(fs.join(SharedUi.dir(), name)))), HASHES[name], name)
  end
  T.same(found, 5)
end)

T.test("Studio's page is the shared file with the graph view in it, and its headers", function()
  with_studio(function(t)
    for _, path in ipairs({ "/_lyn/studio", "/_lyn/studio/" }) do
      local page = t:get(path):assert_ok()
      S.same_page(page.body, "studio.html")
      T.contains(page.body, SharedUi.file("studio-graph.js"))
      T.same(page:header("content-type"), "text/html; charset=utf-8")
      T.same(page:header("cache-control"), "no-store")
      T.same(page:header("x-content-type-options"), "nosniff")
      T.same(page:header("x-frame-options"), "DENY")
      T.same(page:header("referrer-policy"), "no-referrer")
    end
    T.same(t:get("/_lyn/studio/other").status, 404)
  end)
end)

T.test("placeholders are filled in one pass and escaped for where they stand", function()
  local evil = [[__ADMIN_PREFIX__</script><b>"'&]] .. "\255\226\128\168"
  local page = SharedUi.admin_login(evil, "/x", { studioUrl = nil, devAccounts = { { id = "1", name = evil } } })
  T.ok(not page:find("</script><b>", 1, true))
  T.contains(page, "__ADMIN_PREFIX__&lt;/script&gt;")
  T.contains(page, [[\u003C/script\u003E]])
  T.contains(page, [["studioUrl":null]])
  T.contains(page, [[\u2028]], "it ends a line of JavaScript")
  T.ok(require("lyn.util.str").utf8_valid(page))
  T.contains(SharedUi.admin_forbidden("T", "/x", "no <way>"), "no &lt;way&gt;")
end)

-- ---------------------------------------------------------------------------------------------------------------
-- Guards
-- ---------------------------------------------------------------------------------------------------------------

local GUARDS = {
  overview = "read", routes = "read", graph = "read", services = "read", middlewares = "read", impersonation = "read",
  ["db/connections"] = "read", schedules = "read",
  live = "call", mail = "call", ["mail/message"] = "call",
  ["live/send"] = "mutation", ["schedules/run"] = "mutation", ["mail/clear"] = "mutation",
  ["db/tables"] = "read", ["db/rows"] = "read", migrations = "read", queue = "read", cache = "read", profiler = "read",
  ["ui/catalog"] = "read", diagnostics = "read",
  ["ui/remote"] = "call", ["ui/remote/preview"] = "call", ["ui/remote/demo"] = "frame",
  ["impersonation/start"] = "mutation", ["impersonation/stop"] = "mutation", ["env/reveal"] = "mutation",
  ["db/query"] = "mutation", ["migrations/run"] = "mutation", ["migrations/rollback"] = "mutation",
  ["queue/work"] = "mutation", ["queue/retry"] = "mutation", ["queue/forget"] = "mutation", ["cache/forget"] = "mutation",
  ["cache/flush"] = "mutation", ["profiler/clear"] = "mutation", ["ui/remote/install"] = "mutation", ["ui/add"] = "mutation",
  ["ui/crud"] = "mutation", ["ui/export"] = "mutation", ["ui/install"] = "mutation",
}

T.test("every action of the contract is there, with its guard", function()
  with_database(function(t)
    for name in pairs(Studio.ACTIONS) do T.ok(GUARDS[name], name .. " isn't in the contract") end
    for name, guard in pairs(GUARDS) do
      T.ok(Studio.ACTIONS[name], name .. " is missing")
      local uri = "/_lyn/studio/api/" .. name
      -- Another website, whatever the action
      T.same(t:get(uri, { ["Sec-Fetch-Site"] = "cross-site" }).status, 403, name)
      T.same(t:get(uri, { Origin = "https://evil.example" }).status, 403, name)
      T.same(t:get(uri, { Host = "evil.example" }).status, 403, name)
      T.same(t:request("GET", uri, { ip = "192.168.1.20" }).status, 403, name)
      if guard == "mutation" then
        local get = t:get(uri, S.STUDIO)
        T.same(get.status, 405, name)
        T.same(get:header("allow"), "POST", name)
        T.same(t:post(uri, {}).status, 403, name .. " without the header")
        T.same(t:post(uri, {}, { ["X-Lyn-Studio"] = "yes" }).status, 403, name)
        T.same(t:post(uri, {}, { ["X-Lyn-Studio"] = "1", ["Sec-Fetch-Site"] = "same-site" }).status, 403, name)
        T.same(t:post(uri, {}, { ["X-Lyn-Studio"] = "1", Origin = "null" }).status, 403, name)
        T.same(t:post(uri, {}, { ["X-Lyn-Studio"] = "1", Origin = "http://localhost:9999" }).status, 403, name)
      elseif guard == "call" then
        T.same(t:get(uri).status, 403, name .. " without the header")
        T.same(t:get(uri, { ["X-Lyn-Studio"] = "1", ["Sec-Fetch-Site"] = "same-site" }).status, 403, name)
      elseif guard == "frame" then
        T.same(t:get(uri).status, 403, name .. " without Sec-Fetch-Site")
        T.same(t:get(uri, { ["Sec-Fetch-Site"] = "none" }).status, 403, name .. " opened on its own")
        T.same(t:get(uri, { ["Sec-Fetch-Site"] = "same-origin", Origin = "http://localhost:1" }).status, 403, name)
      else
        T.ok(t:get(uri).status ~= 403, name .. " needs no header to be read")
      end
    end
    local unknown = S.studio(t, "nope")
    T.same(unknown.status, 404)
    T.same(unknown:json().error, "Unknown studio endpoint")
  end)
end)

T.test("which host names Studio answers to, and the guard an app can set", function()
  with_studio(function(t, app)
    local function status(host, more)
      local headers = { Host = host }
      for k, v in pairs(more or {}) do headers[k] = v end
      return t:get("/_lyn/studio/api/overview", headers).status
    end
    for _, host in ipairs({ "localhost", "LOCALHOST:1", "app.localhost:8080", "127.0.0.1:8080", "[::1]:8080", "192.168.1.4", "" }) do
      T.same(status(host), 200, "Host: " .. host)
    end
    for _, host in ipairs({ "evil.example", "localhost.evil.example", "127.0.0.1.evil.example", "1.2.3", "a\255b", "a%00b", "[::1" }) do
      T.same(status(host), 403, "Host: " .. host)
    end
    T.same(status("[::1]:8080", { Origin = "http://[::1]:8080" }), 200)
    T.same(status("[::1]:8080", { Origin = "http://[::1]:9090" }), 403)
    T.same(status("localhost", { Origin = "http://localhost:80" }), 200)
    T.same(status("localhost", { Origin = "https://localhost" }), 200)
    for _, origin in ipairs({ "http://localhost\255", "javascript:x", "http://user@localhost", "\0", "//localhost" }) do
      T.same(status("localhost", { Origin = origin }), 403, "Origin: " .. origin)
    end
    S.with_env({ LYN_STUDIO_HOSTS = "studio.test , dev.test:8080" }, function()
      T.same(status("dev.test:9"), 200)
      T.same(status("other.test"), 403)
      T.contains(t:get("/_lyn/studio", { Host = "other.test" }):json().error, "LYN_STUDIO_HOSTS")
    end)

    local answer = true
    app:studio({ guard = function() return answer end })
    T.same(t:request("GET", "/_lyn/studio/api/overview", { ip = "203.0.113.9", headers = { Host = "any.example" } }).status, 200)
    for _, no in ipairs({ false, 1, "yes", {} }) do
      answer = no
      T.same(t:get("/_lyn/studio").status, 403, "a guard has to say exactly true")
    end
    answer = true
    app:studio({ guard = function() return answer end, allowed_hosts = { "team.example" } })
    T.same(status("team.example"), 200)
    T.same(status("localhost"), 403)
  end)
end)

T.test("Studio is off in production", function()
  S.with_project(copy(FILES), function(_, project)
    S.with_env({ APP_ENV = "production", APP_KEY = ("k"):rep(40) }, function()
      local app = Lyn.App.new(project)
      T.err(function() app:studio() end, "production")
      T.err(function() app:hot() end, "production")
      T.same(AppTester.new(app):get("/_lyn/studio").status, 404)
    end)
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- Reading the app
-- ---------------------------------------------------------------------------------------------------------------

T.test("overview: counts, framework, all features and texts", function()
  with_studio(function(t, app)
    local d = S.studio(t, "overview"):assert_ok():json()
    T.same(S.keys(d), "componentsCount dbConnected dbDriver endpointsCount env features filesCount framework "
      .. "interactiveComponentsCount lastCompile navigation pagesCount recentErrors recentRequests refreshMs root "
      .. "serverFunctionsCount staticComponentsCount tablesCount text", "a phpVersion is lyn-php's own")
    T.same(d.filesCount, 5)
    T.same(d.pagesCount, 2)
    T.same(d.endpointsCount, 1)
    T.same(d.serverFunctionsCount, 2)
    T.same(d.interactiveComponentsCount, 1)
    T.same(d.interactiveComponentsCount + d.staticComponentsCount, d.componentsCount)
    T.same(d.dbConnected, false)
    T.same(d.dbDriver, json.null)
    T.same(d.framework.id, "lyn-lua")
    T.same(d.framework.fileExt, ".lynl")
    T.same(#d.features, 29)
    T.same(type(d.lastCompile.timestamp), "number")
    T.same(d.lastCompile.totalFiles, 5)
    T.same(#d.env, 0)
    for _, key in ipairs({ "envEmpty", "cacheEmpty", "servicesEmpty", "rpcPlaceholder", "middlewareEmpty", "accountsEmpty",
      "dbNotConnected", "queueEmpty", "queueProgressEmpty", "crudAuthLabel", "bundlePlaceholder",
      "liveEmpty", "liveEventsEmpty", "schedulesEmpty", "schedulesNote", "mailEmpty" }) do
      T.ok(type(d.text[key]) == "string" and d.text[key] ~= "", key)
    end

    -- An error counts from 500 on, or when one was reported
    local function entry(status, err) return { response = { status = status }, status = status, error = err or json.null } end
    app:profiler().entries = function() return { entry(200), entry(404), entry(500), entry(200, "boom") } end
    d = S.studio(t, "overview"):json()
    T.same(d.recentRequests, 4)
    T.same(d.recentErrors, 2)
  end)
end)

T.test("overview still opens when the database file can't be", function()
  with_studio(function(t, _, dir)
    fs.write_file(fs.join(dir, "folder.sqlite", "x"), "")
    Db.register("sqlite:" .. fs.join(dir, "folder.sqlite"))
    local d = S.studio(t, "overview"):assert_ok():json()
    T.same({ d.dbConnected, d.dbDriver, d.tablesCount, d.framework.name }, { false, "sqlite", 0, "Lyn Lua" })
    -- What needs the database says what is wrong with it, everything else is there
    for action, body in pairs({ ["db/tables"] = false, ["db/rows?table=x"] = false, migrations = false, queue = false,
      ["db/query"] = { sql = "SELECT 1" }, ["migrations/run"] = {}, ["migrations/rollback"] = {}, ["queue/work"] = {},
      ["queue/retry"] = { id = 1 }, ["queue/forget"] = { id = 1 } }) do
      local answer = S.studio(t, action, body or nil)
      T.same(answer.status, 500, action)
      T.ok(#answer:json().error > 0, action)
    end
    for _, action in ipairs({ "routes", "graph", "middlewares", "cache", "profiler", "diagnostics", "services", "db/connections" }) do
      S.studio(t, action):assert_ok()
    end
    local roles = S.admin(t, "rbac")
    T.same({ roles.status, #roles:json().error > 0 }, { 503, true }, "not an empty list of roles")
    -- It is asked again: a database that is back is used
    fs.rm_rf(fs.join(dir, "folder.sqlite"))
    d = S.studio(t, "overview"):json()
    T.same({ d.dbConnected, d.tablesCount }, { true, 0 })
  end)
end)

T.test("env: the middle of a secret is hidden, and env/reveal gives one value", function()
  with_studio(function(t)
    local env = S.studio(t, "overview"):json().env
    local by = {}
    for _, e in ipairs(env) do by[e.key] = e end
    T.same(by.PLAIN, { key = "PLAIN", value = "hé \"q\" </script>", masked = false })
    T.same(by.STRIPE_SECRET.masked, true)
    T.ok(not by.STRIPE_SECRET.value:find("0123456789", 1, true))
    T.same(S.studio(t, "env/reveal", { key = "STRIPE_SECRET" }):assert_ok():json(), { key = "STRIPE_SECRET", value = "sk_live_0123456789abcdef" })
    for _, body in ipairs({ {}, { key = "" }, { key = "NOPE" }, { key = "PATH" }, { key = json.null } }) do
      local r = S.studio(t, "env/reveal", body)
      T.same(r.status, 404)
      T.same(r:json().error, "Unknown .env variable")
    end
    T.same(S.studio(t, "env/reveal", { key = { "STRIPE_SECRET" } }).status, 422)
  end, { [".env"] = "PLAIN=hé \"q\" </script>\r\nSTRIPE_SECRET=sk_live_0123456789abcdef\r\n" })
end)

T.test("routes: pages, endpoints and server functions with their signature and callers", function()
  with_studio(function(t)
    local d = S.studio(t, "routes"):assert_ok():json()
    T.same(d.pages[1], { method = "GET", path = "/", component = "ui.pages.index.HomePage", layouts = { "ui.pages.Layout.Layout" },
      attributes = {} })
    T.same(d.pages[2].attributes, { "@auth" })
    T.same(d.endpoints[1], { method = "GET", path = "/api/notes/{id}", ["function"] = "ui.api.notes.api_note",
      params = { { name = "id", type = "int", optional = false } }, attributes = {} })
    local save, wipe = d.serverFunctions[1], d.serverFunctions[2]
    T.same(save["function"], "ui.pages.index.save_note")
    T.same(save.signature, "ui.pages.index.save_note(int id, string note)")
    T.same(save.params[2], { name = "note", type = "string", optional = true })
    T.same(save.callers, { "ui.pages.index.HomePage" })
    T.same(save.path, "ui/pages/index.lynl")
    T.same(save.line, 3)
    T.same(wipe.attributes, { "@auth('admin')", "@rate_limit(5, 60)" })
  end)
end)

T.test("graph and diagnostics", function()
  with_studio(function(t, _, dir)
    local g = S.studio(t, "graph"):assert_ok():json()
    T.same(#g.components, 4)
    T.same(g.problems, {})
    local clean = S.studio(t, "diagnostics"):assert_ok():json()
    T.same({ clean.files, clean.problems, #clean.checked }, { 5, {}, 5 })
    T.same(clean.checked[1], { file = "ui/api/notes.lynl", errors = 0, warnings = 0 })
    fs.write_file(fs.join(dir, "ui/pages/broken.lynl"), "\r\nfunction Broken()\r\n  return <p>\r\nend\r\n")
    local d = S.studio(t, "diagnostics"):json()
    T.same(d.files, 6)
    T.same(#d.problems, 1)
    T.same(d.problems[1].file, "ui/pages/broken.lynl")
    T.same(d.problems[1].line, 3)
    T.same(type(d.problems[1].column), "number")
    T.ok(d.problems[1].message ~= "")
    T.same({ #d.checked, d.checked[1], d.checked[2].file },
      { 6, { file = "ui/pages/broken.lynl", errors = 1, warnings = 0 }, "ui/api/notes.lynl" }, "most errors first, then by file")
    -- A file that isn't a component has a row when a problem names it
    fs.write_file(fs.join(dir, "lyn.json"), '{ "port": "x" }')
    local Project = require("lyn.project")
    local studio = Studio.new(Project.from_config(fs.join(dir, "lyn.json")), {})
    d = Studio.ACTIONS["diagnostics"][2](studio)
    T.same({ d.checked[1].errors, d.checked[2].errors, #d.checked, d.files }, { 1, 1, 7, 6 })
    T.ok(d.checked[1].file == "lyn.json" or d.checked[2].file == "lyn.json")
  end)
end)

T.test("services and middlewares", function()
  with_studio(function(t, app)
    T.same(S.studio(t, "services"):assert_ok():json(), { self = "app", services = {} })
    Lyn.Mesh.register("billing", { "http://127.0.0.1:8081", "http://127.0.0.1:8082" })
    local s = S.studio(t, "services"):json().services[1]
    T.same(s, { name = "billing", url = "http://127.0.0.1:8081", urls = { "http://127.0.0.1:8081", "http://127.0.0.1:8082" },
      replicas = 2, prefixes = { "ui.billing.charge" }, timeoutSeconds = 10, retries = 1, signed = false })

    app:use(function(_, next_fn) return next_fn() end)
    app:use(require("lyn.http.cors").new({ origins = { "https://a.example" } }))
    local m = S.studio(t, "middlewares"):assert_ok():json()
    T.same(m.global, { "function", "Lyn.Http.Cors" })
    T.same(#m.builtin, 6)
    T.same(S.keys(m.builtin[1]), "description name usage")
    local by = {}
    for _, r in ipairs(m.routes) do by[r.target] = r end
    T.same(by["/"], { kind = "page", method = "GET", target = "/", symbol = "ui.pages.index.HomePage", middlewares = {}, protected = false })
    T.same(by["/secret"].protected, true)
    T.same(by["/api/notes/{id}"].kind, "endpoint")
    local rpc = by["ui.pages.index.wipe_notes()"]
    T.same({ rpc.kind, rpc.method, rpc.symbol, rpc.protected }, { "rpc", "RPC", "ui.pages.index.wipe_notes", true })
  end, { ["ui/billing.lynl"] = "-- @service('billing')\nfunction charge(cents)\n  return cents\nend\n" })
end)

-- ---------------------------------------------------------------------------------------------------------------
-- Impersonation
-- ---------------------------------------------------------------------------------------------------------------

T.test("impersonation: switch by id or email, and back to who it was", function()
  with_database(function(t)
    users()
    local d = S.studio(t, "impersonation"):assert_ok():json()
    T.same(S.keys(d), "accounts currentUser impersonatorId isImpersonating")
    T.same({ d.currentUser, d.isImpersonating, d.impersonatorId }, { json.null, false, json.null })
    T.same(#d.accounts, 2)
    T.same(d.accounts[1].password_hash, nil)

    t:acting_as(1)
    d = S.studio(t, "impersonation/start", { email = " ada@example.COM " }):assert_ok():json()
    T.same({ d.ok, d.currentUser.id, d.isImpersonating, d.impersonatorId }, { true, 1, true, 1 })
    d = S.studio(t, "impersonation/start", { id = "2" }):assert_ok():json()
    T.same({ d.currentUser.name, d.impersonatorId }, { "Bob", 1 })
    T.same(S.studio(t, "impersonation"):json().currentUser.id, 2)

    -- Nothing changes when there is no such account
    for _, bad in ipairs({ { { id = 99 }, 404, "No account with the id '99'" }, { { id = "1.0" }, 404, "id '1.0'" },
      { { email = "x@y.z" }, 404, "No account with the email 'x@y.z'" }, { {}, 400, "Specify an account id or email" },
      { { id = json.null, email = "" }, 400, "Specify" }, { { id = true }, 422, "id" }, { { email = { 1 } }, 422, "email" },
      { { id = 1.5 }, 422, "id" }, { { id = 9007199254740993 }, 422, "2^53" } }) do
      local r = S.studio(t, "impersonation/start", bad[1])
      T.same(r.status, bad[2], json.encode(bad[1]))
      T.contains(r:json().error, bad[3])
    end
    T.same(S.studio(t, "impersonation"):json().currentUser.id, 2)

    d = S.studio(t, "impersonation/stop", {}):assert_ok():json()
    T.same({ d.ok, d.currentUser.id, d.isImpersonating, d.impersonatorId }, { true, 1, false, json.null })
    -- Stopping what isn't going on doesn't sign out
    T.same(S.studio(t, "impersonation/stop", {}):json().currentUser.id, 1)
  end)
end)

T.test("impersonation: from nobody, with a resolver, and without a users table", function()
  with_database(function(t)
    T.same(S.studio(t, "impersonation"):json().accounts, {})
    T.same(S.studio(t, "impersonation/start", { id = 1 }).status, 404)
    users()
    local d = S.studio(t, "impersonation/start", { id = 2 }):json()
    T.same({ d.isImpersonating, d.impersonatorId, d.currentUser.id }, { true, json.null, 2 })
    T.same(S.studio(t, "impersonation/stop", ""):json().currentUser, json.null)

    Auth.configure({
      accounts_resolver = function() return { { id = "u-1", name = "Zoë", email = "zoe@example.com", token = "s3cret" } } end,
      loader = function(id) return id == "u-1" and { id = "u-1", name = "Zoë", email = "zoe@example.com" } or nil end,
    })
    local accounts = S.studio(t, "impersonation"):json().accounts
    T.same(accounts[1].id, "u-1")
    T.same(accounts[1].token, nil)
    T.same(S.studio(t, "impersonation/start", { id = "u-1" }):assert_ok():json().currentUser.name, "Zoë")
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- Database
-- ---------------------------------------------------------------------------------------------------------------

T.test("the Database tab without a database", function()
  with_studio(function(t)
    T.same(S.studio(t, "db/tables"):assert_ok():json(), { connected = false, tables = {} })
    T.same(S.studio(t, "migrations"):assert_ok():json(), { connected = false, migrations = {} })
    for _, action in ipairs({ "db/rows?table=x" }) do T.same(S.studio(t, action).status, 400) end
    for _, action in ipairs({ "db/query", "migrations/run", "migrations/rollback", "queue/work", "queue/retry", "queue/forget" }) do
      local r = S.studio(t, action, { sql = "SELECT 1", id = 1 })
      T.same(r.status, 400, action)
      T.same(r:json().error, "Database is not connected")
    end
    local q = S.studio(t, "queue"):assert_ok():json()
    T.same(q, { connected = false, initialized = false, stats = json.null, jobs = {}, failed = {}, progress = {} })
  end)
end)

local ODD = { "order-items", 'say "hi"', "naïve ☕", "semi;colon", "</script>", "two\nlines", "it's", "select", "a.b", "[x]" }

T.test("tables with any name, no primary key, NULLs, bytes and big numbers", function()
  with_database(function(t)
    for _, name in ipairs(ODD) do
      Db.statement("CREATE TABLE " .. Db.quote_name(name) .. " (" .. Db.quote_name("col " .. name) .. " TEXT, n INTEGER, b BLOB)")
      Db.statement("INSERT INTO " .. Db.quote_name(name) .. " VALUES ('v', 9007199254740993, x'00ff10'), (NULL, NULL, NULL)")
    end
    Db.statement("CREATE TABLE empty (id INTEGER PRIMARY KEY, name TEXT NOT NULL DEFAULT 'x')")
    local d = S.studio(t, "db/tables"):assert_ok():json()
    T.same({ d.connected, d.driver, #d.tables }, { true, "sqlite", #ODD + 1 })
    local by = {}
    for _, tbl in ipairs(d.tables) do by[tbl.name] = tbl end
    T.same(by.empty, { name = "empty", rows = 0, columns = {
      { name = "id", type = "INTEGER", nullable = true, default = json.null, pk = true },
      { name = "name", type = "TEXT", nullable = false, default = "'x'", pk = false },
    } })
    for _, name in ipairs(ODD) do
      T.same(by[name].rows, 2, name)
      T.same(by[name].columns[1].name, "col " .. name)
      T.same(by[name].columns[1].pk, false)
      local r = S.studio(t, "db/rows?table=" .. require("lyn.util.str").url_encode(name)):assert_ok():json()
      T.same(r.items[1], { ["col " .. name] = "v", n = "9007199254740993", b = "binary, 3 bytes: 0x00ff10" }, name)
      T.same(r.items[2], { ["col " .. name] = json.null, n = json.null, b = json.null }, name)
      T.same(#r.columns, 3)
    end
    T.same(S.studio(t, "db/rows?table=empty"):json().items, {})
    -- Numbers with a point, and those JSON has no way to write
    T.same(S.studio(t, "db/query", { sql = "SELECT 1.5 AS a, 9e999 AS b, -9e999 AS c, 1e20 AS d" }):assert_ok():json().rows,
      { { a = 1.5, b = "Infinity", c = "-Infinity", d = 1e20 } })
  end)
end)

T.test("db/rows: pages, and what isn't a table", function()
  with_database(function(t)
    Schema.create("items", function(c) c:id(); c:string("name"); c:text("data"):nullable() end)
    Db.transaction(function()
      for i = 1, 230 do Db.table("items"):insert({ name = "item " .. i }) end
    end)
    local d = S.studio(t, "db/rows?table=items"):json()
    T.same({ #d.items, d.total, d.page, d.perPage, d.lastPage, d.hasMore }, { 25, 230, 1, 25, 10, true })
    d = S.studio(t, "db/rows?table=items&page=3&perPage=100"):json()
    T.same({ #d.items, d.items[1].name, d.lastPage, d.hasMore }, { 30, "item 201", 3, false })
    d = S.studio(t, "db/rows?table=items&page=99"):json()
    T.same({ #d.items, d.page }, { 0, 99 })
    for query, want in pairs({ ["perPage=0"] = 1, ["perPage=-5"] = 1, ["perPage=5000"] = 100, ["perPage=x"] = 25, ["page=0"] = 25,
      ["page=1e999"] = 25, ["page=-1"] = 25, ["perPage[]=3"] = 25, ["page=1.5"] = 25 }) do
      T.same(#S.studio(t, "db/rows?table=items&" .. query):assert_ok():json().items, want, query)
    end
    for _, bad in ipairs({ "nope", "", "items%00", "sqlite_master", "items;drop%20table%20items", "ITEMS%20" }) do
      local r = S.studio(t, "db/rows?table=" .. bad)
      T.same(r.status, 404, bad)
      T.same(r:json().error, "Unknown table")
    end
    T.same(S.studio(t, "db/rows?table[]=items").status, 404)
    T.same(S.studio(t, "db/rows").status, 404)
    -- Bytes that aren't text, cut to the first 32
    Db.statement("UPDATE items SET data = CAST(? AS BLOB) WHERE id = 1", { ("\255"):rep(1500) })
    T.same(S.studio(t, "db/rows?table=items&perPage=1"):json().items[1].data, "binary, 1,500 bytes: 0x" .. ("ff"):rep(32) .. "...")
  end)
end)

T.test("db/query and db/rows: a view whose table is gone, a mistake in the SQL, and two columns of one name", function()
  with_database(function(t)
    Db.statement("CREATE TABLE gone (id INTEGER)")
    Db.statement("CREATE VIEW lost AS SELECT * FROM gone")
    Db.statement("DROP TABLE gone")
    -- (tables only are listed, so a view is unknown: not an error, and not an empty table)
    T.same(#S.studio(t, "db/tables"):assert_ok():json().tables, 0)
    T.same(S.studio(t, "db/rows?table=lost").status, 404)
    local answer = S.studio(t, "db/query", { sql = "SELECT nope FROM lyn_nothing" })
    T.same(answer.status, 500)
    T.contains(answer:json().error, "no such")
    T.contains(S.studio(t, "db/query", { sql = "SELECT 1 AS id, 2 AS id" }):assert_ok().body, '"rows":[{"id":2}]')
  end)
end)

T.test("db/tables: a table that can't be read says so, the others are there", function()
  with_database(function(t)
    Db.statement("CREATE TABLE fine (id INTEGER)")
    Db.statement("CREATE TABLE odd (id INTEGER)")
    local columns = Schema.columns
    Schema.columns = function(name, ...)
      if name == "odd" then error("malformed table", 0) end
      return columns(name, ...)
    end
    local ok, err = pcall(function()
      local d = S.studio(t, "db/tables"):assert_ok():json()
      T.same(d.tables[1].rows, 0)
      T.same(d.tables[2], { name = "odd", rows = json.null, columns = {}, error = "malformed table" })
    end)
    Schema.columns = columns
    if not ok then error(err, 0) end
  end)
end)

T.test("db/query: reads run, everything else needs the switch", function()
  with_database(function(t)
    Schema.create("items", function(c) c:id(); c:string("name") end)
    Db.transaction(function()
      for i = 1, 260 do Db.table("items"):insert({ name = "n" .. i }) end
    end)
    local function run(sql, more)
      local body = { sql = sql }
      for k, v in pairs(more or {}) do body[k] = v end
      return S.studio(t, "db/query", body)
    end
    local d = run("SELECT id, name FROM items ORDER BY id"):assert_ok():json()
    T.same({ d.type, #d.rows, d.count, d.rows[1].name, type(d.durationMs) }, { "select", 200, 260, "n1", "number" })
    d = run("select 9007199254740993 AS big, x'ff' AS b, NULL AS n, 'é' AS t;"):assert_ok():json()
    T.same(d.rows[1], { big = "9007199254740993", b = "binary, 1 bytes: 0xff", n = json.null, t = "é" })
    T.same(run("SELECT * FROM items WHERE 0"):json().rows, {})
    for _, sql in ipairs({ "DELETE FROM items", "WITH x AS (SELECT 1) DELETE FROM items", "SELECT 1; DELETE FROM items",
      "PRAGMA query_only = OFF", "UPDATE items SET name = 1", "SELECT load_extension('x')", "SELECT 1 /*", "BEGIN" }) do
      local r = run(sql)
      T.same(r.status, 403, sql)
      T.contains(r:json().error, "Not run, because ")
      T.contains(r:json().error, 'enable "Allow write queries"')
    end
    T.same(Db.table("items"):count(), 260)
    for _, body in ipairs({ { sql = "" }, { sql = "  \n " }, {}, { sql = json.null } }) do
      local r = S.studio(t, "db/query", body)
      T.same(r.status, 400)
      T.same(r:json().error, "SQL query is required")
    end
    T.same(S.studio(t, "db/query", { sql = { "SELECT 1" } }).status, 422)
    for _, value in ipairs({ "yes", 2, { 1 }, "true" }) do T.same(run("DELETE FROM items", { allowWrite = value }).status, 422) end
    for _, value in ipairs({ 1, "1", 0, "", json.null }) do T.same(run("DELETE FROM items", { allowWrite = value }).status, 403) end
    T.same(run("DELETE FROM items WHERE id > 250", { allowWrite = false }).status, 403)
    d = run("DELETE FROM items WHERE id > 250", { allowWrite = true }):assert_ok():json()
    T.same({ d.type, d.affected }, { "statement", 10 })
    T.same(run("SELECT nope FROM items").status, 500)
    T.contains(run("SELECT nope FROM items"):json().error, "nope")
    -- The connection is the app's again afterwards, also after a read that failed
    T.same(tonumber(Db.select_one("PRAGMA query_only").query_only), 0)
    Db.table("items"):insert({ name = "after" })
  end)
end)

T.test("db/query: what reads on one kind of database isn't one on another", function()
  local SqlGuard = require("lyn.dev.sql_guard")
  for _, case in ipairs({
    { "mysql", "SELECT 1 --2", "needs a space after the dashes" }, { "mysql", "SELECT 1 -- two", nil }, { "mysql", "SELECT 1 # two", "# comment" },
    { "mysql", "SELECT 'a\\' or 1", "a backslash inside quotes" }, { "mysql", "SELECT `a` FROM t", nil }, { "mysql", "SHOW CREATE TABLE t", nil },
    { "pgsql", "SELECT $$a$$", "dollar-quoted" }, { "pgsql", "SELECT $x$ a $x$", "dollar-quoted" }, { "pgsql", "SELECT 1$x", "dollar-quoted" },
    { "pgsql", "SELECT '\\x'", "a backslash inside quotes" }, { "pgsql", "SELECT a[1] FROM t", nil }, { "pgsql", "SELECT $1", nil },
    { "sqlsrv", "SELECT [a]] b] FROM t", nil }, { "sqlite", "SELECT [a b] FROM t", nil }, { "sqlite", "SELECT 'a\\' AS x", nil },
    { "sqlite", "SELECT 1 -- one\r\n, 2", nil }, { "sqlite", "SELECT 1 -- one\r, 2", "carriage return" }, { "sqlite", "SELECT /* a */ 1", nil },
    { "sqlite", "SELECT /* a /* b */ 1", "nested" }, { "sqlite", "SELECT /*! 1 */ 1", "server runs" }, { "sqlite", "SELECT 1 /* x", "not closed" },
    { "sqlite", "PRAGMA optimize", "is not one of those" }, { "sqlite", "PRAGMA main.table_info(t)", nil }, { "sqlite", "PRAGMA", "is not one of those" },
    { "sqlite", "PRAGMA user_version = 5", "would set a value" }, { "sqlite", "", "a read starts with" },
  }) do
    local why = SqlGuard.problem(case[2], case[1])
    if case[3] then T.contains(tostring(why), case[3], case[1] .. ": " .. case[2]) else T.same(why, nil, case[1] .. ": " .. case[2]) end
  end
end)

T.test("Studio with a database driver of the app's own", function()
  with_studio(function(t)
    local asked = {}
    Db.connect({ driver = "mysql", query = function(_, sql, bindings)
      asked[#asked + 1] = sql
      if sql:find("^SELECT") then return { { b = 1, a = "x" }, { a = "y" }, { a = "z" } } end
      return {}
    end, exec = function(_, sql) asked[#asked + 1] = sql return 0 end })
    local d = S.studio(t, "db/query", { sql = "SELECT a, b FROM t" }):assert_ok():json()
    T.same({ d.type, d.count, #d.rows, d.rows[1], d.rows[2] }, { "select", 3, 3, { a = "x", b = 1 }, { a = "y", b = json.null } })
    T.same(asked, { "START TRANSACTION READ ONLY", "SELECT a, b FROM t", "ROLLBACK" })
    T.contains(S.studio(t, "db/query", { sql = "SELECT 1 # x" }):json().error, "# comment")
    T.same(S.studio(t, "overview"):json().dbDriver, "mysql")
    -- The transaction ends when the read fails too
    asked = {}
    Db.connect({ driver = "pgsql", query = function() error("no such table for app:S3cr/et@1@db.example") end,
      exec = function(_, sql) asked[#asked + 1] = sql return 0 end })
    local r = S.studio(t, "db/query", { sql = "SELECT 1" })
    T.same({ r.status, asked }, { 500, { "BEGIN READ ONLY", "ROLLBACK" } })
    T.contains(r:json().error, "for ••••••••@db.example")
    -- A connection that has no way to refuse or take back a write reads nothing, unless writes are allowed
    Db.connect({ driver = "other", query = function() return {} end })
    r = S.studio(t, "db/query", { sql = "SELECT 1" })
    T.same({ r.status, r:json().error }, { 403,
      'Not run, because this database has no read-only mode. To run it anyway, enable "Allow write queries"' })
  end)
end)

T.test("db/query: a statement that takes too long is stopped, and the connection still writes", function()
  with_database(function(t)
    local seconds = Studio.QUERY_SECONDS
    Studio.QUERY_SECONDS = 0.2
    local ok, err = pcall(function()
      local r = S.studio(t, "db/query", { sql = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT count(*) FROM n" })
      T.same(r.status, 500)
      Db.statement("CREATE TABLE later (id INTEGER)")
      for _, begin in ipairs({ "", "BEGIN; " }) do
        r = S.studio(t, "db/query", { allowWrite = true, sql = begin .. "INSERT INTO later WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT i FROM n WHERE i < 0" })
        T.same(r.status, 500)
        T.contains(r:json().error, "took longer than 0.2 seconds")
        T.eq(Db.in_transaction(), false)
      end
    end)
    Studio.QUERY_SECONDS = seconds
    if not ok then error(err, 0) end
    Db.statement("INSERT INTO later VALUES (1)")
  end)
end)

T.test("db/query: a transaction that isn't ended is rolled back, and the answer says so", function()
  with_database(function(t)
    Db.statement("CREATE TABLE kept (id INTEGER)")
    local function run(sql) return S.studio(t, "db/query", { allowWrite = true, sql = sql }) end
    for _, sql in ipairs({ "BEGIN", "BEGIN IMMEDIATE; INSERT INTO kept VALUES (7)", "SAVEPOINT s; INSERT INTO kept VALUES (7)" }) do
      local r = run(sql)
      T.eq(r.status, 422, sql)
      T.contains(r:json().error, "rolled back")
      T.eq(Db.in_transaction(), false)
    end
    T.eq(run("BEGIN; INSERT INTO kept VALUES (7); ROLLBACK").status, 200)
    T.eq(run("BEGIN; INSERT INTO kept VALUES (1); COMMIT").status, 200)
    T.same(Db.select("SELECT id FROM kept"), { { id = 1 } })
  end)
end)

local MIGRATION = 'local Schema = require("lyn.db.schema")\nreturn {\n  up = function() Schema.create("%s", function(t) t:id() end) end,\n'
  .. '  down = function() Schema.drop_if_exists("%s") end,\n}\n'

T.test("migrations: status, run, twice, and back one batch", function()
  with_database(function(t, _, dir)
    local d = S.studio(t, "migrations"):assert_ok():json()
    T.same({ d.connected, d.directory }, { true, dir .. "/db/changes" })
    T.same(d.migrations[1], { migration = "001_a.lua", status = "pending", batch = json.null, ran_at = json.null })
    d = S.studio(t, "migrations/run", {}):assert_ok():json()
    T.same({ d.ok, d.applied }, { true, { "001_a.lua", "002_b.lua" } })
    T.same({ d.migrations[1].status, d.migrations[1].batch, type(d.migrations[1].ran_at) ~= "table" }, { "ran", 1, true })
    T.same(S.studio(t, "migrations/run", {}):json().applied, {}, "a second click applies nothing")
    fs.write_file(fs.join(dir, "db/changes/003_c.lua"), MIGRATION:format("c", "c"))
    T.same(S.studio(t, "migrations/run", {}):json().applied, { "003_c.lua" })
    d = S.studio(t, "migrations/rollback", {}):assert_ok():json()
    T.same({ d.ok, d.rolledBack }, { true, { "003_c.lua" } })
    T.same(d.migrations[3].status, "pending")
    fs.write_file(fs.join(dir, "db/changes/004_d.lua"), "return { up = function() error('no way') end }")
    local r = S.studio(t, "migrations/run", {})
    T.same(r.status, 500)
    T.contains(r:json().error, "no way")
  end, {
    ["lyn.json"] = '{ "name": "M", "migrations": "db/changes" }',
    ["db/changes/001_a.lua"] = MIGRATION:format("a", "a"), ["db/changes/002_b.lua"] = MIGRATION:format("b", "b"),
  })
end)

-- ---------------------------------------------------------------------------------------------------------------
-- Queue, cache, requests
-- ---------------------------------------------------------------------------------------------------------------

T.test("queue: nothing is created by looking; then jobs, failures and progress", function()
  with_database(function(t)
    local d = S.studio(t, "queue"):assert_ok():json()
    T.same({ d.connected, d.initialized, d.stats }, { true, false, { pending = 0, delayed = 0, reserved = 0, failed = 0, queues = {} } })
    T.same(Schema.has_table("_lyn_jobs"), false)

    Queue.register("mail", function(_, ctx) ctx.progress(100, "sent ☕") return true end)
    Queue.register("bad", function() error("it broke") end)
    Queue.dispatch("mail", { to = "a@b.c", list = { 1, 2 } }, { unique_key = "k1", priority = 3 })
    Queue.dispatch("later", {}, { delay = 3600, queue = "slow" })
    Queue.dispatch("bad", {}, { max_attempts = 1, queue = "other" })
    d = S.studio(t, "queue"):json()
    T.same(d.stats, { pending = 2, delayed = 1, reserved = 0, failed = 0, queues = { default = 1, slow = 1, other = 1 } })
    local job = d.jobs[1]
    T.same(S.keys(job), "attempts availableAt createdAt id lastError maxAttempts name payload priority queue reservedAt reservedBy uniqueKey")
    T.same({ job.id, job.name, job.payload, job.priority, job.uniqueKey, job.reservedAt }, { 1, "mail", { to = "a@b.c", list = { 1, 2 } }, 3, "k1", json.null })
    T.same(type(job.availableAt), "number")

    d = S.studio(t, "queue/work", { queue = "", maxJobs = 25 }):assert_ok():json()
    T.same({ d.ok, d.processed, d.stats.failed, d.stats.pending }, { true, 2, 1, 0 })
    d = S.studio(t, "queue"):json()
    T.same({ d.failed[1].name, d.failed[1].exception_class, d.failed[1].queue }, { "bad", "error", "other" })
    T.contains(d.failed[1].error_message, "it broke")
    local by = {}
    for _, p in ipairs(d.progress) do by[p.name] = p end
    T.same({ by.mail.status, by.mail.progress, by.mail.message, type(by.mail.updatedAt), type(by.mail.jobId) },
      { "completed", 100, "sent ☕", "number", "number" })
    T.eq(by.bad.error, "The job failed") -- (what a page may read; the failure above has the reason)
    -- One that failed and is tried again later says why it failed
    Queue.dispatch("bad", {}, { max_attempts = 3, queue = "again" })
    S.studio(t, "queue/work", { queue = "again" }):assert_ok()
    for _, j in ipairs(S.studio(t, "queue"):json().jobs) do
      if j.queue == "again" then
        T.same({ j.attempts, j.maxAttempts }, { 1, 3 })
        T.contains(j.lastError, "it broke")
      else
        T.same(j.lastError, json.null)
      end
    end
  end)
end)

T.test("queue: retry and forget, one or all, and twice", function()
  with_database(function(t)
    Queue.register("bad", function() error("no") end)
    for _ = 1, 4 do Queue.dispatch("bad", {}, { max_attempts = 1 }) end
    T.same(S.studio(t, "queue/work", { queue = "default", maxJobs = 4 }):json().processed, 4)
    local d = S.studio(t, "queue/retry", { id = 1 }):assert_ok():json()
    T.same({ d.ok, d.retried, d.jobId, d.stats.failed, d.stats.pending }, { true, 1, 5, 3, 1 })
    local again = S.studio(t, "queue/retry", { id = 1 })
    T.same(again.status, 404)
    T.same(again:json().error, "There is no failed job 1: it was retried or removed already")
    d = S.studio(t, "queue/forget", { id = "2" }):assert_ok():json()
    T.same({ d.ok, d.removed, d.stats.failed }, { true, 1, 2 })
    T.same(S.studio(t, "queue/forget", { id = 2 }).status, 404)
    for _, action in ipairs({ "queue/retry", "queue/forget" }) do
      for _, body in ipairs({ {}, { id = "" }, { id = json.null }, { all = false } }) do
        local r = S.studio(t, action, body)
        T.same(r.status, 400, action)
        T.same(r:json().error, "Specify a failed job id or all=true")
      end
      for _, id in ipairs({ "abc", "3 OR 1=1", "-3", "99999999999999999999", "3.0" }) do
        T.same(S.studio(t, action, { id = id }).status, 404, action .. " " .. id)
      end
      T.same(S.studio(t, action, { id = { 3 } }).status, 422)
      T.same(S.studio(t, action, { all = "true" }).status, 422)
    end
    d = S.studio(t, "queue/retry", { all = true }):json()
    T.same({ d.ok, d.retried, d.jobId, d.stats.failed }, { true, 2, nil, 0 })
    S.studio(t, "queue/work", { maxJobs = 100 })
    T.same(S.studio(t, "queue/forget", { all = true }):json().removed, 3)
    T.same(S.studio(t, "queue/forget", { all = 1 }):json().removed, 0)
    for _, n in ipairs({ "x", 1.5, {}, true }) do
      T.same(S.studio(t, "queue/work", { maxJobs = n }).status, 422)
    end
    T.same(S.studio(t, "queue/work", { maxJobs = 0 }).status, 200)
  end)
end)

T.test("cache: keys, never values; one or all removed", function()
  with_studio(function(t)
    Cache.use_memory()
    T.same(S.studio(t, "cache"):assert_ok():json().entries, {})
    Cache.put("plain", "s3cret-value", 60)
    Cache.put("odd </script> \"☕\"\n", { a = 1 })
    local r = S.studio(t, "cache")
    local d = r:json()
    T.same(S.keys(d), "entries error listed now store")
    T.same({ d.listed, d.error, type(d.now), type(d.store) }, { true, json.null, "number", "string" })
    T.ok(not r.body:find("s3cret-value", 1, true))
    local by = {}
    for _, e in ipairs(d.entries) do by[e.key] = e end
    T.ok(by.plain.expiresAt > d.now and by.plain.bytes > 0)
    T.same(by["odd </script> \"☕\"\n"].expiresAt, json.null)
    T.same(S.studio(t, "cache/forget", { key = "plain" }):assert_ok():json(), { ok = true })
    T.same(Cache.get("plain"), nil)
    T.same(S.studio(t, "cache/forget", {}).status, 422)
    T.same(S.studio(t, "cache/forget", {}):json().error, "Missing key")
    T.same(S.studio(t, "cache/flush", {}):assert_ok():json(), { ok = true })
    T.same(S.studio(t, "cache"):json().entries, {})
    for i = 1, 230 do Cache.put("k" .. i, i) end
    T.same(#S.studio(t, "cache"):json().entries, 200)
  end)
end)

T.test("profiler: requests, newest first, secrets hidden, and cleared", function()
  with_database(function(t)
    t:get("/api/notes/7?token=abc"):assert_ok()
    t:rpc("ui.pages.index.save_note", { 3, "hello" }):assert_ok()
    local d = S.studio(t, "profiler"):assert_ok():json()
    T.same(#d.entries, 2)
    local rpc, get = d.entries[1], d.entries[2]
    T.same(S.keys(get), "context durationMs error headers id ip memoryMb method params path queries queryCount response route "
      .. "status time timestamp totalSqlMs uri")
    T.same({ get.method, get.path, get.status, get.route.kind, get.route.pattern }, { "GET", "/api/notes/7", 200, "endpoint", "/api/notes/{id}" })
    T.ok(not get.uri:find("abc", 1, true))
    T.same({ rpc.route.kind, rpc.route.handler }, { "rpc", "ui.pages.index.save_note" })
    T.same(S.studio(t, "profiler/clear", {}):json(), { ok = true })
    T.same(S.studio(t, "profiler"):json().entries, {})
  end)
end)

T.test("request bodies that aren't a JSON object", function()
  with_database(function(t)
    for _, body in ipairs({ "{", "[]", "[1]", '"x"', "5", "null", "{\"sql\":\"\255\"}", ("["):rep(5000) }) do
      local r = S.studio(t, "db/query", body, { ["Content-Type"] = "application/json" })
      T.same(r.status, 400, body:sub(1, 20))
      T.same(type(r:json().error), "string")
    end
    local big = '{"sql":"' .. ("x"):rep(9 * 1048576) .. '"}'
    T.same(S.studio(t, "db/query", big, { ["Content-Type"] = "application/json" }).status, 413)
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- UI kit and generators
-- ---------------------------------------------------------------------------------------------------------------

T.test("ui/catalog and ui/add", function()
  with_database(function(t, _, dir)
    Schema.create("tasks", function(c) c:id() end)
    Queue.dispatch("x", {})
    local d = S.studio(t, "ui/catalog"):assert_ok():json()
    T.same(#d.catalog, 4)
    T.same(S.keys(d.catalog[1]), "category description installed name tags version")
    T.same({ d.componentsDir, d.componentsNamespace }, { "ui/components", "ui.components" })
    T.same(d.tables, { "tasks" })
    T.same(d.files, { "ui/api/notes.lynl", "ui/components/Badge.lynl", "ui/pages/Layout.lynl", "ui/pages/index.lynl", "ui/pages/secret.lynl" })
    local r = S.studio(t, "ui/add", { name = "datatable" }):assert_ok():json()
    T.same(r, { ok = true, path = "ui/components/DataTable.lynl", namespace = "ui.components" })
    T.same(S.studio(t, "ui/catalog"):json().catalog[1].installed, true)
    local twice = S.studio(t, "ui/add", { name = "DataTable" })
    T.same(twice.status, 500)
    T.contains(twice:json().error, "already exists")
    fs.write_file(dir .. "/ui/components/DataTable.lynl", "function DataTable()\n  return <p>mine</p>\nend\n")
    T.same(S.studio(t, "ui/add", { name = "DataTable", force = true }):assert_ok():json().ok, true)
    T.ok(#fs.read_file(dir .. "/ui/components/DataTable.lynl") > 500)
    T.same(S.studio(t, "ui/add", { name = " " }).status, 400)
    T.contains(S.studio(t, "ui/add", { name = "../x" }):json().error, "Unknown UI component")
  end)
end)

T.test("ui/crud: an existing table as it is; the page opens and the app still builds", function()
  with_database(function(t)
    Schema.create("order_item", function(c) c:id(); c:string("sku"); c:integer("qty"):nullable(); c:timestamps() end)
    local d = S.studio(t, "ui/crud", { model = "order_item" }):assert_ok():json()
    T.same(d, { ok = true, path = "ui/pages/OrderItem.lynl", component = "ui.pages.OrderItem.OrderItemPage", table = "order_item",
      route = "/order-item", mode = "Paginated DataTable" })
    T.eq(t:get("/order-item").status, 302, "for people who are signed in")
    require("lyn.auth.auth").configure({ loader = function(id) return { id = id } end })
    t:acting_as({ id = 1 })
    t:get("/order-item"):assert_ok():assert_see("No OrderItem found")
    t:clear_cookies()
    require("lyn.auth.auth").reset()
    T.same(S.studio(t, "diagnostics"):json().problems, {})
    T.same(S.studio(t, "migrations"):json().migrations, {}, "no second migration")
    T.contains(S.studio(t, "ui/crud", { model = "order_item" }):json().error, "already exists")
    d = S.studio(t, "ui/crud", { model = "Person", fields = "name:string, age:int:nullable", virtual = true, auth = true }):assert_ok():json()
    T.same({ d.table, d.mode, d.route }, { "persons", "VirtualList", "/persons" })
    T.same(t:get("/persons").status, 302)
    T.same(S.studio(t, "ui/crud", { model = "" }).status, 400)
    T.same(S.studio(t, "ui/crud", {}):json().error, "Model or table name is required")
  end)
end)

T.test("ui/crud: tables with other keys than a number called id", function()
  with_database(function(t)
    -- Its page adds, changes and deletes one row; `row` is a new one, `changed` what it becomes
    require("lyn.auth.auth").configure({ loader = function(id) return { id = id } end })
    t:acting_as({ id = 1 }) -- (the pages want a sign-in)
    local function works(ddl, tbl, route, page, key, row, changed)
      Db.statement(ddl)
      S.studio(t, "ui/crud", { model = tbl }):assert_ok()
      local fn = "ui.pages." .. page .. "."
      local save, delete, list
      for name in pairs(require("lyn.runtime.server_registry").symbols()) do
        if name:find(fn .. "save_", 1, true) then save = name elseif name:find(fn .. "delete_", 1, true) then delete = name
        elseif name:find(fn .. "list_", 1, true) then list = name end
      end
      local function rows() return t:rpc(list, { "", key, "asc", 1, 15 }):assert_ok():json().result.items end
      t:get(route):assert_ok()
      T.same(t:rpc(save, { row, false }):assert_ok():json().result, true, tbl)
      T.contains(t:rpc(save, { changed, "no such row" }):json().error, "Not saved: there is no #")
      t:get(route):assert_ok()
      local at = rows()[1][key]
      T.same(t:rpc(save, { changed, at }):assert_ok():json().result, true)
      T.same(#rows(), 1)
      for name, value in pairs(changed) do T.same(rows()[1][name], value, tbl .. "." .. name) end
      T.contains(t:rpc(delete, { "no such row" }):json().error, "Not deleted: there is no #no such row any more")
      T.contains(t:rpc(delete, { { "x" } }):json().error, "Not deleted: which row?")
      T.same(#rows(), 1)
      T.same(t:rpc(delete, { rows()[1][key] }):json().result, true)
      T.same(rows(), {})
    end
    works("CREATE TABLE papers (id TEXT PRIMARY KEY, title TEXT)", "papers", "/papers", "Papers", "id", { id = "a-1", title = "x" }, { id = "a-2", title = "é's" })
    works("CREATE TABLE countries (code TEXT PRIMARY KEY, name TEXT) WITHOUT ROWID", "countries", "/countries", "Countries", "code",
      { code = "PH", name = "Pilipinas" }, { code = "007", name = "Seven" })
    works("CREATE TABLE plain (label TEXT, id INTEGER)", "plain", "/plain", "Plain", "rowid", { label = "x", id = 5 }, { label = "y", id = 5 })
    works("CREATE TABLE seats (hall TEXT, seat INTEGER, PRIMARY KEY (hall, seat))", "seats", "/seats", "Seats", "rowid", { hall = "A", seat = 1 }, { hall = "A", seat = 2 })
    works('CREATE TABLE shifts (id INTEGER PRIMARY KEY, "start" INTEGER, "end" INTEGER, "open" BOOLEAN)', "shifts", "/shifts", "Shifts", "id",
      { start = 1, ["end"] = 2, open = true }, { start = 3, ["end"] = 4, open = 0 })
    T.same(S.studio(t, "diagnostics"):json().problems, {})
    for _, case in ipairs({
      { "CREATE TABLE pairs (a TEXT, b TEXT, PRIMARY KEY (a, b)) WITHOUT ROWID", "has no key of one column" },
      { "CREATE TABLE pairs (rowid TEXT, label TEXT)", "has no key of one column" },
      { "CREATE TABLE pairs (api_token TEXT PRIMARY KEY, n INTEGER)", "looks like a secret" },
    }) do
      Db.statement("DROP TABLE IF EXISTS pairs")
      Db.statement(case[1])
      T.contains(S.studio(t, "ui/crud", { model = "pairs" }):json().error, case[2])
    end
    S.studio(t, "ui/crud", { model = "pairs", fields = "api_token,n:int" }):assert_ok() -- (named, so meant)
    -- The page in a browser: a new row, a change, a change of its key, a mistake, and away with it
    for _, virtual in ipairs({ false, true }) do
      S.studio(t, "ui/crud", { model = "countries", virtual = virtual, force = true }):assert_ok()
      local seen = t:browser("/countries", [[
        const click = async (label) => { $$('button').filter((b) => b.textContent.trim() === label)[0].click(); await settle(); };
        const fields = () => $$('input').filter((i) => i.getAttribute('type') !== 'search');
        const type = async (values) => {
          const inputs = fields();
          for (const [i, value] of values.entries()) { inputs[i].value = value; inputs[i].dispatchEvent({ type: 'input' }); await settle(); }
        };
        const text = () => document.body.textContent;
        await click('+ New Country');
        await type(['PH', 'Pilipinas']);
        await click('Save');
        await until(() => text().includes('Pilipinas') && fields().length === 0, 'the new row');
        await click('Edit');
        assert.match(text(), /Edit Country #PH/);
        await type(['', 'Philippines']);
        await click('Save');
        await until(() => /required/i.test(text()), 'what is wrong with it');
        await type(['PHL', 'Philippines']);
        await click('Save');
        await until(() => text().includes('PHL') && fields().length === 0, 'the changed row');
        await click('Delete');
        await until(() => !text().includes('PHL'), 'the row gone');
      ]])
      T.eq(seen.status, 200)
      T.eq(Db.table("countries"):count(), 0)
    end
    -- Limits: a name and the number of fields
    T.contains(S.studio(t, "ui/crud", { model = ("x"):rep(129) }):json().error, "129 characters long: 128 is the most")
    T.contains(S.studio(t, "ui/crud", { model = "Wide", fields = ("y"):rep(129) }):json().error, "129 characters long")
    local many = {}
    for i = 1, 201 do many[i] = "f" .. i end
    T.contains(S.studio(t, "ui/crud", { model = "Wide", fields = table.concat(many, ",") }):json().error, "201 fields: 200 is the most")
    T.contains(S.studio(t, "ui/crud", { model = "Wide", fields = "a,b,a" }):json().error, "'a' is there twice")
  end)
end)

T.test("ui/export and ui/install: a component goes from one app to another", function()
  local bundle
  with_studio(function(t, _, dir)
    fs.write_file(fs.join(dir, "outside.lynl"), "function Outside()\n  return <p>x</p>\nend\n")
    local d = S.studio(t, "ui/export", { file = "/ui/components/Badge.lynl", version = "2.0.0", author = "Zoë" }):assert_ok():json()
    bundle = d.bundle
    T.same({ d.ok, bundle.schema, bundle.name, bundle.version, bundle.author, bundle.requires }, { true, "lyn-ui/v1", "Badge", "2.0.0", "Zoë", nil })
    T.same(S.studio(t, "ui/export", { file = "ui/pages/index.lynl", name = "Home" }):json().bundle.requires, { "Badge" })
    for _, file in ipairs({ "", "../lyn.json", "ui/../lyn.json" }) do
      T.same(S.studio(t, "ui/export", { file = file }).status, 400, file)
    end
    for _, file in ipairs({ "lyn.json", "outside.lynl", ".env", "ui/nope.lynl", "ui", "ui/components/Badge.lynl%00" }) do
      local r = S.studio(t, "ui/export", { file = file })
      T.same(r.status, 404, file)
      T.contains(r:json().error, "inside configured project sources")
    end
  end, { [".env"] = "A=1\n" })

  with_studio(function(t, _, dir)
    local d = S.studio(t, "ui/install", { bundle = json.encode(bundle) }):assert_ok():json()
    T.same(d, { ok = true, path = "ui/components/Badge.lynl", namespace = "ui.components" })
    T.same(fs.read_file(dir .. "/ui/components/Badge.lynl"), bundle.source)
    T.contains(S.studio(t, "ui/install", { bundle = json.encode(bundle) }):json().error, "already exists")
    local function refused(b, why)
      local r = S.studio(t, "ui/install", { bundle = type(b) == "table" and json.encode(b) or b })
      T.same(r.status, 500, why)
      T.contains(r:json().error, why)
    end
    refused("{", "Invalid .lyn-ui.json bundle")
    refused({ schema = "v2" }, "Unsupported UI bundle schema")
    refused({ schema = "lyn-ui/v1", name = "X", source = "" }, "missing component source")
    refused({ schema = "lyn-ui/v1", name = "X", source = { 1 } }, '"source" must be text')
    refused({ schema = "lyn-ui/v1", name = "../X", source = "x" }, "Invalid component name")
    refused({ schema = "lyn-ui/v1", name = "9", source = "x" }, "Invalid component name")
    refused({ schema = "lyn-ui/v1", name = "X", language = "php", source = "x" }, "another language")
    refused({ schema = "lyn-ui/v1", name = "X", source = "function X()\n  return <p>\nend" }, "ui/components/X.lynl:2")
    refused({ schema = "lyn-ui/v1", name = "X", source = "function X() return <Y/> end", requires = { "Y", "Badge" } }, "X needs Y, which")
    refused({ schema = "lyn-ui/v1", name = "X", source = "function HomePage()\n  return <p>x</p>\nend" }, "already has a component called HomePage")
    T.same(fs.exists(dir .. "/ui/components/X.lynl"), false)
    T.same(S.studio(t, "ui/install", { bundle = " " }).status, 400)
    -- Never through a link
    local target = dir .. "/elsewhere.txt"
    fs.write_file(target, "keep")
    os.execute("ln -s '" .. target .. "' '" .. dir .. "/ui/components/Linked.lynl'")
    for _, force in ipairs({ true, false }) do
      local r = S.studio(t, "ui/install", { bundle = json.encode({ schema = "lyn-ui/v1", name = "Linked", source = "function Linked() return <p>x</p> end" }), force = force })
      T.contains(r:json().error, "symbolic link")
    end
    T.same(fs.read_file(target), "keep")
  end, { ["ui/components/Badge.lynl"] = false, ["ui/pages/index.lynl"] = "function HomePage()\n  return <p>home</p>\nend\n" })
end)

T.test("a project folder that can't be written to", function()
  if fs.getenv("USER") == "root" then return end -- (root may write everywhere)
  with_studio(function(t, _, dir)
    os.execute("chmod -R a-w '" .. dir .. "/ui'")
    local ok, err = pcall(function()
      local r = S.studio(t, "ui/add", { name = "Pagination" })
      T.same(r.status, 500)
      T.contains(r:json().error, "Cannot write")
      T.contains(S.studio(t, "ui/crud", { model = "Thing" }):json().error, "Cannot write")
      t:get("/"):assert_ok()
      S.studio(t, "overview"):assert_ok()
    end)
    os.execute("chmod -R u+w '" .. dir .. "/ui'")
    if not ok then error(err, 0) end
  end)
end)

T.test("the words for pages with nothing on them: their samples are Lua, and do what they say", function()
  local PortInfo = require("lyn.dev.port_info")
  local seen = {}
  for name, text in pairs(PortInfo.studio_text()) do
    for sample in tostring(text):gmatch("<code>(.-)</code>") do
      if sample:find("%(") and not sample:find("...", 1, true) then
        S.compiles("lua", sample, name)
        seen[#seen + 1] = name
      end
    end
  end
  T.ok(#seen >= 8, #seen .. " samples")
  local function run(name)
    local sample = PortInfo.studio_text()[name]:match("<code>(.-)</code>")
    local cleaned = false
    setfenv(S.compiles("lua", sample, name), setmetatable({ clean_up = function() cleaned = true end }, { __index = function(_, key) return Lyn[key] or _G[key] end }))()
    return function() return cleaned end
  end
  S.with_app({ ["ui/pages/index.lynl"] = "function HomePage()\n  return <p>x</p>\nend\n" }, function(t)
    Lyn.Db.connect("sqlite::memory:")
    run("liveEmpty")
    run("liveEventsEmpty")
    run("servicesEmpty")
    local cleaned = run("schedulesEmpty")
    local live = S.studio(t, "live"):json()
    T.same({ live.channels[1].name, live.events[1].channel, live.events[1].payload }, { "orders", "orders", '{"id":1}' })
    T.same(S.studio(t, "services"):json().services[1].name, "billing")
    local task = S.studio(t, "schedules"):json().tasks[1]
    T.same({ task.name, task.expression }, { "clean-up", "0 3 * * *" })
    Lyn.Schedule.run_task(1)
    T.ok(cleaned())
  end)
end)

T.test("messages: no password of an address, field or setting is in them, and nothing else is missing", function()
  local Mask = require("lyn.dev.mask")
  local X = Mask.TEXT
  for message, shown in pairs({
    -- Addresses, up to the last @ of a word: a password can hold @, / and :
    ["redis://app:S3cr/et@1@cache:6379 refused"] = "redis://" .. X .. "@cache:6379 refused",
    ["no answer from (app:S3cr:et@db.example)"] = "no answer from (" .. X .. "@db.example)",
    ["smtp://key@mail.example"] = "smtp://" .. X .. "@mail.example",
    ['url="mysql://a:b@h/db", again a:b@h'] = 'url="mysql://' .. X .. '@h/db", again ' .. X .. "@h",
    -- These have no password
    ["ann@x.example isn't there"] = "ann@x.example isn't there",
    ['{"to":"ann@x.example"}'] = '{"to":"ann@x.example"}',
    ['{"id":7,"to":["ann@x.example","bob@x.example"]}'] = '{"id":7,"to":["ann@x.example","bob@x.example"]}',
    ["{'id':7,'to':'ann@x.example'}"] = "{'id':7,'to':'ann@x.example'}",
    ['{"id":7,"url":"app:S3cr/et@1@cache"}'] = '{"id":7,"url":"' .. X .. '@cache"}',
    [":secret@cache"] = X .. "@cache",
    ['{"id":7,"url":":S3cr@cache"}'] = '{"id":7,"url":"' .. X .. '@cache"}',
    ['":S3cr@cache"'] = '"' .. X .. '@cache"',
    ["dsn=':S3cr@cache'"] = "dsn='" .. X .. "@cache'",
    ['{\\"id\\":7,\\"to\\":\\"ann@x.example\\"}'] = '{\\"id\\":7,\\"to\\":\\"ann@x.example\\"}',
    ["corp\\:S3cr@cache"] = X .. "@cache",
    ["to:@x"] = "to:@x",
    ["12:30 @ home"] = "12:30 @ home",
    ["@"] = "@",
    -- Fields, in quotes or not
    ["host=h password=abc user=u"] = "host=h password=" .. X .. " user=u",
    ["PassWord = 'a b;c' x"] = "PassWord = " .. X .. " x",
    ['pwd="a b'] = "pwd=" .. X,
    ["?passwd=a&x=1&password=b"] = "?passwd=" .. X .. "&x=1&password=" .. X,
    ["(password=abc)"] = "(password=" .. X .. ")",
    ["password=, password="] = "password=, password=",
    ["the password is wrong"] = "the password is wrong",
    [""] = "",
  }) do
    T.same(Mask.message(message), shown, message)
  end

  -- The values of secret settings, as they are and as an address has them; the longer one first
  S.with_env({ API_KEY = "a%1.b+c d", OTHER_TOKEN = "a%1.b", TINY_SECRET = "abc", APP_NAME = "Shop" }, function()
    T.same(Mask.message("Shop: a%1.b+c d, a%251.b%2Bc%20d, a%1.b and abc"), "Shop: " .. X .. ", " .. X .. ", " .. X .. " and abc")
  end)
  -- Paths under a name like a secret's: every message with the name of a file has them
  local dir = fs.mkdtemp("lyn-mask")
  S.with_env({ AUTH_DIR = dir, SSH_AUTH_SOCK = "/tmp/agent.42", AUTH_FILE = "/no/such/folder" }, function()
    T.same(Mask.message(dir .. "/app/boot.lua: /tmp/agent.42 /no/such/folder"), dir .. "/app/boot.lua: /tmp/agent.42 " .. X)
  end)
  fs.rm_rf(dir)
  -- Not text, no UTF-8, and too much of it
  T.same(Mask.message({}):sub(1, 6), "table:")
  T.same(Mask.message("a\255b"), "a\239\191\189b")
  local long = Mask.message(("é"):rep(100000) .. " password=abc")
  T.ok(str.utf8_valid(long) and str.utf8_len(long) <= 1001, str.utf8_len(long))
  -- In markup, an address ends where its quotes or its tag do
  T.same(Mask.addresses('<a href="redis://a:b@h">c@d</a>', true), '<a href="redis://' .. X .. '@h">c@d</a>')
end)

T.test("queue: no secret in what a job says of its progress; and no action without the database", function()
  S.with_app({ ["ui/pages/index.lynl"] = "function HomePage()\n  return <p>x</p>\nend\n" }, function(t)
    for _, action in ipairs({ "queue/work", "queue/retry", "queue/forget" }) do
      local answer = S.studio(t, action, { all = true })
      T.same({ answer.status, answer:json().error }, { 400, "Database is not connected" }, action)
    end
    Db.connect("sqlite::memory:")
    Queue.register("sync", function(_, job) job.progress(10, "from redis://app:S3cr/et@1@cache") end)
    Queue.register("bad", function() error("password=S3cr/et@1") end)
    Queue.dispatch("sync", {})
    Queue.dispatch("bad", {}, { max_attempts = 2 })
    for _ = 1, 2 do Queue.work_next() end
    local answer = S.studio(t, "queue"):assert_ok()
    T.contains(answer.body, "@cache")
    T.ok(not answer.body:find("S3cr", 1, true), answer.body)
    -- A table that is there and can't be read is an error, not one without rows
    local read = Db.read
    Db.read = function() error("disk I/O error at app:S3cr/et@1@db", 0) end
    local ok, unreadable = pcall(S.studio, t, "db/rows?table=_lyn_jobs")
    Db.read = read
    T.same({ ok, unreadable.status, unreadable:json().error }, { true, 500, "disk I/O error at ••••••••@db" })
  end)
end)

T.test("accounts: the configured id column is their id, also next to a column named id", function()
  S.with_app({ ["ui/pages/index.lynl"] = "function HomePage()\n  return <p>x</p>\nend\n" }, function(t)
    Db.connect("sqlite::memory:")
    Db.statement("CREATE TABLE users (id INTEGER, uid TEXT, email TEXT, role TEXT, password_hash TEXT)")
    Db.statement("INSERT INTO users VALUES (1, 'u-2', 'ann@x.example', 'admin', 'x'), (2, 'u-1', 'bob@x.example', 'admin', 'x'), (3, NULL, 'cy@x.example', 'admin', 'x')")
    Auth.configure({ id_column = "uid" })
    local ids = {}
    for i, account in ipairs(S.studio(t, "impersonation"):assert_ok():json().accounts) do ids[i] = account.id end
    table.sort(ids)
    T.same(ids, { "u-1", "u-2" })
    T.same(Auth.find_account("u-1").email, "bob@x.example")
    T.same(S.studio(t, "impersonation/start", { id = "u-2" }):assert_ok():json().ok, true)
    T.same(S.studio(t, "impersonation"):json().currentUser.email, "ann@x.example")
  end)
end)
