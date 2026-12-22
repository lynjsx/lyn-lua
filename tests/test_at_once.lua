-- The same thing done by several programs at the same moment (two terminals, two web servers, a double click that
-- reaches two of them): it happens once, and nobody is told that something broke.
local T = require("harness")
local S = require("support")
local Lyn = require("lyn")
local Process = require("lyn.util.process")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local Db = Lyn.Db

-- Runs `code` (a function body; i: which one, dir: the folder, project) in n processes that start it together. Returns
-- what each returned, in order; an error it raised is "ERR: ..."
local function together(dir, n, code)
  local home = fs.mkdtemp("lyn-together")
  local main = fs.join(home, "main.lua")
  fs.write_file(main, ([[
package.path = %q .. package.path
local i, dir, home = tonumber(arg[1]), %q, %q
local fs, json, Lyn = require("lyn.util.fs"), require("lyn.util.json"), require("lyn")
local project = Lyn.Project.new(dir)
project:boot()
local function run() %s end
fs.write_file(home .. "/ready" .. i, "")
while not fs.exists(home .. "/go") do end
local ok, res = pcall(run)
fs.write_atomic(home .. "/out" .. i, json.encode(ok and { res } or { "ERR: " .. tostring(res) }))
]]):format(T.root .. "/lua/?.lua;" .. T.root .. "/lua/?/init.lua;", dir, home, code))
  local pids = {}
  for i = 1, n do
    pids[i] = Process.spawn_apart({ Process.luajit(), main, tostring(i) }, {
      env = { PATH = os.getenv("PATH"), LYN_SQLITE_LIB = os.getenv("LYN_SQLITE_LIB"), HOME = home }, stdout = home .. "/log" .. i, stderr = home .. "/log" .. i .. ".err" })
  end
  local deadline = fs.hrtime_ms() + 30000
  local function wait_for(name)
    for i = 1, n do
      while not fs.exists(home .. "/" .. name .. i) do
        if fs.hrtime_ms() > deadline then
          for _, pid in ipairs(pids) do Process.kill_group(pid) end
          error(name .. i .. " never came: " .. (fs.read_file(home .. "/log" .. i .. ".err") or ""))
        end
        fs.sleep_ms(5)
      end
    end
  end
  wait_for("ready")
  fs.write_file(home .. "/go", "")
  wait_for("out")
  local out = {}
  for i = 1, n do out[i] = json.decode(assert(fs.read_file(home .. "/out" .. i)))[1] end
  for _, pid in ipairs(pids) do while not Process.exited(pid) do fs.sleep_ms(2) end end
  fs.rm_rf(home)
  return out
end

local function count(list, want)
  local n = 0
  for _, v in ipairs(list) do if v == want then n = n + 1 end end
  return n
end

local FILES = { ["lyn.json"] = '{ "database": "database/app.sqlite" }', ["ui/pages/index.lynl"] = "function HomePage()\n  return <p>x</p>\nend\n" }

local function with_files(more, fn)
  local files = {}
  for k, v in pairs(FILES) do files[k] = v end
  for k, v in pairs(more) do files[k] = v end
  S.with_project(files, function(dir, project)
    project:boot()
    fn(dir, project)
  end)
end

T.test("migrate: each migration is applied once", function()
  local migrations = {}
  for i = 1, 4 do
    migrations["database/migrations/00" .. i .. "_t.lua"] = ([[
local Schema, Db = require("lyn.db.schema"), require("lyn.db.db")
return {
  up = function()
    Schema.create("t%d", function(t) t:id() end)
    Db.execute("INSERT INTO t%d DEFAULT VALUES")
  end,
  down = function() Schema.drop_if_exists("t%d") end,
}
]]):format(i, i, i)
  end
  with_files(migrations, function(dir)
    local ran = 0
    for i, answer in ipairs(together(dir, 6, "return #require('lyn.db.migrator').migrate(project.migrations_dir)")) do
      T.ok(type(answer) == "number", i .. ": " .. tostring(answer))
      ran = ran + answer
    end
    T.same(ran, 4)
    T.same(#Db.select("SELECT * FROM t1"), 1)
    T.same(#Lyn.Migrator.status(dir .. "/database/migrations"), 4)
    local rolled = 0
    for _, answer in ipairs(together(dir, 4, "return #require('lyn.db.migrator').rollback(project.migrations_dir)")) do rolled = rolled + (tonumber(answer) or error(answer)) end
    T.ok(rolled >= 1 and rolled <= 4, rolled)
  end)
end)

T.test("a failed job is queued again once", function()
  with_files({}, function(dir)
    Lyn.Queue.register("boom", function() error("no") end)
    Lyn.Queue.dispatch("boom", { n = 1 }, { max_attempts = 1 })
    Lyn.Queue.work({ max_jobs = 1 })
    local id = Lyn.Queue.failed(5)[1].id
    local answers = together(dir, 6, "return Lyn.Queue.retry(" .. id .. ") and 'again' or 'gone'")
    T.same({ count(answers, "again"), count(answers, "gone") }, { 1, 5 })
    T.same({ #Lyn.Queue.failed(5), Lyn.Queue.stats().pending }, { 0, 1 })
    T.same(#together(dir, 4, "return Lyn.Queue.forget(" .. id .. ")"), 4)
  end)
end)

T.test("a component is written once, and every install is in the lock file", function()
  local INSTALL = [[
local Registry = require("lyn.ui.remote_registry")
Registry.use_fetcher(function(url)
  if url:find("/commits/", 1, true) then return { status = 200, body = '{"sha":"%s"}' } end
  local name = url:match("components/(%%w+)%%.lynl$")
  return { status = 200, body = "function " .. name .. "()\n  return <b>" .. i .. "</b>\nend\n" }
end)
local ok, done = pcall(Registry.install, project, { file = "components/%s.lynl", repo = "a/b" })
return ok and "installed" or (tostring(done):find("already") and "already" or tostring(done))
]]
  with_files({}, function(dir, project)
    local sha = ("a1"):rep(20)
    local answers = together(dir, 5, INSTALL:format(sha, "Same"))
    T.same({ count(answers, "installed"), count(answers, "already") }, { 1, 4 }, json.encode(answers))
    answers = together(dir, 5, INSTALL:format(sha, 'N" .. i .. "'))
    T.same(count(answers, "installed"), 5, json.encode(answers))
    local lock = json.decode(assert(fs.read_file(dir .. "/lyn-ui.lock.json"))).components
    for i = 1, 5 do T.ok(lock["ui/components/N" .. i .. ".lynl"], "N" .. i) end
    T.same(require("lyn.ui.remote_registry").verify_lock(project), {})
    answers = together(dir, 4, "local r = require('lyn.ui.scaffold').generate_crud(project, { model = 'notes', fields = 'title' }) return r.ok and 'made' or r.error")
    T.same(count(answers, "made"), 1, json.encode(answers))
    T.same(project:build().problems, {})
  end)
end)

T.test("a role of one name is one role", function()
  with_files({}, function(dir)
    Db.connect("sqlite:" .. dir .. "/database/app.sqlite", { wal = true })
    Lyn.Permissions.ensure_tables()
    local answers = together(dir, 5, "return Lyn.Permissions.save_role({ name = 'Desk', permissions = { 'p' .. i } })")
    for i, answer in ipairs(answers) do T.same(answer, 1, i .. ": " .. tostring(answer)) end
    local roles = Lyn.Permissions.list_roles()
    T.same({ #roles, #roles[1].permissions }, { 1, 1 }, "with what one of them gave it")
  end)
end)
