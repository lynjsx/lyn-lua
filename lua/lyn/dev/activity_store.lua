-- What Lyn Studio keeps itself so that its Activity pages have something to show: the last mails, and the last run of
-- each scheduled task. In files in the cache folder (.lyn-cache/studio), because mail is often sent by `lynlua
-- queue:work` and tasks run in `lynlua schedule:work`, which are other processes than the dev server.
--
-- Mails hold sign-in and reset links and people's addresses, so nothing is kept unless all of this is so:
--
--   * it isn't production;
--   * on.json says so, for this machine and a time that isn't over. The dev server writes it when it starts, and each
--     request that Studio answers makes it last 24 hours from then. A process without APP_ENV can't tell where it is,
--     and a folder copied to a server would go on collecting mail there;
--   * the process is one of the `lynlua` commands that serve or work (keep_in()), not a test run.
--
-- Keeping never changes what the app does: every failure here is silent, and no lock is waited for longer than half
-- a second.
local Env = require("lyn.config.env")
local Mask = require("lyn.dev.mask")
local Text = require("lyn.dev.text")
local crypto = require("lyn.util.crypto")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}
M.__index = M

local SECONDS = 86400
local MAILS, MAIL_BYTES, BODY_BYTES = 50, 8 * 1024 * 1024, 256 * 1024
local ITEMS = 100 -- addresses, headers and attachments of a mail
local LOCK_MS = 500 -- enough on a busy computer too; a task isn't held up for longer
local DIED = "The task's process ended before it finished"

function M.new(cache_dir)
  return setmetatable({ dir = fs.join(cache_dir, "studio") }, M)
end

-- ---------------------------------------------------------------------------------------------------------------
-- Files
-- ---------------------------------------------------------------------------------------------------------------

-- A folder of the store that only this user can open, made if needed; nil when there can't be one
function M:_folder(name)
  if not fs.own_folder(self.dir) then return nil end
  local dir = name and fs.join(self.dir, name) or self.dir
  return fs.own_folder(dir) and dir or nil
end

local function read(file)
  local data = fs.is_file(file) and json.decode(fs.read_file(file) or "")
  return type(data) == "table" and data or nil
end

-- A name that sorts by time: 16 digits of microseconds, and something that no other has
local function stamp(at_ms, random)
  return string.format("%016.0f-", math.floor(at_ms * 1000)) .. (random or crypto.random_hex(4))
end

-- The store's files in a folder with this ending, oldest first. ("cache" can be a folder where the app has a studio/ too)
function M:_files(folder, ending)
  local dir, out = fs.join(self.dir, folder), {}
  if fs.is_dir(dir) then
    for _, name in ipairs(fs.list_dir(dir)) do
      if str.ends_with(name, ending) and (ending == ".tmp" or name:find("^" .. ("%d"):rep(16) .. "%-")) then out[#out + 1] = fs.join(dir, name) end
    end
  end
  return out
end

-- ---------------------------------------------------------------------------------------------------------------
-- Whether anything is kept
-- ---------------------------------------------------------------------------------------------------------------

local kept_in = nil

-- From now on this process keeps mails and runs in cache_dir, as long as keeping() finds that it may. nil: nothing
function M.keep_in(cache_dir)
  kept_in = cache_dir and M.new(cache_dir) or nil
end

-- The store of this process, or nil when it keeps nothing (which includes: any more)
function M.keeping()
  local store = kept_in
  if not store or Env.is_production() then return nil end
  local on = read(fs.join(store.dir, "on.json"))
  if not on or type(on["until"]) ~= "number" then return nil end
  if on["until"] <= os.time() then
    store:clear_mails() -- nobody looks at them any more
    return nil
  end
  return on.machine == fs.host_name() and fs.own_folder(store.dir) and store or nil
end

-- Says that Studio is in use here, for the next 24 hours
function M:renew()
  if Env.is_production() then return end
  local file, machine, ends = fs.join(self.dir, "on.json"), fs.host_name(), os.time() + SECONDS
  local on = read(file)
  -- (a page of Studio makes several requests)
  if on and on.machine == machine and type(on["until"]) == "number" and math.abs(on["until"] - ends) < 60 then return end
  if self:_folder() then fs.write_private(file, json.encode({ machine = machine, ["until"] = ends })) end
end

-- ---------------------------------------------------------------------------------------------------------------
-- Mails
-- ---------------------------------------------------------------------------------------------------------------

local function or_null(v) if v == nil then return json.null end return v end

local function address(a)
  return a and Text.short(a.name and a.name ~= "" and a.name .. " <" .. a.email .. ">" or a.email)
end

-- The first ITEMS of a list, each made by fn
local function some(list, fn)
  local out = json.array({})
  for i = 1, math.min(#list, ITEMS) do out[i] = fn(list[i]) end
  return out
end

local function body(text)
  if not text or text == "" then return json.null, false end
  return Text.start(text, BODY_BYTES)
end

-- Keeps a message the mailer handed to its transport. status: "sent", "logged" or "failed"; headers: { { name, value } }
function M:add_mail(message, transport, status, at_ms, err, headers)
  local dir = self:_folder("mail")
  if not dir then return end
  local text, text_cut = body(message._text)
  local html, html_cut = body(message._html)
  fs.write_private(fs.join(dir, stamp(at_ms) .. ".json"), json.encode({
    sentAt = math.floor(at_ms / 1000),
    from = or_null(address(message._from)),
    replyTo = or_null(address(message._reply_to)),
    to = some(message._to, address), cc = some(message._cc, address), bcc = some(message._bcc, address),
    recipients = #message._to + #message._cc + #message._bcc,
    subject = Text.short(message._subject or ""),
    transport = Text.short(transport),
    status = status,
    error = err and (Mask.message(err)) or json.null,
    text = text, html = html, cut = text_cut or html_cut,
    headers = some(headers or {}, function(h) return { name = Text.short(h[1]), value = Text.short(h[2]) } end),
    attachments = some(message._attachments, function(a)
      return { name = Text.short(a.filename), type = Text.short(a.content_type), bytes = #a.content }
    end),
  }))
  self:prune_mails()
end

-- What a kept mail must have to be shown; "?": or nothing
local MAIL = {
  sentAt = "number", from = "string?", replyTo = "string?", to = "table", cc = "table", bcc = "table",
  recipients = "number", subject = "string", transport = "string", status = "string", error = "string?",
  text = "string?", html = "string?", cut = "boolean", headers = "table", attachments = "table",
}

local function is_mail(mail)
  for name, kind in pairs(MAIL) do
    local got = type(mail[name])
    if got ~= kind and not (got == "nil" and kind == "string?") and got .. "?" ~= kind then return false end
  end
  return true
end

-- The kept mails with their `id`, newest first, after those that are too old are gone
function M:mails()
  local out = {}
  for _, file in ipairs(self:prune_mails()) do
    local mail = read(file)
    if mail and is_mail(mail) then -- (not one that this version didn't write)
      mail.id = fs.basename(file, ".json")
      out[#out + 1] = mail
    end
  end
  return out
end

function M:clear_mails()
  for _, ending in ipairs({ ".json", ".tmp" }) do
    for _, file in ipairs(self:_files("mail", ending)) do fs.remove(file) end
  end
end

-- Returns the files that stay, newest first
function M:prune_mails()
  for _, file in ipairs(self:_files("mail", ".tmp")) do
    local st = fs.stat(file)
    if st and st.mtime < os.time() - 60 then fs.remove(file) end -- of a process that died while it wrote
  end
  local keep, bytes = {}, 0
  local oldest = stamp(fs.hrtime_ms() - SECONDS * 1000, "")
  local files = self:_files("mail", ".json")
  for i = #files, 1, -1 do
    local st = fs.stat(files[i])
    bytes = bytes + (st and st.size or 0)
    if #keep >= MAILS or bytes > MAIL_BYTES or fs.basename(files[i]) < oldest then
      fs.remove(files[i])
    elseif st then
      keep[#keep + 1] = files[i]
    end
  end
  return keep
end

-- ---------------------------------------------------------------------------------------------------------------
-- Runs of scheduled tasks
-- ---------------------------------------------------------------------------------------------------------------

-- A key for each task that stays the same when another one is added or moved: its name, and which one of that name
function M.task_keys(tasks)
  local seen, out = {}, {}
  for i, task in ipairs(tasks) do
    seen[task.name] = (seen[task.name] or 0) + 1
    out[i] = crypto.sha1(task.name .. "\n" .. seen[task.name])
  end
  return out
end

-- Notes that a task starts. What it returns goes to run_ended(): it holds a lock that the system gives back when this
-- process dies, so a run that never ends isn't taken for one that goes on.
function M:run_started(key)
  local dir = self:_folder("runs")
  local at = stamp(fs.hrtime_ms())
  local file = dir and fs.join(dir, at .. "-" .. key .. ".run")
  local lock = file and fs.flock_new(file)
  return lock and { lock = lock, file = file, key = key, at = at } or nil
end

-- Why a task failed, for Studio: its message without secrets, or that it has none
function M.reason(err)
  local text = err ~= nil and Mask.message(err) or ""
  return text ~= "" and text or "The task failed"
end

-- Notes how a run ended: "ran" or "failed". keys: those of all tasks there are; others are forgotten
function M:run_ended(run, status, duration_ms, err, keys)
  self:_remember({ [run.key] = { at = run.at, status = status, durationMs = math.floor(duration_ms * 100 + 0.5) / 100,
    error = status == "failed" and M.reason(err) or nil } }, keys)
  fs.remove(run.file)
  fs.flock_unlock(run.lock)
end

-- The runs that have a file: the keys of those whose process still holds it; the last run of those whose process is
-- gone, by key; and the files of these
function M:_marks()
  local going, dead, files = {}, {}, {}
  for _, file in ipairs(self:_files("runs", ".run")) do
    local at, key = fs.basename(file):match("^(%d+%-%x+)%-(%x+)%.run$")
    if at and #at == 25 and #key == 40 then
      local locked = fs.is_locked(file)
      if locked then
        going[key] = true
      elseif locked == false and (fs.stat(file) or { size = 0 }).size > 0 then -- (not one about to be locked, or gone)
        dead[key] = { at = at, status = "failed", error = DIED }
        files[#files + 1] = file
      end
    end
  end
  return going, dead, files
end

-- Of each task the run that started last
local function newest(runs, others)
  for key, run in pairs(others) do
    if not runs[key] or run.at > runs[key].at then runs[key] = run end
  end
  return runs
end

function M:_last_runs()
  local out = {}
  for key, run in pairs(read(fs.join(self.dir, "schedule.json")) or {}) do
    if type(run) == "table" and type(run.at) == "string" and run.at:find("^%d+%-") and #run.at == 25
      and (run.status == "ran" or run.status == "failed") and (run.durationMs == nil or type(run.durationMs) == "number")
      and (run.error == nil or type(run.error) == "string") then
      out[key] = run
    end
  end
  return out
end

function M:_remember(runs, keys)
  local lock = fs.flock_within(fs.join(self.dir, "schedule.lock"), LOCK_MS)
  if not lock then return end -- the task isn't held up for this
  local ok, err = pcall(function()
    local _, dead, files = self:_marks()
    local all, out = newest(newest(self:_last_runs(), dead), runs), json.object({})
    for _, key in ipairs(keys) do out[key] = all[key] end
    if fs.write_private(fs.join(self.dir, "schedule.json"), json.encode(out)) then
      for _, file in ipairs(files) do fs.remove(file) end
    end
  end)
  fs.flock_unlock(lock)
  if not ok then error(err, 0) end
end

-- What is known of each task's runs, by key: { running, last = { startedAt, status, durationMs, error } }
function M:runs()
  local going, dead = self:_marks()
  local out = {}
  for key, run in pairs(newest(self:_last_runs(), dead)) do
    out[key] = { running = false, last = { startedAt = math.floor(tonumber(run.at:sub(1, 16)) / 1e6), status = run.status,
      durationMs = or_null(run.durationMs),
      error = run.status == "failed" and (run.error or "The task failed") or json.null } }
  end
  for key in pairs(going) do
    out[key] = out[key] or {}
    out[key].running = true
  end
  return out
end

-- ---------------------------------------------------------------------------------------------------------------
-- What the mailer and the scheduler call
-- ---------------------------------------------------------------------------------------------------------------

-- For Mailer.watch(): after each mail
function M.note_mail(...)
  local store = M.keeping()
  if store then store:add_mail(...) end
end

-- For Schedule.watch(): before a task runs, with all tasks and its position. Returns what to call after it
function M.note_run(tasks, index)
  local store = M.keeping()
  if not store then return nil end
  local keys = M.task_keys(tasks)
  local run = store:run_started(keys[index])
  return run and function(status, duration_ms, err) store:run_ended(run, status, duration_ms, err, keys) end
end

return M
