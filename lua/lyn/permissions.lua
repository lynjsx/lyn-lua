-- Granular Role-Based Access Control (RBAC): 7 SQL tables, wildcard/OR matching,
-- project discovery (@permission / permission="..."), Roles, User Groups, and Inspector.
local Db = require("lyn.db.db")
local str = require("lyn.util.str")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

local M = {}

local defined = {}        -- key -> { key, label, group, description }
local resolvers = {}      -- list of fn(user) -> list of keys
local grants = {}         -- key -> fn(user) -> bool
local user_cache = {}     -- tostring(uid) -> effective set
local request_rules = nil -- { grants, resolvers } added while a request is handled: they end with it
local connection = "default"
local tables_ready = {}    -- the connections whose tables were found or made: they are looked for no more
local TABLES = { "lyn_permission_objects", "lyn_roles", "lyn_role_permissions", "lyn_user_groups", "lyn_user_group_members",
  "lyn_group_roles", "lyn_user_roles" }
-- Forget "tables ready" when the connection changes (B4): a fresh database must get its tables again.
Db.on_change(function(name)
  if name then tables_ready[name] = nil else tables_ready = {} end
  user_cache = {}
end)

-- (inside a transaction, the app's own BEGIN too, the tables may still be taken back)
local function remember_tables(conn) tables_ready[conn] = not Db.in_transaction(conn) or nil end

-- Whether there are roles to read. Reading never makes the tables: the first change does.
local function has_roles()
  if not Db.has(connection) then return false end
  Db.look_for_replaced_file(connection)
  if not tables_ready[connection] then
    local row = Db.select_one("SELECT COUNT(*) AS n FROM sqlite_master WHERE type = 'table' AND name IN ('"
      .. table.concat(TABLES, "', '") .. "')", nil, connection)
    if row.n < #TABLES then return false end
    remember_tables(connection)
  end
  return true
end

function M.is_active()
  if request_rules and (#request_rules.resolvers > 0 or next(request_rules.grants) ~= nil) then return true end
  if next(defined) ~= nil or #resolvers > 0 or next(grants) ~= nil then return true end
  -- (a page for a visitor who isn't signed in doesn't open the database for this)
  return (Db.is_connected(connection) or require("lyn.auth.auth").check()) and has_roles()
end

function M.use_connection(conn)
  connection = conn or "default"
end

-- Whether there is a database to keep roles, groups and permissions in
function M.is_connected() return Db.has(connection) end

function M.ensure_tables(conn)
  conn = conn or connection
  if not Db.has(conn) then return false end
  Db.look_for_replaced_file(conn)
  if tables_ready[conn] then return true end
  local stmts = {
    [[CREATE TABLE IF NOT EXISTS lyn_permission_objects (
      key TEXT PRIMARY KEY,
      label TEXT NOT NULL DEFAULT '',
      group_name TEXT NOT NULL DEFAULT 'General',
      description TEXT NOT NULL DEFAULT '',
      source TEXT NOT NULL DEFAULT 'code',
      created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    )]],
    [[CREATE TABLE IF NOT EXISTS lyn_roles (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      slug TEXT NOT NULL UNIQUE,
      name TEXT NOT NULL,
      description TEXT NOT NULL DEFAULT '',
      created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    )]],
    [[CREATE TABLE IF NOT EXISTS lyn_role_permissions (
      role_id INTEGER NOT NULL,
      permission_key TEXT NOT NULL,
      PRIMARY KEY (role_id, permission_key)
    )]],
    [[CREATE TABLE IF NOT EXISTS lyn_user_groups (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      slug TEXT NOT NULL UNIQUE,
      name TEXT NOT NULL,
      description TEXT NOT NULL DEFAULT '',
      created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    )]],
    [[CREATE TABLE IF NOT EXISTS lyn_user_group_members (
      group_id INTEGER NOT NULL,
      user_id TEXT NOT NULL,
      PRIMARY KEY (group_id, user_id)
    )]],
    [[CREATE TABLE IF NOT EXISTS lyn_group_roles (
      group_id INTEGER NOT NULL,
      role_id INTEGER NOT NULL,
      PRIMARY KEY (group_id, role_id)
    )]],
    [[CREATE TABLE IF NOT EXISTS lyn_user_roles (
      user_id TEXT NOT NULL,
      role_id INTEGER NOT NULL,
      PRIMARY KEY (user_id, role_id)
    )]],
  }
  for _, sql in ipairs(stmts) do
    Db.execute(sql, nil, conn)
  end
  remember_tables(conn)
  return true
end

-- All of a change or nothing of it
local function in_transaction(fn) return Db.transaction(fn, connection) end

-- Runs a change to roles, groups or permissions, with what is looked up for it: nothing is changed in between, all of it
-- happens or nothing, and nobody keeps what they could do before.
function M.change(fn)
  local ok, res = pcall(in_transaction, function()
    M.ensure_tables(connection)
    return fn()
  end)
  M.clear_cache()
  if not ok then error(res, 0) end
  return res
end

function M.define(key, opts)
  opts = opts or {}
  local group = opts.group or (key:match("^([^%.:]+)") and str.humanize(key:match("^([^%.:]+)")) or "General")
  local rec = {
    key = key,
    label = opts.label or str.humanize(key:gsub("[%.:]", " ")),
    group = group,
    description = opts.description or "",
    source = opts.source or "code",
  }
  defined[key] = rec
  if Db.has(connection) and M.ensure_tables(connection) then
    Db.execute(
      "INSERT OR REPLACE INTO lyn_permission_objects (key, label, group_name, description, source) VALUES (?, ?, ?, ?, ?)",
      { rec.key, rec.label, rec.group, rec.description, rec.source },
      connection
    )
  end
  return rec
end

-- Rules added at startup (app/boot.lua) hold for the process. One added by code that handles a request holds for that
-- request only: it must not reach the next visitor.
function M.resolve_using(fn)
  local list = request_rules and request_rules.resolvers or resolvers
  list[#list + 1] = fn
  user_cache = {}
end

function M.grant(key, fn)
  local rules = request_rules and request_rules.grants or grants
  rules[key] = fn
end

-- Runs fn as the handling of one request.
function M.for_request(fn, ...)
  local outer = request_rules
  request_rules = { grants = {}, resolvers = {} }
  local res = { pcall(fn, ...) }
  request_rules = outer
  user_cache = {}
  if not res[1] then error(res[2], 0) end
  return unpack(res, 2, 5)
end

-- Runs fn as part of startup, also when the first request triggers it (app/boot.lua, loading .lynl files).
function M.for_startup(fn, ...)
  local outer = request_rules
  request_rules = nil
  local res = { pcall(fn, ...) }
  request_rules = outer
  if not res[1] then error(res[2], 0) end
  return unpack(res, 2, 5)
end

function M.matches(granted_key, required_key)
  if granted_key == "*" or granted_key == required_key then return true end
  if granted_key:sub(-2) == ".*" then
    local prefix = granted_key:sub(1, -2)
    return required_key:sub(1, #prefix) == prefix
  end
  if granted_key:sub(-2) == ":*" then
    local prefix = granted_key:sub(1, -2)
    return required_key:sub(1, #prefix) == prefix
  end
  return false
end


-- An id as the tables keep it (tostring() makes "1e+15" of a large one)
local function id_text(id) return type(id) == "number" and json.encode_number(id) or tostring(id) end

function M.effective_permissions(user)
  if user == nil then
    local Auth = require("lyn.auth.auth")
    user = Auth.user()
  end
  if user == nil then return {} end

  local uid = require("lyn.auth.auth").id_of(user)
  local cache_key = uid ~= nil and id_text(uid) or nil
  if cache_key and user_cache[cache_key] then
    return user_cache[cache_key]
  end

  local set = {}
  local list = {}
  local function add(k)
    if type(k) == "string" and k ~= "" and not set[k] then
      set[k] = true
      list[#list + 1] = k
    end
  end

  -- 1. Custom resolvers
  for _, from in ipairs({ resolvers, request_rules and request_rules.resolvers or {} }) do
    for _, fn in ipairs(from) do
      local res = fn(user)
      if type(res) == "table" then
        for _, k in ipairs(res) do add(k) end
      end
    end
  end

  -- 2. SQL RBAC (direct user roles + group roles). Rows left over from a role or group that is gone give nothing.
  if uid ~= nil and has_roles() then
    local uid_s = id_text(uid)
    local direct = Db.select([[
      SELECT DISTINCT rp.permission_key
      FROM lyn_user_roles ur
      JOIN lyn_roles r ON r.id = ur.role_id
      JOIN lyn_role_permissions rp ON rp.role_id = r.id
      WHERE ur.user_id = ?
    ]], { uid_s }, connection)
    for _, r in ipairs(direct) do add(r.permission_key) end

    local via_groups = Db.select([[
      SELECT DISTINCT rp.permission_key
      FROM lyn_user_group_members gm
      JOIN lyn_user_groups g ON g.id = gm.group_id
      JOIN lyn_group_roles gr ON gr.group_id = g.id
      JOIN lyn_roles r ON r.id = gr.role_id
      JOIN lyn_role_permissions rp ON rp.role_id = r.id
      WHERE gm.user_id = ?
    ]], { uid_s }, connection)
    for _, r in ipairs(via_groups) do add(r.permission_key) end
  end

  table.sort(list)
  if cache_key then user_cache[cache_key] = list end
  return list
end

local function check_single(key, user, eff)
  local rule = request_rules and request_rules.grants[key] or grants[key]
  if rule and rule(user) == true then return true end
  for _, g in ipairs(eff) do
    if M.matches(g, key) then return true end
  end
  return false
end

function M.allowed(expr, user)
  if type(expr) ~= "string" or str.trim(expr) == "" then return false end
  if user == nil then
    local Auth = require("lyn.auth.auth")
    user = Auth.user()
  end
  if user == nil then return false end
  local eff = M.effective_permissions(user)
  -- Support OR expressions: "a|b|c"
  for part in expr:gmatch("[^|]+") do
    local k = str.trim(part)
    if k ~= "" and check_single(k, user, eff) then
      return true
    end
  end
  return false
end

function M.allowed_all(keys, user)
  for _, k in ipairs(keys or {}) do
    if not M.allowed(k, user) then return false end
  end
  return true
end

function M.list_objects()
  local merged = {}
  for k, v in pairs(defined) do
    merged[k] = {
      key = v.key,
      label = v.label,
      group = v.group,
      description = v.description,
      source = v.source,
    }
  end
  if has_roles() then
    local rows = Db.select("SELECT key, label, group_name, description, source FROM lyn_permission_objects ORDER BY group_name, key", nil, connection)
    for _, r in ipairs(rows) do
      if not merged[r.key] then
        merged[r.key] = {
          key = r.key,
          label = r.label,
          group = r.group_name,
          description = r.description,
          source = r.source,
        }
      end
    end
  end
  local out = {}
  for _, v in pairs(merged) do out[#out + 1] = v end
  table.sort(out, function(a, b)
    if a.group ~= b.group then return a.group < b.group end
    return a.key < b.key
  end)
  return out
end

function M.delete_object(key)
  defined[key] = nil
  if Db.has(connection) and M.ensure_tables(connection) then
    Db.execute("DELETE FROM lyn_role_permissions WHERE permission_key = ?", { key }, connection)
    Db.execute("DELETE FROM lyn_permission_objects WHERE key = ?", { key }, connection)
  end
  M.clear_cache()
end

-- ---------------------------------------------------------------------------------------------------------------
-- What the code of an app checks
-- ---------------------------------------------------------------------------------------------------------------

local function category_of(key)
  if key == "*" then return "System" end
  local first = key:match("^([^.:]+)[.:]")
  return first and str.humanize(first) or "General"
end

local function label_of(key)
  if key == "*" then return "Full Access (All Permissions)" end
  local parts = {}
  for part in key:gmatch("[^.:]+") do parts[#parts + 1] = str.humanize(part) end
  return table.concat(parts, " — ")
end

local function line_of(code, at)
  local _, newlines = code:sub(1, at - 1):gsub("\n", "")
  return newlines + 1
end

-- The functions of a file with the byte each starts at, to say which one a place is in
local function functions_in(code)
  local out = {}
  for at, name in ("\n" .. code):gmatch("()\n[%l%s]-function%s+([%a_][%w_.:]*)%s*%(") do
    out[#out + 1] = { at = at, name = name:match("[%w_]+$") }
  end
  return out
end

-- The function this byte is in: its name and where it begins
local function enclosing(functions, at)
  local name, from = "", 1
  for _, f in ipairs(functions) do
    if f.at > at then break end
    name, from = f.name, f.at
  end
  return name, from
end

-- Whether the code at this byte stands in markup: the last `return` before it in its function begins with a tag
local function in_markup(code, from, at)
  local before = code:sub(from, at - 1)
  local markup, last
  for after in before:gmatch("return()%s*%(?%s*<") do markup = after end
  for after in before:gmatch("%f[%w_]return()%f[^%w_]") do last = after end
  return markup ~= nil and markup == last
end

-- Every permission found in one file, as add(key, source, details)
local function scan(code, file, add)
  local functions = functions_in(code)
  local function source(kind, tag, at, component)
    return { kind = kind, tag = tag, component = component or (enclosing(functions, at)), file = file, line = line_of(code, at) }
  end
  for at, tag, attributes in code:gmatch("()<([%a][%w_.:-]*)(%f[%s][^<>]*)") do
    for key in attributes:gmatch("%spermission%s*=%s*[\"']([^\"']+)[\"']") do
      add(key, source(tag:find("^%u") and "jsx_component" or "jsx_tag", "<" .. tag .. " permission>", at))
    end
  end
  for _, name in ipairs({ "is_allowed", "isAllowed", "Permissions.allowed" }) do
    for at, key in code:gmatch("%f[%w_]()" .. str.lua_pattern(name) .. "%s*%(%s*[\"']([^\"']+)[\"']") do
      add(key, source(in_markup(code, select(2, enclosing(functions, at)), at) and "jsx_flow" or "component_body", name .. "()", at))
    end
  end
  for at, args, below in code:gmatch("()%-%-%s*@permission%s*(%b())([^\n]*\n[^\n]*)") do
    local owner = code:sub(at):match("^.-\n[%l%s]-function%s+([%a_][%w_]*)") or ""
    local details = {}
    for _, field in ipairs({ "label", "group", "description" }) do
      details[field] = args:match("%f[%w_]" .. field .. "%s*=%s*\"([^\"]*)\"") or args:match("%f[%w_]" .. field .. "%s*=%s*'([^']*)'")
    end
    local key = args:match("^%(%s*[\"']([^\"']+)[\"']") or args:match("%f[%w_]key%s*=%s*[\"']([^\"']+)[\"']")
    if key and below then
      add(key, source(owner:find("^%u") and "component_attr" or "function_attr", "-- @permission", at, owner), details)
    end
  end
end

-- Lua files of the app's own, besides its .lynl files
local function lua_files(project)
  local out = {}
  if project.bootstrap_file then out[#out + 1] = project.bootstrap_file end
  local app = fs.join(project.root, "app")
  for _, path in ipairs(fs.is_dir(app) and fs.walk(app, function(p) return p:sub(-4) == ".lua" end) or {}) do
    if path ~= project.bootstrap_file then out[#out + 1] = path end
  end
  return out
end

-- The permissions an app has: what its code asks for (and where), what Permissions.define() names, and what
-- administrators added. { key, label, category, description, isCustom, sources = { { kind, tag, component, file, line } } }
function M.catalog(project)
  local by_key, list = {}, {}
  local function add(raw, source, details, custom)
    details = details or {}
    for part in raw:gmatch("[^|,]+") do
      local key = str.trim(part)
      if key ~= "" then
        local entry = by_key[key]
        if not entry then
          entry = { key = key, isCustom = false, sources = {} }
          by_key[key] = entry
          list[#list + 1] = entry
        end
        for to, from in pairs({ label = "label", category = "group", description = "description" }) do
          if (entry[to] or "") == "" and (details[from] or "") ~= "" then entry[to] = details[from] end
        end
        entry.isCustom = entry.isCustom or custom == true
        entry.sources[#entry.sources + 1] = source
      end
    end
  end

  if project then
    for _, files in ipairs({ project:files(), lua_files(project) }) do
      for _, path in ipairs(files) do
        scan((fs.read_file(path) or ""):gsub("\r\n", "\n"), project:display(path), add)
      end
    end
  end
  local names = str.keys(defined)
  table.sort(names)
  for _, key in ipairs(names) do
    -- (what list_objects() and older versions put here without anybody naming it isn't the app's)
    if defined[key].source == "code" then add(key, { kind = "defined", tag = "Permissions.define()" }, defined[key]) end
  end
  if Db.has(connection) and require("lyn.db.schema").has_table("lyn_permission_objects", connection) then
    for _, row in ipairs(Db.select("SELECT * FROM lyn_permission_objects WHERE source = 'custom' ORDER BY key", nil, connection)) do
      add(row.key, { kind = "custom", tag = "Admin Custom" },
        { label = row.label, group = row.group_name, description = row.description }, true)
    end
  end
  for _, entry in ipairs(list) do
    entry.label = entry.label or label_of(entry.key)
    entry.category = entry.category or category_of(entry.key)
    entry.description = entry.description or ""
  end
  table.sort(list, function(a, b)
    local x, y = a.category:lower(), b.category:lower()
    if x ~= y then return x < y end
    return a.key < b.key
  end)
  return list
end

-- A permission an administrator adds in the Admin Console, to put in roles. nil and the reason when the key isn't one.
function M.save_custom(key, details)
  M.ensure_tables(connection)
  local clean = str.trim(key):lower()
  if #clean > 189 or not clean:find("^[a-z0-9][a-z0-9._:*-]*$") then
    return nil, "Invalid permission key '" .. str.log_safe(key, 100) .. "'. Use lowercase letters, numbers, dots, colons, "
      .. "underscores, or hyphens (e.g. 'tasks.delete')."
  end
  local function given(v, default) return str.trim(v) ~= "" and str.trim(v) or default end
  local label, category = given(details.label, label_of(clean)), given(details.category, category_of(clean))
  local description = str.trim(details.description)
  Db.execute("INSERT OR REPLACE INTO lyn_permission_objects (key, label, group_name, description, source) VALUES (?, ?, ?, ?, 'custom')",
    { clean, label, category, description }, connection)
  return { key = clean, label = label, category = category, description = description, isCustom = true }
end

-- Takes such a permission away, also from the roles that have it. Whether there was one.
function M.delete_custom(key)
  M.ensure_tables(connection)
  key = str.trim(key)
  local gone = in_transaction(function()
    Db.execute("DELETE FROM lyn_role_permissions WHERE permission_key = ?", { key }, connection)
    return Db.execute("DELETE FROM lyn_permission_objects WHERE key = ? AND source = 'custom'", { key }, connection)
  end)
  M.clear_cache()
  return (tonumber(gone) or 0) > 0
end

-- The keys an app's code and administrators name, each once: { key, label, group, description, source }
function M.discover_in_project(project)
  for _, entry in ipairs(M.catalog(project)) do
    if not defined[entry.key] then
      defined[entry.key] = { key = entry.key, label = entry.label, group = entry.category, description = entry.description,
        source = entry.isCustom and "custom" or "discovered" }
    end
  end
  return M.list_objects()
end

-- Roles CRUD
function M.list_roles()
  if not has_roles() then return {} end
  local roles = Db.select("SELECT id, slug, name, description, created_at FROM lyn_roles ORDER BY name, id", nil, connection)
  for _, r in ipairs(roles) do
    local perms = Db.select("SELECT permission_key FROM lyn_role_permissions WHERE role_id = ? ORDER BY permission_key", { r.id }, connection)
    r.permissions = {}
    for _, p in ipairs(perms) do r.permissions[#r.permissions + 1] = p.permission_key end
    local users = Db.select("SELECT user_id FROM lyn_user_roles WHERE role_id = ? ORDER BY user_id", { r.id }, connection)
    r.users = {}
    for _, u in ipairs(users) do r.users[#r.users + 1] = u.user_id end
  end
  return roles
end

-- The short name of a role or group: as it was given, or made from its name ("Sprint Lead" is sprint_lead)
function M.slug(text)
  local slug = str.trim(text):lower():gsub("[^%w_-]+", "_"):gsub("^[_-]+", ""):gsub("[_-]+$", "")
  return slug ~= "" and slug or "custom"
end

-- The slug to save under. Without one of its own: the one an older version made of the name, when that is there.
local function slug_for(opts, table_name, default)
  if type(opts.slug) == "string" and str.trim(opts.slug) ~= "" then return M.slug(opts.slug) end
  local name = opts.name or default
  if opts.id then
    local row = Db.select_one("SELECT slug FROM " .. table_name .. " WHERE id = ?", { opts.id }, connection)
    if row then return row.slug end
  end
  local older = str.slugify(name)
  if Db.select_one("SELECT id FROM " .. table_name .. " WHERE slug = ?", { older }, connection) then return older end
  return M.slug(name)
end

-- The id of a role or group that is there, found by its id (or a slug); an error for any other
local function existing_id(table_name, what, id)
  if type(id) == "number" or tostring(id):match("^%d+$") then
    local row = Db.select_one("SELECT id FROM " .. table_name .. " WHERE id = ?", { id }, connection)
    if not row then error(what .. " #" .. id_text(id) .. " not found", 0) end
    return row.id
  end
  local row = Db.select_one("SELECT id FROM " .. table_name .. " WHERE slug = ?", { tostring(id) }, connection)
  if not row then error("Unknown " .. what:lower() .. " slug: " .. tostring(id), 0) end
  return row.id
end

function M.save_role(opts)
  M.ensure_tables(connection)
  local id = in_transaction(function()
    local slug = slug_for(opts, "lyn_roles", "role")
    local name = opts.name or slug
    local desc = opts.description or ""
    local role_id = opts.id
    if role_id then
      role_id = existing_id("lyn_roles", "Role", role_id)
      Db.execute("UPDATE lyn_roles SET slug = ?, name = ?, description = ? WHERE id = ?", { slug, name, desc, role_id }, connection)
    else
      local existing = Db.select_one("SELECT id FROM lyn_roles WHERE slug = ?", { slug }, connection)
      if existing then
        role_id = existing.id
        Db.execute("UPDATE lyn_roles SET name = ?, description = ? WHERE id = ?", { name, desc, role_id }, connection)
      else
        Db.execute("INSERT INTO lyn_roles (slug, name, description) VALUES (?, ?, ?)", { slug, name, desc }, connection)
        role_id = Db.last_insert_id(connection)
      end
    end
    if type(opts.permissions) == "table" then
      Db.execute("DELETE FROM lyn_role_permissions WHERE role_id = ?", { role_id }, connection)
      for _, k in ipairs(opts.permissions) do
        if type(k) == "string" and k ~= "" then
          Db.execute("INSERT OR IGNORE INTO lyn_role_permissions (role_id, permission_key) VALUES (?, ?)", { role_id, k }, connection)
        end
      end
    end
    return role_id
  end)
  M.clear_cache()
  return id
end

function M.delete_role(role_id)
  M.ensure_tables(connection)
  in_transaction(function()
    Db.execute("DELETE FROM lyn_role_permissions WHERE role_id = ?", { role_id }, connection)
    Db.execute("DELETE FROM lyn_group_roles WHERE role_id = ?", { role_id }, connection)
    Db.execute("DELETE FROM lyn_user_roles WHERE role_id = ?", { role_id }, connection)
    Db.execute("DELETE FROM lyn_roles WHERE id = ?", { role_id }, connection)
  end)
  M.clear_cache()
end

function M.assign_role_to_user(user_id, role_id_or_slug)
  M.ensure_tables(connection)
  in_transaction(function()
    local rid = existing_id("lyn_roles", "Role", role_id_or_slug)
    Db.execute("INSERT OR IGNORE INTO lyn_user_roles (user_id, role_id) VALUES (?, ?)", { id_text(user_id), rid }, connection)
  end)
  M.clear_cache()
end

function M.revoke_role_from_user(user_id, role_id)
  M.ensure_tables(connection)
  Db.execute("DELETE FROM lyn_user_roles WHERE user_id = ? AND role_id = ?", { id_text(user_id), role_id }, connection)
  M.clear_cache()
end

-- The ids of the roles a user has been given themselves, not by way of a group
function M.direct_role_ids(user_id)
  if not has_roles() then return {} end
  local out = {}
  for _, row in ipairs(Db.select("SELECT role_id FROM lyn_user_roles WHERE user_id = ? AND role_id IN (SELECT id FROM lyn_roles) ORDER BY role_id", { id_text(user_id) }, connection)) do
    out[#out + 1] = row.role_id
  end
  return out
end

-- User Groups CRUD
function M.list_groups()
  if not has_roles() then return {} end
  local groups = Db.select("SELECT id, slug, name, description, created_at FROM lyn_user_groups ORDER BY name, id", nil, connection)
  for _, g in ipairs(groups) do
    local roles = Db.select("SELECT role_id FROM lyn_group_roles WHERE group_id = ? AND role_id IN (SELECT id FROM lyn_roles) ORDER BY role_id", { g.id }, connection)
    g.role_ids = {}
    for _, r in ipairs(roles) do g.role_ids[#g.role_ids + 1] = r.role_id end
    local members = Db.select("SELECT user_id FROM lyn_user_group_members WHERE group_id = ? ORDER BY user_id", { g.id }, connection)
    g.member_ids = {}
    for _, m in ipairs(members) do g.member_ids[#g.member_ids + 1] = m.user_id end
  end
  return groups
end

function M.save_group(opts)
  M.ensure_tables(connection)
  local id = in_transaction(function()
    local slug = slug_for(opts, "lyn_user_groups", "group")
    local name = opts.name or slug
    local desc = opts.description or ""
    local gid = opts.id
    if gid then
      gid = existing_id("lyn_user_groups", "User group", gid)
      Db.execute("UPDATE lyn_user_groups SET slug = ?, name = ?, description = ? WHERE id = ?", { slug, name, desc, gid }, connection)
    else
      local existing = Db.select_one("SELECT id FROM lyn_user_groups WHERE slug = ?", { slug }, connection)
      if existing then
        gid = existing.id
        Db.execute("UPDATE lyn_user_groups SET name = ?, description = ? WHERE id = ?", { name, desc, gid }, connection)
      else
        Db.execute("INSERT INTO lyn_user_groups (slug, name, description) VALUES (?, ?, ?)", { slug, name, desc }, connection)
        gid = Db.last_insert_id(connection)
      end
    end
    if type(opts.role_ids) == "table" then
      Db.execute("DELETE FROM lyn_group_roles WHERE group_id = ?", { gid }, connection)
      for _, rid in ipairs(opts.role_ids) do
        rid = existing_id("lyn_roles", "Role", rid)
        Db.execute("INSERT OR IGNORE INTO lyn_group_roles (group_id, role_id) VALUES (?, ?)", { gid, rid }, connection)
      end
    end
    if type(opts.member_ids) == "table" then
      Db.execute("DELETE FROM lyn_user_group_members WHERE group_id = ?", { gid }, connection)
      for _, uid in ipairs(opts.member_ids) do
        Db.execute("INSERT OR IGNORE INTO lyn_user_group_members (group_id, user_id) VALUES (?, ?)", { gid, id_text(uid) }, connection)
      end
    end
    return gid
  end)
  M.clear_cache()
  return id
end

function M.delete_group(group_id)
  M.ensure_tables(connection)
  in_transaction(function()
    Db.execute("DELETE FROM lyn_group_roles WHERE group_id = ?", { group_id }, connection)
    Db.execute("DELETE FROM lyn_user_group_members WHERE group_id = ?", { group_id }, connection)
    Db.execute("DELETE FROM lyn_user_groups WHERE id = ?", { group_id }, connection)
  end)
  M.clear_cache()
end

function M.add_user_to_group(user_id, group_id_or_slug)
  M.ensure_tables(connection)
  in_transaction(function()
    local gid = existing_id("lyn_user_groups", "User group", group_id_or_slug)
    Db.execute("INSERT OR IGNORE INTO lyn_user_group_members (group_id, user_id) VALUES (?, ?)", { gid, id_text(user_id) }, connection)
  end)
  M.clear_cache()
end

function M.remove_user_from_group(user_id, group_id)
  M.ensure_tables(connection)
  Db.execute("DELETE FROM lyn_user_group_members WHERE group_id = ? AND user_id = ?", { group_id, id_text(user_id) }, connection)
  M.clear_cache()
end

function M.inspect_user(user_or_id)
  local Auth = require("lyn.auth.auth")
  local uid = Auth.id_of(user_or_id)
  local uid_s = uid ~= nil and id_text(uid) or ""
  local direct_roles = {}
  local groups = {}
  if has_roles() then
    direct_roles = Db.select([[
      SELECT r.id, r.slug, r.name FROM lyn_user_roles ur
      JOIN lyn_roles r ON r.id = ur.role_id WHERE ur.user_id = ? ORDER BY r.name
    ]], { uid_s }, connection)
    groups = Db.select([[
      SELECT g.id, g.slug, g.name FROM lyn_user_group_members gm
      JOIN lyn_user_groups g ON g.id = gm.group_id WHERE gm.user_id = ? ORDER BY g.name
    ]], { uid_s }, connection)
  end
  local eff = M.effective_permissions(type(user_or_id) == "table" and user_or_id or { [Auth.config().id_column] = uid })
  return {
    user_id = uid,
    direct_roles = direct_roles,
    groups = groups,
    effective_permissions = eff,
  }
end

function M.clear_cache()
  user_cache = {}
end

function M.reset()
  defined = {}
  resolvers = {}
  grants = {}
  user_cache = {}
  request_rules = nil
  tables_ready = {}
  connection = "default"
end

return M
