-- schedule:work: the loop, what it does after a slow task, and the real command.
local T = require("harness")
local Schedule = require("lyn.schedule.schedule")
local fs = require("lyn.util.fs")

-- Runs the loop on a clock of our own until it passes `until_ts`.
local function loop(start, until_ts, on_run)
  local clock = start
  local seen = {}
  Schedule.work({
    now = function() return clock end,
    sleep_ms = function(ms) T.ok(ms > 0 and ms <= 5000, "sleeps " .. ms); clock = clock + math.ceil(ms / 1000) end,
    stop = function() return clock >= until_ts end,
    report = function(results, minute)
      for _, r in ipairs(results) do seen[#seen + 1] = r.name .. "@" .. (minute - start) .. ":" .. r.status end
      if on_run then clock = on_run(clock, minute - start) or clock end
    end,
  })
  return table.concat(seen, " ")
end

local T0 = 1774746000 - 1774746000 % 3600 -- a full hour

T.test("schedule:work runs each minute once and survives a failing task", function()
  Schedule.reset()
  Schedule.timezone("UTC")
  Schedule.call("tick", function() end)
  Schedule.call("bad", function() error("boom") end):cron("1 * * * *")
  T.eq(loop(T0, T0 + 180), "tick@0:ok tick@60:ok bad@60:error tick@120:ok")
  Schedule.reset()
end)

T.test("a lock that can't be made is that task's failure, and the others run", function()
  local file = os.tmpname() -- a file, so no lock can be made in it
  Schedule.reset()
  Schedule.use_lock_directory(file)
  local ran = {}
  Schedule.call("first", function() ran[#ran + 1] = "first" end)
  Schedule.call("lock", function() ran[#ran + 1] = "lock" end):without_overlapping()
  Schedule.call("last", function() ran[#ran + 1] = "last" end)
  local results = Schedule.run_due(T0)
  T.same(ran, { "first", "last" })
  T.same({ results[1].status, results[2].status, results[3].status }, { "ok", "error", "ok" })
  T.contains(results[2].error, "Can't open the lock file")
  Schedule.reset()
  fs.remove(file)
end)

T.test("schedule:work catches up once after slow tasks, and not on a whole night", function()
  Schedule.reset()
  Schedule.timezone("UTC")
  Schedule.call("tick", function() end)
  Schedule.call("at2", function() end):cron("2 * * * *")
  -- The first minute's tasks take until 4:30: at2 was due at minute 2 and must still run
  local got = loop(T0, T0 + 300, function(clock, at) if at == 0 then return T0 + 270 end end)
  T.eq(got, "tick@0:ok tick@240:ok at2@240:ok")
  -- Asleep for 8 hours: the task of 7 hours ago stays missed, each task runs once
  Schedule.reset()
  Schedule.timezone("UTC")
  Schedule.call("early", function() end):cron("30 " .. (tonumber(os.date("!%H", T0)) + 1) % 24 .. " * * *")
  Schedule.call("hourly", function() end):hourly()
  got = loop(T0, T0 + 8 * 3600 + 60, function(clock, at) if at == 0 then return T0 + 8 * 3600 end end)
  T.eq(got, "hourly@0:ok hourly@28800:ok")
  Schedule.reset()
end)

T.test("schedule:work as a command: runs at once, finishes its task on SIGTERM", function()
  local dir = fs.mkdtemp("lyn-schedwork")
  fs.write_file(dir .. "/lyn.json", '{ "source": ["app"], "bootstrap": "bootstrap.lua" }')
  fs.mkdir_p(dir .. "/app")
  fs.write_file(dir .. "/bootstrap.lua", [[
local fs = require("lyn.util.fs")
return function(project)
  Schedule.call("slow", function()
    fs.write_file(project.root .. "/started", "1")
    fs.sleep_ms(700)
    fs.write_file(project.root .. "/finished", "1")
  end)
end]])
  local p = io.popen("cd '" .. dir .. "' && { '" .. T.root .. "/bin/lynlua' schedule:work > out.txt 2>&1 & echo $!; }")
  local pid = tonumber(p:read("*l"))
  p:close()
  local function wait_for(cond, ms)
    local till = fs.hrtime_ms() + ms
    while not cond() and fs.hrtime_ms() < till do fs.sleep_ms(20) end
    return cond()
  end
  local function alive()
    -- 0 or true, by how this LuaJIT was built (Ubuntu's has the Lua 5.2 extensions)
    local code = os.execute("kill -0 " .. pid .. " 2>/dev/null")
    return code == 0 or code == true
  end
  T.ok(wait_for(function() return fs.is_file(dir .. "/started") end, 8000), "started: " .. tostring(fs.read_file(dir .. "/out.txt")))
  os.execute("kill -TERM " .. pid)
  T.ok(wait_for(function() return not alive() end, 8000), "stopped")
  T.ok(fs.is_file(dir .. "/finished"), "the running task finished first")
  T.contains(fs.read_file(dir .. "/out.txt"), "Running 1 scheduled task(s)")
  fs.rm_rf(dir)
end)

T.test("cron: 7 is Sunday, alone and in lists, ranges and steps", function()
  local Cron = require("lyn.schedule.cron_expression")
  local sunday = 1774742400 - (tonumber(os.date("!%w", 1774742400)) * 86400) -- (a midnight in UTC)
  local function days(field)
    local out = {}
    for day = 0, 6 do if Cron.parse("0 0 * * " .. field):is_due(sunday + day * 86400, "UTC") then out[#out + 1] = day end end
    return table.concat(out)
  end
  for field, want in pairs({ ["7"] = "0", ["0"] = "0", ["0,7"] = "0", ["7-7"] = "0", ["5-7"] = "056", ["1-7/2"] = "0135", ["1-7"] = "0123456", ["0-7"] = "0123456",
    ["*"] = "0123456", ["*/2"] = "0246", ["6,7"] = "06", ["5/2"] = "05", ["3"] = "3" }) do
    T.same(days(field), want, field)
  end
end)

T.test("a schedule that can't be read stops neither the app nor the other tasks, and says what is wrong", function()
  Schedule.reset()
  local ran = {}
  local function add(name) return Schedule.call(name, function() ran[#ran + 1] = name end) end
  local WRONG = {
    ["not a cron"] = "must have 5 fields", ["5/ * * * *"] = "can't read '5/'", ["1-5/ * * * *"] = "can't read '1-5/'", [", * * * *"] = "can't read ''",
    ["1,,2 * * * *"] = "can't read ''", ["1/2/3 * * * *"] = "can't read '1/2/3'", ["*/0 * * * *"] = "a step of nothing in '*/0'",
    ["60 * * * *"] = "out of range: '60'", ["* * 0 * *"] = "out of range: '0'", ["* * * * 8"] = "out of range: '8'", ["9-5 * * * *"] = "out of range: '9-5'",
    ["a-5 * * * *"] = "no range of numbers: 'a-5'", ["0x5 * * * *"] = "not a number: '0x5'", ["1e1 * * * *"] = "not a number: '1e1'",
  }
  local n = 0
  for expression, why in pairs(WRONG) do
    n = n + 1
    local task = add(expression):cron(expression)
    T.contains(task:problem(), why)
    T.same(task.expression, expression)
    T.err(function() task:next_run() end, why)
  end
  for _, time in ipairs({ "25:00", "noon", "09:00:00", "-1:00", "12:60", "7:5", "", " 7:00" }) do
    n = n + 1
    T.same(add(time):daily(time):problem(), "'" .. time .. "' isn't a time of the day (HH:MM, 00:00 to 23:59)")
  end
  for _, zone in ipairs({ "Mars/Olympus", "../../etc/hosts", "Europe", "x\ny", 7 }) do
    n = n + 1
    T.contains(add("zone"):timezone(zone):problem(), "isn't a time zone this computer knows")
  end
  add("fine"):daily("7:05")
  for _, zone in ipairs({ "UTC", "Europe/Berlin", ":America/New_York", "CET-1CEST", "<+03>-3" }) do T.same(add(zone):timezone(zone):problem(), nil, zone) end
  T.same(add("mended"):daily("25:00"):cron("oops"):cron("0 5 * * *"):timezone("Mars"):timezone("UTC"):problem(), nil)
  local at = 1774742700 - (1774742700 % 86400) + 5 * 3600 -- 05:00 UTC
  local failed, ok = 0, 0
  for _, r in ipairs(Schedule.run_due(at)) do if r.status == "error" then failed = failed + 1 else ok = ok + 1 end end
  T.same({ failed, ok >= 6, ran[#ran] }, { n, true, "mended" })
  -- The zone of the whole schedule can be wrong too
  Schedule.reset()
  Schedule.timezone("Mars")
  T.contains(add("any"):problem(), "'Mars'")
  T.same(add("own"):timezone("UTC"):problem(), nil)
  Schedule.reset()
end)

T.test("a run gives its lock back before it shows as ended, once", function()
  Schedule.reset()
  local dir = fs.mkdtemp("lyn-lock")
  Schedule.use_lock_directory(dir)
  local task = Schedule.call("slow", function() end):without_overlapping()
  local seen = {}
  Schedule.watch(function()
    return function(how) seen[#seen + 1] = how .. ":" .. tostring(fs.is_locked(Schedule.lock_file(task))) end
  end)
  T.same(Schedule.run_task(1).status, "ok")
  task.fn = function() seen[#seen + 1] = "locked:" .. tostring(fs.is_locked(Schedule.lock_file(task))) error("no") end
  T.same(Schedule.run_task(1).status, "error")
  Schedule.watch(nil)
  T.same(seen, { "ran:false", "locked:true", "failed:false" })
  Schedule.reset()
end)

T.test("the app starts with a mistake in its schedule, and `lynlua schedule:list` and `schedule:run` tell", function()
  local Sockets = require("sockets")
  local dir = fs.realpath(fs.mkdtemp("lyn-schedule"))
  fs.write_file(dir .. "/lyn.json", '{ "name": "Test app", "database": "app.sqlite" }')
  fs.write_file(dir .. "/app/boot.lua", 'Schedule.call("wrong", function() end):daily("25:00")\nSchedule.call("right", function() print("it ran") end)\n')
  local function run(...)
    local program = Sockets.lynlua(dir, { ... })
    local code = program.wait(20)
    local out = program.output()
    program.stop()
    return code, out
  end
  local code, out = run("schedule:list")
  T.same(code, 0, out)
  T.contains(out, "25:00           wrong \n    Never runs: '25:00' isn't a time of the day")
  code, out = run("schedule:run")
  T.same(code, 1)
  T.contains(out, "it ran")
  T.contains(out, "Scheduled task 'wrong' failed: '25:00' isn't a time of the day")
  T.same(run("migrate"), 0)
end)

T.test("the next run is the first minute that is due, also where the clocks change", function()
  local Cron = require("lyn.schedule.cron_expression")
  -- 2026: the days around the changes in New York (8 March, 1 November) and on Lord Howe (half an hour, 5 April, 4 October)
  for zone, starts in pairs({ ["America/New_York"] = { 1772841600, 1793404800 }, ["Australia/Lord_Howe"] = { 1775217600, 1790942400 } }) do
    Cron.with_zone(zone, function()
      for _, expression in ipairs({ "30 2 * * *", "45 1 * * *", "15 2 * * 7", "*/20 1-2 * * *" }) do
        local cron = Cron.parse(expression)
        for _, from in ipairs(starts) do
          for _ = 1, 3 do
            local minute = from + 60
            while not cron:is_due(minute) and minute < from + 15 * 86400 do minute = minute + 60 end
            T.eq(cron:next_run_date(from), minute, zone .. " " .. expression)
            from = minute
          end
        end
      end
    end)
  end
end)
