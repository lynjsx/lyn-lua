-- SprintFlow Kanban bootstrap: SQLite WAL, Migrations, Seeding, Auth, RBAC, Live, Storage, Queue, Admin groups.
local Db = require("lyn.db.db")
local Migrator = require("lyn.db.migrator")
local Auth = require("lyn.auth.auth")
local Permissions = require("lyn.permissions")
local Live = require("lyn.live.live")
local Storage = require("lyn.storage.storage")
local Queue = require("lyn.queue.queue")
local Admin = require("lyn.admin.admin")
local fs = require("lyn.util.fs")

return function(project)
  local db_path = fs.join(project.root, "data", "kanban.sqlite")
  Db.connect("sqlite:" .. db_path, { wal = true })
  Migrator.migrate(fs.join(project.root, "database", "migrations"))

  Storage.configure({
    default = "local",
    disks = { ["local"] = { root = fs.join(project.root, "data", "storage"), url_prefix = "/storage" } },
  })

  Auth.configure({
    table = "users",
    identity_column = "email",
    password_column = "password_hash",
    login_redirect = "/login",
  })

  Auth.define_gate("admin", function(u)
    return u and (u.role == "admin" or u.role == "lead" or Permissions.allowed("admin.access", u))
  end)

  -- Seed demo users, sprints, tasks, and RBAC roles/groups once
  if Db.table("users"):count() == 0 then
    local pw = Auth.hash("password")
    local ada = Db.table("users"):insert_get_id({ name = "Ada Lovelace", email = "ada@sprintflow.dev", password_hash = pw, role = "admin", avatar_color = "#4f5b93" })
    local grace = Db.table("users"):insert_get_id({ name = "Grace Hopper", email = "grace@sprintflow.dev", password_hash = pw, role = "lead", avatar_color = "#059669" })
    local linus = Db.table("users"):insert_get_id({ name = "Linus Torvalds", email = "linus@sprintflow.dev", password_hash = pw, role = "member", avatar_color = "#d97706" })

    local s1 = Db.table("sprints"):insert_get_id({ name = "Sprint 14 — LuaJIT Core", goal = "Ship JSX compiler, Studio, Admin Console & HMR", status = "active", starts_at = "2026-12-01", ends_at = "2026-12-14" })
    Db.table("sprints"):insert({ name = "Sprint 15 — Scale & Mesh", goal = "Multi-node service mesh and Redis realtime", status = "planned", starts_at = "2026-12-15", ends_at = "2026-12-28" })

    Db.table("tasks"):insert({
      { sprint_id = s1, assignee_id = ada, title = "Build .lynlua JSX-in-Lua compiler", description = "Parse JSX tags, expressions, and emit minimal Lua+JS.", status = "done", priority = "critical", points = 8, position = 1, labels = "compiler,core" },
      { sprint_id = s1, assignee_id = grace, title = "Port Lyn Studio & Admin Console", description = "Match exact dark/light PHP.net look with all 9 typed renderers.", status = "in_progress", priority = "high", points = 5, position = 1, labels = "studio,admin" },
      { sprint_id = s1, assignee_id = linus, title = "Native LuaJIT FFI SQLite & DevServer HMR", description = "Zero LuaRocks dependencies with SSE push hot reload.", status = "review", priority = "high", points = 5, position = 1, labels = "runtime,hmr" },
      { sprint_id = s1, assignee_id = ada, title = "RBAC Role & Group Inspector", description = "Wildcard permissions + admin access control UI.", status = "todo", priority = "medium", points = 3, position = 1, labels = "security,rbac" },
      { sprint_id = s1, assignee_id = grace, title = "Achieve 98%+ automated line coverage", description = "Cover every edge case across Lua & JS runtimes.", status = "backlog", priority = "medium", points = 5, position = 1, labels = "testing" },
    })

    Db.table("activity_logs"):insert({ actor = "Ada Lovelace", action = "sprint.started", details = "Sprint 14 — LuaJIT Core kicked off" })

    -- Seed RBAC permission objects, roles, and user groups
    Permissions.define("admin.access", { group = "Admin", label = "Access Admin Console" })
    Permissions.define("tasks.create", { group = "Board", label = "Create tasks" })
    Permissions.define("tasks.move", { group = "Board", label = "Move tasks across columns" })
    Permissions.define("tasks.delete", { group = "Board", label = "Delete tasks" })
    Permissions.define("tasks.import", { group = "Board", label = "Bulk CSV import tasks" })
    Permissions.define("sprints.manage", { group = "Sprints", label = "Create & close sprints" })

    local admin_role = Permissions.save_role({ name = "Workspace Admin", slug = "workspace-admin", description = "Full board, sprint, and RBAC control", permissions = { "*" } })
    local lead_role = Permissions.save_role({ name = "Tech Lead", slug = "tech-lead", description = "Manage tasks and sprints", permissions = { "admin.access", "tasks.*", "sprints.manage" } })
    local dev_role = Permissions.save_role({ name = "Engineer", slug = "engineer", description = "Create and move tasks", permissions = { "tasks.create", "tasks.move" } })

    Permissions.assign_role_to_user(ada, admin_role)
    Permissions.assign_role_to_user(grace, lead_role)
    Permissions.assign_role_to_user(linus, dev_role)

    Permissions.save_group({ name = "Core Platform", slug = "core-platform", description = "Platform leads", role_ids = { admin_role, lead_role }, member_ids = { tostring(ada), tostring(grace) } })
    Permissions.save_group({ name = "Contributors", slug = "contributors", description = "Sprint contributors", role_ids = { dev_role }, member_ids = { tostring(linus) } })
  end

  Live.watch("tasks")
  Live.watch("sprints")

  -- Register background jobs
  Queue.register("export_sprint_report", function(payload, ctx)
    ctx.progress(25, "Collecting sprint tasks")
    local tasks = Db.table("tasks"):where("sprint_id", payload.sprint_id or 1):get()
    ctx.progress(75, "Formatting CSV summary")
    local lines = { "id,title,status,priority,points" }
    for _, t in ipairs(tasks) do
      lines[#lines + 1] = string.format("%d,%q,%s,%s,%d", t.id, t.title, t.status, t.priority, t.points or 0)
    end
    local path = "exports/sprint_" .. tostring(payload.sprint_id or 1) .. ".csv"
    Storage.put(path, table.concat(lines, "\n"))
    ctx.progress(100, "Export saved to " .. path)
    return { path = path, rows = #tasks }
  end)

  -- Register Admin Console groups (exact SprintFlow grouping!)
  Admin.group("Board Operations", { icon = "grid", order = 10, description = "Live KPIs, task directory, status chart, and activity log" })
  Admin.group("Sprint Management", { icon = "layers", order = 20, description = "Sprint lifecycle, velocity, and background exports" })
  Admin.group("Bulk Import", { icon = "upload", order = 30, description = "CSV bulk import for backlog items with preview & validation" })
  Admin.group("Team & Security", { icon = "users", order = 40, description = "Members directory and workspace maintenance" })
end
