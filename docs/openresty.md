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

local app = Lyn.App.new(project)

-- Optional global middleware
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

1. Calls `ngx.req.read_body()` so POST JSON and multipart bodies are loaded.
2. Reads `ngx.req.get_method()`, `ngx.var.request_uri`, `ngx.req.get_headers()`, `ngx.req.get_body_data()`, and `ngx.var.remote_addr`.
3. Constructs a `lyn.http.request` (`Request.new(...)`) and runs `app:handle(req)`.
4. Copies `res.status`, `res.headers`, multi-value `res.cookies` (`Set-Cookie`), and prints `res.body` via `ngx.print` (skipping body on `HEAD` requests).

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

1. **Set `APP_ENV=production` and a 32+ byte `APP_KEY`** in your environment (`env APP_ENV; env APP_KEY;` in `nginx.conf` main context so OpenResty exposes them to LuaJIT!).
2. **Never call `app:hot()` or `app:studio()` in production** — Lyn Lua explicitly refuses both when `APP_ENV=production` or `LYN_ENV=production`.
3. **Configure persistent sessions**: Set `Session.configure({ directory = ... })` in `bootstrap.lua` (otherwise in-memory sessions will not be shared across multiple Nginx worker processes!).
4. **Enable SQLite WAL mode**: `Db.connect("sqlite:...", { wal = true })` allows multiple Nginx workers to read concurrently while writes serialize cleanly via `BEGIN IMMEDIATE` + `busy_timeout = 5000`.
5. **Handle large upload bodies**: Set `lua_need_request_body on;` or ensure `client_body_buffer_size` matches `client_max_body_size` so `ngx.req.get_body_data()` keeps uploaded files in memory rather than spilling to a temp file.

## Common Mistakes & Troubleshooting

- **`env("APP_KEY")` returns `nil` inside OpenResty**: Nginx strips OS environment variables from worker processes by default! Declare `env APP_ENV; env APP_KEY; env LYN_ADMIN_PASSWORD_HASH;` at the top level of `nginx.conf`, or load a `.env` file in `bootstrap.lua`.
- **Users randomly appear logged out on multi-worker OpenResty**: Each Nginx worker has its own Lua memory. If `Session.configure({ directory = ... })` is not set, Worker 1 creates a session in memory and Worker 2 cannot see it! Configure a shared `directory` path on disk.
- **Forgetting `project:freeze()`**: Without `project:freeze()`, every worker re-checks `.lynl` mtimes on every request. Freezing compiles once and cuts request latency dramatically.

## Try It Yourself

Test `OpenResty.handle_ngx(app, mock_ngx)` right from LuaJIT without installing Nginx by passing a small mock `ngx` table (`req = { get_method = ..., get_headers = ... }`, `var = { request_uri = "/" }`, `header = {}`, `print = ...`) — the exact pattern verified in `tests/test_uikit_lsp_cli_testing.lua`!

## Next Steps

- Learn how instant state-preserving HMR works in [Hot Reloading (HMR)](hot-reloading.md).
- Explore Lyn Studio's profiler and SQL runner in [Lyn Studio (`/_lyn/studio`)](studio.md).
