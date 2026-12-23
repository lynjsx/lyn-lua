-- Cron Task Scheduler with fluent Task builder and flock-backed without_overlapping() guard.
local CronExpression = require("lyn.schedule.cron_expression")
local Db = require("lyn.db.db")
local fs = require("lyn.util.fs")
local crypto = require("lyn.util.crypto")

local M = {}

local Task = {}
Task.__index = Task

function Task.new(name, fn)
  return setmetatable({
    name = name,
    fn = fn,
    expression = "* * * * *",
    no_overlap = false,
    description = "",
  }, Task)
end

function Task:cron(expr)
  CronExpression.parse(expr)
  self.expression = expr
  return self
end
function Task:every_minute() return self:cron("* * * * *") end
function Task:every_five_minutes() return self:cron("*/5 * * * *") end
function Task:hourly() return self:cron("0 * * * *") end
function Task:daily(hhmm)
  local h, m = (hhmm or "00:00"):match("^(%d+):(%d+)$")
  return self:cron((tonumber(m) or 0) .. " " .. (tonumber(h) or 0) .. " * * *")
end
function Task:weekly() return self:cron("0 0 * * 0") end
function Task:monthly() return self:cron("0 0 1 * *") end
function Task:without_overlapping() self.no_overlap = true; return self end
function Task:describe(d) self.description = tostring(d or ""); return self end
local zone = nil -- IANA zone for due-time evaluation (nil: LYN_SCHEDULE_TZ, else the process zone)

function M.timezone(tz)
  if tz ~= nil then zone = tz ~= "" and tz or nil end
  return zone or fs.getenv("LYN_SCHEDULE_TZ")
end

function Task:is_due(ts) return CronExpression.parse(self.expression):is_due(ts, self.tz or M.timezone()) end
function Task:next_run(ts) return CronExpression.parse(self.expression):next_run_date(ts, self.tz or M.timezone()) end
function Task:timezone(tz) self.tz = tz; return self end

local tasks = {}
-- Overlap locks: a private 0700 directory (not a shared, predictable /tmp path). The CLI points this at the
-- project cache; otherwise a fresh per-process temp dir is created on first use.
local lock_dir = nil

function M.use_lock_directory(dir)
  lock_dir = dir
end

local function get_lock_dir()
  if not lock_dir then lock_dir = fs.mkdtemp("lyn-schedule-locks") end
  return lock_dir
end

function M.call(name, fn)
  local t = Task.new(name, fn)
  tasks[#tasks + 1] = t
  return t
end

function M.job(job_name, payload, opts)
  local Queue = require("lyn.queue.queue")
  return M.call("job:" .. job_name, function()
    return Queue.dispatch(job_name, payload, opts)
  end)
end

function M.tasks()
  return tasks
end

local function due_between(task, from, to)
  for minute = to, from, -60 do
    if task:is_due(minute) then return true end
  end
  return false
end

local watcher = nil

-- fn(tasks, index) is called before each task runs, and what it returns after it: fn("ran" | "failed", time in ms, error).
-- nil: nobody watches. The workers note each task's last run for Lyn Studio this way (lyn.dev.activity_store).
function M.watch(fn) watcher = fn end

-- The file that is locked while a task without_overlapping() runs; nil for one that may overlap
function M.lock_file(task)
  return task.no_overlap and fs.join(get_lock_dir(), crypto.sha256(task.name) .. ".lock") or nil
end

-- Runs a task now, due or not, unless another run of it holds its lock. Returns { name, status = "ok" | "error" |
-- "skipped_overlap", result, error, duration_ms }. A transaction it leaves open is rolled back: the next task would write
-- into it.
function M.run_task(index)
  local task = tasks[index]
  local lock = M.lock_file(task)
  local fd
  if lock then
    fs.mkdir_private(fs.dirname(lock))
    local impossible
    fd, impossible = fs.flock_try(lock)
    if impossible then -- (not "it is still running", which would hide it for ever)
      return { name = task.name, status = "error", error = "Can't open the lock file " .. lock, duration_ms = 0 }
    end
    if not fd then return { name = task.name, status = "skipped_overlap" } end
  end
  local before = Db.open_transactions()
  local noted, done = pcall(watcher or function() end, tasks, index)
  local started = fs.hrtime_ms()
  local ok, res = pcall(task.fn)
  local took = fs.hrtime_ms() - started
  Db.rollback_leftover(before)
  if noted and done then pcall(done, ok and "ran" or "failed", took, not ok and res or nil) end
  if fd then fs.flock_unlock(fd) end
  return { name = task.name, status = ok and "ok" or "error", result = ok and res or nil,
    error = not ok and (res == nil and "The task failed" or tostring(res)) or nil, duration_ms = took }
end

-- Runs the tasks due in the minute of `ts` (default: now). With `since`, also those that were due in an earlier
-- minute from `since` on, each once. One whose expression can't be read fails, and the others run.
function M.run_due(ts, since)
  ts = ts or os.time()
  local ran = {}
  for i, t in ipairs(tasks) do
    local readable, due = pcall(due_between, t, since or ts, ts)
    if not readable then
      ran[#ran + 1] = { name = t.name, status = "error", error = tostring(due) }
    elseif due then
      ran[#ran + 1] = M.run_task(i)
    end
  end
  return ran
end

M.MAX_CATCH_UP = 3600 -- seconds

-- The loop of `schedule:work`: runs what is due in every minute, until opts.stop() says so. When tasks took longer
-- than a minute, those that were due meanwhile run once, late; after a longer pause (a sleeping laptop) only those
-- of the last hour. opts.report(results, minute) gets what ran; opts.now and opts.sleep_ms are for tests.
-- SIGTERM and SIGINT wait until the running tasks are done.
function M.work(opts)
  opts = opts or {}
  local Signals = require("lyn.util.signals")
  local now, sleep_ms = opts.now or os.time, opts.sleep_ms or fs.sleep_ms
  local last = nil
  while not (opts.stop and opts.stop()) do
    local ts = now()
    local minute = ts - ts % 60
    if last == nil or minute > last then
      local since = last and math.max(last + 60, minute - M.MAX_CATCH_UP) or minute
      last = minute
      Signals.hold()
      local ok, err = pcall(function()
        local results = M.run_due(minute, since)
        if opts.report then opts.report(results, minute) end
      end)
      Signals.release()
      if not ok then error(err, 0) end
    elseif minute < last - 120 then
      last = minute -- the clock was set back
    end
    local left = 60 - now() % 60
    sleep_ms(math.min(left, 5) * 1000) -- short naps: a clock that jumps is noticed
  end
end

function M.reset()
  tasks = {}
  lock_dir = nil
  zone = nil
end

return M
