-- Realtime live() subsystem: deny-by-default channel authorization, table-mutation tracking,
-- Db transaction commit deferral, durable _lyn_live_events cursor log, signed tokens,
-- and pluggable Redis / Mercure push transports.
local Db = require("lyn.db.db")
local json = require("lyn.util.json")
local crypto = require("lyn.util.crypto")
local Env = require("lyn.config.env")
local str = require("lyn.util.str")

local M = {}

local channel_rules = {}     -- list of { pattern, regex, keys, guard }
local watched_tables = {}    -- table_name -> true
local tracking_reads = nil   -- nil or table set of read tables during SSR/RPC
local active_transport = nil -- optional RedisTransport or MercureTransport
local publish_listeners = {} -- list of fn(ev) for instant local SSE push (e.g. DevServer)
local tables_ready = {}
-- Forget "tables ready" when the connection changes (B4): a fresh database must get its tables again.
Db.on_change(function(name)
  if name then tables_ready[name] = nil else tables_ready = {} end
end)
local connection = "default"
local token_secret = nil
local hub_url = nil

-- Automatic pruning of _lyn_live_events: every `every` events this process publishes on a connection (and on its
-- first one), rows older than `max_age` seconds are deleted, and all but the newest `max_events`. A client that
-- reconnects with an older cursor misses what was pruned, so keep max_age above your longest expected disconnect.
local RETENTION_DEFAULTS = { max_age = 86400, max_events = 100000, every = 1000 }
local retention = { max_age = 86400, max_events = 100000, every = 1000 }
local published_since_prune = {} -- conn -> count
local auto_prune -- defined after M.prune

local Signing = require("lyn.auth.signing")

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
        -- A guard that raises (e.g. reads user.id when nobody is logged in) denies; the error is reported.
        local ok, allowed = pcall(rule.guard, user, params)
        if not ok then
          require("lyn.runtime.server_registry").report(allowed, "live channel guard '" .. rule.pattern .. "'")
          return false
        end
        return allowed == true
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
  -- H-19: table events go to every subscriber of "table:<name>", so they carry the filtered column names, not the
  -- filter values (which can be private: emails, tokens, other users' ids).
  if type(ctx) == "table" and type(ctx.where) == "table" then
    local cols = {}
    for k in pairs(ctx.where) do cols[#cols + 1] = tostring(k) end
    table.sort(cols)
    local clean = {}
    for k, v in pairs(ctx) do if k ~= "where" then clean[k] = v end end
    clean.columns = json.array(cols)
    ctx = clean
  end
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

-- Publishes an event. Inside a transaction (framework or raw BEGIN) the event is held until the outermost COMMIT
-- and dropped on ROLLBACK (B1); the return value is then { pending = true, channel = ..., payload = ... }.
function M.publish(channel, payload, conn)
  conn = conn or connection
  if Db.has(conn) and Db.is_connected(conn) and Db.in_transaction(conn) then
    Db.after_commit(function() M.publish(channel, payload, conn) end, conn)
    return { pending = true, channel = channel, payload = payload or {} }
  end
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
    auto_prune(conn)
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
  cursor = str.decimal(cursor) or 0
  limit = str.decimal(limit) or 50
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

-- Keeps the newest `max_events` rows (ids only grow, so this is one indexed delete).
function M.prune_to(max_events, conn)
  conn = conn or connection
  max_events = tonumber(max_events)
  if not max_events or max_events < 0 or not (Db.has(conn) and M.ensure_table(conn)) then return 0 end
  local row = Db.select_one("SELECT MAX(id) AS m FROM _lyn_live_events", nil, conn)
  local top = row and tonumber(row.m)
  if not top or top <= max_events then return 0 end
  return Db.execute("DELETE FROM _lyn_live_events WHERE id <= ?", { top - math.floor(max_events) }, conn)
end

-- Live.retention({ max_age = 86400, max_events = 100000, every = 1000 }): how much of _lyn_live_events publish()
-- keeps. false (or 0 for `every`) turns that part off. Returns the settings in force.
function M.retention(opts)
  if opts ~= nil then
    if type(opts) ~= "table" then error("Live.retention takes a table: { max_age =, max_events =, every = }", 2) end
    for k, v in pairs(opts) do
      if RETENTION_DEFAULTS[k] == nil then error("Live.retention: unknown option '" .. tostring(k) .. "'", 2) end
      if v ~= false and (type(v) ~= "number" or v ~= v or v < 0 or v == math.huge) then
        error("Live.retention: " .. k .. " must be a number of " .. (k == "max_age" and "seconds" or "events")
          .. " or false", 2)
      end
      retention[k] = v
    end
  end
  return { max_age = retention.max_age, max_events = retention.max_events, every = retention.every }
end

function auto_prune(conn)
  local every = retention.every
  if not every or every <= 0 then return end
  local n = published_since_prune[conn]
  if n ~= nil and n + 1 < every then
    published_since_prune[conn] = n + 1
    return
  end
  published_since_prune[conn] = 0
  pcall(function()
    if retention.max_age then M.prune(retention.max_age, conn) end
    if retention.max_events then M.prune_to(retention.max_events, conn) end
  end)
end

-- Live hub tokens use the "live" purpose key and claim (H-17).
function M.sign_token(channels, ttl_seconds)
  return (Signing.sign("live", {
    channels = channels,
    exp = os.time() + (tonumber(ttl_seconds) or 300),
  }, token_secret))
end

function M.verify_token(token)
  local claims = Signing.verify("live", token, token_secret)
  return claims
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
  for k, v in pairs(RETENTION_DEFAULTS) do retention[k] = v end
  published_since_prune = {}
end

return M
