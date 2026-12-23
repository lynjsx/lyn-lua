# Realtime `live()` Subscriptions

In a collaborative app — a Kanban board, live chat, auction, or background job status page — users expect to see updates the moment another user or background worker changes data, without hammering the browser Refresh button.

Lyn Lua's `live()` subsystem (`lyn.live.live` + `runtime/live.js`) gives you realtime updates in **one line of Lua**, with deny-by-default channel authorization, automatic SQLite table-write hooks, `Db.after_commit` transaction safety, ETag `304` cursor polling, cross-tab `BroadcastChannel` deduplication, Server-Sent Events (SSE), pure-Lua Redis RESP2, and Mercure HS256 JWT push hubs.

## What You Will Learn

- One-argument auto mode (`live(get_board())`) vs two-argument explicit channel mode (`live("room:42", initial)`).
- How `Live.watch("tasks")` connects `db("tasks")` writes to `_lyn_live_events` automatically — safely deferred until `COMMIT`.
- How deny-by-default channel authorization (`Live.channel(pattern, guard)`) stops unauthorized users from eavesdropping on private channels.
- How the browser client scales cleanly (multiplexed cursors, `ETag` `304`, adaptive backoff + jitter, cross-tab `BroadcastChannel`, SSE upgrade).
- How to plug in pure-Lua `RedisTransport` or `MercureTransport` for multi-node horizontal scale.

## Mental Model: How `live()` Works End-to-End

1. **Server SSR**: When a page runs `local snap = live(get_board())`, Lyn Lua records which SQLite tables `get_board()` reads (via `Live.track_reads`) and automatically subscribes the island to those `table:<name>` channels.
2. **Database Write**: Later, any user or background job calls `db("tasks"):insert(...)`, `:update(...)`, `:delete()`, `:increment()`, or `:upsert()`. Because `"tasks"` is registered with `Live.watch("tasks")`, `lyn.db.query` notifies `Live.notify_table("tasks", ...)`. If inside a `Db.transaction`, notification waits for `Db.after_commit` so uncommitted or rolled-back writes are **never** broadcast!
3. **Browser Update**: Connected clients receive the event from `/_lyn/live` (or Mercure/SSE hub), share it across sibling browser tabs via `BroadcastChannel('lyn:live')`, and automatically refresh `snap` in place. Pages that do not call `live()` ship **0 bytes** of `live.js`.

---

## Mode 1: One-Argument Auto Mode (`live(server_fn())`)

This is the simplest and most common pattern (used in `examples/kanban/ui/pages/index.lynl`):

```lua
-- app/boot.lua
local Live = require("lyn.live.live")
Live.watch("tasks")
Live.watch("sprints")
```

```lua
-- ui/pages/index.lynl
function get_board()
  return {
    sprint = db("sprints"):where("status", "active"):first(),
    tasks  = db("tasks"):order_by("position", "asc"):get(),
  }
end

-- @route('/')
function BoardPage()
  Page.title("SprintFlow — Live Board")
  -- 1-arg live(): runs get_board() on SSR, watches the tables it reads,
  -- and re-fetches get_board() whenever any watched table changes!
  local snap = live(get_board())
  local tasks = snap.tasks or {}

  return (
    <section>
      <h1>{snap.sprint and snap.sprint.name or "Sprint Board"} ({#tasks})</h1>
      <ul>
        {table_map(tasks, function(t)
          return <li key={t.id}><strong>{t.title}</strong> — {t.status}</li>
        end)}
      </ul>
    </section>
  )
end
```

## Mode 2: Explicit Channel Subscriptions (`live(channel, initial)`)

For custom rooms, per-user notifications, or background job progress (`"job:" .. job_id`), pass an explicit channel name and initial value:

```lua
-- app/boot.lua
local Live = require("lyn.live.live")

-- Deny-by-default! Every custom channel pattern MUST be explicitly registered:
Live.channel("room:{id}", function(user, params)
  if not user then return false end
  return db("room_members")
    :where("room_id", tonumber(params.id))
    :where("user_id", user.id)
    :exists()
end)

-- Public broadcast channel (pass `true` as guard):
Live.channel("announcements", true)
```

Publish events to a channel from any server function, webhook, or background job:

```lua
local Live = require("lyn.live.live")

-- @auth
function send_chat_message(room_id, text)
  local msg = { id = os.time(), author = Auth.user().name, text = trim(text) }
  Live.publish("room:" .. tostring(room_id), msg)
  return { ok = true }
end
```

Subscribe in your component:

```lua
function ChatRoom(roomId)
  local latest = live("room:" .. tostring(roomId), { author = "System", text = "Connected." })
  return (
    <section>
      <p><strong>{latest.author}:</strong> {latest.text}</p>
    </section>
  )
end
```

The channel can use parameters and plain locals, but not state: a page subscribes once, when it loads, so a channel that reads state is a compile error. Give the component the value as a parameter, as `roomId` above.

### Built-In Job Progress Channels (`job:{id}`)

```lua
-- @route('/report/{job_id}')
-- @param job_id int
function ReportProgress(job_id)
  local job = live("job:" .. job_id, job_progress(job_id))
  return <progress value={job.progress} max="100">{job.progress}%</progress>
end
```

Start the job with `dispatch(...)` and send the visitor there with `navigate("/report/" .. id)`. The page also hears when the job fails or will be retried (`job.status`).

You do not need to register a channel rule for `"job:{id}"`! `Live.can_subscribe` automatically delegates `"job:<id>"` authorization to `Queue.can_view_job(progress_row, user)` so only the user who dispatched the job (or an admin allowed by `Queue.job_guard`) can watch its live progress. Jobs without an owner can't be watched unless `Queue.job_guard` allows it.

### Publishing Inside a Transaction

An event must never announce a change that didn't happen. So when you call `Live.publish` inside a transaction (`Db.transaction(...)`, or a raw `BEGIN`), Lyn Lua holds the event until the outermost `COMMIT`, and drops it if the transaction rolls back:

```lua
local Db = require("lyn.db.db")
local Live = require("lyn.live.live")

-- @auth
function transfer(to_id, cents)
  Db.transaction(function()
    db("wallets"):where("user_id", Auth.id()):decrement("cents", cents)
    db("wallets"):where("user_id", to_id):increment("cents", cents)
    local r = Live.publish("wallet:" .. tostring(to_id), { received = cents })
    -- r == { pending = true, channel = "wallet:...", payload = {...} }: nothing sent yet
  end)
  -- the COMMIT has happened: subscribers of "wallet:<to_id>" get the event now
  return { ok = true }
end
```

This holds for a transaction on any of the app's databases, not only for the one that stores the events. Outside a transaction, `Live.publish` sends at once and returns the event (with its `id`, a time in milliseconds that only grows). Inside one, the return value has `pending = true` and no `id`, so don't rely on it there.

### What Table Events Contain

A `table:<name>` channel reaches every subscriber of that table, so its events say **which** columns a write filtered on, never the values (which could be an email address, a token or another user's id):

```json
{ "table": "wallets", "op": "update", "ctx": { "affected": 1, "columns": ["user_id"] } }
```

Builds before v0.1.0 sent `ctx.where` with the values; read `ctx.columns` instead. If subscribers need the new data, let `live(get_wallet())` fetch it again through your guarded server function (the auto mode does this for you).

---

## Security: Deny-by-Default Authorization

Never expose raw channels to unauthenticated browsers. In `lyn.live.live`:
- Every `GET /_lyn/live?channels=...` request checks `Live.can_subscribe(ch, Auth.user())` for **each** requested channel. If any channel is unregistered or its guard returns `false`, Lyn Lua rejects the entire request with HTTP `403 Forbidden`.
- A single request accepts between `1` and `32` channels (preventing query-amplification abuse).
- Signed hub tokens (`Live.sign_token(channels, 300)` / `Live.verify_token(token)`) use `HMAC-SHA256` with a key derived from `APP_KEY` for Live only, and constant-time signature checks.
- A guard that raises an error denies. Open streams are checked again every 15 seconds, so a sign-out or a lost permission ends them.

## Built-In Scalability Features (`runtime/live.js`)

Out of the box (using zero extra infrastructure, just your SQLite `_lyn_live_events` table), `runtime/live.js` already scales efficiently:

1. **Single multiplexed connection per page**: Even if 6 islands call `live(...)`, the browser sends only one `/_lyn/live?channels=a,b&since=42` request.
2. **ETag `304 Not Modified`**: When no new events occurred since `cursor`, the server returns `304` with an empty body. A page gets what it missed 50 events at a time; a stream from `lynlua serve` begins with up to 1,000, and a page that missed more than that polls for the rest.
3. **Adaptive backoff + ±15% jitter**: Polling intervals back off smoothly (`1s -> 2s -> 4s -> 8s`) when idle, reset immediately when an event arrives, pause completely when `document.hidden` is true, and add random jitter to avoid thundering herds.
4. **Cross-tab `BroadcastChannel`**: If a user opens 5 tabs of your app, events received in one tab are broadcast locally over `BroadcastChannel('lyn:live')` to the other 4 tabs.
5. **Event pruning**: `Live.publish` keeps `_lyn_live_events` bounded by itself. On a process's first event and then every 1,000th, it deletes rows older than a day and all but the newest 100,000. Change that with `Live.retention({ max_age = 3600, max_events = 20000, every = 500 })` in `app/boot.lua` (`false` turns a limit off, `every = 0` turns automatic pruning off). A page that comes back with a cursor older than what was kept misses those events, so keep `max_age` above the longest time you expect a page to be away. `Live.prune(seconds)` and `Live.prune_to(count)` still prune on demand, for example from `Schedule`.

## Scaling Across Multiple Nodes: Redis RESP2 & Mercure Hubs

### Pure-Lua Redis Transport (`lyn.live.redis_transport`)

```lua
local Live = require("lyn.live.live")

Live.use_redis({
  host = env("REDIS_HOST", "127.0.0.1"),
  port = tonumber(env("REDIS_PORT", 6379)),
  prefix = "myapp:live:",
  max_history = 200,
  executor = my_redis_executor, -- optional OpenResty resty.redis or socket callback
})
```

`RedisTransport` implements pure-Lua RESP2 framing (`encode_command`, `decode_reply`), publishes JSON events via `PUBLISH <prefix><channel> <json>`, and maintains a bounded ring buffer fallback when no external executor is attached.

### Pure-Lua Mercure SSE Hub (`lyn.live.mercure_transport`)

For instant zero-polling Server-Sent Events push across thousands of concurrent browsers, point Lyn Lua at a Mercure hub (such as Caddy with Mercure):

```lua
local Live = require("lyn.live.live")

Live.use_mercure({
  hub_url = env("MERCURE_HUB_URL", "http://127.0.0.1:3000/.well-known/mercure"),
  public_url = env("MERCURE_PUBLIC_URL", "https://hub.example.com/.well-known/mercure"),
  publisher_secret = env("MERCURE_PUBLISHER_JWT_KEY"),
  subscriber_secret = env("MERCURE_SUBSCRIBER_JWT_KEY"),
  topic_prefix = "https://myapp.example.com/live/",
})
```

Updates are published as **private** (the hub sends them only to subscribers whose token lists the topic); `private = false` makes them public to anyone who can reach the hub. In production both secrets must be at least 32 bytes.

`MercureTransport` signs HS256 publisher and subscriber JWTs in pure Lua (`MercureTransport.sign_jwt` / `verify_jwt`), pushes updates to the hub, and hands browsers a signed subscriber token so `runtime/live.js` upgrades automatically to native `EventSource` SSE — and falls back cleanly to cursor polling if the hub ever restarts!

## Seeing the Events in Development

[Lyn Studio](studio.md#live-hub) → **Activity → Live Hub** lists the channels, how many pages follow each, and the last 50 events, and sends a test event to a channel. With a database it shows the events of every process; without one only those of the server itself.

## Common Mistakes & Troubleshooting

- **Browser gets `403 Forbidden channel: ...` on `/_lyn/live`**: You subscribed to a channel that was not registered with `Live.watch("table")` or `Live.channel("pattern", guard)` in `app/boot.lua`.
- **Table updates do not trigger `live()`**: Check that `Live.watch("your_table")` is called in `app/boot.lua`, and that mutations go through `db("your_table"):insert/update/delete` (raw `Db.execute("UPDATE ...")` bypasses `Query` write hooks unless you also call `Live.notify_table("your_table", "update")`).
- **`_lyn_live_events` table grows large**: automatic pruning keeps a day and 100,000 events by default. Lower them with `Live.retention({ max_age = ..., max_events = ... })`, and check that nothing turned it off (`every = 0`).

## Try It Yourself

Run `./bin/lynlua serve examples/kanban`, open `http://127.0.0.1:8080/` in **two browser windows side by side**, drag a task card in Window A, and watch Window B update automatically!

## Next Steps

- Offload slow reports, CSV exports, and emails to [Background Job Queue](queue.md).
- Schedule recurring cleanup jobs in [Scheduled Tasks (Cron)](schedule.md).
