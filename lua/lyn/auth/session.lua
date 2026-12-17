-- Cookie-backed / file-backed / in-memory HTTP Session with HMAC signing, flash messages, and CSRF token.
local crypto = require("lyn.util.crypto")
local json = require("lyn.util.json")
local fs = require("lyn.util.fs")
local Env = require("lyn.config.env")
local Signing = require("lyn.auth.signing")

local M = {}

local config = {
  cookie_name = "lyn_session",
  ttl = 7200,
  same_site = "Lax",
  directory = nil,
  secret = nil,
  max_memory_sessions = 10000,
}

local memory_store = {} -- sid -> { data = {}, expires = ts }
local memory_count = 0
local last_sweep = 0
local current_sid = nil
local current_data = {}
local dirty = false
local is_new = false

-- Session ids are signed with the "session" purpose key (H-17), derived from APP_KEY or configure{secret=...}.
local function sign_sid(sid)
  return sid .. "." .. Signing.mac("session", sid, config.secret)
end

local function verify_sid(token)
  if type(token) ~= "string" then return nil end
  local sid, sig = token:match("^([a-f0-9]+)%.([A-Za-z0-9_%-]+)$")
  if not sid or not sig then return nil end
  if not Signing.verify_mac("session", sid, sig, config.secret) then return nil end
  return sid
end

-- In-memory store hygiene (H-11): expired sessions are swept at most once a minute, and the store is capped
-- (the sessions closest to expiry are dropped first).
local function sweep_memory(now, force)
  if not force and now - last_sweep < 60 and memory_count <= config.max_memory_sessions then return end
  last_sweep = now
  local n = 0
  for sid, rec in pairs(memory_store) do
    if rec.expires and rec.expires < now then memory_store[sid] = nil else n = n + 1 end
  end
  memory_count = n
  if memory_count > config.max_memory_sessions then
    local list = {}
    for sid, rec in pairs(memory_store) do list[#list + 1] = { sid = sid, exp = rec.expires or 0 } end
    table.sort(list, function(a, b) return a.exp < b.exp end)
    local drop = memory_count - config.max_memory_sessions
    for i = 1, drop do memory_store[list[i].sid] = nil end
    memory_count = memory_count - drop
  end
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
  -- A copy: what a request changes is only kept by save_session(), as with files.
  local copy = {}
  for k, v in pairs(rec.data) do copy[k] = v end
  return copy
end

-- Whether the session is still stored: it may have been ended (logout) by another request since this one began.
local function session_stored(sid)
  if config.directory then return fs.is_file(fs.join(config.directory, sid .. ".json")) end
  return memory_store[sid] ~= nil
end

local function save_session(sid, data)
  local now = os.time()
  local rec = { data = data, expires = now + config.ttl }
  if config.directory then
    fs.write_private(fs.join(config.directory, sid .. ".json"), json.encode(rec))
  else
    if memory_store[sid] == nil then memory_count = memory_count + 1 end
    memory_store[sid] = rec
    sweep_memory(now, false)
  end
end

local function delete_session(sid)
  if not sid then return end
  if config.directory then
    fs.remove(fs.join(config.directory, sid .. ".json"))
  end
  if memory_store[sid] ~= nil then
    memory_store[sid] = nil
    memory_count = memory_count - 1
  end
end

function M.configure(opts)
  opts = opts or {}
  if opts.cookie_name then config.cookie_name = opts.cookie_name end
  if opts.ttl then config.ttl = tonumber(opts.ttl) or 7200 end
  if opts.same_site then config.same_site = opts.same_site end
  if opts.directory ~= nil then config.directory = opts.directory end
  if opts.secret ~= nil then config.secret = opts.secret end
  if opts.max_memory_sessions ~= nil then config.max_memory_sessions = tonumber(opts.max_memory_sessions) or 10000 end
end

-- Secure cookies (H-11): in production, when APP_URL is https, or when the request is HTTPS (directly or via a
-- trusted proxy's X-Forwarded-Proto).
function M.is_secure(req)
  if Env.is_production() then return true end
  if req and type(req.is_https) == "function" and req:is_https() then return true end
  if req and req.scheme == "https" then return true end
  local app_url = Env.get("APP_URL", "") or ""
  return tostring(app_url):lower():sub(1, 8) == "https://"
end

-- True when the request arrived with a valid session (nothing is created by asking).
function M.exists()
  return current_sid ~= nil and (not is_new or dirty)
end

-- The CSRF token when a session already exists, else nil (pages use this so that cookieless page views don't
-- create a session each).
function M.peek_csrf_token()
  if not M.exists() then return nil end
  return M.csrf_token()
end

function M.memory_size()
  return memory_count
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
  -- A session that a logout ended while this request ran stays ended: saving it would sign its cookie in again.
  if not is_new and not session_stored(current_sid) then
    dirty = false
    return res
  end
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
  memory_count = 0
  last_sweep = 0
  config.max_memory_sessions = 10000
  current_sid = nil
  current_data = {}
  dirty = false
  is_new = false
  config.directory = nil
  config.secret = nil
end

return M
