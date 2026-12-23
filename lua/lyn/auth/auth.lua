-- Full-stack Authentication, PBKDF2 passwords, HMAC bearer tokens + revocation,
-- authorization gates, RBAC delegation, and Studio impersonation.
local crypto = require("lyn.util.crypto")
local json = require("lyn.util.json")
local Session = require("lyn.auth.session")
local TokenRevocations = require("lyn.auth.token_revocations")
local RpcError = require("lyn.runtime.rpc_error")
local Env = require("lyn.config.env")
local Signing = require("lyn.auth.signing")

local M = {}

local config = {
  table = "users",
  id_column = "id",
  identity_column = "email",
  password_column = "password_hash",
  connection = "default",
  login_redirect = "/login",
  loader = nil,
  accounts_resolver = nil, -- function(limit) -> the accounts Studio can switch to (default: the users table)
  token_secret = nil,
  revocations = nil,
  pbkdf2_iterations = nil, -- Auth.configure's value, else LYN_PBKDF2_ITERATIONS (read at each hash), else the default
}

local gates = {}
local cached_user = nil
local cache_loaded = false
local stateless_user = nil
local propagated_user = nil
local dummy_hash = nil

-- Read when a password is hashed, not when this module loads, so LYN_PBKDF2_ITERATIONS from .env counts.
local function pbkdf2_iterations()
  return config.pbkdf2_iterations or tonumber(Env.get("LYN_PBKDF2_ITERATIONS")) or crypto.DEFAULT_PBKDF2_ITERS
end
M.pbkdf2_iterations = pbkdf2_iterations

local function get_dummy_hash()
  if not dummy_hash then
    dummy_hash = crypto.password_hash("lyn-dummy-constant-time-secret", pbkdf2_iterations())
  end
  return dummy_hash
end

-- API bearer tokens use the "api" purpose (H-17): a Live token, OAuth state or session signature never verifies here.
local TOKEN_PURPOSE = "api"

-- The type a sign-in token has. Tokens for something else (a password reset, an e-mail confirmation) name their own.
M.TOKEN_ACCESS = "access"
-- How many seconds the clocks of two servers may differ, unless verify_token is given another `leeway`.
M.CLOCK_LEEWAY = 30
local MAX_LEEWAY = 300 -- a revoked token stays revoked this long after its `exp`

local function get_revocations()
  if not config.revocations then
    config.revocations = TokenRevocations.new(nil)
  end
  return config.revocations
end

function M.configure(opts)
  opts = opts or {}
  if opts.table then config.table = opts.table end
  if opts.id_column then config.id_column = opts.id_column end
  if opts.identity_column then config.identity_column = opts.identity_column end
  if opts.password_column then config.password_column = opts.password_column end
  if opts.connection then config.connection = opts.connection end
  if opts.login_redirect then config.login_redirect = opts.login_redirect end
  if opts.loader ~= nil then config.loader = opts.loader end
  if opts.accounts_resolver ~= nil then config.accounts_resolver = opts.accounts_resolver end
  if opts.token_secret ~= nil then config.token_secret = opts.token_secret end
  if opts.revocations ~= nil then config.revocations = opts.revocations end
  if opts.pbkdf2_iterations then
    config.pbkdf2_iterations = tonumber(opts.pbkdf2_iterations) or crypto.DEFAULT_PBKDF2_ITERS
    dummy_hash = nil
  end
end

function M.config()
  return config
end

function M.login_redirect()
  return config.login_redirect
end

function M.hash(password)
  return crypto.password_hash(password, pbkdf2_iterations())
end

function M.verify(password, stored_hash)
  if type(stored_hash) ~= "string" or stored_hash == "" then return false end
  return crypto.password_verify(password, stored_hash)
end

function M.needs_rehash(stored_hash)
  return crypto.password_needs_rehash(stored_hash, pbkdf2_iterations())
end

local function load_user_by_id(id)
  if id == nil then return nil end
  if type(config.loader) == "function" then
    return config.loader(id)
  end
  local Db = require("lyn.db.db")
  if not Db.has(config.connection) then return nil end
  local ok, row = pcall(function()
    return Db.table(config.table, config.connection):where(config.id_column, id):first()
  end)
  return ok and row or nil
end

-- A keyed hash of the account's id and stored password hash. The session keeps it from sign-in on; when the password
-- changes (or is reset) it no longer matches and every session signed in before is out (H-53).
local function fingerprint(row)
  if type(row) ~= "table" then return nil end
  local stored = row[config.password_column]
  if type(stored) ~= "string" or stored == "" then return nil end
  return Signing.mac("auth-session", tostring(row[config.id_column]) .. "\n" .. stored)
end

M.fingerprint = fingerprint

local function put_fingerprint(key, row)
  local fp = fingerprint(row)
  if fp then Session.put(key, fp) else Session.forget(key) end
end

-- Columns that are secrets, whatever the table calls them.
local function is_secret_column(name)
  if name == config.password_column then return true end
  local low = tostring(name):lower()
  for _, word in ipairs({ "password", "passwd", "secret", "token", "api_key", "apikey", "private_key", "recovery_code" }) do
    if low:find(word, 1, true) then return true end
  end
  return false
end

-- A user row (or model) without its password hash and other secret columns, to show or to send to another service.
function M.public_row(user)
  if type(user) ~= "table" then return user end
  local src = type(user.to_table) == "function" and user:to_table() or user
  local out = {}
  for k, v in pairs(src) do
    if not is_secret_column(k) then out[k] = v end
  end
  return out
end

-- Whether `password` is this account's. Without an account, or for one without a password (social login), it takes the
-- same time: how long a refusal takes says nothing about who has an account.
function M.check_password(row, password)
  password = tostring(password or "")
  local stored = row and row[config.password_column]
  if type(stored) ~= "string" or stored == "" then
    M.verify(password, get_dummy_hash())
    return false
  end
  if not M.verify(password, stored) then return false end
  if M.needs_rehash(stored) then
    local fresh = M.hash(password)
    pcall(function()
      require("lyn.db.db").table(config.table, config.connection)
        :where(config.id_column, row[config.id_column])
        :update({ [config.password_column] = fresh })
    end)
    row[config.password_column] = fresh
  end
  return true
end

function M.attempt(identity, password)
  local Db = require("lyn.db.db")
  if not Db.has(config.connection) then return nil end
  -- From JSON these can be anything: only a name and a password are tried.
  if type(identity) ~= "string" and type(identity) ~= "number" then return nil end
  local row = Db.table(config.table, config.connection)
    :where(config.identity_column, identity)
    :first()
  if not M.check_password(row, password) then return nil end
  M.login(row)
  return row
end

function M.login(user_or_id)
  local id = type(user_or_id) == "table" and user_or_id[config.id_column] or user_or_id
  if id == nil then error("Auth.login requires a user id or row with '" .. config.id_column .. "'") end
  Session.regenerate()
  Session.put("_auth_id", id)
  put_fingerprint("_auth_fp", load_user_by_id(id))
  Session.forget("_auth_impersonator")
  Session.forget("_auth_impersonator_fp")
  stateless_user = nil
  propagated_user = nil
  if type(user_or_id) == "table" then
    cached_user = user_or_id
    cache_loaded = true
  else
    cached_user = nil
    cache_loaded = false
  end
end

function M.logout()
  Session.forget("_auth_id")
  Session.forget("_auth_fp")
  Session.forget("_auth_impersonator")
  Session.forget("_auth_impersonator_fp")
  Session.invalidate()
  cached_user = nil
  cache_loaded = false
  stateless_user = nil
  propagated_user = nil
end

function M.set_propagated_user(user)
  propagated_user = user
end

function M.clear_propagated_user()
  propagated_user = nil
end

function M.user()
  if propagated_user ~= nil then return propagated_user end
  if stateless_user ~= nil then return stateless_user end
  if cache_loaded then return cached_user end
  cache_loaded = true
  cached_user = nil
  -- An impersonated session (a dev tool) is worth nothing in production.
  if Session.get("_auth_impersonator") ~= nil and Env.is_production() then return nil end
  local id = Session.get("_auth_id")
  if id == nil then return nil end
  local row = load_user_by_id(id)
  local fp = Session.get("_auth_fp")
  if row ~= nil and fp ~= nil then
    local now = fingerprint(row)
    if not now or not crypto.timing_safe_equal(tostring(fp), now) then return nil end
  end
  cached_user = row
  return cached_user
end

function M.id()
  if propagated_user ~= nil then
    return type(propagated_user) == "table" and propagated_user[config.id_column] or propagated_user
  end
  if stateless_user ~= nil then
    return type(stateless_user) == "table" and stateless_user[config.id_column] or stateless_user
  end
  local id = Session.get("_auth_id")
  if id == nil then return nil end
  -- The id of a deleted account, or of a session signed in before a password change, is nobody's. Without a way to
  -- look accounts up (no loader, no database) the session's id is all there is.
  if type(config.loader) == "function" or require("lyn.db.db").has(config.connection) then
    return M.user() ~= nil and id or nil
  end
  if Session.get("_auth_impersonator") ~= nil and Env.is_production() then return nil end
  return id
end

function M.check()
  return M.user() ~= nil
end

function M.guest()
  return M.user() == nil
end

local function token_word(value, what)
  if value == nil then return nil end
  if type(value) ~= "string" or value == "" or #value > 255 then
    error("Auth: a token's " .. what .. " is a string of 1 to 255 characters", 3)
  end
  return value
end

-- Bearer token: base64url(payload_json) .. "." .. base64url(hmac_sha256)
-- opts: ttl (seconds, default a day), type (default "access": a sign-in), audience (who it is for), claims (more
-- fields), not_before (a Unix time), jti. `claims` can't set the fields the options set.
function M.issue_token(user_or_id, opts)
  opts = opts or {}
  local typ = token_word(opts.type, "type") or M.TOKEN_ACCESS
  local aud = token_word(opts.audience, "audience")
  local id = type(user_or_id) == "table" and user_or_id[config.id_column] or user_or_id
  local now = os.time()
  local ttl = tonumber(opts.ttl) or 86400
  local payload = {}
  for k, v in pairs(opts.claims or {}) do payload[k] = v end
  payload.sub = id
  payload.jti = opts.jti or crypto.uuid4()
  payload.iat = now
  payload.exp = now + ttl
  payload.typ = typ
  payload.aud = aud
  payload.nbf = opts.not_before and math.floor(tonumber(opts.not_before) or error("Auth: not_before is a Unix time", 2)) or nil
  payload.pur = nil
  local token, signed = Signing.sign(TOKEN_PURPOSE, payload, config.token_secret)
  return token, signed
end

-- The claims of a good token, or nil and the reason. opts: type (default "access"), audience, leeway (seconds,
-- at most 300). A token that names an audience is good only for that audience, and one of another type never is.
function M.verify_token(token, opts)
  opts = opts or {}
  local want_type = token_word(opts.type, "type") or M.TOKEN_ACCESS
  local want_aud = token_word(opts.audience, "audience")
  local leeway = math.min(MAX_LEEWAY, math.max(0, tonumber(opts.leeway) or M.CLOCK_LEEWAY))
  local claims, err = Signing.verify(TOKEN_PURPOSE, token, config.token_secret, leeway)
  if not claims then return nil, err end
  -- Tokens of builds before types existed have none: they were sign-ins.
  if (claims.typ == nil and M.TOKEN_ACCESS or claims.typ) ~= want_type then return nil, "Wrong token type" end
  if claims.aud ~= want_aud then return nil, "Wrong token audience" end
  if type(claims.exp) ~= "number" then return nil, "Token expired" end
  local now = os.time()
  for _, name in ipairs({ "nbf", "iat" }) do
    local at = claims[name]
    if at ~= nil and (type(at) ~= "number" or at - leeway > now) then return nil, "Token not valid yet" end
  end
  local rev = get_revocations()
  if claims.jti and rev:is_revoked(claims.jti) then
    return nil, "Token revoked"
  end
  if claims.sub ~= nil then
    local cutoff = rev:user_revoked_before(claims.sub)
    if cutoff and (claims.iat or 0) <= cutoff then
      return nil, "User tokens revoked"
    end
  end
  return claims, nil
end

-- Revokes a token of any type or audience (or a `jti` with its `exp`). Kept for MAX_LEEWAY seconds after `exp`,
-- so no leeway brings it back.
function M.revoke_token(token_or_jti, expires_at)
  local rev = get_revocations()
  local claims = Signing.verify(TOKEN_PURPOSE, token_or_jti, config.token_secret, MAX_LEEWAY)
  if claims and claims.jti then
    rev:revoke(claims.jti, (tonumber(claims.exp) or os.time()) + MAX_LEEWAY)
    return true
  end
  rev:revoke(token_or_jti, (tonumber(expires_at) or os.time() + 3600) + MAX_LEEWAY)
  return true
end

function M.revoke_user_tokens(user_id)
  get_revocations():revoke_user(user_id, os.time())
end

-- Signs the request in with its `Authorization: Bearer` token of type "access". opts: audience, leeway.
function M.use_stateless_token(req, opts)
  local token = req and req:bearer_token()
  if not token then return nil end
  opts = opts or {}
  local claims = M.verify_token(token, { audience = opts.audience, leeway = opts.leeway })
  if not claims or claims.sub == nil then return nil end
  local u = load_user_by_id(claims.sub)
  if u then stateless_user = u end
  return u, claims
end

function M.define_gate(ability, fn)
  gates[ability] = fn
end

function M.gates()
  return gates
end

-- What Auth.can() says of the user who is signed in, for any user
function M.user_can(user, ability, ...)
  if not user then return false end
  if gates[ability] then
    return gates[ability](user, ...) == true
  end
  -- Fallback to granular RBAC Permissions
  local Permissions = require("lyn.permissions")
  return Permissions.allowed(ability, user)
end

function M.can(ability, ...)
  return M.user_can(M.user(), ability, ...)
end

function M.authorize(ability, ...)
  if M.guest() then
    RpcError.raise("Unauthenticated", 401)
  end
  if ability and not M.can(ability, ...) then
    RpcError.raise("Forbidden: ability '" .. tostring(ability) .. "' denied", 403)
  end
  return M.user()
end

-- Studio dev impersonation: becomes another account in this session only. Refused in production.
function M.impersonate(user_or_id)
  if Env.is_production() then error("Auth.impersonate is a development tool: not available in production", 2) end
  local target_id = type(user_or_id) == "table" and user_or_id[config.id_column] or user_or_id
  local orig_id = Session.get("_auth_impersonator") or Session.get("_auth_id") or "__guest__"
  if Session.get("_auth_impersonator") == nil and Session.get("_auth_fp") ~= nil then
    Session.put("_auth_impersonator_fp", Session.get("_auth_fp"))
  end
  Session.put("_auth_impersonator", orig_id)
  Session.put("_auth_id", target_id)
  put_fingerprint("_auth_fp", load_user_by_id(target_id))
  cached_user = type(user_or_id) == "table" and user_or_id or nil
  cache_loaded = cached_user ~= nil
  return M.user()
end

function M.stop_impersonating()
  local orig = Session.get("_auth_impersonator")
  if orig == nil then return false end
  local orig_fp = Session.get("_auth_impersonator_fp")
  Session.forget("_auth_impersonator")
  Session.forget("_auth_impersonator_fp")
  Session.forget("_auth_fp")
  if orig == "__guest__" then
    Session.forget("_auth_id")
  else
    Session.put("_auth_id", orig)
    if orig_fp ~= nil then Session.put("_auth_fp", orig_fp) end
  end
  cached_user = nil
  cache_loaded = false
  return true
end

function M.is_impersonating()
  return Session.get("_auth_impersonator") ~= nil
end

function M.impersonator_id()
  local v = Session.get("_auth_impersonator")
  if v == "__guest__" then return nil end
  return v
end

-- What the id column (Auth.configure{ id_column = ... }) holds for a user: what roles, groups and jobs belong to. A
-- table may have a column "id" besides, which is another number. nil when there is none.
function M.id_of(user)
  if type(user) ~= "table" then return user end
  return user[config.id_column]
end

-- An account for the tools that list them: no secrets, and as its "id" what the id column holds, whatever its name
function M.account(row)
  if type(row) ~= "table" then return nil end
  local out = M.public_row(row)
  if row[config.id_column] ~= nil then out.id = row[config.id_column] end
  return out
end
local account = M.account

local function has_users_table()
  local Db = require("lyn.db.db")
  return Db.has(config.connection) and require("lyn.db.schema").has_table(config.table, config.connection)
end

-- The accounts Studio can switch to: those of accounts_resolver, or the first ones of the users table
function M.impersonatable_accounts(limit)
  limit = limit or 50
  local rows, own_table = {}, false
  if type(config.accounts_resolver) == "function" then
    rows = config.accounts_resolver(limit) or {}
  elseif has_users_table() then
    own_table = true
    rows = require("lyn.db.db").table(config.table, config.connection):order_by(config.id_column, "asc"):limit(limit):get()
  end
  local out = {}
  for _, row in ipairs(rows) do
    local found = #out < limit and account(row)
    -- (nobody can sign in as an account without an id)
    if found and found.id ~= nil and not (own_table and row[config.id_column] == nil) then out[#out + 1] = found end
  end
  return out
end

local function id_text(id) return type(id) == "number" and json.encode_number(id) or tostring(id) end

-- The account with this id or, without an id, this email address (no secrets in it); nil when there is none
function M.find_account(id, email)
  local own_table = type(config.accounts_resolver) ~= "function" and has_users_table()
  if own_table then
    local users = require("lyn.db.db").table(config.table, config.connection)
    if id ~= nil then
      local row = users:where(config.id_column, id):first()
      -- (SQLite takes "1.0" for the id 1)
      if row and id_text(row[config.id_column]) == id_text(id) then return account(row) end
    else
      for _, column in ipairs(require("lyn.db.schema").columns(config.table, config.connection)) do
        if column.name == "email" then
          local row = users:where("email", email):first()
          if row then return account(row) end
        end
      end
    end
  end
  for _, row in ipairs(M.impersonatable_accounts(own_table and 200 or math.huge)) do
    if id ~= nil and id_text(row.id) == id_text(id) then return row end
    if id == nil and type(row.email) == "string" and row.email:lower() == tostring(email):lower() then return row end
  end
  local row = id ~= nil and type(config.loader) == "function" and config.loader(id) or nil
  return type(row) == "table" and account(row) or nil
end

function M.clear_cache()
  cached_user = nil
  cache_loaded = false
  stateless_user = nil
  propagated_user = nil
end

function M.reset()
  M.clear_cache()
  gates = {}
  config = {
    table = "users",
    id_column = "id",
    identity_column = "email",
    password_column = "password_hash",
    connection = "default",
    login_redirect = "/login",
    loader = nil,
    accounts_resolver = nil,
    token_secret = nil,
    revocations = nil,
    pbkdf2_iterations = nil,
  }
  dummy_hash = nil
end

return M
