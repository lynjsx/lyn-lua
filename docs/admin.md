# Application Admin Console (`/_lyn/admin`) & Granular RBAC

**Lyn Admin** is a built-in, zero-dependency Application Admin Console served at `/_lyn/admin` — featuring dark/light themes, SVG-only icons (zero emojis), built-in rate-limited Login + Localhost Dev Quick Admin Sign-In, RFC-4180 CSV Import & Export, contextual `Tab Docs`, a fixed bottom 9-guide Documentation dock, and live **Granular RBAC Permission Objects** management.

## 1. Annotate Endpoints & RPCs with `-- @admin(...)`

```lua
-- @admin(group="Board Operations", type="stats", title="Board KPIs", icon="bar-chart", order=10)
function admin_board_kpis()
  return Engine.kpis()
end

-- @admin(group="Board Operations", type="table", title="All Tasks", icon="list", order=20, columns={"id","title","status","priority"})
function admin_list_tasks()
  return { items = db("tasks"):order_by("id", "desc"):get() }
end
```

## 2. All 9 Typed Admin Renderers

| Type | Expected Return Shape | UI Behavior |
| --- | --- | --- |
| `stats` | Key-value metrics or `cards` array | Auto-loading KPI metric cards |
| `table` | `{ items = [...] }` | Searchable, sortable table with one-click CSV Export |
| `chart` | `{ labels = [...], series = [...] }` | Pure SVG bar/line charts |
| `log` | `{ items = [...] }` | Searchable audit & activity stream |
| `detail` | Structured Lua table | Key-value record & config inspector |
| `form` | Any table result | Auto-generated typed form from `-- @param` annotations |
| `import` | `{ imported = n, errors = [...] }` | Drag-and-drop RFC-4180 CSV import with preview & dry run |
| `action` | Any table result | Operational action button with optional danger confirmation modal |
| `custom` | `{ html = "..." }` | Custom rendered panel |

## 3. Granular RBAC & Permission Objects (`lyn.permissions`)

Declare **Permission Objects** anywhere in your `.lynl` codebase:

1. **JSX element attribute**: `<button permission="tasks.delete">Delete</button>`
2. **JSX component tag**: `<AdminBanner permission="billing.view" />`
3. **Function annotation**: `-- @permission('tasks.delete', label='Delete Tasks', group='Tasks')`
4. **Imperative check (SSR & browser)**: `is_allowed("tasks.delete")` or `isAllowed("tasks.delete")`

Permissions are enforced identically during SSR (unauthorized elements are stripped completely and `permission=` is never leaked into HTML) and in the browser via `<meta name="lyn-permissions">`. Manage Roles, User Groups, Members, and the Effective Permission Inspector live in `/_lyn/admin#rbac/roles` backed by 7 SQL RBAC tables (`lyn_permission_objects`, `lyn_roles`, `lyn_role_permissions`, `lyn_user_groups`, `lyn_user_group_members`, `lyn_group_roles`, `lyn_user_roles`).
