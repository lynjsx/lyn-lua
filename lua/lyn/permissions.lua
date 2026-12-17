-- Granular Role-Based Access Control (RBAC): 7 SQL tables, wildcard/OR matching,
-- project discovery (@permission / permission="..."), Roles, User Groups, and Inspector.
local Db = require("lyn.db.db")
local str = require("lyn.util.str")
local fs = require("lyn.util.fs")

local M = {}

local defined = {}        -- key -> { key, label, group, description }
local resolvers = {}      -- list of fn(user) -> list of keys
local grants = {}         -- key -> fn(user) -> bool
local user_cache = {}     -- tostring(uid) -> effective set
local request_rules = nil -- { grants, resolvers } added while a request is handled: they end with it
local connection = "default"
local tables_ready = {}
-- Forget "tables ready" when the connection changes (B4): a fresh database must get its tables again.
Db.on_change(function(name)
  if name then tables_ready[name] = nil else tables_ready = {} end
  user_cache = {}
end)

function M.is_active()
  if request_rules and (#request_rules.resolvers > 0 or next(request_rules.grants) ~= nil) then return true end
  if next(defined) ~= nil or #resolvers > 0 or next(grants) ~= nil then return true end
  return tables_ready[connection] == true
end

function M.use_connection(conn)
  connection = conn or "default"
end

function M.ensure_tables(conn)
  conn = conn or connection
  if not Db.has(conn) then return false end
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
  tables_ready[conn] = true
  return true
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

-- Rules added at startup (bootstrap.lua) hold for the process. One added by code that handles a request holds for that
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

-- Runs fn as part of startup, also when the first request triggers it (bootstrap.lua, loading .lynl files).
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

local function user_id_of(user)
  if user == nil then return nil end
  if type(user) == "table" then return user.id end
  return user
end

function M.effective_permissions(user)
  if user == nil then
    local Auth = require("lyn.auth.auth")
    user = Auth.user()
  end
  if user == nil then return {} end

  local uid = user_id_of(user)
  local cache_key = uid ~= nil and tostring(uid) or nil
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

  -- 2. SQL RBAC (direct user roles + group roles)
  if uid ~= nil and Db.has(connection) and M.ensure_tables(connection) then
    local uid_s = tostring(uid)
    local direct = Db.select([[
      SELECT DISTINCT rp.permission_key
      FROM lyn_user_roles ur
      JOIN lyn_role_permissions rp ON rp.role_id = ur.role_id
      WHERE ur.user_id = ?
    ]], { uid_s }, connection)
    for _, r in ipairs(direct) do add(r.permission_key) end

    local via_groups = Db.select([[
      SELECT DISTINCT rp.permission_key
      FROM lyn_user_group_members gm
      JOIN lyn_group_roles gr ON gr.group_id = gm.group_id
      JOIN lyn_role_permissions rp ON rp.role_id = gr.role_id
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
  if Db.has(connection) and M.ensure_tables(connection) then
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

-- Discover permission keys from compiled metadata & .lynl source files
function M.discover_in_project(project)
  local found = {}
  local function record(key, src)
    if not key or key == "" then return end
    for part in key:gmatch("[^|]+") do
      local k = str.trim(part)
      if k ~= "" and not found[k] then
        found[k] = true
        if not defined[k] then
          M.define(k, { source = src or "discovered" })
        end
      end
    end
  end

  if project and project.root then
    local files = fs.walk(project.root, function(p)
      return p:sub(-5) == ".lynl" or p:sub(-4) == ".lua"
    end)
    for _, file in ipairs(files) do
      if not file:find("/.lyn/", 1, true) and not file:find("/node_modules/", 1, true) then
        local src = fs.read_file(file) or ""
        for k in src:gmatch("@permission%s*%(?%s*['\"]([^'\"]+)['\"]") do record(k, "attribute") end
        for k in src:gmatch("permission%s*=%s*['\"]([^'\"]+)['\"]") do record(k, "jsx") end
        for k in src:gmatch("is_allowed%s*%(%s*['\"]([^'\"]+)['\"]") do record(k, "code") end
        for k in src:gmatch("isAllowed%s*%(%s*['\"]([^'\"]+)['\"]") do record(k, "code") end
      end
    end
  end
  return M.list_objects()
end

-- Roles CRUD
function M.list_roles()
  if not (Db.has(connection) and M.ensure_tables(connection)) then return {} end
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

function M.save_role(opts)
  M.ensure_tables(connection)
  local slug = opts.slug and str.slugify(opts.slug) or str.slugify(opts.name or "role")
  local name = opts.name or slug
  local desc = opts.description or ""
  local role_id = opts.id
  if role_id then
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
  M.clear_cache()
  return role_id
end

function M.delete_role(role_id)
  M.ensure_tables(connection)
  Db.execute("DELETE FROM lyn_role_permissions WHERE role_id = ?", { role_id }, connection)
  Db.execute("DELETE FROM lyn_group_roles WHERE role_id = ?", { role_id }, connection)
  Db.execute("DELETE FROM lyn_user_roles WHERE role_id = ?", { role_id }, connection)
  Db.execute("DELETE FROM lyn_roles WHERE id = ?", { role_id }, connection)
  M.clear_cache()
end

function M.assign_role_to_user(user_id, role_id_or_slug)
  M.ensure_tables(connection)
  local rid = role_id_or_slug
  if type(rid) == "string" and not rid:match("^%d+$") then
    local r = Db.select_one("SELECT id FROM lyn_roles WHERE slug = ?", { rid }, connection)
    if not r then error("Unknown role slug: " .. rid) end
    rid = r.id
  end
  Db.execute("INSERT OR IGNORE INTO lyn_user_roles (user_id, role_id) VALUES (?, ?)", { tostring(user_id), rid }, connection)
  M.clear_cache()
end

function M.revoke_role_from_user(user_id, role_id)
  M.ensure_tables(connection)
  Db.execute("DELETE FROM lyn_user_roles WHERE user_id = ? AND role_id = ?", { tostring(user_id), role_id }, connection)
  M.clear_cache()
end

-- User Groups CRUD
function M.list_groups()
  if not (Db.has(connection) and M.ensure_tables(connection)) then return {} end
  local groups = Db.select("SELECT id, slug, name, description, created_at FROM lyn_user_groups ORDER BY name, id", nil, connection)
  for _, g in ipairs(groups) do
    local roles = Db.select("SELECT role_id FROM lyn_group_roles WHERE group_id = ? ORDER BY role_id", { g.id }, connection)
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
  local slug = opts.slug and str.slugify(opts.slug) or str.slugify(opts.name or "group")
  local name = opts.name or slug
  local desc = opts.description or ""
  local gid = opts.id
  if gid then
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
      Db.execute("INSERT OR IGNORE INTO lyn_group_roles (group_id, role_id) VALUES (?, ?)", { gid, rid }, connection)
    end
  end
  if type(opts.member_ids) == "table" then
    Db.execute("DELETE FROM lyn_user_group_members WHERE group_id = ?", { gid }, connection)
    for _, uid in ipairs(opts.member_ids) do
      Db.execute("INSERT OR IGNORE INTO lyn_user_group_members (group_id, user_id) VALUES (?, ?)", { gid, tostring(uid) }, connection)
    end
  end
  M.clear_cache()
  return gid
end

function M.delete_group(group_id)
  M.ensure_tables(connection)
  Db.execute("DELETE FROM lyn_group_roles WHERE group_id = ?", { group_id }, connection)
  Db.execute("DELETE FROM lyn_user_group_members WHERE group_id = ?", { group_id }, connection)
  Db.execute("DELETE FROM lyn_user_groups WHERE id = ?", { group_id }, connection)
  M.clear_cache()
end

function M.add_user_to_group(user_id, group_id_or_slug)
  M.ensure_tables(connection)
  local gid = group_id_or_slug
  if type(gid) == "string" and not gid:match("^%d+$") then
    local g = Db.select_one("SELECT id FROM lyn_user_groups WHERE slug = ?", { gid }, connection)
    if not g then error("Unknown group slug: " .. gid) end
    gid = g.id
  end
  Db.execute("INSERT OR IGNORE INTO lyn_user_group_members (group_id, user_id) VALUES (?, ?)", { gid, tostring(user_id) }, connection)
  M.clear_cache()
end

function M.remove_user_from_group(user_id, group_id)
  M.ensure_tables(connection)
  Db.execute("DELETE FROM lyn_user_group_members WHERE group_id = ? AND user_id = ?", { group_id, tostring(user_id) }, connection)
  M.clear_cache()
end

function M.inspect_user(user_or_id)
  local uid = user_id_of(user_or_id)
  local uid_s = tostring(uid or "")
  local direct_roles = {}
  local groups = {}
  if Db.has(connection) and M.ensure_tables(connection) then
    direct_roles = Db.select([[
      SELECT r.id, r.slug, r.name FROM lyn_user_roles ur
      JOIN lyn_roles r ON r.id = ur.role_id WHERE ur.user_id = ? ORDER BY r.name
    ]], { uid_s }, connection)
    groups = Db.select([[
      SELECT g.id, g.slug, g.name FROM lyn_user_group_members gm
      JOIN lyn_user_groups g ON g.id = gm.group_id WHERE gm.user_id = ? ORDER BY g.name
    ]], { uid_s }, connection)
  end
  local eff = M.effective_permissions(type(user_or_id) == "table" and user_or_id or { id = uid })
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
