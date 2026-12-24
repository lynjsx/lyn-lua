-- A request asks for nothing that its answer doesn't need: no query, no connection, no look at the disk.
local T = require("harness")
local S = require("support")
local AppTester = require("lyn.testing.app_tester")
local Lyn = require("lyn")
local fs = require("lyn.util.fs")
local Db, Permissions = Lyn.Db, require("lyn.permissions")

local FILES = {
  ["lyn.json"] = '{ "name": "Quiet", "database": "database/app.sqlite" }',
  ["database/.keep"] = "",
  ["public/s.css"] = "p{}",
  ["ui/pages/plain.lynl"] = "function Plain()\n  return <p>Plain</p>\nend\n",
  ["ui/pages/counter.lynl"] = "function add_up(a, b)\n  return a + b\nend\n\nfunction Counter()\n  local n = state(0)\n"
    .. "  return <button onClick={function() n = add_up(n, 1) end}>{n}</button>\nend\n",
  ["ui/pages/asks.lynl"] = "function Asks()\n  local n = state(0)\n"
    .. "  return <button onClick={function() n = n + 1 end}>{n > 0 and is_allowed('tasks.edit') and 'may' or 'may not'}</button>\nend\n",
  ["ui/pages/on_server.lynl"] = "-- @route('/on-server')\nfunction OnServer()\n  return <p>{is_allowed('tasks.edit') and 'may' or 'may not'}</p>\nend\n",
  ["ui/pages/rows.lynl"] = "function Rows()\n  return <p>{db('users'):count()} users</p>\nend\n",
  ["ui/api.lynl"] = "-- @route('GET', '/api/ping')\nfunction ping()\n  return { pong = true }\nend\n\n"
    .. "-- @route('POST', '/note')\nfunction note()\n  return { ok = 1 }\nend\n",
}
local LOOKS = { "stat", "lstat", "exists", "is_file", "is_dir", "is_symlink", "realpath", "read_file", "list_dir" }

-- The answer to a request, and how many statements it ran and how often it looked at the disk
local function ask(t, path)
  local looks, real = 0, {}
  for _, name in ipairs(LOOKS) do
    real[name] = fs[name]
    fs[name] = function(...)
      looks = looks + 1
      return real[name](...)
    end
  end
  Db.enable_query_log(true)
  Db.flush_query_log()
  local ok, res = pcall(function()
    if path == "add_up" then return t:rpc("ui.pages.counter.add_up", { 1, 2 }) end
    return t:get(path)
  end)
  local queries = #Db.query_log()
  Db.enable_query_log(false)
  for name, fn in pairs(real) do fs[name] = fn end
  if not ok then error(res, 0) end
  return res:assert_ok().body, queries, looks
end

local function frozen(fn)
  S.with_project(FILES, function(dir, project)
    local app = Lyn.App.new(project)
    T.same(project:freeze(), {})
    fn(AppTester.new(app), dir, project)
  end)
end

T.test("a page, an endpoint and a server function that use no database, session or file ask for none", function()
  frozen(function(t)
    local paths = { "/plain", "/counter", "/api/ping", "add_up" }
    for _, path in ipairs(paths) do ask(t, path) end
    T.eq(Db.is_connected(), false, "the database isn't opened")
    Db.statement("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT)")
    Db.table("users"):insert({ email = "ann@x.example" })
    Permissions.ensure_tables()
    for _, signed_in in ipairs({ false, true }) do
      if signed_in then t:acting_as(Db.table("users"):first()) end
      for _, path in ipairs(paths) do
        local body, queries, looks = ask(t, path)
        T.same({ queries, looks }, { 0, 0 }, path .. (signed_in and ", signed in" or ""))
        T.eq(body:find('<meta name="lyn-permissions"', 1, true), nil, path)
      end
    end
  end)
end)

T.test("only a page whose browser code asks for a permission has the list of them", function()
  frozen(function(t)
    Db.statement("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT)")
    Db.table("users"):insert({ id = 7, email = "ann@x.example" })
    T.eq(ask(t, "/asks"):find('<meta name="lyn-permissions"', 1, true), nil, "no roles, no list")
    local role = Permissions.save_role({ name = "Editor", permissions = { "tasks.edit" } })
    Permissions.assign_role_to_user(7, type(role) == "table" and role.id or role)
    T.contains(ask(t, "/asks"), '<meta name="lyn-permissions" content="[]">')
    t:acting_as(Db.table("users"):first())
    T.contains(ask(t, "/asks"), "[&quot;tasks.edit&quot;]")
    local body = ask(t, "/on-server")
    T.contains(body, "<p>may</p>")
    T.eq(body:find('<meta name="lyn-permissions"', 1, true), nil)
  end)
end)

T.test("public/ is asked once for the address of a page, and at every request while the files may change", function()
  frozen(function(t, dir)
    T.ok(select(3, ask(t, "/plain")) > 0)
    T.eq(select(3, ask(t, "/plain")), 0)
    T.eq(ask(t, "/s.css"), "p{}")
    -- A file at the address of an endpoint for another method is still served
    t:post("/note", {}):assert_ok()
    fs.write_file(dir .. "/public/note", "a file")
    T.eq(ask(t, "/note"), "a file")
  end)
  S.with_project(FILES, function(dir, project)
    local t = AppTester.new(Lyn.App.new(project))
    ask(t, "/counter")
    fs.write_file(dir .. "/public/counter", "a new file")
    T.eq(ask(t, "/counter"), "a new file")
  end)
end)

T.test("a database file that was replaced is noticed at the first query, and by what remembers its tables", function()
  frozen(function(t, dir)
    local file = dir .. "/database/app.sqlite"
    local function another(users)
      Db.connect("sqlite:" .. file .. ".new", { name = "other" })
      Db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY)", nil, "other")
      for _ = 1, users do Db.execute("INSERT INTO users DEFAULT VALUES", nil, "other") end
      Db.disconnect("other")
      -- (the log of the file that was there goes too: SQLite would take it for the new file's)
      for _, ending in ipairs({ "-wal", "-shm" }) do fs.remove(file .. ending) end
      os.rename(file .. ".new", file)
    end
    another(1)
    T.contains(ask(t, "/rows"), "1 users")
    Lyn.Queue.ensure_tables()
    require("lyn.live.live").ensure_table()
    Permissions.save_role({ name = "Editor", permissions = { "tasks.edit" } })
    ask(t, "/counter")
    another(2)
    T.eq(select(3, ask(t, "/counter")), 0, "a page without a query doesn't look")
    T.contains(ask(t, "/rows"), "2 users")
    for _, make in ipairs({ Lyn.Queue.ensure_tables, require("lyn.live.live").ensure_table, Permissions.ensure_tables }) do
      make()
      another(3)
      Db.look_for_replaced_files()
      make()
      T.eq(#Db.select("SELECT name FROM sqlite_master WHERE name LIKE '%lyn_%' AND type = 'table'") > 0, true)
    end
    another(4)
    T.eq(ask(t, "/asks"):find('<meta name="lyn-permissions"', 1, true), nil, "the new file has no roles")
    -- Not within a transaction, also one that began behind the framework's back
    local raw = Db.connection()
    Db.look_for_replaced_files()
    raw:exec("BEGIN")
    another(5)
    T.eq(Db.table("users"):count(), 4)
    raw:exec("ROLLBACK")
    T.contains(ask(t, "/rows"), "5 users")
  end)
end)
