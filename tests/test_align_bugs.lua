-- Bugs found while comparing lyn-lua with the other Lyn ports (2026-12-18): each test failed before its fix.
local T = require("harness")
local Lyn = require("lyn")
local Cli = require("lyn.cli.application")
local Scaffold = require("lyn.ui.scaffold")
local AppTester = require("lyn.testing.app_tester")
local BrowserSession = require("lyn.testing.browser_session")
local fs = require("lyn.util.fs")

-- A project in a temp dir: files = { ["ui/pages/x.lynl"] = "..." }
local function project(files)
  Lyn.reset_all()
  local dir = fs.realpath(fs.mkdtemp("lyn-align"))
  files["lyn.json"] = files["lyn.json"] or "{}"
  for rel, src in pairs(files) do fs.write_file(fs.join(dir, rel), src) end
  return Lyn.Project.from_config(fs.join(dir, "lyn.json")), dir
end

local function problem_text(proj)
  local out = {}
  for _, p in ipairs(proj:problems()) do out[#out + 1] = tostring(p) end
  return table.concat(out, "\n")
end

local function cli(dir)
  local log = {}
  local c = Cli.new({ cwd = dir, out = function(s) log[#log + 1] = tostring(s) end,
    err = function(s) log[#log + 1] = "ERR:" .. tostring(s) end })
  return c, function() return table.concat(log, "\n") end
end

T.test("a local that a handler changes may have a comment behind it", function()
  for i, line in ipairs({ "local z = 4 -- 0: closed", "local z = 4 --[[ 0: closed ]]", "local z = -- first\n    4 -- 0: closed",
    "local z, y = 4, 1 -- 0: closed", "local z = state(4) -- 0: closed" }) do
    local proj = project({ ["ui/pages/index.lynl"] = "function Index()\n  " .. line
      .. "\n  return (<button onClick={function() z = z + 1 end}>at {z}</button>)\nend\n" })
    T.eq(problem_text(proj), "", i .. ": " .. line)
    local page = AppTester.new(Lyn.App.new(proj)):get("/"):assert_ok()
    T.ok(page.body:gsub("<!%-%-.-%-%->", ""):gsub("<[^>]*>", ""):find("at 4", 1, true), i .. ": " .. line)
  end
end)

T.test("make:crud: the page answers at /notes with its rows, and nobody else gets them as JSON", function()
  local proj, dir = project({})
  Lyn.Db.connect("sqlite::memory:")
  Lyn.Schema.create("notes", function(t) t:id(); t:string("title") end)
  Lyn.Db.table("notes"):insert({ title = "First" })
  T.ok(Scaffold.generate_crud(proj, { model = "notes" }).ok)
  local t = AppTester.new(Lyn.App.new(proj))
  T.eq(t:get("/notes").status, 302, "nobody who isn't signed in")
  Lyn.Auth.configure({ loader = function(id) return { id = id } end })
  t:acting_as({ id = 1 })
  local page = t:get("/notes"):assert_ok():assert_see("<h1"):assert_see("First")
  T.contains(page:header("content-type"), "text/html")
  t:get("/api/notes"):assert_status(404)
  Lyn.Db.reset()
  Lyn.Auth.reset()
  fs.rm_rf(dir)
end)

T.test("check: a page and an endpoint (or two pages, or two endpoints) on one method and path are an error", function()
  local proj, dir = project({
    ["ui/pages/a.lynl"] = "-- @route('/notes/{id}')\nfunction PageA(id)\n  return <p>a</p>\nend\n",
    ["ui/api.lynl"] = "-- @route('GET', '/notes/{note}')\nfunction api_note(note)\n  return {}\nend\n\n"
      .. "-- @route('POST', '/notes/{note}')\nfunction api_save(note)\n  return {}\nend\n",
  })
  proj:refresh()
  local msg = problem_text(proj)
  T.eq(#proj:problems(), 1, msg)
  T.contains(msg, "/notes/{id}")
  T.contains(msg, "ui/pages/a.lynl:2")
  T.contains(msg, "ui/api.lynl:2")
  fs.rm_rf(dir)

  proj, dir = project({
    ["ui/pages/a.lynl"] = "-- @route('/same')\nfunction PageA()\n  return <p>a</p>\nend\n",
    ["ui/pages/b.lynl"] = "-- @route('/same')\nfunction PageB()\n  return <p>b</p>\nend\n",
    ["ui/pages/c.lynl"] = "-- @route('/other')\nfunction PageC()\n  return <p>c</p>\nend\n",
  })
  proj:refresh()
  T.eq(#proj:problems(), 1, problem_text(proj))
  fs.rm_rf(dir)
end)

T.test("check: one name in two files is an error that names both places; local functions and layouts are not", function()
  local proj, dir = project({
    ["ui/pages/a.lynl"] = "local function helper() return 1 end\nfunction Counter()\n  return <p>{helper()}</p>\nend\n",
    ["ui/pages/b.lynl"] = "local function helper() return 2 end\n\nfunction Counter()\n  return <p>{helper()}</p>\nend\n",
    ["ui/one.lynl"] = "function delete_note(id)\n  return id\nend\n",
    ["ui/two.lynl"] = "-- deletes\nfunction delete_note(id)\n  return id\nend\n",
    ["ui/pages/Layout.lynl"] = "function Layout(children)\n  return <main>{children}</main>\nend\n",
    ["ui/pages/admin/Layout.lynl"] = "function Layout(children)\n  return <section>{children}</section>\nend\n",
    ["ui/pages/admin/home.lynl"] = "function AdminHome()\n  return <p>admin</p>\nend\n",
  })
  proj:refresh()
  local msg = problem_text(proj)
  T.eq(#proj:problems(), 2, msg)
  T.contains(msg, "ui/pages/a.lynl:2")
  T.contains(msg, "ui/pages/b.lynl:3")
  T.contains(msg, "ui/one.lynl:1")
  T.contains(msg, "ui/two.lynl:2")
  T.ok(not msg:find("Layout", 1, true), msg)
  local c, log = cli(dir)
  T.eq(c:run({ "check" }), 1, log())
  fs.rm_rf(dir)
end)

T.test("a problem stays reported on every refresh until it is fixed", function()
  local proj, dir = project({
    ["ui/pages/a.lynl"] = "-- @auth\nfunction helper_one()\n  return 1\nend\n\nfunction Home()\n  return <p>{helper_one()}</p>\nend\n",
  })
  -- old enough that the pre-scan trusts mtime and size
  fs.touch(fs.join(dir, "ui/pages/a.lynl"), os.time() - 60)
  proj:refresh()
  T.eq(#proj:problems(), 1)
  proj:refresh()
  T.eq(#proj:problems(), 1)
  fs.write_file(fs.join(dir, "ui/pages/a.lynl"), "function Home()\n  return <p>ok</p>\nend\n")
  proj:refresh()
  T.eq(#proj:problems(), 0, problem_text(proj))
  fs.rm_rf(dir)
end)

T.test("live('job:' .. id, job_progress(id)) refreshes through a built-in RPC that only the job's owner may call", function()
  local proj, dir = project({
    ["ui/pages/report.lynl"] = [[
-- @route('/report/{job_id}')
-- @param job_id int
function ReportProgress(job_id)
  local job = live("job:" .. job_id, job_progress(job_id))
  return <p id="p">{job and job.status or "?"} {job and job.progress or 0}%</p>
end
]],
  })
  Lyn.Db.connect("sqlite::memory:")
  Lyn.Schema.create("users", function(t) t:id(); t:string("name") end)
  Lyn.Db.table("users"):insert({ id = 7, name = "Ada" })
  Lyn.Queue.register("slow", function(_, ctx) ctx.progress(40, "Working"); error("broken") end)
  local app = Lyn.App.new(proj)
  local t = AppTester.new(app)
  local id = Lyn.Queue.dispatch("slow", {}, { owner_id = "7", max_attempts = 1 })
  local other = Lyn.Queue.dispatch("slow", {}, { max_attempts = 1 })

  -- the page reads through "job_progress"
  t:acting_as({ id = 7, name = "Ada" })
  t:get("/report/" .. id):assert_ok():assert_see("job_progress"):assert_see("queued")
  T.eq(t:rpc("job_progress", { id }):assert_ok():json().result.status, "queued")
  t:rpc("job_progress", { other }):assert_status(403)
  t:rpc("job_progress", { 999 }):assert_status(403)
  t:rpc("job_progress", { "x" }):assert_status(422)
  local guest = AppTester.new(app)
  guest:rpc("job_progress", { id }):assert_status(403)

  -- a job that fails says so on its channel, too
  local before = Lyn.Live.latest_cursor()
  Lyn.Queue.work_next()
  local events = Lyn.Live.since({ "job:" .. id }, before, 50).events
  T.eq(events[#events].payload.status, "failed")
  T.eq(t:rpc("job_progress", { id }):assert_ok():json().result.status, "failed")
  Lyn.Db.reset()
  fs.rm_rf(dir)
end)

T.test("job_progress is no RPC in an app that doesn't use it in live()", function()
  local proj, dir = project({ ["ui/pages/index.lynl"] = "function Home()\n  return <p>hi</p>\nend\n" })
  Lyn.Db.connect("sqlite::memory:")
  local t = AppTester.new(Lyn.App.new(proj))
  t:get("/"):assert_ok()
  t:rpc("job_progress", { 1 }):assert_status(404)
  Lyn.Db.reset()
  fs.rm_rf(dir)
end)

T.test("bootstrap.lua has the helpers .lynl files have (db, dispatch, validate, ...), without making them globals", function()
  local proj, dir = project({
    ["bootstrap.lua"] = [[
from_bootstrap = "a global"
return function(project)
  Db.connect("sqlite::memory:")
  Schema.create("notes", function(t) t:id(); t:string("title") end)
  Queue.register("report", function() end)
  Schedule.call("cleanup", function() db("notes"):where("title", "old"):delete(); dispatch("report", { week = 1 }) end):every_minute()
  Schedule.call("broken", function() error("no disk") end):every_minute()
end
]],
  })
  for _, name in ipairs({ "db", "dispatch", "Db" }) do rawset(_G, name, nil) end -- (other suites' apps left theirs)
  proj:boot()
  T.eq(rawget(_G, "dispatch"), nil)
  T.eq(rawget(_G, "from_bootstrap"), "a global")
  rawset(_G, "from_bootstrap", nil)
  local ran = Lyn.Schedule.run_due()
  T.eq(ran[1].status, "ok", tostring(ran[1].error))
  T.eq(Lyn.Queue.stats().pending, 1)
  Lyn.Db.reset()
  fs.rm_rf(dir)
end)

T.test("schedule:run names each task that failed and exits 1", function()
  local _, dir = project({
    ["bootstrap.lua"] = [[
return function()
  Schedule.call("fine", function() end):every_minute()
  Schedule.call("broken", function() error("no disk left") end):every_minute()
end
]],
  })
  local c, log = cli(dir)
  T.eq(c:run({ "schedule:run" }), 1)
  T.contains(log(), "broken")
  T.contains(log(), "no disk left")
  fs.rm_rf(dir)
end)

T.test("a live() channel that reads state is a compile error", function()
  local src = [[
function JobPage()
  local job_id = 0
  local job = live("job:" .. job_id, {})
  return <button onClick={function() job_id = 5 end}>{job.progress}</button>
end
]]
  T.err(function() Lyn.FileCompiler.compile(src, { path = "ui/pages/job.lynl" }) end, "ui/pages/job.lynl:3")
  T.err(function() Lyn.FileCompiler.compile(src, { path = "ui/pages/job.lynl" }) end, "live()")
  -- a parameter or a plain local is fine
  Lyn.FileCompiler.compile([[
function JobPage(job_id)
  local name = "job:" .. job_id
  local n = 0
  local job = live(name, {})
  return <button onClick={function() n = n + 1 end}>{n} {job.progress}</button>
end
]], { path = "ui/pages/job.lynl" })
end)

T.test("bin/lynlua runs from the repo folder, through a symlink and through a symlink to a symlink", function()
  local dir = fs.mkdtemp("lyn-bin")
  local q = "'" .. T.root .. "'"
  local function run(cmd)
    local p = io.popen(cmd .. " 2>&1")
    local out = p:read("*a")
    p:close()
    return out
  end
  T.contains(run("cd " .. q .. " && luajit bin/lynlua version"), "lyn-lua ")
  T.contains(run("cd " .. q .. "/bin && luajit lynlua version"), "lyn-lua ")
  os.execute("ln -s " .. q .. "/bin/lynlua '" .. dir .. "/lynlua' && ln -s lynlua '" .. dir .. "/lyn2'")
  T.contains(run("'" .. dir .. "/lynlua' version"), "lyn-lua ")
  T.contains(run("cd '" .. dir .. "' && PATH=\"" .. dir .. ":$PATH\" lyn2 version"), "lyn-lua ")
  fs.rm_rf(dir)
end)

T.test("make keeps the casing of NoteCard", function()
  local proj, dir = project({})
  local res = Scaffold.make_component(proj, "NoteCard")
  T.eq(fs.basename(res.path), "NoteCard.lynl")
  T.contains(fs.read_file(res.path), "function NoteCard(")
  T.eq(Scaffold.make_component(proj, "note_row").component, "NoteRow")
  T.eq(Scaffold.make_component(proj, "FAQ").component, "Faq")
  fs.rm_rf(dir)
end)
