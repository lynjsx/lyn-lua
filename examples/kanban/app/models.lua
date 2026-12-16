-- ActiveRecord ORM Models for SprintFlow Kanban.
local Model = require("lyn.db.model")

local M = {}

M.User = Model.define({
  table = "users",
  fillable = { "name", "email", "password_hash", "role", "avatar_color" },
  hidden = { "password_hash" },
  casts = { id = "int" },
  timestamps = true,
})

M.Sprint = Model.define({
  table = "sprints",
  fillable = { "name", "goal", "status", "starts_at", "ends_at" },
  casts = { id = "int" },
  timestamps = true,
})

M.Task = Model.define({
  table = "tasks",
  fillable = { "sprint_id", "assignee_id", "title", "description", "status", "priority", "points", "position", "labels" },
  casts = { id = "int", sprint_id = "int", assignee_id = "int", points = "int", position = "int" },
  timestamps = true,
})

M.TaskComment = Model.define({
  table = "task_comments",
  fillable = { "task_id", "user_id", "body" },
  casts = { id = "int", task_id = "int", user_id = "int" },
  timestamps = true,
})

M.TaskAttachment = Model.define({
  table = "task_attachments",
  fillable = { "task_id", "filename", "storage_path", "mime_type", "size_bytes" },
  casts = { id = "int", task_id = "int", size_bytes = "int" },
  timestamps = true,
})

M.ActivityLog = Model.define({
  table = "activity_logs",
  fillable = { "actor", "action", "details" },
  casts = { id = "int" },
  timestamps = true,
})

return M
