-- Durable SQL-backed background Job Queue with priorities, delays, uniqueness keys,
-- visibility leases, exponential backoff retries, dead-letter queue, live progress reporting,
-- and JobGuard authorization for client polling.
local Db = require("lyn.db.db")
local json = require("lyn.util.json")

local M = {}

local handlers = {}
local job_guard_fn = nil
local tables_ready = {}
-- Forget "tables ready" when the connection changes (B4): a fresh database must get its tables again.
Db.on_change(function(name)
  if name then tables_ready[name] = nil else tables_ready = {} end
end)
local current_job = nil

local FAILED_JOB_COLUMNS = {
  { "owner_id", "TEXT" },
  { "unique_key", "TEXT" },
  { "priority", "INTEGER NOT NULL DEFAULT 0" },
  { "max_attempts", "INTEGER NOT NULL DEFAULT 3" },
  { "error_type", "TEXT" },
}

function M.ensure_tables(connection)
  connection = connection or "default"
  Db.look_for_replaced_file(connection)
  if tables_ready[connection] then return true end
  if not Db.has(connection) then return false end
  local stmts = {
    [[CREATE TABLE IF NOT EXISTS _lyn_jobs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      queue TEXT NOT NULL DEFAULT 'default',
      name TEXT NOT NULL,
      payload TEXT NOT NULL DEFAULT '{}',
      priority INTEGER NOT NULL DEFAULT 0,
      attempts INTEGER NOT NULL DEFAULT 0,
      max_attempts INTEGER NOT NULL DEFAULT 3,
      available_at INTEGER NOT NULL,
      reserved_at INTEGER,
      reserved_until INTEGER,
      unique_key TEXT,
      created_at INTEGER NOT NULL,
      last_error TEXT
    )]],
    [[CREATE INDEX IF NOT EXISTS idx_lyn_jobs_ready ON _lyn_jobs (queue, reserved_until, priority, available_at, id)]],
    [[CREATE TABLE IF NOT EXISTS _lyn_job_unique_keys (
      unique_key TEXT PRIMARY KEY,
      job_id INTEGER NOT NULL,
      created_at INTEGER NOT NULL
    )]],
    [[CREATE TABLE IF NOT EXISTS _lyn_failed_jobs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      queue TEXT NOT NULL,
      name TEXT NOT NULL,
      payload TEXT NOT NULL,
      error TEXT NOT NULL,
      attempts INTEGER NOT NULL,
      failed_at INTEGER NOT NULL,
      owner_id TEXT,
      unique_key TEXT,
      priority INTEGER NOT NULL DEFAULT 0,
      max_attempts INTEGER NOT NULL DEFAULT 3,
      error_type TEXT
    )]],
    [[CREATE TABLE IF NOT EXISTS _lyn_job_progress (
      job_id INTEGER PRIMARY KEY,
      name TEXT NOT NULL,
      queue TEXT NOT NULL DEFAULT 'default',
      status TEXT NOT NULL DEFAULT 'queued',
      progress INTEGER NOT NULL DEFAULT 0,
      message TEXT NOT NULL DEFAULT '',
      result TEXT,
      error TEXT,
      owner_id TEXT,
      updated_at INTEGER NOT NULL
    )]],
  }
  for _, sql in ipairs(stmts) do
    Db.execute(sql, nil, connection)
  end
  -- Tables made before these columns existed: add them, so a retried job keeps its owner, unique key and settings.
  for _, col in ipairs(FAILED_JOB_COLUMNS) do
    if not pcall(Db.select, "SELECT " .. col[1] .. " FROM _lyn_failed_jobs LIMIT 0", nil, connection) then
      Db.execute("ALTER TABLE _lyn_failed_jobs ADD COLUMN " .. col[1] .. " " .. col[2], nil, connection)
    end
  end
  -- Why the last attempt of a job that is tried again failed: for Studio, not for the job's owner (public_error)
  if not pcall(Db.select, "SELECT last_error FROM _lyn_jobs LIMIT 0", nil, connection) then
    Db.execute("ALTER TABLE _lyn_jobs ADD COLUMN last_error TEXT", nil, connection)
  end
  -- (inside a transaction, the app's own BEGIN too, the tables may still be taken back)
  tables_ready[connection] = not Db.in_transaction(connection) or nil
  return true
end

function M.register(name, fn)
  handlers[name] = fn
end

function M.handlers()
  return handlers
end

function M.job_guard(fn)
  job_guard_fn = fn
end

function M.can_view_job(progress_row, user)
  if type(job_guard_fn) == "function" then
    return job_guard_fn(progress_row, user) == true
  end
  if not progress_row then return false end
  -- H-19: a job without an owner (dispatched by a guest or the scheduler) is not public: job ids are sequential,
  -- so anyone could read every such job's progress. Use Queue.job_guard(fn) to open them on purpose.
  if progress_row.owner_id == nil or progress_row.owner_id == "" then return false end
  local id = type(user) == "table" and require("lyn.auth.auth").id_of(user) or nil
  return id ~= nil and tostring(id) == tostring(progress_row.owner_id)
end

function M.dispatch(name, payload, opts)
  opts = opts or {}
  local conn = opts.connection or "default"
  M.ensure_tables(conn)
  local queue = opts.queue or "default"
  local priority = tonumber(opts.priority) or 0
  local max_attempts = tonumber(opts.max_attempts) or 3
  local delay = tonumber(opts.delay) or 0
  local now = os.time()
  local available_at = opts.available_at or (now + delay)
  local unique_key = opts.unique_key
  local owner_id = opts.owner_id

  if owner_id == false then
    owner_id = nil -- no owner on purpose (Queue.retry of a job that had none): not whoever is signed in now
  elseif owner_id == nil then
    local Auth = require("lyn.auth.auth")
    local uid = Auth.id()
    if uid ~= nil then owner_id = tostring(uid) end
  end

  local encoded = json.encode(payload or {})
  local job_id = nil

  Db.transaction(function()
    if unique_key then
      local existing = Db.select_one("SELECT job_id FROM _lyn_job_unique_keys WHERE unique_key = ?", { unique_key }, conn)
      if existing then
        job_id = existing.job_id
        return
      end
    end
    Db.execute(
      [[INSERT INTO _lyn_jobs (queue, name, payload, priority, attempts, max_attempts, available_at, unique_key, created_at)
        VALUES (?, ?, ?, ?, 0, ?, ?, ?, ?)]],
      { queue, name, encoded, priority, max_attempts, available_at, unique_key, now },
      conn
    )
    job_id = Db.last_insert_id(conn)
    if unique_key then
      Db.execute(
        "INSERT OR REPLACE INTO _lyn_job_unique_keys (unique_key, job_id, created_at) VALUES (?, ?, ?)",
        { unique_key, job_id, now },
        conn
      )
    end
    Db.execute(
      [[INSERT OR REPLACE INTO _lyn_job_progress (job_id, name, queue, status, progress, message, owner_id, updated_at)
        VALUES (?, ?, ?, 'queued', 0, ?, ?, ?)]],
      { job_id, name, queue, opts.message or "Queued", owner_id, now },
      conn
    )
  end, conn)

  return job_id
end

function M.dispatch_after(delay_seconds, name, payload, opts)
  opts = opts or {}
  opts.delay = delay_seconds
  return M.dispatch(name, payload, opts)
end

-- What a job's owner sees when it failed. Raw errors carry SQL, paths and upstream answers, and the visitor may sit
-- behind a tunnel in development too: only an RpcError's message is shown. The full text stays in _lyn_failed_jobs, Studio
-- and the log (H-40).
local function public_error(err)
  if require("lyn.runtime.rpc_error").is_error(err) and err.message then return tostring(err.message) end
  return "The job failed"
end

-- What kind of error a job failed with, for the list of failed jobs
local function error_type(err)
  if require("lyn.validation.validation_error").is_validation_error(err) then return "ValidationError" end
  if require("lyn.runtime.rpc_error").is_error(err) then return "RpcError" end
  return "error"
end

-- Ends a job for good: removes it (only while this worker's reservation, identified by `attempts`, still holds),
-- frees its unique key, and records the outcome. Returns false when another worker has taken the job over.
local function finish(job, conn, record)
  return Db.transaction(function()
    local n = Db.execute("DELETE FROM _lyn_jobs WHERE id = ? AND attempts = ?", { job.id, job.attempts }, conn)
    if n == 0 then return false end
    if job.unique_key then
      Db.execute("DELETE FROM _lyn_job_unique_keys WHERE unique_key = ? AND job_id = ?", { job.unique_key, job.id }, conn)
    end
    record()
    return true
  end, conn)
end

local function fail_job(job, conn, err)
  local now = os.time()
  local shown = public_error(err)
  return finish(job, conn, function()
    local owner = Db.select_one("SELECT owner_id FROM _lyn_job_progress WHERE job_id = ?", { job.id }, conn)
    Db.execute(
      [[INSERT INTO _lyn_failed_jobs (queue, name, payload, error, attempts, failed_at, owner_id, unique_key, priority,
          max_attempts, error_type) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)]],
      { job.queue, job.name, job.payload, tostring(err), job.attempts, now, owner and owner.owner_id or json.null,
        job.unique_key or json.null, tonumber(job.priority) or 0, tonumber(job.max_attempts) or 3, error_type(err) },
      conn
    )
    Db.execute(
      "UPDATE _lyn_job_progress SET status = 'failed', error = ?, message = ?, updated_at = ? WHERE job_id = ?",
      { shown, shown, now, job.id },
      conn
    )
  end)
end

function M.reserve(queue, lease_seconds, connection)
  queue = queue or "default"
  lease_seconds = tonumber(lease_seconds) or 60
  connection = connection or "default"
  M.ensure_tables(connection)
  local now = os.time()
  local job = nil

  Db.transaction(function()
    local taken = false
    for _ = 1, 100 do
      job = Db.select_one([[
        SELECT * FROM _lyn_jobs
        WHERE queue = ? AND available_at <= ? AND (reserved_until IS NULL OR reserved_until <= ?)
        ORDER BY priority DESC, available_at ASC, id ASC
        LIMIT 1
      ]], { queue, now, now }, connection)
      if not job then return end
      -- (only while it is still free: another worker may have taken it since, and then the next one is looked for)
      taken = Db.execute([[
        UPDATE _lyn_jobs SET attempts = attempts + 1, reserved_at = ?, reserved_until = ?
        WHERE id = ? AND available_at <= ? AND (reserved_until IS NULL OR reserved_until <= ?)
      ]], { now, now + lease_seconds, job.id, now, now }, connection) == 1
      if taken then break end
    end
    if not taken then job = nil; return end
    job.attempts = (job.attempts or 0) + 1
    job.reserved_at = now
    job.reserved_until = now + lease_seconds
    Db.execute(
      "UPDATE _lyn_job_progress SET status = 'running', updated_at = ? WHERE job_id = ?",
      { now, job.id },
      connection
    )
  end, connection)

  return job
end

-- attempts (optional): only extend while that reservation still holds.
function M.extend_lease(job_id, extra_seconds, connection, attempts)
  connection = connection or "default"
  local until_ts = os.time() + (tonumber(extra_seconds) or 60)
  if attempts then
    return Db.execute("UPDATE _lyn_jobs SET reserved_until = ? WHERE id = ? AND attempts = ?",
      { until_ts, job_id, attempts }, connection)
  end
  return Db.execute("UPDATE _lyn_jobs SET reserved_until = ? WHERE id = ?", { until_ts, job_id }, connection)
end

-- Tells the pages that follow the job (live("job:" .. id, ...))
local function publish(job_id, event)
  event.job_id = job_id
  local ok_live, Live = pcall(require, "lyn.live.live")
  if ok_live and Live and Live.publish then pcall(Live.publish, "job:" .. tostring(job_id), event) end
end

function M.report_progress(job_id, pct, message, extra, connection)
  if type(job_id) == "number" and current_job and job_id <= 100 and (type(pct) == "string" or pct == nil) then
    -- Shorthand inside job handler: Queue.report_progress(pct, message)
    connection = extra
    extra = nil
    message = pct
    pct = job_id
    job_id = current_job.id
  end
  connection = connection or "default"
  M.ensure_tables(connection)
  local clamped = math.max(0, math.min(100, math.floor(tonumber(pct) or 0)))
  local now = os.time()
  Db.execute(
    "UPDATE _lyn_job_progress SET progress = ?, message = ?, updated_at = ? WHERE job_id = ?",
    { clamped, tostring(message or ""), now, job_id },
    connection
  )
  publish(job_id, {
    status = "running",
    progress = clamped,
    message = tostring(message or ""),
    extra = extra,
  })
end

function M.work_next(opts)
  opts = opts or {}
  local queue = opts.queue or "default"
  local lease = opts.lease or 60
  local conn = opts.connection or "default"
  Db.look_for_replaced_files()
  local job = M.reserve(queue, lease, conn)
  if not job then return nil end

  -- A job that kills its worker never reaches the failure path below: without this check it is reserved again after
  -- every lease and takes a worker down each time, for ever.
  if job.attempts > job.max_attempts then
    local err = "Gave up after " .. job.max_attempts .. " attempts (the worker stopped or the lease ran out each time)"
    if fail_job(job, conn, err) then publish(job.id, { status = "failed", error = public_error(err) }) end
    return { id = job.id, name = job.name, status = "failed", error = err }
  end

  local handler = handlers[job.name]
  local payload = json.decode(job.payload or "{}") or {}
  local prev = current_job
  current_job = job

  local ok, result = pcall(function()
    if not handler then error("No job handler registered for '" .. tostring(job.name) .. "'") end
    local ctx = {
      id = job.id,
      name = job.name,
      queue = job.queue,
      attempts = job.attempts,
      progress = function(pct, msg) M.report_progress(job.id, pct, msg, nil, conn) end,
      extend = function(sec) return M.extend_lease(job.id, sec, conn, job.attempts) end,
    }
    return handler(payload, ctx)
  end)

  current_job = prev
  local now = os.time()

  if ok then
    -- The job did its work: a result that can't be stored must not make it run again.
    local eok, encoded = pcall(json.encode, result)
    if not eok then encoded, result = "null", nil end
    local mine = finish(job, conn, function()
      Db.execute(
        -- (the job's own last message stays; an error is that of an attempt before this one)
        [[UPDATE _lyn_job_progress SET status = 'completed', progress = 100, error = NULL, result = ?, updated_at = ?,
            message = CASE WHEN message IN ('', 'Queued') OR message LIKE 'Retry in %' THEN 'Completed' ELSE message END
          WHERE job_id = ?]],
        { encoded, now, job.id },
        conn
      )
    end)
    if not mine then return { id = job.id, name = job.name, status = "superseded" } end
    publish(job.id, { status = "completed", progress = 100, result = result })
    return { id = job.id, name = job.name, status = "completed", result = result }
  end

  local err_str = tostring(result)
  if job.attempts >= job.max_attempts then
    if not fail_job(job, conn, result) then return { id = job.id, name = job.name, status = "superseded", error = err_str } end
    publish(job.id, { status = "failed", error = public_error(result) })
    return { id = job.id, name = job.name, status = "failed", error = err_str }
  end

  -- Exponential backoff retry
  local backoff = math.min(3600, math.floor(2 ^ job.attempts))
  local released = Db.execute(
    "UPDATE _lyn_jobs SET reserved_at = NULL, reserved_until = NULL, available_at = ?, last_error = ? WHERE id = ? AND attempts = ?",
    { now + backoff, err_str, job.id, job.attempts },
    conn
  )
  if released == 0 then return { id = job.id, name = job.name, status = "superseded", error = err_str } end
  Db.execute(
    "UPDATE _lyn_job_progress SET status = 'retrying', error = ?, message = ?, updated_at = ? WHERE job_id = ?",
    { public_error(result), "Retry in " .. backoff .. "s", now, job.id },
    conn
  )
  publish(job.id, { status = "retrying", error = public_error(result), message = "Retry in " .. backoff .. "s" })
  return { id = job.id, name = job.name, status = "retrying", error = err_str, backoff = backoff }
end

function M.work(opts)
  opts = opts or {}
  local max_jobs = tonumber(opts.max_jobs) or 100
  local processed = {}
  for _ = 1, max_jobs do
    local res = M.work_next(opts)
    if not res then break end
    processed[#processed + 1] = res
  end
  return processed
end

-- Works on every queue that has jobs waiting, up to max_jobs in all
function M.work_all(opts)
  opts = opts or {}
  local conn = opts.connection or "default"
  local left, processed = tonumber(opts.max_jobs) or 100, {}
  M.ensure_tables(conn)
  local waiting = Db.select("SELECT DISTINCT queue FROM _lyn_jobs WHERE available_at <= ? ORDER BY queue", { os.time() }, conn)
  for _, row in ipairs(waiting) do
    if left <= 0 then break end
    for _, res in ipairs(M.work({ queue = row.queue, max_jobs = left, lease = opts.lease, connection = conn })) do
      processed[#processed + 1] = res
      left = left - 1
    end
  end
  return processed
end

function M.stats(connection)
  connection = connection or "default"
  if not (Db.has(connection) and M.ensure_tables(connection)) then
    return { pending = 0, reserved = 0, delayed = 0, failed = 0, queues = {} }
  end
  local now = os.time()
  local pending = Db.select_one("SELECT COUNT(*) AS c FROM _lyn_jobs WHERE available_at <= ? AND (reserved_until IS NULL OR reserved_until <= ?)", { now, now }, connection)
  local reserved = Db.select_one("SELECT COUNT(*) AS c FROM _lyn_jobs WHERE reserved_until > ?", { now }, connection)
  local delayed = Db.select_one("SELECT COUNT(*) AS c FROM _lyn_jobs WHERE available_at > ?", { now }, connection)
  local failed = Db.select_one("SELECT COUNT(*) AS c FROM _lyn_failed_jobs", nil, connection)
  local by_q = Db.select("SELECT queue, COUNT(*) AS count FROM _lyn_jobs GROUP BY queue", nil, connection)
  return {
    pending = pending and pending.c or 0,
    reserved = reserved and reserved.c or 0,
    delayed = delayed and delayed.c or 0,
    failed = failed and failed.c or 0,
    queues = by_q,
  }
end

function M.list(limit, connection)
  connection = connection or "default"
  if not (Db.has(connection) and M.ensure_tables(connection)) then return {} end
  return Db.select("SELECT * FROM _lyn_jobs ORDER BY priority DESC, id ASC LIMIT ?", { limit or 50 }, connection)
end

function M.failed(limit, connection)
  connection = connection or "default"
  if not (Db.has(connection) and M.ensure_tables(connection)) then return {} end
  return Db.select("SELECT * FROM _lyn_failed_jobs ORDER BY id DESC LIMIT ?", { limit or 50 }, connection)
end

function M.retry(failed_id, connection)
  connection = connection or "default"
  M.ensure_tables(connection)
  -- One transaction, deleting first: two people pressing Retry must not queue the job twice.
  return Db.transaction(function()
    local row = Db.select_one("SELECT * FROM _lyn_failed_jobs WHERE id = ?", { failed_id }, connection)
    if not row then return nil end
    if Db.execute("DELETE FROM _lyn_failed_jobs WHERE id = ?", { failed_id }, connection) == 0 then return nil end
    local payload = json.decode(row.payload or "{}") or {}
    -- The new job is the old one again: same owner (not whoever pressed Retry), unique key, priority and attempts.
    -- With its unique key, a copy that is already queued again is returned instead of a second one.
    local owner = row.owner_id
    if owner == nil or owner == "" then owner = false end
    return M.dispatch(row.name, payload, {
      queue = row.queue, connection = connection, owner_id = owner, unique_key = row.unique_key,
      priority = row.priority, max_attempts = row.max_attempts,
    })
  end, connection)
end

function M.retry_all(connection)
  connection = connection or "default"
  local rows = M.failed(1000, connection)
  local count = 0
  for _, r in ipairs(rows) do
    -- (nil when someone else retried or removed it in the meantime)
    if M.retry(r.id, connection) then count = count + 1 end
  end
  return count
end

function M.forget(failed_id, connection)
  connection = connection or "default"
  M.ensure_tables(connection)
  return Db.execute("DELETE FROM _lyn_failed_jobs WHERE id = ?", { failed_id }, connection) > 0
end

function M.flush_failed(connection)
  connection = connection or "default"
  M.ensure_tables(connection)
  return Db.execute("DELETE FROM _lyn_failed_jobs", nil, connection)
end

function M.progress(job_id, connection)
  connection = connection or "default"
  if not (Db.has(connection) and M.ensure_tables(connection)) then return nil end
  local row = Db.select_one("SELECT * FROM _lyn_job_progress WHERE job_id = ?", { job_id }, connection)
  if row and row.result then
    local dec, err = json.decode(row.result)
    if not err then row.result = dec end
  end
  return row
end

function M.recent_progress(limit, connection)
  connection = connection or "default"
  if not (Db.has(connection) and M.ensure_tables(connection)) then return {} end
  return Db.select("SELECT * FROM _lyn_job_progress ORDER BY updated_at DESC, job_id DESC LIMIT ?", { limit or 20 }, connection)
end

function M.prune_progress(older_than_seconds, connection)
  connection = connection or "default"
  M.ensure_tables(connection)
  local cutoff = os.time() - (tonumber(older_than_seconds) or 86400)
  return Db.execute("DELETE FROM _lyn_job_progress WHERE status IN ('completed', 'failed') AND updated_at < ?", { cutoff }, connection)
end

function M.reset()
  handlers = {}
  job_guard_fn = nil
  tables_ready = {}
  current_job = nil
end

return M
