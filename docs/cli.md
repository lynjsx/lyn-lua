# CLI Reference (`lynlua`)

Lyn Lua ships a complete, zero-dependency command-line interface at `bin/lynlua` (`lua/lyn/cli/application.lua`) covering project scaffolding, static checking, compilation, development serving, code generation, UI Kit management, database migrations, background job workers, cron schedules, microservice planning, and the LSP 3.17 server.

## What You Will Learn

- How `lynlua` resolves your project directory and `lyn.json`.
- Every CLI subcommand, its flags, and its expected terminal output.
- How to use the CLI in local development, CI pipelines, and production deploys.

## How Project Resolution Works

Every project command takes the app's folder as `--dir=path/to/app`. Those that need no other argument take it directly too: `./bin/lynlua check examples/kanban`, `./bin/lynlua migrate examples/kanban`, `./bin/lynlua schedule:list examples/kanban`. Without either, `lynlua` uses your current folder. A folder that isn't there, and an argument too many, are errors: no command quietly works on the current folder instead. 

If `<dir>/lyn.json` exists, it loads `Project.from_config(...)`; otherwise it falls back to `Project.new(dir)`.

Boolean flags (`--no-hot`, `--force`, `--virtual`, `--auth`, `--minimal`, `--api`, `--saas`, `--public`, `--all`, `--once`, `--split`, `--freeze`) take no value. Key-value flags accept either `--port=8080` or `--port 8080`. An option or a command that isn't there is an error, and nothing is written.

A command that works on an app says so when there is none: `There is no lyn.json in /home/student or above: lynlua new my-app makes an app`. In a folder of an app it works on that app.

## Quick Reference Table

| Command | Category | Purpose |
| --- | --- | --- |
| `lynlua version` / `--version` | General | Print Lyn Lua and LuaJIT version |
| `lynlua help` / `--help` / `-h` | General | Show command summary |
| `lynlua new <dir>` | Scaffolding | Create a new app (`--minimal`, `--api`, `--saas`) in the [standard layout](project-structure.md); `--ext=llua` names its source files `.llua` |
| `lynlua serve [dir]` | Dev Server | Start non-blocking HTTP + SSE HMR server, Studio, and Admin |
| `lynlua check [dir]` | Diagnostics | Static-check all `.lynl` files (syntax, JSX, Lua) |
| `lynlua list [dir]` | Introspection | List all pages, HTTP endpoints, and RPC functions |
| `lynlua compile <file.lynl>` | Compiler | Compile one `.lynl` file and print generated Lua + sizes |
| `lynlua build [dir]` / `cache [dir]` | Build | Compile all `.lynl` files and populate cache |
| `lynlua build [dir] --out=dist` | Build | Also write a folder that runs on a server without lyn-lua installed ([Deploying](openresty.md#without-nginx-a-folder-you-can-copy-build---out)) |
| `lynlua clear [dir]` | Build | Delete the project's cache directory, never the app itself ([below](#lynlua-build-dir-lynlua-cache-dir-lynlua-clear-dir)) |
| `lynlua make:page <Name>` | Generators | Generate a page (`ui/pages/<Name>.lynl`) |
| `lynlua make:component <Name>` / `make <Name>` | Generators | Generate a component in the components folder (`ui/components/<Name>.lynl`) |
| `lynlua make:model <Name>` | Generators | Generate an ActiveRecord model under `app/models/<name>.lua` |
| `lynlua make:crud <ModelOrTable>` | Generators | Generate a full CRUD page for a table (`ui/pages/Products.lynl`), and the migration when the table isn't there |
| `lynlua make:migration <name>` | Generators | Generate a timestamped migration in lyn.json's `migrations` folder (`database/migrations/`) |
| `lynlua ui:list [dir]` | UI Kit | List built-in UI Kit components and install status |
| `lynlua ui:add <Name>...` / `--all` | UI Kit | Copy built-in UI Kit components into `ui/components/`; `--all` those that aren't there yet |
| `lynlua ui:export <file.lynl>` | UI Kit | Export a component as a shareable `lyn-ui/v1` JSON bundle |
| `lynlua ui:install <bundle.json>` | UI Kit | Install a `lyn-ui/v1` JSON component bundle |
| `lynlua migrate [dir]` | Database | Run all pending `.lua` and `.sql` migrations |
| `lynlua migrate:status [dir]` | Database | Show applied vs pending migrations and batch numbers (changes nothing) |
| `lynlua migrate:rollback [dir]` | Database | Roll back the latest migration batch |
| `lynlua queue:work [dir]` | Queue | Process pending background jobs from SQLite |
| `lynlua queue:status [dir]` | Queue | Print JSON queue counts (`pending`, `reserved`, `delayed`, `failed`) |
| `lynlua queue:failed [dir]` | Queue | Print JSON list of dead-letter failed jobs |
| `lynlua queue:retry <id>` / `--all` | Queue | Re-enqueue one failed job or all failed jobs |
| `lynlua schedule:list [dir]` | Schedule | List registered cron tasks and expressions |
| `lynlua test [file...] [--filter=text]` | Testing | Run the app's `tests/test_*.lua` on an empty database in memory ([Testing](testing.md#testing-your-app-lynlua-test)) |
| `lynlua schedule:run [dir]` | Schedule | Run the tasks due in the current minute |
| `lynlua schedule:work [dir] [--once]` | Schedule | Stay running and run every task when it is due |
| `lynlua split:plan [dir]` | Microservices | Inspect `-- @service` groupings for `--split` deployment |
| `lynlua service:keygen` | Microservices | Generate a 64-hex-character `LYN_SERVICE_SECRET` |
| `lynlua hmr [dir]` | Dev Tools | Print the current HMR source and CSS fingerprint JSON |
| `lynlua lsp` | Editor | Start the JSON-RPC 2.0 LSP 3.17 language server on stdio |

---

## Detailed Command Walkthroughs

### Project Creation & Serving

#### `lynlua new <dir> [--minimal|--api|--saas] [--ext=llua]`

Creates a new project folder in the layout every Lyn port has: `lyn.json` with every key, `.env` with a random `APP_KEY`, a `.gitignore` that keeps secrets, SQLite files, `storage/` and the cache out of git, `app/boot.lua`, a test, and the pages of the chosen preset ([Project structure](project-structure.md#what-lynlua-new-writes)). The folder may exist when it is empty (or has only `.git`, `.gitignore`, `README.md` and `LICENSE`); otherwise nothing is written.

```bash
./bin/lynlua new billing-app --saas
```

```text
Created Billing App (saas) in /home/student/billing-app

Next:
  cd billing-app
  lynlua serve

The app: http://127.0.0.1:8080 (sign up at http://127.0.0.1:8080/register)
Studio:  http://127.0.0.1:8080/_lyn/studio
  lynlua test       its tests, in tests/
```

#### `lynlua serve [dir] [--host=127.0.0.1] [--port=8080] [--no-hot] [--split] [--service=name]`

Starts the native LuaJIT FFI non-blocking HTTP/1.1 + SSE server (`lyn.http.dev_server`) on `--port`, else lyn.json's `port`, else 8080. When another program has that port, it says so and starts nothing. `--host` is an IPv4 address of this computer or `localhost`; with `--host=0.0.0.0` other computers in the network can open the app, but not Studio.

- Default mode enables `app:hot()`, which activates SSE HMR (`/_lyn/hmr`), Lyn Studio (`/_lyn/studio`), and Admin Console (`/_lyn/admin`).
- `--no-hot`: disables hot reload, Studio, and dev error overlay (useful when testing production behavior).
- `--freeze`: compiles everything once at the start and doesn't look at the files again, without hot reloading: for production.
- `--split`: also starts a process for every `-- @service('name')`, `--replicas=N` of each (1 to 8), on free ports or from `--service-port=8101` on ([Microservices](microservices.md)).
- `--service=<name>`: this process answers only the server functions of that service; needs `LYN_SERVICE_SECRET`.

```bash
./bin/lynlua serve examples/kanban
```

```text
Lyn Lua listening on http://127.0.0.1:8080
  Lyn Studio: http://127.0.0.1:8080/_lyn/studio
  Lyn Admin:  http://127.0.0.1:8080/_lyn/admin
Press Ctrl+C to stop.
```

### Static Checking, Introspection & Building

#### `lynlua check [dir]`

Compiles every `.lynl` file in the project and reports any JSX, annotation, or Lua compilation problems. Exits with code `0` on success and `1` on errors (ideal for CI checks).

It also reports two functions or two components with one name in different files (with both places), and two routes that answer the same method and path. Names are shared by the whole app; a `local function` belongs to its file.

It also reports every guard annotation that could not do anything: a misspelled `-- @atuh`, an annotation separated from its function, `@auth` on a layout, a guarded component inside reactive markup, and so on. Each one names the file and line. Run it after upgrading Lyn Lua: whatever it reports was not protected before (see [Upgrading](upgrading.md)).

```bash
./bin/lynlua check examples/kanban
```

```text
OK — 0 problems across 12 file(s)
```

#### `lynlua list [dir]`

Lists every discovered page route, JSON/multipart HTTP endpoint, and browser-callable RPC function:

```bash
./bin/lynlua list examples/kanban
```

```text
Pages (6):
  GET  /          -> ui.pages.index.BoardPage
  GET  /insights  -> ui.pages.insights.InsightsPage
  GET  /jobs      -> ui.pages.jobs.JobsPage
  GET  /login     -> ui.pages.login.LoginPage
  GET  /sprints   -> ui.pages.sprints.SprintsPage
  GET  /team      -> ui.pages.team.TeamPage
Endpoints (3):
  GET  /api/board                    -> ui.api.endpoints.api_board
  GET  /api/tasks                    -> ui.api.endpoints.api_list_tasks
  POST  /api/tasks/{id}/attachments  -> ui.api.endpoints.api_upload_attachment
RPC Functions (8):
  RPC  ui.actions.kanban_actions.add_task_comment
  RPC  ui.actions.kanban_actions.create_task
  ...
```

#### `lynlua compile <file.lynl>`

Compiles a single `.lynl` file and prints both byte sizes (Lua SSR output and browser JS output) followed by the generated Lua code. Great for learning how the compiler works or debugging a component!

```bash
./bin/lynlua compile examples/app.lynl
```

```text
-- Lua output (5412 bytes), JS output (2190 bytes)
-- Generated by Lyn Lua Compiler ...
```

#### `lynlua build [dir]`, `lynlua cache [dir]`, `lynlua clear [dir]`

`build` and `cache` compile every `.lynl` file and write cached Lua files into `<cache>/compiled/`. `clear` removes the cache directory completely so the next boot starts from a clean slate. When it isn't named `.lyn-cache`, only Lyn's own files in it go, and one that holds something of the app (`"cache": "."`, `"ui"`, `"public"`) is refused with exit code 1.

```bash
./bin/lynlua build examples/kanban
# Built 11 file(s) in 14.3 ms

./bin/lynlua clear examples/kanban
# Cleared cache at /path/to/examples/kanban/.lyn-cache
```

### Code Generators (`make*`)

- `lynlua make:page <Name> [--force]`: creates `ui/pages/<PascalName>.lynl`.
- `lynlua make:component <Name> [--force]`, or `make`: creates `ui/components/<PascalName>.lynl`.
- `lynlua make:model <Name> [--force]`: creates `app/models/<snake_name>.lua` with `Model.define(...)`.
- `lynlua make:migration <name>`: creates `database/migrations/<YYYY_MM_DD_HHMMSS>_<name>.lua` (UTC, and always after the newest one there: migrations run in the order of their names). `create_books_table` makes the table `books`, `add_year_to_books` changes it.
- `lynlua make:crud <ModelOrTable> [name:string price:float] [--fields=name:string,price:float] [--public] [--virtual] [--force]`: a page that lists, searches, sorts, adds, changes and deletes the rows of a table. It reads the columns of a table that is there (without those that hold secrets by their names, such as `password_hash`, or decide who may do what, such as `role`; those that a new row needs are named in a comment), or takes the fields you give. For a table that isn't there it writes the migration too: run `lynlua migrate` next, as it says. The page and its functions are for people who are signed in (`-- @auth`), a page of the `users` table is for those whom the gate `admin` lets in, and `--public` opens it to **everyone**. The command says who may open the page and how to get in. `--virtual` shows a long list in a scrolling window instead of pages.

```bash
./bin/lynlua make TaskBadge --dir=my-app
# Created /path/to/my-app/ui/components/TaskBadge.lynl

./bin/lynlua make:model Product --dir=my-app
# Created /path/to/my-app/app/models/product.lua

./bin/lynlua make:crud Product --dir=my-app name:string price:float
# Created CRUD page /path/to/my-app/ui/pages/Products.lynl (/products)
# Created migration /path/to/my-app/database/migrations/2026_12_24_101500_create_products_table.lua
```

### UI Kit Commands (`ui:*`)

```bash
./bin/lynlua ui:list --dir=my-app
#   DataTable      v1.0.0             — Sortable, searchable data table component with reactive filtering.
#   Pagination     v1.0.0             — Accessible pagination bar with prev/next controls and page counters.
#   VirtualList    v1.0.0             — Windowed virtual scrolling list for 10,000+ records with minimal DOM nodes.
#   CrudPanel      v1.0.0             — Turnkey CRUD container with filter bar and responsive table.

./bin/lynlua ui:add DataTable --dir=my-app
# Installed DataTable -> /path/to/my-app/ui/components/DataTable.lynl

./bin/lynlua ui:export ui/components/DataTable.lynl --dir=my-app --author="Ada" > DataTable.lyn-ui.json
./bin/lynlua ui:install DataTable.lyn-ui.json --dir=other-app --force
```

### Database Migration Commands (`migrate*`)

A migration that fails is named (`20260101_000001_create_users_table.lua: no such table: ...`), what ran before it stays, and the command ends with exit code 1.

All migration commands call `project:boot()` first, so they use the database `app/boot.lua` connects, or lyn.json's `database`. The migrations are those in lyn.json's `migrations` folder (`database/migrations`); `--migrations=other/folder` uses another one.

```bash
./bin/lynlua migrate --dir=my-app
# Migrated 1 file(s)

./bin/lynlua migrate:status --dir=my-app
#   [ran] 20260101_000001_create_users_table.lua (batch 1)

./bin/lynlua migrate:rollback --dir=my-app
# Rolled back 1 file(s)
```

### Queue & Schedule Commands (`queue:*`, `schedule:*`)

```bash
./bin/lynlua queue:status --dir=examples/kanban
./bin/lynlua queue:work --dir=examples/kanban --queue=default --max=50
./bin/lynlua queue:failed --dir=examples/kanban
./bin/lynlua queue:retry 4 --dir=examples/kanban
./bin/lynlua queue:retry --all --dir=examples/kanban

./bin/lynlua schedule:list --dir=my-app
./bin/lynlua schedule:run --dir=my-app
```

### Microservices, HMR & LSP Commands

```bash
./bin/lynlua split:plan my-app
# Microservice split plan (2 service(s)):
#   billing: ui.api.billing.charge_card, ui.api.billing.refund_order
#   email: ui.api.mail.send_receipt

./bin/lynlua service:keygen
# 9f4c2a... (64-character random hex secret for LYN_SERVICE_SECRET)

./bin/lynlua hmr examples/kanban
# {"code":"a1b2c3d4e5f67890","css":"1122334455667788"}

./bin/lynlua lsp
# Speaks LSP 3.17 JSON-RPC 2.0 over stdin/stdout
```

## Common Mistakes & Troubleshooting

- **Running `make`, `ui:add` or another command with an argument of its own from outside your app**: give the app's folder with `--dir=path/to/app`. `lynlua make:model ../shop` is an error, because `../shop` isn't a model's name.
- **`The app doesn't start: app/boot.lua:7: ...`**: the line of `app/boot.lua` that led to the error, and the reason. A database file that is damaged or a folder without write access says so here. `lynlua serve` ends then: put it right and start it again. A database that fails later, while the app runs, needs no restart: the next request opens the file that is there.
- **`File already exists` on `make` or `ui:add`**: Generators refuse to overwrite existing files by default. Pass `--force` only when you want to replace the file.
- **`Database connection 'default' is not configured` during `migrate`**: Name the SQLite file in lyn.json (`"database": "database/app.sqlite"`), or call `Db.connect("sqlite:...", { wal = true })` in `app/boot.lua`.
- **`Port 8080 is already in use`**: another `lynlua serve` (or another program) has it. Stop that one, choose another port with `--port=8081`, or give the app its own `"port"` in lyn.json.

## Try It Yourself

Run `./bin/lynlua check examples/kanban`, `./bin/lynlua list examples/kanban`, and `./bin/lynlua compile examples/app.lynl` to see static checking, route introspection, and compiled Lua+JS byte sizes on real projects.

## Next Steps

- Learn the full component and reactivity model in [Components, State & RPC](components.md).
- Set up editor autocomplete and diagnostics with `./bin/lynlua lsp` in [Editor Support & LSP Server](editors.md).
