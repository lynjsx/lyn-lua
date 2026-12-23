# Background Job Queue & Live Progress (`lyn.queue.queue`)

Web requests should finish in milliseconds. Anything slow or failure-prone — generating a CSV report, sending emails, calling third-party APIs, resizing images, or processing payroll — belongs in a **background job queue**.

Lyn Lua includes a durable, zero-dependency **SQLite-backed Job Queue** (`lyn.queue.queue`) with job priorities, delayed execution, deduplication (`unique_key`), visibility leases, exponential-backoff retries, a dead-letter failed-job table, live progress reporting (0-100%) wired straight into `live()`, and per-user `JobGuard` authorization.

## What You Will Learn

- The 4 automatic SQLite tables behind `lyn.queue.queue`.
- How to register job handlers in `app/boot.lua` and dispatch jobs with `dispatch()` or `Queue.dispatch_after()`.
- How `ctx.progress(pct, msg)` and `ctx.extend(sec)` report live progress and extend leases on long jobs.
- How retries, exponential backoff, dead-letter failed jobs, and `queue:work` / `queue:status` / `queue:failed` / `queue:retry` CLI commands work.
- How `JobGuard` keeps job progress private to the user who started it.

## Mental Model: Four Durable SQLite Tables

The first time your app touches the queue, `Queue.ensure_tables()` automatically creates four tables in your SQLite database:

| Table | Purpose |
| --- | --- |
| `_lyn_jobs` | Pending, delayed (`available_at > now`), and currently leased (`reserved_until > now`) jobs ordered by `priority DESC, available_at ASC, id ASC`. |
| `_lyn_job_unique_keys` | Guarantees only one active job exists for a given `unique_key` (prevents duplicate exports or double-charging!). |
| `_lyn_failed_jobs` | Dead-letter table storing jobs that exhausted `max_attempts`, along with their payload and exact error message. |
| `_lyn_job_progress` | Stores `status` (`queued`, `running`, `retrying`, `completed`, `failed`), `progress` (`0..100`), `message`, JSON `result`, `error`, and `owner_id`. |

Because everything lives in your SQLite WAL database, jobs survive server crashes and restarts with zero Redis or RabbitMQ setup!

---

## Step 1: Register Job Handlers in `app/boot.lua`

Register every job handler in `app/boot.lua` so both your web server and `./bin/lynlua queue:work` know how to execute them:

```lua
-- app/boot.lua
local Queue = require("lyn.queue.queue")
local Storage = require("lyn.storage.storage")
local Db = require("lyn.db.db")

Queue.register("export_sprint_report", function(payload, ctx)
  ctx.progress(10, "Loading sprint #" .. tostring(payload.sprint_id))
  local tasks = Db.table("tasks"):where("sprint_id", payload.sprint_id or 1):get()

  ctx.progress(50, "Formatting " .. tostring(#tasks) .. " rows to CSV")
  -- csv_encode quotes the cells and keeps spreadsheets from running one that starts with = + - or @
  local csv = require("lyn.util.str").csv_encode({ "id", "title", "status", "priority", "points" }, tasks)

  -- For long jobs, extend the visibility lease before it expires:
  ctx.extend(120)

  local path = "exports/sprint_" .. tostring(payload.sprint_id or 1) .. ".csv"
  Storage.put(path, csv)
  ctx.progress(100, "Export saved to " .. path)

  -- Any returned Lua table is saved as JSON in `_lyn_job_progress.result`!
  return { path = path, rows = #tasks, url = Storage.temporary_url(path, 600) }
end)
```

Inside a handler `function(payload, ctx)`:
- `payload` is the decoded Lua table passed to `dispatch()`.
- `ctx.id`, `ctx.name`, `ctx.queue`, `ctx.attempts` give job metadata.
- `ctx.progress(pct, message)` clamps `pct` to `0..100`, updates `_lyn_job_progress`, AND publishes a realtime event to Live channel `"job:" .. ctx.id`!
- `ctx.extend(extra_seconds)` pushes `reserved_until` forward so another worker does not reclaim a legitimately long-running job.

## Step 2: Dispatch Jobs from `.lynl` Pages or Endpoints

Inside `.lynl` files, `dispatch(job_name, payload, opts)` and `job_progress(job_id)` are globally in scope:

```lua
-- ui/pages/jobs.lynl
local Queue = require("lyn.queue.queue")

-- @auth
function start_sprint_export(sprint_id)
  local job_id = dispatch("export_sprint_report", { sprint_id = tonumber(sprint_id) or 1 }, {
    queue = "default",            -- named queue (e.g. "emails", "reports")
    priority = 10,                -- higher runs first (default 0)
    max_attempts = 4,             -- retries before dead-letter (default 3)
    delay = 0,                    -- delay in seconds (or use Queue.dispatch_after)
    unique_key = "sprint_export:" .. tostring(sprint_id), -- deduplicate concurrent clicks!
    message = "Waiting for worker",
  })
  return { job_id = job_id }
end

-- @route('/jobs')
function JobsPage()
  Page.title("Background Jobs")
  local stats = Queue.stats()
  local recent = Queue.recent_progress(15)
  local activeJobId = nil
  local notice = ""

  local function triggerExport()
    local res = start_sprint_export(1)
    activeJobId = res.job_id
    notice = "Queued export job #" .. tostring(res.job_id)
  end

  return (
    <section>
      <h1>Background Jobs</h1>
      <p>Pending: <strong>{stats.pending}</strong> · Reserved: <strong>{stats.reserved}</strong> · Failed: <strong>{stats.failed}</strong></p>
      <button type="button" onClick={triggerExport}>Export Sprint CSV</button>
      {notice ~= "" and <p>{notice}</p> or nil}
      <ul>
        {table_map(recent, function(p)
          return <li key={p.job_id}>#{p.job_id} {p.name} — {p.status} ({p.progress}%) {p.message}</li>
        end)}
      </ul>
    </section>
  )
end
```

You can also delay a job cleanly with `Queue.dispatch_after(delay_seconds, name, payload, opts)` (for example sending a follow-up reminder 3600 seconds after signup).

## Step 3: Run Workers & Manage Failed Jobs via CLI

Run a worker to process queued jobs:

```bash
# Process up to 100 jobs on the default queue
./bin/lynlua queue:work --dir=my-app --queue=default --max=100

# Inspect live queue counts (pending, reserved, delayed, failed, per-queue breakdown)
./bin/lynlua queue:status --dir=my-app

# View dead-letter failed jobs with exact error messages
./bin/lynlua queue:failed --dir=my-app

# Retry one failed job by ID, or retry every failed job
./bin/lynlua queue:retry 7 --dir=my-app
./bin/lynlua queue:retry --all --dir=my-app
```

You can also inspect queue depth, recent progress, and click **Work Ready Jobs** or **Retry** right inside **Lyn Studio -> Database** (`/_lyn/studio`)!

## Retries, Backoff & Dead-Letter Behavior

When a job handler raises an error:
1. If `job.attempts < job.max_attempts`, Lyn Lua computes exponential backoff `backoff = math.min(3600, 2 ^ job.attempts)` seconds (`2s`, `4s`, `8s`, ...), clears `reserved_until`, sets `available_at = now + backoff`, and marks `_lyn_job_progress.status = 'retrying'`.
2. If `job.attempts >= job.max_attempts`, Lyn Lua deletes the job from `_lyn_jobs`, releases any `unique_key`, inserts a permanent record into `_lyn_failed_jobs`, and marks `_lyn_job_progress.status = 'failed'`.
3. A worker that lost its lease to another one changes nothing any more (`status = "superseded"`), and a job that takes its worker down each time is given up after `max_attempts`.

`error` and `message` in `_lyn_job_progress` (what the job's owner sees) say only `The job failed`, in development too, unless the handler raised an `RpcError`. The full error is in `_lyn_failed_jobs`, in Studio and in the log.

A retried job (`queue:retry`, **Retry** and **Retry All Failed** in Studio, `Queue.retry`) is the failed job again: it gets a new id but keeps its owner (not whoever pressed Retry), `unique_key`, `priority` and `max_attempts`. If a job with the same `unique_key` is already queued, `Queue.retry` returns that job's id instead of queueing a second one. Failures recorded before this version have no owner or key, so their retries have none.

Programmatic dead-letter helpers: `Queue.failed(limit)`, `Queue.retry(failed_id)`, `Queue.retry_all()`, `Queue.forget(failed_id)`, `Queue.flush_failed()`, and `Queue.prune_progress(86400)`.

## Security: `owner_id` & `Queue.job_guard`

When `dispatch()` runs during an authenticated request, Lyn Lua automatically records `owner_id = tostring(Auth.id())` on `_lyn_job_progress`. By default, `Queue.can_view_job(progress_row, user)` allows viewing `"job:<id>"` live progress only if `user.id == progress_row.owner_id`. A job without an owner (dispatched by a guest or the scheduler) is visible to nobody: job ids are easy to guess. Customize that rule in `app/boot.lua` so admins can monitor everyone's jobs:

```lua
Queue.job_guard(function(progress_row, user)
  if not user then return false end
  if user.role == "admin" then return true end
  return tostring(user.id) == tostring(progress_row.owner_id)
end)
```

## Common Mistakes & Troubleshooting

- **`No job handler registered for '...'`**: Job handlers must be registered in `app/boot.lua` (not only inside a `.lynl` page file), because standalone `./bin/lynlua queue:work` boots `app/boot.lua` without rendering pages.
- **Duplicate jobs created on double-click**: Pass a deterministic `unique_key` in `dispatch(..., { unique_key = "invoice:" .. id })`. If an active job with that key already exists, `dispatch()` returns the existing `job_id` instead of inserting a duplicate!
- **A job stays stuck in `running` after a worker crashes**: Because every reservation uses a visibility lease (`lease_seconds`, default `60`), once `reserved_until <= now`, the next `queue:work` call automatically reclaims and retries the job!

## Try It Yourself

Register a `send_digest` job in `app/boot.lua` that reports progress at `25%`, `60%`, and `100%`, dispatch it with `dispatch("send_digest", { team_id = 1 })`, inspect it with `./bin/lynlua queue:status`, and process it with `./bin/lynlua queue:work`.

## Next Steps

- Run jobs automatically on a cron schedule in [Scheduled Tasks (Cron)](schedule.md).
- Scale subsystems into isolated services in [Microservices & `--split` Mode](microservices.md).
