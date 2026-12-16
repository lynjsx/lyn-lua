-- SprintFlow Kanban domain engine: board queries, DnD move, WIP limits, velocity, CSV bulk import.
local Db = require("lyn.db.db")
local str = require("lyn.util.str")

local M = {}

M.COLUMNS = {
  { key = "backlog", label = "Backlog", wip = 0 },
  { key = "todo", label = "To Do", wip = 6 },
  { key = "in_progress", label = "In Progress", wip = 4 },
  { key = "review", label = "In Review", wip = 3 },
  { key = "done", label = "Done", wip = 0 },
}

local VALID_STATUS = { backlog = true, todo = true, in_progress = true, review = true, done = true }
local VALID_PRIORITY = { low = true, medium = true, high = true, critical = true }

function M.log_activity(actor, action, details)
  Db.table("activity_logs"):insert({
    actor = actor or "System",
    action = action,
    details = details or "",
  })
end

function M.board_snapshot(sprint_id)
  local sprints = Db.table("sprints"):order_by("id", "desc"):get()
  local active_sprint = nil
  for _, s in ipairs(sprints) do
    if sprint_id and s.id == tonumber(sprint_id) then active_sprint = s; break end
    if not active_sprint and s.status == "active" then active_sprint = s end
  end
  active_sprint = active_sprint or sprints[1]

  local q = Db.table("tasks"):order_by("position", "asc"):order_by("id", "asc")
  if active_sprint then q = q:where("sprint_id", active_sprint.id) end
  local tasks = q:get()
  local users = Db.table("users"):select("id", "name", "email", "role", "avatar_color"):order_by("id", "asc"):get()
  local user_map = {}
  for _, u in ipairs(users) do user_map[u.id] = u end
  for _, t in ipairs(tasks) do
    local u = t.assignee_id and user_map[t.assignee_id]
    t.assignee_name = u and u.name or "Unassigned"
  end

  return {
    columns = M.COLUMNS,
    sprint = active_sprint,
    sprints = sprints,
    tasks = tasks,
    users = users,
  }
end

function M.move_task(task_id, target_status, position, actor)
  if not VALID_STATUS[target_status] then
    error("Invalid target status: " .. tostring(target_status))
  end
  local task = Db.table("tasks"):find(tonumber(task_id))
  if not task then error("Task not found") end
  Db.table("tasks"):where("id", task.id):update({
    status = target_status,
    position = tonumber(position) or 0,
  })
  M.log_activity(actor, "task.moved", "#" .. task.id .. " '" .. task.title .. "' -> " .. target_status)
  return Db.table("tasks"):find(task.id)
end

function M.kpis()
  local tasks = Db.table("tasks"):get()
  local total = #tasks
  local done, in_prog, high_prio, pts_total, pts_done = 0, 0, 0, 0, 0
  for _, t in ipairs(tasks) do
    local p = tonumber(t.points) or 0
    pts_total = pts_total + p
    if t.status == "done" then done = done + 1; pts_done = pts_done + p end
    if t.status == "in_progress" then in_prog = in_prog + 1 end
    if t.priority == "high" or t.priority == "critical" then high_prio = high_prio + 1 end
  end
  local rate = total > 0 and math.floor((done / total) * 100) or 0
  return {
    totalTasks = total,
    completedTasks = done,
    inProgress = in_prog,
    highPriority = high_prio,
    pointsCompleted = pts_done .. " / " .. pts_total,
    completionRate = rate .. "%",
  }
end

function M.velocity_series()
  local colors = { backlog = "#64748b", todo = "#3b82f6", in_progress = "#f59e0b", review = "#a855f7", done = "#10b981" }
  local items = {}
  local labels = {}
  local values = {}
  for _, col in ipairs(M.COLUMNS) do
    local cnt = Db.table("tasks"):where("status", col.key):count()
    items[#items + 1] = { label = col.label, count = cnt, color = colors[col.key] }
    labels[#labels + 1] = col.label
    values[#values + 1] = cnt
  end
  return { items = items, labels = labels, values = values, unit = "tasks" }
end

function M.import_tasks_csv(csv_text, sprint_id, actor)
  local rows = str.csv_parse(csv_text or "", { header = true })
  if #rows == 0 then return { imported = 0, skipped = 0, errors = { "CSV contains no data rows" } } end
  local sid = tonumber(sprint_id)
  if not sid then
    local active = Db.table("sprints"):where("status", "active"):first()
    sid = active and active.id or 1
  end
  local imported, skipped = 0, 0
  local errors = {}
  for i, r in ipairs(rows) do
    local title = str.trim(r.title or "")
    if title == "" then
      skipped = skipped + 1
      errors[#errors + 1] = "Row " .. i .. ": missing title"
    else
      local st = str.trim(r.status or "todo"):lower()
      if not VALID_STATUS[st] then st = "todo" end
      local pr = str.trim(r.priority or "medium"):lower()
      if not VALID_PRIORITY[pr] then pr = "medium" end
      local pts = tonumber(r.points) or 3
      Db.table("tasks"):insert({
        sprint_id = sid,
        title = title,
        description = str.trim(r.description or ""),
        status = st,
        priority = pr,
        points = pts,
        labels = str.trim(r.labels or ""),
      })
      imported = imported + 1
    end
  end
  M.log_activity(actor or "Admin", "tasks.csv_import", "Imported " .. imported .. " task(s)")
  return { imported = imported, skipped = skipped, errors = errors }
end

return M
