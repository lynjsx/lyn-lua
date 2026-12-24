-- Who gets into the Admin Console, and for how long: hosts, visitors from elsewhere, signing in with a password or, on
-- the developer's computer, with a click, and sessions whose account changed since.
local T = require("harness")
local S = require("support")
local AppTester = require("lyn.testing.app_tester")
local Lyn = require("lyn")
local LocalVisitor = require("lyn.http.local_visitor")
local SignIn = require("lyn.admin.sign_in")
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local Auth, Db, RateLimiter, Session = Lyn.Auth, Lyn.Db, Lyn.RateLimiter, Lyn.Session

local FILES = {
  ["lyn.json"] = '{ "name": "Shop" }',
  ["ui/api/session.lynl"] = [[
-- @route("GET", "/who")
function who()
  return { id = Auth.id() }
end

-- @route("POST", "/become/{id}")
-- @csrf(false)
function become(id)
  Auth.login(tonumber(id))
  return true
end

-- @route("POST", "/try/{id}")
-- @csrf(false)
function try_account(id)
  Auth.impersonate(tonumber(id))
  return true
end
]],
}

-- fn(tester, app): with the options of app:admin(), or as `lynlua serve` has it without any
local function with_admin(opts, fn)
  S.with_project(FILES, function(_, project)
    local app = Lyn.App.new(project)
    if opts then app:admin(opts) else app:hot() end
    fn(AppTester.new(app), app)
  end)
end

local CALL = { ["X-Lyn-Admin"] = "1", ["Content-Type"] = "application/json" }

-- One request, as told: { path, method, host, peer, ip, body, headers }. A call of the page unless it is a page
local function ask(t, r)
  local headers = {}
  if r.path:find("/api/", 1, true) then
    for k, v in pairs(CALL) do headers[k] = v end
  end
  for k, v in pairs(r.headers or {}) do headers[k] = v or nil end
  if r.host ~= nil then headers.Host = r.host or nil end
  if r.host == false then t.default_headers = {} end
  return t:request(r.method or (r.body and "POST" or "GET"), "/_lyn/admin" .. r.path,
    { headers = headers, body = r.body and json.encode(r.body), ip = r.ip or r.peer, raw_peer = r.peer })
end

local function schema_status(t) return S.admin(t, "schema").status end

-- ---------------------------------------------------------------------------------------------------------------
-- Host, and calls of other sites
-- ---------------------------------------------------------------------------------------------------------------

T.test("host: while it is developed the console answers to this computer's names, and to those it is told", function()
  local function check(opts, env, want)
    S.with_env(env, function()
      with_admin(opts, function(t)
        for host, status in pairs(want) do
          for _, path in ipairs({ "", "/login" }) do
            local answer = ask(t, { path = path, host = host })
            T.same(answer.status, status, path .. " at " .. str.log_safe(host, 60))
            if status == 403 then
              local body = json.decode(answer.body)
              T.same(body.ok, false)
              T.contains(body.error, "does not answer to Host '")
              T.contains(body.error, "LYN_ADMIN_HOSTS=")
            end
          end
        end
        T.same(ask(t, { path = "/login", host = false }).status, 200, "no browser leaves the Host out")
      end)
    end)
  end
  local mine = { ["localhost"] = 200, ["localhost:8000"] = 200, ["LOCALHOST"] = 200, ["app.localhost:80"] = 200, ["127.0.0.1:8000"] = 200, ["[::1]:8000"] = 200,
    ["192.168.1.5:8000"] = 200, ["evil.example"] = 403, ["localhost.evil.example"] = 403, ["notlocalhost"] = 403, ["\255\0x"] = 403, ["[::1"] = 403 }
  check(nil, { LYN_ADMIN_HOSTS = false }, mine)
  -- A password doesn't stop another site's page from reaching this computer under a name of its own
  check(nil, { LYN_ADMIN_PASSWORD = "pw" }, mine)
  check(nil, { LYN_ADMIN_HOSTS = "shop.test:8000, Other.Test" }, { ["shop.test"] = 200, ["other.test:1"] = 200, ["localhost"] = 200, ["evil.example"] = 403 })
  -- With a rule of its own, or a password on a server, the app may have any name; or those it names, and no others
  local rule = function() return true end
  check({ guard = rule }, {}, { ["evil.example"] = 200, ["localhost"] = 200 })
  check({ guard = rule, allowed_hosts = { "admin.example" } }, {}, { ["admin.example"] = 200, ["localhost"] = 403, ["evil.example"] = 403 })
  local production = { APP_ENV = "production", APP_KEY = ("k"):rep(40), LYN_ADMIN_PASSWORD = "pw" }
  check({}, production, { ["shop.example"] = 200, ["localhost"] = 200 })
  production.LYN_ADMIN_HOSTS = "admin.example"
  check({}, production, { ["admin.example"] = 200, ["shop.example"] = 403 })
end)

T.test("calls: only from the console's own page", function()
  with_admin(nil, function(t)
    S.users()
    S.sign_in(t):assert_ok()
    local BAD = { { ["X-Lyn-Admin"] = false }, { ["X-Lyn-Admin"] = "yes" }, { ["Sec-Fetch-Site"] = "cross-site" }, { ["Sec-Fetch-Site"] = "same-site" },
      { ["Sec-Fetch-Site"] = "\0" }, { Origin = "https://evil.example" }, { Origin = "http://localhost:9999" }, { Origin = "http://localhost" },
      { Origin = "null" }, { Origin = "\255" } }
    for _, headers in ipairs(BAD) do
      for _, call in ipairs({ { "/api/schema" }, { "/api/rbac" }, { "/api/docs" }, { "/api/invoke", {} }, { "/api/logout", {} }, { "/api/login", {} }, { "/api/dev-login", {} } }) do
        T.same(ask(t, { path = call[1], body = call[2], headers = headers }).status, 403, call[1] .. " with " .. str.log_safe(json.encode(headers), 80))
      end
    end
    T.same(schema_status(t), 200, "and none of them signed anybody out")
    for _, headers in ipairs({ {}, { ["Sec-Fetch-Site"] = "none" }, { Origin = "http://localhost:8000", ["Sec-Fetch-Site"] = "same-origin" } }) do
      T.same(ask(t, { path = "/api/schema", headers = headers }).status, 200)
    end
    T.same(ask(t, { path = "/api/schema", host = "localhost", headers = { Origin = "http://localhost" } }).status, 200)
    T.same(ask(t, { path = "/api/schema", host = "localhost", headers = { Origin = "https://localhost:8443" } }).status, 403)
    T.same(ask(t, { path = "/api/schema", host = "localhost:443", headers = { Origin = "https://localhost" } }).status, 200)
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- Visitors from elsewhere
-- ---------------------------------------------------------------------------------------------------------------

-- What tunnels and proxies on this computer send for a visitor elsewhere: they connect from 127.0.0.1
local TUNNELS = {
  cloudflared = { ["CF-Connecting-IP"] = "203.0.113.7", ["X-Forwarded-For"] = "203.0.113.7", ["CF-Ray"] = "x" },
  ngrok = { ["X-Forwarded-For"] = "203.0.113.7", ["X-Forwarded-Host"] = "abc.ngrok.app" },
  tailscale = { ["X-Forwarded-For"] = "100.64.0.9" },
  ["a proxy that says it as the standard does"] = { Forwarded = 'for="[2001:db8::7]";proto=https' },
  ["a proxy that asks for localhost"] = { ["X-Forwarded-Host"] = "shop.example" },
  ["the last of several"] = { ["X-Forwarded-For"] = "127.0.0.1, 203.0.113.7" },
  ["an address nobody can read"] = { ["X-Forwarded-For"] = "unknown" },
}
local LOCAL = {
  ["nobody in between"] = {},
  ["a dev proxy on this computer"] = { ["X-Forwarded-For"] = "127.0.0.1", ["X-Forwarded-Host"] = "localhost:5173", ["X-Forwarded-Proto"] = "http" },
  ["two of them"] = { ["X-Forwarded-For"] = "::1, 127.0.0.1" },
}

T.test("without a rule the console is the developer's: nobody else gets a page, a list of accounts or a sign-in", function()
  with_admin(nil, function(t)
    S.users()
    local function closed(what, r)
      for _, call in ipairs({ { "" }, { "/login" }, { "/api/schema" }, { "/api/login", { email = "ada@example.com", password = S.PASSWORD } }, { "/api/dev-login", { id = 1 } } }) do
        r.path, r.body = call[1], call[2]
        local answer = ask(t, r)
        T.same(answer.status, 403, what .. ": " .. call[1])
        T.contains(answer.body, "restricted to localhost")
        T.ok(not answer.body:find("ada@", 1, true))
      end
    end
    for name, headers in pairs(TUNNELS) do closed(name, { peer = "127.0.0.1", headers = headers }) end
    closed("another computer", { peer = "192.168.1.9" })
    closed("another computer, by IPv6", { peer = "fe80::1" })
    -- The address of the connection counts, never the one a trusted proxy's header gave
    closed("a proxy elsewhere, whatever address it gives", { peer = "203.0.113.9", ip = "127.0.0.1" })
    for name, headers in pairs(LOCAL) do
      for _, peer in ipairs({ "127.0.0.1", "::1", "::ffff:127.0.0.1", "127.0.0.2" }) do
        T.contains(ask(t, { path = "", peer = peer, headers = headers }):assert_ok().body, "ada@example.com", name .. " from " .. peer)
      end
    end
  end)
end)

T.test("with a password, everybody may try it and nobody may do without", function()
  S.with_env({ LYN_ADMIN_PASSWORD = "s3cret" }, function()
    with_admin(nil, function(t)
      S.users()
      local everybody = { { peer = "127.0.0.1" }, { peer = "192.168.1.9" } }
      for _, headers in pairs(TUNNELS) do everybody[#everybody + 1] = { peer = "127.0.0.1", headers = headers } end
      for _, r in ipairs(everybody) do
        r.path = ""
        local page = ask(t, r):assert_ok()
        T.contains(page.body, '"devAccounts":[]')
        r.path, r.body = "/api/dev-login", { id = 1 }
        T.same(ask(t, r).status, 403)
        r.path, r.body = "/api/schema", nil
        T.same(ask(t, r).status, 401)
      end
      T.same(ask(t, { path = "/api/login", peer = "192.168.1.9", body = { username = "admin", password = "s3cret" } }).status, 200)
      T.same(ask(t, { path = "/api/schema", peer = "192.168.1.9" }):json().mode, "guarded")
    end)
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- The app's own rules
-- ---------------------------------------------------------------------------------------------------------------

T.test("a guard lets in who it says true for, and nothing else counts", function()
  local answer
  with_admin({ guard = function(req) return answer, req.path end }, function(t)
    for _, no in ipairs({ false, 1, "yes", {} }) do
      answer = no
      local page = t:get("/_lyn/admin")
      T.same(page.status, 403)
      S.same_page(page.body, "admin-forbidden.html")
      T.contains(page.body, "Your request was rejected by the configured admin guard.")
      T.same({ S.admin(t, "schema").status, S.admin(t, "schema"):json().error }, { 403, "Forbidden" })
    end
    answer = nil
    T.same(schema_status(t), 403)
    answer = true
    T.same(t:get("/_lyn/admin").status, 200)
    T.same(schema_status(t), 200)
    T.same(ask(t, { path = "/api/schema", peer = "203.0.113.9" }).status, 200)
  end)
end)

T.test("an ability: signed in to the console or the app, and allowed", function()
  with_admin({ ability = "console" }, function(t)
    S.users()
    Auth.define_gate("console", function(user) return user.name == "Ada" end)
    S.same_page(t:get("/_lyn/admin"):assert_ok().body, "admin-login.html")
    T.same(t:get("/_lyn/admin", { Accept = "application/json" }).status, 401)
    T.same(schema_status(t), 401)
    t:acting_as({ id = 2, name = "Bob" })
    local page = t:get("/_lyn/admin")
    T.same(page.status, 403)
    T.contains(page.body, "Signed-in account lacks the required &#039;console&#039; permission.")
    T.same(schema_status(t), 403)
    t:clear_cookies():acting_as({ id = 1, name = "Ada" })
    T.same(S.admin(t, "schema"):assert_ok():json().user.name, "Ada")
    t:clear_cookies()
    T.same({ S.sign_in(t, "bob@example.com").status, S.sign_in(t, "bob@example.com"):json().error }, { 403, "Account does not have the required 'console' permission." })
    T.same(S.sign_in(t).status, 200)
    T.same(schema_status(t), 200)
  end)
  with_admin({ ability = "console", built_in_login = false }, function(t)
    S.users()
    Auth.configure({ login_redirect = "/sign-in" })
    local page = t:get("/_lyn/admin")
    T.same({ page.status, page:header("location") }, { 302, "/sign-in" })
  end)
end)

T.test("a sign-in that is asked for, or not", function()
  with_admin({ require_login = true }, function(t)
    T.same(schema_status(t), 401)
    local answer = S.sign_in(t)
    T.same(answer.status, 400)
    T.contains(answer:json().error, "No authentication backend configured")
  end)
  with_admin({ require_login = false }, function(t)
    S.users()
    T.same(schema_status(t), 200)
    T.same(ask(t, { path = "/api/schema", peer = "192.168.1.9" }).status, 403)
  end)
  -- Nothing configured, and not the developer's: an app that made the panel itself
  S.with_project(FILES, function(_, project)
    local panel = require("lyn.admin.admin_panel").new(project)
    local res = panel:handle(Lyn.Request.new({ method = "GET", uri = "/_lyn/admin", headers = { Host = "localhost" }, ip = "127.0.0.1" }))
    T.same(res.status, 403)
  end)
end)

T.test("the app's own way to check a password", function()
  local asked
  with_admin({ authenticate = function(name, password, req)
    asked = { name, password, req.method }
    if password == "plain" then return true end
    if password == "row" then return { id = 2, name = "Bob", email = "bob@example.com", role = 7 } end
    if password == "stranger" then return { fullName = "Eve" } end
    return password == "text" and "yes" or nil
  end }, function(t)
    S.users()
    T.same(S.sign_in(t, " boss ", "nope").status, 401)
    T.same(asked, { "boss", "nope", "POST" })
    T.same(S.sign_in(t, "boss", "text").status, 401)
    T.same(S.sign_in(t, "boss", "plain"):json().user, { id = "boss", name = "boss", email = "boss", role = "admin" })
    T.same(t:get("/who"):json().id, nil)
    T.same(S.sign_in(t, "x", "stranger"):json().user, { id = json.null, name = "Eve", email = json.null, role = json.null })
    T.same(S.sign_in(t, "x", "row"):json().user, { id = 2, name = "Bob", email = "bob@example.com", role = "7" })
    T.same({ t:get("/who"):json().id, schema_status(t) }, { 2, 200 })
    -- It is an account of the app's: the console goes when the app has somebody else, or it is gone
    Db.table("users"):where("id", 2):delete()
    T.same(schema_status(t), 401)
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- LYN_ADMIN_* and the users table
-- ---------------------------------------------------------------------------------------------------------------

T.test("the password in .env, with a name or an email address", function()
  local function names(env, want)
    S.with_env(env, function()
      with_admin(nil, function(t)
        for name, status in pairs(want) do T.same(S.sign_in(t, name, "s3cret").status, status, name) end
        T.same(S.sign_in(t, next(want), "S3cret").status, 401)
      end)
    end)
  end
  names({ LYN_ADMIN_PASSWORD = "s3cret" }, { admin = 200, ADMIN = 200, root = 401 })
  names({ LYN_ADMIN_PASSWORD = " s3cret ", LYN_ADMIN_USER = "Root" }, { root = 200, admin = 401 })
  names({ LYN_ADMIN_PASSWORD = "s3cret", LYN_ADMIN_EMAIL = "ops@example.com", LYN_ADMIN_USER = "ops" }, { ["OPS@example.com"] = 200, ops = 200, admin = 401 })
  names({ LYN_ADMIN_PASSWORD = "wrong", LYN_ADMIN_PASSWORD_HASH = Auth.hash("s3cret") }, { admin = 200 })
  names({ LYN_ADMIN_PASSWORD = "s3cret", LYN_ADMIN_PASSWORD_HASH = "junk" }, { admin = 401 })
  S.with_env({ LYN_ADMIN_PASSWORD = "s3cret", LYN_ADMIN_EMAIL = "ops@example.com" }, function()
    with_admin(nil, function(t)
      S.users()
      T.same(S.sign_in(t).status, 401, "the users table isn't asked then")
      T.same(S.admin(t, "login", { username = "ops@example.com", password = "s3cret" }):json().user,
        { id = "env-admin", name = "ops@example.com", email = "ops@example.com", role = "admin" })
      T.same(schema_status(t), 200)
      Lyn.Env.set("LYN_ADMIN_EMAIL", "new@example.com")
      T.same(schema_status(t), 401, "new credentials end the sign-ins with the old ones")
      T.same(S.admin(t, "login", { username = "new@example.com", password = "s3cret" }).status, 200)
      Lyn.Env.unset("LYN_ADMIN_PASSWORD")
      T.same(schema_status(t), 401)
    end)
  end)
end)

T.test("accounts of the users table: by email address or user name, administrators only", function()
  with_admin(nil, function(t)
    local add = S.users({ username = true })
    add("Cy", "Cy@Example.com", "owner")
    add("Di", "di@example.com", "super_admin", { password_hash = false, username = "di" })
    Db.execute("UPDATE users SET password_hash = NULL WHERE name = 'Di'")
    local COLUMNS = { ["ada@example.com"] = 200, [" ADA@Example.COM "] = 200, ["Cy@Example.com"] = 200, ada = 200, ["cy@example.com"] = 401, ADA = 401,
      ["nobody@example.com"] = 401, ["' OR 1=1 --"] = 401, ["\255\0"] = 401, di = 401 }
    for name, status in pairs(COLUMNS) do
      RateLimiter.reset()
      local answer = S.sign_in(t:clear_cookies(), name)
      T.same(answer.status, status, str.log_safe(name, 40) .. " " .. answer.body)
      T.same(schema_status(t), status == 200 and 200 or 401)
    end
    RateLimiter.reset()
    t:clear_cookies()
    t:post("/become/2", {})
    for _, name in ipairs({ "bob@example.com", "Bob" }) do
      local answer = S.sign_in(t, name)
      T.same(answer.status, 403)
      T.contains(answer:json().error, "isn't an administrator's (a role of admin, super, superadmin, super_admin, owner)")
    end
    T.same({ t:get("/who"):json().id, schema_status(t) }, { 2, 401 }, "Bob is still signed in to the app, and not here")
    -- Every permission, or the app's own rule, makes an administrator too
    Auth.define_gate("admin", function(user) return user.name == "Bob" end)
    T.same(S.sign_in(t, "bob@example.com").status, 200)
    T.same(schema_status(t), 200)
    local user = S.sign_in(t):json().user
    T.same(S.keys(user), "email id name role", "no secrets")
  end)
end)

T.test("sign-in fields: both, and texts", function()
  with_admin(nil, function(t)
    S.users()
    for _, case in ipairs({ { {}, 422, "required" }, { { email = "ada@example.com" }, 422, "required" }, { { password = "x" }, 422, "required" },
      { { email = "  ", password = "x" }, 422, "required" }, { { email = json.null, username = json.null, password = json.null }, 422, "required" },
      { { email = { "ada@example.com" }, password = "x" }, 422, '"email" must be text' }, { { email = "a", password = true }, 422, '"password" must be text' },
      { "[]", 400, "JSON object" }, { "x", 400, "JSON object" } }) do
      RateLimiter.reset()
      local answer = S.admin(t, "login", case[1])
      T.same(answer.status, case[2], json.encode(case[1]))
      T.contains(answer:json().error, case[3])
    end
    for _, action in ipairs({ "login", "logout", "dev-login" }) do
      local get = S.admin(t, action)
      T.same({ get.status, get:header("allow") }, { 405, "POST" }, action)
    end
  end)
end)

T.test("a name nobody has takes as long to refuse as a wrong password, and an old hash is made anew", function()
  with_admin(nil, function(t)
    local add = S.users()
    add("Di", "di@example.com", "admin")
    Db.execute("UPDATE users SET password_hash = NULL WHERE name = 'Di'")
    local verify, count = Auth.verify, 0
    Auth.verify = function(...) count = count + 1 return verify(...) end
    local ok, err = pcall(function()
      for _, name in ipairs({ "nobody@example.com", "ada@example.com", "di@example.com" }) do
        count = 0
        T.same(S.sign_in(t, name, "wrong").status, 401)
        T.same(count, 1, name)
      end
    end)
    Auth.verify = verify
    if not ok then error(err, 0) end
    local before = Db.table("users"):find(1).password_hash
    Auth.configure({ pbkdf2_iterations = 2000 })
    S.sign_in(t):assert_ok()
    T.ok(Db.table("users"):find(1).password_hash ~= before)
    T.same(schema_status(t), 200, "the new hash is no new password")
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- Guessing
-- ---------------------------------------------------------------------------------------------------------------

T.test("guesses are counted per address, and signing in doesn't start the count again", function()
  with_admin(nil, function(t)
    S.users()
    for i = 1, 9 do T.same(S.sign_in(t, "x" .. i .. "@example.com").status, 401) end
    T.same(S.sign_in(t).status, 200)
    local answer = S.sign_in(t, "y@example.com")
    T.same(answer.status, 429)
    T.ok(tonumber(answer:header("retry-after")) > 0)
    T.contains(answer:json().error, "Too many login attempts")
    T.same(S.sign_in(t).status, 429, "whatever the account")
  end)
end)

T.test("guesses at one account are counted over all addresses, except on a device it signed in from", function()
  S.with_env({ LYN_ADMIN_PASSWORD = "s3cret" }, function()
    with_admin(nil, function(t, app)
      local function try(tester, n, password, name)
        return ask(tester, { path = "/api/login", peer = "198.51.100." .. n, body = { email = name or "admin", password = password } })
      end
      local home = AppTester.new(app)
      T.same(try(home, 250, "s3cret").status, 200)
      T.ok(home.cookies.lyn_admin_device)
      for i = 1, SignIn.MAX_LOGINS_PER_ACCOUNT do T.same(try(AppTester.new(app), i, "guess").status, 401, "guess " .. i) end
      T.same(SignIn.MAX_LOGINS_PER_ACCOUNT, 20)
      T.same(try(AppTester.new(app), 100, "guess").status, 429)
      T.same(try(AppTester.new(app), 101, "s3cret", "ADMIN ").status, 429, "nobody new, however it is written")
      T.same(try(AppTester.new(app), 102, "x", "other").status, 401, "other accounts aren't held up")
      T.same(try(home, 103, "s3cret").status, 200, "nor its owner, where they signed in before")

      -- The cookie is this account's, and only as it was signed
      local cookie = home.cookies.lyn_admin_device
      for i, bad in ipairs({ cookie .. "x", "x", ("x"):rep(600), "", "a.b" }) do
        local thief = AppTester.new(app)
        thief.cookies.lyn_admin_device = bad
        T.same(try(thief, 110 + i, "s3cret").status, 429)
      end
      local other = AppTester.new(app)
      other.cookies.lyn_admin_device = cookie
      for i = 1, SignIn.MAX_LOGINS_PER_ACCOUNT - 1 do try(other, 120 + i, "x", "other") end
      T.same(try(other, 160, "x", "other").status, 429)
      -- And it has a limit of its own
      home:clear_cookies()
      home.cookies.lyn_admin_device = cookie
      for i = 1, SignIn.MAX_LOGINS_PER_DEVICE do T.same(try(home, 170 + i, "guess").status, 401) end
      T.same(try(home, 190, "s3cret").status, 429)
    end)
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- The developer's sign-in without a password
-- ---------------------------------------------------------------------------------------------------------------

local function listed(t, r)
  r = r or {}
  r.path = "/login"
  local accounts = {}
  for _, a in ipairs(json.decode(ask(t, r).body:match('"devAccounts":(%b[])') or "[]")) do accounts[#accounts + 1] = a.id .. " " .. tostring(a.name) end
  return accounts
end

T.test("quick sign-in: administrators' accounts, by their id as it was sent", function()
  with_admin(nil, function(t)
    local add = S.users()
    add(nil, "", "OWNER", { name = "</script>\255" })
    T.same(listed(t), { "1 Ada", "3 </script>\239\191\189" })
    T.ok(not ask(t, { path = "/login" }).body:find("TOTP", 1, true))
    for _, case in ipairs({ { {}, 422, "Specify an admin account id" }, { { id = "" }, 422 }, { { id = json.null }, 422 }, { { id = { 1 } }, 422, '"id" must' }, { { id = 1.5 }, 422 },
      { { id = true }, 422 }, { { id = 2 }, 403, "does not have an admin role" }, { { id = 99 }, 403 }, { { id = "1x" }, 403 }, { { id = "01" }, 403 }, { "[1]", 400 } }) do
      local answer = S.admin(t, "dev-login", case[1])
      T.same(answer.status, case[2], json.encode(case[1]))
      if case[3] then T.contains(answer:json().error, case[3]) end
      T.same(schema_status(t), 401)
    end
    local before = t.cookies.lyn_session or next(t.cookies)
    for _, id in ipairs({ 1, "1" }) do
      T.same(S.admin(t:clear_cookies(), "dev-login", { id = id }):json().user, { id = 1, name = "Ada", email = "ada@example.com", role = "Admin " })
      T.same({ schema_status(t), t:get("/who"):json().id }, { 200, 1 })
    end
    T.ok(before == nil or before ~= t.cookies.lyn_session)
  end)
end)

T.test("quick sign-in: gone as soon as one thing says that this isn't the developer on their computer", function()
  local function offered(t, r)
    r = r or {}
    local shown = #listed(t, r) > 0
    r.path, r.body = "/api/dev-login", { id = 1 }
    local status = ask(AppTester.new(t.app), r).status
    T.same(shown, status == 200, "the list and the sign-in agree")
    return shown
  end
  local function check(what, want, opts, env, r)
    S.with_env(env or {}, function()
      with_admin(opts, function(t)
        S.users()
        T.same(offered(t, r), want, what)
      end)
    end)
  end
  check("on localhost", true)
  check("app:admin() without a rule, in development", true, {})
  check("on another name of this computer", true, nil, nil, { host = "app.localhost:8000" })
  check("an IPv6 address", true, nil, nil, { host = "[::1]:8000", peer = "::1" })
  check("a guard", false, { guard = function() return true end })
  check("an ability", false, { ability = "x" })
  check("an authenticator", false, { authenticate = function() end })
  check("a password", false, nil, { LYN_ADMIN_PASSWORD = "x" })
  check("a password's hash", false, nil, { LYN_ADMIN_PASSWORD_HASH = "x" })
  check("an address of the network, which another computer reaches", false, nil, nil, { host = "192.168.1.5:8000" })
  check("a name that is allowed may be a tunnel's", false, nil, { LYN_ADMIN_HOSTS = "abc.trycloudflare.com" }, { host = "abc.trycloudflare.com" })
  check("another computer", false, nil, nil, { peer = "192.168.1.9" })
  for name, headers in pairs(TUNNELS) do check(name, false, nil, nil, { headers = headers }) end
  -- (app:hot() doesn't start in production; an app that became it afterwards)
  with_admin(nil, function(t)
    S.users()
    T.same(offered(t), true)
    S.with_env({ APP_ENV = "production", APP_KEY = ("k"):rep(40) }, function() T.same(offered(t), false) end)
  end)
end)

T.test("quick sign-in: accounts the app lists itself", function()
  with_admin({ require_login = true }, function(t)
    Auth.configure({ accounts_resolver = function() return { { id = "u-1", name = "Ada", role = "admin", api_token = "t" }, { id = "u-2", role = "member" }, { name = "nobody", role = "admin" } } end })
    T.same(listed(t), { "u-1 Ada" })
    T.same(S.admin(t, "dev-login", { id = "u-1" }).status, 200)
    T.same(schema_status(t), 200)
    Auth.configure({ accounts_resolver = function() return { { id = "u-1", name = "Ada", role = "member" } } end })
    T.same(schema_status(t), 401)
    Auth.configure({ accounts_resolver = function() error("no such service") end })
    T.same(listed(t), {})
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- How long a sign-in lasts
-- ---------------------------------------------------------------------------------------------------------------

T.test("a sign-in ends with what it was based on", function()
  local function ends(what, change, how, still)
    with_admin(nil, function(t)
      S.users()
      if how == "quick" then S.admin(t, "dev-login", { id = 1 }):assert_ok() else S.sign_in(t):assert_ok() end
      T.same(schema_status(t), 200)
      local r = change(t)
      T.same(S.admin(t, "schema", nil, r).status, still and 200 or (r and 403 or 401), what .. " (" .. (how or "password") .. ")")
      if not still and not r then
        T.same(schema_status(t), 401, "and stays so")
        T.contains(t:get("/_lyn/admin").body, "Sign in to")
      end
    end)
  end
  local function sql(text) return function() Db.execute(text) end end
  for _, how in ipairs({ "password", "quick" }) do
    ends("a deleted account", sql("DELETE FROM users WHERE id = 1"), how)
    ends("another role", sql("UPDATE users SET role = 'member' WHERE id = 1"), how)
    ends("no role", sql("UPDATE users SET role = NULL WHERE id = 1"), how)
    ends("another administrator's role", sql("UPDATE users SET role = 'owner' WHERE id = 1"), how, true)
    ends("another name", sql("UPDATE users SET name = 'Countess' WHERE id = 1"), how, true)
  end
  ends("a new password", sql("UPDATE users SET password_hash = 'x' WHERE id = 1"))
  ends("no password", sql("UPDATE users SET password_hash = NULL WHERE id = 1"))
  ends("another account of the app's", function(t) t:post("/become/2", {}):assert_ok() end)
  ends("trying another account out", function(t) t:post("/try/2", {}):assert_ok() end, "password", true)
  for _, how in ipairs({ "password", "quick" }) do
    ends("signing out", function(t) S.admin(t, "logout", {}):assert_ok() end, how)
    ends("a cookie that was changed", function(t) for k, v in pairs(t.cookies) do t.cookies[k] = v:sub(1, -2) .. (v:sub(-1) == "A" and "Q" or "A") end end, how)
    ends("a tunnel", function() return { ["X-Forwarded-For"] = "203.0.113.7" } end, how)
  end
end)

T.test("a quick sign-in doesn't outlive the moment something else says who may come in", function()
  with_admin(nil, function(t)
    S.users()
    S.admin(t, "dev-login", { id = 1 }):assert_ok()
    T.same(t:get("/who"):json().id, 1)
    S.with_env({ LYN_ADMIN_PASSWORD = "s3cret" }, function()
      T.same(schema_status(t), 401)
      T.same(t:get("/who"):json().id, nil, "nor does the app's own session, which it began")
    end)
    T.same(schema_status(t), 401)
  end)
  -- A password's holds: the users table isn't asked any more
  with_admin(nil, function(t)
    S.users()
    S.sign_in(t):assert_ok()
    S.with_env({ LYN_ADMIN_PASSWORD = "s3cret" }, function() T.same(schema_status(t), 401) end)
  end)
end)

T.test("a session that says something else is no sign-in", function()
  with_admin({ require_login = true }, function(t, app)
    S.users()
    for _, mark in ipairs({ false, "", "auth", "custom", "custom-account", "env:x", "account:x", "account:", 5, { "quick" } }) do
      local sign_in = app:admin_panel().sign_in
      local req = Lyn.Request.new({ method = "GET", uri = "/", headers = { Host = "localhost" }, ip = "127.0.0.1" })
      Session.start_from_request(req)
      Session.put("_lyn_admin_auth", { id = 1, name = "Ada", role = "admin" })
      Session.put("_lyn_admin_via", mark or nil)
      T.same(sign_in:user(req), nil, json.encode(mark))
      T.same(Session.get("_lyn_admin_auth"), nil)
      Session.put("_lyn_admin_auth", "Ada")
      T.same(sign_in:user(req), nil)
    end
  end)
  T.same(SignIn.summary("x"), nil)
  T.ok(not SignIn.is_administrator(nil))
  T.ok(not SignIn.is_admin_role({}))
end)

T.test("a refusal says which header told", function()
  with_admin(nil, function(t)
    local answer = ask(t, { path = "", headers = TUNNELS.ngrok })
    T.contains(json.decode(answer.body).error, LocalVisitor.reason({ ["x-forwarded-for"] = "203.0.113.7" }))
    T.contains(answer.body, "X-Forwarded-For: 203.0.113.7")
  end)
end)
