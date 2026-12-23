-- Commands of `lynlua` that no other suite runs: what they print and what they return.
local T = require("harness")
local S = require("support")
local Lyn = require("lyn")
local Cli = require("lyn.cli.application")
local Sockets = require("sockets")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

-- fn(run, folder): run(...) = the exit code and what was printed, as `lynlua ...` in the folder
local function commands(files, fn)
  S.with_project(files, function(dir)
    fn(function(...)
      local lines = {}
      local function say(s) lines[#lines + 1] = tostring(s) end
      Lyn.reset_all()
      local code = Cli.new({ cwd = dir, out = say, err = say }):run({ ... })
      return code, table.concat(lines, "\n")
    end, dir)
  end)
end

local PAGE = "function HomePage()\n  return <h1>Home</h1>\nend\n"

T.test("ui:install takes a bundle from a file or as text, and leaves a changed component alone", function()
  local badge = "function Badge(props)\n  return <b>{props.text}</b>\nend\n"
  commands({ ["ui/components/Badge.lynl"] = badge }, function(run, dir)
    local code, bundle = run("ui:export", "ui/components/Badge.lynl", "--version=1.2.0")
    T.eq(code, 0, bundle)
    fs.write_file(dir .. "/badge.json", bundle)
    fs.rm_rf(dir .. "/ui/components/Badge.lynl")
    local installed, said = run("ui:install", dir .. "/badge.json")
    T.eq(installed, 0, said)
    T.contains(said, "Badge.lynl")
    T.eq(fs.read_file(dir .. "/ui/components/Badge.lynl"), badge)
    fs.write_file(dir .. "/ui/components/Badge.lynl", "-- mine\n" .. badge)
    T.eq((run("ui:install", bundle)), 1)
    T.contains(fs.read_file(dir .. "/ui/components/Badge.lynl"), "-- mine")
    T.eq((run("ui:install", bundle, "--force")), 0)
    T.eq(fs.read_file(dir .. "/ui/components/Badge.lynl"), badge)
    code, said = run("ui:install")
    T.eq(code, 1)
    T.contains(said, "Usage: lynlua ui:install")
  end)
end)

T.test("queue:retry, schedule:list, schedule:run and split:plan say what they did", function()
  commands({ ["app/boot.lua"] = [[
return function(project)
  Db.connect("sqlite:" .. project.root .. "/app.sqlite")
  Queue.register("boom", function() error("no luck") end)
  if require("lyn.util.fs").is_file(project.root .. "/jobs") then
    Queue.dispatch("boom", { n = 1 }, { max_attempts = 1 })
    Schedule.call("report", function() end):describe("Sends the report")
    Schedule.call("bad", function() error("broke") end)
  end
end
]], ["ui/api/a.lynl"] = "-- @service('billing')\nfunction charge(n)\n  return n\nend\n" }, function(run, dir)
    local code, said = run("schedule:work")
    T.eq(code, 1)
    T.contains(said, "No scheduled tasks")
    code, said = run("queue:retry", "7")
    T.eq(code, 0)
    T.contains(said, "Failed job not found")
    fs.write_file(dir .. "/jobs", "")
    T.contains(select(2, run("queue:work")), "Processed 1 job(s)")
    T.contains(select(2, run("queue:retry", "1")), "Re-queued as job #")
    T.contains(select(2, run("schedule:list")), "report")
    code, said = run("schedule:run")
    T.eq(code, 1)
    T.contains(said, "Scheduled task 'bad' failed")
    T.contains(said, "Ran 1 scheduled task(s), 1 failed")
    T.contains(select(2, run("split:plan")), "billing: ui.api.a.charge")
  end)
end)

T.test("a scheduled task that still runs is skipped, and the command says so", function()
  commands({ ["app/boot.lua"] = "return function() Schedule.call('slow', function() end):without_overlapping() end\n" }, function(_, dir)
    local lines = {}
    local cli = Cli.new({ cwd = dir, out = function(s) lines[#lines + 1] = s end, err = error })
    T.eq(cli:_report_schedule({ { name = "slow", status = "skipped_overlap" }, { name = "other", status = "ok" } }), true)
    T.contains(table.concat(lines, "\n"), "Skipped 'slow': its last run hasn't finished")
    T.contains(table.concat(lines, "\n"), "Ran 1 scheduled task(s), 1 skipped")
  end)
end)

T.test("test without tests, serve --freeze with a broken file, and serve --split without services", function()
  commands({ ["ui/pages/index.lynl"] = PAGE }, function(run, dir)
    local code, said = run("test")
    fs.unsetenv("APP_ENV")
    fs.unsetenv("LYN_ENV")
    T.eq(code, 1)
    T.contains(said, "No tests: write one in tests/test_*.lua")
    fs.write_file(dir .. "/ui/pages/broken.lynl", "function BrokenPage()\n  return <p>\nend\n")
    code, said = run("serve", "--freeze", "--port=0")
    T.eq(code, 1)
    T.contains(said, "ui/pages/broken.lynl")
    fs.rm_rf(dir .. "/ui/pages/broken.lynl")
    local port = Sockets.free_port()
    local server = Sockets.lynlua(dir, { "serve", "--split", "--port=" .. port }, { port = port })
    local ok, err = pcall(function()
      T.contains(server.output(), "none: no function has -- @service('name'), so everything runs in this process")
      T.contains(Sockets.exchange("127.0.0.1", port, "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"), "<h1>Home</h1>")
    end)
    server.stop()
    if not ok then error(err, 0) end
  end)
end)

T.test("lsp answers on its standard input until that ends", function()
  commands({}, function(_, dir)
    local function message(t)
      t.jsonrpc = "2.0"
      local body = json.encode(t)
      return "Content-Length: " .. #body .. "\r\n\r\n" .. body
    end
    fs.write_file(dir .. "/in", message({ id = 1, method = "initialize", params = { rootUri = "file://" .. dir } })
      .. message({ id = 2, method = "shutdown" }) .. message({ method = "exit" }))
    local luajit = require("lyn.util.process").luajit()
    local p = io.popen(("cd '%s' && '%s' '%s/bin/lynlua' lsp < in 2>&1"):format(dir, luajit, fs.realpath(T.root)))
    local said = p:read("*a")
    p:close()
    T.contains(said, '"capabilities"')
    T.contains(said, '"id":2')
  end)
end)

T.test("a command works on the folder it is given, or says what is wrong with its arguments", function()
  local app = { ["lyn.json"] = '{"name":"Shop","database":"database/shop.sqlite"}', ["ui/pages/index.lynl"] = PAGE,
    ["app/boot.lua"] = "return function() Schedule.call('nightly report', function() end) Queue.register('boom', function() error('no') end) end\n",
    ["database/migrations/20260101_000000_things.sql"] = "CREATE TABLE things (id INTEGER PRIMARY KEY);\n",
    ["tests/test_home.lua"] = "test('home', function(t) t:get('/'):assert_ok():assert_see('Home') end)\n" }
  local files = { ["elsewhere/x"] = "" }
  for name, text in pairs(app) do files["shop/" .. name] = text end
  S.with_project(files, function(dir)
    local function run(...)
      local lines = {}
      local function say(s) lines[#lines + 1] = tostring(s) end
      Lyn.reset_all()
      local code = Cli.new({ cwd = dir .. "/elsewhere", out = say, err = say }):run({ ... })
      return code, table.concat(lines, "\n")
    end
    for _, case in ipairs({
      { "schedule:list", "nightly report" }, { "migrate:status", "[pending] 20260101" }, { "migrate", "Migrated 1 file(s)" },
      { "migrate:rollback", "Rolled back 1 file(s)" }, { "queue:status", "pending" }, { "queue:work", "Processed 0" }, { "queue:failed", "" },
      { "ui:list", "DataTable" }, { "check", "OK" },
    }) do
      for _, folder in ipairs({ "../shop", dir .. "/shop", "--dir=../shop" }) do
        if not (case[1]:find("^migrate") and folder ~= "../shop") then
          local code, said = run(case[1], folder)
          T.eq(code, 0, case[1] .. ": " .. said)
          T.contains(said, case[2])
        end
      end
    end
    local code, said = run("test", dir .. "/shop")
    T.eq(code, 0, said)
    T.contains(said, "ok    home")
    for _, case in ipairs({
      { "takes one argument", "schedule:run", "../shop", "../shop" },
      { "given twice", "schedule:run", "../shop", "--dir=../shop" },
      { "No such folder: ../none", "migrate", "../none" },
      { "No such folder: ../none", "make", "Card", "--dir=../none" },
      { "--dir needs a folder", "check", "--dir" },
      { "not a path: '../shop' (the app's folder is --dir=../shop)", "make:model", "../shop" },
      { "not a path", "make:crud", "." },
      { "not a path", "make:migration", "../shop" },
      { "the app's folder is --dir=../shop", "make:model", "Order", "../shop" },
      { "takes no argument: '../shop'", "queue:retry", "--all", "../shop" },
      { "Usage: lynlua queue:retry", "queue:retry", "../shop" },
    }) do
      code, said = run(unpack(case, 2))
      T.eq(code, 1, case[2] .. ": " .. said)
      T.contains(said, case[1])
    end
    T.same(fs.list_dir(dir .. "/elsewhere"), { "x" }, "nothing was made in the current folder")
  end)
end)

T.test("an app that doesn't start is one line that names the place in app/boot.lua", function()
  local files = { ["lyn.json"] = '{"name":"Shop"}', ["broken.sqlite"] = ("not a database "):rep(50),
    ["app/boot.lua"] = "return function(project)\n  Db.connect('sqlite:' .. project.root .. '/broken.sqlite', { wal = true })\n  Db.select('SELECT 1 FROM sqlite_master')\nend\n" }
  commands(files, function(run, dir)
    for _, cmd in ipairs({ "serve", "migrate", "schedule:list", "queue:status", "make:crud" }) do
      local code, said = run(cmd, cmd == "make:crud" and "Order" or nil)
      T.eq(code, 1, cmd)
      T.contains(said, "The app doesn't start: app/boot.lua:")
      T.contains(said, "file is not a database")
      T.eq(said:find("traceback", 1, true), nil)
      T.eq(said:find("lua/lyn/", 1, true), nil)
      T.eq(select(2, said:gsub("\n", "")), 0, said)
    end
    fs.write_file(dir .. "/app/boot.lua", "return function()\n  error({ message = 'no key for the mail service' })\nend\n")
    T.contains(select(2, run("migrate")), "The app doesn't start: app/boot.lua:2: no key for the mail service")
    fs.write_file(dir .. "/app/boot.lua", "return function()\n  local x = nil + 1\nend\n")
    T.contains(select(2, run("serve")), "The app doesn't start: app/boot.lua:2: attempt to perform arithmetic")
  end)
end)

T.test("a migration that fails names its file, and what ran before it stays", function()
  commands({ ["lyn.json"] = '{"name":"Shop","database":"app.sqlite"}',
    ["database/migrations/1_a.sql"] = "CREATE TABLE a (id INTEGER);\n-- down\nDROP TABLE nothing;\n",
    ["database/migrations/2_b.lua"] = "return { up = function() error('no such customer') end }\n" }, function(run, dir)
    local code, said = run("migrate")
    T.eq(code, 1)
    T.contains(said, "2_b.lua: ")
    T.contains(said, "no such customer")
    T.contains(select(2, run("migrate:status")), "[ran] 1_a.sql")
    code, said = run("migrate:rollback")
    T.eq(code, 1)
    T.contains(said, "1_a.sql: ")
    T.contains(said, "nothing")
    local Migrator = require("lyn.db.migrator")
    for text, why in pairs({ ["return {}"] = "2_b.lua: Lua migration must return", ["return {"] = "2_b.lua: Migration syntax error" }) do
      fs.write_file(dir .. "/database/migrations/2_b.lua", text)
      T.contains(select(2, run("migrate")), why)
    end
    -- An error with a status of its own stays one
    fs.write_file(dir .. "/database/migrations/2_b.lua", "return { up = function() error({ status = 409, message = 'taken' }) end }")
    local ok, err = pcall(Migrator.migrate, dir .. "/database/migrations")
    T.eq(ok, false)
    T.eq(err.status, 409)
    T.eq(err.message, "2_b.lua: taken")
  end)
end)
