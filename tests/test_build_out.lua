-- lynlua build --out: a folder that runs without the checkout, and without the app's secrets.
local T = require("harness")
local Outbound = require("lyn.http.outbound")
local Process = require("lyn.util.process")
local ChildProcess = require("lyn.util.child_process")
local NodeServer = require("node_server")
local fs = require("lyn.util.fs")

local LUAJIT = ChildProcess.which(arg and arg[-1] or "luajit")

local function lynlua(root, ...)
  return ChildProcess.run({ LUAJIT, root .. "/bin/lynlua", ... }, { timeout = 60 })
end

local function app(extra)
  local dir = fs.realpath(fs.mkdtemp("lyn-build"))
  local files = {
    ["lyn.json"] = '{ "bootstrap": "bootstrap.lua", "cache": ".lyn/cache" }',
    ["bootstrap.lua"] = 'return function(project)\n  Db.connect("sqlite:" .. project.root .. "/storage/app.sqlite")\nend\n',
    ["database/migrations/001_notes.lua"] = 'local Schema = require("lyn.db.schema")\nreturn { up = function() Schema.create("notes", function(t) t:id() end) end }\n',
    ["ui/pages/index.lynl"] = 'function HomePage()\n  return (<b>{db("notes"):count()} notes, {require("app.words").hello}</b>)\nend\n',
    ["app/words.lua"] = 'return { hello = "hello" }\n',
    ["public/style.css"] = "b{}", ["public/.well-known/x.txt"] = "wk",
    [".env"] = "APP_KEY=secret-of-the-developer", ["prod.env"] = "X=1", ["server.key"] = "k", ["old.sqlite-wal"] = "d",
    ["storage/app.sqlite"] = "", [".git/config"] = "g", ["tests/test_a.lua"] = "", ["ui/dev.log"] = "l",
  }
  for k, v in pairs(extra or {}) do files[k] = v end
  for rel, src in pairs(files) do
    if src then fs.write_file(fs.join(dir, rel), src) end
  end
  return dir
end

T.test("build --out leaves out secrets and local data, and says so", function()
  local dir = app()
  local res = lynlua(T.root, "build", dir, "--out=" .. dir .. "/dist")
  T.eq(res.code, 0, res.output)
  T.contains(res.output, ".env, old.sqlite-wal, prod.env, server.key, ui/dev.log")
  local out = dir .. "/dist"
  for _, rel in ipairs({ "start", "lynlua", "lyn/bin/lynlua", "lyn/lua/lyn/init.lua", "lyn/lua/lyn/storage/storage.lua", "lyn/runtime/dist/lyn.js", "app/lyn.json",
    "app/bootstrap.lua", "app/app/words.lua", "app/ui/pages/index.lynl", "app/public/.well-known/x.txt", "app/database/migrations/001_notes.lua" }) do
    T.ok(fs.is_file(fs.join(out, rel)), rel)
  end
  for _, rel in ipairs({ ".env", "prod.env", "server.key", "storage", ".git", "tests", ".lyn", "dist", "old.sqlite-wal" }) do
    T.ok(not fs.exists(fs.join(out, "app", rel)), rel .. " must stay out")
  end
  -- again: files of the last build go, what was added on the server stays
  fs.write_file(out .. "/app/.env", "APP_KEY=server")
  fs.write_file(out .. "/app/storage/app.sqlite", "data")
  fs.remove(dir .. "/public/style.css")
  res = lynlua(T.root, "build", dir, "--out=" .. out)
  T.eq(res.code, 0, res.output)
  T.ok(not fs.exists(out .. "/app/public/style.css"))
  T.eq(fs.read_file(out .. "/app/.env"), "APP_KEY=server")
  T.eq(fs.read_file(out .. "/app/storage/app.sqlite"), "data")
  fs.rm_rf(dir)
end)

T.test("build --out never writes over something else", function()
  local dir = app()
  fs.write_file(dir .. "/mine/a.txt", "mine")
  T.contains(lynlua(T.root, "build", dir, "--out=" .. dir .. "/mine").output, "wasn't made by lynlua build")
  T.eq(lynlua(T.root, "build", dir, "--out=" .. dir).code, 1)
  T.eq(lynlua(T.root, "build", dir, "--out=" .. fs.dirname(dir)).code, 1)
  T.eq(lynlua(T.root, "build", dir, "--out").code, 1)
  -- a manifest can't make it delete files elsewhere
  fs.write_file(dir .. "/victim.txt", "v")
  fs.write_file(dir .. "/dist/lyn-build.json", '{"files":["../victim.txt","app/../../victim.txt","' .. dir .. '/victim.txt"]}')
  T.eq(lynlua(T.root, "build", dir, "--out=" .. dir .. "/dist").code, 0)
  T.eq(fs.read_file(dir .. "/victim.txt"), "v")
  -- an app with a mistake isn't built
  fs.write_file(dir .. "/ui/pages/bad.lynl", "function BadPage(\n")
  T.eq(lynlua(T.root, "build", dir, "--out=" .. dir .. "/dist2").code, 1)
  T.ok(not fs.exists(dir .. "/dist2"))
  fs.rm_rf(dir)
end)

-- Both layouts: a bootstrap.lua with storage/, and app/boot.lua with lyn.json's database
local LAYOUTS = {
  older = {},
  standard = {
    ["lyn.json"] = '{ "name": "Shop", "bootstrap": "app/boot.lua", "database": "database/app.sqlite" }', ["bootstrap.lua"] = false,
    ["app/boot.lua"] = "return function(project)\n  Page = Page\nend\n", ["database/app.sqlite"] = "", ["storage/app.sqlite"] = false,
  },
}
for layout, extra in pairs(LAYOUTS) do
T.test("the build runs somewhere else, in production (" .. layout .. " layout)", function()
  local dir = app(extra)
  T.eq(lynlua(T.root, "build", dir, "--out=" .. dir .. "/dist").code, 0)
  local home = fs.realpath(fs.mkdtemp("lyn-server"))
  T.eq(ChildProcess.run({ "mv", dir .. "/dist", home .. "/site" }).code, 0)
  fs.rm_rf(dir)
  local site = home .. "/site"
  local function run(cmd) return ChildProcess.run({ "env", "-u", "APP_KEY", "LUAJIT=" .. LUAJIT, "sh", "-c", "cd / && " .. cmd }, { timeout = 30 }) end
  local res = run(site .. "/start --port=0")
  T.ok(res.code ~= 0, "no APP_KEY")
  T.contains(res.output, "APP_KEY")
  T.ok(not fs.exists(site .. "/app/database/app.sqlite"), "a local database isn't in it")
  fs.write_file(site .. "/app/.env", "APP_KEY=" .. ("k1"):rep(20) .. "\n")
  res = run(site .. "/lynlua migrate")
  T.contains(res.output, "Migrated 1 file(s)")
  local port = NodeServer.port()
  local pid = Process.spawn({ "sh", "-c", "cd / && exec " .. site .. "/start --port=" .. port .. " >" .. home .. "/out 2>&1" }, { LUAJIT = LUAJIT })
  local ok, err = pcall(function()
    local base
    local till = fs.hrtime_ms() + 15000
    local page
    repeat
      fs.sleep_ms(30)
      base = (fs.read_file(home .. "/out") or ""):match("listening on (http://127%.0%.0%.1:%d+)")
      page = base and Outbound.get(base .. "/", { allow_private = true, timeout = 5 })
    until page or fs.hrtime_ms() > till
    T.ok(page, fs.read_file(home .. "/out"))
    T.contains(page.body, "0 notes, hello")
    T.eq(Outbound.get(base .. "/_lyn/studio", { allow_private = true }).status, 404)
    T.eq(Outbound.get(base .. "/style.css", { allow_private = true }).body, "b{}")
    -- frozen: a changed file isn't picked up
    fs.write_file(site .. "/app/ui/pages/index.lynl", "function HomePage()\n  return (<b>changed</b>)\nend\n")
    T.contains(Outbound.get(base .. "/", { allow_private = true }).body, "0 notes")
  end)
  Process.stop(pid)
  fs.rm_rf(home)
  if not ok then error(err, 0) end
end)
end
