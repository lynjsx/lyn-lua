-- Transactions that meet a lock: tried again, and given up with nothing half done. And how connections are named.
local T = require("harness")
local S = require("support")
local Lyn = require("lyn")
local fs = require("lyn.util.fs")
local Db = Lyn.Db

-- A database whose exec() fails with these errors: { [sql] = { error of the first try, of the second, ... } }
local function failing(errors)
  local said = {}
  local connection = {
    driver = "sqlite", query = function() return {} end,
    exec = function(_, sql)
      said[#said + 1] = sql
      local list = errors[sql]
      local err = list and table.remove(list, 1)
      if err then error(err, 0) end
    end,
    close = function() end,
  }
  Lyn.reset_all()
  Db.connect(connection)
  return said
end

T.test("a transaction that finds the database locked is tried again, each step of it", function()
  local locked = "database is locked"
  local said = failing({ ["BEGIN IMMEDIATE"] = { locked } })
  T.eq(Db.transaction(function() return "done" end), "done")
  T.same(said, { "BEGIN IMMEDIATE", "BEGIN IMMEDIATE", "COMMIT" })

  said = failing({ COMMIT = { locked } })
  local runs, told = 0, 0
  T.eq(Db.transaction(function() runs = runs + 1 Db.after_commit(function() told = told + 1 end) return runs end), 2)
  T.same(said, { "BEGIN IMMEDIATE", "COMMIT", "ROLLBACK", "BEGIN IMMEDIATE", "COMMIT" })
  T.eq(told, 1, "what waits for the commit happens once")

  said = failing({})
  runs = 0
  T.eq(Db.transaction(function() runs = runs + 1 if runs == 1 then error("Deadlock found", 0) end return runs end), 2)
  T.same(said, { "BEGIN IMMEDIATE", "ROLLBACK", "BEGIN IMMEDIATE", "COMMIT" })
  Lyn.reset_all()
end)

T.test("a transaction gives up after its tries, and at once for any other error", function()
  local locked = "database is locked"
  local said = failing({ ["BEGIN IMMEDIATE"] = { locked, locked, locked, locked } })
  T.eq(T.err(function() Db.transaction(function() end, { attempts = 2 }) end), locked)
  T.eq(#said, 2)
  said = failing({ ["BEGIN IMMEDIATE"] = { "disk I/O error" } })
  T.eq(T.err(function() Db.transaction(function() end) end), "disk I/O error")
  T.eq(#said, 1)
  said = failing({ COMMIT = { "disk I/O error" } })
  local told = false
  T.eq(T.err(function() Db.transaction(function() Db.after_commit(function() told = true end) end) end), "disk I/O error")
  T.same(said, { "BEGIN IMMEDIATE", "COMMIT", "ROLLBACK" })
  T.eq(told, false, "nothing was committed")
  said = failing({})
  T.eq(T.err(function() Db.transaction(function() error("no", 0) end) end), "no")
  T.same(said, { "BEGIN IMMEDIATE", "ROLLBACK" })
  T.eq(Db.in_transaction(), false)
  Lyn.reset_all()
end)

T.test("after_commit runs at once outside a transaction, and waits for a COMMIT of one's own", function()
  S.with_project({}, function()
    Db.connect("sqlite::memory:")
    local told = 0
    local function tell() told = told + 1 end
    Db.after_commit(tell)
    T.eq(told, 1)
    Db.statement("BEGIN")
    Db.after_commit(tell)
    T.eq(told, 1)
    Db.statement("COMMIT")
    T.eq(told, 2)
  end)
end)

T.test("connections by name: a file, a path without sqlite:, and one that is forgotten", function()
  S.with_project({}, function(dir)
    Db.register("reports", { database = dir .. "/data/reports.sqlite" })
    T.eq(Db.has("reports"), true)
    T.eq(Db.is_connected("reports"), false)
    Db.statement("CREATE TABLE r (n INTEGER)", nil, "reports")
    T.ok(fs.is_file(dir .. "/data/reports.sqlite"))
    Db.connect(dir .. "/plain.sqlite", { name = "plain" })
    T.ok(fs.is_file(dir .. "/plain.sqlite"))
    local told = {}
    Db.on_change(function(name) told[#told + 1] = name end)
    Db.disconnect("reports")
    T.same(told, { "reports" })
    T.eq(Db.has("reports"), false)
    T.contains(T.err(function() Db.select("SELECT 1", nil, "reports") end), "'reports' is not configured")
    Db.disconnect("reports") -- (again: nothing happens)
    Db.disconnect()
    T.eq(Db.has("plain"), false)
  end)
end)
