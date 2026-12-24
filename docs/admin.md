# Application Admin Console (`/_lyn/admin`) & Granular RBAC

**Lyn Admin** (`lyn.admin.admin`, `lyn.admin.admin_panel`, and the pages in `lua/lyn/dev/ui/`) is a built-in, zero-dependency **Application Admin Console** served at `/_lyn/admin` — paired with **Granular RBAC & Permission Objects** (`lyn.permissions`). Its pages are the same files in every Lyn port.

Unlike [Lyn Studio](studio.md) (which is strictly development-only for inspecting compiler internals and running raw SQL), **Lyn Admin is built for both development and production**. It automatically discovers your application's `-- @admin(...)` endpoints and RPC functions, organizes them into tabs with 9 typed renderers (CSV import and export included), has a rate-limited sign-in page (and a one-click one for you on your own computer), refuses to start unprotected in production, includes 9 reference guides (**Docs**, and **Tab Docs** in every tab), and manages Roles, User Groups, and **Permission Objects** live in SQL.

## What You Will Learn

- How to annotate endpoints and RPCs with `-- @admin(...)` and organize them with `Admin.group(...)`.
- All **9 typed admin renderers** (`stats`, `table`, `chart`, `log`, `detail`, `form`, `import`, `action`, `custom`), their exact return shapes, and auto-load defaults.
- How CSV Import (file upload, paste, dry-run preview) and one-click CSV Export work.
- How Login, Localhost Dev Quick Admin Sign-In, fail-closed production guards, host checks, and CSRF enforcement protect `/_lyn/admin`.
- How **Granular RBAC Permission Objects** work across `<div permission="...">`, `<Comp permission="..." />`, `-- @permission(...)`, `is_allowed(...)` / `isAllowed(...)`, Roles, User Groups, and the 7 `lyn_*` SQL RBAC tables.

## Opening the Admin Console

In development, `./bin/lynlua serve` enables `/_lyn/admin` automatically:

```bash
./bin/lynlua serve examples/kanban
# App:           http://127.0.0.1:8080/
# Lyn Studio UI: http://127.0.0.1:8080/_lyn/studio
# Lyn Admin UI:  http://127.0.0.1:8080/_lyn/admin
```

The console is titled with the `name` in lyn.json (`<name> Admin`). Its **Docs** tab has nine guides with Lua samples, and **Tab Docs** in every group tab shows what that tab holds and code to copy for it.

---

## 1. Organizing Tabs (`Admin.group`) & Annotating Functions (`-- @admin`)

Define your top-level tabs and ordering in `app/boot.lua` with `Admin.group(name, opts)`:

```lua
-- app/boot.lua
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
    { label = "Todo", value = db("tasks"):where("status", "todo"):count() },
    { label = "Done", value = db("tasks"):where("status", "done"):count(), color = "green" },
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

An endpoint or a server function without `-- @admin(...)` is listed too when it is the administrators' by its path or name: `/admin` or `/api/admin` in its path, a name that starts with `admin_`, a module named `admin` in its path, or `-- @auth("admin")`. A function that nothing calls is listed only when it says `-- @admin(...)`; it can be run from the console alone, never through `/_lyn/rpc`. `-- @admin(hidden=true)` leaves one out, `app:admin({ auto_discover = false })` lists only what is annotated, and `include_all = true` everything.

For those without an annotation the console works out:

| What | From |
| --- | --- |
| `group` | The first part of the path after `api` and `admin` (`/api/admin/reports/summary`: Reports); for a server function its module's name; else General |
| `type` | An upload with `import`, `csv` or `bulk` in its name: `import`. `stats`, `kpi`, `metrics`, `summary`, `overview`, `counts`: `stats`. `audit`, `log`, `activity`, `events`, `feed`, `history`: `log`. `chart`, `breakdown`, `series`, `trend`, `distribution`: `chart`. `health`, `status`, `info`, `config`, `detail`, `inspect`, `get_`, `show_`: `detail`. `GET`, or `list_`, `all_`, `search_`, `find_`: `table`. `DELETE`, or `delete_`, `remove_`, `purge_`, `clear_`, `run_` and the like: `action`. Else `form` with parameters, `action` without |
| `danger`, `confirm` | On for `DELETE` and names with `delete`, `remove`, `purge`, `flush`, `revoke`, `reset`, `drop`, `ban`, `suspend` |
| `title` | The function's name (`list_admin_users`: List Admin Users) |

The console makes each form field from its `-- @param`: `bool` a checkbox, `int` and `float` a number, `table` JSON, an uploaded file a file, and of texts by name: `password`, `secret`, `token` hidden, `email`, `date`, `url`, and `body`, `description`, `notes`, `message` and the like a text area. `fields` changes one: `fields={role={type="select",options={"member","admin"}}}` takes `type`, `label`, `options` (a list, `{ value = "Label" }`, or `{ { value = "a", label = "A" } }`), `placeholder`, `help`, `default`, `required`, `min`, `max`, `step` and `rows`.

---

## 2. All 9 Typed Admin Renderers

| Type | Constant (`lyn.admin.admin`) | Loads by Itself? | What the Function Returns | What the Console Shows |
| --- | --- | --- | --- | --- |
| `stats` | `Admin.STATS` | Yes | Names and values; lists of rows inside become small tables | Cards |
| `table` | `Admin.TABLE` | Yes | A list of rows, or `{ items = rows }` (also `data`, `rows`, `records`, `results`) | A table with search, sorting, pages of 25 and CSV export |
| `chart` | `Admin.CHART` | Yes | `{ { label = "Done", value = 12, color = "green" } }`, or names and numbers | Bars with their share |
| `log` | `Admin.LOG` | Yes | A list of entries | A stream with a filter and status badges |
| `detail` | `Admin.DETAIL` | Yes | Names and values | Two columns, nested values as JSON |
| `form` | `Admin.FORM` | No | Anything | A form; a `422` of `validate()` shows at its fields |
| `import` | `Admin.IMPORT` | No | A summary such as `{ imported = 5, skipped = 1, errors = {} }` | A CSV file or pasted text with a preview of 5 rows, and a template from `columns` |
| `action` | `Admin.ACTION` | No | Anything | A button, with a question first when `confirm` is set |
| `custom` | `Admin.CUSTOM` | No | Anything | The answer as it fits, or as JSON |

A panel that loads by itself does so only when each of its parameters has a default. In a tab with a table and an import, the table has an **Import CSV** button. After a form, action or import the tab's other panels load again. Text in an exported CSV file that a spreadsheet would run as a formula gets a `'` in front.

### All `-- @admin(...)` Options

| Option | Default | Meaning |
| --- | --- | --- |
| `group` | `"General"` | The tab |
| `type` | `"action"` | One of the nine above; an unknown one is `custom` |
| `title`, `description` | the function's name, its comment | The heading |
| `icon` | the type's | `dashboard`, `users`, `tasks`, `settings`, `table`, `stats`, `chart`, `form`, `action`, `log`, `detail`, `import`, `upload`, `download`, `shield`, `database`, `mail`, `key`, `layers`, `folder`, `terminal`, `spreadsheet`, `book` |
| `order`, `group_order` | `100`, none | The place in the tab, and the tab's place (`Admin.group`'s `order` comes first) |
| `ability` | that of `-- @auth` | Who sees and runs it |
| `fields` | none | Changes to form fields (above) |
| `columns` | all | The columns of a table (those that look like passwords, hashes or tokens show only when named here), or of an import's template |
| `confirm`, `danger` | none, `false` | A question before it runs, a red button |
| `auto_load` | by type | `false`: a type that reads (`stats`, `table`, `chart`, `log`, `detail`) waits for a click. The others never load by themselves, whatever this says |
| `submit_label` | by type | The button's text |
| `hidden` | `false` | Leaves it out |

`Admin.register(id, handler, opts)` takes the same options, plus `params` for a function whose parameters need types: `params = { { name = "days", type = "int", default = 30 } }`.

### All `app:admin(...)` Options

| Option | Default | Meaning |
| --- | --- | --- |
| `title` | `<name> Admin` | The console's title |
| `guard` | none | `function(req)`: only `true` lets a request in |
| `ability` | none | What an account needs (`Auth.can(ability)`) |
| `authenticate` | none | `function(identity, password, req)`: the user or `true` for the right password |
| `built_in_login` | `true` | `false` sends guests to the app's own sign-in page (`login_redirect`) |
| `require_login` | by itself | `true`: a sign-in also in development |
| `auto_discover`, `include_all` | `true`, `false` | What is listed (above) |
| `allowed_hosts` | none | Host names it answers to, together with `LYN_ADMIN_HOSTS` |
| `prefix` | `/_lyn/admin` | Its address: a path on this site, else `app:admin()` raises |

---

## 3. Authentication, Localhost Quick Sign-In & Production Guards

### Built-In Login & Localhost Dev Quick Admin Sign-In

When your database has a `users` table (or `LYN_ADMIN_PASSWORD` / `LYN_ADMIN_PASSWORD_HASH` / `authenticate` is configured), visiting `/_lyn/admin` renders a clean built-in Login screen:

- **Email + Password Login**: checked by `authenticate(identity, password, req)` if you gave one, else against `LYN_ADMIN_PASSWORD_HASH` (or `LYN_ADMIN_PASSWORD`) with the name in `LYN_ADMIN_EMAIL` or `LYN_ADMIN_USER` (`admin` when neither is set), else against the `users` table. Attempts are limited: 10 per address a minute (an IPv6 `/64` counting as one address), and per account 20 in 5 minutes from devices it hasn't signed in from. After a successful sign-in the browser keeps a signed `lyn_admin_device` cookie (30 days, `HttpOnly`, `SameSite=Strict`, this account only); from that device the account has its own limit of 10 in 5 minutes instead of the shared 20, so someone guessing from many addresses can't lock the administrator out of a device they already use.
- **Localhost Dev — Quick Admin Sign-In**: a list of the accounts with an administrator's `role` (`admin`, `super`, `superadmin`, `super_admin`, `owner`), one click each, without a password. It is there only while **all** of this holds; otherwise the list is empty and its address answers `403`:
  - the app isn't in production;
  - nothing says who may come in: no `guard`, `ability` or `authenticate`, and no `LYN_ADMIN_PASSWORD` or `LYN_ADMIN_PASSWORD_HASH`;
  - the address in the browser is `localhost`, `*.localhost` or a loopback address (`127.0.0.1`, `[::1]`). A name in `allowed_hosts` doesn't count: it may be a tunnel's;
  - the request comes from this computer, and no tunnel or proxy passes on another address ([the same rule as Studio's](studio.md#security-architecture-strictly-development-only), with the same warning about raw TCP forwards).

  The session it makes works only on this computer, and ends when the account changes or a password is set. In an app without a `users` table, a password or another rule, the whole console is only for you in the same way.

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

- **Security headers on every Admin response**: `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, `Content-Security-Policy: frame-ancestors 'none'`, `Cross-Origin-Resource-Policy: same-origin`, `Referrer-Policy: no-referrer`.
- **CSRF & Same-Origin**: Every Admin API call requires header `X-Lyn-Admin: 1`, rejects `Sec-Fetch-Site` other than `same-origin`/`none`, and verifies `Origin` matches `Host`.
- **Host allow-list**: without an access rule of your own, and in development also with a `LYN_ADMIN_PASSWORD`, the console answers only at `localhost` and IP addresses, so that another site can't reach it through its own name. Add names with `allowed_hosts = { ... }` or `LYN_ADMIN_HOSTS=admin.example.com`; once there is a list, every other name gets HTTP `403`.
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
- **In the Browser**: Lyn Lua injects `<meta name="lyn-permissions" content='["tasks.create","tasks.move"]'>` for the signed-in user into pages whose browser code asks for a permission (automatically refreshed on SPA navigation!). Both `is_allowed("...")` and `isAllowed("...")` read this list and match exact keys, wildcards (`*`, `tasks.*`, `tasks:*`), and pipe-separated OR expressions.
- **On the Server**: Never rely on UI hiding alone! Always pair `<button permission="tasks.delete">` with `-- @permission('tasks.delete')` on the server function so direct `POST /_lyn/rpc` or `curl` calls are enforced with HTTP `401` / `403`!

### Managing Roles, User Groups & Inspector Live (`/_lyn/admin#rbac/roles`)

Open **Access Control** inside `/_lyn/admin` to manage RBAC live without touching SQL by hand:
- **Permission Objects**: the keys found in your code (`code`), and those you add here, which are the only ones you can delete.
- **Roles**: Create named roles (e.g. `Workspace Admin` with `*`, `Tech Lead` with `tasks.*` and `sprints.manage`, `Engineer` with `tasks.create` and `tasks.move`) and check off permission boxes.
- **User Groups**: Group users by team (`Core Platform`, `Contributors`), assign roles to the group, and add/remove members — users automatically inherit the union of their direct roles and all their group roles!
- **Effective User Inspector**: Pick any user to see their roles with where each comes from (given directly, or by a group), their groups, and what they may do (`Permissions.inspect_user(user)`).

### All 7 SQL RBAC Tables (`lyn.permissions`)

The first role, group or permission object you save makes these 7 tables in SQLite (so does `Permissions.ensure_tables()`). Looking at **Access Control** makes none:

| Table Name | Purpose |
| --- | --- |
| `lyn_permission_objects` | Registry of permission keys (`key`, `label`, `group_name`, `description`, `source`) |
| `lyn_roles` | Named roles (`id`, `slug`, `name`, `description`) |
| `lyn_role_permissions` | Many-to-many join between roles and `permission_key` grants (supports `*` and `group.*`) |
| `lyn_user_groups` | Named user groups / teams (`id`, `slug`, `name`, `description`) |
| `lyn_user_group_members` | Users belonging to each group (`group_id`, `user_id`) |
| `lyn_group_roles` | Roles attached to each user group (`group_id`, `role_id`) |
| `lyn_user_roles` | Direct roles assigned straight to individual users (`user_id`, `role_id`) |

### Programmatic RBAC API (`app/boot.lua` Seeding)

```lua
local Permissions = require("lyn.permissions")

Permissions.define("tasks.delete", { group = "Board", label = "Delete tasks" })
local lead_role = Permissions.save_role({
  name = "Tech Lead",
  slug = "tech_lead",
  permissions = { "admin.access", "tasks.*", "sprints.manage" },
})
Permissions.assign_role_to_user(user_id, lead_role)
Permissions.save_group({
  name = "Core Platform",
  slug = "core_platform",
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

Rules added in `app/boot.lua` hold for the whole process. `resolve_using` and `grant` called while a request is handled hold for that request only.

## Common Mistakes & Troubleshooting

- **`Unguarded Lyn Admin cannot be enabled when APP_ENV/LYN_ENV is production`**: Pass `ability = "admin"`, `guard = fn`, `authenticate = fn`, or set `LYN_ADMIN_PASSWORD_HASH` in `.env` before deploying to production.
- **Button disappears even for an admin user**: Check that the admin user either has a role granting `"*"` (or the matching permission key) in `lyn_user_roles` / `lyn_group_roles`, OR a `Permissions.resolve_using(...)` callback in `app/boot.lua`. Use **Admin -> Access Control -> User Inspector** to see the user's exact effective permissions in 2 seconds!
- **Adding `permission="..."` in JSX but forgetting `-- @permission(...)` on the RPC**: Hiding a button in HTML is UX, not security. Always annotate the backend function with `-- @permission('...')` so unauthorized API/RPC calls receive HTTP `403 Forbidden`.
- **`403 Managing access control needs an admin role ...`**: the account may open the console but not change who may do what. Give it an admin role, or a role with `admin.rbac`.
- **Table panel says empty or fails to render columns**: Return `{ items = rows }` (an array table inside the `items` key) from `type="table"` and `type="log"` functions.

## Try It Yourself

1. Start `./bin/lynlua serve examples/kanban` and open `http://127.0.0.1:8080/_lyn/admin`.
2. Sign in with one click using **Localhost Dev — Quick Admin Sign-In**.
3. Explore all 4 tabs (`Board Operations`, `Sprint Management`, `Bulk Import`, `Team & Security`), click **Tab Docs**, export tasks to CSV, test **Bulk Import** with a sample CSV, and inspect `Linus Torvalds` under **Access Control**.

## Next Steps

- Review the complete curriculum map in [Documentation Index](README.md).
- Jump back to copy-paste patterns in [Common Snippets & Cookbook](snippets.md).
