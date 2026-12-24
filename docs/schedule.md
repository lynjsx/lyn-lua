# Scheduled Tasks & Cron Runner (`lyn.schedule`)

Instead of scattering dozens of brittle commands across a server's `crontab`, Lyn Lua lets you define every recurring task in one readable Lua file (`app/boot.lua`) using a pure-Lua **5-field Vixie Cron evaluator** (`lyn.schedule.cron_expression`), fluent schedule helpers (`every_minute`, `daily`, `weekly`, `monthly`), and POSIX `flock` overlap locks (`without_overlapping()`). Then you only ever need **one** system cron entry calling `./bin/lynlua schedule:run` every minute.

## What You Will Learn

- How to define recurring Lua callbacks (`Schedule.call`) and scheduled queue jobs (`Schedule.job`).
- Every fluent frequency method and 5-field cron expression alias supported by `CronExpression`.
- How `without_overlapping()` uses non-blocking POSIX `flock` to prevent two slow runs from colliding.
- How to list and execute due tasks with `schedule:list`, `schedule:run` and `schedule:work`.

## Step 1: Register Tasks in `app/boot.lua`

```lua
-- app/boot.lua
local Schedule = require("lyn.schedule.schedule")
local Live = require("lyn.live.live")
local Queue = require("lyn.queue.queue")
local fs = require("lyn.util.fs")

return function(project)
  -- Times below are Berlin wall-clock times, whatever zone the server runs in
  Schedule.timezone("Europe/Berlin")

  -- Optional: where without_overlapping() keeps its lock files. The CLI already uses
  -- <cache>/schedule-locks; never a shared, predictable /tmp path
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

`app/boot.lua` sees the names `.lynl` files have: `db`, `dispatch`, `validate`, `env`, `Db`, `Queue`, `Schedule` and so on. Other Lua files `require` what they use.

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
| `:cron(expr)` | Any 5-field Vixie expression or alias | A mistake in it stops this task only, and `schedule:list` names it |
| `:without_overlapping()` | N/A | Acquires non-blocking `flock` lock; skips with `"skipped_overlap"` if locked, and fails when the lock file can't be opened |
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
local next_ts = expr:next_run_date(os.time()) -- nil when it isn't due within four years
```

### Time Zone, Daylight Saving and the Day Rule

**Which clock?** `:daily("02:30")` means 02:30 on a wall clock, so Lyn Lua needs to know which one. It uses, in order: `:timezone("...")` on the task, `Schedule.timezone("...")`, the `LYN_SCHEDULE_TZ` variable, and finally the zone of the server process. Servers often run in UTC, so set the zone your times are written in:

```lua
Schedule.timezone("Europe/Berlin")                 -- every task
Schedule.job("payroll", {}):daily("06:00"):timezone("Asia/Manila") -- just this task
```

**Daylight saving.** Twice a year the wall clock jumps. Lyn Lua follows Vixie cron's rules, so a task neither runs twice nor gets lost:

| Day (Europe/Berlin, 2026) | What the clock does | `:daily("02:30")` | `:cron("*/30 * * * *")` |
| --- | --- | --- | --- |
| March 29 | 02:00 jumps to 03:00; 02:30 never happens | Runs at 03:00, right after the skipped hour | Follows the real clock (03:00, 03:30, ...) |
| October 25 | 03:00 goes back to 02:00; 02:30 happens twice | Runs at the first 02:30 only | Runs in both 02:30s (it runs every 30 minutes of real time) |

The rule: tasks with a fixed minute and hour run once per day, and tasks with `*` in the minute or hour follow real time.

```lua
local CronExpression = require("lyn.schedule.cron_expression")
local daily = CronExpression.parse("30 2 * * *")
-- 2026-03-29 01:00 UTC is 03:00 in Berlin, the first minute after the skipped hour
print(daily:is_due(1774746000, "Europe/Berlin"))   -- true
-- 2026-10-25 01:30 UTC is the second 02:30 in Berlin
print(daily:is_due(1792891800, "Europe/Berlin"))   -- false
```

**The day rule.** When you restrict **both** the day of the month and the day of the week, the task runs when **either** matches, as in every Vixie-style cron (builds before v0.1.0 required both). `0 9 1 * 1` runs at 09:00 on the 1st of each month **and** on every Monday. To run on "the first Monday", restrict one field and check the other in Lua:

```lua
Schedule.call("first-monday-report", function()
  if tonumber(os.date("%d")) <= 7 then dispatch("monthly_report", {}) end
end):cron("0 9 * * 1")
```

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

### Without Cron: `schedule:work`

```bash
./bin/lynlua schedule:work --dir=my-app
# Running 4 scheduled task(s) when they are due. Ctrl-C stops.
```

`schedule:work` stays running and does every minute what `schedule:run` does once: handy in development, and in a container without cron. A failing task is reported and the loop goes on; Ctrl-C and `SIGTERM` wait for the tasks that are running.

When tasks take longer than a minute, the ones that became due meanwhile run once, late (up to an hour back). Run it under systemd or your container's restart policy, start **one** of them (two would run every task twice), and restart it after a deploy so it sees the new code.

## In Development: Run Now in Lyn Studio

The dev server doesn't start tasks. [Lyn Studio](studio.md#schedules) → **Activity → Schedules** lists them with their next and last run, and **Run now** runs one in a process of its own, due or not.

## How `without_overlapping()` Prevents Collisions

Suppose a database export runs every 5 minutes, and one busy afternoon it takes 7 minutes. Without a lock, two copies run simultaneously and corrupt or double-send data.

When you chain `:without_overlapping()`, `Schedule.run_due()` hashes the task name (`sha256(t.name) .. ".lock"`), calls LuaJIT FFI non-blocking `flock` (`fs.flock_try`), and:
- If another process holds the lock, skips immediately and records `{ name = t.name, status = "skipped_overlap" }`.
- Otherwise executes the task in `pcall(...)` and unlocks `flock` automatically — and if the process crashes hard (`SIGKILL`), the OS kernel releases the `flock` lock automatically so you never get stuck with a stale lock file!

## Common Mistakes & Troubleshooting

- **Heavy slow work directly inside `Schedule.call(...)`**: Because `Schedule.run_due()` runs tasks sequentially in one invocation, prefer `Schedule.job("heavy_task", payload)` so the scheduler finishes in milliseconds and your `queue:work` workers process heavy tasks with retries and progress tracking!
- **A task never runs**: `lynlua schedule:list` and Lyn Studio say `Never runs` and why when its cron expression, its time (`daily("25:00")`) or its time zone can't be read. The other tasks go on. Small container images often come without time zone files, and then no zone but `UTC` is known: install the `tzdata` package. An expression has 5 fields, not 6: seconds aren't part of it.
- **A task runs an hour early or late**: the server's zone isn't the one your times are written in (cloud servers usually run in UTC). Set `Schedule.timezone(...)` or `LYN_SCHEDULE_TZ`.
- **A task with both day fields runs more often than expected**: day-of-month and day-of-week are ORed (see [the day rule](#time-zone-daylight-saving-and-the-day-rule)).
- **Tasks appear in `schedule:list` but never run**: Verify your system cron is invoking `./bin/lynlua schedule:run --dir=/abs/path/to/app` every minute and that `app/boot.lua` is referenced in `lyn.json`.

## Try It Yourself

Add an `:every_minute()` task in `app/boot.lua` that logs the current row count of a SQLite table, verify it with `./bin/lynlua schedule:list`, and run `./bin/lynlua schedule:run` to watch it execute cleanly.

## Next Steps

- Split large apps into independently scalable services with [Microservices & `--split` Mode](microservices.md).
- Deploy behind OpenResty / Nginx in [OpenResty & Nginx-Lua](openresty.md).
