-- Application Admin Console (/_lyn/admin): complete port of Lyn\Admin\AdminPanel.
-- Works in both dev & production with fail-closed auth, built-in login + localhost Quick Sign-In,
-- 403 page, 4-source auto-discovery, all 9 typed renderers, Access Control RBAC API, Tab Docs & Docs Dock.
local Admin = require("lyn.admin.admin")
local AdminHtml = require("lyn.admin.admin_html")
local Response = require("lyn.http.response")
local Attributes = require("lyn.http.attributes")
local ServerRegistry = require("lyn.runtime.server_registry")
local RpcError = require("lyn.runtime.rpc_error")
local ValidationError = require("lyn.validation.validation_error")
local Auth = require("lyn.auth.auth")
local Session = require("lyn.auth.session")
local RateLimiter = require("lyn.auth.rate_limiter")
local Security = require("lyn.http.security")
local LocalVisitor = require("lyn.http.local_visitor")
local Signing = require("lyn.auth.signing")
local Permissions = require("lyn.permissions")
local Db = require("lyn.db.db")
local Schema = require("lyn.db.schema")
local Env = require("lyn.config.env")
local crypto = require("lyn.util.crypto")
local json = require("lyn.util.json")
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}
M.__index = M

M.PREFIX = "/_lyn/admin"
M.HEADER = "X-Lyn-Admin"
M.HOSTS_ENV = "LYN_ADMIN_HOSTS"
local SESSION_KEY = "_lyn_admin_auth"

local function env_str(k)
  local v = Env.get(k)
  if type(v) == "string" and str.trim(v) ~= "" then return str.trim(v) end
  v = fs.getenv(k)
  if type(v) == "string" and str.trim(v) ~= "" then return str.trim(v) end
  return nil
end

function M.has_env_credentials()
  return env_str("LYN_ADMIN_PASSWORD_HASH") ~= nil or env_str("LYN_ADMIN_PASSWORD") ~= nil
end

local function is_local(req, raw_peer)
  return LocalVisitor.is_local_request(req, raw_peer)
end

-- How the admin session was signed in, and for environment credentials a fingerprint of them.
local SESSION_VIA = "_lyn_admin_via"
local function env_fingerprint()
  return "env:" .. Signing.mac("admin-env-login", table.concat({
    env_str("LYN_ADMIN_EMAIL") or "", env_str("LYN_ADMIN_USER") or "",
    env_str("LYN_ADMIN_PASSWORD_HASH") or env_str("LYN_ADMIN_PASSWORD") or "",
  }, "\n"))
end

-- Sign-in attempts per account, from any address, besides the limit per address: guessing spread over many
-- addresses stops here. Higher than the per-address limit, so one person's mistakes don't lock an account.
-- That shared limit could be used to lock the real administrator out, so it doesn't apply on a device the account
-- has signed in from before (a signed cookie, valid for DEVICE_DAYS): there the account has a limit of its own per
-- device. The limit per address applies to every attempt.
M.MAX_LOGINS_PER_ADDRESS = 10 -- per minute
M.MAX_LOGINS_PER_ACCOUNT = 30 -- per 5 minutes, from devices the account hasn't signed in from
M.MAX_LOGINS_PER_DEVICE = 10 -- per 5 minutes, for one account on a device it signed in from before
M.DEVICE_DAYS = 30
local DEVICE_COOKIE = "lyn_admin_device"

local function account_ref(identity)
  return Signing.mac("admin-device-account", identity:lower())
end

-- The device id from a valid device cookie for this account, or nil.
local function known_device(req, identity)
  local token = req.cookie and req:cookie(DEVICE_COOKIE) or nil
  if type(token) ~= "string" or token == "" or #token > 512 then return nil end
  local claims = Signing.verify("admin-device", token)
  if type(claims) ~= "table" or claims.a ~= account_ref(identity) or type(claims.d) ~= "string" then return nil end
  if not claims.d:match("^%x+$") or #claims.d > 64 then return nil end
  return claims.d
end

-- Who may change roles, groups and permissions: see M:_rbac_is_full() below.
M.RBAC_ABILITY = "admin.rbac"
local ADMIN_ROLES = { admin = true, super = true, superadmin = true, super_admin = true, owner = true }

local function is_ip(s)
  local a, b, c, d = (s or ""):match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if a then return tonumber(a) <= 255 and tonumber(b) <= 255 and tonumber(c) <= 255 and tonumber(d) <= 255 end
  return (s or ""):find(":", 1, true) ~= nil and (s or ""):match("^[0-9a-fA-F:]+$") ~= nil
end

local function host_name(raw)
  local h = str.trim(raw or ""):lower()
  if h == "" then return nil end
  if h:sub(1, 1) == "[" then
    local close = h:find("]", 2, true)
    return (close and close > 2) and h:sub(2, close - 1) or nil
  end
  local _, colons = h:gsub(":", "")
  if colons > 1 then return h end
  local colon = h:find(":", 1, true)
  if colon then h = h:sub(1, colon - 1) end
  return h ~= "" and h or nil
end

local function host_of(origin)
  local scheme, host, port = tostring(origin or ""):match("^([A-Za-z][A-Za-z0-9+%.%-]*)://([^/:]+):?(%d*)")
  if not host then return nil end
  scheme = scheme:lower()
  port = (port ~= "" and port) or (scheme == "https" and "443" or "80")
  return host:lower() .. ":" .. port
end

local function normalize_host(host, origin)
  host = str.trim(host or ""):lower()
  if host:match(":%d+$") then return host end
  local scheme = tostring(origin or ""):match("^([A-Za-z]+)://")
  return host .. ":" .. ((scheme and scheme:lower() == "https") and "443" or "80")
end

local function with_security_headers(res)
  return res:with_headers({
    ["Cache-Control"] = "no-store",
    ["X-Content-Type-Options"] = "nosniff",
    ["X-Frame-Options"] = "DENY",
    ["Referrer-Policy"] = "no-referrer",
  })
end

function M.new(project, opts)
  opts = opts or {}
  local raw_p = "/" .. tostring(opts.prefix or M.PREFIX):gsub("^/+", ""):gsub("/+$", "")
  if raw_p == "/" then raw_p = M.PREFIX end
  return setmetatable({
    project = project,
    title = opts.title or "Lyn Admin",
    guard = opts.guard,
    ability = opts.ability,
    authenticate = opts.authenticate,
    built_in_login = opts.built_in_login ~= false,
    require_login = opts.require_login,
    auto_discover = opts.auto_discover ~= false,
    include_all = opts.include_all == true,
    allow_loopback_dev = opts.allow_loopback_dev == true,
    allowed_hosts = opts.allowed_hosts or {},
    prefix = raw_p,
    rpc_path = opts.rpc_path or "/_lyn/rpc",
    studio_url = opts.studio_url,
  }, M)
end

function M:handles(path)
  return path == self.prefix or str.starts_with(path, self.prefix .. "/")
end

function M:_studio_url()
  if type(self.studio_url) == "function" then return self.studio_url() end
  return self.studio_url
end

function M:_has_db_users()
  if not Db.has_connection() then return false end
  local ok, res = pcall(Schema.has_table, Auth.config().table)
  return ok and res == true
end

function M:_has_auth_backend()
  return self.authenticate ~= nil or M.has_env_credentials() or self:_has_db_users()
end

function M:_should_require_login()
  if self.require_login ~= nil then return self.require_login end
  if self.ability ~= nil or self.authenticate ~= nil or M.has_env_credentials() then return true end
  return self:_has_db_users()
end

function M:_normalize_user(u)
  if type(u) ~= "table" then return nil end
  return {
    id = u.id,
    name = u.name or u.fullName or u.email or (u.id and ("#" .. tostring(u.id)) or nil),
    email = u.email,
    role = u.role,
  }
end

function M:_admin_session_user()
  local v = Session.get(SESSION_KEY)
  if type(v) ~= "table" then return nil end
  -- The sign-in holds only while what it was based on does: changed LYN_ADMIN_* credentials, or an account that was
  -- deleted or got a new password, end it.
  local via = Session.get(SESSION_VIA)
  if via == "auth" then
    if not Auth.check() then return nil end
  elseif type(via) == "string" and via:sub(1, 4) == "env:" then
    if not M.has_env_credentials() or not crypto.timing_safe_equal(via, env_fingerprint()) then return nil end
  end
  return v
end

function M:_active_admin_user()
  local s = self:_admin_session_user()
  if s then return s end
  Auth.clear_cache()
  return self:_normalize_user(Auth.user())
end

function M:_host_error(req)
  local allowed = {}
  for _, h in ipairs(self.allowed_hosts) do
    local n = host_name(h); if n then allowed[n] = true end
  end
  local env_list = env_str(M.HOSTS_ENV)
  if env_list then
    for part in env_list:gmatch("[^,]+") do
      local n = host_name(part); if n then allowed[n] = true end
    end
  end
  local is_loopback_mode = self.allow_loopback_dev and self.guard == nil and self.ability == nil and self.authenticate == nil and not M.has_env_credentials()
  if not is_loopback_mode and next(allowed) == nil then return nil end
  local raw = req:header("host")
  if not raw or str.trim(raw) == "" then return nil end
  local name = host_name(raw)
  if name and allowed[name] then return nil end
  if name and is_loopback_mode and (name == "localhost" or str.ends_with(name, ".localhost") or is_ip(name)) then
    return nil
  end
  return Response.json({ ok = false, error = "Lyn Admin doesn't answer to host '" .. tostring(name or raw) .. "'" }, 403)
end

-- The quick sign-in asks for no password, so being on this machine must mean the developer, not a website whose
-- domain was pointed at 127.0.0.1 (DNS rebinding): only local names, IP addresses and allowed_hosts count.
function M:_is_quick_login_host(req)
  local raw = req:header("host")
  if not raw or str.trim(raw) == "" then return true end -- not a browser
  local name = host_name(raw)
  if not name then return false end
  if name == "localhost" or str.ends_with(name, ".localhost") or is_ip(name) then return true end
  for _, h in ipairs(self.allowed_hosts) do
    if host_name(h) == name then return true end
  end
  return false
end

function M:_require_admin_call(req)
  if req:header(M.HEADER) ~= "1" then
    return Response.json({ ok = false, error = "Missing " .. M.HEADER .. " header" }, 403)
  end
  local site = req:header("sec-fetch-site")
  if site and site ~= "" then
    local low = site:lower()
    if low ~= "same-origin" and low ~= "none" then
      return Response.json({ ok = false, error = "Cross-site requests to Lyn Admin are not allowed" }, 403)
    end
  end
  local origin = req:header("origin")
  if origin == "null" then
    return Response.json({ ok = false, error = "Null Origin is not allowed" }, 403)
  end
  if origin then
    local ohost = host_of(origin)
    local hhost = req:header("host") or ""
    if not ohost or hhost == "" or ohost ~= normalize_host(hhost, origin) then
      return Response.json({ ok = false, error = "Cross-origin requests to Lyn Admin are not allowed" }, 403)
    end
  end
  return nil
end

function M:_dev_admin_accounts(req, raw_peer)
  if Env.is_production() then return {} end
  if not is_local(req, raw_peer) or not self:_is_quick_login_host(req) then return {} end
  if not self:_has_db_users() then return {} end
  local cfg = Auth.config()
  local ok, rows = pcall(function()
    return Db.table(cfg.table, cfg.connection):order_by(cfg.id_column, "asc"):limit(20):get()
  end)
  if not ok or type(rows) ~= "table" then return {} end
  local out = {}
  for _, r in ipairs(rows) do
    local role = tostring(r.role or ""):lower()
    local is_admin = role == "admin" or role == "superadmin" or role == "owner" or role == "lead"
    if not is_admin and self.ability then
      is_admin = Auth.can(self.ability)
    end
    if is_admin or #rows <= 4 then
      out[#out + 1] = self:_normalize_user(r)
    end
  end
  return out
end

function M:_render_main()
  local base_json = json.hex_tag(self.prefix)
  local title_esc = str.escape_html(self.title)
  local prefix_esc = str.escape_html(self.prefix)
  local html = AdminHtml.main
  html = html:gsub("__BASE_JSON__", function() return base_json end)
  html = html:gsub("__ADMIN_TITLE__", function() return title_esc end)
  html = html:gsub("__ADMIN_PREFIX__", function() return prefix_esc end)
  return html
end

function M:_render_login(req, raw_peer)
  local base_json = json.hex_tag(self.prefix)
  local title_esc = str.escape_html(self.title)
  local prefix_esc = str.escape_html(self.prefix)
  local s_url = self:_studio_url()
  local ext_svg = '<svg class="ico" width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"/><polyline points="15 3 21 3 21 9"/><line x1="10" y1="14" x2="21" y2="3"/></svg>'
  local studio_link = (type(s_url) == "string" and s_url ~= "")
    and ('<a class="pill" href="' .. str.escape_html(s_url) .. '"><span>Studio</span>' .. ext_svg .. '</a>')
    or ""

  local dev_accs = req and self:_dev_admin_accounts(req, raw_peer) or {}
  local picker = ""
  if #dev_accs > 0 then
    local shield = '<svg class="ico" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/></svg>'
    local rows = {}
    for _, acc in ipairs(dev_accs) do
      rows[#rows + 1] = string.format(
        '<button type="button" class="dev-acc" data-dev-id="%s"><span class="dev-acc-info"><strong>%s</strong>%s</span><span class="dev-acc-right"><span class="badge-admin">%s</span><span class="dev-go">Sign In</span></span></button>',
        str.escape_html(tostring(acc.id or "")),
        str.escape_html(tostring(acc.name or acc.email or ("#" .. tostring(acc.id)))),
        acc.email and ('<span class="dev-acc-mail">' .. str.escape_html(acc.email) .. '</span>') or "",
        str.escape_html(tostring(acc.role or "admin"))
      )
    end
    picker = '<div class="dev-box"><div class="dev-head">' .. shield
      .. '<span>Localhost Dev — Quick Admin Sign-In</span></div><div class="dev-list">'
      .. table.concat(rows) .. '</div></div>'
  end

  local html = AdminHtml.login
  html = html:gsub("__BASE_JSON__", function() return base_json end)
  html = html:gsub("__ADMIN_TITLE__", function() return title_esc end)
  html = html:gsub("__ADMIN_PREFIX__", function() return prefix_esc end)
  html = html:gsub("__STUDIO_LINK__", function() return studio_link end)
  html = html:gsub("__DEV_PICKER__", function() return picker end)
  return html
end

function M:_render_forbidden(reason)
  local base_json = json.hex_tag(self.prefix)
  local title_esc = str.escape_html(self.title)
  local reason_esc = str.escape_html(reason or "Access Denied")
  local html = AdminHtml.forbidden
  html = html:gsub("__BASE_JSON__", function() return base_json end)
  html = html:gsub("__ADMIN_TITLE__", function() return title_esc end)
  html = html:gsub("__REASON__", function() return reason_esc end)
  return html
end

function M:_access_error(req, is_api, raw_peer)
  if self.guard ~= nil then
    if self.guard(req) ~= true then
      return is_api
        and Response.json({ ok = false, error = "Forbidden" }, 403)
        or Response.html(self:_render_forbidden("Your request was rejected by the configured admin guard."), 403)
    end
    return nil
  end

  self.project:boot()
  Auth.clear_cache()

  local admin_sess = self:_admin_session_user()
  local auth_user = self:_normalize_user(Auth.user())
  local needs_login = self:_should_require_login()

  if self.ability ~= nil then
    if not admin_sess and not auth_user then
      if not is_api and not req:expects_json() then
        if self.built_in_login then
          return Response.html(self:_render_login(req, raw_peer), 200)
        end
        return Response.redirect(Auth.login_redirect(), 302)
      end
      return Response.json({ ok = false, error = "Unauthenticated" }, 401)
    end
    if not Auth.can(self.ability) then
      return is_api
        and Response.json({ ok = false, error = "Forbidden" }, 403)
        or Response.html(self:_render_forbidden("Signed-in account lacks the required '" .. self.ability .. "' permission."), 403)
    end
    return nil
  end

  if needs_login then
    if not admin_sess then
      if not is_api and not req:expects_json() then
        if self.built_in_login then
          return Response.html(self:_render_login(req, raw_peer), 200)
        end
        return Response.redirect(Auth.login_redirect(), 302)
      end
      return Response.json({ ok = false, error = "Unauthenticated" }, 401)
    end
    return nil
  end

  if self.allow_loopback_dev then
    if not is_local(req, raw_peer) then
      return Response.json({ ok = false, error = "Lyn Admin is restricted to localhost in dev mode" }, 403)
    end
    return nil
  end

  return Response.json({ ok = false, error = "Forbidden" }, 403)
end

-- Inference helpers for auto-discovery
local function infer_input_type(name, lua_type)
  local low = tostring(name or ""):lower()
  local lt = tostring(lua_type or "mixed"):lower()
  if lt == "bool" or lt == "boolean" then return "checkbox" end
  if lt == "int" or lt == "integer" or lt == "float" or lt == "number" then return "number" end
  if lt == "table" or lt == "array" then return "json" end
  if low:find("password", 1, true) then return "password" end
  if low:find("email", 1, true) then return "email" end
  if low == "csv" or low:find("csv", 1, true) or low:find("body", 1, true) or low:find("description", 1, true) or low:find("notes", 1, true) or low:find("sql", 1, true) then
    return "textarea"
  end
  if low:find("date", 1, true) then return "date" end
  return "text"
end

local function infer_type(short, ep)
  local low = short:lower()
  if low:find("import", 1, true) or low:find("csv", 1, true) then return Admin.IMPORT end
  if low:find("stat", 1, true) or low:find("metric", 1, true) or low:find("summary", 1, true) or low:find("kpi", 1, true) then return Admin.STATS end
  if low:find("chart", 1, true) or low:find("series", 1, true) or low:find("trend", 1, true) then return Admin.CHART end
  if low:find("log", 1, true) or low:find("audit", 1, true) or low:find("activity", 1, true) then return Admin.LOG end
  if low:find("list", 1, true) or low:find("search", 1, true) or low:find("all_", 1, true) or (ep and ep.method == "GET") then return Admin.TABLE end
  if low:find("create", 1, true) or low:find("update", 1, true) or low:find("save", 1, true) then return Admin.FORM end
  return Admin.ACTION
end

local function matches_convention(fqn, meta, ep)
  if ep then
    local p = ep.path:lower()
    if p == "/admin" or str.starts_with(p, "/admin/") or p == "/api/admin" or str.starts_with(p, "/api/admin/") or p:find("/admin/", 1, true) then
      return true
    end
  end
  local short = fqn:match("([^%.]+)$") or fqn
  if str.starts_with(short:lower(), "admin_") or fqn:lower():find("%.admin%.", 1, true) then
    return true
  end
  if meta and meta.auth and meta.auth.ability and tostring(meta.auth.ability):lower():find("admin", 1, true) then
    return true
  end
  return false
end

function M:_can_user_access_item(item)
  local ab = item.ability
  if not ab or ab == "" then return true end
  if self.ability ~= nil or self.guard ~= nil or Auth.check() then
    return Auth.can(ab)
  end
  return self.allow_loopback_dev
end

function M:_build_item(id, kind, fqn, raw_params, adm, ep, source, discovery, sym_meta)
  local short = fqn:match("([^%.]+)$") or fqn
  local title = (adm.title and str.trim(adm.title) ~= "") and str.trim(adm.title) or str.humanize(short)
  local desc = (adm.description and str.trim(adm.description) ~= "") and str.trim(adm.description) or ((sym_meta and sym_meta.doc) or "")
  local placeholders = ep and ep.placeholders or {}
  local ph_set = {}
  for _, ph in ipairs(placeholders) do ph_set[ph] = true end

  local params = json.array({})
  local has_upload = false
  local has_required = false
  for _, p in ipairs(raw_params or {}) do
    if not p.is_request then
      local ov = (adm.fields and adm.fields[p.name]) or {}
      local is_up = p.is_upload == true or ov.type == "file"
      if is_up then has_upload = true end
      local input = ov.type and ov.type:lower() or (is_up and "file" or infer_input_type(p.name, p.type))
      local opts = json.array({})
      if type(ov.options) == "table" then
        if str.is_list(ov.options) then
          for _, v in ipairs(ov.options) do
            if type(v) == "table" and v.value ~= nil then
              opts[#opts + 1] = { value = tostring(v.value), label = tostring(v.label or v.value) }
            else
              opts[#opts + 1] = { value = tostring(v), label = tostring(v) }
            end
          end
        else
          for k, v in pairs(ov.options) do
            opts[#opts + 1] = { value = tostring(k), label = tostring(v) }
          end
        end
        if not ov.type then input = "select" end
      end
      local req_flag = ov.required ~= nil and (ov.required == true) or (not p.optional and not p.nullable and not p.has_default)
      local def_val = ov.default ~= nil and ov.default or p.default
      if req_flag and (def_val == nil or def_val == "") then has_required = true end
      local psrc = "arg"
      if ep then
        if ph_set[p.name] then psrc = "path"
        elseif is_up then psrc = "file"
        elseif ep.takes_body then psrc = "body"
        else psrc = "query" end
      end
      params[#params + 1] = {
        name = p.name,
        label = ov.label or str.humanize(p.name),
        phpType = p.type or "mixed",
        input = input,
        source = psrc,
        required = req_flag,
        nullable = p.nullable == true,
        default = def_val,
        placeholder = ov.placeholder or "",
        help = ov.help or "",
        options = opts,
        min = ov.min,
        max = ov.max,
        step = ov.step,
        rows = tonumber(ov.rows) or 3,
      }
    end
  end

  local auto_load = adm.auto_load
  if auto_load == nil then
    auto_load = Admin.default_auto_load(adm.type) and not has_required
  end

  local ability = adm.ability or (sym_meta and sym_meta.auth and sym_meta.auth.ability) or nil
  local submit_defaults = {
    table = "Load", log = "Load", stats = "Fetch", chart = "Fetch",
    detail = "Fetch", form = "Submit", action = "Run Action", import = "Import CSV",
  }

  return {
    id = id,
    kind = kind,
    group = adm.group or "General",
    groupSlug = str.slugify(adm.group or "General"),
    groupOrder = adm.group_order,
    type = adm.type or Admin.ACTION,
    title = title,
    description = desc,
    icon = adm.icon or "",
    order = tonumber(adm.order) or 50,
    ability = ability,
    method = ep and ep.method or "POST",
    path = ep and ep.path or nil,
    fn = fqn,
    placeholders = json.array(placeholders),
    hasUpload = has_upload,
    params = params,
    columns = json.array(adm.columns or {}),
    attributes = json.array(Attributes.describe(sym_meta)),
    source = source or "",
    confirm = adm.confirm,
    danger = adm.danger == true,
    autoLoad = auto_load == true,
    submitLabel = (adm.submit_label and adm.submit_label ~= "") and adm.submit_label or (submit_defaults[adm.type] or "Execute"),
    discovery = discovery,
  }
end

function M:discover(filter_by_user)
  self.project:refresh()
  self.project:boot()

  local items = {}
  local handlers = {}
  local seen = {}
  local rt = self.project:routes()

  local function inspect_sym(kind, fqn, sym, ep)
    local meta = sym.meta or {}
    local adm_raw = meta.admin
    local discovery = "attribute"
    local adm
    if adm_raw ~= nil then
      adm = Admin.normalize_meta(adm_raw)
      if adm.hidden then return end
    elseif self.include_all or (self.auto_discover and matches_convention(fqn, meta, ep)) then
      local short = fqn:match("([^%.]+)$") or fqn
      local grp = "General"
      if ep then
        for seg in ep.path:gmatch("[^/]+") do
          local low = seg:lower()
          if low ~= "api" and low ~= "admin" and seg:sub(1, 1) ~= "{" then
            grp = str.humanize(seg)
            break
          end
        end
      end
      adm = Admin.normalize_meta({ group = grp, type = infer_type(short, ep) })
      discovery = self.include_all and "all" or "convention"
    else
      return
    end
    local id = ep and ("endpoint:" .. ep.method .. ":" .. ep.path) or (kind .. ":" .. fqn)
    local src = (sym.source or "") .. ((sym.line and sym.line > 0) and (":" .. sym.line) or "")
    local item = self:_build_item(id, kind, fqn, sym.params, adm, ep, src, discovery, meta)
    if filter_by_user and not self:_can_user_access_item(item) then return end
    items[#items + 1] = item
    handlers[id] = { sym = sym, fn = sym.fn, meta = item }
  end

  -- 1. HTTP Endpoints
  for _, ep in ipairs(rt.endpoints) do
    seen[ep.fn:lower()] = true
    local sym = ServerRegistry.get_symbol(ep.fn)
    if sym then inspect_sym("endpoint", sym.fqn, sym, ep) end
  end

  -- 2. Public RPCs
  for fqn, sym in pairs(ServerRegistry.rpc_functions()) do
    if not seen[fqn:lower()] then
      seen[fqn:lower()] = true
      inspect_sym("rpc", fqn, sym, nil)
    end
  end

  -- 3. Admin-only functions annotated -- @admin(...)
  for fqn, sym in pairs(ServerRegistry.symbols()) do
    if not seen[fqn:lower()] and sym.meta and sym.meta.admin ~= nil then
      seen[fqn:lower()] = true
      inspect_sym("admin_rpc", fqn, sym, nil)
    end
  end

  -- 4. Programmatically registered handlers via Admin.register()
  for reg_id, entry in pairs(Admin.registered()) do
    local id = "registered:" .. reg_id
    local item = self:_build_item(id, "admin_rpc", reg_id, entry.meta.params or {}, entry.meta, nil, "registered", "registered", {})
    if not filter_by_user or self:_can_user_access_item(item) then
      items[#items + 1] = item
      handlers[id] = { sym = { fqn = reg_id, fn = entry.handler, params = entry.meta.params or {}, meta = {} }, fn = entry.handler, meta = item }
    end
  end

  table.sort(items, function(a, b)
    if a.order ~= b.order then return a.order < b.order end
    if a.title:lower() ~= b.title:lower() then return a.title:lower() < b.title:lower() end
    return a.id < b.id
  end)

  local reg_groups = Admin.groups()
  local gmap = {}
  for _, it in ipairs(items) do
    local k = it.group:lower()
    local reg = reg_groups[k]
    if not gmap[k] then
      gmap[k] = {
        name = reg and reg.name or it.group,
        slug = str.slugify(reg and reg.name or it.group),
        icon = reg and reg.icon or "",
        order = reg and reg.order or (it.groupOrder or it.order),
        description = reg and reg.description or "",
        count = 0,
        types = {},
      }
    end
    gmap[k].count = gmap[k].count + 1
    gmap[k].types[it.type] = (gmap[k].types[it.type] or 0) + 1
  end

  local groups = {}
  for _, g in pairs(gmap) do groups[#groups + 1] = g end
  table.sort(groups, function(a, b)
    if a.order ~= b.order then return a.order < b.order end
    return a.name:lower() < b.name:lower()
  end)

  return { groups = groups, items = items, handlers = handlers }
end

function M:_api_login(req)
  if req.method ~= "POST" then
    return Response.json({ ok = false, error = "Method Not Allowed" }, 405, { Allow = "POST" })
  end
  local function too_many(key)
    local retry = RateLimiter.available_in(key)
    return Response.json({ ok = false, error = "Too many login attempts. Try again in " .. retry .. "s." }, 429, { ["Retry-After"] = tostring(retry) })
  end
  local bucket = "lyn_admin_login:" .. Security.limit_key(req.ip or "127.0.0.1")
  if not RateLimiter.attempt(bucket, M.MAX_LOGINS_PER_ADDRESS, 60) then return too_many(bucket) end

  local body = req:json() or {}
  local identity, password = body.email or body.username, body.password
  identity = type(identity) == "string" and str.trim(identity) or ""
  password = (type(password) == "string" or type(password) == "number") and tostring(password) or ""
  if identity == "" or password == "" then
    return Response.json({ ok = false, error = "Email/username and password are required." }, 422)
  end
  local device = known_device(req, identity)
  local account_bucket, account_max
  if device then
    account_bucket, account_max = "lyn_admin_login_device:" .. account_ref(identity) .. ":" .. device, M.MAX_LOGINS_PER_DEVICE
  else
    account_bucket, account_max = "lyn_admin_login_account:" .. identity:lower():sub(1, 254), M.MAX_LOGINS_PER_ACCOUNT
  end
  if not RateLimiter.attempt(account_bucket, account_max, 300) then return too_many(account_bucket) end

  self.project:boot()
  local user = nil
  local via = "custom"

  if self.authenticate then
    local res = self.authenticate(identity, password, req)
    if res == true then
      user = { id = identity, name = identity, email = identity, role = "admin" }
    elseif type(res) == "table" then
      user = self:_normalize_user(res)
      if res[Auth.config().id_column] ~= nil then
        Auth.login(res)
        if Auth.check() then via = "auth" end
      end
    end
  elseif M.has_env_credentials() then
    local env_email = env_str("LYN_ADMIN_EMAIL")
    local env_user = env_str("LYN_ADMIN_USER")
    local env_u = env_email or env_user or "admin"
    local env_hash = env_str("LYN_ADMIN_PASSWORD_HASH")
    local env_pass = env_str("LYN_ADMIN_PASSWORD")
    local id_low = identity:lower()
    local u_ok = false
    if env_email and crypto.timing_safe_equal(env_email:lower(), id_low) then u_ok = true end
    if env_user and crypto.timing_safe_equal(env_user:lower(), id_low) then u_ok = true end
    if not env_email and not env_user and crypto.timing_safe_equal("admin", id_low) then u_ok = true end
    local p_ok = false
    if env_hash then p_ok = Auth.verify(password, env_hash)
    elseif env_pass then p_ok = crypto.timing_safe_equal(env_pass, password) end
    if u_ok and p_ok then
      user = { id = "env-admin", name = env_user or env_u, email = env_email or env_u, role = "admin" }
      via = env_fingerprint()
    end
  elseif self:_has_db_users() then
    local row = Auth.attempt(identity, password)
    if not row and identity ~= identity:lower() then
      row = Auth.attempt(identity:lower(), password)
    end
    if row then
      user = self:_normalize_user(row)
      via = "auth"
    end
  end

  if not user then
    return Response.json({ ok = false, error = "Invalid credentials." }, 401)
  end
  if self.ability and not Auth.can(self.ability) then
    Auth.logout()
    return Response.json({ ok = false, error = "Account does not have '" .. self.ability .. "' permission." }, 403)
  end

  Session.regenerate()
  Session.put(SESSION_KEY, user)
  Session.put(SESSION_VIA, via)
  RateLimiter.clear(bucket)
  RateLimiter.clear(account_bucket)
  -- Remember this device for this account, so the shared per-account limit can't lock it out later.
  local token = Signing.sign("admin-device", {
    a = account_ref(identity), d = device or crypto.random_hex(16), exp = os.time() + M.DEVICE_DAYS * 86400,
  })
  return Response.json({ ok = true, user = user }):with_cookie(DEVICE_COOKIE, token, {
    path = self.prefix, max_age = M.DEVICE_DAYS * 86400, same_site = "Strict", secure = Session.is_secure(req),
  })
end

function M:_api_dev_login(req, raw_peer)
  if req.method ~= "POST" then
    return Response.json({ ok = false, error = "Method Not Allowed" }, 405, { Allow = "POST" })
  end
  if Env.is_production() or not is_local(req, raw_peer) or not self:_is_quick_login_host(req) then
    return Response.json({ ok = false, error = "Dev quick sign-in is only available on localhost in development." }, 403)
  end
  self.project:boot()
  local body = req:json() or {}
  local id = body.id
  if (type(id) ~= "string" and type(id) ~= "number") or id == "" then
    return Response.json({ ok = false, error = "Account id required" }, 400)
  end
  local cfg = Auth.config()
  local row = Db.table(cfg.table, cfg.connection):where(cfg.id_column, tonumber(id) or id):first()
  if not row then return Response.json({ ok = false, error = "Account not found" }, 404) end
  Auth.login(row)
  local user = self:_normalize_user(row)
  Session.put(SESSION_KEY, user)
  Session.put(SESSION_VIA, "auth")
  return Response.json({ ok = true, user = user })
end

function M:_api_logout(req)
  if req.method ~= "POST" then
    return Response.json({ ok = false, error = "Method Not Allowed" }, 405, { Allow = "POST" })
  end
  Session.forget(SESSION_KEY)
  Session.forget(SESSION_VIA)
  Auth.logout()
  return Response.json({ ok = true })
end

function M:_api_schema()
  local disc = self:discover(self.ability ~= nil or self.guard ~= nil or Auth.check())
  local by_type = {}
  local ep_c, rpc_c, adm_c = 0, 0, 0
  for _, it in ipairs(disc.items) do
    by_type[it.type] = (by_type[it.type] or 0) + 1
    if it.kind == "endpoint" then ep_c = ep_c + 1
    elseif it.kind == "rpc" then rpc_c = rpc_c + 1
    else adm_c = adm_c + 1 end
  end
  local user_sum = self:_active_admin_user()
  local perm_objs = Permissions.discover_in_project(self.project)
  local roles = Db.has_connection() and Permissions.list_roles() or {}
  local ugroups = Db.has_connection() and Permissions.list_groups() or {}
  local lua_ver = (jit and jit.version) or _VERSION

  return Response.json({
    ok = true,
    title = self.title,
    prefix = self.prefix,
    framework = "lyn-lua",
    luaVersion = lua_ver,
    phpVersion = lua_ver,
    rpcPath = self.rpc_path,
    studioUrl = self:_studio_url(),
    mode = (self.guard or self.ability or self.authenticate or M.has_env_credentials()) and "guarded" or "dev-loopback",
    loggedIn = user_sum ~= nil,
    loginAvailable = self:_has_auth_backend(),
    user = user_sum,
    rbacSummary = { permissions = #perm_objs, roles = #roles, groups = #ugroups },
    counts = {
      total = #disc.items,
      groups = #disc.groups,
      endpoints = ep_c,
      rpcs = rpc_c,
      adminRpcs = adm_c,
      byType = by_type,
    },
    groups = json.array(disc.groups),
    items = json.array(disc.items),
  })
end

function M:_api_invoke(req)
  if req.method ~= "POST" then
    return Response.json({ ok = false, error = "Method Not Allowed" }, 405, { Allow = "POST" })
  end
  local body = req:json() or {}
  local id = str.trim(body.id or "")
  if id == "" then return Response.json({ ok = false, error = "Specify an admin item id" }, 400) end
  local args = type(body.args) == "table" and body.args or {}

  local disc = self:discover(false)
  local target = disc.handlers[id]
  if not target then
    return Response.json({ ok = false, error = "Unknown admin action '" .. id .. "'" }, 404)
  end
  if not self:_can_user_access_item(target.meta) then
    return Response.json({ ok = false, error = "Forbidden" }, 403)
  end

  local t0 = fs.hrtime_ms()
  local ok, res = pcall(function()
    -- The app's own rule for server functions (ServerRegistry.configure({ guard = ... })) holds here too.
    if not id:find("^endpoint:") and not id:find("^registered:") then ServerRegistry.check_guard(target.sym.fqn, args, req) end
    local bound, n_args = ServerRegistry.bind_args(target.sym, args, req)
    return Attributes.call_for_rpc(target.sym.meta, req, function()
      return target.fn(unpack(bound, 1, n_args))
    end, target.sym.fqn)
  end)
  local ms = math.floor((fs.hrtime_ms() - t0) * 100) / 100

  if ok then
    if Response.is_response(res) then
      local dec, derr = json.decode(res.body or "")
      return Response.json({
        ok = res.status < 400,
        status = res.status,
        result = not derr and dec or res.body,
        durationMs = ms,
      }, res.status >= 400 and res.status or 200)
    end
    return Response.json({ ok = true, status = 200, result = res, durationMs = ms })
  end

  if ValidationError.is_validation_error(res) then
    return Response.json({ ok = false, status = 422, error = res.message, errors = res.errors, durationMs = ms }, 422)
  end
  if RpcError.is_error(res) then
    local out = { ok = false, status = res.status, error = res.message, durationMs = ms }
    if res.data ~= nil then out.data = res.data end
    return Response.json(out, res.status)
  end
  ServerRegistry.report(res, "admin invoke " .. tostring(id))
  local msg = (self.allow_loopback_dev or ServerRegistry.is_debug()) and tostring(res) or "Internal Server Error"
  return Response.json({ ok = false, status = 500, error = msg, durationMs = ms }, 500)
end

-- Being let into the console is not a right to change who may do what: the Access Control screens would otherwise be
-- a way for anyone with an admin page to make themselves an administrator (H-45). Full control: an administrator
-- (role column admin/super/superadmin/owner, the "admin" ability, or the "*" permission), a sign-in with
-- LYN_ADMIN_* credentials, whoever authenticate = ... (with no ability) or guard = ... lets in, and the developer on
-- their own machine.
function M:_rbac_is_full()
  local user = Auth.user()
  if user then
    if ADMIN_ROLES[str.trim(tostring(user.role or "")):lower()] then return true end
    if Auth.can("admin") or Permissions.allowed("*", user) then return true end
  end
  if self:_admin_session_user() then
    local via = Session.get(SESSION_VIA)
    if type(via) == "string" and via:sub(1, 4) == "env:" then return true end
    if self.authenticate ~= nil and self.ability == nil then return true end
  end
  if user then return false end
  if self.guard ~= nil then return true end
  return self.allow_loopback_dev and self.ability == nil and not self:_should_require_login()
end

-- nil when the request may manage access control at all: full control, or the admin.rbac permission.
function M:_rbac_refusal()
  if self:_rbac_is_full() or (Auth.check() and Auth.can(M.RBAC_ABILITY)) then return nil end
  return Response.json({ ok = false, error = "Managing access control needs an admin role or the '" .. M.RBAC_ABILITY
    .. "' permission" }, 403)
end

-- Someone with admin.rbac can hand out only what they hold themselves, and can't touch a role or group that holds
-- more. Returns a 403 for the first key they don't hold, else nil.
function M:_rbac_lacks(keys)
  if self:_rbac_is_full() then return nil end
  for _, key in ipairs(type(keys) == "table" and keys or {}) do
    local ok = type(key) == "string" and #key <= 190 and key:find("^[%w*][%w._:*%-]*$") and Auth.can(key)
    if not ok then
      return Response.json({ ok = false, error = "You can't manage '" .. tostring(key):sub(1, 100)
        .. "': you don't hold it yourself" }, 403)
    end
  end
  return nil
end

local function role_keys(roles)
  local keys = {}
  for _, r in ipairs(roles) do
    for _, k in ipairs(r.permissions or {}) do keys[#keys + 1] = k end
  end
  return keys
end

-- The roles among `ids`, or nil and a 404 response when one doesn't exist.
local function find_roles(ids)
  local by_id, out = {}, {}
  for _, r in ipairs(Permissions.list_roles()) do by_id[tostring(r.id)] = r end
  for _, id in ipairs(type(ids) == "table" and ids or {}) do
    local r = by_id[tostring(id)]
    if not r then return nil, Response.json({ ok = false, error = "Unknown role id " .. tostring(id):sub(1, 40) }, 404) end
    out[#out + 1] = r
  end
  return out
end

local function find_group(id, slug)
  for _, g in ipairs(Permissions.list_groups()) do
    if (id and g.id == id) or (not id and g.slug == slug) then return g end
  end
  return nil
end

local function slug_of(b)
  return str.slugify((type(b.slug) == "string" and b.slug ~= "") and b.slug or b.name)
end

function M:_rbac_users()
  if not self:_has_db_users() then return json.array({}) end
  local cfg = Auth.config()
  local rows = Db.table(cfg.table, cfg.connection):order_by(cfg.id_column, "asc"):limit(200):get()
  local out = json.array({})
  for _, r in ipairs(rows) do
    out[#out + 1] = {
      id = tostring(r[cfg.id_column] or ""),
      name = tostring(r.name or r.email or ("#" .. tostring(r[cfg.id_column]))),
      email = tostring(r.email or ""),
      role = tostring(r.role or ""),
    }
  end
  return out
end

function M:_api_rbac_state(req)
  if req.method ~= "GET" then return Response.json({ ok = false, error = "Method Not Allowed" }, 405) end
  local db_ok = Db.has_connection()
  if db_ok then pcall(Permissions.ensure_tables) end
  local perms = json.array({})
  for _, p in ipairs(Permissions.discover_in_project(self.project)) do
    perms[#perms + 1] = {
      key = p.key, label = p.label, category = p.group, group = p.group,
      description = p.description, source = p.source,
      sources = json.array({ { kind = p.source or "code" } }),
    }
  end
  local raw_groups = db_ok and Permissions.list_groups() or {}
  local role_group_counts = {}
  for _, g in ipairs(raw_groups) do
    for _, rid in ipairs(g.role_ids or {}) do
      role_group_counts[rid] = (role_group_counts[rid] or 0) + 1
    end
  end
  local roles = json.array({})
  for _, r in ipairs(db_ok and Permissions.list_roles() or {}) do
    local p_list = r.permissions or {}
    roles[#roles + 1] = {
      id = r.id, slug = r.slug, name = r.name, description = r.description,
      permissions = json.array(p_list),
      permissionCount = #p_list,
      groupCount = role_group_counts[r.id] or 0,
      userCount = #(r.users or {}),
    }
  end
  local groups = json.array({})
  for _, g in ipairs(raw_groups) do
    local rids = g.role_ids or {}
    local mids = g.member_ids or {}
    groups[#groups + 1] = {
      id = g.id, slug = g.slug, name = g.name, description = g.description,
      roleIds = json.array(rids),
      memberIds = json.array(mids),
      roleCount = #rids,
      memberCount = #mids,
    }
  end
  return Response.json({
    ok = true,
    dbAvailable = db_ok,
    permissions = perms,
    roles = roles,
    groups = groups,
    users = self:_rbac_users(),
  })
end

function M:_api_rbac_permissions(req)
  if req.method == "POST" then
    local b = req:json() or {}
    local key = str.trim(b.key or "")
    if key == "" then return Response.json({ ok = false, error = "Permission key is required" }, 422) end
    local lacks = self:_rbac_lacks({ key })
    if lacks then return lacks end
    local saved = Permissions.define(key, {
      label = b.label, group = b.category or b.group, description = b.description, source = "custom",
    })
    return Response.json({ ok = true, permission = saved })
  elseif req.method == "DELETE" then
    local b = req:json() or {}
    local key = str.trim(b.key or req.query.key or "")
    local lacks = self:_rbac_lacks({ key })
    if lacks then return lacks end
    Permissions.delete_object(key)
    return Response.json({ ok = true, deleted = true })
  end
  return Response.json({ ok = false, error = "Method Not Allowed" }, 405)
end

function M:_api_rbac_roles(req)
  if req.method == "POST" then
    local b = req:json() or {}
    if str.trim(b.name or "") == "" then return Response.json({ ok = false, error = "Role name is required" }, 422) end
    local id = tonumber(b.id)
    local existing = nil
    for _, r in ipairs(Permissions.list_roles()) do
      if (id and r.id == id) or (not id and r.slug == slug_of(b)) then existing = r end
    end
    if id and not existing then return Response.json({ ok = false, error = "Unknown role" }, 404) end
    local lacks = self:_rbac_lacks(b.permissions) or (existing and self:_rbac_lacks(existing.permissions))
    if lacks then return lacks end
    local rid = Permissions.save_role({
      id = id, name = b.name, slug = b.slug,
      description = b.description, permissions = b.permissions or {},
    })
    return Response.json({ ok = true, role = { id = rid, name = b.name } })
  elseif req.method == "DELETE" then
    local b = req:json() or {}
    local id = tonumber(b.id or req.query.id) or 0
    if id <= 0 then return Response.json({ ok = false, error = "Role id is required" }, 400) end
    local roles, missing = find_roles({ id })
    if not roles then return missing end
    local lacks = self:_rbac_lacks(role_keys(roles))
    if lacks then return lacks end
    Permissions.delete_role(id)
    return Response.json({ ok = true, deleted = true })
  end
  return Response.json({ ok = false, error = "Method Not Allowed" }, 405)
end

function M:_api_rbac_groups(req)
  if req.method == "POST" then
    local b = req:json() or {}
    if str.trim(b.name or "") == "" then return Response.json({ ok = false, error = "Group name is required" }, 422) end
    local id = tonumber(b.id)
    local existing = find_group(id, slug_of(b))
    if id and not existing then return Response.json({ ok = false, error = "Unknown group" }, 404) end
    local role_ids = b.roleIds or b.role_ids or {}
    local roles, missing = find_roles(role_ids)
    if not roles then return missing end
    local lacks = self:_rbac_lacks(role_keys(roles))
      or (existing and self:_rbac_lacks(role_keys(find_roles(existing.role_ids) or {})))
    if lacks then return lacks end
    local gid = Permissions.save_group({
      id = id, name = b.name, slug = b.slug,
      description = b.description, role_ids = role_ids,
      member_ids = b.memberIds or b.member_ids or {},
    })
    return Response.json({ ok = true, group = { id = gid, name = b.name } })
  elseif req.method == "DELETE" then
    local b = req:json() or {}
    local id = tonumber(b.id or req.query.id) or 0
    if id <= 0 then return Response.json({ ok = false, error = "Group id is required" }, 400) end
    local group = find_group(id)
    if not group then return Response.json({ ok = false, error = "Unknown group" }, 404) end
    local lacks = self:_rbac_lacks(role_keys(find_roles(group.role_ids) or {}))
    if lacks then return lacks end
    Permissions.delete_group(id)
    return Response.json({ ok = true, deleted = true })
  end
  return Response.json({ ok = false, error = "Method Not Allowed" }, 405)
end

function M:_api_rbac_inspect(req)
  if req.method ~= "GET" then return Response.json({ ok = false, error = "Method Not Allowed" }, 405) end
  local uid_s = str.trim(req.query.userId or "")
  if uid_s == "" then return Response.json({ ok = false, error = "Specify userId" }, 400) end
  local uid = tonumber(uid_s) or uid_s
  local user = { id = uid }
  if self:_has_db_users() then
    local cfg = Auth.config()
    local row = Db.table(cfg.table, cfg.connection):where(cfg.id_column, uid):first()
    if row then user = self:_normalize_user(row) end
  end
  local info = Permissions.inspect_user(user)
  local payload = {
    ok = true,
    user = user,
    roles = json.array(info.direct_roles),
    groups = json.array(info.groups),
    effective = json.array(info.effective_permissions),
  }
  local check_key = str.trim(req.query.check or "")
  if check_key ~= "" then
    payload.check = { key = check_key, allowed = Permissions.allowed(check_key, user) }
  end
  return Response.json(payload)
end

function M:handle(req, raw_peer)
  local sub = req.path:sub(#self.prefix + 1)
  local is_api = str.starts_with(sub, "/api/")

  local herr = self:_host_error(req)
  if herr then return with_security_headers(herr) end

  local is_loopback_mode = self.allow_loopback_dev and self.guard == nil and self.ability == nil and self.authenticate == nil and not M.has_env_credentials()
  if is_loopback_mode and not is_local(req, raw_peer) then
    return with_security_headers(Response.json({ ok = false, error = "Lyn Admin is restricted to localhost in dev mode" }, 403))
  end

  if sub == "/login" then
    if req.method ~= "GET" and req.method ~= "HEAD" then
      return with_security_headers(Response.json({ error = "Method Not Allowed" }, 405))
    end
    self.project:boot()
    local body = req.method == "HEAD" and "" or self:_render_login(req, raw_peer)
    return with_security_headers(Response.html(body, 200))
  end

  if sub == "/api/login" or sub == "/api/logout" or sub == "/api/dev-login" then
    local cerr = self:_require_admin_call(req)
    if cerr then return with_security_headers(cerr) end
    if sub == "/api/login" then return with_security_headers(self:_api_login(req))
    elseif sub == "/api/dev-login" then return with_security_headers(self:_api_dev_login(req, raw_peer))
    else return with_security_headers(self:_api_logout(req)) end
  end

  local aerr = self:_access_error(req, is_api, raw_peer)
  if aerr then return with_security_headers(aerr) end

  if sub == "" or sub == "/" then
    if req.method ~= "GET" and req.method ~= "HEAD" then
      return with_security_headers(Response.json({ error = "Method Not Allowed" }, 405))
    end
    local body = req.method == "HEAD" and "" or self:_render_main()
    return with_security_headers(Response.html(body, 200))
  end

  if is_api then
    local cerr = self:_require_admin_call(req)
    if cerr then return with_security_headers(cerr) end
    local action = sub:sub(6)
    local ok, res = pcall(function()
      if action == "rbac" or str.starts_with(action, "rbac/") then
        local refused = self:_rbac_refusal()
        if refused then return refused end
      end
      if action == "schema" then return self:_api_schema()
      elseif action == "invoke" then return self:_api_invoke(req)
      elseif action == "rbac" then return self:_api_rbac_state(req)
      elseif action == "rbac/permissions" then return self:_api_rbac_permissions(req)
      elseif action == "rbac/roles" then return self:_api_rbac_roles(req)
      elseif action == "rbac/groups" then return self:_api_rbac_groups(req)
      elseif action == "rbac/inspect" then return self:_api_rbac_inspect(req)
      end
      return Response.json({ ok = false, error = "Unknown admin API endpoint" }, 404)
    end)
    if not ok then
      -- H-02: error details only in dev; logged server-side otherwise
      ServerRegistry.report(res, "admin api " .. tostring(action))
      local msg = (self.allow_loopback_dev or ServerRegistry.is_debug()) and tostring(res) or "Internal Server Error"
      return with_security_headers(Response.json({ ok = false, error = msg }, 500))
    end
    return with_security_headers(res)
  end

  return with_security_headers(Response.text("Not Found", 404))
end

return M
