# Caching Patterns in Lyn Lua

Caching avoids doing the same expensive work twice — whether that is recompiling `.lynl` templates, running heavy SQL aggregations, or sending unchanged HTTP payloads over the network. Unlike frameworks that hide magic behind a single opaque layer, Lyn Lua gives you transparent, zero-dependency caching primitives at every tier of your stack.

## What You Will Learn

- How Lyn Lua's built-in `.lynl` compilation cache (`.lyn/cache` or `.lyn-cache`) works and how to freeze it for production.
- How HTTP caching (`ETag` / `304 Not Modified` and `Cache-Control`) reduces bandwidth for static files, browser runtime assets, and `live()` polling.
- How to keep slow results with `Cache.remember`, in memory, in files, in Redis or in an OpenResty shared dictionary.
- How internal caches (`Auth`, `Permissions`, `RemoteRegistry`, `BrowserRuntime`) behave and when to call `clear_cache()`.

## Mental Model: Three Caching Layers

| Layer | Lifetime | Shared Across Processes? | Best For |
| --- | --- | --- | --- |
| **1. Compiler Cache (`.lyn/cache`)** | Disk (across restarts) | Yes | Compiled `.lynl` -> `.lua` files (`lynlua build`, `project:freeze()`) |
| **2. HTTP Cache (`Cache-Control`, `ETag`)** | Browser / CDN | N/A (client-side) | Static files in `public/`, `/_lyn/lyn.js?v=...`, `GET /_lyn/live` `304` responses |
| **3. Application cache (`Cache`)** | Memory, files or Redis | Depends on the store | Slow queries, answers of other companies' APIs |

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

## 3. The Application Cache (`Cache`)

```lua
function dashboard_metrics()
  return Cache.remember("dashboard:metrics", 60, function()
    return {
      users = db("users"):count(),
      open_tasks = db("tasks"):where("status", "!=", "done"):count(),
    }
  end)
end

function complete_task(id)
  db("tasks"):where("id", id):update({ status = "done" })
  Cache.forget("dashboard:metrics") -- the next visitor sees the new numbers
  return { ok = true }
end
```

`Cache.remember(key, seconds, fn)` gives the kept value, or runs `fn` and keeps what it returns. `Cache` is there in every `.lynl` file and in `bootstrap.lua`; other Lua files use `require("lyn.cache")`.

| Call | What it does |
| --- | --- |
| `Cache.remember(key, ttl, fn)` | The kept value, or `fn()`'s, kept for `ttl` seconds. An error in `fn` is raised and nothing is kept; nor is `nil`. |
| `Cache.get(key, default)` | The value, or `default` (or `nil`) when there is none. |
| `Cache.put(key, value, ttl)` | Keeps a value for `ttl` seconds; without `ttl`, until it is forgotten. `false` when the store couldn't take it. |
| `Cache.has(key)` | Whether there is a value. |
| `Cache.forget(key)` | Deletes one value. `false` when the store couldn't be reached: the old value may come back. |
| `Cache.flush()` | Deletes every value of this cache. |

Values are kept as JSON in every store: strings (UTF-8), numbers, booleans and tables of them. You get a copy, so changing it doesn't change the cache; functions and binary data are refused with an error.

### Choosing a Store

Memory is the default and needs no setup. Choose another one in `bootstrap.lua`:

```lua
return function(project)
  Cache.use_file(project.root .. "/storage/cache")     -- or one of these:
  -- Cache.use_memory({ max_entries = 10000 })
  -- Cache.use_redis({ host = env("REDIS_HOST", "127.0.0.1"), password = env("REDIS_PASSWORD"), prefix = "shop:" })
  -- Cache.use_shared("lyn_cache")                     -- OpenResty: lua_shared_dict lyn_cache 32m;
end
```

| Store | Who shares it | Notes |
| --- | --- | --- |
| `use_memory` | This process | Gone after a restart. When it is full, the tenth that was stored longest ago makes room. |
| `use_file` | All processes of one machine | Survives restarts. Private files (0600) in a private directory. |
| `use_redis` | All machines | `host`, `port`, `username`, `password`, `db`, `prefix` (`"lyn:cache:"`), `timeout_ms` (1000). |
| `use_shared` | All workers of one OpenResty server | Nginx drops the least used values when the dictionary is full. |

Redis is spoken to over a plain TCP socket, **without TLS**: keep it on the same machine or a private network. When it can't be reached, every read is a miss for the next 2 seconds and the error goes to the log, so pages get slower but still work. Under OpenResty that socket blocks the worker while it waits; pass `executor = function(cmd, ...) ... end` with `lua-resty-redis` there.

Two processes that miss at the same moment both run `fn`. `Cache.flush()` on Redis deletes only the keys under `prefix`, so give each app its own.

---

## 4. Built-In Framework Internal Caches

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
- **Forgetting to invalidate on write**: Whenever you add a cache read (`Cache.remember("tasks:summary", ...)`), immediately write the matching invalidation (`Cache.forget("tasks:summary")`) in every create/update/delete function.
- **Unbounded in-memory cache growth**: The memory store has a limit (`max_entries`); files and Redis don't. Always set a TTL, and don't build keys from raw query strings.

## Try It Yourself

Wrap an expensive query in `Cache.remember("stats", 30, ...)`, and check Lyn Studio's **Profiler** tab (`/_lyn/studio`) before and after — watch the SQL query count drop to `0` on cached requests!

## Next Steps

- Accept file uploads and generate presigned S3/R2 URLs in [File Uploads & Cloud Storage](uploads-and-storage.md).
- Send HTML emails with `.lynl` templates in [Mail & Notifications](mail.md).
