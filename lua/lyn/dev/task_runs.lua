-- Lyn Studio's Schedules page: the scheduled tasks with what is known of their runs, and Run now.
--
-- Run now starts `lynlua schedule:run` for one task, a process of its own: the task runs as it does from the scheduler
-- (nobody is signed in, there is no request), one that ends its process or crashes doesn't take the dev server along,
-- and a long one goes on when Studio has stopped waiting.
local ActivityStore = require("lyn.dev.activity_store")

local Mask = require("lyn.dev.mask")
local Process = require("lyn.util.process")
local Schedule = require("lyn.schedule.schedule")
local crypto = require("lyn.util.crypto")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}

-- How long Studio waits for the end. The dev server is one process: while it waits itself, nobody else is answered. A
-- copy of it (dev_server's answer_apart) holds nobody up.
M.WAIT_MS = 30000
M.WAIT_ALONE_MS = 3000

local STILL_RUNNING = "Not run: it is still running"

local function or_null(v) if v == nil then return json.null end return v end

-- Where the scheduler of `lynlua schedule:work` has its locks, so that both see the same ones
function M.use_locks_of(project) Schedule.use_lock_directory(fs.join(project:cache_path(), "schedule-locks")) end

-- What schedules/run takes: the task's position and name, so that the id of a task that was moved or renamed since finds
-- nothing rather than another one.
local function id_of(index, task) return index - 1 .. ":" .. str.utf8_sanitize(task.name) end

-- The position of the task with this id, or nil
function M.find(id)
  for i, task in ipairs(Schedule.tasks()) do
    if id_of(i, task) == id then return i end
  end
  return nil
end

function M.list(project, store)
  M.use_locks_of(project)
  local tasks, runs, out = Schedule.tasks(), store:runs(), json.array({})
  local keys = ActivityStore.task_keys(tasks)
  for i, task in ipairs(tasks) do
    local problem = task:problem()
    local zone = task.tz or Schedule.timezone() or fs.getenv("TZ")
    local lock, known = Schedule.lock_file(task), runs[keys[i]] or {}
    out[i] = {
      id = id_of(i, task),
      name = task.name,
      description = task.description ~= "" and task.description or json.null,
      expression = tostring(task.expression),
      timezone = zone and zone ~= "" and zone:gsub("^:", "") or json.null, -- null: this computer's local time
      problem = problem and Mask.message(problem) or json.null,
      nextRun = not problem and or_null(task:next_run()) or json.null,
      running = known.running == true or (lock ~= nil and fs.is_locked(lock) == true),
      lastRun = or_null(known.last),
    }
  end
  return out
end

local function failed(why) return { ok = false, status = "failed", durationMs = json.null, error = why } end

-- lynlua itself, from where this file is
local function command()
  local here = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("lua/lyn/dev/task_runs%.lua$", "")
  return fs.join(fs.realpath(here ~= "" and here or ".") or here, "bin", "lynlua")
end

-- Processes nobody waited for to the end: asked again at the next run, so that the system can forget them
local left = {}
local function forget_ended()
  for pid in pairs(left) do
    if Process.exited(pid) then left[pid] = nil end
  end
end

-- What runs that never came to their end have left of themselves: a request goes when neither the server that wrote it
-- (its process id is in the name) nor the run it started (in the .pid file) is there any more. Locks nobody holds, and
-- what else is a day old, go too.
local function sweep(dir)
  for _, name in ipairs(fs.list_dir(dir)) do
    local file = fs.join(dir, name)
    local server, run = name:match("^run%-(%d+)%-(%x+)%.json$")
    if server and not Process.is_running(tonumber(server)) then
      local started = fs.join(dir, "run-" .. server .. "-" .. run .. ".pid")
      if not Process.is_running(tonumber(fs.read_file(started) or "") or 0) then
        fs.remove(file)
        fs.remove(started)
      end
    elseif name:find("^run%-[%w-]+%.%l+$") then
      local st = fs.stat(file)
      if st and st.mtime < os.time() - 86400 and fs.is_locked(file) ~= true then fs.remove(file) end
    end
  end
end

-- Runs the task and waits for its end, but not for longer than wait_ms
function M.run(project, id, wait_ms)
  forget_ended()
  -- The id goes in a file and the result comes back in it: a name can have characters a command line can't
  local dir = fs.join(project:cache_path(), "studio")
  if not fs.own_folder(dir) then return failed("The task didn't run: the folder " .. dir .. " can't be written to") end
  sweep(dir)
  local file = fs.join(dir, "run-" .. fs.getpid() .. "-" .. crypto.random_hex(12) .. ".json")
  local pid_file = file:gsub("%.json$", ".pid")
  local till = fs.hrtime_ms() + wait_ms
  local written, why = fs.write_new_file(file, json.encode({ id = id, ["until"] = till }), fs.PRIVATE_FILE_MODE)
  if not written then return failed("The task didn't run: " .. why) end
  io.stdout:flush() -- (what the task prints goes to the server's log, after what is there)
  local started, pid = pcall(Process.spawn, { Process.luajit(), command(), "schedule:run", "--dir=" .. project.root, "--studio=" .. file })
  if not started then
    fs.remove(file)
    return failed("The task didn't run: " .. Mask.message(pid))
  end
  fs.write_private(pid_file, tostring(pid))
  local code
  repeat
    code = Process.exited(pid)
    if not code then fs.sleep_ms(10) end
  until code or fs.hrtime_ms() > till
  local result = json.decode(fs.read_file(file) or "", { null_value = json.null })
  local ended = type(result) == "table" and result.status
  -- (one that goes on may not have read it yet, when the app is slow to start: it deletes the file itself)
  if code or ended then
    fs.remove(file)
    fs.remove(pid_file)
  end
  if not code then left[pid] = true end
  if ended then return result end
  if not code then return { ok = true, status = "running", durationMs = json.null, error = json.null } end
  return failed("The task ended its process (" .. (code > 128 and "signal " .. code - 128 or "exit code " .. code) .. ")")
end

-- What the process of run() does, after app/boot.lua has registered the tasks
function M.child(project, file)
  local request = json.decode(fs.read_file(file) or "")
  request = type(request) == "table" and request or {}
  local id = request.id
  local function answer(result)
    if fs.hrtime_ms() > (tonumber(request["until"]) or 0) then -- nobody waits for it
      fs.remove((file:gsub("%.json$", ".pid")))
      return fs.remove(file)
    end
    local f = io.open(file, "r+b") -- (not made again when Studio has stopped waiting and deleted it)
    if not f then return end
    local text = json.encode(result)
    text = text .. (" "):rep(f:seek("end") - #text) -- over the request, which may have been longer
    f:seek("set")
    f:write(text)
    f:close()
  end
  local index = M.find(id)
  if not index then
    return answer(failed("`lynlua schedule:run` doesn't know this task: register it in the file that \"bootstrap\" in lyn.json names"))
  end
  -- One Run now of a task at a time, also of a task that may overlap: a second click is a mistake
  local lock_file = fs.join(project:cache_path(), "studio", "run-now-" .. crypto.sha1(id) .. ".lock")
  local lock, impossible = fs.flock_try(lock_file)
  if impossible then return answer(failed("The task didn't run: can't open the lock file " .. lock_file)) end
  local result = lock and Schedule.run_task(index) or { status = "skipped_overlap" }
  if lock then fs.flock_unlock(lock) end -- (before the answer: a quick second click finds it free)
  if result.status == "ok" then
    answer({ ok = true, status = "ran", durationMs = math.floor(result.duration_ms * 100 + 0.5) / 100, error = json.null })
  elseif result.status == "error" then
    answer({ ok = false, status = "failed", durationMs = math.floor(result.duration_ms * 100 + 0.5) / 100,
      error = ActivityStore.reason(result.error) })
  else
    answer({ ok = false, status = "skipped", durationMs = json.null, error = STILL_RUNNING })
  end
end

return M
