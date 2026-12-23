-- Lyn Studio with several databases: which there are, and that each action with `connection` works on that one and on no
-- other (lyn-php's docs/studio-api.md, "Connections").
local T = require("harness")
local S = require("support")
local Lyn = require("lyn")
local Migrator = require("lyn.db.migrator")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local Db, Queue, Schema = Lyn.Db, Lyn.Queue, Lyn.Schema

-- What a migration makes when it names no connection
local FILES = {
  ["lyn.json"] = '{ "name": "Two", "migrations": "db/changes" }',
  ["ui/pages/index.lynl"] = "function HomePage()\n  return <p>home</p>\nend\n",
  ["db/changes/001_visits.lua"] = [[
local Schema, Db, Queue = require("lyn.db.schema"), require("lyn.db.db"), require("lyn.queue.queue")
return {
  up = function()
    Schema.create("visits", function(t) t:id() t:string("page") end)
    Db.table("visits"):insert({ page = "/" })
    Queue.ensure_tables()
    assert(Db.transaction_level() == 1, "in the transaction of this migration")
  end,
  down = function() Schema.drop_if_exists("visits") end,
}
]],
  ["db/changes/002_more.sql"] = "CREATE TABLE more (id INTEGER PRIMARY KEY);\n-- down\nDROP TABLE more;\n",
}

-- fn(t, dir, schema(name) = everything a connection's database has) with "default" and "reports", files in the folder
local function with_two(fn, files)
  S.with_app(files or FILES, function(t, _, dir)
    Db.connect("sqlite:" .. dir .. "/main.sqlite")
    Db.connect("sqlite:" .. dir .. "/reports.sqlite", { name = "reports" })
    Db.execute("CREATE TABLE orders (id INTEGER PRIMARY KEY, note TEXT)")
    Db.execute("INSERT INTO orders (note) VALUES ('main')")
    Db.execute("CREATE TABLE orders (id INTEGER PRIMARY KEY, total INTEGER, code TEXT UNIQUE)", nil, "reports")
    Db.execute("INSERT INTO orders (total, code) VALUES (1, 'a'), (9007199254740993, 'b')", nil, "reports")
    local function schema(name)
      local out = {}
      for _, row in ipairs(Db.select("SELECT name, sql FROM sqlite_master ORDER BY name", nil, name)) do out[#out + 1] = row.name .. ": " .. tostring(row.sql) end
      return table.concat(out, "\n") .. Db.select_one("PRAGMA journal_mode", nil, name).journal_mode
    end
    fn(t, dir, schema)
  end)
end

T.test("db/connections: names and drivers, the default first, none of them opened", function()
  with_two(function(t, dir)
    Db.register("sqlite:" .. dir .. "/archive.sqlite", { name = "archive" })
    local d = S.studio(t, "db/connections"):assert_ok():json()
    T.same(d, { default = "default", connections = { { name = "default", driver = "sqlite" }, { name = "archive", driver = "sqlite" }, { name = "reports", driver = "sqlite" } } })
    T.ok(not json.encode(d):find(dir, 1, true))
    T.same({ Db.is_connected("archive"), fs.exists(dir .. "/archive.sqlite") }, { false, false })
  end)
  S.with_app(FILES, function(t)
    T.same(S.studio(t, "db/connections"):assert_ok():json(), { default = json.null, connections = {} })
    T.same(S.studio(t, "db/tables?connection=default"):assert_ok():json(), { connected = false, tables = {} })
    Db.connect("sqlite::memory:", { name = "only" })
    T.same(S.studio(t, "db/connections"):json(), { default = json.null, connections = { { name = "only", driver = "sqlite" } } })
    T.same(S.studio(t, "db/tables?connection=only"):json().connected, true)
    T.same(S.studio(t, "db/tables"):json().connected, false)
  end)
end)

T.test("a connection that isn't one of the app's is refused by every action, before anything else is looked at", function()
  with_two(function(t)
    local ACTIONS = { "db/tables", "db/rows", "db/query", "migrations", "migrations/run", "migrations/rollback" }
    for _, action in ipairs(ACTIONS) do
      local posts = action == "db/query" or action:find("/r[uo]", 11) ~= nil
      local function ask(name)
        if posts then return S.studio(t, action, json.object({ connection = name })) end
        return S.studio(t, action .. "?connection=" .. str.raw_url_encode(name))
      end
      for _, name in ipairs({ "nope", "Reports", " reports", "reports ", "default ", "sqlite::memory:", "../x", "reports\0" }) do
        local answer = ask(name)
        T.same(answer.status, 404, action .. " " .. name)
        T.contains(answer:json().error, "No connection is called")
      end
      if posts then
        for _, wrong in ipairs({ json.array({ "reports" }), json.object({ a = 1 }), true, 5 }) do
          T.same(S.studio(t, action, json.object({ connection = wrong })).status, 422, action)
        end
      else
        local list = S.studio(t, action .. "?connection[]=reports")
        T.same(list.status, 422, action)
      end
      T.same(#ask(("n"):rep(5000)):json().error < 200, true)
    end
    -- None given is the default
    for _, q in ipairs({ "", "?connection=", "?connection=default" }) do T.same(S.studio(t, "db/tables" .. q):json().tables[1].columns[2].name, "note") end
    T.same(S.studio(t, "db/query", json.object({ sql = "SELECT note FROM orders", connection = json.null })):json().rows[1].note, "main")
  end)
end)

T.test("db: another connection's tables, rows and queries; nothing is counted or written there by looking", function()
  with_two(function(t, _, schema)
    local before = { schema("default"), schema("reports") }
    local d = S.studio(t, "db/tables?connection=reports"):assert_ok():json()
    T.same({ d.connected, d.driver, #d.tables, d.tables[1].name, d.tables[1].rows }, { true, "sqlite", 1, "orders", json.null })
    T.same({ d.tables[1].columns[1].pk, d.tables[1].columns[2].pk, d.tables[1].columns[3].pk }, { true, false, false })
    T.same(S.studio(t, "db/tables"):json().tables[1].rows, 1)
    local rows = S.studio(t, "db/rows?table=orders&connection=reports"):assert_ok():json()
    T.same({ rows.total, rows.items[2].total, #rows.columns }, { 2, "9007199254740993", 3 })
    T.same(S.studio(t, "db/rows?table=visits&connection=reports").status, 404)

    local function query(sql, more)
      local body = { sql = sql, connection = "reports" }
      for k, v in pairs(more or {}) do body[k] = v end
      return S.studio(t, "db/query", body)
    end
    T.same(query("SELECT COUNT(*) AS n FROM orders"):assert_ok():json().rows[1].n, 2)
    for _, sql in ipairs({ "DELETE FROM orders", "UPDATE orders SET total = 0", "WITH x AS (SELECT 1) DELETE FROM orders", "PRAGMA journal_mode = DELETE" }) do
      T.same(query(sql).status, 403, sql)
      T.same(query(sql, { allowWrite = 1 }).status, 403, sql)
    end
    T.same(query("INSERT INTO orders (total) VALUES (3)", { allowWrite = true }):assert_ok():json().affected, 1)
    T.same({ tonumber(Db.select_one("SELECT COUNT(*) AS n FROM orders").n), tonumber(Db.select_one("SELECT COUNT(*) AS n FROM orders", nil, "reports").n) }, { 1, 3 })
    -- The connection is left as it was: it takes writes, and nothing is open
    Db.execute("DELETE FROM orders WHERE total = 3", nil, "reports")
    T.same(next(Db.open_transactions()), nil)

    for _, uri in ipairs({ "overview", "routes", "graph", "db/connections", "db/tables", "db/tables?connection=reports", "db/rows?table=orders",
      "migrations", "migrations?connection=reports", "queue", "cache", "live", "schedules", "mail", "diagnostics", "services", "middlewares", "impersonation" }) do
      T.ok(S.studio(t, uri).status == 200 or S.studio(t, uri).status == 404, uri)
    end
    T.same({ schema("default"), schema("reports") }, before, "no look at Studio makes anything in a database")
  end)
end)

T.test("a read is refused to write by the database too, and leaves the connection as it was", function()
  local SqlGuard = require("lyn.dev.sql_guard")
  S.with_app({}, function()
    Db.connect("sqlite::memory:")
    Db.statement("CREATE TABLE notes (n INTEGER)")
    -- (as if SqlGuard.problem() had missed it)
    T.contains(T.err(function() SqlGuard.read("INSERT INTO notes VALUES (1) RETURNING n", 10, 5) end), "readonly")
    T.same(Db.select_one("SELECT COUNT(*) AS n FROM notes").n, 0)
    Db.statement("INSERT INTO notes VALUES (2)")
    Db.statement("PRAGMA query_only = ON")
    T.same(SqlGuard.read("SELECT n FROM notes", 10, 5).rows, { { n = 2 } })
    T.err(function() Db.statement("INSERT INTO notes VALUES (3)") end, "readonly")
    Db.statement("PRAGMA query_only = OFF")
  end)
end)

T.test("migrations on another connection never touch the default one", function()
  with_two(function(t, dir, schema)
    local main = schema("default")
    local d = S.studio(t, "migrations?connection=reports"):assert_ok():json()
    T.same({ d.connected, d.runnable, #d.migrations, d.migrations[1].status }, { true, true, 2, "pending" })
    d = S.studio(t, "migrations/run", { connection = "reports" }):assert_ok():json()
    T.same({ d.applied, d.migrations[2].status }, { { "001_visits.lua", "002_more.sql" }, "ran" })
    T.same(schema("default"), main)
    for _, name in ipairs({ "visits", "more", "jobs", "_lyn_migrations" }) do
      T.same(Schema.has_table(name, "reports") or name == "jobs", true, name)
    end
    T.same(tonumber(Db.select_one("SELECT COUNT(*) AS n FROM visits", nil, "reports").n), 1)
    T.same(S.studio(t, "migrations"):json().migrations[1].status, "pending", "there they are still to run")

    -- The queue's tables were made there: the default database gets its own all the same
    local queue_tables = {}
    for _, name in ipairs(Schema.tables("reports")) do
      if name:find("job", 1, true) then queue_tables[#queue_tables + 1] = name end
    end
    T.ok(#queue_tables > 0)
    S.studio(t, "migrations/run", json.object({})):assert_ok()
    for _, name in ipairs(queue_tables) do T.ok(Schema.has_table(name), name .. " in the default database") end
    Queue.dispatch("later", {})
    T.same(Queue.stats().pending, 1)

    main = schema("default")
    d = S.studio(t, "migrations/rollback", { connection = "reports" }):assert_ok():json()
    T.same(d.rolledBack, { "002_more.sql", "001_visits.lua" })
    T.same({ schema("default"), Schema.has_table("visits", "reports"), Schema.has_table("visits") }, { main, false, true })

    -- One that fails is undone there, and the default connection is itself again
    fs.write_file(dir .. "/db/changes/000_bad.lua", "return { up = function() require('lyn.db.schema').create('half', function(t) t:id() end) error('no: app:S3cr/et@1@db') end }")
    local bad = S.studio(t, "migrations/run", { connection = "reports" })
    T.same(bad.status, 500)
    T.contains(bad:json().error, "@db")
    T.ok(not bad.body:find("S3cr", 1, true), bad.body)
    T.same({ Schema.has_table("half", "reports"), Schema.has_table("half"), Db.select_one("SELECT note FROM orders").note }, { false, false, "main" })
  end)
end)

T.test("the default connection's stand-in: a name for a while, given back in every case", function()
  with_two(function()
    local function total() return Db.select_one("SELECT COUNT(*) AS n FROM orders").n end
    T.same({ total(), Db.stand_in("reports", total), total() }, { 1, 2, 1 })
    T.contains(T.err(function() Db.stand_in("reports", function() error("inside") end) end), "inside")
    T.same(total(), 1)
    -- What is remembered of the default connection's tables isn't true of its stand-in
    Queue.ensure_tables()
    T.same({ Schema.has_table("_lyn_jobs"), Schema.has_table("_lyn_jobs", "reports") }, { true, false })
    Db.stand_in("reports", function() Queue.ensure_tables() end)
    T.same(Schema.has_table("_lyn_jobs", "reports"), true)
    -- A transaction there is one of that connection
    Db.stand_in("reports", function() Db.transaction(function() T.same({ Db.transaction_level(), Db.transaction_level("reports") }, { 1, 1 }) end) end)
    -- Looking at what ran makes no table; running does
    T.same(#Migrator.new("nowhere", "reports"):status(), 0)
    T.same(Schema.has_table("_lyn_migrations", "reports"), false)
  end)
end)

T.test("a database that can't be opened says so, without its address", function()
  S.with_app(FILES, function(t, _, dir)
    fs.write_file(dir .. "/plain", "a file")
    Db.register("sqlite:" .. dir .. "/plain", { name = "broken" })
    T.same(#S.studio(t, "db/connections"):json().connections, 1)
    T.same(Db.is_connected("broken"), false, "listing opens none")
    for _, uri in ipairs({ "db/tables?connection=broken", "db/rows?table=x&connection=broken", "migrations?connection=broken" }) do
      local answer = S.studio(t, uri)
      T.same(answer.status, 500, uri)
      T.contains(answer:json().error, "not a database")
    end
  end)
end)
