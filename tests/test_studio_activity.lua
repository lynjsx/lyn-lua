-- Lyn Studio's Live Hub, Schedules and Sent Mail, as every Lyn port has them (lyn-php's docs/studio-api.md): with the app
-- in a folder of its own, and the tasks and workers in the processes they run in.
local T = require("harness")
local S = require("support")
local Sockets = require("sockets")
local ActivityStore = require("lyn.dev.activity_store")
local Lyn = require("lyn")
local TaskRuns = require("lyn.dev.task_runs")
local Transports = require("lyn.mail.transports")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local ffi = require("ffi")
local str = require("lyn.util.str")
local Db, Live, Mailer, Schedule = Lyn.Db, Lyn.Live, Lyn.Mailer, Lyn.Schedule

pcall(ffi.cdef, "int symlink(const char *target, const char *path);")

local PAGE = "function HomePage()\n  return <p>home</p>\nend\n"

-- fn(tester, app, folder) for an app whose app/boot.lua is this code
local function with_boot(code, fn, config)
  S.with_app({ ["lyn.json"] = config or '{ "name": "Shop", "bootstrap": "app/boot.lua" }', ["ui/pages/index.lynl"] = PAGE,
    ["app/boot.lua"] = "return function(project)\n" .. (code or "") .. "\nend\n" }, function(t, app, dir)
    app.project:boot()
    fn(t, app, dir)
  end)
end

local function send(t, channel, payload) return S.studio(t, "live/send", { channel = channel, payload = payload }) end

-- ---------------------------------------------------------------------------------------------------------------
-- Live Hub
-- ---------------------------------------------------------------------------------------------------------------

T.test("live: without a database or a transport there are channels and no events", function()
  with_boot("Live.channel('orders:{id}', true)\nLive.channel('news', true)", function(t)
    local d = S.studio(t, "live"):assert_ok():json()
    T.same({ d.transport, d.scope, d.history, d.payloads, d.events }, { "memory", "process", "all", true, json.null })
    T.contains(d.error, "No event is kept")
    T.same(d.channels, { { name = "orders:{id}", pattern = true, subscribers = json.null }, { name = "news", pattern = false, subscribers = json.null } })
    T.same(send(t, "news", '{"a":1}'):assert_ok():json(), { ok = true, registered = true })
  end)
end)

T.test("live: a payload arrives as it was written, whatever it is", function()
  with_boot("Live.channel('news', true)", function(t)
    Db.connect("sqlite::memory:")
    local before = Lyn.Schema.tables()
    local empty = S.studio(t, "live"):assert_ok():json()
    T.same({ empty.transport, empty.scope, empty.events, empty.error, #empty.channels }, { "database", "shared", {}, json.null, 1 })
    T.same(Lyn.Schema.tables(), before, "looking makes no table")

    for sent, kept in pairs({
      ["9007199254740993"] = "9007199254740993", ["-9223372036854775807"] = "-9223372036854775807", ["1.0"] = "1.0",
      ['{ "z": 1, "a": {}, "m": [ ] }'] = '{"z":1,"a":{},"m":[]}', ['"</script><!-- \\u2028"'] = '"</script><!-- \\u2028"',
      ["  \r\n"] = "null", ["null"] = "null", ["false"] = "false", ['"a  b\\n"'] = '"a  b\\n"',
    }) do
      T.same(send(t, " news\n", sent):assert_ok():json().registered, true)
      local d = S.studio(t, "live"):json()
      T.same({ d.events[1].payload, d.events[1].channel, d.events[1].event }, { kept, "news", json.null }, sent)
      T.ok(math.abs(d.events[1].createdAt - os.time()) <= 2)
      T.ok(#Live.since({ "news" }, 0, 500).events > 0, "and a page that follows the channel gets it")
    end
    T.same(S.studio(t, "live/send", { channel = "news" }):assert_ok():json().ok, true)
    T.same(S.studio(t, "live"):json().events[1].payload, "null")
  end)
end)

T.test("live: without a database, two events of one moment have an id each, in their order", function()
  Lyn.reset_all()
  local now = fs.hrtime_ms
  fs.hrtime_ms = function() return 1.8e12 end
  local ok, a, b = pcall(function() return Live.publish("x", 1), Live.publish("x", 2) end)
  fs.hrtime_ms = now
  T.ok(ok and b.id > a.id, ok and a.id .. " " .. b.id or a)
end)

T.test("live/send: what it refuses, in the contract's order", function()
  with_boot("Live.channel('orders:{id}', true)", function(t)
    Db.connect("sqlite::memory:")
    for _, case in ipairs({
      { { channel = { "x" } }, 422, '"channel" must be text' }, { { channel = "x", payload = { a = 1 } }, 422, '"payload" must be text' },
      { { payload = { a = 1 } }, 422 }, { { payload = "{}" }, 400, "A channel is required" }, { { channel = " \t" }, 400 },
      { { channel = "a\0b" }, 422, "NUL" }, { { channel = "orders:{id}", payload = "{" }, 422, "stands for many channels" },
      { { channel = "x", payload = "{" }, 422, [["payload" isn't valid JSON]] }, { { channel = "x", payload = "1e400" }, 422, "isn't valid JSON" },
      { { channel = "x", payload = ("["):rep(130) .. ("]"):rep(130) }, 422, "isn't valid JSON" }, { { channel = "x", payload = "1 2" }, 422 },
      { { channel = "x", payload = "NaN" }, 422 }, { '{"channel":"x","payload":"\\"\255\\""}', 400 },
      { { channel = "x", payload = '"' .. ("x"):rep(65535) .. '"' }, 422, "longer than 64 KiB" }, { "[]", 400 }, { "{", 400 },
    }) do
      local answer = S.studio(t, "live/send", case[1])
      T.same(answer.status, case[2], json.encode(case[1]):sub(1, 100))
      if case[3] then T.contains(answer:json().error, case[3]) end
    end
    T.same(Lyn.Schema.has_table("_lyn_live_events"), false, "nothing was sent")
    -- The longest one, and one nobody registered: sent all the same, and said
    T.same(send(t, "x", '"' .. ("x"):rep(65534) .. '"'):assert_ok():json(), { ok = true, registered = false })
    T.same(send(t, "orders:7", "1"):json().registered, true)
    T.same(send(t, "orders:7:8", "1"):json().registered, false)
    T.same(send(t, "job:12", "1"):json().registered, true)
  end)
end)

T.test("live: the newest 50 events, long ones cut, 200 channels", function()
  with_boot("Live.channel('fixed', true)", function(t)
    Db.connect("sqlite::memory:")
    for i = 1, 60 do Live.publish("c" .. i, { n = i }) end
    local d = S.studio(t, "live"):json()
    T.same({ #d.events, d.events[1].channel, d.events[50].channel }, { 50, "c60", "c11" })
    T.same({ #d.channels, d.channels[1].name, d.channels[2].name, d.channels[61].name }, { 61, "fixed", "c60", "c1" })
    for i = 61, 250 do Live.publish("c" .. i, {}) end
    T.same(#S.studio(t, "live"):json().channels, 200)

    -- 8 KiB in bytes, never half a character
    for text, shown in pairs({ [("x"):rep(9000)] = 8191, [("é"):rep(5000)] = 8191, [("😀"):rep(3000)] = 8189, [("x"):rep(8190)] = false }) do
      Live.publish("long", text)
      local payload = S.studio(t, "live"):json().events[1].payload
      if shown then
        T.ok(str.utf8_valid(payload))
        T.same({ payload:sub(-3), #payload - 3 <= 8192, #payload - 3 >= shown }, { "…", true, true }, text:sub(1, 4))
      else
        T.same(payload, '"' .. text .. '"')
      end
    end
    -- What isn't JSON or isn't UTF-8 in the table is shown as it is, and an odd name too
    Db.execute("INSERT INTO _lyn_live_events (channel, payload, created_at) VALUES (?, ?, 1)", { '</script><b>"', "not json \255" })
    local odd = S.studio(t, "live"):assert_ok():json()
    T.same({ odd.events[1].channel, odd.events[1].payload }, { '</script><b>"', "not json \239\191\189" })
  end)
end)

T.test("live: a transport of the app's own, one that fails, and one that keeps its events", function()
  with_boot("Live.channel('news', true)", function(t)
    local Mine = {}
    Mine.__index, Mine.__name = Mine, "shop.live_hub"
    function Mine:publish(channel, payload)
      if channel == "down" then error("can't reach app:S3cr/et@1@hub.example") end
      return { channel = channel, payload = payload }
    end
    Live.use_transport(setmetatable({}, Mine))
    local d = S.studio(t, "live"):assert_ok():json()
    T.same({ d.transport, d.scope, d.events }, { "shop.live_hub", "process", json.null })
    T.contains(d.error, "keeps no events")
    send(t, "news", "1"):assert_ok()
    local down = send(t, "down", "1")
    T.same(down.status, 500)
    T.contains(down:json().error, "@hub.example")
    T.ok(not down.body:find("S3cr", 1, true), down.body)
    Mine.__name = nil
    T.same(S.studio(t, "live"):json().transport, "custom")

    Live.use_transport(nil)
    Live.use_mercure({ hub_url = "http://127.0.0.1:1/hub", publisher_secret = ("k"):rep(32), sender = function() return { status = 200, body = "" } end })
    send(t, "news", '{"n":12345678901234567}'):assert_ok()
    d = S.studio(t, "live"):json()
    T.same({ d.transport, d.scope, #d.events, d.events[1].payload, d.error }, { "mercure", "process", 1, '{"n":12345678901234567}', json.null })

    -- A hub that isn't there, or doesn't take the event: Studio says why, and publish() goes on as before
    local Outbound = require("lyn.http.outbound")
    local request = Outbound.request
    Live.use_mercure({ hub_url = "http://hub.example/hub", publisher_secret = ("k"):rep(32) })
    for _, case in ipairs({ { function() error("could not connect to app:S3cr/et@1@hub.example") end, "could not connect" },
      { function() return nil, "no answer" end, "no answer" }, { function() return { status = 503 } end, "The hub answered HTTP 503" },
      { function() return { status = 200 } end } }) do
      Outbound.request = case[1]
      local ok, answer = pcall(send, t, "news", "1")
      local published, ev = pcall(Live.publish, "news", { n = 1 })
      Outbound.request = request
      T.same({ ok, answer.status, published and ev.channel }, { true, case[2] and 500 or 200, "news" })
      if case[2] then T.contains(answer:json().error, case[2]) end
      T.ok(not answer.body:find("S3cr", 1, true), answer.body)
    end
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- Schedules
-- ---------------------------------------------------------------------------------------------------------------

local TASKS = [[
  local fs = require("lyn.util.fs")
  local function note(name) fs.append_file(project.root .. "/ran", name .. "\n") end
  Schedule.call("clean-up", function() note("clean-up") print("printed by the task") end):daily("03:00"):describe("Deletes old files")
  Schedule.call("fails", function() note("fails") error("can't reach redis://app:S3cr/et@1@cache") end):hourly()
  Schedule.call("twin", function() note("twin 1") end):timezone("Asia/Tokyo")
  Schedule.call("twin", function() note("twin 2") end):cron("0 0 29 2 *")
  Schedule.call("odd", function() note("odd") end).expression = "not a cron" -- (cron() would refuse it)
  Schedule.call("never", function() note("never") end):cron("0 0 31 2 *")
  Schedule.call("ends", function() note("ends") os.exit(3) end):without_overlapping()
  Schedule.call("crashes", function() note("crashes") require("ffi").C.kill(fs.getpid(), 9) end)
  Schedule.call("slow", function() note("slow") while fs.is_dir(project.root) and not fs.is_file(project.root .. "/go-on") do fs.sleep_ms(20) end end):without_overlapping()
  Schedule.call("who", function() note("who " .. tostring(Auth.id()) .. " " .. tostring(Session.get("x"))) end)
  Schedule.call("leaves", function()
    Db.statement("CREATE TABLE IF NOT EXISTS notes (n INTEGER)")
    Db.statement("BEGIN")
    Db.statement("INSERT INTO notes VALUES (1)")
  end)
  Schedule.call("a \"b\" 'c' $(d) é </script>", function() note("name") end)
  Schedule.call("nothing", function() error() end)
  Schedule.call("parts", function()
    local out = io.popen("sleep 20 > /dev/null 2>&1 & echo $!")
    note("parts " .. out:read("*l"))
    out:close()
    os.exit(4)
  end):without_overlapping()
]]

-- fn(t, task(name) = the task of that name (or its position) as the page has it, run(name) = the answer to Run now,
-- ran() = what the tasks noted, dir)
local function with_tasks(fn, config)
  with_boot(TASKS, function(t, app, dir)
    local function task(name)
      for i, found in ipairs(S.studio(t, "schedules"):assert_ok():json().tasks) do
        if found.name == name or i == name then return found end
      end
      error("no task " .. name)
    end
    local function run(name)
      return S.studio(t, "schedules/run", { id = task(name).id }):assert_ok():json()
    end
    local function ran()
      return (fs.read_file(dir .. "/ran") or "")
    end
    fn(t, task, run, ran, dir, app)
  end, config)
end

T.test("schedules: every task as it is registered, also those that can't run", function()
  with_tasks(function(t, task)
    local list = S.studio(t, "schedules"):json()
    T.same({ list.scope, #list.tasks }, { "shared", 14 })
    local first = list.tasks[1]
    T.same({ first.id, first.name, first.description, first.expression, first.problem, first.running, first.lastRun },
      { "0:clean-up", "clean-up", "Deletes old files", "0 3 * * *", json.null, false, json.null })
    T.same(os.date("%H:%M", first.nextRun), "03:00")
    T.same({ task(3).id, task(4).id, task(3).timezone, task(3).description }, { "2:twin", "3:twin", "Asia/Tokyo", json.null })
    T.same(os.date("!%m-%d", task(4).nextRun + 43200), "02-29", "within four years")
    T.same({ task("odd").nextRun, task("never").nextRun, task("never").problem }, { json.null, json.null, json.null })
    T.contains(task("odd").problem, "not a cron")
  end)
end)

T.test("schedules/run: a task runs in a process of its own, and what became of it is kept", function()
  with_tasks(function(t, task, run, ran, dir)
    local done = run("clean-up")
    T.same({ done.ok, done.status, done.error }, { true, "ran", json.null })
    T.ok(done.durationMs >= 0 and math.abs(done.durationMs * 100 - math.floor(done.durationMs * 100 + 0.5)) < 1e-6, done.durationMs)
    T.same(ran(), "clean-up\n")
    local last = task("clean-up").lastRun
    T.same({ last.status, last.error, last.durationMs }, { "ran", json.null, done.durationMs })
    T.ok(math.abs(last.startedAt - os.time()) <= 5)

    local failure = run("fails")
    T.same({ failure.ok, failure.status }, { false, "failed" })
    T.contains(failure.error, "@cache")
    T.ok(not failure.error:find("S3cr", 1, true), failure.error)
    T.same(task("fails").lastRun.error, failure.error)
    T.same(run("nothing").error, "The task failed")

    -- One that ends or loses its process: the server lives, and both the answer and the list say so
    for name, why in pairs({ ends = "The task ended its process (exit code 3)", crashes = "The task ended its process (signal 9)" }) do
      local ended = run(name)
      T.same({ ended.ok, ended.status, ended.durationMs, ended.error }, { false, "failed", json.null, why })
      last = task(name).lastRun
      T.same({ last.status, last.durationMs, last.error, task(name).running }, { "failed", json.null, "The task's process ended before it finished", false })
    end
    T.same(run("ends").status, "failed", "its lock was given back")

    T.same({ run("twin").status, run("odd").status, run("never").status }, { "ran", "ran", "ran" })
    T.same(S.studio(t, "schedules/run", { id = "3:twin" }):json().status, "ran")
    T.same(run("a \"b\" 'c' $(d) é </script>").status, "ran")
    T.contains(ran(), "twin 1\nodd\nnever\ntwin 2\nname\n")
    T.same(task(3).lastRun.status, "ran")
    -- Every file of it is the user's alone
    for _, name in ipairs({ "schedule.json", "on.json", "schedule.lock" }) do
      T.same(bit.band(fs.stat(dir .. "/.lyn-cache/studio/" .. name).mode, 511), 384, name)
    end
    T.same(bit.band(fs.stat(dir .. "/.lyn-cache/studio").mode, 511), 448)
    for _, name in ipairs(fs.list_dir(dir .. "/.lyn-cache/studio")) do T.ok(not name:find("^run%-%x+%.json$"), name .. " was left") end
    T.same(fs.list_dir(dir .. "/.lyn-cache/studio/runs"), {})
  end)
end)

T.test("schedules/run: nobody is signed in there, and no transaction stays open", function()
  with_tasks(function(t, _, run, ran, dir)
    S.users({ database = "sqlite:" .. dir .. "/app.sqlite" })
    t:acting_as({ id = 1 })
    T.same(run("who").status, "ran")
    T.same(ran(), "who nil nil\n")
    T.same(run("leaves").status, "ran")
    T.same(tonumber(Db.select_one("SELECT COUNT(*) AS n FROM notes").n), 0)
    Db.statement("INSERT INTO notes VALUES (2)") -- (nothing holds the database)
  end, '{ "bootstrap": "app/boot.lua", "database": "app.sqlite" }')
end)

T.test("schedules: a task that leaves a transaction open doesn't take the next one into it", function()
  with_boot(nil, function()
    Db.connect("sqlite::memory:")
    Db.statement("CREATE TABLE notes (n INTEGER)")
    Schedule.call("leaves", function() Db.statement("BEGIN") Db.statement("INSERT INTO notes VALUES (1)") end)
    Schedule.call("next", function() Db.statement("INSERT INTO notes VALUES (2)") end)
    local ran = Schedule.run_due()
    T.same({ ran[1].status, ran[2].status, Db.transaction_level() }, { "ok", "ok", 0 })
    T.same(Db.select("SELECT n FROM notes"), { { n = 2 } })
  end)
end)

T.test("schedules: the next run on the day after the clocks change", function()
  local Cron = require("lyn.schedule.cron_expression")
  -- 2026-03-29 00:30 in Berlin (UTC+1); the 30th begins at 22:00 UTC, one hour earlier than 24 hours would say
  local from = 1774740600
  T.same(Cron.parse("15 0 30 3 *"):next_run_date(from, "Europe/Berlin"), 1774736100 + 86400)
  -- 2026-10-25 has 25 hours: the 26th begins at 23:00 UTC
  T.same(Cron.parse("15 0 26 10 *"):next_run_date(1792880100, "Europe/Berlin"), 1792880100 + 90000)
end)

T.test("schedules/run: a process that can't be started is a failed run, not an error of Studio", function()
  with_tasks(function(t, task, run, ran, dir)
    local Process = require("lyn.util.process")
    local spawn = Process.spawn
    Process.spawn = function() error("Could not start luajit (errno 11)") end
    local ok, answer = pcall(run, "clean-up")
    Process.spawn = spawn
    T.same(ok, true)
    T.same({ answer.ok, answer.status, ran() }, { false, "failed", "" })
    T.contains(answer.error, "The task didn't run")
    for _, name in ipairs(fs.list_dir(dir .. "/.lyn-cache/studio")) do T.ok(not name:find("^run%-%x+%.json$"), name) end
    T.same(run("clean-up").status, "ran")
  end)
end)

T.test("schedules/run: what it refuses", function()
  with_tasks(function(t, _, _, ran)
    for _, case in ipairs({ { {}, 400, "An id is required" }, { { id = "" }, 400 }, { { id = json.null }, 400 }, { { id = { 1 } }, 422 }, { { id = true }, 422 }, { { id = 1.5 }, 422 },
      { { id = "99:clean-up" }, 404, "No task has this id" }, { { id = "1:clean-up" }, 404 }, { { id = "clean-up" }, 404 }, { { id = 0 }, 404 }, { { id = "../../.env" }, 404 }, { "[]", 400 } }) do
      local answer = S.studio(t, "schedules/run", case[1])
      T.same(answer.status, case[2], json.encode(case[1]))
      if case[3] then T.same(answer:json().error, case[3]) end
    end
    T.same(ran(), "")
    -- The app's code and the running server know other tasks: said, not run
    Schedule.call("only here", function() end)
    local found = S.studio(t, "schedules/run", { id = "14:only here" }):assert_ok():json()
    T.same(found.status, "failed")
    T.contains(found.error, "bootstrap")
  end)
end)

T.test("schedules/run: one that goes on is left to itself, and isn't started again", function()
  with_tasks(function(t, task, run, ran, dir)
    local wait = TaskRuns.WAIT_ALONE_MS
    TaskRuns.WAIT_ALONE_MS = 400
    local ok, err = pcall(function()
      local since = fs.hrtime_ms()
      T.same(run("slow"), { ok = true, status = "running", durationMs = json.null, error = json.null })
      T.ok(fs.hrtime_ms() - since < 3000)
      T.same({ task("slow").running, task("slow").lastRun }, { true, json.null })
      TaskRuns.WAIT_ALONE_MS = wait
      T.same(run("slow"), { ok = false, status = "skipped", durationMs = json.null, error = "Not run: it is still running" })
      -- Another one isn't held up by it
      T.same(run("clean-up").status, "ran")
      -- Nor does the scheduler start it meanwhile
      for i, scheduled in ipairs(Schedule.tasks()) do
        if scheduled.name == "slow" then T.same(Schedule.run_task(i).status, "skipped_overlap") end
      end
      fs.write_file(dir .. "/go-on", "")
      local deadline = fs.hrtime_ms() + 10000
      while task("slow").running and fs.hrtime_ms() < deadline do fs.sleep_ms(20) end
      T.same({ task("slow").running, task("slow").lastRun.status }, { false, "ran" })
      T.ok(task("slow").lastRun.durationMs > 300, "its own time, not the time somebody waited")
      T.same(run("slow").status, "ran")
      T.same(ran(), "slow\nclean-up\nslow\n")
    end)
    TaskRuns.WAIT_ALONE_MS = wait
    fs.write_file(dir .. "/go-on", "")
    if not ok then error(err, 0) end
  end)
end)

T.test("schedules/run: an app that takes longer to start than Studio waits: the task runs all the same", function()
  with_boot([[
  if arg and tostring(arg[0]):find("lynlua", 1, true) then require("lyn.util.fs").sleep_ms(900) end
  Schedule.call("late", function() require("lyn.util.fs").write_file(project.root .. "/ran", "x") end)
]], function(t, _, dir)
    local wait, studio = TaskRuns.WAIT_ALONE_MS, dir .. "/.lyn-cache/studio"
    local function requests()
      local n = 0
      for _, name in ipairs(fs.list_dir(studio)) do if name:find("^run%-%d+%-%x+%.%l+$") then n = n + 1 end end
      return n
    end
    local Process = require("lyn.util.process")
    local spawn, pid = Process.spawn, nil
    Process.spawn = function(...) pid = spawn(...) return pid end
    TaskRuns.WAIT_ALONE_MS = 100
    local ok, answer = pcall(S.studio, t, "schedules/run", { id = "0:late" })
    TaskRuns.WAIT_ALONE_MS, Process.spawn = wait, spawn
    T.ok(ok, answer)
    T.same({ answer:json().status, requests(), fs.is_file(dir .. "/ran") }, { "running", 2, false })
    local deadline = fs.hrtime_ms() + 15000
    while (requests() > 0 or not fs.is_file(dir .. "/ran")) and fs.hrtime_ms() < deadline do fs.sleep_ms(20) end
    T.same({ requests(), fs.is_file(dir .. "/ran") }, { 0, true }, "it ran, and left nothing behind")
    -- What is left of others goes with the next run: requests whose server and run are gone, locks nobody holds after a day
    local gone, me = spawn({ "/bin/sh", "-c", "exit 0" }), fs.getpid()
    while Process.exited(gone) == nil do fs.sleep_ms(5) end
    local left = {
      ["run-" .. gone .. "-aa.json"] = false,
      ["run-" .. gone .. "-ab.json"] = false, ["run-" .. gone .. "-ab.pid"] = false,
      ["run-" .. gone .. "-ac.json"] = true, ["run-" .. gone .. "-ac.pid"] = true,
      ["run-" .. me .. "-ad.json"] = true,
      ["run-now-ae.lock"] = false, ["run-now-af.lock"] = true, ["run-now-b0.lock"] = true,
      ["runs.json"] = true,
    }
    for name in pairs(left) do fs.write_file(studio .. "/" .. name, fs.read_file(studio .. "/" .. name) or "{}") end
    fs.write_file(studio .. "/run-" .. gone .. "-ab.pid", tostring(gone))
    fs.write_file(studio .. "/run-" .. gone .. "-ac.pid", tostring(me)) -- (its run goes on)
    fs.touch(studio .. "/run-now-ae.lock", os.time() - 90000)
    fs.touch(studio .. "/run-now-af.lock", os.time() - 90000)
    local held = fs.flock_try(studio .. "/run-now-af.lock")
    T.same(S.studio(t, "schedules/run", { id = "0:late" }):json().status, "ran")
    for _ = 1, 3 do -- (asked at the start of a run, when it may not have been over yet)
      if ffi.C.kill(pid, 0) == 0 then S.studio(t, "schedules/run", { id = "0:late" }) end
    end
    T.same(ffi.C.kill(pid, 0), -1, "the system was asked how the first one ended, so it isn't kept as a zombie")
    for name, stays in pairs(left) do T.same(fs.is_file(studio .. "/" .. name), stays, name) end
    fs.flock_unlock(held)
  end)
end)

T.test("schedules/run: a crash gives the lock back, also when a program that the task started goes on", function()
  with_tasks(function(_, _, run, ran, dir)
    local ok, err = pcall(function()
      for _ = 1, 2 do T.same(run("parts").error, "The task ended its process (exit code 4)") end
      local lock = fs.join(dir, ".lyn-cache", "schedule-locks", require("lyn.util.crypto").sha256("parts") .. ".lock")
      T.ok(fs.is_file(lock))
      -- One that didn't get the lock doesn't give back that of another
      local held = assert(fs.flock_try(lock))
      T.same({ run("parts").status, run("parts").status, fs.is_locked(lock) }, { "skipped", "skipped", true })
      fs.flock_unlock(held)
    end)
    for pid in ran():gmatch("parts (%d+)") do ffi.C.kill(tonumber(pid), 15) end
    if not ok then error(err, 0) end
  end)
end)

T.test("schedules/run: a second Run now of a task that may overlap is skipped too; the scheduler isn't in the way", function()
  with_tasks(function(t, task, run, ran, dir)
    T.same(task("clean-up").running, false)
    local held = assert(fs.flock_new(dir .. "/.lyn-cache/studio/run-now-" .. require("lyn.util.crypto").sha1("0:clean-up") .. ".lock"))
    T.same(run("clean-up"), { ok = false, status = "skipped", durationMs = json.null, error = "Not run: it is still running" })
    T.same(task("clean-up").lastRun, json.null, "a skip is no run")
    -- The scheduler runs it in the same minute as ever
    T.same(Schedule.run_task(1).status, "ok")
    fs.flock_unlock(held)
    T.same({ run("clean-up").status, run("clean-up").status }, { "ran", "ran" })
    T.same(ran(), "clean-up\nclean-up\nclean-up\n")
  end)
end)

T.test("schedules: a run is noted when another process has the lock for a moment, and not waited for long", function()
  S.with_project({}, function(dir)
    local store = ActivityStore.new(dir)
    store:renew()
    local key, sleep = ("a"):rep(40), fs.sleep_ms
    local function ended(status, held_ms)
      local held = assert(fs.flock_try(dir .. "/studio/schedule.lock"))
      local began = fs.hrtime_ms()
      fs.sleep_ms = function(ms)
        sleep(ms)
        if held and fs.hrtime_ms() - began >= held_ms then
          fs.flock_unlock(held)
          held = nil
        end
      end
      local ok, err = pcall(store.run_ended, store, store:run_started(key), status, 1, nil, { key })
      fs.sleep_ms = sleep
      if held then fs.flock_unlock(held) end
      T.ok(ok, err)
      return fs.hrtime_ms() - began
    end
    ended("ran", 200) -- (as on a busy computer)
    T.same(store:runs()[key].last.status, "ran")
    T.ok(ended("failed", 60000) < 2000, "half a second at most")
    T.same(store:runs()[key].last.status, "ran", "(then what it did isn't noted)")
  end)
end)

T.test("schedules: runs of `lynlua schedule:run`, a task that is gone, and a folder that can't be written", function()
  with_tasks(function(t, task, run, _, dir, app)
    S.studio(t, "schedules"):assert_ok() -- (Studio is in use)
    -- The scheduler's command: what is due now runs, also when an expression can't be read
    fs.write_file(dir .. "/app/boot.lua", "return function() Schedule.call('minutely', function() end) Schedule.call('odd', function() end).expression = 'x' Schedule.call('bad', function() error('boom') end) end\n")
    local command = Sockets.lynlua(dir, { "schedule:run" })
    T.ok(command.wait(20) ~= nil)
    T.contains(command.output(), "Ran 1 scheduled task(s), 2 failed")
    command.stop()
    Schedule.reset()
    Schedule.call("bad", function() end)
    Schedule.call("minutely", function() end)
    local tasks = S.studio(t, "schedules"):json().tasks
    T.same({ tasks[1].lastRun.status, tasks[1].lastRun.error:find("boom") ~= nil, tasks[2].lastRun.status }, { "failed", true, "ran" }, "by name, wherever it stands")

    -- A run of a task the app no longer has is forgotten with the next one
    local store = ActivityStore.new(app.project:cache_path())
    local other = ActivityStore.task_keys({ { name = "gone" } })[1]
    store:run_ended(store:run_started(other), "ran", 1, nil, { other })
    T.ok(store:runs()[other] ~= nil)
    local keys = ActivityStore.task_keys(Schedule.tasks())
    store:run_ended(store:run_started(keys[1]), "ran", 1.239, nil, keys)
    T.same({ store:runs()[other], store:runs()[keys[1]].last.durationMs }, { nil, 1.24 })

    -- Of two runs of a task the one that started last counts, whichever ends last
    local first = store:run_started(keys[1])
    fs.sleep_ms(3)
    local second = store:run_started(keys[1])
    store:run_ended(second, "failed", 1, "the later one", keys)
    store:run_ended(first, "ran", 9, nil, keys)
    T.same(store:runs()[keys[1]].last.error, "the later one")

    -- A result file that isn't one is passed over
    fs.write_file(dir .. "/.lyn-cache/studio/schedule.json", '{"' .. keys[1] .. '":{"at":5},"' .. keys[2] .. '":"x"}')
    T.same(S.studio(t, "schedules"):json().tasks[1].lastRun, json.null)
    fs.write_file(dir .. "/.lyn-cache/studio/schedule.json", "{{{")
    T.same(S.studio(t, "schedules"):json().tasks[1].lastRun, json.null)

    -- And where the cache folder isn't one: the task isn't run, and Studio says why
    fs.rm_rf(dir .. "/.lyn-cache/studio")
    fs.write_file(dir .. "/.lyn-cache/studio", "a file")
    local refused = S.studio(t, "schedules/run", { id = "0:bad" }):assert_ok():json()
    T.same(refused.status, "failed")
    T.contains(refused.error, "The task didn't run: the folder ")
    T.contains(refused.error, "/.lyn-cache/studio can't be written to")
    fs.remove(dir .. "/.lyn-cache/studio")
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- Sent Mail
-- ---------------------------------------------------------------------------------------------------------------

-- fn(t, dir, store) in an app whose mails are kept, as `lynlua serve` keeps them
local function with_mail(fn, code)
  with_boot(code, function(t, app, dir)
    ActivityStore.keep_in(app.project:cache_path())
    Mailer.watch(ActivityStore.note_mail)
    S.studio(t, "mail"):assert_ok()
    local ok, err = pcall(fn, t, dir, ActivityStore.new(app.project:cache_path()), app)
    ActivityStore.keep_in(nil)
    Mailer.watch(nil)
    if not ok then error(err, 0) end
  end)
end

local function message(subject)
  return Mailer.message():from("shop@x.example", "The Shop"):to("ann@x.example", "Ann"):subject(subject or "Hello"):text("Hi")
end

local function mails(t) return S.studio(t, "mail"):assert_ok():json().messages end

T.test("mail: what was sent, with everybody it went to", function()
  with_mail(function(t, dir)
    T.same(mails(t), {})
    local taken = {}
    Mailer.use_transport({ send = function(_, m) taken[#taken + 1] = m:to_mime() return { ok = true } end })
    Mailer.send(message("Your order </script>"):cc("bob@x.example"):bcc("eve@x.example", "Eve"):reply_to("help@x.example")
      :html("<p>Hi <b>Ann</b></p>"):header("X-Order", "7"):header("X-A", "é"):attach("bill.pdf", ("x"):rep(1234), "application/pdf"))
    local listed = mails(t)[1]
    T.same({ listed.to, listed.recipients, listed.subject, listed.transport, listed.status, listed.error },
      { { "Ann <ann@x.example>" }, 3, "Your order </script>", "custom", "sent", json.null })
    T.ok(math.abs(listed.sentAt - os.time()) <= 2)
    T.same(S.keys(listed), "error id recipients sentAt status subject to transport")
    local m = S.studio(t, "mail/message?id=" .. listed.id):assert_ok():json()
    T.same({ m.from, m.replyTo, m.cc, m.bcc, m.text, m.html, m.cut }, { "The Shop <shop@x.example>", "help@x.example", { "bob@x.example" }, { "Eve <eve@x.example>" },
      "Hi", "<p>Hi <b>Ann</b></p>", false })
    T.same(m.attachments, { { name = "bill.pdf", type = "application/pdf", bytes = 1234 } })
    local by = {}
    for _, h in ipairs(m.headers) do by[h.name] = h.value end
    T.same({ by["X-Order"], by["X-A"], by.Bcc, by.Subject }, { "7", "é", nil, nil })
    T.contains(taken[1], by["Message-ID"], "the one that was sent, not one made for Studio")
    -- Nobody else can read it
    local file = dir .. "/.lyn-cache/studio/mail/" .. m.id .. ".json"
    T.same({ bit.band(fs.stat(file).mode, 511), bit.band(fs.stat(fs.dirname(file)).mode, 511) }, { 384, 448 })
  end)
end)

T.test("mail/message: an id of the list and nothing else", function()
  with_mail(function(t, dir)
    fs.write_file(dir .. "/.env", "APP_KEY=x\n")
    Mailer.send(message())
    fs.write_file(dir .. "/.lyn-cache/studio/mail/junk.json", '{"subject":1}')
    fs.write_file(dir .. "/.lyn-cache/studio/mail/0broken.json", "{")
    T.same(#mails(t), 1, "files that aren't mails are passed over")
    local id = mails(t)[1].id
    for q, status in pairs({ [""] = 400, ["?id="] = 400, ["?id[]=x"] = 422, ["?id=../../.env"] = 404, ["?id=..%2F..%2F.env"] = 404, ["?id=" .. id .. ".json"] = 404,
      ["?id=junk"] = 404, ["?id=" .. id .. "%00"] = 404, ["?id=" .. id] = 200 }) do
      T.same(S.studio(t, "mail/message" .. q).status, status, q)
    end
    T.same(S.studio(t, "mail/message?id=x"):json().error, "This mail is no longer kept")
    T.same(S.studio(t, "mail/clear", {}):assert_ok():json(), { ok = true })
    T.same({ mails(t), S.studio(t, "mail/message?id=" .. id).status }, { {}, 404 })
  end)
end)

T.test("mail: one that fails, before the error goes on to the app; and what the transports are called", function()
  with_mail(function(t)
    Mailer.use_transport({ send = function() error("SMTP smtp://shop:S3cr/et@1@mail.example said no") end })
    T.contains(T.err(function() Mailer.send(message("lost")) end), "said no")
    local m = mails(t)[1]
    T.same({ m.subject, m.status, m.transport }, { "lost", "failed", "custom" })
    T.contains(m.error, "@mail.example said no")
    T.ok(not m.error:find("S3cr", 1, true), m.error)
    for answer, why in pairs({ [{ ok = false, error = "mailbox full" }] = "mailbox full", [{ ok = false }] = "The mail wasn't sent" }) do
      Mailer.use_transport({ send = function() return answer end })
      Mailer.send(message())
      T.same({ mails(t)[1].status, mails(t)[1].error }, { "failed", why })
    end

    local function sender() return { status = 200, body = "{}" } end
    local Own = { __name = "shop.pigeon" }
    Own.__index = Own
    function Own:send() return true end
    for name, use in pairs({
      ["log logged"] = function() Mailer.use_log({ logger = function() end }) end,
      ["memory logged"] = function() Mailer.use_transport(Transports.ArrayTransport.new()) end,
      ["resend sent"] = function() Mailer.use_resend("key", { sender = sender }) end,
      ["postmark sent"] = function() Mailer.use_postmark("key", { sender = sender }) end,
      ["mailgun sent"] = function() Mailer.use_mailgun("key", "mg.x.example", { sender = sender }) end,
      ["shop.pigeon sent"] = function() Mailer.use_transport(setmetatable({}, Own)) end,
    }) do
      use()
      Mailer.send(message(name))
      m = mails(t)[1]
      T.same(m.transport .. " " .. m.status, name)
    end
    -- What a test helper took, and what never got to the transport, isn't mail
    local before = #mails(t)
    Mailer.fake()
    Mailer.send(message("faked"))
    T.err(function() Mailer.send(Mailer.message():from("no address"):to("x@x.example"):subject("bad")) end)
    T.same(#mails(t), before)
  end)
end)

T.test("mail: at most 50, of 24 hours and 8 MiB, each text up to its limit", function()
  with_mail(function(t, dir, store)
    Mailer.use_transport({ send = function() return true end })
    for i = 1, 55 do Mailer.send(message("mail " .. i)) end
    local list = mails(t)
    T.same({ #list, list[1].subject, list[50].subject }, { 50, "mail 55", "mail 6" })
    T.same(#fs.list_dir(dir .. "/.lyn-cache/studio/mail"), 50)
    S.studio(t, "mail/clear", {})

    local long = message(("s"):rep(1500)):html(("é"):rep(150 * 1024)):text(("t"):rep(256 * 1024))
    for i = 1, 150 do long:to("u" .. i .. "@x.example") end
    Mailer.send(long)
    local m = S.studio(t, "mail/message?id=" .. mails(t)[1].id):json()
    T.same({ m.cut, #m.html, m.html:sub(-3), #m.text, #m.to, m.recipients }, { true, 256 * 1024 + 3, "…", 256 * 1024, 100, 151 })
    T.same(m.subject, ("s"):rep(1000) .. "…")
    T.ok(str.utf8_valid(m.html))

    -- 12 MB that aren't UTF-8 neither stop the mail nor fill the folder
    local since = os.clock()
    Mailer.send(message("bytes"):text(("\255\254x\0"):rep(3 * 1024 * 1024)))
    T.ok(os.clock() - since < 5)
    m = S.studio(t, "mail/message?id=" .. mails(t)[1].id):assert_ok():json()
    T.same({ m.subject, m.cut, str.utf8_valid(m.text) }, { "bytes", true, true })
    T.ok(#m.text < 1200000)

    -- The oldest go when the files are more than 8 MiB
    for i = 1, 40 do Mailer.send(message("big " .. i):text(("x"):rep(250 * 1024))) end
    list = mails(t)
    T.ok(#list > 25 and #list < 40, #list)
    T.same(list[1].subject, "big 40")

    -- And after a day
    S.studio(t, "mail/clear", {})
    store:add_mail(message("yesterday"), "log", "logged", fs.hrtime_ms() - 86400000 - 1000)
    store:add_mail(message("today"), "log", "logged", fs.hrtime_ms() - 86400000 + 60000)
    T.same({ #mails(t), mails(t)[1].subject }, { 1, "today" })
    local tmp = dir .. "/.lyn-cache/studio/mail/x.json.1.tmp"
    fs.write_file(tmp, "half")
    mails(t)
    T.ok(fs.is_file(tmp), "somebody writes it now")
    fs.touch(tmp, os.time() - 120)
    mails(t)
    T.ok(not fs.exists(tmp))
  end)
end)

T.test("mail: nothing is kept in production, elsewhere, when Studio isn't used any more, or in a test", function()
  with_mail(function(t, dir, store)
    Mailer.use_transport({ send = function() return true end })
    local on = dir .. "/.lyn-cache/studio/on.json"
    local function count() return #fs.list_dir(dir .. "/.lyn-cache/studio/mail") end
    Mailer.send(message())
    T.same(count(), 1)
    S.with_env({ APP_ENV = "production" }, function()
      local on = dir .. "/.lyn-cache/studio/on.json"
      local kept = fs.read_file(on)
      fs.write_file(on, "{}")
      ActivityStore.new(dir .. "/.lyn-cache"):renew()
      T.same(fs.read_file(on), "{}", "nor is it said that Studio is in use")
      fs.write_file(on, kept)
      Mailer.send(message())
      store:renew()
      T.same(ActivityStore.keeping(), nil)
    end)
    T.same(count(), 1)
    local said = json.decode(fs.read_file(on))
    T.same({ said.machine, math.abs(said["until"] - os.time() - 86400) < 5 }, { fs.host_name(), true })
    fs.write_file(on, json.encode({ machine = "another", ["until"] = os.time() + 1000 }))
    Mailer.send(message())
    T.same(count(), 1, "another computer: nothing kept, nothing deleted")
    for _, broken in ipairs({ "{", "[]", '{"machine":"' .. fs.host_name() .. '","until":"later"}' }) do
      fs.write_file(on, broken)
      T.same(ActivityStore.keeping(), nil, broken)
    end
    fs.write_file(on, json.encode({ machine = fs.host_name(), ["until"] = os.time() - 1 }))
    Mailer.send(message())
    T.same(count(), 0, "the time is over: those that are there go")
    -- The next look at Studio starts it again
    S.studio(t, "overview"):assert_ok()
    Mailer.send(message())
    T.same(count(), 1)
    ActivityStore.keep_in(nil)
    Mailer.send(message())
    T.same(count(), 1, "a process that isn't one of lynlua's")
  end)
end)

T.test("mail: the app doesn't notice a folder that can't be written, or is somebody else's", function()
  with_mail(function(t, dir)
    local sent = 0
    Mailer.use_transport({ send = function() sent = sent + 1 return true end })
    local studio = dir .. "/.lyn-cache/studio"
    fs.rm_rf(studio)
    fs.mkdir_p(dir .. "/elsewhere")
    ffi.C.symlink(dir .. "/elsewhere", studio)
    Mailer.send(message())
    T.same({ sent, fs.list_dir(dir .. "/elsewhere") }, { 1, {} }, "a link isn't followed")
    fs.remove(studio)
    fs.write_file(studio, "a file")
    Mailer.send(message())
    T.same({ sent, mails(t) }, { 2, {} })
    T.same(S.studio(t, "mail/clear", {}).status, 200)
    fs.remove(studio)
    S.studio(t, "mail"):assert_ok()
    fs.chmod(studio, 320) -- 0500
    Mailer.send(message())
    T.same(sent, 3)
    fs.chmod(studio, 448)
  end)
end)

T.test("mail: sent by a worker, there after a restart; and `lynlua serve` keeps and serves it", function()
  with_boot([[
    Mailer.use_log({ path = project.root .. "/mails.log" })
    Live.channel("news", true)
    local fs = require("lyn.util.fs")
    Schedule.call("waits", function() while fs.is_dir(project.root) and not fs.is_file(project.root .. "/go-on") do fs.sleep_ms(20) end end)
    Schedule.call("report", function() Mailer.send(Mailer.message():from("a@x.example"):to("boss@x.example"):subject("Report")) end)
  ]], function(t, app, dir)
    app.project:boot()
    S.studio(t, "mail"):assert_ok()
    Mailer.queue(message("From the queue"))
    local worker = Sockets.lynlua(dir, { "queue:work", "--once" })
    T.ok(worker.wait(20) ~= nil)
    T.contains(worker.output(), "Processed 1 job")
    worker.stop()
    local m = mails(t)[1]
    T.same({ m and m.subject, m and m.transport, m and m.status }, { "From the queue", "log", "logged" })

    local port = Sockets.free_port()
    local server = Sockets.lynlua(dir, { "serve", "--port=" .. port }, { port = port })
    local ok, err = pcall(function()
      local function ask(method_and_path, body)
        local said = assert(Sockets.exchange("127.0.0.1", port, method_and_path .. " HTTP/1.1\r\nHost: localhost:" .. port .. "\r\nX-Lyn-Studio: 1\r\n"
          .. (body and "Content-Type: application/json\r\nContent-Length: " .. #body .. "\r\n" or "") .. "Connection: close\r\n\r\n" .. (body or ""), 30))
        return (json.decode(said:match("\r\n\r\n(.*)$"), { null_value = json.null })), said
      end
      local list, said = ask("GET /_lyn/studio/api/mail")
      T.same({ #list.messages, list.scope }, { 1, "shared" })
      T.contains(said, "Cache-Control: no-store")
      T.same(ask("POST /_lyn/studio/api/schedules/run", '{"id":"1:report"}').status, "ran")
      T.same(ask("GET /_lyn/studio/api/mail").messages[1].subject, "Report")
      T.same(ask("GET /_lyn/studio/api/schedules").tasks[2].lastRun.status, "ran")
      -- A slow task: the server goes on answering, another task runs, and the same one is skipped
      local function run(id)
        local body = '{"id":"' .. id .. '"}'
        return assert(Sockets.open("127.0.0.1", port, "POST /_lyn/studio/api/schedules/run HTTP/1.1\r\nHost: localhost:" .. port
          .. "\r\nX-Lyn-Studio: 1\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: " .. #body .. "\r\n\r\n" .. body))
      end
      local first, second = run("0:waits"), run("0:waits")
      T.contains(run("1:report").read(20), '"status":"ran"')
      T.contains(select(2, ask("GET /")), "<p>home</p>")
      T.same(ask("GET /_lyn/studio/api/schedules").tasks[1].running, true)
      local quick = first
      local deadline = fs.hrtime_ms() + 20000
      while first.read(0.05) == "" and second.read(0.05) == "" and fs.hrtime_ms() < deadline do end
      if second.read(0) ~= "" then quick = second end
      T.contains(quick.read(5), "Not run: it is still running")
      fs.write_file(dir .. "/go-on", "")
      T.contains((quick == first and second or first).read(20), '"status":"ran"')
      first.close() second.close()
      -- How many pages follow a channel: this server holds them all
      T.same(ask("GET /_lyn/studio/api/live").channels[1].subscribers, 0)
      local page = assert(Sockets.open("127.0.0.1", port, "GET /_lyn/live?channels=news HTTP/1.1\r\nHost: localhost:" .. port .. "\r\nAccept: text/event-stream\r\n\r\n"))
      T.contains(page.read(5, ": cursor"), "200 OK")
      T.same(ask("GET /_lyn/studio/api/live").channels[1].subscribers, 1)
      ask("POST /_lyn/studio/api/live/send", '{"channel":"news","payload":"{\\"n\\":9007199254740993}"}')
      T.contains(page.read(5, "9007199254740993"), '{"n":9007199254740993}')
      page.close()
      local left
      deadline = fs.hrtime_ms() + 5000
      repeat left = ask("GET /_lyn/studio/api/live").channels[1].subscribers until left == 0 or fs.hrtime_ms() > deadline
      T.same(left, 0)
    end)
    local said = server.output()
    server.stop()
    if not ok then error(tostring(err) .. "\n" .. said, 0) end
  end, '{ "bootstrap": "app/boot.lua", "database": "app.sqlite" }')
end)
