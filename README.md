# Lyn Lua (`lyn-lua`)

Full-stack **LuaJIT + JSX** web framework with zero LuaRocks dependencies — a complete Lua port of [Lyn PHP](https://lynjsx.com/php) featuring the same **Lyn Studio**, **Admin Console** and project layout as every other Lyn port, **instant SSE HMR**, full-stack backend batteries, LSP 3.17, CLI, and 7 complete demo applications.

**[Lyn Lua on lynjsx.com](https://lynjsx.com/lua)** · [Guides](https://lynjsx.com/lua/docs) · [Live demos](https://lynjsx.com/lua/demo)

## Highlights

- **`.lynl` JSX-in-Lua Compiler**: Server-renders HTML on LuaJIT, compiles reactive event handlers & derived state to minimal tree-shaken JavaScript, emits **0 bytes of JS** for static pages, and generates SourceMap v3 VLQ maps.
- **Zero External Dependencies**: Uses LuaJIT's built-in `ffi` + `bit` for native `libsqlite3`, POSIX filesystem & `flock`, non-blocking HTTP + SSE push dev server, and pure-Lua SHA-256/SHA-1/HMAC-SHA256/PBKDF2/JSON/Base64/RESP2/SigV4/HS256 (PBKDF2 uses the system's OpenSSL `libcrypto` through the FFI when it is installed, which keeps 600k-iteration password hashing fast).
- **Lyn Studio (`/_lyn/studio`)**: The dashboard every Lyn port has, with 9 tabs in a dark and a light theme: masked `.env` and cache keys, a routes and RPC playground, a component graph (props, what renders what, layouts, and who reads or writes each context), Account Impersonation & Middleware Matrix, Database browser/SQL Runner/Migrations/Queue Monitor, live events, scheduled tasks and sent mail, UI kit, components from GitHub repositories and a CRUD generator, Request/SQL Profiler, and Diagnostics.
- **Application Admin Console (`/_lyn/admin`)**: Production-ready auto-discovered admin console with 9 typed renderers (`stats`, `table`, `chart`, `log`, `detail`, `form`, `import` CSV, `action`, `custom`), built-in sign-in (one click on your own computer), Access Control (roles, user groups, permission objects, user inspector), and 9 guides with Lua samples.
- **Instant HMR (`GET /_lyn/hmr`)**: Push-first SSE + JSON polling fallback with state-preserving component hot swaps, live CSS reload, and Ignition-style Dev ErrorPage.
- **Full-Stack Batteries**: SQLite FFI `Db` + `Query` + `Schema` + `Migrator` + ActiveRecord `Model`, `Auth` + `Session` + `OAuth` PKCE + `RateLimiter` + `Permissions` (7 RBAC tables), 27-rule `Validator`, Local/S3 SigV4 `Storage`, RFC 5322 `Mailer` (SMTP over TLS/Resend/Postmark/Mailgun/Log/Array/Queue), SQL `Queue` + Progress, Cron `Schedule`, `Cache` (memory/files/Redis), Realtime `Live` (SQL/SSE/Redis/Mercure), `--split` Microservices `Mesh` + `ServiceAuth`, `ZIndex` Layer Manager, LSP 3.17, and OpenResty adapter.

## Secure Defaults & Upgrading

Production needs an `APP_KEY` of at least 32 bytes (`openssl rand -hex 32`). Endpoints refuse cross-site writes, redirects stay on your site unless you use `redirect_external`, request bodies are limited (10 MiB, 1 MiB for JSON, 128 levels of JSON nesting), outbound HTTP refuses private addresses, and passwords use 600k-iteration PBKDF2. Upgrading an existing app? Read [docs/upgrading.md](docs/upgrading.md). To report a vulnerability, see [SECURITY.md](SECURITY.md).

## Quick Start

What the computer needs: LuaJIT 2.1 and SQLite. OpenSSL makes hashing passwords fast, `curl` sends mail and calls other sites.

```bash
# Ubuntu / Debian
sudo apt-get install -y git luajit libsqlite3-0 libssl3 curl
# macOS
brew install luajit sqlite openssl@3
```

```bash
git clone https://github.com/lynjsx/lyn-lua
export PATH="$PWD/lyn-lua/bin:$PATH"
lynlua new my-app
cd my-app
lynlua serve
```

Open http://127.0.0.1:8080, and make your account at http://127.0.0.1:8080/register. Studio is at http://127.0.0.1:8080/_lyn/studio.
`lynlua new` also takes `--minimal`, `--api` and `--saas`: [Getting Started](docs/getting-started.md) goes on from here.

In the folder of `lyn-lua`:

```bash
# Run any demo app with hot reload, Studio (/_lyn/studio), and Admin Console (/_lyn/admin)
./bin/lynlua serve examples/kanban

# Check diagnostics or inspect routes
./bin/lynlua check examples/kanban
./bin/lynlua list examples/kanban

# Run the Lua test suite and the JS browser runtime tests (what CI runs)
luajit tests/run.lua
node tests/test_browser_js_runtime.mjs

# The same with line coverage, which may not drop below the minimum that CI asks for (slow)
luajit tests/coverage.lua
```

## Demo Applications

- `examples/kanban` — **SprintFlow**: DnD Kanban, Sprints, Team, Insights, Jobs, Multipart Attachments, RBAC Roles/Groups, and full Admin Console (4 groups, 11 panels including CSV Import).
- `examples/roster` — **ShiftGrid**: Weekly shift grid, conflict detection, swap/PTO requests, payroll queue jobs, dark/light theme context, and ZIndex modal.
- `examples/coop` — **BayaniCoop**: Cooperative portal with balances, loan calculator, approvals, store, raffles, and REST v1 API.
- `examples/forum` — **LynForum**: Community Q&A discussions, upvotes, replies, and REST API.
- `examples/site` — **Leaf & Lua Tea House**: Multi-page SPA with persistent `context('cart')` & `context('theme')` and zero-JS static pages.
- `examples/board` — **Minimal Sprint Board**: Composable keyed `<TaskCard>`, `<Avatar>`, `<Pill>` components.
- `examples/app.lynl` — Single-file starter showcase.
