# Scheduled Tasks & Cron Runner (`lyn.schedule`)

Instead of scattering dozens of brittle commands across a server's `crontab`, Lyn Lua lets you define every recurring task in one readable Lua file (`bootstrap.lua`) using a pure-Lua **5-field Vixie Cron evaluator** (`lyn.schedule.cron_expression`), fluent schedule helpers (`every_minute`, `daily`, `weekly`, `monthly`), and POSIX `flock` overlap locks (`without_overlapping()`). Then you only ever need **one** system cron entry calling `./bin/lynlua schedule:run` every minute.

## What You Will Learn

- How to define recurring Lua callbacks (`Schedule.call`) and scheduled queue jobs (`Schedule.job`).
- Every fluent frequency method and 5-field cron expression alias supported by `CronExpression`.
- How `without_overlapping()` uses non-blocking POSIX `flock` to prevent two slow runs from colliding.
- How to list and execute due tasks with `schedule:list` and `schedule:run`.

## Step 1: Register Tasks in `bootstrap.lua`

```lua
-- bootstrap.lua
local Schedule = require("lyn.schedule.schedule")
local Live = require("lyn.live.live")
local Queue = require("lyn.queue.queue")
local fs = require("lyn.util.fs")

return function(project)
  -- Store overlap lock files inside your project cache or /tmp
  Schedule.use_lock_directory(fs.join(project.root, ".lyn-cache", "locks"))

  -- 1. Run a Lua function directly every hour, skipping if previous run is still active
  Schedule.call("live:prune", function()
    Live.prune(3600)
    Queue.prune_progress(86400)
  end)
    :hourly()
    :without_overlapping()
    :describe("Prune expired realtime events and old completed job progress rows")

  -- 2. Dispatch a durable background job every day at 02:30
  Schedule.job("nightly_backup", { format = "sqlite" }, { queue = "maintenance" })
    :daily("02:30")
    :describe("Snapshot SQLite database to S3/R2 storage")

  -- 3. Custom 5-field cron expression (weekdays at 09:00)
  Schedule.call("standup:reminder", function()
    dispatch("send_standup_reminders", {})
  end)
    :cron("0 9 * * 1-5")
    :describe("Send weekday morning standup digest")

  -- 4. Cron alias support
  Schedule.call("monthly:billing", function()
    dispatch("generate_monthly_invoices", {})
  end)
    :cron("@monthly")
    :without_overlapping()
    :describe("Generate first-of-month invoices")
end
```

## Fluent Frequency Methods & Cron Syntax

### Fluent Methods on `Task`

| Method | Equivalent 5-Field Cron | Runs When |
| --- | --- | --- |
| `:every_minute()` | `* * * * *` | Every minute |
| `:every_five_minutes()` | `*/5 * * * *` | Minutes 0, 5, 10, ..., 55 |
| `:hourly()` | `0 * * * *` | Top of every hour (`:00`) |
| `:daily("HH:MM")` | `MM HH * * *` | Daily at `HH:MM` (default `"00:00"`) |
| `:weekly()` | `0 0 * * 0` | Sundays at `00:00` |
| `:monthly()` | `0 0 1 * *` | 1st of every month at `00:00` |
| `:cron(expr)` | Any 5-field Vixie expression or alias | Validated immediately on registration |
| `:without_overlapping()` | N/A | Acquires non-blocking `flock` lock; skips with `"skipped_overlap"` if locked |
| `:describe(text)` | N/A | Human-readable summary printed by `schedule:list` |

### Supported 5-Field Cron Expressions & Aliases

Fields are ordered: `minute (0-59)  hour (0-23)  day-of-month (1-31)  month (1-12)  day-of-week (0-6, 0 or 7 = Sunday)`.

Supports wildcards (`*`), steps (`*/15`, `5-45/10`), ranges (`1-5`), comma lists (`0,30`), and all standard aliases:
- `@yearly` / `@annually` (`0 0 1 1 *`)
- `@monthly` (`0 0 1 * *`)
- `@weekly` (`0 0 * * 0`)
- `@daily` / `@midnight` (`0 0 * * *`)
- `@hourly` (`0 * * * *`)
- `@every_minute` (`* * * * *`)

You can also inspect next run times programmatically:

```lua
local CronExpression = require("lyn.schedule.cron_expression")
local expr = CronExpression.parse("*/15 9-17 * * 1-5")
local due_now = expr:is_due(os.time())
local next_ts = expr:next_run_date(os.time()) -- scans up to 1 year ahead
```

### Time Zone, Daylight Saving and the Day Rule

Times are in the process's zone unless you set one: `Schedule.timezone("Europe/Berlin")`, `:timezone(...)` on a task, or `LYN_SCHEDULE_TZ`. As in Vixie cron, a fixed-time task doesn't run twice in a repeated hour and runs right after a skipped one, and when day-of-month and day-of-week are both restricted, it runs when **either** matches.

## Step 2: Inspect & Run Scheduled Tasks via CLI

List every registered task:

```bash
./bin/lynlua schedule:list --dir=my-app
```

```text
  0 * * * *       live:prune Prune expired realtime events and old completed job progress rows
  30 2 * * *      job:nightly_backup Snapshot SQLite database to S3/R2 storage
  0 9 * * 1-5     standup:reminder Send weekday morning standup digest
  @monthly        monthly:billing Generate first-of-month invoices
```

Execute all tasks due for the current minute:

```bash
./bin/lynlua schedule:run --dir=my-app
# Ran 2 scheduled task(s)
```

### Production Crontab Entry

Add a single line to your server's `crontab -e` (or a Kubernetes `CronJob` / systemd timer) running once per minute:

```cron
* * * * * cd /srv/my-app && /srv/lyn-lua/bin/lynlua schedule:run >> /srv/my-app/storage/logs/schedule.log 2>&1
```

## How `without_overlapping()` Prevents Collisions

Suppose a database export runs every 5 minutes, and one busy afternoon it takes 7 minutes. Without a lock, two copies run simultaneously and corrupt or double-send data.

When you chain `:without_overlapping()`, `Schedule.run_due()` hashes the task name (`sha256(t.name) .. ".lock"`), calls LuaJIT FFI non-blocking `flock` (`fs.flock_try`), and:
- If another process holds the lock, skips immediately and records `{ name = t.name, status = "skipped_overlap" }`.
- Otherwise executes the task in `pcall(...)` and unlocks `flock` automatically — and if the process crashes hard (`SIGKILL`), the OS kernel releases the `flock` lock automatically so you never get stuck with a stale lock file!

## Common Mistakes & Troubleshooting

- **Heavy slow work directly inside `Schedule.call(...)`**: Because `Schedule.run_due()` runs tasks sequentially in one invocation, prefer `Schedule.job("heavy_task", payload)` so the scheduler finishes in milliseconds and your `queue:work` workers process heavy tasks with retries and progress tracking!
- **Invalid cron expression error at startup**: `Task:cron(expr)` validates the 5 fields immediately during boot. Double-check field counts (5 fields, not 6 — seconds are not part of standard Vixie cron).
- **Tasks appear in `schedule:list` but never run**: Verify your system cron is invoking `./bin/lynlua schedule:run --dir=/abs/path/to/app` every minute and that `bootstrap.lua` is referenced in `lyn.json`.

## Try It Yourself

Add an `:every_minute()` task in `bootstrap.lua` that logs the current row count of a SQLite table, verify it with `./bin/lynlua schedule:list`, and run `./bin/lynlua schedule:run` to watch it execute cleanly.

## Next Steps

- Split large apps into independently scalable services with [Microservices & `--split` Mode](microservices.md).
- Deploy behind OpenResty / Nginx in [OpenResty & Nginx-Lua](openresty.md).
