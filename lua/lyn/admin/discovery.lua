-- What the Admin Console lists: endpoints, server functions, functions with -- @admin(...) and what Admin.register()
-- added, each with its form fields, and the tabs they are on.
local Admin = require("lyn.admin.admin")
local Attributes = require("lyn.http.attributes")
local ServerRegistry = require("lyn.runtime.server_registry")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}

local function or_null(v) if v == nil then return json.null end return v end

local function has_any(text, words)
  for _, w in ipairs(words) do
    if text:find(w, 1, true) then return true end
  end
  return false
end

local function starts_any(text, prefixes)
  for _, p in ipairs(prefixes) do
    if str.starts_with(text, p) then return true end
  end
  return false
end

local function short_name(fqn) return fqn:match("([^%.]+)$") or fqn end

local VALUE_TYPES = {
  int = "int", integer = "int", float = "float", number = "float", bool = "bool", boolean = "bool",
  string = "string", table = "array", array = "array", list = "array", object = "array", map = "array",
}

-- The page turns what was typed into a value of this type
function M.value_type(lua_type)
  return VALUE_TYPES[tostring(lua_type or ""):lower()] or "mixed"
end

local BY_VALUE = { bool = "checkbox", int = "number", float = "number", array = "json" }
local TEXTAREA = { "body", "content", "description", "notes", "bio", "message", "reason", "sql", "json", "payload", "markdown", "html" }

function M.input_type(name, value_type)
  if BY_VALUE[value_type] then return BY_VALUE[value_type] end
  local low = name:lower()
  if has_any(low, { "password", "passwd", "secret", "token" }) then return "password" end
  if low:find("email", 1, true) then return "email" end
  if low == "date" or str.ends_with(low, "_date") or has_any(low, { "due_date", "start_date", "end_date" }) then return "date" end
  if low == "url" or str.ends_with(low, "_url") or has_any(low, { "website", "endpoint", "webhook" }) then return "url" end
  if has_any(low, TEXTAREA) then return "textarea" end
  return "text"
end

local function text_of(v)
  if type(v) == "number" then return json.encode_number(v) end
  return str.utf8_sanitize(tostring(v))
end

-- { "a", "b" }, { { value = "a", label = "A" } } or { a = "A" } (in the order of the keys) as the page wants them
local function options_of(list)
  local out = json.array({})
  local function add(value, label) out[#out + 1] = { value = text_of(value), label = text_of(label) } end
  if str.is_list(list) then
    for _, v in ipairs(list) do
      if type(v) ~= "table" then add(v, v)
      elseif v.value ~= nil then add(v.value, v.label == nil and v.value or v.label) end
    end
  else
    local keys = str.keys(list)
    table.sort(keys, function(a, b)
      if type(a) == type(b) then return a < b end
      return type(a) == "number"
    end)
    for _, k in ipairs(keys) do add(k, list[k]) end
  end
  return out
end

local function limit_of(v)
  return (type(v) == "number" or type(v) == "string") and v or json.null
end

local function field_of(p, override, source)
  local value_type = M.value_type(p.type)
  local typed = type(p.type) == "string" and p.type:lower() ~= "mixed" and p.type ~= ""
  local input = type(override.type) == "string" and str.trim(override.type):lower()
    or (p.is_upload and "file" or M.input_type(p.name, value_type))
  local options = json.array({})
  if type(override.options) == "table" then
    options = options_of(override.options)
    if override.type == nil then input = "select" end
  end
  local required = typed and not (p.optional or p.nullable or p.has_default)
  if override.required ~= nil then required = override.required == true end
  local default = p.default
  if override.default ~= nil then default = override.default end
  local step = value_type == "int" and "1" or (value_type == "float" and "any" or nil)
  return {
    name = p.name,
    label = type(override.label) == "string" and override.label or str.humanize(p.name),
    valueType = value_type,
    input = input,
    source = source,
    required = required,
    nullable = p.nullable == true or not typed,
    default = or_null(default),
    placeholder = type(override.placeholder) == "string" and override.placeholder or "",
    help = type(override.help) == "string" and override.help or "",
    options = options,
    min = limit_of(override.min),
    max = limit_of(override.max),
    step = limit_of(override.step == nil and step or override.step),
    rows = tonumber(override.rows) or 3,
  }
end

local SUBMIT_LABEL = {
  table = "Load", log = "Load", stats = "Fetch", chart = "Fetch", detail = "Fetch",
  form = "Submit", action = "Run Action", import = "Import CSV",
}

-- One thing the console lists. target: { id, kind, fqn, params, admin, endpoint, source, discovery, meta }
local function item_of(target)
  local admin, endpoint, meta = target.admin, target.endpoint, target.meta or {}
  local in_path = {}
  for _, name in ipairs(endpoint and endpoint.placeholders or {}) do in_path[name] = true end

  local params, has_upload, waits = json.array({}), false, false
  for _, p in ipairs(target.params) do
    if not p.is_request then
      local source = "arg"
      if endpoint then
        source = in_path[p.name] and "path" or (p.is_upload and "file") or (endpoint.takes_body and "body" or "query")
      end
      local override = admin.fields[p.name]
      local field = field_of(p, type(override) == "table" and override or {}, source)
      has_upload = has_upload or field.input == "file"
      waits = waits or (field.required and (json.is_null(field.default) or field.default == ""))
      params[#params + 1] = field
    end
  end

  -- (the page's Refresh repeats what loads by itself: never what changes something, whatever the app asked for)
  local reads = Admin.default_auto_load(admin.type)
  local auto_load = reads and not waits
  if reads and admin.auto_load ~= nil then auto_load = admin.auto_load end
  local title = type(admin.title) == "string" and str.trim(admin.title) or ""
  local submit = type(admin.submit_label) == "string" and str.trim(admin.submit_label) or ""
  local confirm = type(admin.confirm) == "string" and admin.confirm or nil
  local columns = json.array({})
  for i, c in ipairs(admin.columns) do columns[i] = text_of(c) end
  local ability = M.ability_of(target)

  return {
    id = target.id,
    kind = target.kind,
    group = admin.group,
    groupSlug = str.slugify(admin.group),
    groupOrder = or_null(admin.group_order),
    type = admin.type,
    title = title ~= "" and title or str.humanize(short_name(target.fqn)),
    description = admin.description ~= "" and admin.description or (meta.doc or ""),
    icon = admin.icon,
    order = admin.order,
    ability = or_null(ability),
    method = endpoint and endpoint.method or "POST",
    path = or_null(endpoint and endpoint.path),
    fn = target.fqn,
    placeholders = json.array({ unpack(endpoint and endpoint.placeholders or {}) }),
    hasUpload = has_upload,
    params = params,
    columns = columns,
    attributes = json.array(Attributes.describe(meta)),
    source = target.source or "",
    confirm = or_null(confirm),
    danger = admin.danger,
    autoLoad = auto_load == true,
    submitLabel = submit ~= "" and submit or SUBMIT_LABEL[admin.type] or "Execute",
    discovery = target.discovery,
  }
end

-- What a user needs to see and run it: the ability of -- @admin, else that of -- @auth
function M.ability_of(target)
  local ability = target.admin.ability
  if ability == nil then ability = target.meta and target.meta.auth and target.meta.auth.ability end
  return type(ability) == "string" and ability ~= "" and ability or nil
end

-- ---------------------------------------------------------------------------------------------------------------
-- What isn't annotated but is the administrators' by its path or name
-- ---------------------------------------------------------------------------------------------------------------

local function is_admins(fqn, meta, endpoint)
  if endpoint then
    local p = endpoint.path:lower()
    if p == "/admin" or p == "/api/admin" or str.starts_with(p, "/api/admin/") or p:find("/admin/", 1, true) then return true end
  end
  if str.starts_with(short_name(fqn):lower(), "admin_") or fqn:lower():find("%.admin%.") then return true end
  local ability = meta.auth and meta.auth.ability
  return type(ability) == "string" and ability:lower():find("admin", 1, true) ~= nil
end

-- Folders that say where a function is, not what it is about
local PLAIN = { ui = true, api = true, actions = true, admin = true, pages = true, components = true, index = true }

local function group_from(fqn, endpoint)
  if endpoint then
    local leading = true
    for segment in endpoint.path:gmatch("[^/]+") do
      if segment:sub(1, 1) ~= "{" then
        local low = segment:lower()
        if not (leading and (low == "api" or low == "admin")) then return str.humanize(segment) end
      end
    end
    return "General"
  end
  local folder = fqn:match("([^%.]+)%.[^%.]+$")
  return folder and not PLAIN[folder:lower()] and str.humanize(folder) or "General"
end

local function infer(fqn, params, endpoint)
  local name = short_name(fqn):lower()
  local method = endpoint and endpoint.method or "POST"
  local has_params, has_upload = false, false
  for _, p in ipairs(params) do
    has_upload = has_upload or p.is_upload == true
    has_params = has_params or not p.is_request
  end
  local kind
  if (has_upload and has_any(name .. " " .. (endpoint and endpoint.path:lower() or ""), { "import", "csv", "bulk" }))
    or starts_any(name, { "import_", "csv_import", "bulk_import" }) then kind = Admin.IMPORT
  elseif has_any(name, { "stats", "metrics", "kpi", "summary", "overview", "counts" }) then kind = Admin.STATS
  elseif has_any(name, { "audit", "log", "activity", "activities", "events", "feed", "history" }) then kind = Admin.LOG
  elseif has_any(name, { "chart", "breakdown", "series", "trend", "distribution" }) then kind = Admin.CHART
  elseif has_any(name, { "health", "status", "info", "config", "detail", "inspect", "get_", "show_" }) then kind = Admin.DETAIL
  elseif method == "GET" or starts_any(name, { "list_", "all_", "search_", "find_", "browse_", "fetch_" }) then kind = Admin.TABLE
  elseif method == "DELETE" or starts_any(name, { "delete_", "remove_", "purge_", "prune_", "clear_", "reset_", "flush_", "run_",
    "trigger_", "dispatch_", "revoke_", "suspend_", "ban_" }) then kind = Admin.ACTION
  else kind = has_params and Admin.FORM or Admin.ACTION end

  local title = str.humanize(short_name(fqn))
  local danger = method == "DELETE" or has_any(name, { "delete", "remove", "purge", "prune", "flush", "revoke", "reset", "drop",
    "destroy", "ban", "suspend" })
  return Admin.normalize_meta({ group = group_from(fqn, endpoint), type = kind, title = title, danger = danger,
    confirm = danger and ("Are you sure you want to run " .. title .. "?") or nil })
end

-- ---------------------------------------------------------------------------------------------------------------
-- Admin.register()
-- ---------------------------------------------------------------------------------------------------------------

-- The parameters of a registered function: those it was registered with, or the names in its code
function M.handler_params(handler, given)
  local out = {}
  local function add(p)
    local kind = tostring(p.type or "mixed"):lower()
    out[#out + 1] = {
      name = p.name, type = p.type or "mixed", nullable = p.nullable == true, optional = p.optional == true,
      has_default = p.has_default == true or p.default ~= nil, default = p.default,
      is_request = p.is_request == true or kind == "request",
      is_upload = p.is_upload == true or kind == "uploadedfile" or kind == "file",
    }
  end
  if type(given) == "table" then
    for _, p in ipairs(given) do add(type(p) == "table" and p or { name = tostring(p) }) end
    return out
  end
  for i = 1, debug.getinfo(handler, "u").nparams do
    local name = debug.getlocal(handler, i)
    add({ name = name, is_request = name == "req" or name == "request" })
  end
  return out
end

local function source_of(handler, project)
  local info = debug.getinfo(handler, "S")
  local path = info.source:match("^@(.+)")
  return path and (project:display(fs.realpath(path) or path) .. ":" .. info.linedefined) or "registered"
end

-- ---------------------------------------------------------------------------------------------------------------

local function sorted_keys(map)
  local keys = str.keys(map)
  table.sort(keys)
  return keys
end

local function by_order(a, b)
  if a.order ~= b.order then return a.order < b.order end
  local x, y = (a.title or a.name):lower(), (b.title or b.name):lower()
  if x ~= y then return x < y end
  return (a.id or a.name) < (b.id or b.name)
end

-- The tabs of these items. Two never share an address, and none takes one of the console's own: "R&D" and "R D", or
-- two names without a Latin letter, would come to the same one.
local function groups_of(items)
  local known, by_name, groups = Admin.groups(), {}, json.array({})
  for _, item in ipairs(items) do
    local key = item.group:lower()
    local set, group = known[key], by_name[key]
    local own_order = not json.is_null(item.groupOrder) and item.groupOrder or nil
    if not group then
      local name = set and set.name or item.group
      group = { name = name, slug = str.slugify(name), icon = set and set.icon or "", order = set and set.order or own_order or item.order,
        description = set and set.description or "", count = 0, types = json.object({}) }
      by_name[key] = group
      groups[#groups + 1] = group
    elseif not set and own_order and own_order < group.order then
      group.order = own_order
    end
    group.count = group.count + 1
    group.types[item.type] = (group.types[item.type] or 0) + 1
  end
  table.sort(groups, by_order)
  local taken = { overview = true, rbac = true, docs = true }
  for _, group in ipairs(groups) do
    local base, n = group.slug, 2
    while taken[group.slug] do
      group.slug = base .. "-" .. n
      n = n + 1
    end
    taken[group.slug] = true
  end
  for _, item in ipairs(items) do item.groupSlug = by_name[item.group:lower()].slug end
  return groups
end

-- opts: auto (list what is the administrators' by its path or name, too), all (list every endpoint and server
-- function), may (a function of an ability: whether to list what needs it). Returns { items, groups, handlers }, the
-- handlers by item id: { sym, fn, ability, kind, registered }.
function M.of(project, opts)
  project:refresh()
  project:boot()
  local items, handlers, seen = json.array({}), {}, {}

  local function add(target, sym)
    local ability = M.ability_of(target)
    if opts.may and ability and not opts.may(ability) then return end
    items[#items + 1] = item_of(target)
    handlers[target.id] = { sym = sym, fn = sym.fn, ability = ability, kind = target.kind, registered = target.discovery == "registered" }
  end

  local function inspect(kind, sym, endpoint)
    if not sym or (seen[sym.fqn] and not endpoint) then return end -- (a function can answer at several paths)
    seen[sym.fqn] = true
    local meta = sym.meta or {}
    local admin, discovery = nil, "convention"
    if meta.admin ~= nil then
      admin, discovery = Admin.normalize_meta(meta.admin), "attribute"
      if admin.hidden then return end
    else
      local by_name = opts.auto and is_admins(sym.fqn, meta, endpoint)
      if not by_name and not opts.all then return end
      if not by_name then discovery = "all" end
      admin = infer(sym.fqn, sym.params or {}, endpoint)
    end
    add({
      id = endpoint and ("endpoint:" .. endpoint.method .. ":" .. endpoint.path) or (kind .. ":" .. sym.fqn),
      kind = kind, fqn = sym.fqn, params = sym.params or {}, admin = admin, endpoint = endpoint, meta = meta, discovery = discovery,
      source = (sym.source or "") .. ((sym.line or 0) > 0 and (":" .. sym.line) or ""),
    }, sym)
  end

  for _, ep in ipairs(project:routes().endpoints) do inspect("endpoint", ServerRegistry.get_symbol(ep.fn), ep) end
  local public = ServerRegistry.rpc_functions()
  for _, fqn in ipairs(sorted_keys(public)) do inspect("rpc", public[fqn]) end
  -- (no page calls these: only the console does, when they say so)
  local all = ServerRegistry.symbols()
  for _, fqn in ipairs(sorted_keys(all)) do
    if all[fqn].meta and all[fqn].meta.admin ~= nil then inspect("admin_rpc", all[fqn]) end
  end
  local registered = Admin.registered()
  for _, id in ipairs(sorted_keys(registered)) do
    local entry = registered[id]
    local params = M.handler_params(entry.handler, entry.meta.params)
    add({ id = "registered:" .. id, kind = "admin_rpc", fqn = id, params = params, admin = entry.meta, meta = {},
      source = source_of(entry.handler, project), discovery = "registered" }, { fqn = id, fn = entry.handler, params = params, meta = {} })
  end

  table.sort(items, by_order)
  return { items = items, groups = groups_of(items), handlers = handlers }
end

return M
