-- Accounts: the Admin Console while they can't be read, a database file that is put right while the app runs, and id
-- columns with another name than "id".
local T = require("harness")
local S = require("support")
local AppTester = require("lyn.testing.app_tester")
local Lyn = require("lyn")
local SignIn = require("lyn.admin.sign_in")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local Auth, Db, Permissions, Queue, Session = Lyn.Auth, Lyn.Db, Lyn.Permissions, Lyn.Queue, Lyn.Session

local FILES = {
  ["lyn.json"] = '{ "name": "Shop", "database": "data/shop.sqlite" }',
  ["ui/api/admin.lynl"] = [[
-- @admin("Danger")
function admin_wipe()
  runs = (runs or 0) + 1
  return "done"
end
]],
}

-- fn(ask, broken, dir, reports): ask(call, opts) calls the console of an app with an administrator, opts are app:admin()'s;
-- broken(fn) runs fn while its database can't be read
local function with_console(fn)
  S.with_project(FILES, function(dir, project)
    fs.mkdir_p(dir .. "/data")
    local file, reports = dir .. "/data/shop.sqlite", {}
    Lyn.App.new(project)
    Db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, password_hash TEXT, role TEXT)")
    Auth.configure({ pbkdf2_iterations = 1000 })
    Db.table("users"):insert({ name = "Maya", email = "maya@x.example", password_hash = Auth.hash("right one"), role = "admin" })
    Lyn.ServerRegistry.configure({ error_reporter = function(err, where) reports[#reports + 1] = where .. ": " .. tostring(err) end })
    local testers = {}
    local function ask(call, opts)
      local key = opts or "serve"
      if not testers[key] then
        local app = Lyn.App.new(Lyn.Project.new(dir))
        if opts then app:admin(opts) else app:hot() end
        testers[key] = AppTester.new(app)
      end
      local method, path = call:match("^(%u+) (%S*)$")
      local body = method == "POST" and json.encode({ email = "maya@x.example", password = "right one", id = path == "/api/dev-login" and 1 or "admin_rpc:ui.api.admin.admin_wipe" }) or nil
      return testers[key]:request(method, "/_lyn/admin" .. path, { headers = { ["X-Lyn-Admin"] = "1", ["Content-Type"] = "application/json" }, body = body })
    end
    local function broken(work)
      Db.disconnect()
      local whole = fs.read_file(file)
      for _, extra in ipairs({ "-wal", "-shm" }) do fs.remove(file .. extra) end
      for _, how in ipairs({ "garbage", "a folder" }) do
        fs.rm_rf(file)
        if how == "garbage" then fs.write_file(file, ("no database "):rep(400)) else fs.mkdir_p(file) end
        Db.register("sqlite:" .. file, { wal = true })
        work(how)
      end
      fs.rm_rf(file)
      fs.write_file(file, whole)
    end
    fn(ask, broken, dir, reports)
  end)
end

local DRIVER_WORDS = { "SQLite", "PRAGMA", "sqlite", "not a database", "unable to open" }

T.test("accounts that can't be read: the console stays closed, also to the developer", function()
  with_console(function(ask, broken, _, reports)
    rawset(_G, "runs", nil)
    T.same(ask("POST /api/invoke").status, 401)
    broken(function(how)
      for _, call in ipairs({ "GET /api/schema", "GET /api/docs", "GET /api/rbac", "POST /api/invoke", "POST /api/login" }) do
        reports[1] = nil
        local answer = ask(call)
        T.same({ answer.status, json.decode(answer.body).ok }, { 503, false }, how .. ": " .. call .. " " .. answer.body)
        T.contains(answer.body, "The database can't be reached")
        for _, word in ipairs(DRIVER_WORDS) do T.eq(answer.body:find(word, 1, true), nil, call .. " " .. answer.body) end
        T.contains(reports[1], "admin sign-in: The database with the app's accounts can't be read: ")
        T.contains(reports[1], how == "garbage" and "not a database" or "unable to open")
        while #reports > 0 do reports[#reports] = nil end
      end
      local page = ask("GET ")
      T.same(page.status, 403)
      T.contains(page.body, "The database can&#039;t be reached")
      for _, word in ipairs(DRIVER_WORDS) do T.eq(page.body:find(word, 1, true), nil, word) end
      T.same({ ask("GET /login").status, ask("POST /api/dev-login").status }, { 200, 403 })
      T.same(runs, nil, "nothing ran")
      while #reports > 0 do reports[#reports] = nil end
    end)
    -- The same server finds the file that was put back
    T.same({ ask("POST /api/invoke").status, ask("GET /api/schema").status }, { 401, 401 })
    T.same(ask("POST /api/login").status, 200)
    T.same({ ask("POST /api/invoke").status, runs }, { 200, 1 })
    -- A session stays signed in over it, and is worth nothing meanwhile
    broken(function() T.same({ ask("POST /api/invoke").status, ask("GET /api/schema").status }, { 503, 503 }) end)
    T.same(ask("POST /api/invoke").status, 200)
    rawset(_G, "runs", nil)
  end)
end)

T.test("accounts that can't be read: a click's sign-in is kept, and what needs no accounts goes on", function()
  with_console(function(ask, broken)
    T.same(ask("POST /api/dev-login").status, 200)
    broken(function() T.same(ask("GET /api/schema").status, 503) end)
    T.same(ask("GET /api/schema").status, 200)
    broken(function()
      local open = ask("GET /api/schema", { require_login = false })
      T.same(open.status, 200)
      local d = json.decode(open.body)
      T.same({ d.rbacSummary.roles, d.rbacSummary.groups, d.rbacSummary.permissions, d.loggedIn }, { 0, 0, 0, false })
      T.same(ask("GET /api/schema", { guard = function() return true end }).status, 200)
      T.same(ask("GET /api/schema", { guard = function() return false end }).status, 403)
      -- An ability is one of an account's
      T.same(ask("GET /api/schema", { ability = "admin" }).status, 503)
      local own = { authenticate = function(name) return name == "maya@x.example" end }
      T.same({ ask("GET /api/schema", own).status, ask("POST /api/login", own).status, ask("GET /api/schema", own).status }, { 401, 200, 200 })
      Session.invalidate()
      S.with_env({ LYN_ADMIN_PASSWORD = "right one", LYN_ADMIN_EMAIL = "maya@x.example" }, function()
        local env = {}
        T.same({ ask("GET /api/schema", env).status, ask("POST /api/login", env).status, ask("GET /api/schema", env).status }, { 401, 200, 200 })
      end)
    end)
  end)
end)

-- fn(ann, bob, connection) with members whose number and whose "id" are each other's
local function with_members(columns, fn)
  Lyn.reset_all()
  Db.connect("sqlite::memory:")
  Auth.configure({ table = "members", id_column = "member_no" })
  Db.execute("CREATE TABLE members (" .. columns .. ")")
  local both = columns:find(" id ", 1, true) ~= nil
  Db.table("members"):insert({ member_no = 1, id = both and "2" or nil, name = "Ann", email = "ann@x.example" })
  Db.table("members"):insert({ member_no = 2, id = both and "1" or nil, name = "Bob", email = "bob@x.example" })
  local rows = Db.table("members"):order_by("member_no", "asc"):get()
  local ok, err = pcall(fn, rows[1], rows[2])
  Auth.configure({ table = "users", id_column = "id" })
  Lyn.reset_all()
  if not ok then error(err, 0) end
end

T.test("another id column: roles, groups and jobs belong to the account they were given to", function()
  for _, columns in ipairs({ "member_no INTEGER PRIMARY KEY, id TEXT, name TEXT, email TEXT", "member_no INTEGER PRIMARY KEY, name TEXT, email TEXT" }) do
    with_members(columns, function(ann, bob)
      local role = Permissions.save_role({ name = "Staff", permissions = { "staff.delete" } })
      Permissions.assign_role_to_user(2, role)
      T.same({ Permissions.allowed("staff.delete", ann), Permissions.allowed("staff.delete", bob) }, { false, true }, columns)
      T.same({ #Permissions.inspect_user(ann).direct_roles, #Permissions.inspect_user(bob).direct_roles }, { 0, 1 })
      T.same({ #Permissions.inspect_user(1).effective_permissions, #Permissions.inspect_user(2).effective_permissions }, { 0, 1 })
      Auth.login(bob)
      T.same(Permissions.allowed("staff.delete"), true)
      local job = Queue.progress(Queue.dispatch("mail", {}))
      T.same({ Queue.can_view_job(job, ann), Queue.can_view_job(job, bob), Queue.can_view_job(job, nil) }, { false, true, false })
      Auth.logout()
      local group = Permissions.save_group({ name = "Office", role_ids = { role } })
      Permissions.add_user_to_group(1, group)
      T.same(Permissions.allowed("staff.delete", ann), true)
      -- An account without a number has no roles: not those of whoever has its "id" for a number
      T.same(Permissions.allowed("staff.delete", { id = 2, name = "Nobody" }), false)
      T.same(SignIn.summary(ann).id, 1)
      T.same(SignIn.summary({ id = "x" }).id, "x", "an authenticator's own user")
    end)
  end
end)

T.test("another id column: Access Control says of whom a role is, and the console knows who is signed in", function()
  S.with_app({}, function(t)
    Db.connect("sqlite::memory:")
    Auth.configure({ table = "members", id_column = "member_no", pbkdf2_iterations = 1000 })
    Db.execute("CREATE TABLE members (member_no INTEGER PRIMARY KEY, id TEXT, name TEXT, email TEXT, role TEXT, password_hash TEXT)")
    local hash = Auth.hash("right one")
    Db.table("members"):insert({ member_no = 1, id = "2", name = "Ann", email = "ann@x.example", role = "admin", password_hash = hash })
    Db.table("members"):insert({ member_no = 2, id = "1", name = "Bob", email = "bob@x.example", role = "", password_hash = hash })
    local ok, err = pcall(function()
      S.admin(t, "login", { email = "ann@x.example", password = "right one" }):assert_ok()
      T.same(S.admin(t, "schema"):assert_ok():json().user.id, 1)
      local role = S.admin(t, "rbac/roles", { name = "Staff", permissions = { "staff.delete" } }):assert_ok()
      role = S.admin(t, "rbac"):json().roles[1].id
      S.admin(t, "rbac/groups", { name = "Office", roleIds = { role }, memberIds = { "2" } }):assert_ok()
      T.same(S.admin(t, "rbac/inspect?userId=2&check=staff.delete"):assert_ok():json().check.allowed, true)
      T.same(S.admin(t, "rbac/inspect?userId=1&check=staff.delete"):assert_ok():json().check.allowed, false)
    end)
    Auth.configure({ table = "users", id_column = "id" })
    if not ok then error(err, 0) end
  end)
end)
