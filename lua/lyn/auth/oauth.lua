-- OAuth 2.0 + PKCE (S256) with GitHub, Google, Discord, Microsoft, and custom OIDC providers.
local crypto = require("lyn.util.crypto")
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local Response = require("lyn.http.response")
local Outbound = require("lyn.http.outbound")
local Session = require("lyn.auth.session")
local Env = require("lyn.config.env")

local M = {}

local COOKIE_NAME = "_lyn_oauth_state"

local PRESETS = {
  github = {
    authorize_url = "https://github.com/login/oauth/authorize",
    token_url = "https://github.com/login/oauth/access_token",
    userinfo_url = "https://api.github.com/user",
    emails_url = "https://api.github.com/user/emails",
    scopes = { "read:user", "user:email" },
  },
  google = {
    authorize_url = "https://accounts.google.com/o/oauth2/v2/auth",
    token_url = "https://oauth2.googleapis.com/token",
    userinfo_url = "https://openidconnect.googleapis.com/v1/userinfo",
    scopes = { "openid", "email", "profile" },
  },
  discord = {
    authorize_url = "https://discord.com/api/oauth2/authorize",
    token_url = "https://discord.com/api/oauth2/token",
    userinfo_url = "https://discord.com/api/users/@me",
    scopes = { "identify", "email" },
  },
  microsoft = {
    authorize_url = "https://login.microsoftonline.com/common/oauth2/v2.0/authorize",
    token_url = "https://login.microsoftonline.com/common/oauth2/v2.0/token",
    userinfo_url = "https://graph.microsoft.com/oidc/userinfo",
    scopes = { "openid", "email", "profile" },
  },
}

local providers = {}
local http_sender = nil
local cookie_secret = nil

local Signing = require("lyn.auth.signing")
local SESSION_KEY = "_lyn_oauth_state"

local function send_http(method, url, headers, body)
  if http_sender then
    return http_sender(method, url, headers, body)
  end
  return Outbound.request(method, url, { headers = headers, body = body })
end

function M.use_http_sender(fn)
  http_sender = fn
end

function M.register(name, opts)
  local preset = PRESETS[name] or {}
  providers[name] = {
    name = name,
    client_id = opts.client_id or "",
    client_secret = opts.client_secret or "",
    redirect_uri = opts.redirect_uri or "",
    authorize_url = opts.authorize_url or preset.authorize_url,
    token_url = opts.token_url or preset.token_url,
    userinfo_url = opts.userinfo_url or preset.userinfo_url,
    emails_url = opts.emails_url or preset.emails_url,
    scopes = opts.scopes or preset.scopes or { "openid", "email", "profile" },
    require_verified_email = opts.require_verified_email ~= false,
  }
end

function M.github(opts) M.register("github", opts) end
function M.google(opts) M.register("google", opts) end
function M.discord(opts) M.register("discord", opts) end
function M.microsoft(opts) M.register("microsoft", opts) end

function M.provider(name)
  return providers[name]
end

-- The state cookie uses the "oauth-state" purpose (H-17). The state is also kept in the session (H-20), so a
-- state cookie only works in the session that started the flow, and only once.
local function sign_state(payload)
  return (Signing.sign("oauth-state", payload, cookie_secret))
end

local function verify_state(cookie_val)
  return (Signing.verify("oauth-state", cookie_val, cookie_secret))
end

-- Expires the state cookie; apply it to the response of the callback route.
function M.forget_state(res)
  return res:with_cookie(COOKIE_NAME, "", { http_only = true, same_site = "Lax", path = "/", max_age = 0 })
end

function M.redirect(name, req, extra_params)
  local p = providers[name]
  if not p then error("Unknown OAuth provider: " .. tostring(name)) end
  local state = crypto.random_hex(16)
  local verifier = crypto.base64url_encode(crypto.random_bytes(32))
  local challenge = crypto.base64url_encode(crypto.sha256_raw(verifier))

  local params = {
    response_type = "code",
    client_id = p.client_id,
    redirect_uri = p.redirect_uri,
    scope = table.concat(p.scopes, " "),
    state = state,
    code_challenge = challenge,
    code_challenge_method = "S256",
  }
  if extra_params then
    for k, v in pairs(extra_params) do params[k] = v end
  end

  local url = p.authorize_url .. "?" .. str.build_query(params)
  Session.put(SESSION_KEY, crypto.sha256(name .. ":" .. state))
  local res = Response.redirect_external(url, 302)
  res = res:with_cookie(COOKIE_NAME, sign_state({
    provider = name,
    state = state,
    verifier = verifier,
    exp = os.time() + 600,
  }), {
    http_only = true,
    secure = Session.is_secure(req),
    same_site = "Lax",
    path = "/",
    max_age = 600,
  })
  return res
end

-- The provider's account id as text. A missing, null or inexact id would be the same for several people, who would
-- then share one account.
local function account_id(v)
  if type(v) == "string" and v ~= "" and #v <= 255 then return v end
  if type(v) == "number" and v % 1 == 0 and v > 0 and v < 2 ^ 53 then return string.format("%.0f", v) end
  return nil
end

function M.callback(name, req)
  local p = providers[name]
  if not p then return nil, "Unknown OAuth provider: " .. tostring(name) end

  if req.query.error then
    return nil, "OAuth error: " .. tostring(req.query.error_description or req.query.error)
  end

  local code = req.query.code
  local state = req.query.state
  local saved = verify_state(req:cookie(COOKIE_NAME))
  local bound = Session.get(SESSION_KEY)
  Session.forget(SESSION_KEY) -- single use, whatever the outcome
  if not saved or saved.provider ~= name or type(state) ~= "string" or not crypto.timing_safe_equal(state, saved.state) then
    return nil, "Invalid or expired OAuth state"
  end
  if type(bound) ~= "string" or not crypto.timing_safe_equal(bound, crypto.sha256(name .. ":" .. state)) then
    return nil, "OAuth state does not belong to this session (or was already used)"
  end
  if not code or code == "" then
    return nil, "Missing authorization code"
  end

  -- Exchange code + PKCE verifier for access token
  local token_body = str.build_query({
    grant_type = "authorization_code",
    code = code,
    client_id = p.client_id,
    client_secret = p.client_secret,
    redirect_uri = p.redirect_uri,
    code_verifier = saved.verifier,
  })
  local tres = send_http("POST", p.token_url, {
    ["Content-Type"] = "application/x-www-form-urlencoded",
    ["Accept"] = "application/json",
  }, token_body)
  if not tres or (tres.status or 0) >= 400 then
    return nil, "Failed to exchange OAuth token"
  end
  local tok = json.decode(tres.body or "{}")
  local access_token = type(tok) == "table" and tok.access_token
  if not access_token then
    return nil, "OAuth provider did not return an access_token"
  end

  -- Fetch user profile
  local ures = send_http("GET", p.userinfo_url, {
    ["Authorization"] = "Bearer " .. access_token,
    ["Accept"] = "application/json",
    ["User-Agent"] = "lyn-lua-oauth",
  }, "")
  if not ures or (ures.status or 0) >= 400 then
    return nil, "Failed to fetch OAuth user profile"
  end
  local raw_user = json.decode(ures.body or "{}")
  if type(raw_user) ~= "table" then
    return nil, "Invalid OAuth user profile payload"
  end

  local id = account_id(raw_user.sub) or account_id(raw_user.id)
  if not id then return nil, "OAuth provider did not return an account id" end
  local email = type(raw_user.email) == "string" and raw_user.email ~= "" and raw_user.email or nil
  local verified = raw_user.email_verified or raw_user.verified

  -- GitHub verified email lookup when primary email is private or unverified
  if name == "github" and p.emails_url and (not email or verified ~= true) then
    local eres = send_http("GET", p.emails_url, {
      ["Authorization"] = "Bearer " .. access_token,
      ["Accept"] = "application/json",
      ["User-Agent"] = "lyn-lua-oauth",
    }, "")
    if eres and (eres.status or 0) < 400 then
      local list = json.decode(eres.body or "[]")
      if type(list) == "table" then
        for _, item in ipairs(list) do
          if type(item) == "table" and item.primary == true and item.verified == true and type(item.email) == "string" then
            email = item.email
            verified = true
            break
          end
        end
      end
    end
  end

  if p.require_verified_email and (not email or verified ~= true) then
    return nil, "OAuth account does not have a verified email address"
  end

  return {
    provider = name,
    id = id,
    email = email,
    email_verified = verified == true,
    name = raw_user.name or raw_user.login or raw_user.username or raw_user.global_name or "",
    avatar = raw_user.picture or raw_user.avatar_url or "",
    access_token = access_token,
    raw = raw_user,
  }, nil
end

function M.reset()
  providers = {}
  http_sender = nil
  cookie_secret = nil
end

return M
