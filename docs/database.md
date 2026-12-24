# Database, Migrations & ActiveRecord ORM

Lyn Lua ships a complete, zero-dependency relational database stack powered directly by **LuaJIT FFI** calling your operating system's native `libsqlite3` shared library — no LuaRocks drivers (`lsqlite3`, `luasql`) required. You get lazy connections, WAL concurrency, a hardened immutable fluent Query Builder (`db(table)`), `BEGIN IMMEDIATE` nested transactions with lock retries, a DDL `Schema` builder, a `.lua`/`.sql` `Migrator`, and a full ActiveRecord `Model` ORM with N+1-free eager loading.

## What You Will Learn

- How LuaJIT FFI connects to SQLite with WAL mode and foreign keys enabled automatically.
- How to query, join, paginate, insert, update, increment, upsert, and delete safely with `db(table)`.
- How Lyn Lua prevents SQL injection by quoting every identifier and binding every value.
- How to run atomic `BEGIN IMMEDIATE` transactions, nested savepoints, and `Db.after_commit()` hooks.
- How to write `.lua` and `.sql` migrations with `Schema` and `Migrator`.
- How to define ActiveRecord models (`Model.define`) with casts, hidden fields, fail-closed `fillable`, soft deletes, hooks, and `with("a.b")` eager loading.

## Mental Model: Zero-Dependency LuaJIT FFI SQLite

When you call `Db.connect("sqlite:" .. project.database_file, { wal = true })`, `lyn.db.sqlite_ffi` loads `libsqlite3` directly through `ffi.load` and prepares real C `sqlite3_stmt` statements. Every connection automatically executes:

```sql
PRAGMA foreign_keys = ON;
PRAGMA busy_timeout = 5000;
PRAGMA journal_mode = WAL; -- when { wal = true } and not :memory:
```

**Why WAL matters**: In SQLite's default journal mode, a writer blocks all readers. With WAL (Write-Ahead Logging), web requests can read concurrently while another request or background queue worker writes.

## Connecting & Registering Connections (`lyn.db.db`)

Configure your database inside `app/boot.lua`:

```lua
local Db = require("lyn.db.db")
local fs = require("lyn.util.fs")

-- Eager connection (creates parent directories automatically)
Db.connect("sqlite:" .. project.database_file, { wal = true })

-- Or lazy registration (only opens SQLite when the first query runs!)
Db.register("sqlite:" .. project.database_file, { wal = true })

-- Multiple named connections (e.g., separate analytics DB)
Db.register("analytics", { database = fs.join(project.root, "storage", "analytics.sqlite"), wal = true })
local count = db("page_views", "analytics"):count()

-- In-memory database for blazing-fast unit tests
Db.connect("sqlite::memory:")
```

In development, [Lyn Studio](studio.md#3-inspecting-database-tables-migrations--queue-jobs) lets you choose the connection whose tables, rows, SQL and migrations you see. `lynlua migrate` works on the default one.

### Raw Parameterized SQL & Query Logging

When you need custom SQL (such as SQLite FTS5 full-text search or complex window functions), always pass user inputs via `?` placeholders in the bindings array:

```lua
local rows = Db.select("SELECT id, title FROM posts WHERE status = ? LIMIT ?", { "published", 20 })
local one  = Db.select_one("SELECT COUNT(*) AS n FROM posts WHERE user_id = ?", { user_id })
local affected = Db.statement("UPDATE posts SET views = views + 1 WHERE id = ?", { post_id })
local new_id   = Db.insert("INSERT INTO tags (name) VALUES (?)", { "luajit" })
```

To inspect SQL performance during development or tests:

```lua
Db.enable_query_log(true) -- automatically enabled when Lyn Studio is active
local log = Db.query_log() -- array of { connection, sql, bindings, durationMs, rows, time }
Db.flush_query_log()
```

---

## Hardened Immutable Query Builder (`db(table)`)

Inside any `.lynl` file, `db(table_name, connection)` is automatically in scope (in `.lua` files, call `Db.table(table_name, connection)`).

Every builder method returns a **cloned** query object, so you can safely branch a base query without mutating it:

```lua
local base = db("tasks"):where("sprint_id", sprint_id)
local open_count = base:where("status", "!=", "done"):count()
local done_count = base:where("status", "done"):count()
```

### Reading, Filtering, Joining & Paginating

```lua
-- Basic WHERE, operators, OR, nested parentheses, IN, NULL, BETWEEN
local tasks = db("tasks")
  :select("tasks.id", "tasks.title", "tasks.priority", "users.name")
  :left_join("users", "users.id", "=", "tasks.assignee_id")
  :where("tasks.status", "in_progress")
  :where_in("tasks.priority", { "high", "critical" })
  :where_not_null("tasks.assignee_id")
  :where(function(q)
    return q:where("tasks.points", ">=", 5):or_where("tasks.title", "LIKE", "%urgent%")
  end)
  :order_by("tasks.priority", "desc")
  :limit(25)
  :offset(0)
  :get()

-- Single record & column helpers
local task   = db("tasks"):find(42)               -- finds by primary key "id"
local latest = db("tasks"):order_by("id", "desc"):first()
local title  = db("tasks"):where("id", 42):value("title")
local titles = db("tasks"):pluck("title")         -- { "Build compiler", ... }
local by_id  = db("tasks"):pluck("title", "id")   -- { [1] = "Build compiler", ... }
local total  = db("tasks"):where("status", "todo"):count()
local any    = db("tasks"):where("email", email):exists()

-- Built-in Pagination (returns items, total, page, perPage, lastPage, hasMore)
local page1 = db("tasks"):order_by("id", "desc"):paginate(15, 1)

-- Ids beyond 2^53 (9007199254740992), which a Lua number would round: as text, digit by digit
local rows = db("tasks"):exact():get()            -- { { id = "9007199254740993", ... }, ... }
```

`where(column, value)` with two arguments always compares for equality, whatever the value is; a comparison takes three (`where("points", ">=", 5)`). `nil` matches `NULL` in the two-argument form. For OR, use `or_where(...)`, not a fourth argument.

### Writing: Insert, Bulk Insert, Update, Increment, Upsert & Delete

```lua
-- Insert one row and get its AUTOINCREMENT primary key
local id = db("tasks"):insert_get_id({
  title = "Write database docs",
  status = "todo",
  points = 3,
})

-- Bulk insert multiple rows in a single parameterized INSERT
db("tasks"):insert({
  { title = "Task A", status = "todo", points = 2 },
  { title = "Task B", status = "todo", points = 5 },
})

-- Update matching rows (returns affected row count)
db("tasks"):where("id", id):update({ status = "done" })

-- Atomic numeric counters (safe under concurrency)
db("posts"):where("id", post_id):increment("views", 1)
db("products"):where("id", sku_id):decrement("stock", qty)

-- Upsert (INSERT ... ON CONFLICT DO UPDATE / DO NOTHING)
db("settings"):upsert(
  { { key = "site_name", value = "Lyn Lua" }, { key = "theme", value = "dark" } },
  { "key" },          -- unique conflict column(s)
  { "value" }         -- columns to update on conflict (pass {} for DO NOTHING)
)

-- Delete matching rows
db("tasks"):where("status", "archived"):delete()
```

`update`, `increment`, `decrement` and `delete` change every row that the `where` conditions match. After `limit`, `offset`, `join` or `group_by` they raise an error and change nothing: pick the ids first (`local ids = query:pluck("id")`), then `where_in("id", ids):delete()`. The same holds for a model's query.

### How Lyn Lua Prevents SQL Injection

1. **Strict identifier allow-list**: `Db.quote_identifier` validates every table and column name against `^[A-Za-z_][A-Za-z0-9_]*$` (rejecting spaces, semicolons, quotes, or SQL keywords injected into column names) and quotes them cleanly.
2. **Strict operator & join allow-lists**: Only safe operators (`=`, `!=`, `<>`, `<`, `<=`, `>`, `>=`, `LIKE`, `NOT LIKE`, `ILIKE`, `NOT ILIKE`), join types (`INNER`, `LEFT`, `RIGHT`, `CROSS`), and directions (`ASC`, `DESC`) are accepted.
3. **100% bound parameters**: Every value is bound via `sqlite3_bind_*` prepared statement parameters — never concatenated into SQL strings. Passing a Lua table directly to `where()` raises an error (forcing explicit `where_in()`).
4. **No surprises from values**: `where(column, value)` treats `value` as a value even when it is `"!="` or `">"`, a string containing a NUL byte (`"\0"`) raises `NUL byte in SQL parameter #1 is not allowed` (SQLite would cut it off silently), and the optional `boolean` argument of `where*` accepts only `"AND"` or `"OR"`.

---

## Transactions, Nested Savepoints & `after_commit`

Wrap multi-step writes in `Db.transaction(fn, opts)` so either every change succeeds or everything rolls back automatically if an error is thrown:

```lua
local Db = require("lyn.db.db")

local result = Db.transaction(function()
  db("wallets"):where("user_id", from_id):decrement("cents", 500)
  db("wallets"):where("user_id", to_id):increment("cents", 500)
  local tx_id = db("ledger"):insert_get_id({ from_id = from_id, to_id = to_id, cents = 500 })

  -- Runs ONLY after the outermost COMMIT succeeds!
  -- If the transaction rolls back, the email is never queued.
  Db.after_commit(function()
    dispatch("send_receipt", { tx_id = tx_id })
  end)

  return tx_id
end, { attempts = 3, immediate = true })
```

Key guarantees built into `lyn.db.db`:
- Uses **`BEGIN IMMEDIATE`** on SQLite by default (`immediate = true`) so write transactions acquire the write lock upfront instead of failing mid-transaction with `SQLITE_BUSY`.
- Automatically retries transient `database is locked` / deadlock errors up to `attempts` (default `3`) with exponential backoff.
- Nested `Db.transaction(...)` calls automatically use SQL `SAVEPOINT lyn_sp_N` / `RELEASE SAVEPOINT` / `ROLLBACK TO SAVEPOINT` and promote `after_commit` hooks cleanly to the parent transaction!
- Live notifications wait too: `Live.publish(...)` and the table events of `Live.watch`ed tables are delivered after the outermost `COMMIT` and dropped on rollback (see [Publishing Inside a Transaction](live.md#publishing-inside-a-transaction)).
- When the database file itself fails in the middle (a full or removed disk, a damaged file), the transaction can't go on: every later query in it is an error, also after a `pcall`, and nothing of it is saved.
- A transaction that a request leaves open (an early `return` between a raw `BEGIN` and `COMMIT`) is rolled back when the request ends and reported, so its writes never leak into the next visitor's request.

### Transactions Started with Raw BEGIN

Lyn Lua asks SQLite itself whether a transaction is open, so `Db.execute("BEGIN")` counts the same as `Db.transaction`: `after_commit` hooks and `Live.publish` wait for your `COMMIT` (or `END`) and are dropped after `ROLLBACK`, and a `Db.transaction(...)` inside your raw transaction becomes a savepoint:

```lua
Db.execute("BEGIN")
db("wallets"):where("user_id", 1):decrement("cents", 500)
local r = Live.publish("wallet:1", { cents = 500 }) -- r.pending == true: nothing is sent yet
Db.execute("COMMIT")                                -- now subscribers get the event
```

---

## Schema Builder & Migrations (`lyn.db.schema`, `lyn.db.migrator`)

Generate a timestamped migration:

```bash
./bin/lynlua make:migration create_tasks_table --dir=my-app
```

Write the table definition using `Schema.create` in `database/migrations/20261216_create_tasks_table.lua`:

```lua
local Schema = require("lyn.db.schema")

return {
  up = function()
    Schema.create("tasks", function(t)
      t:id()
      t:integer("sprint_id")
      t:integer("assignee_id"):nullable()
      t:string("title", 200)
      t:text("description"):default("")
      t:string("status", 32):default("todo")
      t:float("estimate_hours"):default(0)
      t:boolean("archived"):default(false)
      t:json("meta"):nullable()
      t:timestamps()
      t:index({ "sprint_id", "status" })
      t:foreign("sprint_id", "sprints", "id", "CASCADE")
    end, { if_not_exists = true })
  end,
  down = function()
    Schema.drop_if_exists("tasks")
  end,
}
```

`Migrator` also supports plain `.sql` migration files! Separate the rollback SQL with a `-- down` line:

```sql
-- database/migrations/002_add_tags.sql
CREATE TABLE IF NOT EXISTS tags (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL UNIQUE
);

-- down
DROP TABLE IF EXISTS tags;
```

Run, check, or roll back migrations from the CLI (or programmatically via `Migrator.migrate(dir)` in `app/boot.lua`):

```bash
./bin/lynlua migrate --dir=my-app
./bin/lynlua migrate:status --dir=my-app
./bin/lynlua migrate:rollback --dir=my-app
```

`Migrator` records applied files and batch numbers in `_lyn_migrations` and executes each migration inside a transaction.

---

## ActiveRecord ORM (`lyn.db.model`)

For richer domain models with type casting, hidden attributes, soft deletes, lifecycle hooks, and relationships, define models in `app/models.lua` (or scaffold one with `./bin/lynlua make:model User`):

```lua
-- app/models.lua
local Model = require("lyn.db.model")

local M = {}

M.User = Model.define("User", {
  table = "users",
  fillable = { "name", "email", "password_hash", "role", "preferences" },
  hidden = { "password_hash" },
  casts = { id = "int", is_active = "bool", preferences = "json" },
  timestamps = true,
  relations = {
    tasks = function(self) return self:has_many(M.Task, "assignee_id") end,
    roles = function(self) return self:belongs_to_many(M.Role, "user_roles", "user_id", "role_id") end,
  },
  hooks = {
    creating = function(user)
      user.email = string.lower(user.email or "")
    end,
  },
})

M.Task = Model.define("Task", {
  table = "tasks",
  fillable = { "title", "status", "assignee_id", "points" },
  casts = { id = "int", assignee_id = "int", points = "int" },
  soft_deletes = true, -- expects nullable `deleted_at` column
  relations = {
    assignee = function(self) return self:belongs_to(M.User, "assignee_id") end,
  },
})

return M
```

### Everyday ORM Operations

```lua
local Models = require("app.models")
local User, Task = Models.User, Models.Task

-- Create (mass-assignment safe: guarded = { "*" } fail-closed unless listed in `fillable`!)
local ada = User.create({
  name = "Ada Lovelace",
  email = "ADA@EXAMPLE.COM",
  role = "admin",
  preferences = { theme = "dark" }, -- automatically JSON-encoded in SQLite!
})

-- Find & dirty-tracked update
local t = Task.find_or_fail(1)      -- raises HTTP 404 RpcError if missing
t.status = "done"
if t:is_dirty("status") then t:save() end

-- Idempotent find-or-create / update-or-create
local tag = Tag.first_or_create({ slug = "luajit" }, { name = "LuaJIT" })

-- Soft deletes (when soft_deletes = true)
t:delete()                          -- sets deleted_at = UTC timestamp
local active = Task.all()           -- excludes soft-deleted rows
local all_rows = Task.with_trashed():get()
local trash = Task.only_trashed():get()
t:restore()                         -- clears deleted_at
t:force_delete()                    -- permanent SQL DELETE

-- N+1-free batched eager loading (supports dot nesting like "tasks.comments"!)
local users = User.with("tasks"):get()
for _, u in ipairs(users) do
  -- `u:to_table()` automatically strips `hidden` attributes like `password_hash`
  -- and recursively serializes eager-loaded relations!
  local safe_json_table = u:to_table()
end

-- Many-to-many pivot helpers
ada:get_relation_def("roles"):attach({ 1, 2 })
ada:get_relation_def("roles"):sync({ 2, 3 })
ada:get_relation_def("roles"):detach(3)
```

### How Mass Assignment Is Checked

`User.create(input)` and `user:fill(input)` copy only keys that `fillable` allows (and `guarded` doesn't block). The comparison ignores upper/lower case, surrounding spaces and SQL quotes, because SQLite does: `IS_ADMIN` or `"is_admin"` is the same column as `is_admin`. Keys that aren't plain identifiers are never filled:

```lua
local User = Model.define({ table = "users", guarded = { "is_admin" } })

local u = User.create({ name = "Eve", IS_ADMIN = 1 }) -- IS_ADMIN is dropped: is_admin stays 0
```

## Common Mistakes & Troubleshooting

- **`Model 'User' is totally guarded — define fillable columns`**: By default, `Model` is fail-closed (`guarded = { "*" }`) so untrusted input cannot silently overwrite `role` or `is_admin`. Explicitly list allowed column names in `fillable = { ... }`.
- **N+1 query slowdown in loops**: Reading `task.assignee` inside a loop over 100 tasks runs 101 queries. Switch to `Task.with("assignee"):get()` to load all tasks and all assignees in just **2** batched queries (`WHERE id IN (...)`).
- **`Invalid SQL identifier`**: Passing SQL expressions like `"COUNT(*)"` or `"name DESC"` into `:select(...)` or `:order_by(...)` is intentionally blocked to prevent injection. Use `:order_by("name", "DESC")` or `Db.select(...)` for aggregate queries.
- **Database file path disappears when changing working directory**: Use `"sqlite:" .. project.database_file` in `app/boot.lua`: the file lyn.json names under `database`, as an absolute path.

## Try It Yourself

1. Create a migration with `./bin/lynlua make:migration create_notes` for a `notes` table (`id`, `title`, `body`, `timestamps`).
2. Run `./bin/lynlua migrate`, define a `Note` model in `app/models.lua`, and create a page that lists, creates, and deletes notes inside a `Db.transaction`.

## Next Steps

- Speed up repeated reads and builds with [Caching Patterns](cache.md).
- Handle uploaded images and S3/R2 buckets in [File Uploads & Cloud Storage](uploads-and-storage.md).
