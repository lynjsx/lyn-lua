-- Service-to-service HMAC-SHA256 JWT authentication for --split microservice mesh.
local crypto = require("lyn.util.crypto")
local json = require("lyn.util.json")
local Env = require("lyn.config.env")

local M = {}

local secret_override = nil
local seen_jti = {} -- replay protection table: jti -> exp

function M.configure(secret)
  secret_override = secret
end

function M.secret()
  local sec = nil
  if secret_override and #secret_override >= 16 then sec = secret_override end
  if not sec then
    local env_s = Env.raw("LYN_SERVICE_SECRET")
    if env_s and #env_s >= 16 then sec = env_s end
  end
  -- H-03/H-18: production needs a 32-byte service secret
  if sec and Env.is_production() then Env.check_secret(sec, "LYN_SERVICE_SECRET") end
  return sec
end

-- H-18: the token covers the request, not just its claims: "bh" = sha256(METHOD \n path \n body).
function M.request_hash(method, path, body)
  return crypto.sha256(tostring(method or "POST"):upper() .. "\n" .. tostring(path or "/") .. "\n" .. tostring(body or ""))
end

function M.keygen()
  return crypto.random_hex(32)
end

function M.issue(opts)
  opts = opts or {}
  local sec = opts.secret or M.secret()
  if not sec then error("LYN_SERVICE_SECRET is not configured") end
  local now = os.time()
  local claims = {
    iss = opts.issuer or "gateway",
    aud = opts.audience or "*",
    jti = opts.jti or crypto.uuid4(),
    iat = now,
    exp = now + (tonumber(opts.ttl) or 30),
    user = opts.user,
  }
  if opts.method or opts.path or opts.body then
    claims.bh = M.request_hash(opts.method, opts.path, opts.body)
  end
  local header = crypto.base64url_encode(json.encode({ alg = "HS256", typ = "JWT" }))
  local payload = crypto.base64url_encode(json.encode(claims))
  local input = header .. "." .. payload
  local sig = crypto.base64url_encode(crypto.hmac_sha256_raw(sec, input))
  return input .. "." .. sig, claims
end

function M.verify(token, opts)
  opts = opts or {}
  local sec = opts.secret or M.secret()
  if not sec then return false, "Service secret not configured" end
  if type(token) ~= "string" then return false, "Missing service token" end
  local h, p, s = token:match("^([A-Za-z0-9_%-]+)%.([A-Za-z0-9_%-]+)%.([A-Za-z0-9_%-]+)$")
  if not h or not p or not s then return false, "Malformed service token" end
  local expected = crypto.base64url_encode(crypto.hmac_sha256_raw(sec, h .. "." .. p))
  if not crypto.timing_safe_equal(s, expected) then
    return false, "Invalid service token signature"
  end
  local raw = crypto.base64url_decode(p)
  if not raw then return false, "Invalid token encoding" end
  local claims, err = json.decode(raw)
  if err or type(claims) ~= "table" then return false, "Invalid token claims" end
  local now = os.time()
  if not claims.exp or claims.exp < now then
    return false, "Service token expired"
  end
  if opts.audience and claims.aud ~= "*" and claims.aud ~= opts.audience then
    return false, "Service token audience mismatch"
  end
  if opts.request_hash and claims.bh ~= opts.request_hash then
    return false, "Service token does not match this request (method, path or body changed)"
  end
  if claims.jti then
    -- Prune expired replay cache entries
    for k, exp in pairs(seen_jti) do
      if exp < now then seen_jti[k] = nil end
    end
    if seen_jti[claims.jti] then
      return false, "Service token replay detected"
    end
    seen_jti[claims.jti] = claims.exp
  end
  return true, claims
end

function M.verify_request(req, opts)
  local tok = req and req:bearer_token()
  if not tok then return false, "Missing Authorization: Bearer token" end
  opts = opts or {}
  if not opts.audience then
    local Mesh = require("lyn.service.mesh")
    if Mesh.self_name() then opts.audience = Mesh.self_name() end
  end
  if opts.request_hash == nil then
    opts.request_hash = M.request_hash(req.method, req.path, req.body)
  end
  return M.verify(tok, opts)
end

function M.reset()
  secret_override = nil
  seen_jti = {}
end

return M
