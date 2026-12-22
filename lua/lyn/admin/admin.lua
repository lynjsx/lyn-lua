-- What an app says about its Admin Console: tabs (Admin.group), and handlers and pages that code adds
-- (Admin.register). Endpoints and functions say the same with -- @admin(...).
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

local TYPES = {}
for _, t in ipairs({ M.TABLE, M.STATS, M.CHART, M.LOG, M.DETAIL, M.FORM, M.IMPORT, M.ACTION, M.CUSTOM }) do TYPES[t] = true end

M.DEFAULT_ORDER = 100

local groups = {}       -- lower(name) -> { name, icon, order, description }
local registered = {}   -- id -> { id, handler, meta }

function M.default_auto_load(kind)
  return kind == M.TABLE or kind == M.STATS or kind == M.CHART or kind == M.LOG or kind == M.DETAIL
end

-- A tab's icon, place and description. `name` is the group's, in any case.
function M.group(name, opts)
  opts = opts or {}
  local clean = str.trim(name)
  assert(clean ~= "", "Admin.group needs a name")
  groups[clean:lower()] = {
    name = clean,
    icon = opts.icon or "",
    order = tonumber(opts.order) or M.DEFAULT_ORDER,
    description = opts.description or "",
  }
  return groups[clean:lower()]
end

function M.groups()
  return groups
end

local function text(v, default) return type(v) == "string" and str.trim(v) or default end

-- The options of -- @admin(...) or Admin.register(), with their defaults. A type nobody knows is "custom".
function M.normalize_meta(opts)
  opts = opts or {}
  local kind = text(opts.type, M.ACTION):lower()
  local group = text(opts.group, "")
  return {
    group = group ~= "" and group or "General",
    type = TYPES[kind] and kind or M.CUSTOM,
    title = opts.title,
    description = text(opts.description, ""),
    icon = text(opts.icon, ""),
    order = tonumber(opts.order) or M.DEFAULT_ORDER,
    group_order = tonumber(opts.group_order),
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

-- Adds a function of the app's Lua code to the console. opts: those of -- @admin(...), and `params`, the parameters
-- it takes ({ { name = "email", type = "string" }, ... }): without them, their names are all the console knows.
function M.register(id, handler, opts)
  assert(type(id) == "string" and str.trim(id) ~= "", "Admin.register requires a non-empty id")
  assert(type(handler) == "function", "Admin.register requires a function handler")
  opts = opts or {}
  if opts.type ~= nil and not TYPES[tostring(opts.type):lower()] then
    local names = {}
    for t in pairs(TYPES) do names[#names + 1] = t end
    table.sort(names)
    error("Admin.register: unknown type '" .. str.log_safe(opts.type, 60) .. "'. Use one of " .. table.concat(names, ", "), 2)
  end
  id = str.trim(id)
  registered[id] = { id = id, handler = handler, meta = M.normalize_meta(opts) }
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
