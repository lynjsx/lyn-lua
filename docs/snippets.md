# Common Snippets & Cookbook (`.lynl`)

This cookbook collects 16 complete, copy-paste-ready patterns verified against the Lyn Lua runtime and showcase apps (`examples/kanban`, `examples/roster`, `examples/site`, `examples/coop`, and `examples/app.lynl`). Keep this page open while building your own features.

## What You Will Learn

- Idiomatic Lua + JSX patterns for interactive UI, forms, drag-and-drop, modals, and shared state.
- Clean server-side recipes for validation, SQLite transactions, ORM eager loading, file uploads, realtime `live()`, background queues, Granular RBAC, and Admin Console panels.

---

## 1. Reactive Counter with Reset

Plain `local` variables mutated in handlers become reactive island state automatically:

```lua
-- ui/components/Counter.lynl
function Counter(initial)
  local count = tonumber(initial) or 0
  local doubled = count * 2

  return (
    <div class="card">
      <p>Count: <strong>{count}</strong> (doubled: {doubled})</p>
      <button type="button" onClick={function() count = count - 1 end}>-1</button>
      <button type="button" onClick={function() count = count + 1 end}>+1</button>
      <button type="button" onClick={function() count = 0 end}>Reset</button>
    </div>
  )
end
```

## 2. Live Search & Filtered List (Zero Server Round-Trips)

Derived locals recompute in the browser whenever `query` changes:

```lua
-- ui/pages/directory.lynl
function DirectoryPage()
  Page.title("Course Directory")
  local courses = db("courses"):order_by("code", "asc"):get()
  local query = ""

  local filtered = table_filter(courses, function(c)
    local q = string.lower(trim(query))
    if q == "" then return true end
    return str_contains(string.lower(c.title), q) or str_contains(string.lower(c.code), q)
  end)

  return (
    <main>
      <h1>Courses ({#filtered})</h1>
      <input
        value={query}
        placeholder="Filter by code or title..."
        onInput={function(e) query = e.target.value end}
      />
      <ul>
        {#filtered == 0 and <li>No matching courses.</li> or table_map(filtered, function(c)
          return <li key={c.id}><strong>{c.code}</strong> — {c.title}</li>
        end)}
      </ul>
    </main>
  )
end
```

## 3. Validated Form Calling a Server RPC

```lua
-- ui/pages/feedback.lynl
function submit_feedback(email, message)
  local v = validate(
    { email = trim(tostring(email or "")), message = trim(tostring(message or "")) },
    { email = "required|email", message = "required|string|min:10|max:500" }
  )
  local id = db("feedback"):insert_get_id({ email = v.email, message = v.message })
  return { ok = true, id = id }
end

function FeedbackPage()
  local email = ""
  local message = ""
  local notice = ""

  local function onSubmit(e)
    e.preventDefault()
    local res = submit_feedback(email, message)
    notice = "Thank you! Saved feedback #" .. tostring(res.id)
    email = ""
    message = ""
  end

  return (
    <form onSubmit={onSubmit}>
      <h1>Send Feedback</h1>
      <input type="email" value={email} placeholder="you@school.edu" onInput={function(e) email = e.target.value end} />
      <textarea value={message} placeholder="Tell us what you think..." onInput={function(e) message = e.target.value end}></textarea>
      <button type="submit">Submit</button>
      {notice ~= "" and <p>{notice}</p> or nil}
    </form>
  )
end
```

## 4. Shared Cart & Dark/Light Theme via `context()`

Put `context()` in `Layout.lynl` and any page component — updating it in one island immediately updates the other and survives SPA navigation:

```lua
-- ui/pages/Layout.lynl
function Layout(children)
  local cart = context("cart", {})
  local theme = context("theme", "light")

  return (
    <div class={"shell theme-" .. tostring(theme)}>
      <header>
        <a href="/">Shop</a>
        <a href="/products">Products</a>
        <span>Cart ({#cart})</span>
        <button type="button" onClick={function() theme = theme == "dark" and "light" or "dark" end}>
          Toggle Theme
        </button>
      </header>
      <main>{children}</main>
    </div>
  )
end
```

```lua
-- ui/pages/products.lynl
function ProductsPage()
  local cart = context("cart", {})
  local items = {
    { id = 1, name = "Sencha Green Tea", price = 14 },
    { id = 2, name = "Oolong Reserve", price = 19 },
  }

  local function addToCart(item)
    cart = table_merge(cart, { item })
  end

  return (
    <section>
      <h1>Teas</h1>
      {table_map(items, function(p)
        return (
          <div key={p.id}>
            <strong>{p.name}</strong> — ${number_format(p.price, 2)}
            <button type="button" onClick={function() addToCart(p) end}>Add to Cart</button>
          </div>
        )
      end)}
    </section>
  )
end
```

## 5. HTML5 Drag-and-Drop Between Columns

Pattern taken from `examples/kanban/ui/pages/index.lynl`:

```lua
local dragId = nil
local dropCol = nil

-- On each column container:
-- onDragOver={function(e)
--   e.preventDefault()
--   if e.dataTransfer then e.dataTransfer.dropEffect = "move" end
--   if dropCol ~= col.key then dropCol = col.key end
-- end}
-- onDrop={function(e)
--   e.preventDefault()
--   local id = dragId or (e.dataTransfer and tonumber(e.dataTransfer.getData("text/plain")))
--   dragId = nil
--   dropCol = nil
--   if id then move_task_card(id, col.key, 1) end
-- end}

-- On each card:
-- draggable="true"
-- onDragStart={function(e)
--   dragId = t.id
--   if e.dataTransfer then
--     e.dataTransfer.effectAllowed = "move"
--     e.dataTransfer.setData("text/plain", tostring(t.id))
--   end
-- end}
-- onDragEnd={function() dragId = nil; dropCol = nil end}
```

## 6. Accessible Modal with Semantic `z_index()`

```lua
function ExportButton()
  local open = false
  local modalZ = z_index("modal")
  local overlayZ = z_index("overlay")

  return (
    <div>
      <button type="button" onClick={function() open = true end}>Open Export</button>
      {open and (
        <div style={"position:fixed;inset:0;background:rgba(0,0,0,.5);z-index:" .. overlayZ}>
          <div style={"background:#fff;padding:24px;z-index:" .. modalZ}>
            <h2>Export Data</h2>
            <button type="button" onClick={function() open = false end}>Close</button>
          </div>
        </div>
      ) or nil}
    </div>
  )
end
```

## 7. Async HTTP Fetch & File Upload Progress with `call()`

`call()` destructures up to 8 reactive slots: `data, status, err, loading, run, progress, error_data, code` (`error_data` holds a `422`'s per-field errors, `code` the last response's HTTP status; see [call()](components.md#rule-5-async-fetches--upload-progress-with-call)):

```lua
function AvatarUploader(taskId)
  local result, status, err, loading, upload, progress = call("/api/tasks/" .. tostring(taskId) .. "/attachments", {
    method = "POST",
    lazy = true,
  })

  local function onFile(e)
    local f = e.target.files and e.target.files[1]
    if f then upload(f) end
  end

  return (
    <div>
      <input type="file" onChange={onFile} />
      {loading and <p>Uploading: {progress}%</p> or nil}
      {err and <p class="error">{err}</p> or nil}
      {status == "success" and <p>Uploaded!</p> or nil}
    </div>
  )
end
```

## 8. Realtime Auto-Refreshing Board with `live()`

In `bootstrap.lua`, call `Live.watch("tasks")`. In your page, wrap the server query in `live(...)`:

```lua
function list_tasks()
  return db("tasks"):order_by("id", "desc"):get()
end

function LiveTasksPage()
  local tasks = live(list_tasks())
  return (
    <section>
      <h1>Live Tasks ({#tasks})</h1>
      <ul>
        {table_map(tasks, function(t)
          return <li key={t.id}>{t.title} ({t.status})</li>
        end)}
      </ul>
    </section>
  )
end
```

## 9. Atomic SQLite Transaction with `Db.transaction` & `after_commit`

```lua
local Db = require("lyn.db.db")
local Mailer = require("lyn.mail.mailer")

function transfer_funds(from_id, to_id, amount)
  amount = tonumber(amount) or 0
  if amount <= 0 then RpcError.raise("Amount must be positive", 422) end

  return Db.transaction(function()
    local sender = db("accounts"):find(from_id)
    if not sender or sender.balance < amount then
      RpcError.raise("Insufficient funds", 422)
    end
    db("accounts"):where("id", from_id):decrement("balance", amount)
    db("accounts"):where("id", to_id):increment("balance", amount)

    Db.after_commit(function()
      Mailer.queue(
        Mailer.message():to(sender.email):subject("Transfer sent"):text("Sent " .. amount)
      )
    end)

    return { ok = true, amount = amount }
  end)
end
```

## 10. ActiveRecord ORM Model with Eager Loading (No N+1 Queries)

```lua
-- app/models.lua
local Model = require("lyn.db.model")

local User = Model.define("User", {
  table = "users",
  fillable = { "name", "email", "password_hash", "role" },
  hidden = { "password_hash" },
  casts = { id = "int" },
})

local Post = Model.define("Post", {
  table = "posts",
  fillable = { "user_id", "title", "body" },
  casts = { id = "int", user_id = "int" },
  relations = {
    author = function(self) return self:belongs_to(User, "user_id") end,
  },
})

-- Fetch 20 posts + their authors in just 2 SQL queries (not 21):
local posts = Post.with("author"):latest():limit(20):get()
```

## 11. JSON REST API Endpoint with Typed `-- @param`

```lua
-- ui/api/tasks.lynl
-- @route('POST', '/api/tasks')
-- @auth
-- @rate_limit(30, 60)
-- @param title string
-- @param priority string = "medium"
function api_create_task(title, priority)
  local v = validate(
    { title = title, priority = priority },
    { title = "required|string|min:2|max:140", priority = "in:low,medium,high,critical" }
  )
  local id = db("tasks"):insert_get_id({ title = v.title, priority = v.priority, status = "todo" })
  return db("tasks"):find(id)
end
```

## 12. Multipart File Upload Endpoint + Signed Download URL

```lua
local Storage = require("lyn.storage.storage")

-- @route('POST', '/api/tasks/{id}/attachments')
-- @param id int
-- @param file UploadedFile
function api_upload_attachment(id, file)
  file:validate({
    max_bytes = 5 * 1024 * 1024,
    allowed_extensions = { "png", "jpg", "jpeg", "pdf", "csv" },
  })
  local path = file:store("attachments/task_" .. tostring(id))
  return { ok = true, path = path, url = Storage.temporary_url(path, 600) }
end
```

## 13. Background Job with Live Progress

```lua
-- In bootstrap.lua:
local Queue = require("lyn.queue.queue")
Queue.register("build_report", function(payload, ctx)
  ctx.progress(20, "Querying rows")
  local rows = db("orders"):where("month", payload.month):get()
  ctx.progress(80, "Writing CSV")
  -- save report...
  ctx.progress(100, "Done")
  return { count = #rows }
end)

-- In any .lynl server function:
function start_monthly_report(month)
  local job_id = dispatch("build_report", { month = month }, { queue = "reports", priority = 10 })
  return { job_id = job_id }
end
```

## 14. Granular RBAC Permission Gating (UI + Server)

```lua
-- Server RPC protected by RBAC Permission Object:
-- @permission('tasks.delete', label='Delete Tasks', group='Board')
function delete_task(id)
  db("tasks"):where("id", id):delete()
  return { ok = true }
end

-- Component using both declarative attribute & imperative check:
function TaskToolbar(taskId)
  local canEdit = is_allowed("tasks.edit")
  return (
    <div>
      {canEdit and <a href={"/tasks/" .. tostring(taskId) .. "/edit"}>Edit</a> or nil}
      <button type="button" permission="tasks.delete" onClick={function() delete_task(taskId) end}>
        Delete
      </button>
    </div>
  )
end
```

## 15. Application Admin Console Panel (`/_lyn/admin`)

```lua
-- ui/api/admin.lynl
-- @admin(group="Catalog", type="table", title="Products", icon="list", order=10, columns={"id","name","price"})
function admin_list_products()
  return { items = db("products"):order_by("id", "desc"):get() }
end

-- @admin(group="Catalog", type="form", title="Add Product", icon="plus", order=20, submit_label="Create")
-- @param name string
-- @param price float
function admin_create_product(name, price)
  local v = validate({ name = name, price = price }, { name = "required|min:2", price = "required|numeric|min:0" })
  local id = db("products"):insert_get_id({ name = v.name, price = tonumber(v.price) })
  return db("products"):find(id)
end
```

## 16. Shallow URL Sync for Filters (`navigate`)

Update the browser address bar when filters change without refetching the HTML page:

```lua
function CatalogFilter()
  local category = "all"

  local function selectCategory(cat)
    category = cat
    navigate("/products?category=" .. urlencode(cat), { shallow = true, replace = true })
  end

  return (
    <div>
      <button type="button" onClick={function() selectCategory("all") end}>All</button>
      <button type="button" onClick={function() selectCategory("green") end}>Green Tea</button>
      <button type="button" onClick={function() selectCategory("oolong") end}>Oolong</button>
    </div>
  )
end
```

## Common Mistakes & Troubleshooting

- **Mutating a list in place without reassigning**: In client handlers, write `items = table_merge(items, { new_item })` or `items = table_filter(items, ...)` so the reactive proxy reliably detects the new list value and re-renders.
- **Using `items[0]` in Lua**: Lua arrays are **1-indexed**! The first element is `items[1]`, and `e.target.files[1]` is the first selected file (the compiled JS runtime translates Lua 1-based indexing automatically via `lua_index`).
- **Forgetting `key={item.id}` inside `table_map`**: Always attach a stable `key={...}` to list items so DOM reconciliation updates rows cleanly instead of recreating elements.

## Try It Yourself

Copy Snippet #2 (Live Search) and Snippet #3 (Validated Form) into a single `.lynl` page in your starter app, backed by a SQLite table created in `bootstrap.lua`.

## Next Steps

- Learn every CLI command in [CLI Reference](cli.md).
- Dive deep into how components compile in [Components, State & RPC](components.md).
