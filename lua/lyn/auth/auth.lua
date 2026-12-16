-- Full-stack Authentication, PBKDF2 passwords, HMAC bearer tokens + revocation,
-- authorization gates, RBAC delegation, and Studio impersonation.
local crypto = require("lyn.util.crypto")
local json = require("lyn.util.json")
local Session = require("lyn.auth.session")
local TokenRevocations = require("lyn.auth.token_revocations")
local RpcError = require("lyn.runtime.rpc_error")
local Env = require("lyn.config.env")

local M = {}

local config = {
  table = "users",
  id_column = "id",
  identity_column = "email",
  password_column = "password_hash",
  connection = "default",
  login_redirect = "/login",
  loader = nil,
  token_secret = nil,
  revocations = nil,
  pbkdf2_iterations = tonumber(Env.get("LYN_PBKDF2_ITERATIONS")) or 20000,
}

local gates = {}
local cached_user = nil
local cache_loaded = false
local stateless_user = nil
local propagated_user = nil
local dummy_hash = nil

local function get_dummy_hash()
  if not dummy_hash then
    dummy_hash = crypto.password_hash("lyn-dummy-constant-time-secret", config.pbkdf2_iterations)
  end
  return dummy_hash
end

local function get_token_secret()
  if config.token_secret and #config.token_secret >= 16 then return config.token_secret end
  local env_key = Env.get("APP_KEY") or Env.get("LYN_APP_KEY")
  if env_key and #env_key >= 16 then return env_key end
  config.token_secret = crypto.random_hex(32)
  return config.token_secret
end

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
  if opts.token_secret ~= nil then config.token_secret = opts.token_secret end
  if opts.revocations ~= nil then config.revocations = opts.revocations end
  if opts.pbkdf2_iterations then config.pbkdf2_iterations = tonumber(opts.pbkdf2_iterations) or 20000 end
end

function M.config()
  return config
end

function M.login_redirect()
  return config.login_redirect
end

function M.hash(password)
  return crypto.password_hash(password, config.pbkdf2_iterations)
end

function M.verify(password, stored_hash)
  if type(stored_hash) ~= "string" or stored_hash == "" then return false end
  return crypto.password_verify(password, stored_hash)
end

function M.needs_rehash(stored_hash)
  return crypto.password_needs_rehash(stored_hash, config.pbkdf2_iterations)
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

function M.attempt(identity, password)
  local Db = require("lyn.db.db")
  if not Db.has(config.connection) then return nil end
  local row = Db.table(config.table, config.connection)
    :where(config.identity_column, identity)
    :first()
  if not row then
    -- Constant-time dummy verify prevents user-enumeration timing attacks
    M.verify(tostring(password or ""), get_dummy_hash())
    return nil
  end
  local stored = row[config.password_column]
  if not M.verify(tostring(password or ""), stored) then
    return nil
  end
  if M.needs_rehash(stored) then
    local fresh = M.hash(tostring(password))
    pcall(function()
      Db.table(config.table, config.connection)
        :where(config.id_column, row[config.id_column])
        :update({ [config.password_column] = fresh })
    end)
    row[config.password_column] = fresh
  end
  M.login(row)
  return row
end

function M.login(user_or_id)
  local id = type(user_or_id) == "table" and user_or_id[config.id_column] or user_or_id
  if id == nil then error("Auth.login requires a user id or row with '" .. config.id_column .. "'") end
  Session.regenerate()
  Session.put("_auth_id", id)
  Session.forget("_auth_impersonator")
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
  Session.forget("_auth_impersonator")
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
  local id = Session.get("_auth_id")
  cache_loaded = true
  if id == nil then
    cached_user = nil
    return nil
  end
  cached_user = load_user_by_id(id)
  return cached_user
end

function M.id()
  if propagated_user ~= nil then
    return type(propagated_user) == "table" and propagated_user[config.id_column] or propagated_user
  end
  if stateless_user ~= nil then
    return type(stateless_user) == "table" and stateless_user[config.id_column] or stateless_user
  end
  return Session.get("_auth_id")
end

function M.check()
  return M.user() ~= nil
end

function M.guest()
  return M.user() == nil
end

-- Bearer token: base64url(payload_json) .. "." .. base64url(hmac_sha256)
function M.issue_token(user_or_id, opts)
  opts = opts or {}
  local id = type(user_or_id) == "table" and user_or_id[config.id_column] or user_or_id
  local now = os.time()
  local ttl = tonumber(opts.ttl) or 86400
  local payload = {
    sub = id,
    jti = opts.jti or crypto.uuid4(),
    iat = now,
    exp = now + ttl,
  }
  if opts.claims then
    for k, v in pairs(opts.claims) do
      if payload[k] == nil then payload[k] = v end
    end
  end
  local body = crypto.base64url_encode(json.encode(payload))
  local sig = crypto.base64url_encode(crypto.hmac_sha256_raw(get_token_secret(), body))
  return body .. "." .. sig, payload
end

function M.verify_token(token)
  if type(token) ~= "string" then return nil, "Missing token" end
  local body, sig = token:match("^([A-Za-z0-9_%-]+)%.([A-Za-z0-9_%-]+)$")
  if not body or not sig then return nil, "Malformed token" end
  local expected = crypto.base64url_encode(crypto.hmac_sha256_raw(get_token_secret(), body))
  if not crypto.timing_safe_equal(sig, expected) then
    return nil, "Invalid signature"
  end
  local decoded, derr = crypto.base64url_decode(body)
  if not decoded then return nil, derr or "Invalid encoding" end
  local claims, jerr = json.decode(decoded)
  if jerr or type(claims) ~= "table" then return nil, "Invalid claims" end
  if claims.exp and claims.exp < os.time() then
    return nil, "Token expired"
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

function M.revoke_token(token_or_jti, expires_at)
  local rev = get_revocations()
  local claims = M.verify_token(token_or_jti)
  if claims and claims.jti then
    rev:revoke(claims.jti, claims.exp)
    return true
  end
  rev:revoke(token_or_jti, expires_at)
  return true
end

function M.revoke_user_tokens(user_id)
  get_revocations():revoke_user(user_id, os.time())
end

function M.use_stateless_token(req)
  local token = req and req:bearer_token()
  if not token then return nil end
  local claims = M.verify_token(token)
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

function M.can(ability, ...)
  local user = M.user()
  if not user then return false end
  if gates[ability] then
    return gates[ability](user, ...) == true
  end
  -- Fallback to granular RBAC Permissions
  local Permissions = require("lyn.permissions")
  return Permissions.allowed(ability, user)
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

-- Studio dev impersonation
function M.impersonate(user_or_id)
  local target_id = type(user_or_id) == "table" and user_or_id[config.id_column] or user_or_id
  local orig_id = Session.get("_auth_impersonator") or Session.get("_auth_id") or "__guest__"
  Session.put("_auth_impersonator", orig_id)
  Session.put("_auth_id", target_id)
  cached_user = type(user_or_id) == "table" and user_or_id or nil
  cache_loaded = cached_user ~= nil
  return M.user()
end

function M.stop_impersonating()
  local orig = Session.get("_auth_impersonator")
  if orig == nil then return false end
  Session.forget("_auth_impersonator")
  if orig == "__guest__" then
    Session.forget("_auth_id")
  else
    Session.put("_auth_id", orig)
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

function M.impersonatable_accounts(limit)
  local Db = require("lyn.db.db")
  if not Db.has(config.connection) then return {} end
  local ok, rows = pcall(function()
    return Db.table(config.table, config.connection):limit(limit or 50):get()
  end)
  if not ok or type(rows) ~= "table" then return {} end
  local safe = {}
  for _, r in ipairs(rows) do
    local item = {}
    for k, v in pairs(r) do
      if k ~= config.password_column and not k:lower():find("password", 1, true) and not k:lower():find("secret", 1, true) then
        item[k] = v
      end
    end
    safe[#safe + 1] = item
  end
  return safe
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
    token_secret = nil,
    revocations = nil,
    pbkdf2_iterations = tonumber(Env.get("LYN_PBKDF2_ITERATIONS")) or 20000,
  }
end

return M
