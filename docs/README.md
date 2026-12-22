# Lyn Lua Documentation

Welcome to the official documentation for **Lyn Lua** (`v0.8.0`), a full-stack reactive web framework for **LuaJIT 2.1+** that lets you write server-rendered HTML, interactive browser UI, JSON APIs, and database queries inside `.lynl` files with **zero LuaRocks dependencies** and **no Node.js bundler required at runtime**.

If you are a computer science student or junior developer coming from plain Lua, Python, JavaScript, or PHP, this documentation is designed as a step-by-step curriculum. Every guide explains the mental model before the syntax, shows complete runnable `.lynl` and `.lua` files, calls out Lua-specific pitfalls, and ends with a small exercise you can try right away.

## How Lyn Lua Works in 30 Seconds

A `.lynl` file is a regular Lua file with two superpowers:

1. **Capitalized functions are UI components** (`function Counter(initial)`) that return inline HTML/JSX (`return (<button>...</button>)`).
2. **Lowercase functions are server functions** (`function save_note(text)`) that run exclusively on your LuaJIT server.

When a browser requests a page, LuaJIT executes your component on the server and sends clean HTML immediately (Server-Side Rendering, or SSR). If a component has no event handlers or mutable state, Lyn Lua ships **0 bytes of JavaScript** to the browser. If it does have interactive state or click handlers, the Lyn Lua compiler (`lyn.compiler`) translates only those interactive parts into tiny, tree-shaken JavaScript with SourceMap v3 maps, and automatically turns calls to lowercase server functions into CSRF-protected HTTP calls (`POST /_lyn/rpc`) — with zero `async` or `await` boilerplate.

## Recommended Student Learning Path

If you are new to Lyn Lua, follow these four stages in order:

1. **Stage 1 — Build your first app (30 minutes)**: Read [Getting Started](getting-started.md), browse [Common Snippets & Cookbook](snippets.md), and skim [CLI Reference](cli.md).
2. **Stage 2 — Master reactive UI (45 minutes)**: Read [Components, State & RPC](components.md), [Pages, Layouts & SPA Navigation](pages.md), [Shared Context](context.md), [Lua in the Browser](browser-stdlib.md), and [UI Kit & Scaffolding](ui-components.md).
3. **Stage 3 — Build a real backend (60 minutes)**: Read [JSON Endpoints & Validation](endpoints.md), [Database, Migrations & ORM](database.md), [Caching Patterns](cache.md), [File Uploads & Cloud Storage](uploads-and-storage.md), [Mail & Notifications](mail.md), and [Auth, Sessions, OAuth & Middleware](auth-and-middleware.md).
4. **Stage 4 — Realtime, production & developer tools (60 minutes)**: Read [Realtime `live()`](live.md), [Background Job Queue](queue.md), [Scheduled Tasks](schedule.md), [Microservices & `--split`](microservices.md), [OpenResty & Nginx-Lua](openresty.md), plus the Developer Experience guides below.

**Upgrading an app built on an older Lyn Lua?** Start with [Upgrading an Existing App (Security Hardening)](upgrading.md): it lists every changed default, who it affects and what to do.

## Full Documentation Map (25 Guides)

### 1. Getting Started

| Guide | What You Will Build & Learn |
| --- | --- |
| [Getting Started](getting-started.md) | Install LuaJIT, scaffold an app with `./bin/lynlua new`, understand `lyn.json`, `app/boot.lua`, and `.env`, and build your first static, interactive, and RPC pages in 15 minutes. |
| [Project Structure & lyn.json](project-structure.md) | The folders and `lyn.json` keys every Lyn port shares, their defaults, what `lynlua new` writes, and how older projects move to it. |
| [Common Snippets & Cookbook](snippets.md) | Copy-paste library of 16 complete real-world `.lynl` and `.lua` recipes: counters, forms, drag-and-drop, modals, uploads, SQL transactions, ORM eager loading, RBAC, and JSON APIs. |
| [CLI Reference (`lynlua`)](cli.md) | Every command in `./bin/lynlua` with flags, expected terminal output, and workflows for scaffolding, checking, building, migrating, working queues, and launching the LSP server. |

### 2. Frontend & UI

| Guide | What You Will Build & Learn |
| --- | --- |
| [Components, State & RPC](components.md) | Capitalized components vs lowercase RPCs, reactive `local` variables, `state()`, derived locals, `call()` with upload progress, HTML5 Drag-and-Drop, `Page.*`, `z_index()`, and what reaches the browser. |
| [Pages, Layouts & SPA Navigation](pages.md) | File-based routing under `ui/pages/`, `-- @route`, nested `Layout.lynl`, custom `NotFound.lynl`, zero-config SPA swaps, hover prefetching, and shallow URL updates via `navigate()`. |
| [Shared Context](context.md) | Sharing reactive state across sibling islands and layouts with `context()`, plus server-side `Context.define()` policies (`guard`, `allow`, `server_only`, `strict`). |
| [Lua in the Browser (`browser-stdlib`)](browser-stdlib.md) | Exact list of Lua and Lyn functions compiled to tree-shaken browser JavaScript (`table_map`, `table_filter`, `string.*`, `math.*`, `trim`, `number_format`, `z_index`, `is_allowed`) and what stays server-only. |
| [UI Kit & Scaffolding](ui-components.md) | Built-in `DataTable`, `Pagination`, `VirtualList`, and `CrudPanel` components, `ui:list`/`ui:add`/`ui:export`/`ui:install`, GitHub Remote Registry, and `make:crud`. |

### 3. Backend & Data

| Guide | What You Will Build & Learn |
| --- | --- |
| [JSON Endpoints & Validation](endpoints.md) | Building REST APIs with `-- @route`, typed `-- @param` coercion, cross-site (CSRF) protection with `@csrf(false)` and `allowed_origins`, local-only redirects and `redirect_external`, body limits (`413`), `RpcError`, and all 27 `validate()` rules including wildcards, custom closures, DB `unique`/`exists`, and HTTP 422 error formatting. |
| [Database, Migrations & ORM](database.md) | Zero-dependency LuaJIT FFI `libsqlite3`, WAL mode, fluent immutable `db(table)` Query Builder, joins, `BEGIN IMMEDIATE` transactions, `Schema`, `Migrator`, and ActiveRecord `Model` with N+1-free eager loading. |
| [Caching Patterns](cache.md) | How Lyn Lua caches compiled `.lynl` chunks (`.lyn-cache`), HTTP `ETag`/`304`, and the application cache: `Cache.remember` in memory, files, Redis or OpenResty's `ngx.shared`. |
| [File Uploads & Cloud Storage](uploads-and-storage.md) | Parsing `multipart/form-data` with `UploadedFile`, validating magic bytes, tracking `call()` progress (0-100%), path-safe `LocalDisk` signed URLs, and pure-Lua AWS SigV4 `S3Disk` (S3, Cloudflare R2, MinIO). |
| [Mail & Notifications](mail.md) | RFC 5322 `Message` builder, UTF-8 header safety, rendering `.lynl` components as HTML emails, SMTP over TLS/Resend/Postmark/Mailgun/Log/Array transports, deferred `Mailer.queue()`, and `Mailer.fake()`. |
| [Auth, Sessions, OAuth & Middleware](auth-and-middleware.md) | PBKDF2 password hashing (600k iterations, fast with OpenSSL's `libcrypto`), HMAC-signed `Session` cookies, per-purpose signing keys, Bearer tokens with `TokenRevocations`, OAuth 2.0 PKCE (`S256`), `trusted_proxies`, `RateLimiter`, `Cors`, `SecurityHeaders`, and SSRF-safe `Outbound`. |

### 4. Realtime & Scale

| Guide | What You Will Build & Learn |
| --- | --- |
| [Realtime `live()` Subscriptions](live.md) | One-argument `live(get_board())`, SQLite write hooks, deny-by-default `Live.channel()`, ETag `304`, cross-tab `BroadcastChannel`, SSE push, pure-Lua Redis RESP2, and Mercure HS256 JWT hubs. |
| [Background Job Queue](queue.md) | Durable SQLite `_lyn_jobs` queue, `dispatch()`, priorities, delays, unique keys, visibility leases, exponential backoff retries, dead-letter management, live progress reporting, and `JobGuard`. |
| [Scheduled Tasks (Cron)](schedule.md) | Five-field Vixie Cron evaluator (`lyn.schedule`), fluent intervals (`every_minute`, `daily`, `weekly`), POSIX `flock` overlap prevention (`without_overlapping`), and `schedule:list`/`schedule:run`/`schedule:work`. |
| [Microservices & `--split` Mode](microservices.md) | Splitting an app into isolated services with `-- @service`, `Mesh` round-robin failover, `X-Lyn-Hop` loop protection, HS256 `ServiceAuth` JWT propagation, `serve --split`, `split:plan`, and `service:keygen`. |
| [OpenResty & Nginx-Lua](openresty.md) | A folder to deploy without OpenResty (`build --out`), serving a full Lyn Lua app inside OpenResty via `OpenResty.handle_ngx(app, ngx)` or embedding individual reactive `.lynl` islands into existing Lapis or Sailor templates with `OpenResty.island()`. |

### 5. Developer Experience

| Guide | What You Will Build & Learn |
| --- | --- |
| [Hot Reloading (HMR)](hot-reloading.md) | Push-first SSE + JSON polling HMR (`GET /_lyn/hmr`), state-preserving DOM swaps, instant CSS reloads, Ignition-style `ErrorPage` overlay, and production safety checks. |
| [Lyn Studio (`/_lyn/studio`)](studio.md) | Full tour of the 7-tab dev console: Overview, Routes & RPC Playground, Account Impersonation & Middleware Matrix, SQLite Browser/SQL Runner/Queue Monitor, UI Kit & Generator, Profiler, and Diagnostics. |
| [Editor Support & LSP Server](editors.md) | Built-in LSP 3.17 language server (`./bin/lynlua lsp`) with diagnostics, completions, hover docs, go-to-definition, and ready-to-paste setups for VS Code, Neovim, Helix, Zed, and Sublime Text. |
| [Testing & Coverage](testing.md) | Testing your app with `lynlua test`, fast HTTP/RPC/upload/live tests with `AppTester`, pages in a test browser that can call the server, LuaJIT bytecode line coverage (`tests/coverage.lua`), and browser JS tests. |
| [Upgrading an Existing App](upgrading.md) | Every security-hardening change from v0.1.0 and v0.3.0, grouped by who it affects (everyone, proxies, APIs, mail, storage, mesh, tests), with the fix for each new error. |
| [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md) | Auto-discovered `-- @admin(...)` tabbed consoles, all 9 typed renderers (including CSV Import/Export), built-in login + Localhost Quick Sign-In, fail-closed prod guards, Permission Objects, Roles, and User Groups. |

## Explore the Included Demo Applications

Every feature in this documentation is demonstrated in working applications under `examples/`:

| Example Folder | Application Name | What It Showcases |
| --- | --- | --- |
| `examples/app.lynl` | Single-File Starter | Counter, TodoList, and transparent Server RPC in 74 lines of `.lynl`. |
| `examples/board` | Minimal Sprint Board | Composable keyed `<TaskCard>`, `<Avatar>`, and `<Pill>` components. |
| `examples/site` | Leaf & Lua Tea House | Multi-page SPA, persistent `context("cart")` and `context("theme")`, zero-JS static pages. |
| `examples/forum` | LynForum | Community Q&A discussions, upvotes, replies, and REST JSON API. |
| `examples/coop` | BayaniCoop | Cooperative portal with member balances, loan calculator, approvals, store, raffles, and v1 REST API. |
| `examples/roster` | ShiftGrid | Weekly shift grid, reactive filters, `z_index("modal")`, payroll queue jobs, and theme context. |
| `examples/kanban` | SprintFlow | Full Kanban with HTML5 Drag-and-Drop, `live()`, multipart uploads, Queue jobs, Granular RBAC, and all 9 Admin renderers. |

Run any demo immediately with:

```bash
./bin/lynlua serve examples/kanban
```

Then open `http://127.0.0.1:8080/`, `http://127.0.0.1:8080/_lyn/studio`, and `http://127.0.0.1:8080/_lyn/admin`.

## Common Mistakes When Starting Out

- **Using `.lynlua` instead of `.lynl`**: Lyn Lua discovers component and API files ending in `.lynl` (configured in `lyn.project`). Pure backend modules (models, engines, migrations, `app/boot.lua`) use standard `.lua`.
- **Running `lua` instead of `luajit`**: Standard PUC-Rio Lua does not include LuaJIT's `ffi` and `bit` libraries, which Lyn Lua uses for zero-dependency SQLite (`libsqlite3`), POSIX sockets, and `flock`. Always use `luajit` (which `./bin/lynlua` invokes via `#!/usr/bin/env luajit`).
- **Deploying without `APP_KEY`**: in production (`LYN_ENV=production`) the app refuses to start without an `APP_KEY` of at least 32 bytes, in the project's `.env` or its environment (the environment wins). Generate one with `openssl rand -hex 32`; see [Environment Variables Lyn Reads](getting-started.md#environment-variables-lyn-reads).
- **Writing `!=` or `!flag` like JavaScript**: Inside `.lynl` files you are writing real Lua. Inequality is `~=` and boolean negation is `not`.

## Next Steps

Start the hands-on walkthrough in [Getting Started](getting-started.md) to build and run your first Lyn Lua application in 15 minutes.
