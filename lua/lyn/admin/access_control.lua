-- The Admin Console's Access Control: permissions, roles and user groups, and what a user may do because of them.
--
-- Being let into the console is no right to change who may do what: its screens would otherwise be a way for anyone
-- with an admin page to make themselves an administrator. Administrators may change everything. Someone with the
-- permission `admin.rbac` may hand out what they hold themselves, and nothing else.
local Auth = require("lyn.auth.auth")
local Db = require("lyn.db.db")
local JsonBody = require("lyn.http.json_body")
local Permissions = require("lyn.permissions")
local Response = require("lyn.http.response")
local RpcError = require("lyn.runtime.rpc_error")
local SignIn = require("lyn.admin.sign_in")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}
M.ABILITY = "admin.rbac"
M.MAX_KEY = 190

local function invalid(message) RpcError.raise(message, 422) end

local function id_text(id) return type(id) == "number" and json.encode_number(id) or tostring(id) end

-- ---------------------------------------------------------------------------------------------------------------
-- Who may change what
-- ---------------------------------------------------------------------------------------------------------------

-- An administrator; whoever signed in with LYN_ADMIN_* or with the app's own authenticator, or was let in by its guard
-- (with no ability asked for); and the developer on their own computer
local function is_unlimited(panel, req, raw_peer)
  local user = Auth.user()
  if SignIn.is_administrator(user) then return true end
  local _, mark = panel.sign_in:user(req, raw_peer)
  if mark and (mark:sub(1, 4) == "env:" or panel.sign_in:needs_administrator()) then return true end
  if mark and panel.authenticate ~= nil and panel.ability == nil then return true end
  if user then return false end
  if panel.guard ~= nil then return true end
  return panel.allow_loopback_dev and panel.ability == nil and not panel.sign_in:is_required()
end

-- Refuses (403) a key this user doesn't hold: `keys` are what a change gives, changes or takes away
local function require_grantable(ctx, keys)
  if ctx.unlimited then return end
  for _, key in ipairs(keys) do
    -- (not a key at all: "a|b" would be let through by whoever holds one of the two)
    if #key > M.MAX_KEY or not key:find("^[%w*][%w._:*%-]*$") or not Auth.can(key) then
      RpcError.raise("This needs the '" .. str.log_safe(key, 100) .. "' permission, which your account doesn't have.", 403)
    end
  end
end

-- ---------------------------------------------------------------------------------------------------------------
-- What there is
-- ---------------------------------------------------------------------------------------------------------------

local function unique_sorted(list)
  local seen, out = {}, json.array({})
  for _, v in ipairs(list) do
    if not seen[v] then
      seen[v] = true
      out[#out + 1] = v
    end
  end
  table.sort(out)
  return out
end

-- Every role and group as the console shows them, and both by id
local function snapshot()
  local state = { roles = json.array({}), groups = json.array({}), role = {}, group = {} }
  for _, r in ipairs(Permissions.list_roles()) do
    local role = {
      id = r.id, slug = r.slug, name = r.name, description = r.description or "", isSystem = false,
      permissions = json.array(r.permissions), permissionCount = #r.permissions, groupIds = json.array({}), groupCount = 0,
    }
    state.roles[#state.roles + 1] = role
    state.role[id_text(r.id)] = role
  end
  for _, g in ipairs(Permissions.list_groups()) do
    local group = {
      id = g.id, slug = g.slug, name = g.name, description = g.description or "", roleIds = json.array({}),
      roles = json.array({}), memberIds = json.array(g.member_ids), memberCount = #g.member_ids,
    }
    local held = {}
    for _, id in ipairs(g.role_ids) do
      local role = state.role[id_text(id)]
      if role then
        group.roleIds[#group.roleIds + 1] = role.id
        group.roles[#group.roles + 1] = { id = role.id, slug = role.slug, name = role.name, permissionCount = role.permissionCount }
        role.groupIds[#role.groupIds + 1] = g.id
        role.groupCount = #role.groupIds
        for _, key in ipairs(role.permissions) do held[#held + 1] = key end
      end
    end
    group.effectivePermissions = unique_sorted(held)
    state.groups[#state.groups + 1] = group
    state.group[id_text(g.id)] = group
  end
  return state
end

local function users()
  local out = json.array({})
  if not SignIn.has_users_table() then return out end
  local cfg = Auth.config()
  for _, row in ipairs(Db.table(cfg.table, cfg.connection):order_by(cfg.id_column, "asc"):limit(200):get()) do
    local id = id_text(row[cfg.id_column] == nil and "" or row[cfg.id_column])
    local user = SignIn.summary(row)
    out[#out + 1] = { id = id, name = user.name or ("#" .. id), email = user.email or "", role = user.role or "" }
  end
  return out
end

-- How many permissions, roles and groups there are
function M.counts(project)
  local function count(list, ...)
    local ok, rows = pcall(list, ...) -- (the overview goes on while the database can't be read)
    return ok and #rows or 0
  end
  local connected = Permissions.is_connected()
  return {
    permissions = count(Permissions.catalog, project),
    roles = connected and count(Permissions.list_roles) or 0,
    groups = connected and count(Permissions.list_groups) or 0,
  }
end

-- ---------------------------------------------------------------------------------------------------------------
-- Changes
-- ---------------------------------------------------------------------------------------------------------------

local function need_database()
  if not Permissions.is_connected() then
    RpcError.raise('Connect a database first ("database" in lyn.json, or Db.connect()).', 400)
  end
end

-- A text to keep, trimmed. (A database holds no text with a NUL in it.)
local function text_of(body, key)
  local text = str.trim(body:text(key))
  if text:find("%z") then invalid('"' .. key .. '" has a character that can\'t be kept') end
  return text
end

-- What to delete: the field `key` of the body or, without a body, of the query
local function deleted_body(req, key)
  if str.trim(req.body or "") ~= "" then return JsonBody.of(req) end
  local value = req.query[key]
  return setmetatable({ fields = { [key] = type(value) == "string" and value or nil } }, JsonBody)
end

-- The permissions a role gets: whatever names one, once each
local function clean_keys(list)
  local out = {}
  for _, raw in ipairs(list) do
    local key = str.trim(raw)
    if key ~= "" then
      if #key > M.MAX_KEY or key:find("[%c|,]") or not str.utf8_valid(key) then
        invalid("Invalid permission key '" .. str.log_safe(key, 100) .. "'.")
      end
      out[#out + 1] = key
    end
  end
  return unique_sorted(out)
end

local function permissions(ctx)
  local req = ctx.req
  if req.method == "POST" then
    local body = JsonBody.of(req, { required = true })
    local key = text_of(body, "key")
    local details = { label = text_of(body, "label"), category = text_of(body, "category"), description = text_of(body, "description") }
    require_grantable(ctx, { key })
    need_database()
    local saved, why = Permissions.save_custom(key, details)
    if not saved then invalid(why) end
    return { ok = true, permission = saved }
  end
  local key = text_of(deleted_body(req, "key"), "key")
  if key == "" then RpcError.raise("Permission key is required", 400) end
  require_grantable(ctx, { key }) -- (it is taken away from every role that has it)
  need_database()
  return { ok = true, deleted = Permissions.delete_custom(key) }
end

-- The short name to save under: as it was given; the one it has; or one made from its name
local function slug_of(body, list, existing, name, what)
  local given = text_of(body, "slug")
  if given == "" and existing then return existing.slug end
  local slug = Permissions.slug(given ~= "" and given or name)
  for _, other in ipairs(list) do
    if other.slug == slug and other ~= existing then invalid(what .. " slug '" .. slug .. "' is already in use.") end
  end
  return slug
end

local function required_name(body, what)
  local name = text_of(body, "name")
  if name == "" then invalid(what .. " name is required.") end
  return name
end

local function roles(ctx)
  local req = ctx.req
  need_database()
  if req.method == "POST" then
    local body = JsonBody.of(req, { required = true })
    local id, keys = body:row_id(), clean_keys(body:texts("permissions"))
    return Permissions.change(function()
      local state = snapshot()
      local existing = id and state.role[id_text(id)]
      if id and not existing then invalid("Role #" .. id_text(id) .. " not found.") end
      require_grantable(ctx, keys)
      require_grantable(ctx, existing and existing.permissions or {})
      local name = required_name(body, "Role")
      local slug = slug_of(body, state.roles, existing, name, "Role")
      local saved = Permissions.save_role({ id = existing and existing.id, name = name, slug = slug,
        description = text_of(body, "description"), permissions = keys })
      return { ok = true, role = snapshot().role[id_text(saved)] }
    end)
  end
  local id = deleted_body(req, "id"):row_id()
  if id == nil then RpcError.raise("Role id is required", 400) end
  return Permissions.change(function()
    local role = snapshot().role[id_text(id)]
    if not role then return { ok = true, deleted = false } end
    require_grantable(ctx, role.permissions)
    Permissions.delete_role(role.id)
    return { ok = true, deleted = true }
  end)
end

local function groups(ctx)
  local req = ctx.req
  need_database()
  if req.method == "POST" then
    local body = JsonBody.of(req, { required = true })
    local id, wanted, members = body:row_id(), body:row_ids("roleIds"), {}
    for _, member in ipairs(body:texts("memberIds")) do
      member = str.trim(member)
      if member:find("%z") then invalid('"memberIds" must hold ids') end
      if member ~= "" then members[#members + 1] = member end
    end
    return Permissions.change(function()
      local state = snapshot()
      local existing = id and state.group[id_text(id)]
      if id and not existing then invalid("User group #" .. id_text(id) .. " not found.") end
      local role_ids = {}
      for i, role_id in ipairs(wanted) do
        local role = state.role[id_text(role_id)] or invalid("Role #" .. id_text(role_id) .. " not found.")
        require_grantable(ctx, role.permissions)
        role_ids[i] = role.id
      end
      require_grantable(ctx, existing and existing.effectivePermissions or {})
      local name = required_name(body, "User group")
      local slug = slug_of(body, state.groups, existing, name, "User group")
      local saved = Permissions.save_group({ id = existing and existing.id, name = name, slug = slug,
        description = text_of(body, "description"), role_ids = role_ids, member_ids = members })
      return { ok = true, group = snapshot().group[id_text(saved)] }
    end)
  end
  local id = deleted_body(req, "id"):row_id()
  if id == nil then RpcError.raise("User group id is required", 400) end
  return Permissions.change(function()
    local group = snapshot().group[id_text(id)]
    if not group then return { ok = true, deleted = false } end
    require_grantable(ctx, group.effectivePermissions)
    Permissions.delete_group(group.id)
    return { ok = true, deleted = true }
  end)
end

-- ---------------------------------------------------------------------------------------------------------------

local function overview(project)
  local state = Permissions.is_connected() and snapshot() or { roles = json.array({}), groups = json.array({}) }
  local catalog = json.array(Permissions.catalog(project))
  for _, p in ipairs(catalog) do json.array(p.sources) end
  return { ok = true, dbAvailable = Permissions.is_connected(), permissions = catalog, roles = state.roles, groups = state.groups,
    users = users() }
end

-- What a user may do, and which role gives it to them
local function inspect(req)
  local asked = type(req.query.userId) == "string" and str.trim(req.query.userId) or ""
  if asked == "" then RpcError.raise("Specify userId", 400) end
  if asked:find("%z") then RpcError.raise("No user has the id " .. str.log_safe(asked, 100), 404) end
  -- ("007" and numbers past 2^53 stay text)
  local n = asked:match("^%-?[1-9]%d*$") and #asked <= 15 and tonumber(asked) or (asked == "0" and 0)
  local account = Auth.find_account(n or asked)
  local id = account and account.id or n or asked
  local out = { ok = true, groups = json.array({}), roles = json.array({}) }

  if Permissions.is_connected() then
    local state, sources = snapshot(), {}
    local function came_from(role, source)
      if not sources[role] then
        sources[role] = json.array({})
        out.roles[#out.roles + 1] = { id = role.id, slug = role.slug, name = role.name, sources = sources[role], permissions = role.permissions }
      end
      sources[role][#sources[role] + 1] = source
    end
    for _, role_id in ipairs(Permissions.direct_role_ids(id)) do
      local role = state.role[id_text(role_id)]
      if role then came_from(role, "direct assignment") end
    end
    for _, group in ipairs(state.groups) do
      if str.contains_value(group.memberIds, id_text(id)) then
        out.groups[#out.groups + 1] = { id = group.id, slug = group.slug, name = group.name }
        for _, role in ipairs(group.roles) do came_from(state.role[id_text(role.id)], "group: " .. group.name) end
      end
    end
  end
  if not account and (SignIn.has_users_table() or (#out.groups == 0 and #out.roles == 0)) then
    RpcError.raise("No user has the id " .. str.log_safe(asked, 100), 404)
  end

  local user = account or { id = id, [Auth.config().id_column] = id }
  out.permissions = unique_sorted(Permissions.effective_permissions(user))
  local key = type(req.query.check) == "string" and str.trim(req.query.check) or ""
  if key ~= "" then out.check = { key = key, allowed = Permissions.allowed(key, user) } end
  -- Only what the list of users shows: the row can hold more that is nobody's business here
  out.user = SignIn.to_json(SignIn.summary(user))
  return out
end

local ACTIONS = {
  ["rbac"] = { "GET", run = function(ctx) return overview(ctx.project) end },
  ["rbac/permissions"] = { "POST", "DELETE", run = permissions },
  ["rbac/roles"] = { "POST", "DELETE", run = roles },
  ["rbac/groups"] = { "POST", "DELETE", run = groups },
  ["rbac/inspect"] = { "GET", run = function(ctx) return inspect(ctx.req) end },
}

-- The answer to an API call "rbac" or "rbac/...", or nil when there is no such action
function M.answer(panel, action, req, raw_peer)
  local entry = ACTIONS[action]
  panel.project:refresh()
  panel.project:boot()
  local ctx = { req = req, project = panel.project, unlimited = is_unlimited(panel, req, raw_peer) }
  if not ctx.unlimited and not Auth.can(M.ABILITY) then
    RpcError.raise("Access Control is for administrators and accounts with the '" .. M.ABILITY .. "' permission.", 403)
  end
  if not entry then return nil end
  if not str.contains_value(entry, req.method) then
    return Response.json({ ok = false, error = "Method Not Allowed" }, 405, { Allow = table.concat(entry, ", ") })
  end
  return Response.json(entry.run(ctx))
end

return M
