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
