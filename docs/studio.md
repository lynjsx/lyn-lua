# Lyn Studio (`/_lyn/studio`)

**Lyn Studio** (`lyn.dev.studio`, `lyn.dev.profiler`, and the page in `lua/lyn/dev/ui/`) is a built-in, zero-dependency developer dashboard at `/_lyn/studio` whenever hot reload is active (`./bin/lynlua serve` or `app:studio()`). Its page is the same file in every Lyn port, with dark and light themes. Its **9 tabs** cover the work around your code: trying server functions, the component graph, switching between accounts, browsing SQLite tables, running SQL, migrations and queues, live events, scheduled tasks and sent mail, installing components, generating CRUD pages, and what each request cost.

## What You Will Learn

- How to open Lyn Studio and use every one of its **9 top-level tabs**.
- How to test endpoints and RPCs in the interactive Playground without writing `curl` commands.
- How dev-only Account Impersonation lets you test RBAC roles in one click.
- How to catch N+1 SQL queries using the live Request & SQL Profiler.
- How Lyn Studio stays strictly development-only and protected against DNS rebinding and CSRF.

## Opening Lyn Studio

Start any project with `./bin/lynlua serve`:

```bash
./bin/lynlua serve examples/kanban
```

Open `http://127.0.0.1:8080/_lyn/studio`. Use the top bar to switch between dark and light themes or jump directly to `/_lyn/admin` (the Application Admin Console).

---

## Complete Tour of All 9 Studio Tabs

| Tab # | Tab Name | What You Can Inspect & Run |
| --- | --- | --- |
| 1 | **Overview** | Counts of components, pages, endpoints, server functions, tables and recent errors, the last compile, the **cache** (the keys `Cache` keeps with their size and the time left, not their values; **Forget** and **Flush**), and the **.env inspector** (the middle of secrets hidden, with **Unmask** and **Copy**). |
| 2 | **Routes & RPC** | Every page, endpoint and server function with its parameters and annotations, a **playground** that calls them with JSON and shows the status and the answer, and the **microservices** this node knows. |
| 3 | **Components** | The component graph: every component with its props, what it renders and with which props, the pages and their layouts, and who reads or writes each `context()` and server `Context` value. See [The Component Graph](#the-component-graph) below. |
| 4 | **Auth & Middleware** | **Account impersonation**, the `project:use(...)` middleware in the order it runs, and which routes are protected and how (`@auth`, `@permission`, `@rate_limit`, `@middleware`, `@service`). |
| 5 | **Database** | Tables, columns and rows, the **SQL Runner**, **migrations** (run, roll back the last batch), and the **queue**: waiting, delayed, reserved and failed jobs, their progress, **Work Ready Jobs**, **Retry**, **Forget**. |
| 6 | **Activity** | The **Live Hub** (channels and the last events, and a form that sends one), **Schedules** (tasks, their next and last run, **Run now**) and **Sent Mail**. See [The Activity Tab](#the-activity-tab) below. |
| 7 | **UI & Generator** | The built-in **UI kit** (`DataTable`, `Pagination`, `VirtualList`, `CrudPanel`), the **Remote Library** (components of a GitHub repository, installed from the commit you looked at, with demos you can try: [what a demo can do](ui-components.md#what-a-demo-can-do-on-your-computer)), `.lyn-ui.json` bundles (export and install), and the **CRUD generator** (`make:crud`). |
| 8 | **Profiler** | The last requests with their time, status, response size, every SQL query with its bindings and its time, and the errors. |
| 9 | **Diagnostics** | What `./bin/lynlua check` finds, with file, line and column, and every file it looked at. |

No error, statement or header that Studio shows has a password in it: the user and password of an address (`redis://app:S3cr/et@1@cache:6379`), `password=...`, and the values of the secret keys of your `.env` are replaced by dots.

## The Component Graph

The **Components** tab draws the whole app as boxes and arrows, in columns from the pages to what they render:

- Every component of the project: pages (with their route; `NotFound` is shown as `/*`), layouts (each folder's `Layout.lynl` under the pages folder) and components.
- **Renders**: an arrow from a component to each component it uses, labelled with the props it passes (`title, count, children`). Tags inside `{...}` count too (a `<Card />` returned from `table_map(...)`). `key` and `permission` are left out: Lyn reads them, the component never gets them. A layout's dashed arrow points to the pages it wraps.
- **Props** are the component's parameters, in order, with the type and default of their `-- @param name type = default` annotation as written (`?number`, `0`). A parameter without an annotation has no type, and a prop is *required* only when it is annotated with a type that isn't `?nullable` and has no default: Lua passes `nil` for a prop that is left out.
- **Contexts**: shared browser state (`local cart = context("cart", {})`) and request values on the server (`Context.get("workspace")`, `Context.has`, `Context.set`, `Context.define`, also in `app/boot.lua`) as round boxes. An orange arrow goes from each component that writes a context, a dotted one to each component that only reads it. A component writes a `context()` when a handler or a local function assigns to its variable (`cart = table_merge(cart, { tea })`), which is the same analysis the compiler uses to make it state.
- Click a box for its details: the props with their types and defaults, what it renders and with which props, who renders it (and a required prop they leave out), the layouts around it, and its contexts. Clicking a context lists who writes and who reads it.
- The list on the left filters by name, route or file; scroll to zoom and drag to move. Components that nothing renders, and files that couldn't be parsed, are listed when nothing is selected. A file that doesn't parse doesn't stop the rest of the graph.

A component's `id` is its full name, the same one the routes and the compiled code use: `ui.pages.products.ProductsPage` for `function ProductsPage()` in `ui/pages/products.lynl`. A tag resolves as the compiler resolves it: a component of the same file first, then the one with that name in the app.

`GET /_lyn/studio/api/graph` answers the same data as JSON (behind the same localhost and `X-Lyn-Studio` checks as every Studio action):

```
{ components: [{ id, name, file, line, kind, route, layouts,
                 props: [{ name, type, required, default }],
                 renders: [{ component, tag, props, line }],
                 contexts: [{ id, key, kind, access, variable? }] }],
  contexts:   [{ id, key, kind, default, readers, writers }],
  problems:   [{ file, line, message }] }
```

`kind` is `page`, `layout` or `component`; a context's `kind` is `client` (`context()`) or `server` (`Context.*`), and its `id` is `kind:key`. Every Lyn port answers it in this shape and draws it with the same view (`lua/lyn/dev/ui/studio-graph.js`), and `project:graph()` gives the same table in Lua.

---

## The Activity Tab

### Live Hub

Lists the channels that pages may follow (`Live.channel("orders:{id}", ...)`, `Live.watch("tasks")`) and those with events, how many pages follow each, and the last 50 events with their payload as it was sent. **Send** publishes a test event as `Live.publish()` does, so every page that follows the channel gets it. It says so when no guard matches the channel, because then no page can follow it.

- Events are kept in the default database (`_lyn_live_events`), so those of `queue:work` and other processes are here too. An app without a database has the events of the server's own process only, and the page says that.
- The number of followers counts the streams this server holds open. Pages that ask every few seconds instead, as through a proxy that doesn't stream, or that follow a Mercure hub aren't in it.
- Events have no names in Lyn Lua, only a channel and a payload.

### Schedules

Lists each task of `Schedule` with its expression, its time zone, when it runs next and how its last run went, whether `lynlua schedule:work`, `schedule:run` or this page ran it. A task whose expression can't be read says why; the others run on. **Run now** runs one, due or not:

- in a process of its own (`lynlua schedule:run` with your `app/boot.lua`), as from the scheduler: nobody is signed in, there is no request, and a task that ends its process or crashes doesn't take the server along;
- it doesn't count as this minute's run. `:without_overlapping()` is kept, and a second **Run now** of a task that still runs is skipped;
- Studio waits up to 30 seconds for the end, and answers your other pages meanwhile. A longer task goes on by itself, and its result is in the list later. When the server can't make a copy of itself to wait in (four are waiting already), it waits 3 seconds.

### Sent Mail

Lists the mails that the app handed to its transport, or couldn't, with every recipient, the headers, the text, the names of the attachments, and the HTML as it looks. The links of a mail are listed next to it to be copied: they don't work inside its picture, pictures from the web aren't loaded, and no script runs. It shows what your app gave the mailer: Resend, Postmark and Mailgun [leave out](mail.md#encrypting-smtp-tls-and-starttls) `cc`, `bcc` and attachments. A transport of your own is `custom` in the list, or what it has as `__name`.

### What Is Kept for These Pages

The last 50 mails (8 MB in all, 256 KiB of each body, for 24 hours) and each task's last run are kept in `.lyn-cache/studio`, in files only your own account can read, so the server, `queue:work` and `schedule:work` show the same. Of an attachment only its name, type and size are kept.

Mails hold sign-in links and people's addresses, so nothing is kept

- in production (`APP_ENV` or `LYN_ENV`);
- in tests (`lynlua test`, `Mailer.fake()`), or by a script of your own: only by `lynlua serve`, `queue:work`, `schedule:work` and `schedule:run`;
- when nobody has used Studio for 24 hours, or on another computer than the one the server was started on (the folder may have been copied to a server).

Two containers of one app, a server and a worker, have a host name each, so the worker's mail isn't kept: give both the same `hostname:`.

---

## Practical Student & Developer Workflows

### 1. Testing Any Server RPC or JSON Endpoint in Seconds

Instead of switching terminals to craft `curl` commands with JSON quotes and CSRF headers:
1. Open **Routes & RPC** in Lyn Studio.
2. Choose a server function (for example `ui.actions.kanban_actions.create_task`) or an endpoint (`GET /api/tasks`).
3. Enter the arguments as JSON (for example `["Write Studio docs", "todo", "high", 3, 1]`) and run it.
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
- Browse any table, also one with a name like `order-items`; `NULL` is marked, and binary values show as text with their size.
- Run one query at a time in the **SQL Runner** (`SELECT status, COUNT(*) AS n FROM tasks GROUP BY status`). It reads only: `SELECT`, `WITH`, `EXPLAIN` and reading `PRAGMA`s run on a connection that can't write. Tick **Allow write queries** for anything else; a transaction that it begins and doesn't end is rolled back. The first 200 rows show as a table, one column per field; switch to **JSON** for the raw answer.
- Apply pending migrations or roll back the last batch with one click. They come from lyn.json's `migrations` folder.
- With more than one connection (`Db.register("reports", { database = ... })`), choose one above the tables. Tables, rows, SQL and migrations are then that connection's, and every heading names it. Its rows are counted only when you open a table. **Run Migrations** and **Rollback** ask once more there, and the connection stands in for the default one while they run, so that a migration's `Schema.create(...)` makes its table there. The queue is always the default connection's.
- Watch `_lyn_jobs`, `_lyn_job_progress` and `_lyn_failed_jobs`, run the jobs that are ready with **Work Ready Jobs**, or queue failed jobs again. A job retried twice at once runs once.

### 4. Catching N+1 SQL Queries with the Profiler

When `app:studio()` is active, Lyn Lua automatically calls `Db.enable_query_log(true)` and records each HTTP request in `<cache>/profiler.json` (`lyn.dev.profiler`):
- Load any page in your app, then open **Studio -> Profiler**.
- Click a request to see its time, its headers, the size of the answer, and every SQL query with its `?` bindings and duration in milliseconds.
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
})
```

For a staging server, let the people in who may use it with a `guard`. Only `true` lets a request in: a guard that returns a user, `1` or nothing refuses. With a guard, Studio answers other computers too, at any host name unless you list some:

```lua
app:studio({ guard = function(req) return Auth.can("admin") end })
```

Don't decide by `req.ip` in a guard: a tunnel or proxy on the same computer connects from `127.0.0.1` for visitors anywhere.

The profiler file (`<cache>/profiler.json`) is readable by your user only, and passwords and tokens in headers, forms, JSON, URLs and the arguments of server functions are masked. A value of a SQL statement is masked when the statement stores it in, or compares it with, a column whose name looks secret (`COALESCE(token, '') = ?` too), and any text is when its column can't be told (`INSERT INTO users VALUES (?, ?)`). A statement is kept up to 100,000 characters.

## Security Architecture (Strictly Development-Only)

Unlike the [Application Admin Console (`/_lyn/admin`)](admin.md), which is built for both development and production, **Lyn Studio is strictly development-only**:

1. **Production refusal**: Calling `app:studio()` or `app:hot()` when `APP_ENV=production` or `LYN_ENV=production` immediately throws an error and refuses to boot.
2. **DNS-rebinding protection**: Studio only answers requests whose `Host` header is `localhost`, `*.localhost`, a literal IP (`127.0.0.1`, `::1`), or explicitly listed in `LYN_STUDIO_HOSTS` / `allowed_hosts`. All other hostnames receive HTTP `403`.
3. **Your computer only**: without a `guard`, the connection must come from this computer, and nobody else may be behind it. Tunnels and reverse proxies (ngrok, cloudflared, nginx) connect from `127.0.0.1` for visitors anywhere, so Studio reads whom they connect for (`X-Forwarded-For`, `X-Real-IP`, `CF-Connecting-IP`, `True-Client-IP`, `X-Client-IP`, `X-Cluster-Client-IP`, `Fly-Client-IP`, `Forwarded`, and any other header whose name ends like one of these, such as `X-Original-Forwarded-For`) and answers `403` unless that is this computer too. It does the same when a value can't be read as an address, or `X-Forwarded-Host` (or `Forwarded`'s `host=`) names another host than the one asked for. The Admin Console's sign-in without a password follows the same rule.
4. **CSRF & Same-Origin protection**: Every Studio API endpoint requires the custom header `X-Lyn-Studio: 1`, rejects `Sec-Fetch-Site: cross-site`, checks `Origin` against `Host`, and requires `POST` for every mutating action (SQL runner, `env/reveal`, migrations, queue actions, cache clear, impersonation, UI installs, CRUD generation).

### Tunnels, Proxies and Remote Machines

**What passes on no address opens Studio to everyone it lets in**, because nothing tells its visitors from you. Never put these in front of a development server that others can reach: a raw TCP forward (`ssh -R`, `ngrok tcp`, a port forwarded in a router), or a proxy that isn't set to pass the address on, such as nginx with only `proxy_pass`. A proxy on your own computer needs these lines (Apache passes the address on by itself; add `ProxyPreserveHost On`):

```nginx
proxy_set_header Host $host;
proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
```

To use Studio on a remote machine, bring its port to your own computer (`ssh -L 8080:127.0.0.1:8080 you@machine`) and open `http://localhost:8080/_lyn/studio`.

## Common Mistakes & Troubleshooting

- **`404 Not Found` at `/_lyn/studio`**: Confirm you did not pass `--no-hot` to `./bin/lynlua serve`, and make sure `APP_ENV` is not set to `production`.
- **`Lyn Studio doesn't answer to the host name 'myapp.test'`**: Add `LYN_STUDIO_HOSTS=myapp.test` to `.env`, or access your dev app via `http://myapp.localhost:8080/_lyn/studio` (`*.localhost` is allowed automatically).
- **`Lyn Studio is restricted to localhost`** on your own computer: a proxy or tunnel passes on another address, or you opened the app at the computer's address in the network. Open `http://localhost:8080/_lyn/studio`.
- **The Database tab says that no database is configured**: name the SQLite file in lyn.json (`"database": "database/app.sqlite"`), or call `Db.connect(...)` in `app/boot.lua`.
- **Profiler tab is empty**: Visit one or two pages in your app first, then refresh the **Profiler** tab — requests to `/_lyn/studio` itself are excluded from profiling so the timeline stays clean.

## Try It Yourself

1. Start `./bin/lynlua serve examples/kanban`.
2. Open `http://127.0.0.1:8080/_lyn/studio`.
3. Impersonate `Linus Torvalds` in **Auth & Middleware**, visit `/` to observe RBAC hiding delete controls, run `SELECT title, status FROM tasks` in **Database -> SQL Runner**, and inspect your request timing in **Profiler**.

## Next Steps

- Set up live editor diagnostics and completions in [Editor Support & LSP Server](editors.md).
- Build production-ready admin dashboards and manage RBAC live in [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md).
