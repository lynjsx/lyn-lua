# OpenResty & Nginx-Lua Integration (`lyn.integration.openresty`)

The built-in `./bin/lynlua serve` server is awesome for local development, prototypes, and single-process apps. When you are ready for high-concurrency production traffic behind TLS, HTTP/2, load balancing, and multi-worker Nginx processes, **OpenResty** (Nginx embedded with LuaJIT!) is a natural home for Lyn Lua — because OpenResty already runs LuaJIT natively inside every Nginx worker!

`lyn.integration.openresty` gives you two zero-dependency integration paths:
1. **Full-App Mode (`OpenResty.handle_ngx(app, ngx)`)**: Serve your entire Lyn Lua application (pages, layouts, endpoints, RPCs, Live, Admin Console) directly from Nginx `content_by_lua_block`.
2. **Island Mode (`OpenResty.island(app, component_fqn, props)`)**: Embed individual reactive `.lynl` islands inside an existing **Lapis**, **Sailor**, or custom Nginx-Lua template without rewriting your whole app!

## What You Will Learn

- How to configure `nginx.conf` (`init_by_lua_block` + `content_by_lua_block`) to boot Lyn Lua once per master process and serve requests with zero per-request recompilation.
- How `OpenResty.handle_ngx(app, ngx)` bridges Nginx requests, headers, cookies, and response bodies.
- How to embed single reactive `.lynl` islands inside Lapis or other Lua template engines via `OpenResty.island()`.
- Production checklists for `project:freeze()`, `APP_ENV=production`, static assets, and `App:admin()`.

## Without Nginx: A Folder You Can Copy (`build --out`)

```bash
./bin/lynlua build my-app --out=dist
rsync -a dist/ server:/srv/my-app/          # without --delete: the server's own files stay
ssh server 'cd /srv/my-app && ./lynlua migrate && ./start --host=127.0.0.1'
```

`dist` holds the app, the framework and two scripts: `./start` serves the app in production mode, with every page compiled once at the start, and `./lynlua` runs the other commands (`migrate`, `queue:work`, `schedule:work`). The server needs LuaJIT 2.1, `libsqlite3`, `libcrypto` and `curl`, but no lyn-lua checkout.

- **Left out**: `.env` files, keys, databases and logs (the command lists them), and the folders `storage/`, `tests/`, `node_modules/` and hidden ones. Put the server's settings in `app/.env`; without an `APP_KEY` of 32 bytes it doesn't start.
- **Building again** into the same folder replaces what the last build wrote and leaves everything else, so `app/.env` and `app/storage/` survive an update. Restart the app afterwards.
- It is one process that answers one request at a time, over plain HTTP. Put a proxy with HTTPS in front (and set `LYN_TRUSTED_PROXIES`); for several workers use OpenResty, with `lua_package_path` on `lyn/lua` and the app in `app/`.

## Full-App Deployment in OpenResty (`handle_ngx`)

### 1. Create a Production Boot Module (`openresty_app.lua`)

Pre-compile and freeze your project once at startup so Nginx workers never scan the filesystem per request:

```lua
-- /srv/my-app/openresty_app.lua
local Lyn = require("lyn")
local Cors = require("lyn.http.cors")

local project = Lyn.Project.from_config("/srv/my-app/lyn.json")
local problems = project:freeze()
if #problems > 0 then
  error("Lyn Lua build failed: " .. tostring(problems[1]))
end

-- App.new loads /srv/my-app/.env first (variables nginx passes with `env` win), then checks
-- APP_KEY and reads the LYN_* security options
local app = Lyn.App.new(project, {
  hsts = true,                               -- once the whole domain is on HTTPS
  -- trusted_proxies = { "10.0.0.0/8" },     -- only if a load balancer sits in front of nginx
})

-- Middleware only this server needs (the app's own belongs in app/boot.lua: project:use)
app:use(Cors.new({ allowed_origins = { "https://app.example.com" }, credentials = true }))

-- Enable production Admin Console (requires ability, guard, authenticate, or LYN_ADMIN_PASSWORD)
app:admin({
  title = "My App Admin",
  ability = "admin",
  allowed_hosts = { "app.example.com" },
})

return app
```

### 2. Configure `nginx.conf`

Notice two smart OpenResty optimizations below:
- Nginx serves static files from `public/` directly from disk (`try_files`) at native C speed.
- `init_by_lua_block` loads the frozen `app` before workers fork (copy-on-write memory sharing!), and `content_by_lua_block` handles every dynamic route via `OpenResty.handle_ngx(app, ngx)`.

```nginx
worker_processes auto;

events {
  worker_connections 4096;
}

http {
  include       mime.types;
  default_type  application/octet-stream;

  # Point LuaJIT to both lyn-lua's lua/ directory and your app root
  lua_package_path "/srv/lyn-lua/lua/?.lua;/srv/lyn-lua/lua/?/init.lua;/srv/my-app/?.lua;;";

  # Optional shared dictionary for cross-worker caching (see docs/cache.md)
  lua_shared_dict lyn_cache 32m;

  init_by_lua_block {
    _G.LYN_APP = require("openresty_app")
    _G.LYN_OPENRESTY = require("lyn.integration.openresty")
  }

  server {
    listen 80;
    server_name app.example.com;

    root /srv/my-app/public;

    # Increase max upload size if your endpoints accept file uploads
    client_max_body_size 16m;

    # Serve static files directly via Nginx; pass everything else to Lyn Lua
    location / {
      try_files $uri @lyn;
    }

    location @lyn {
      content_by_lua_block {
        _G.LYN_OPENRESTY.handle_ngx(_G.LYN_APP, ngx)
      }
    }
  }
}
```

### What `OpenResty.handle_ngx(app, ngx)` Does Internally

1. Calls `ngx.req.read_body()` so POST JSON and multipart bodies are loaded (also from the temporary file nginx writes large ones to).
2. Reads `ngx.req.get_method()`, `ngx.var.request_uri`, `ngx.req.get_headers()`, `ngx.req.get_body_data()`, and `ngx.var.remote_addr`.
3. Constructs a `lyn.http.request` (`Request.new(...)`, with `remote_addr` as `raw_peer`: who connected) and runs `app:handle(req)`.
4. Refuses ambiguous requests: more than 100 headers (`431`), or a second `Host`, `Origin`, `Authorization` and the like (`400`).
5. Copies `res.status`, `res.headers`, multi-value `res.cookies` (`Set-Cookie`), and prints `res.body` via `ngx.print` (skipping body on `HEAD` requests).

### One Request at a Time per Worker

Lyn keeps the current request (session, signed-in user, permissions, page state) in module variables. If a handler waits (a cosocket, `ngx.sleep`, a subrequest), nginx starts another request in the same worker, which would replace them. `handle_ngx` therefore runs one request at a time per worker; others wait, and get a `503` after `OpenResty.LOCK_TIMEOUT` (10) seconds. Two consequences:

- Set `worker_processes` for the number of requests you want in parallel, and move slow calls to the [queue](queue.md).
- Don't call `ngx.exit()` inside a handler: it skips the code that ends the turn, and the worker then answers nobody for up to `OpenResty.LOCK_EXPIRY` (60) seconds. Return a `Response` instead.

## Embedding Single Reactive Islands (`OpenResty.island`)

Already have a large **Lapis** or **Sailor** web app and want to drop one reactive `.lynl` widget (like a `<LiveSearch />` or `<Counter />`) into an existing page?

1. Mount `/_lyn/lyn.js` and `/_lyn/rpc` to `OpenResty.handle_ngx(lyn_app, ngx)` in your Nginx or Lapis router so the browser runtime and RPC calls work.
2. Include `<script defer data-lyn-runtime src="/_lyn/lyn.js"></script>` in your existing template `<head>`.
3. Render any `.lynl` component inside your template with `OpenResty.island(app, component_fqn, props)`:

```lua
-- Inside a Lapis controller or template helper:
local OpenResty = require("lyn.integration.openresty")
local widget_html = OpenResty.island(_G.LYN_APP, "ui.components.Counter.Counter", { initial = 5 })
```

Then output `widget_html` unescaped inside your host template (`<%- widget_html %>` in etlua).

## Production Security Checklist for OpenResty

1. **Set `APP_ENV=production` and a 32+ byte `APP_KEY`** in the project's `.env` (the worker must be able to read it, and nobody else), or in the environment (`env APP_ENV; env APP_KEY;` in `nginx.conf` main context so OpenResty passes them to LuaJIT). `App.new` loads `.env` first, and a variable nginx passes wins over it; without the key it refuses to start in production. See [Upgrading](upgrading.md) for the other production defaults.
2. **Never call `app:hot()` or `app:studio()` in production** — Lyn Lua explicitly refuses both when `APP_ENV=production` or `LYN_ENV=production`.
3. **Configure persistent sessions**: Set `Session.configure({ directory = ... })` in `app/boot.lua` (otherwise in-memory sessions will not be shared across multiple Nginx worker processes!).
4. **Enable SQLite WAL mode**: `Db.connect("sqlite:...", { wal = true })` allows multiple Nginx workers to read concurrently while writes serialize cleanly via `BEGIN IMMEDIATE` + `busy_timeout = 5000`.
5. **Connect to SQLite after the fork**: use `Db.register(...)` (it connects at the first query), not `Db.connect(...)`, in anything `init_by_lua_block` runs. A SQLite connection must not be shared by several processes.
6. **Large upload bodies** are read from nginx's temp file; keep `client_max_body_size` near your `max_body_bytes`.

## Common Mistakes & Troubleshooting

- **`env("APP_KEY")` returns `nil` inside OpenResty**: Nginx strips OS environment variables from worker processes by default! Put the variable in the project's `.env` (`Lyn.App.new` loads it), or declare `env APP_ENV; env APP_KEY; env LYN_ADMIN_PASSWORD_HASH;` at the top level of `nginx.conf`. If `.env` isn't in the project root, name it in `lyn.json` (`"env": "/etc/my-app/app.env"`).
- **Users randomly appear logged out on multi-worker OpenResty**: Each Nginx worker has its own Lua memory. If `Session.configure({ directory = ... })` is not set, Worker 1 creates a session in memory and Worker 2 cannot see it! Configure a shared `directory` path on disk.
- **Forgetting `project:freeze()`**: Without `project:freeze()`, every worker re-checks `.lynl` mtimes on every request. Freezing compiles once and cuts request latency dramatically.

## Try It Yourself

Test `OpenResty.handle_ngx(app, mock_ngx)` right from LuaJIT without installing Nginx by passing a small mock `ngx` table (`req = { get_method = ..., get_headers = ... }`, `var = { request_uri = "/" }`, `header = {}`, `print = ...`) — the exact pattern verified in `tests/test_uikit_lsp_cli_testing.lua`!

## Next Steps

- Learn how instant state-preserving HMR works in [Hot Reloading (HMR)](hot-reloading.md).
- Explore Lyn Studio's profiler and SQL runner in [Lyn Studio (`/_lyn/studio`)](studio.md).
