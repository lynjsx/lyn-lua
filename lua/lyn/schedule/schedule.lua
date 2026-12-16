-- Cron Task Scheduler with fluent Task builder and flock-backed without_overlapping() guard.
local CronExpression = require("lyn.schedule.cron_expression")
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

function M.run_due(ts)
  ts = ts or os.time()
  local ran = {}
  for _, t in ipairs(tasks) do
    if t:is_due(ts) then
      local fd = nil
      local skipped = false
      if t.no_overlap then
        local dir = get_lock_dir()
        fs.mkdir_private(dir)
        local lpath = fs.join(dir, crypto.sha256(t.name) .. ".lock")
        fd = fs.flock_try(lpath)
        if not fd then
          skipped = true
        end
      end
      if skipped then
        ran[#ran + 1] = { name = t.name, status = "skipped_overlap" }
      else
        local ok, res = pcall(t.fn)
        if fd then fs.flock_unlock(fd) end
        ran[#ran + 1] = {
          name = t.name,
          status = ok and "ok" or "error",
          result = ok and res or nil,
          error = not ok and tostring(res) or nil,
        }
      end
    end
  end
  return ran
end

function M.reset()
  tasks = {}
  lock_dir = nil
  zone = nil
end

return M
