# Caching Patterns in Lyn Lua

Caching avoids doing the same expensive work twice — whether that is recompiling `.lynl` templates, running heavy SQL aggregations, or sending unchanged HTTP payloads over the network. Unlike frameworks that hide magic behind a single opaque layer, Lyn Lua gives you transparent, zero-dependency caching primitives at every tier of your stack.

## What You Will Learn

- How Lyn Lua's built-in `.lynl` compilation cache (`.lyn/cache` or `.lyn-cache`) works and how to freeze it for production.
- How HTTP caching (`ETag` / `304 Not Modified` and `Cache-Control`) reduces bandwidth for static files, browser runtime assets, and `live()` polling.
- How to implement a clean TTL in-process LuaJIT cache and a persistent SQLite cache table using `db()`.
- How to talk to Redis over pure-Lua TCP RESP2 (`lyn.live.redis_transport`) and use `ngx.shared` when deployed on OpenResty.
- How internal caches (`Auth`, `Permissions`, `RemoteRegistry`, `BrowserRuntime`) behave and when to call `clear_cache()`.

## Mental Model: Four Caching Layers

| Layer | Lifetime | Shared Across Processes? | Best For |
| --- | --- | --- | --- |
| **1. Compiler Cache (`.lyn/cache`)** | Disk (across restarts) | Yes | Compiled `.lynl` -> `.lua` files (`lynlua build`, `project:freeze()`) |
| **2. HTTP Cache (`Cache-Control`, `ETag`)** | Browser / CDN | N/A (client-side) | Static files in `public/`, `/_lyn/lyn.js?v=...`, `GET /_lyn/live` `304` responses |
| **3. In-Process LuaJIT Table** | Worker memory | Single process (or `ngx.shared` in OpenResty) | Fast read-heavy lookups (config, computed stats, feature flags) |
| **4. Persistent SQLite / Redis** | Disk / Network | Yes (multi-worker / multi-node) | Cross-restart caches, rate limits, distributed state |

---

## 1. Built-In Compiler Cache (`.lyn/cache` & `project:freeze()`)

Every time Lyn Lua compiles a `.lynl` file, `lyn.project` writes the generated Lua file to `<cacheDir>/compiled/<module>.<sha256>.lua` (default `.lyn-cache` or `.lyn/cache` as set in `lyn.json`). On subsequent requests, Lyn Lua hashes `mtime:size:sha256` and skips recompilation whenever the source file has not changed.

Pre-warm or clean the compiler cache from the CLI:

```bash
# Compile every .lynl file ahead of time (great for Docker builds & deploys)
./bin/lynlua build my-app
# or alias:
./bin/lynlua cache my-app

# Remove all compiled files so the next run compiles completely fresh
./bin/lynlua clear my-app
```

In production Lua entrypoints (such as OpenResty), call `project:freeze()` once on startup. That runs a full syntax check, writes `<cacheDir>/manifest.json`, and tells `project:refresh()` to skip filesystem scanning on every HTTP request!

```lua
local Lyn = require("lyn")
local project = Lyn.Project.from_config("lyn.json")
local problems = project:freeze()
assert(#problems == 0, "Build failed before startup")
local app = Lyn.App.new(project)
```

---

## 2. HTTP Caching (`Cache-Control` & `ETag` / `304`)

Lyn Lua automatically sends smart HTTP caching headers for built-in assets:

- **Versioned browser runtime** (`/_lyn/lyn.js?v=<sha256>`): `Cache-Control: public, max-age=31536000, immutable` (cached for 1 year because `?v=` changes automatically when runtime code changes).
- **Static files in `public/`**: `Cache-Control: no-cache` in dev HMR mode so stylesheet edits appear instantly, and `Cache-Control: public, max-age=3600` in production.
- **Pages and JSON for signed-in visitors**: a response to a request with a cookie or `Authorization` header, or one that sets a cookie, gets `Cache-Control: private, no-cache` unless your handler sets its own, so a CDN or shared proxy never hands one visitor's page to another. A `public` value on a response that sets a cookie is turned into `private, no-cache` too. Static files never set cookies.
- **Realtime `GET /_lyn/live`**: Emits weak `ETag: W/"live-<cursor>"` and responds with `304 Not Modified` (0-byte body) when `If-None-Match` matches and no new events have arrived.

You can use the exact same `ETag` + `304` pattern in your own JSON endpoints with `lyn.util.crypto` and `lyn.http.response`:

```lua
-- ui/api/catalog.lynl
local Response = require("lyn.http.response")
local crypto = require("lyn.util.crypto")
local json = require("lyn.util.json")

-- @route('GET', '/api/catalog')
-- @param req Request
function api_catalog(req)
  local items = db("products"):order_by("id", "asc"):get()
  local body = json.encode({ items = items })
  local etag = '"' .. crypto.sha256(body):sub(1, 16) .. '"'

  if req:header("if-none-match") == etag then
    return Response.new(304, {
      ["ETag"] = etag,
      ["Cache-Control"] = "public, max-age=60",
    }, "")
  end

  return Response.new(200, {
    ["Content-Type"] = "application/json; charset=utf-8",
    ["ETag"] = etag,
    ["Cache-Control"] = "public, max-age=60",
  }, body)
end
```

---

## 3. In-Process LuaJIT TTL Cache Pattern (Read-Through `remember`)

Because LuaJIT runs inside a persistent long-lived server process (both `./bin/lynlua serve` and OpenResty workers), a tiny Lua module gives you nanosecond-speed in-memory caching with TTL expiration and tag invalidation:

```lua
-- app/cache.lua
local M = {}
local entries = {} -- key -> { value = any, expires_at = int, tags = { [tag] = true } }

function M.get(key)
  local item = entries[key]
  if not item then return nil end
  if item.expires_at and item.expires_at <= os.time() then
    entries[key] = nil
    return nil
  end
  return item.value
end

function M.put(key, value, ttl_seconds, tags)
  local tag_set = {}
  for _, t in ipairs(tags or {}) do tag_set[t] = true end
  entries[key] = {
    value = value,
    expires_at = ttl_seconds and (os.time() + ttl_seconds) or nil,
    tags = tag_set,
  }
  return value
end

function M.remember(key, ttl_seconds, compute_fn, tags)
  local hit = M.get(key)
  if hit ~= nil then return hit end
  return M.put(key, compute_fn(), ttl_seconds, tags)
end

function M.forget(key)
  entries[key] = nil
end

function M.flush_tag(tag)
  for k, item in pairs(entries) do
    if item.tags[tag] then entries[k] = nil end
  end
end

function M.flush()
  entries = {}
end

return M
```

Use it inside any server function or endpoint — and invalidate it whenever you write to the underlying table:

```lua
local AppCache = require("app.cache")

function dashboard_metrics()
  return AppCache.remember("dashboard:metrics", 60, function()
    return {
      users = db("users"):count(),
      open_tasks = db("tasks"):where("status", "!=", "done"):count(),
      completed = db("tasks"):where("status", "done"):count(),
    }
  end, { "tasks" })
end

function complete_task(id)
  db("tasks"):where("id", id):update({ status = "done" })
  AppCache.flush_tag("tasks") -- immediately invalidate stale metrics!
  return { ok = true }
end
```

---

## 4. Persistent SQLite Cache Table Pattern

When you want cached values to survive server restarts or be shared across multiple processes (such as your web server and a `queue:work` process) without adding Redis, store them in a SQLite table using `Schema` and `db():upsert(...)`:

```lua
-- app/db_cache.lua
local Schema = require("lyn.db.schema")
local Db = require("lyn.db.db")
local json = require("lyn.util.json")

local M = {}

function M.ensure_table()
  Schema.create("_app_cache", function(t)
    t:string("key", 191):unique()
    t:text("value")
    t:integer("expires_at")
    t:index("expires_at")
  end, { if_not_exists = true })
end

function M.put(key, value, ttl_seconds)
  M.ensure_table()
  local exp = os.time() + (tonumber(ttl_seconds) or 300)
  Db.table("_app_cache"):upsert(
    { key = key, value = json.encode(value), expires_at = exp },
    { "key" },
    { "value", "expires_at" }
  )
end

function M.get(key)
  M.ensure_table()
  local row = Db.table("_app_cache"):where("key", key):first()
  if not row then return nil end
  if tonumber(row.expires_at) <= os.time() then
    Db.table("_app_cache"):where("key", key):delete()
    return nil
  end
  local val, err = json.decode(row.value)
  return not err and val or nil
end

function M.prune()
  M.ensure_table()
  return Db.table("_app_cache"):where("expires_at", "<=", os.time()):delete()
end

return M
```

Combine `M.prune()` with a scheduled task (`Schedule.call("cache:prune", DbCache.prune):hourly()`) so expired rows stay tidy automatically!

---

## 5. Pure-Lua Redis RESP2 & OpenResty `ngx.shared`

### Pure-Lua RESP2 Codec (`lyn.live.redis_transport`)

Lyn Lua ships a zero-dependency RESP2 wire encoder/decoder (`RedisTransport.encode_command(...)` and `RedisTransport.decode_reply(buf)`) for talking to Redis, Valkey, or Dragonfly over raw sockets or an OpenResty `resty.redis` executor:

```lua
local RedisTransport = require("lyn.live.redis_transport")

-- Encode standard Redis RESP2 frames with zero external libraries:
local wire_set = RedisTransport.encode_command("SET", "pricing:v1", '{"pro":29}', "EX", "300")
local wire_get = RedisTransport.encode_command("GET", "pricing:v1")

-- Decode RESP2 replies (+Simple, -Error, :Integer, $Bulk, *Array):
local value, next_pos, err = RedisTransport.decode_reply("$10\r\n{\"pro\":29}\r\n")
```

### Shared-Memory Cache on OpenResty (`ngx.shared.DICT`)

When deploying on OpenResty with multiple Nginx worker processes, Lua module locals are per-worker, whereas `ngx.shared.DICT` is shared atomically across **all** workers on that host:

```nginx
http {
  lua_shared_dict lyn_cache 32m;
}
```

```lua
local dict = ngx.shared.lyn_cache
dict:set("catalog:v1", json.encode(data), 300) -- TTL 300 seconds
local raw = dict:get("catalog:v1")
```

---

## 6. Built-In Framework Internal Caches

Lyn Lua maintains small internal caches for speed and clears request-scoped ones automatically at the start of every `App:handle(req)` call:

| Subsystem | What Is Cached | Reset / Invalidation |
| --- | --- | --- |
| `Auth` (`lyn.auth.auth`) | Current request's loaded user row | Cleared automatically per request (`Auth.clear_cache()`), and on `Auth.login`/`logout` |
| `Permissions` (`lyn.permissions`) | Effective permissions per user ID | Cleared per request (`Permissions.clear_cache()`), and on any role/group mutation |
| `BrowserRuntime` (`lyn.runtime.browser_runtime`) | Minified JS runtime file contents & version hash | `BrowserRuntime.reset()` |
| `BrowserFunctions` (`lyn.runtime.browser_functions`) | Decoded `runtime/dist/lua.json` tree-shake map | `BrowserFunctions.reset()` |
| `RemoteRegistry` (`lyn.ui.remote_registry`) | Fetched GitHub `registry.json` by `repo@branch` | `RemoteRegistry.clear_cache()` or `force_refresh = true` |

## Common Mistakes & Troubleshooting

- **Caching per-user private data under a shared key**: Never cache user-specific data under `"dashboard"`; always scope the key by user ID (`"dashboard:user:" .. tostring(user.id)`), and never set `Cache-Control: public` on authenticated responses (use `Cache-Control: private, no-store`).
- **Forgetting to invalidate on write**: Whenever you add a cache read (`AppCache.remember("tasks:summary", ...)`), immediately write the matching invalidation (`AppCache.flush_tag("tasks")`) in every create/update/delete function.
- **Unbounded in-memory cache growth**: Always set a TTL and avoid caching unbounded keys derived directly from raw query strings or arbitrary user IDs without an upper bound.

## Try It Yourself

Add `app/cache.lua` to your starter app, wrap an expensive query in `AppCache.remember("stats", 30, ...)`, and check Lyn Studio's **Profiler** tab (`/_lyn/studio`) before and after — watch the SQL query count drop to `0` on cached requests!

## Next Steps

- Accept file uploads and generate presigned S3/R2 URLs in [File Uploads & Cloud Storage](uploads-and-storage.md).
- Send HTML emails with `.lynl` templates in [Mail & Notifications](mail.md).
