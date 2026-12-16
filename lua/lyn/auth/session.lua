-- Cookie-backed / file-backed / in-memory HTTP Session with HMAC signing, flash messages, and CSRF token.
local crypto = require("lyn.util.crypto")
local json = require("lyn.util.json")
local fs = require("lyn.util.fs")
local Env = require("lyn.config.env")

local M = {}

local config = {
  cookie_name = "lyn_session",
  ttl = 7200,
  same_site = "Lax",
  directory = nil,
  secret = nil,
}

local memory_store = {} -- sid -> { data = {}, expires = ts }
local current_sid = nil
local current_data = {}
local dirty = false
local is_new = false

local function get_secret()
  if config.secret and #config.secret >= 16 then return config.secret end
  local env_key = Env.get("APP_KEY") or Env.get("LYN_APP_KEY")
  if env_key and #env_key >= 16 then return env_key end
  -- Ephemeral process key for dev/tests
  config.secret = crypto.random_hex(32)
  return config.secret
end

local function sign_sid(sid)
  local sig = crypto.base64url_encode(crypto.hmac_sha256_raw(get_secret(), sid))
  return sid .. "." .. sig
end

local function verify_sid(token)
  if type(token) ~= "string" then return nil end
  local sid, sig = token:match("^([a-f0-9]+)%.([A-Za-z0-9_%-]+)$")
  if not sid or not sig then return nil end
  local expected = crypto.base64url_encode(crypto.hmac_sha256_raw(get_secret(), sid))
  if not crypto.timing_safe_equal(sig, expected) then return nil end
  return sid
end

local function load_session(sid)
  if not sid then return nil end
  local now = os.time()
  if config.directory then
    local p = fs.join(config.directory, sid .. ".json")
    local raw = fs.read_file(p)
    if not raw then return nil end
    local rec, err = json.decode(raw)
    if err or type(rec) ~= "table" then return nil end
    if rec.expires and rec.expires < now then
      fs.remove(p)
      return nil
    end
    return type(rec.data) == "table" and rec.data or {}
  end
  local rec = memory_store[sid]
  if not rec then return nil end
  if rec.expires and rec.expires < now then
    memory_store[sid] = nil
    return nil
  end
  return rec.data
end

local function save_session(sid, data)
  local rec = { data = data, expires = os.time() + config.ttl }
  if config.directory then
    fs.mkdir_p(config.directory)
    fs.write_atomic(fs.join(config.directory, sid .. ".json"), json.encode(rec))
  else
    memory_store[sid] = rec
  end
end

local function delete_session(sid)
  if not sid then return end
  if config.directory then
    fs.remove(fs.join(config.directory, sid .. ".json"))
  end
  memory_store[sid] = nil
end

function M.configure(opts)
  opts = opts or {}
  if opts.cookie_name then config.cookie_name = opts.cookie_name end
  if opts.ttl then config.ttl = tonumber(opts.ttl) or 7200 end
  if opts.same_site then config.same_site = opts.same_site end
  if opts.directory ~= nil then config.directory = opts.directory end
  if opts.secret ~= nil then config.secret = opts.secret end
end

function M.is_secure(req)
  if req and req.scheme == "https" then return true end
  local app_url = Env.get("APP_URL", "")
  return app_url:lower():sub(1, 8) == "https://"
end

function M.start_from_request(req)
  current_sid = nil
  current_data = {}
  dirty = false
  is_new = false

  local cookie_val = req and req:cookie(config.cookie_name) or nil
  local sid = verify_sid(cookie_val)
  if sid then
    local loaded = load_session(sid)
    if loaded then
      current_sid = sid
      current_data = loaded
      -- Age flash buckets: move _flash_next -> _flash_now
      current_data._flash_now = current_data._flash_next or {}
      current_data._flash_next = {}
      return
    end
  end
  current_sid = crypto.random_hex(24)
  current_data = { _flash_now = {}, _flash_next = {} }
  is_new = true
end

function M.id()
  if not current_sid then
    current_sid = crypto.random_hex(24)
    current_data = { _flash_now = {}, _flash_next = {} }
    is_new = true
  end
  return current_sid
end

function M.get(key, default)
  local v = current_data[key]
  if v == nil then return default end
  return v
end

function M.has(key)
  return current_data[key] ~= nil
end

function M.put(key, val)
  M.id()
  current_data[key] = val
  dirty = true
end

function M.forget(key)
  if current_data[key] ~= nil then
    current_data[key] = nil
    dirty = true
  end
end

function M.all()
  local out = {}
  for k, v in pairs(current_data) do
    if k:sub(1, 7) ~= "_flash_" then out[k] = v end
  end
  return out
end

function M.flash(key, val)
  M.id()
  current_data._flash_next = current_data._flash_next or {}
  current_data._flash_next[key] = val
  dirty = true
end

function M.get_flash(key, default)
  local now_bucket = current_data._flash_now or {}
  if now_bucket[key] ~= nil then return now_bucket[key] end
  local next_bucket = current_data._flash_next or {}
  if next_bucket[key] ~= nil then return next_bucket[key] end
  return default
end

function M.regenerate()
  local old = current_sid
  current_sid = crypto.random_hex(24)
  if old then delete_session(old) end
  is_new = true
  dirty = true
  return current_sid
end

function M.invalidate()
  local old = current_sid
  if old then delete_session(old) end
  current_sid = crypto.random_hex(24)
  current_data = { _flash_now = {}, _flash_next = {} }
  is_new = true
  dirty = true
end

function M.csrf_token()
  M.id()
  if not current_data._csrf then
    current_data._csrf = crypto.random_hex(32)
    dirty = true
  end
  return current_data._csrf
end

function M.verify_csrf(token)
  if type(token) ~= "string" or not current_data._csrf then return false end
  return crypto.timing_safe_equal(token, current_data._csrf)
end

function M.attach_cookie(res, req)
  if not current_sid then return res end
  if dirty or (not is_new and next(current_data._flash_now or {}) ~= nil) then
    save_session(current_sid, current_data)
    res = res:with_cookie(config.cookie_name, sign_sid(current_sid), {
      http_only = true,
      secure = M.is_secure(req),
      same_site = config.same_site,
      path = "/",
      max_age = config.ttl,
    })
  end
  dirty = false
  return res
end

function M.cookie_name()
  return config.cookie_name
end

function M.reset()
  memory_store = {}
  current_sid = nil
  current_data = {}
  dirty = false
  is_new = false
  config.directory = nil
  config.secret = nil
end

return M
