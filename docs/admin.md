# Application Admin Console (`/_lyn/admin`) & Granular RBAC

**Lyn Admin** (`lyn.admin.admin`, `lyn.admin.admin_panel`, `lyn.admin.admin_html`) is a built-in, zero-dependency **Application Admin Console** served at `/_lyn/admin` — paired with **Granular RBAC & Permission Objects** (`lyn.permissions`).

Unlike [Lyn Studio](studio.md) (which is strictly development-only for inspecting compiler internals and running raw SQL), **Lyn Admin is built for both development and production**. It automatically discovers your application's `-- @admin(...)` endpoints and RPC functions, organizes them into clean tabbed workspaces with 9 typed renderers (including drag-and-drop RFC-4180 CSV Import and one-click CSV Export), provides a built-in rate-limited Login screen (plus Localhost Dev Quick Admin Sign-In), enforces fail-closed production security, includes contextual `Tab Docs` and a fixed bottom 9-guide Documentation dock, and manages Roles, User Groups, and **Permission Objects** live in SQL.

## What You Will Learn

- How to annotate endpoints and RPCs with `-- @admin(...)` and organize them with `Admin.group(...)`.
- All **9 typed admin renderers** (`stats`, `table`, `chart`, `log`, `detail`, `form`, `import`, `action`, `custom`), their exact return shapes, and auto-load defaults.
- How CSV Import (file upload, paste, dry-run preview) and one-click CSV Export work.
- How Login, Localhost Dev Quick Admin Sign-In, fail-closed production guards, host checks, and CSRF enforcement protect `/_lyn/admin`.
- How **Granular RBAC Permission Objects** work across `<div permission="...">`, `<Comp permission="..." />`, `-- @permission(...)`, `is_allowed(...)` / `isAllowed(...)`, Roles, User Groups, and the 7 `lyn_*` SQL RBAC tables.

## Opening the Admin Console

In development, `./bin/lynlua serve` enables `/_lyn/admin` automatically:

```bash
./bin/lynlua serve examples/kanban --port=8000
# App:           http://127.0.0.1:8000/
# Lyn Studio UI: http://127.0.0.1:8000/_lyn/studio
# Lyn Admin UI:  http://127.0.0.1:8000/_lyn/admin
```

Every screen inside `/_lyn/admin` features dark/light theme toggles, SVG-only icons (zero emojis), a topbar `Docs` tab, a fixed bottom **Documentation** dock with all 9 reference guides, and a contextual **Tab Docs** button inside every group tab showing live discovery metadata and copyable Lua snippets for that exact tab.

---

## 1. Organizing Tabs (`Admin.group`) & Annotating Functions (`-- @admin`)

Define your top-level tabs and ordering in `bootstrap.lua` with `Admin.group(name, opts)`:

```lua
-- bootstrap.lua
local Admin = require("lyn.admin.admin")

Admin.group("Board Operations",  { icon = "grid",   order = 10, description = "Live KPIs, tasks, status chart, and audit log" })
Admin.group("Sprint Management", { icon = "layers", order = 20, description = "Sprint lifecycle and background exports" })
Admin.group("Bulk Import",       { icon = "upload", order = 30, description = "CSV bulk import for backlog tasks" })
Admin.group("Team & Security",   { icon = "users",  order = 40, description = "Accounts and workspace maintenance" })
```

Then annotate any lowercase function in a `.lynl` file (or register programmatically via `Admin.register(id, handler, opts)`) with `-- @admin(...)`:

```lua
-- ui/api/admin_endpoints.lynl
local Queue = require("lyn.queue.queue")

-- 1. Stats KPI Cards (auto-loads when tab opens)
-- @admin(group="Board Operations", type="stats", title="Board KPIs", icon="bar-chart", order=10)
function admin_board_kpis()
  return {
    total_tasks = db("tasks"):count(),
    open_tasks  = db("tasks"):where("status", "!=", "done"):count(),
    done_tasks  = db("tasks"):where("status", "done"):count(),
    members     = db("users"):count(),
  }
end

-- 2. Searchable, sortable table with one-click CSV Export
-- @admin(group="Board Operations", type="table", title="All Tasks", icon="list", order=20, columns={"id","title","status","priority","points"})
-- @param status ?string
function admin_list_tasks(status)
  local q = db("tasks"):order_by("id", "desc")
  if status and status ~= "" then q = q:where("status", status) end
  return { items = q:get() }
end

-- 3. Pure SVG chart
-- @admin(group="Board Operations", type="chart", title="Column Distribution", icon="pie-chart", order=30)
function admin_column_chart()
  return {
    labels = { "Backlog", "Todo", "In Progress", "Done" },
    series = { { name = "Tasks", data = { 4, 8, 5, 12 } } },
  }
end

-- 4. Auto-generated typed form from -- @param annotations
-- @admin(group="Sprint Management", type="form", title="Create Sprint", icon="plus", order=20, submit_label="Create Sprint")
-- @param name string
-- @param goal string = ""
function admin_create_sprint(name, goal)
  local v = validate({ name = name, goal = goal }, { name = "required|string|min:2|max:120" })
  local id = db("sprints"):insert_get_id({ name = v.name, goal = goal or "", status = "planned" })
  return db("sprints"):find(id)
end

-- 5. Bulk CSV Import with drag-and-drop file / paste preview
-- @admin(group="Bulk Import", type="import", title="Import Backlog CSV", icon="upload", order=10, submit_label="Import Tasks CSV")
-- @permission('tasks.import')
-- @param csv string
-- @param sprint_id int = 1
function admin_import_tasks_csv(csv, sprint_id)
  -- parse CSV lines and insert validated rows
  return { imported = 5, errors = {} }
end

-- 6. Destructive action with confirmation modal
-- @admin(group="Team & Security", type="action", title="Purge Activity Logs", icon="trash", order=20, danger=true, confirm="Delete all activity log entries?")
function admin_purge_logs()
  local cleared = db("activity_logs"):delete()
  return { ok = true, cleared = cleared }
end
```

### Auto-Discovery & Smart Type Inference

Even without explicit `-- @admin(...)` options, `admin_panel.lua` can discover functions matching conventions (`/admin/*`, `/api/admin/*`, `admin_*` names, or `-- @auth('admin')`) and infer:
- Panel types from names (`*import*`/`*csv*` -> `import`, `*stat*`/`*kpi*` -> `stats`, `*chart*`/`*trend*` -> `chart`, `*log*`/`*audit*` -> `log`, `*list*`/`GET` -> `table`, `*create*`/`*update*` -> `form`, else `action`).
- Input widget types from `-- @param` types and parameter names (`bool` -> checkbox, `int`/`float` -> number, `table` -> JSON, `*password*` -> password, `*email*` -> email, `csv`/`body`/`description`/`sql` -> textarea, `*date*` -> date, `UploadedFile` -> file upload).

---

## 2. All 9 Typed Admin Renderers

| Type | Constant (`lyn.admin.admin`) | Auto-Loads? | Expected Return Shape | Admin UI Behavior |
| --- | --- | --- | --- | --- |
| `stats` | `Admin.STATS` | Yes (when no required inputs) | Key-value metrics table or `cards` array | Auto-loading KPI metric cards grid |
| `table` | `Admin.TABLE` | Yes | `{ items = { ... } }` | Searchable, sortable table with one-click RFC-4180 CSV Export |
| `chart` | `Admin.CHART` | Yes | `{ labels = { ... }, series = { ... } }` | Pure SVG bar and line charts (zero JS chart libs) |
| `log` | `Admin.LOG` | Yes | `{ items = { ... } }` | Searchable chronological audit and activity stream |
| `detail` | `Admin.DETAIL` | Yes (when defaults exist) | Structured Lua table | Clean key-value record and nested inspector |
| `form` | `Admin.FORM` | No | Any Lua table | Typed form auto-built from `-- @param` and `fields` overrides |
| `import` | `Admin.IMPORT` | No | `{ imported = n, errors = { ... } }` | Drag-and-drop CSV dropzone, paste box, preview table, and dry run |
| `action` | `Admin.ACTION` | No | Any Lua table | Operational trigger button with optional `danger=true` and `confirm="..."` dialog |
| `custom` | `Admin.CUSTOM` | No | `{ html = "..." }` | Custom server-rendered HTML panel |

### All `-- @admin(...)` Options

`group`, `type`, `title`, `description`, `icon`, `order`, `group_order`, `ability`, `columns`, `fields`, `confirm`, `danger`, `auto_load`, `submit_label`, `hidden`, `params`.

---

## 3. Authentication, Localhost Quick Sign-In & Production Guards

### Built-In Login & Localhost Dev Quick Admin Sign-In

When your database has a `users` table (or `LYN_ADMIN_PASSWORD` / `LYN_ADMIN_PASSWORD_HASH` / `authenticate` is configured), visiting `/_lyn/admin` renders a clean built-in Login screen:

- **Email + Password Login**: Rate-limited via `RateLimiter`: 10 per address a minute (an IPv6 `/64` counting as one address), and per account 30 in 5 minutes from devices it hasn't signed in from. After a successful sign-in the browser keeps a signed `lyn_admin_device` cookie (30 days, `HttpOnly`, `SameSite=Strict`, this account only); from that device the account has its own limit of 10 in 5 minutes instead of the shared 30, so someone guessing from many addresses can't lock the administrator out of a device they already use. Verified against `Auth.attempt(...)`, custom `authenticate(email, password)`, or `LYN_ADMIN_PASSWORD_HASH` (PBKDF2) / `LYN_ADMIN_PASSWORD`.
- **Localhost Dev Quick Admin Sign-In**: Strictly in **non-production** (`not Env.is_production()`) AND strictly from **loopback** (the connection itself, with no forwarded visitor behind it) under a local host name (`localhost`, `*.localhost`, an IP address or one of `allowed_hosts`), the login page displays a **Localhost Dev — Quick Admin Sign-In** picker listing seeded admin/lead accounts so you can sign in with one click while developing. In production or from any non-loopback IP, this picker is completely omitted from both HTML and backend APIs!

### Enabling Lyn Admin Safely in Production (Fail-Closed!)

In production (`APP_ENV=production` or `LYN_ENV=production`), calling `app:admin()` **without** at least one authentication mechanism (`guard`, `ability`, `authenticate`, or `LYN_ADMIN_PASSWORD` / `LYN_ADMIN_PASSWORD_HASH`) **throws an error and refuses to boot**.

Configure production admin explicitly:

```lua
-- Option A: Require existing Auth session + ability gate ("admin")
app:admin({
  title = "SprintFlow Admin",
  ability = "admin",
  allowed_hosts = { "admin.example.com" },
})

-- Option B: Dedicated environment password hash (generate hash via Auth.hash("..."))
-- .env: LYN_ADMIN_PASSWORD_HASH=$lyn$pbkdf2-sha256$...
-- .env: LYN_ADMIN_HOSTS=admin.example.com
app:admin({
  title = "Ops Admin",
})

-- Option C: Custom authenticate callback or raw request guard
app:admin({
  title = "Internal Ops",
  authenticate = function(email, password)
    return Auth.attempt(email, password)
  end,
  allowed_hosts = { "ops.internal" },
})
```

### Additional Security Controls Built Into `AdminPanel`

- **Sign-ins follow the credentials**: a changed `LYN_ADMIN_*` password, or a new password or deletion of the database account, ends its admin sessions.
- **Access Control needs more than being let in**: managing permission objects, roles and groups takes an administrator (a `role` of `admin`, `super`, `superadmin`, `super_admin` or `owner`, the `"admin"` ability, or the `"*"` permission; a `LYN_ADMIN_*` or `authenticate` sign-in without `ability`, or a `guard`) or the **`admin.rbac`** permission. Someone with `admin.rbac` can only grant, change or delete what they hold themselves.

- **Security headers on every Admin response**: `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy: no-referrer`.
- **CSRF & Same-Origin**: Every Admin API call requires header `X-Lyn-Admin: 1`, rejects `Sec-Fetch-Site` other than `same-origin`/`none`, and verifies `Origin` matches `Host`.
- **Host allow-list**: Configure `allowed_hosts = { ... }` or `LYN_ADMIN_HOSTS=admin.example.com` in `.env` to block unexpected `Host` headers with HTTP `403`.
- **Per-panel `ability` filtering**: Panels specifying `ability = "billing.manage"` or `-- @auth('billing')` are hidden from admins who lack that ability and rejected with HTTP `403` if invoked directly.

---

## 4. Granular RBAC & Permission Objects (`lyn.permissions`)

Beyond coarse roles like `"admin"` vs `"member"`, real apps need fine-grained **Permission Objects** (like `tasks.create`, `tasks.move`, `tasks.delete`, `tasks.import`, `billing.refund`).

### 4 Ways to Declare & Check Permission Objects

Lyn Lua discovers **Permission Objects** across your entire codebase automatically (`Permissions.discover_in_project(project)`) from all 4 declaration styles:

1. **JSX HTML element attribute (`permission="..."`)**:
   ```lua
   <button type="button" permission="tasks.delete" onClick={function() removeTask(t.id) end}>
     Delete
   </button>
   ```
2. **JSX component tag attribute (`<Component permission="..." />`)**:
   ```lua
   <BillingSummaryCard permission="billing.view" />
   ```
3. **Server function / endpoint / page annotation (`-- @permission(...)`)**:
   ```lua
   -- @permission('tasks.delete', label='Delete Tasks', group='Board', description='Permanently remove tasks')
   function delete_task_card(id)
     db("tasks"):where("id", id):delete()
     return { ok = true }
   end
   ```
4. **Imperative check in SSR & Browser JS (`is_allowed` and `isAllowed`)**:
   ```lua
   local canDelete = is_allowed("tasks.delete")
   local canManage = isAllowed("tasks.edit|tasks.admin") -- pipe-separated OR expression!
   ```

### Exact SSR + Browser Enforcement Parity

- **During SSR**: Unauthorized elements carrying `permission="..."` are **stripped completely** from the HTML before it leaves the server, and the `permission=` attribute is **never** leaked into the DOM!
- **In the Browser**: Lyn Lua injects `<meta name="lyn-permissions" content='["tasks.create","tasks.move"]'>` for the signed-in user (automatically refreshed on SPA navigation!). Both `is_allowed("...")` and `isAllowed("...")` read this list and match exact keys, wildcards (`*`, `tasks.*`, `tasks:*`), and pipe-separated OR expressions.
- **On the Server**: Never rely on UI hiding alone! Always pair `<button permission="tasks.delete">` with `-- @permission('tasks.delete')` on the server function so direct `POST /_lyn/rpc` or `curl` calls are enforced with HTTP `401` / `403`!

### Managing Roles, User Groups & Inspector Live (`/_lyn/admin#rbac/roles`)

Open **Access Control** inside `/_lyn/admin` to manage RBAC live without touching SQL by hand:
- **Permission Objects**: Inspect auto-discovered keys (`code`, `jsx`, `attribute`), add custom keys, or delete unused ones.
- **Roles**: Create named roles (e.g. `Workspace Admin` with `*`, `Tech Lead` with `tasks.*` and `sprints.manage`, `Engineer` with `tasks.create` and `tasks.move`) and check off permission boxes.
- **User Groups**: Group users by team (`Core Platform`, `Contributors`), assign roles to the group, and add/remove members — users automatically inherit the union of their direct roles and all their group roles!
- **Effective User Inspector**: Pick any user to see their direct roles, group memberships, and exact computed effective permissions list (`Permissions.inspect_user(user)`).

### All 7 SQL RBAC Tables (`lyn.permissions`)

`Permissions.ensure_tables()` creates and maintains these 7 normalized tables automatically in SQLite:

| Table Name | Purpose |
| --- | --- |
| `lyn_permission_objects` | Registry of permission keys (`key`, `label`, `group_name`, `description`, `source`) |
| `lyn_roles` | Named roles (`id`, `slug`, `name`, `description`) |
| `lyn_role_permissions` | Many-to-many join between roles and `permission_key` grants (supports `*` and `group.*`) |
| `lyn_user_groups` | Named user groups / teams (`id`, `slug`, `name`, `description`) |
| `lyn_user_group_members` | Users belonging to each group (`group_id`, `user_id`) |
| `lyn_group_roles` | Roles attached to each user group (`group_id`, `role_id`) |
| `lyn_user_roles` | Direct roles assigned straight to individual users (`user_id`, `role_id`) |

### Programmatic RBAC API (`bootstrap.lua` Seeding)

```lua
local Permissions = require("lyn.permissions")

Permissions.define("tasks.delete", { group = "Board", label = "Delete tasks" })
local lead_role = Permissions.save_role({
  name = "Tech Lead",
  slug = "tech-lead",
  permissions = { "admin.access", "tasks.*", "sprints.manage" },
})
Permissions.assign_role_to_user(user_id, lead_role)
Permissions.save_group({
  name = "Core Platform",
  slug = "core-platform",
  role_ids = { lead_role },
  member_ids = { tostring(user_id) },
})

-- Dynamic custom resolver or predicate grant:
Permissions.resolve_using(function(user)
  return user.role == "superadmin" and { "*" } or {}
end)
Permissions.grant("tasks.delete", function(user)
  return user.is_owner == true
end)
```

Rules added in `bootstrap.lua` hold for the whole process. `resolve_using` and `grant` called while a request is handled hold for that request only.

## Common Mistakes & Troubleshooting

- **`Unguarded Lyn Admin cannot be enabled when APP_ENV/LYN_ENV is production`**: Pass `ability = "admin"`, `guard = fn`, `authenticate = fn`, or set `LYN_ADMIN_PASSWORD_HASH` in `.env` before deploying to production.
- **Button disappears even for an admin user**: Check that the admin user either has a role granting `"*"` (or the matching permission key) in `lyn_user_roles` / `lyn_group_roles`, OR a `Permissions.resolve_using(...)` callback in `bootstrap.lua`. Use **Admin -> Access Control -> User Inspector** to see the user's exact effective permissions in 2 seconds!
- **Adding `permission="..."` in JSX but forgetting `-- @permission(...)` on the RPC**: Hiding a button in HTML is UX, not security. Always annotate the backend function with `-- @permission('...')` so unauthorized API/RPC calls receive HTTP `403 Forbidden`.
- **`403 Managing access control needs an admin role ...`**: the account may open the console but not change who may do what. Give it an admin role, or a role with `admin.rbac`.
- **Table panel says empty or fails to render columns**: Return `{ items = rows }` (an array table inside the `items` key) from `type="table"` and `type="log"` functions.

## Try It Yourself

1. Start `./bin/lynlua serve examples/kanban --port=8000` and open `http://127.0.0.1:8000/_lyn/admin`.
2. Sign in with one click using **Localhost Dev — Quick Admin Sign-In** (`Ada Lovelace`).
3. Explore all 4 tabs (`Board Operations`, `Sprint Management`, `Bulk Import`, `Team & Security`), click **Tab Docs**, export tasks to CSV, test **Bulk Import** with a sample CSV, and inspect `Linus Torvalds` under **Access Control**.

## Next Steps

- Review the complete curriculum map in [Documentation Index](README.md).
- Jump back to copy-paste patterns in [Common Snippets & Cookbook](snippets.md).
