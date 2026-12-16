-- Realtime live() subsystem: deny-by-default channel authorization, table-mutation tracking,
-- Db transaction commit deferral, durable _lyn_live_events cursor log, signed tokens,
-- and pluggable Redis / Mercure push transports.
local Db = require("lyn.db.db")
local json = require("lyn.util.json")
local crypto = require("lyn.util.crypto")
local Env = require("lyn.config.env")

local M = {}

local channel_rules = {}     -- list of { pattern, regex, keys, guard }
local watched_tables = {}    -- table_name -> true
local tracking_reads = nil   -- nil or table set of read tables during SSR/RPC
local active_transport = nil -- optional RedisTransport or MercureTransport
local publish_listeners = {} -- list of fn(ev) for instant local SSE push (e.g. DevServer)
local tables_ready = {}
local connection = "default"
local token_secret = nil
local hub_url = nil

local function get_secret()
  if token_secret and #token_secret >= 16 then return token_secret end
  local k = Env.get("APP_KEY") or Env.get("LYN_APP_KEY")
  if k and #k >= 16 then return k end
  token_secret = crypto.random_hex(32)
  return token_secret
end

local function compile_pattern(pattern)
  local keys = {}
  local escaped = pattern:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
  local pat = "^" .. escaped:gsub("{([A-Za-z0-9_]+)}", function(k)
    keys[#keys + 1] = k
    return "([^:/]+)"
  end) .. "$"
  return pat, keys
end

function M.use_connection(conn)
  connection = conn or "default"
end

function M.ensure_table(conn)
  conn = conn or connection
  if tables_ready[conn] then return true end
  if not Db.has(conn) then return false end
  Db.execute([[
    CREATE TABLE IF NOT EXISTS _lyn_live_events (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      channel TEXT NOT NULL,
      payload TEXT NOT NULL DEFAULT '{}',
      created_at INTEGER NOT NULL
    )
  ]], nil, conn)
  Db.execute("CREATE INDEX IF NOT EXISTS idx_lyn_live_ch_id ON _lyn_live_events (channel, id)", nil, conn)
  tables_ready[conn] = true
  return true
end

-- Register channel pattern (e.g. "board:{id}" or "table:tasks") with auth callback fn(user, params)
function M.channel(pattern, guard)
  local pat, keys = compile_pattern(pattern)
  channel_rules[#channel_rules + 1] = {
    pattern = pattern,
    lua_pat = pat,
    keys = keys,
    guard = guard,
  }
end

function M.can_subscribe(channel, user)
  -- Job progress channels "job:{id}" use Queue.can_view_job
  local job_id = tostring(channel):match("^job:(%d+)$")
  if job_id then
    local Queue = require("lyn.queue.queue")
    local row = Queue.progress(tonumber(job_id))
    return Queue.can_view_job(row, user)
  end

  for _, rule in ipairs(channel_rules) do
    local caps = { tostring(channel):match(rule.lua_pat) }
    if #caps > 0 and (caps[1] ~= nil) then
      local params = {}
      for i, k in ipairs(rule.keys) do params[k] = caps[i] end
      if rule.guard == true then return true end
      if type(rule.guard) == "function" then
        return rule.guard(user, params) == true
      end
      return false
    end
  end
  return false -- Deny by default
end

function M.watch(table_name)
  watched_tables[table_name] = true
  -- Also allow subscribing to watched table channel when explicitly registered via watch
  local ch = "table:" .. table_name
  for _, r in ipairs(channel_rules) do
    if r.pattern == ch then return end
  end
  M.channel(ch, true)
end

function M.is_watched(table_name)
  return watched_tables[table_name] == true
end

function M.has_watchers()
  return next(watched_tables) ~= nil
end

function M.on_publish(fn)
  if type(fn) ~= "function" then return function() end end
  publish_listeners[#publish_listeners + 1] = fn
  return function()
    for i = #publish_listeners, 1, -1 do
      if publish_listeners[i] == fn then
        table.remove(publish_listeners, i)
        break
      end
    end
  end
end

function M.is_tracking_reads()
  return tracking_reads ~= nil
end

function M.track_reads(fn)
  local prev = tracking_reads
  local reads = {}
  tracking_reads = reads
  local ok, a, b, c = pcall(fn)
  tracking_reads = prev
  if not ok then error(a, 0) end
  local list = {}
  for t in pairs(reads) do list[#list + 1] = t end
  table.sort(list)
  return list, a, b, c
end

function M.record_read(table_name, filters)
  if tracking_reads and table_name then
    tracking_reads[table_name] = filters or true
  end
end

function M.notify_table(table_name, op, ctx, conn_name)
  if not watched_tables[table_name] then return end
  local c = conn_name or connection
  local emit = function()
    M.publish("table:" .. table_name, { table = table_name, op = op or "write", ctx = ctx }, c)
  end
  if Db.in_transaction(c) then
    Db.after_commit(emit, c)
  else
    emit()
  end
end

function M.use_transport(transport)
  active_transport = transport
end

function M.use_redis(opts)
  local RedisTransport = require("lyn.live.redis_transport")
  active_transport = RedisTransport.new(opts)
  return active_transport
end

function M.use_mercure(opts)
  local MercureTransport = require("lyn.live.mercure_transport")
  active_transport = MercureTransport.new(opts)
  hub_url = opts and opts.public_url or opts and opts.hub_url
  return active_transport
end

function M.set_hub_url(url)
  hub_url = url
end

function M.publish(channel, payload, conn)
  conn = conn or connection
  local now = os.time()
  local encoded = json.encode(payload or {})
  local event_id = now

  if Db.has(conn) and M.ensure_table(conn) then
    Db.execute(
      "INSERT INTO _lyn_live_events (channel, payload, created_at) VALUES (?, ?, ?)",
      { channel, encoded, now },
      conn
    )
    event_id = Db.last_insert_id(conn)
  end

  local ev = {
    id = event_id,
    channel = channel,
    payload = payload or {},
    ts = now,
  }
  if active_transport and active_transport.publish then
    pcall(active_transport.publish, active_transport, channel, ev)
  end
  for i = 1, #publish_listeners do
    pcall(publish_listeners[i], ev)
  end
  return ev
end

function M.latest_cursor(channels, conn)
  conn = conn or connection
  if not (Db.has(conn) and M.ensure_table(conn)) then return 0 end
  if not channels or #channels == 0 then
    local row = Db.select_one("SELECT MAX(id) AS m FROM _lyn_live_events", nil, conn)
    return (row and row.m) or 0
  end
  local qs = {}
  for i = 1, #channels do qs[i] = "?" end
  local row = Db.select_one(
    "SELECT MAX(id) AS m FROM _lyn_live_events WHERE channel IN (" .. table.concat(qs, ", ") .. ")",
    channels,
    conn
  )
  return (row and row.m) or 0
end

function M.since(channels, cursor, limit, conn)
  conn = conn or connection
  cursor = tonumber(cursor) or 0
  limit = tonumber(limit) or 50
  if active_transport and active_transport.since and not Db.has(conn) then
    return active_transport:since(channels, cursor, limit)
  end
  if not (Db.has(conn) and M.ensure_table(conn)) or #channels == 0 then
    return { cursor = cursor, events = json.array({}) }
  end
  local qs = {}
  local bindings = {}
  for i, ch in ipairs(channels) do
    qs[i] = "?"
    bindings[#bindings + 1] = ch
  end
  bindings[#bindings + 1] = cursor
  bindings[#bindings + 1] = limit
  local rows = Db.select(
    "SELECT id, channel, payload, created_at FROM _lyn_live_events WHERE channel IN ("
      .. table.concat(qs, ", ") .. ") AND id > ? ORDER BY id ASC LIMIT ?",
    bindings,
    conn
  )
  local events = json.array({})
  local max_id = cursor
  for _, r in ipairs(rows) do
    if r.id > max_id then max_id = r.id end
    local dec = json.decode(r.payload or "{}")
    events[#events + 1] = {
      id = r.id,
      channel = r.channel,
      payload = dec or {},
      ts = r.created_at,
    }
  end
  return { cursor = max_id, events = events }
end

function M.prune(older_than_seconds, conn)
  conn = conn or connection
  if not (Db.has(conn) and M.ensure_table(conn)) then return 0 end
  local cutoff = os.time() - (tonumber(older_than_seconds) or 3600)
  return Db.execute("DELETE FROM _lyn_live_events WHERE created_at < ?", { cutoff }, conn)
end

function M.sign_token(channels, ttl_seconds)
  local payload = {
    channels = channels,
    exp = os.time() + (tonumber(ttl_seconds) or 300),
  }
  local body = crypto.base64url_encode(json.encode(payload))
  local sig = crypto.base64url_encode(crypto.hmac_sha256_raw(get_secret(), body))
  return body .. "." .. sig
end

function M.verify_token(token)
  if type(token) ~= "string" then return nil end
  local body, sig = token:match("^([A-Za-z0-9_%-]+)%.([A-Za-z0-9_%-]+)$")
  if not body or not sig then return nil end
  local expected = crypto.base64url_encode(crypto.hmac_sha256_raw(get_secret(), body))
  if not crypto.timing_safe_equal(sig, expected) then return nil end
  local raw = crypto.base64url_decode(body)
  if not raw then return nil end
  local dec, err = json.decode(raw)
  if err or type(dec) ~= "table" then return nil end
  if dec.exp and dec.exp < os.time() then return nil end
  return dec
end

function M.hub_connection_for(channels)
  if active_transport and active_transport.connection_for then
    return active_transport:connection_for(channels)
  end
  if hub_url then
    return { hub = hub_url, token = M.sign_token(channels, 300) }
  end
  return nil
end

function M.reset()
  channel_rules = {}
  watched_tables = {}
  tracking_reads = nil
  active_transport = nil
  publish_listeners = {}
  tables_ready = {}
  connection = "default"
  token_secret = nil
  hub_url = nil
end

return M
