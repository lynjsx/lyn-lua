# Lyn Studio (`/_lyn/studio`)

**Lyn Studio** (`lyn.dev.studio` + `lyn.dev.studio_html` + `lyn.dev.profiler`) is a built-in, zero-dependency developer dashboard available at `/_lyn/studio` whenever hot reload is active (`./bin/lynlua serve` or `app:studio()`). Designed with clean, high-contrast dark and light themes and SVG-only iconography, it gives you **7 interactive tabs** covering everything from testing server RPCs to impersonating users, browsing SQLite tables, running SQL queries, managing migrations and background queues, installing UI Kit components, generating CRUD pages, and profiling SQL queries per request.

## What You Will Learn

- How to open Lyn Studio and use every one of its **7 top-level tabs**.
- How to test endpoints and RPCs in the interactive Playground without writing `curl` commands.
- How dev-only Account Impersonation lets you test RBAC roles in one click.
- How to catch N+1 SQL queries using the live Request & SQL Profiler.
- How Lyn Studio stays strictly development-only and protected against DNS rebinding and CSRF.

## Opening Lyn Studio

Start any project with `./bin/lynlua serve`:

```bash
./bin/lynlua serve examples/kanban --port=8000
```

Open `http://127.0.0.1:8000/_lyn/studio`. Use the top bar to switch between dark and light themes or jump directly to `/_lyn/admin` (the Application Admin Console).

---

## Complete Tour of All 7 Studio Tabs

| Tab # | Tab Name (`data-tab`) | What You Can Inspect & Run |
| --- | --- | --- |
| 1 | **Overview** (`overview`) | Project root, LuaJIT & Lyn Lua versions, counts of pages/endpoints/components/RPCs, last compile duration, `.env` inspector (the middle of secrets hidden, with **Unmask** and **Copy**), plus one-click `Build`, `Clear Cache`, and `Check` actions. |
| 2 | **Routes & RPC** (`routes`) | Filterable list of every Page, HTTP Endpoint, and RPC function (showing source file, params, and annotations), plus an interactive **RPC & Endpoint Playground** to send JSON payloads and inspect HTTP status + response JSON. |
| 3 | **Auth & Middleware** (`auth`) | Global `project:use(...)` middleware list, route-level security annotation matrix (`@auth`, `@permission`, `@rate_limit`, `@middleware`, `@service`), and one-click **Account Impersonation** for seeded DB users. |
| 4 | **Database** (`db`) | SQLite table browser (columns, types, row viewer), **SQL Runner** (`SELECT` / `EXPLAIN`), **Migrations** status + `Migrate` / `Rollback` buttons, and **Queue Monitor** (pending/reserved/delayed/failed stats, recent progress, `Work Next`, `Retry Failed`). |
| 5 | **UI & Generator** (`ui`) | Built-in **UI Kit** installer (`DataTable`, `Pagination`, `VirtualList`, `CrudPanel`), **Online Component Explorer** (browse, preview, and commit-pinned install from GitHub `owner/repo`), `.lyn-ui.json` bundle importer/exporter, and visual **CRUD Page Generator** (`make:crud`). |
| 6 | **Profiler** (`profiler`) | Live request timeline saved to `<cacheDir>/profiler.json` showing HTTP method, URI, status, total ms, compile ms, render ms, SQL query count, and full expandable SQL log with bindings and per-query durations. |
| 7 | **Diagnostics** (`diagnostics`) | Live compiler and static analysis errors across all `.lynl` files (matching `./bin/lynlua check`), showing exact file, line, column, and error message. |

---

## Practical Student & Developer Workflows

### 1. Testing Any Server RPC or JSON Endpoint in Seconds

Instead of switching terminals to craft `curl` commands with JSON quotes and CSRF headers:
1. Open **Routes & RPC** in Lyn Studio.
2. Click any RPC function (for example `ui.actions.kanban_actions.create_task`) or endpoint (`GET /api/tasks`).
3. Enter arguments as JSON (for example `["Write Studio docs", "todo", "high", 3, 1]`) and click **Invoke**.
4. Studio executes the function through the real security pipeline (including your active impersonated user session!) and prints the status code, timing, and formatted JSON output.

### 2. Switching Roles Instantly with Account Impersonation

When building multi-role apps with Granular RBAC (admin, tech lead, regular member), logging in and out manually slows you down:
- Open **Auth & Middleware** in Lyn Studio.
- Studio lists accounts via `Auth.impersonatable_accounts(50)` (automatically removing the password column and any field whose name contains `password`, `secret`, `token`, `api_key` or `private_key`).
- Click **Impersonate** beside any account (for example `Linus Torvalds` in `examples/kanban`). Studio calls `Auth.impersonate(id)` while saving your original user in `_auth_impersonator`.
- Switch back to your app tab (`/`), reload, and verify that restricted UI elements (`permission="tasks.delete"`) and protected RPCs behave accurately for that role. Click **Stop Impersonating** in Studio whenever you want to return. Impersonation belongs to your browser session only, and in production `Auth.impersonate` raises and an impersonated session is a guest.

### 3. Inspecting Database Tables, Migrations & Queue Jobs

In the **Database** tab you can:
- Browse every SQLite table's schema (`Schema.columns(table)`) and sample rows without installing a separate DB GUI.
- Run read queries in the **SQL Runner** (`SELECT status, COUNT(*) AS n FROM tasks GROUP BY status`). Results show as a table, one column per field (JSON values inline, long text cut with the full text on hover); switch to **JSON** to see the raw response. A write shows the rows it changed. A row's `NULL` fields are left out of the response, so a column that is `NULL` in every row doesn't show.
- Apply pending migrations or roll back the latest batch with one click.
- Watch `_lyn_jobs`, `_lyn_job_progress`, and `_lyn_failed_jobs` in the **Queue Monitor**, process the next job via **Work Next**, or re-queue failed jobs without leaving the browser.

### 4. Catching N+1 SQL Queries with the Profiler

When `app:studio()` is active, Lyn Lua automatically calls `Db.enable_query_log(true)` and records each HTTP request in `<cacheDir>/profiler.json` (`lyn.dev.profiler`):
- Load any page in your app, then open **Studio -> Profiler**.
- Click the request entry to see `compile_ms`, `render_ms`, total time, and every SQL query with its `?` bindings and duration in milliseconds.
- If a list page runs 1 query + 20 identical per-row queries, switch to `Model.with("relation"):get()` and confirm the Profiler drops from 21 queries to **2**.

### 5. Reviewing Masked `.env` Values Safely

In **Overview**, Studio displays loaded `.env` entries using `Env.partly_masked()`. The value of every key matching `SECRET`, `KEY`, `PASSWORD`, `PASS`, `TOKEN`, `AUTH`, `PRIVATE`, `CREDENTIAL`, `DSN`, or `WEBHOOK` arrives with its middle hidden (`sk_l••••••••3f9a`; values under 8 characters are hidden whole), so the full secret is never in the page until you ask for it. **Unmask** shows the full value and **Copy** copies it; both fetch it then from `POST /_lyn/studio/api/env/reveal`, which only Studio's own page can call and which only gives values loaded from `.env` files (or set with `Env.set`), not the process environment. `Env.masked()` (every secret as `••••••••`) is still there for your own use.

---

## Programmatic Setup & Custom Host Allow-List

When creating an `App` manually in Lua (outside `./bin/lynlua serve`), enable Studio with `app:studio(opts)`:

```lua
local Lyn = require("lyn")
local fs = require("lyn.util.fs")

local project = Lyn.Project.from_config("my-app/lyn.json")
local app = Lyn.App.new(project)

app:studio({
  migrations_dir = fs.join(project.root, "database", "migrations"),
  allowed_hosts = { "kanban.local" }, -- or set LYN_STUDIO_HOSTS=kanban.local in .env
  -- Optional custom request guard:
  guard = function(req) return req.ip == "127.0.0.1" end,
})
```

The profiler file is readable by your user only, and passwords and tokens in headers, forms, JSON and URLs are masked.

## Security Architecture (Strictly Development-Only)

Unlike the [Application Admin Console (`/_lyn/admin`)](admin.md), which is built for both development and production, **Lyn Studio is strictly development-only**:

1. **Production refusal**: Calling `app:studio()` or `app:hot()` when `APP_ENV=production` or `LYN_ENV=production` immediately throws an error and refuses to boot.
2. **DNS-rebinding protection**: Studio only answers requests whose `Host` header is `localhost`, `*.localhost`, a literal IP (`127.0.0.1`, `::1`), or explicitly listed in `LYN_STUDIO_HOSTS` / `allowed_hosts`. All other hostnames receive HTTP `403`.
3. **Your machine only**: the connection must come from loopback, and a request a proxy forwarded for someone else (`X-Forwarded-For` and the like with another address) is refused, unless your `guard` allows it.
4. **CSRF & Same-Origin protection**: Every Studio API endpoint requires the custom header `X-Lyn-Studio: 1`, rejects `Sec-Fetch-Site: cross-site`, checks `Origin` against `Host`, and requires `POST` for every mutating action (SQL runner, `env/reveal`, migrations, queue actions, cache clear, impersonation, UI installs, CRUD generation).

## Common Mistakes & Troubleshooting

- **`404 Not Found` at `/_lyn/studio`**: Confirm you did not pass `--no-hot` to `./bin/lynlua serve`, and make sure `APP_ENV` is not set to `production`.
- **`Lyn Studio doesn't answer to the host name 'myapp.test'`**: Add `LYN_STUDIO_HOSTS=myapp.test` to `.env`, or access your dev app via `http://myapp.localhost:8000/_lyn/studio` (`*.localhost` is allowed automatically).
- **Database tab shows empty tables**: Verify `bootstrap.lua` calls `Db.connect(...)` and `lyn.json` specifies `"bootstrap": "bootstrap.lua"`.
- **Profiler tab is empty**: Visit one or two pages in your app first, then refresh the **Profiler** tab — requests to `/_lyn/studio` itself are excluded from profiling so the timeline stays clean.

## Try It Yourself

1. Start `./bin/lynlua serve examples/kanban --port=8000`.
2. Open `http://127.0.0.1:8000/_lyn/studio`.
3. Impersonate `Linus Torvalds` in **Auth & Middleware**, visit `/` to observe RBAC hiding delete controls, run `SELECT title, status FROM tasks` in **Database -> SQL Runner**, and inspect your request timing in **Profiler**.

## Next Steps

- Set up live editor diagnostics and completions in [Editor Support & LSP Server](editors.md).
- Build production-ready admin dashboards and manage RBAC live in [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md).
