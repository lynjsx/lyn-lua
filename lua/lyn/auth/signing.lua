-- Application signing keys and purpose-bound signed tokens (H-03, H-17).
--
-- One base secret (APP_KEY / LYN_APP_KEY, or a secret passed to a module's configure()) is never used directly:
-- every purpose gets its own key, HMAC-SHA256(base, "lyn-key:" .. purpose). A token or MAC made for one purpose
-- (a session id, an API token, a Live hub token, OAuth state, a storage URL) therefore never verifies for another.
-- Signed tokens also carry the purpose in a "pur" claim, checked on verify.
--
-- Production refuses to sign without a base secret of at least Env.MIN_SECRET_BYTES (32) bytes. In development a
-- missing or short (< 16 bytes) secret falls back to one random key per process.
local crypto = require("lyn.util.crypto")
local json = require("lyn.util.json")
local Env = require("lyn.config.env")

local M = {}

M.MIN_DEV_SECRET_BYTES = 16

local process_key = nil
local derived = {} -- base .. "\0" .. purpose -> key

-- The base secret: `configured` (a module's own secret) or APP_KEY / LYN_APP_KEY.
function M.base_key(configured, what)
  what = what or "APP_KEY"
  local key = configured
  local source = what
  if type(key) ~= "string" or key == "" then
    key = Env.raw("APP_KEY") or Env.raw("LYN_APP_KEY")
    source = Env.raw("APP_KEY") and "APP_KEY" or "LYN_APP_KEY"
  end
  if type(key) ~= "string" or key == "" then key = nil end
  if Env.is_production() then
    if not key then
      error("APP_KEY is not set: production needs APP_KEY (at least " .. Env.MIN_SECRET_BYTES .. " random bytes)", 0)
    end
    Env.check_secret(key, source)
    return key
  end
  if key and #key >= M.MIN_DEV_SECRET_BYTES then return key end
  process_key = process_key or crypto.random_hex(32)
  return process_key
end

-- Refuse to boot in production without a strong APP_KEY (called from App.new).
function M.require_app_key()
  if Env.is_production() then M.base_key(nil) end
  return true
end

function M.key_for(purpose, configured)
  local base = M.base_key(configured)
  local id = base .. "\0" .. purpose
  local k = derived[id]
  if not k then
    k = crypto.hmac_sha256_raw(base, "lyn-key:" .. purpose)
    derived[id] = k
  end
  return k
end

-- base64url HMAC of `msg` under the purpose key.
function M.mac(purpose, msg, configured)
  return crypto.base64url_encode(crypto.hmac_sha256_raw(M.key_for(purpose, configured), msg))
end

function M.verify_mac(purpose, msg, sig, configured)
  if type(sig) ~= "string" or sig == "" then return false end
  return crypto.timing_safe_equal(sig, M.mac(purpose, msg, configured))
end

-- base64url(json(claims + pur)) .. "." .. mac
function M.sign(purpose, claims, configured)
  local payload = {}
  for k, v in pairs(claims or {}) do payload[k] = v end
  payload.pur = purpose
  local body = crypto.base64url_encode(json.encode(payload))
  return body .. "." .. M.mac(purpose, body, configured), payload
end

-- Returns claims, or nil and a reason. Checks the signature, the purpose claim and "exp" (a token is good for
-- `leeway` more seconds, for servers whose clocks differ a little).
function M.verify(purpose, token, configured, leeway)
  if type(token) ~= "string" then return nil, "Missing token" end
  local body, sig = token:match("^([A-Za-z0-9_%-]+)%.([A-Za-z0-9_%-]+)$")
  if not body or not sig then return nil, "Malformed token" end
  if not M.verify_mac(purpose, body, sig, configured) then return nil, "Invalid signature" end
  local decoded = crypto.base64url_decode(body)
  if not decoded then return nil, "Invalid encoding" end
  local claims, err = json.decode(decoded)
  if err or type(claims) ~= "table" then return nil, "Invalid claims" end
  if claims.pur ~= purpose then return nil, "Wrong token purpose" end
  if claims.exp ~= nil and (type(claims.exp) ~= "number" or claims.exp + (leeway or 0) < os.time()) then
    return nil, "Token expired"
  end
  return claims, nil
end

function M.reset()
  process_key = nil
  derived = {}
end

return M
