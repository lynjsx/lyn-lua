-- Admin Console metadata & programmatic registration registry matching Lyn\Admin.
local str = require("lyn.util.str")

local M = {}

M.TABLE = "table"
M.STATS = "stats"
M.CHART = "chart"
M.LOG = "log"
M.DETAIL = "detail"
M.FORM = "form"
M.IMPORT = "import"
M.ACTION = "action"
M.CUSTOM = "custom"

local groups = {}       -- lower(name) -> { name, icon, order, description }
local registered = {}   -- id -> { id, handler, meta }

function M.default_auto_load(kind)
  return kind == M.TABLE or kind == M.STATS or kind == M.CHART or kind == M.LOG or kind == M.DETAIL
end

function M.group(name, opts)
  opts = opts or {}
  local key = tostring(name):lower()
  groups[key] = {
    name = name,
    icon = opts.icon or "",
    order = tonumber(opts.order) or 50,
    description = opts.description or "",
  }
  return groups[key]
end

function M.groups()
  return groups
end

function M.normalize_meta(opts)
  opts = opts or {}
  local t = (opts.type or M.ACTION):lower()
  return {
    group = opts.group or "General",
    type = t,
    title = opts.title,
    description = opts.description or "",
    icon = opts.icon or "",
    order = tonumber(opts.order) or 50,
    group_order = opts.group_order and tonumber(opts.group_order) or nil,
    ability = opts.ability,
    columns = opts.columns or {},
    fields = opts.fields or {},
    confirm = opts.confirm,
    danger = opts.danger == true,
    auto_load = opts.auto_load,
    submit_label = opts.submit_label,
    hidden = opts.hidden == true,
    params = opts.params,
  }
end

function M.register(id, handler, opts)
  assert(type(id) == "string" and str.trim(id) ~= "", "Admin.register requires a non-empty id")
  assert(type(handler) == "function", "Admin.register requires a function handler")
  registered[id] = {
    id = id,
    handler = handler,
    meta = M.normalize_meta(opts),
  }
  return registered[id]
end

function M.registered()
  return registered
end

function M.reset()
  groups = {}
  registered = {}
end

return M
