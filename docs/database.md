# Database, Query Builder, Migrations & ActiveRecord ORM

Lyn Lua binds directly to system `libsqlite3` via **LuaJIT FFI** with zero external LuaRocks drivers.

## Query Builder (`db(table)`)

```lua
local tasks = db("tasks")
  :where("status", "doing")
  :order_by("id", "desc")
  :limit(20)
  :get()

local id = db("tasks"):insert_get_id({ title = "Ship .lynl", status = "todo" })
```

## Schema, Migrations & ActiveRecord Models

- `lyn.db.schema` & `lyn.db.migrator` manage versioned migrations (`lynlua migrate`, `migrate:status`, `migrate:rollback`).
- `lyn.db.model` provides ActiveRecord models with `fillable` / `guarded`, `hidden`, `casts`, soft deletes, and relationship helpers.
- Every query is automatically instrumented in Lyn Studio's SQL Profiler and triggers realtime `live()` invalidation hooks on writes.
