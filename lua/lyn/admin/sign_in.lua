-- Signing in to the Admin Console: with an authenticator of the app's own, LYN_ADMIN_* in .env, or an account of the
-- users table; and, for the developer on their own computer, with a click. Who is signed in is kept in the session
-- with a mark of what it was based on: the sign-in ends when that no longer holds.
local Auth = require("lyn.auth.auth")
local Db = require("lyn.db.db")
local Env = require("lyn.config.env")
local JsonBody = require("lyn.http.json_body")
local LocalVisitor = require("lyn.http.local_visitor")
local Permissions = require("lyn.permissions")
local RateLimiter = require("lyn.auth.rate_limiter")
local Response = require("lyn.http.response")
local Schema = require("lyn.db.schema")
local Security = require("lyn.http.security")
local Session = require("lyn.auth.session")
local Signing = require("lyn.auth.signing")
local crypto = require("lyn.util.crypto")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}
M.__index = M

-- Attempts at signing in per address, whatever the account: signing in to an account of one's own doesn't buy more
-- guesses at another's
M.MAX_LOGINS_PER_ADDRESS = 10 -- per minute
-- Attempts at one account from all addresses together: guessing spread over many addresses stops here. This could be
-- used to lock the account's owner out, so it doesn't count on a device they signed in from before (a signed cookie):
-- there the account has a limit of its own.
M.MAX_LOGINS_PER_ACCOUNT = 20 -- per 5 minutes
M.MAX_LOGINS_PER_DEVICE = 10 -- per 5 minutes
M.DEVICE_DAYS = 30
local DEVICE_COOKIE = "lyn_admin_device"

local USER_KEY = "_lyn_admin_auth"
local MARK_KEY = "_lyn_admin_via"

-- Values of an account's `role` that make it an administrator's
M.ADMIN_ROLES = { "admin", "super", "superadmin", "super_admin", "owner" }
local IS_ADMIN_ROLE = {}
for _, role in ipairs(M.ADMIN_ROLES) do IS_ADMIN_ROLE[role] = true end

function M.is_admin_role(role)
  return type(role) == "string" and IS_ADMIN_ROLE[str.trim(role):lower()] == true
end

-- An account with such a role, with every permission, or with the "admin" ability
function M.is_administrator(user)
  return type(user) == "table" and (M.is_admin_role(user.role) or Permissions.allowed("*", user) or Auth.user_can(user, "admin"))
end

local function setting(name)
  for _, v in ipairs({ Env.get(name) or "", fs.getenv(name) or "" }) do
    if type(v) == "string" and str.trim(v) ~= "" then return str.trim(v) end
  end
  return nil
end

function M.has_env_credentials()
  return setting("LYN_ADMIN_PASSWORD_HASH") ~= nil or setting("LYN_ADMIN_PASSWORD") ~= nil
end

-- panel: the AdminPanel whose options (guard, ability, authenticate, ...) say who may come in
function M.new(panel)
  return setmetatable({ panel = panel }, M)
end

local Unreachable = {
  __tostring = function(e) return "The database with the app's accounts can't be read: " .. tostring(e.cause) end,
}

-- What visitors are told while the accounts can't be read; the reason itself is in the log
M.UNREACHABLE = "The database can't be reached, so Lyn can't check whether this console asks for a sign-in. "
  .. "The server's terminal or log has the details."

function M.is_unreachable(err) return getmetatable(err) == Unreachable end

-- Whether the app has accounts. Raises an error (is_unreachable) while that can't be told: "no" would open the console.
function M.has_users_table()
  local cfg = Auth.config()
  if not Db.has(cfg.connection) then return false end
  local ok, found = pcall(Schema.has_table, cfg.table, cfg.connection)
  if not ok then error(setmetatable({ cause = found }, Unreachable), 0) end
  return found
end

-- The same where nothing opens for a "no"
local function has_readable_accounts()
  local ok, found = pcall(M.has_users_table)
  return ok and found
end

-- The app says who may come in: a guard, an ability, an authenticator, or LYN_ADMIN_PASSWORD(_HASH)
function M:is_configured()
  return self.panel:has_access_rule() or M.has_env_credentials()
end

-- Accounts that aren't rows of the users table: signing in and staying signed in don't read it
function M:has_own_accounts()
  return self.panel.authenticate ~= nil or M.has_env_credentials() or Auth.config().loader ~= nil
end

function M:is_available()
  return self.panel.authenticate ~= nil or M.has_env_credentials() or has_readable_accounts()
end

function M:is_required()
  local panel = self.panel
  if panel.require_login ~= nil then return panel.require_login end
  return panel.ability ~= nil or panel.authenticate ~= nil or M.has_env_credentials() or M.has_users_table()
end

-- Only the users table says who may come in: any of the app's users would do, so a role is asked for
function M:needs_administrator()
  return not self:is_configured() and M.has_users_table()
end

local function text(v)
  if type(v) == "number" then return json.encode_number(v) end
  return type(v) == "string" and v or nil
end

-- The fields of an account the console shows
function M.summary(user)
  if type(user) ~= "table" then return nil end
  local id = Auth.id_of(user)
  if id == nil then id = user.id end -- (an authenticator's own, or an account that is ready to show)
  return { id = (type(id) == "number" or type(id) == "string") and id or nil,
    name = text(user.name) or text(user.fullName) or text(user.email), email = text(user.email), role = text(user.role) }
end

function M.to_json(user)
  return user and json.row({ "id", "name", "email", "role" }, { id = user.id, name = user.name, email = user.email, role = user.role })
    or json.null
end

-- ---------------------------------------------------------------------------------------------------------------
-- What a sign-in is based on
-- ---------------------------------------------------------------------------------------------------------------

local function env_mark()
  return "env:" .. Signing.mac("admin-env-login", table.concat({
    setting("LYN_ADMIN_EMAIL") or "", setting("LYN_ADMIN_USER") or "",
    setting("LYN_ADMIN_PASSWORD_HASH") or setting("LYN_ADMIN_PASSWORD") or "",
  }, "\n"))
end

local function row_of(id)
  local cfg = Auth.config()
  if id == nil or not M.has_users_table() then return nil end
  return Db.table(cfg.table, cfg.connection):where(cfg.id_column, id):first()
end

local function same_id(a, b) return a ~= nil and b ~= nil and text(a) == text(b) end

-- Whether the app has this account signed in, or is trying another one out for it (impersonation)
local function is_signed_in(id) return same_id(id, Auth.id()) or same_id(id, Auth.impersonator_id()) end

function M:_holds(user, mark, req, raw_peer)
  if mark == "quick" then
    if not self:quick_allowed(req, raw_peer) then return false end
    M.has_users_table() -- (an account that can't be looked up isn't one that is gone)
    local account = Auth.find_account(user.id)
    return account ~= nil and M.is_admin_role(account.role)
  elseif mark == "custom" then
    return self.panel.authenticate ~= nil
  elseif mark == "custom-account" then
    return self.panel.authenticate ~= nil and is_signed_in(user.id)
  elseif mark:sub(1, 4) == "env:" then
    return M.has_env_credentials() and crypto.timing_safe_equal(mark, env_mark())
  elseif mark:sub(1, 8) == "account:" then
    if self.panel.authenticate ~= nil or M.has_env_credentials() then return false end
    local row = row_of(user.id)
    local now = row and Auth.fingerprint(row)
    return now ~= nil and crypto.timing_safe_equal(mark, "account:" .. now) and is_signed_in(user.id)
      and (not self:needs_administrator() or M.is_administrator(row))
  end
  return false
end

-- Who is signed in to the console, or nil
function M:user(req, raw_peer)
  local user, mark = Session.get(USER_KEY), Session.get(MARK_KEY)
  if type(user) ~= "table" then return nil end
  if type(mark) == "string" and self:_holds(user, mark, req, raw_peer) then return user, mark end
  -- Nobody gave a password for a quick sign-in: the app's session, which it started, ends with it
  if mark == "quick" then Auth.logout() end
  Session.forget(USER_KEY)
  Session.forget(MARK_KEY)
  return nil
end

local function remember(user, mark)
  Session.regenerate()
  Session.put(USER_KEY, user)
  Session.put(MARK_KEY, mark)
end

-- ---------------------------------------------------------------------------------------------------------------
-- With a password
-- ---------------------------------------------------------------------------------------------------------------

local function refuse(status, message, headers)
  return Response.json({ ok = false, error = message }, status, headers)
end

local function too_many(bucket)
  local retry = RateLimiter.available_in(bucket)
  return refuse(429, "Too many login attempts. Try again in " .. retry .. "s.", { ["Retry-After"] = tostring(retry) })
end

local function account_ref(identity) return Signing.mac("admin-device-account", identity:lower()) end

-- The device a cookie names, when it is for this account
local function known_device(req, identity)
  local token = req:cookie(DEVICE_COOKIE)
  if type(token) ~= "string" or token == "" or #token > 512 then return nil end
  local claims = Signing.verify("admin-device", token)
  if type(claims) ~= "table" or claims.a ~= account_ref(identity) or type(claims.d) ~= "string" then return nil end
  return claims.d:match("^%x+$") and #claims.d <= 64 and claims.d or nil
end

-- By the identity column (an email address: lowercased, then as it was typed), then by `username`
local function find_row(identity)
  if identity:find("%z") then return nil end -- (no value in a database)
  local cfg = Auth.config()
  local has = {}
  for _, c in ipairs(Schema.columns(cfg.table, cfg.connection)) do has[c.name] = true end
  local tried = {}
  for _, try in ipairs({ { cfg.identity_column, identity:lower() }, { cfg.identity_column, identity },
    { "email", identity:lower() }, { "username", identity } }) do
    local column, value = try[1], try[2]
    local key = tostring(column) .. "\n" .. value
    if has[column] and not tried[key] then
      tried[key] = true
      local row = Db.table(cfg.table, cfg.connection):where(column, value):first()
      if row then return row end
    end
  end
  return nil
end

local function check_env(identity, password)
  local email, name = setting("LYN_ADMIN_EMAIL"), setting("LYN_ADMIN_USER")
  local known = false
  for _, allowed in ipairs({ email or false, name or false, not (email or name) and "admin" }) do
    if allowed and crypto.timing_safe_equal(allowed:lower(), identity:lower()) then known = true end
  end
  local hash = setting("LYN_ADMIN_PASSWORD_HASH")
  local right
  if hash then right = Auth.verify(password, hash) else right = crypto.timing_safe_equal(setting("LYN_ADMIN_PASSWORD"), password) end
  return known and right and { id = "env-admin", name = name or email or "admin", email = email or name or "admin", role = "admin" } or nil
end

local WRONG = "Invalid email/username or password."

-- Who `identity` and `password` sign in: { user, mark, row = the account to sign in to the app too, may }, or nil and
-- the refusal
function M:_verify(identity, password, req)
  local panel = self.panel
  if panel.authenticate then
    local found = panel.authenticate(identity, password, req)
    if found == true then
      return { user = { id = identity, name = identity, email = identity, role = "admin" }, mark = "custom" }
    end
    if type(found) ~= "table" then return nil, refuse(401, WRONG) end
    return { user = M.summary(found), mark = "custom", row = found[Auth.config().id_column] ~= nil and found or nil }
  elseif M.has_env_credentials() then
    local user = check_env(identity, password)
    if not user then return nil, refuse(401, WRONG) end
    return { user = user, mark = env_mark() }
  elseif M.has_users_table() then
    local row = find_row(identity)
    if not Auth.check_password(row, password) then return nil, refuse(401, WRONG) end
    return { user = M.summary(row), mark = "account:" .. Auth.fingerprint(row), row = row }
  end
  return nil, refuse(400, "No authentication backend configured. Connect a database with a users table, set LYN_ADMIN_PASSWORD, "
    .. "or pass authenticate = ... to app:admin().")
end

function M:login(req)
  if req.method ~= "POST" then return refuse(405, "Method Not Allowed", { Allow = "POST" }) end
  local by_address = "lyn_admin_login:" .. Security.limit_key(req.ip or "127.0.0.1")
  if not RateLimiter.attempt(by_address, M.MAX_LOGINS_PER_ADDRESS, 60) then return too_many(by_address) end

  local body = JsonBody.of(req)
  local identity = str.trim(body:text(body:has("email") and "email" or "username"))
  local password = body:text("password")
  if identity == "" or password == "" then return refuse(422, "Email/username and password are required.") end

  local device = known_device(req, identity)
  local by_account = device and ("lyn_admin_login_device:" .. account_ref(identity) .. ":" .. device)
    or ("lyn_admin_login_account:" .. account_ref(identity))
  if not RateLimiter.attempt(by_account, device and M.MAX_LOGINS_PER_DEVICE or M.MAX_LOGINS_PER_ACCOUNT, 300) then
    return too_many(by_account)
  end

  self.panel.project:boot()
  local found, refusal = self:_verify(identity, password, req)
  if not found then return refusal end
  -- (before anything is signed in: a refusal leaves the session as it was)
  if self:needs_administrator() and not M.is_administrator(found.row) then
    return refuse(403, "This account isn't an administrator's (a role of " .. table.concat(M.ADMIN_ROLES, ", ")
      .. "). To let others in, pass ability = ... to app:admin().")
  end
  local ability = self.panel.ability
  if ability and not Auth.user_can(found.row, ability) then
    return refuse(403, "Account does not have the required '" .. ability .. "' permission.")
  end

  if found.row then
    Auth.login(found.row)
    Auth.clear_cache()
    if found.mark == "custom" and Auth.check() then found.mark = "custom-account" end
  end
  remember(found.user, found.mark)
  RateLimiter.clear(by_account)
  local token = Signing.sign("admin-device", {
    a = account_ref(identity), d = device or crypto.random_hex(16), exp = os.time() + M.DEVICE_DAYS * 86400,
  })
  return Response.json({ ok = true, user = M.to_json(found.user) }):with_cookie(DEVICE_COOKIE, token, {
    path = self.panel.prefix, max_age = M.DEVICE_DAYS * 86400, same_site = "Strict", secure = Session.is_secure(req),
  })
end

function M:logout(req)
  if req.method ~= "POST" then return refuse(405, "Method Not Allowed", { Allow = "POST" }) end
  Session.forget(USER_KEY)
  Session.forget(MARK_KEY)
  Auth.logout()
  return Response.json({ ok = true })
end

-- ---------------------------------------------------------------------------------------------------------------
-- Without one, for the developer on the computer the app runs on
-- ---------------------------------------------------------------------------------------------------------------

-- Only in development, while nothing says who may come in. The address alone doesn't show who asks: a tunnel or proxy
-- on this computer connects from 127.0.0.1 too, for visitors from anywhere. So no header may tell of a visitor
-- elsewhere, and the name asked for must be this computer's (one that is merely allowed can be the tunnel's).
function M:_is_developer(req, raw_peer)
  return self.panel.allow_loopback_dev and not self:is_configured() and not Env.is_production()
    and LocalVisitor.is_local_request(req, raw_peer)
end

function M:quick_allowed(req, raw_peer)
  return self:_is_developer(req, raw_peer) and LocalVisitor.asks_for_this_computer(req)
end

-- The developer, but at a name such as myapp.test: the quick sign-in works for them at localhost
function M:open_at_localhost(req, raw_peer)
  return self:_is_developer(req, raw_peer) and not LocalVisitor.asks_for_this_computer(req) and has_readable_accounts()
end

-- The administrators' accounts the sign-in page offers
function M:quick_accounts(req, raw_peer)
  local out = {}
  if not self:quick_allowed(req, raw_peer) then return out end
  local ok, accounts = pcall(Auth.impersonatable_accounts, 50)
  for _, account in ipairs(ok and accounts or {}) do
    if M.is_admin_role(account.role) and account.id ~= nil then out[#out + 1] = account end
  end
  return out
end

function M:quick_login(req, raw_peer)
  if req.method ~= "POST" then return refuse(405, "Method Not Allowed", { Allow = "POST" }) end
  if not self:quick_allowed(req, raw_peer) then
    return refuse(403, "Quick admin picker is only available on localhost in development")
  end
  local id = JsonBody.of(req):id()
  if id == nil then return refuse(422, "Specify an admin account id") end
  self.panel.project:boot()
  for _, account in ipairs(self:quick_accounts(req, raw_peer)) do
    if same_id(account.id, id) then
      Auth.login(account.id)
      local user = M.summary(account)
      remember(user, "quick")
      return Response.json({ ok = true, user = M.to_json(user) })
    end
  end
  return refuse(403, "Admin account not found or does not have an admin role")
end

return M
