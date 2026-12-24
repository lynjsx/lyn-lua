-- Realtime live() subsystem: deny-by-default channel authorization, table-mutation tracking,
-- Db transaction commit deferral, durable _lyn_live_events cursor log, signed tokens,
-- and pluggable Redis / Mercure push transports.
local Db = require("lyn.db.db")
local json = require("lyn.util.json")
local crypto = require("lyn.util.crypto")
local Env = require("lyn.config.env")
local str = require("lyn.util.str")
local fs = require("lyn.util.fs")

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
local stream_counter = nil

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
  Db.look_for_replaced_file(conn)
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
  -- (inside a transaction, the app's own BEGIN too, the table may still be taken back)
  tables_ready[conn] = not Db.in_transaction(conn) or nil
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
  M.publish("table:" .. table_name, { table = table_name, op = op or "write", ctx = ctx }, conn_name or connection)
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

-- An event's number is the time in ms, and always more than the last one's: a cursor must not pass two events by
-- because they came in one millisecond, and a page that is open while the database is made anew (or the server starts
-- again, without one) must not wait until the numbers have got to its own again.
local last_id = 0

local INSERT = [[INSERT INTO _lyn_live_events (id, channel, payload, created_at) VALUES (
  MAX(?, (SELECT COALESCE(MAX(seq), 0) + 1 FROM sqlite_sequence WHERE name = '_lyn_live_events')), ?, ?, ?)]]

-- Stores the event where pages look for it, on the connection of the live events, and hands it to the transport and the
-- open streams. Returns it, and why the transport failed.
local function deliver(channel, payload)
  local conn = connection
  local now, clock = os.time(), math.floor(fs.hrtime_ms())
  local event_id
  if Db.has(conn) and M.ensure_table(conn) then
    local encoded = json.encode(payload)
    if Db.driver(conn) == "sqlite" then
      Db.execute(INSERT, { clock, channel, encoded, now }, conn)
    else -- (a driver of the app's own: its table counts by itself)
      Db.execute("INSERT INTO _lyn_live_events (channel, payload, created_at) VALUES (?, ?, ?)", { channel, encoded, now }, conn)
    end
    event_id = Db.last_insert_id(conn)
    auto_prune(conn)
  else
    json.encode(payload) -- (what can't be sent fails here too)
    event_id = math.max(last_id + 1, clock)
    last_id = event_id
  end

  local ev = { id = event_id, channel = channel, payload = payload, ts = now }
  local failure
  if active_transport and active_transport.publish then
    local ok, result, why = pcall(active_transport.publish, active_transport, channel, ev)
    if not ok then why = result or "the transport failed" end
    failure = why ~= nil and tostring(why) or nil
  end
  for i = 1, #publish_listeners do
    pcall(publish_listeners[i], ev)
  end
  return ev, failure
end

-- fn() once each of these connections has committed; never when one of them rolls back
local function after_commits(names, fn)
  local waiting = #names
  if waiting == 0 then return fn() end
  for _, name in ipairs(names) do
    Db.after_commit(function()
      waiting = waiting - 1
      if waiting == 0 then fn() end
    end, name)
  end
end

-- Publishes an event. Inside a transaction (framework or raw BEGIN) the event is held until the outermost COMMIT
-- and dropped on ROLLBACK (B1); the return value is then { pending = true, channel = ..., payload = ... }. A transport
-- that fails doesn't fail the app: the event is stored, and pages that poll get it.
-- written_on: the connection of the write the event tells of, when only its transaction counts. Without it the event
-- belongs to every transaction that is open now, on whatever connection.
function M.publish(channel, payload, written_on)
  payload = payload or {}
  local open = Db.open_transactions()
  local names = {}
  for name in pairs(open) do
    if written_on == nil or name == Db.actual_name(written_on) then names[#names + 1] = name end
  end
  local pending = { pending = true, channel = channel, payload = payload }
  if #names == 0 and not open[Db.actual_name(connection)] then return (deliver(channel, payload)) end
  after_commits(names, function()
    -- What it tells of has happened. A transaction that is still open where events are kept has nothing to do with
    -- it, and could take the event back with it: the event goes in when that one is over, however it ends.
    if Db.in_transaction(connection) then
      Db.after_transaction(function() deliver(channel, payload) end, connection)
    else
      deliver(channel, payload)
    end
  end)
  return pending
end

-- publish() for Lyn Studio, which wants to know: raises when the transport didn't take the event
function M.publish_or_fail(channel, payload)
  local ev, failure = deliver(channel, payload)
  if failure then error(failure, 0) end
  return ev
end

-- ---------------------------------------------------------------------------------------------------------------
-- For Lyn Studio's Live Hub. Nothing here makes a table.
-- ---------------------------------------------------------------------------------------------------------------

-- fn() tells how many open streams follow each channel, as { [channel] = number }: the server that holds them sets it.
-- nil when nobody can count them, such as one of several OpenResty workers.
function M.count_streams(fn) stream_counter = fn end

-- Whether a name stands for many channels: it holds a {placeholder}
function M.is_pattern(name) return name:find("{[A-Za-z0-9_]+}") ~= nil end

local function rule_for(channel)
  for _, rule in ipairs(channel_rules) do
    if channel:find(rule.lua_pat) then return rule end
  end
end

-- Whether any page can follow a channel, if its guard lets it
function M.is_registered(channel)
  return channel:find("^job:%d+$") ~= nil or rule_for(channel) ~= nil
end

local TRANSPORTS = { ["lyn.live.redis_transport"] = "redis", ["lyn.live.mercure_transport"] = "mercure" }

-- "memory", "database", "redis", "mercure", or for a transport of the app's own what its metatable says in __name, or "custom"
function M.transport_name()
  if active_transport then
    local class = getmetatable(active_transport)
    for module, name in pairs(TRANSPORTS) do
      if class ~= nil and class == package.loaded[module] then return name end
    end
    local name = type(class) == "table" and rawget(class, "__name")
    return type(name) == "string" and name ~= "" and name or "custom"
  end
  return Db.has(connection) and "database" or "memory"
end

-- The newest events on every channel, and the channels of the newest 1,000 with the latest event first. Returns
-- { events = { { id, channel, payload (JSON text), ts }, ... }, channels = { name, ... }, shared = true when they are
-- every process's }; events is nil, and `why` says why, when they are kept nowhere.
function M.recent(limit)
  local events, channels = {}, {}
  if Db.has(connection) then
    if require("lyn.db.schema").has_table("_lyn_live_events", connection) then
      -- (the start of the payload is enough to show; it can be of any length)
      events = Db.select("SELECT id, channel, substr(payload, 1, " .. M.PAYLOAD_SHOWN .. ") AS payload, created_at AS ts "
        .. "FROM _lyn_live_events ORDER BY id DESC LIMIT ?", { limit }, connection)
      for i, row in ipairs(Db.select("SELECT channel, MAX(id) AS latest FROM (SELECT id, channel FROM _lyn_live_events "
        .. "ORDER BY id DESC LIMIT 1000) AS newest GROUP BY channel ORDER BY latest DESC", nil, connection)) do
        channels[i] = row.channel
      end
    end
    return { events = events, channels = channels, shared = true }
  end
  local ring = active_transport and active_transport._ring
  if type(ring) ~= "table" then
    return { channels = channels, shared = false, why = active_transport
      and "This transport keeps no events that can be listed. With a database connected, they are kept there."
      or "No event is kept: that takes a database or a transport." }
  end
  local seen = {}
  for i = #ring, 1, -1 do
    local ev = ring[i]
    if #events < limit then events[#events + 1] = { id = ev.id, channel = ev.channel, payload = json.encode(ev.payload), ts = ev.ts } end
    if not seen[ev.channel] then
      seen[ev.channel] = true
      channels[#channels + 1] = ev.channel
    end
  end
  return { events = events, channels = channels, shared = false }
end
M.PAYLOAD_SHOWN = 8200 -- characters of a payload that recent() reads

-- Every channel there is something to say about, at most `limit`: the names and patterns the app registered, in order,
-- then `active` ones, then those somebody follows. { { name, pattern, subscribers = number or nil }, ... }
function M.channels(active, limit)
  local counts = stream_counter and stream_counter() or nil
  local out, seen = {}, {}
  local function add(name)
    if seen[name] or #out >= limit then return end
    seen[name] = true
    out[#out + 1] = { name = name, pattern = M.is_pattern(name) }
  end
  for _, rule in ipairs(channel_rules) do add(rule.pattern) end
  for _, name in ipairs(active) do add(name) end
  if counts then
    local followed = str.keys(counts)
    table.sort(followed)
    for _, name in ipairs(followed) do add(name) end
    for _, channel in ipairs(out) do
      channel.subscribers = 0
      local pat = compile_pattern(channel.name)
      for name, n in pairs(counts) do
        if name:find(pat) then channel.subscribers = channel.subscribers + n end
      end
    end
  end
  return out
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

local page_number = nil

-- The number that the live values of the page being rendered start with: that of the newest event before any of them was
-- read, asked for once. A page without live values never asks.
function M.page_cursor()
  if not page_number then
    local ok, newest = pcall(M.latest_cursor)
    if not ok then
      require("lyn.runtime.server_registry").report(newest, "live events")
      newest = 0 -- (the page still shows; an older number only repeats what the page has)
    end
    page_number = newest
  end
  return page_number
end

function M.begin_request() page_number = nil end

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

-- Keeps the newest `max_events` rows. (They are counted: the numbers have gaps.)
function M.prune_to(max_events, conn)
  conn = conn or connection
  max_events = tonumber(max_events)
  if not max_events or max_events < 0 or not (Db.has(conn) and M.ensure_table(conn)) then return 0 end
  return Db.execute("DELETE FROM _lyn_live_events WHERE id <= (SELECT id FROM _lyn_live_events ORDER BY id DESC LIMIT 1 OFFSET ?)",
    { math.floor(max_events) }, conn)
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
  stream_counter = nil
  page_number = nil
  for k, v in pairs(RETENTION_DEFAULTS) do retention[k] = v end
  published_since_prune = {}
end

return M
