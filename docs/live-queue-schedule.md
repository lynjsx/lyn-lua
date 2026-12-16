# Realtime `live()`, Durable Queue & Cron Scheduler

## Realtime `live()` Subscriptions

```lua
local snap = live(get_board())
-- or explicit channel:
local status = live("job:" .. job_id, initial_status)
```

`lyn.live.live` tracks SQLite reads/writes automatically and streams updates over ETag `304` polling, native SSE (`/_lyn/live`), pure-Lua **Redis RESP2** (`lyn.live.redis_transport`), or **Mercure** (`lyn.live.mercure_transport`).

## Durable Job Queue (`lyn.queue.queue`)

- SQLite-backed durable jobs with priorities, delayed execution, exponential retry backoff, dead-letter recovery, and live job progress reporting.
- CLI: `lynlua queue:work`, `lynlua queue:status`, `lynlua queue:failed`, `lynlua queue:retry`.

## 5-Field Cron Scheduler (`lyn.schedule.schedule`)

- Standard 5-field cron parsing (`lyn.schedule.cron_expression`) with overlap locks.
- CLI: `lynlua schedule:list`, `lynlua schedule:run`, `lynlua schedule:work`.
