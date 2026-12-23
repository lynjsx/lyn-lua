-- Database connection manager: lazy register(), SQLite FFI connect(), WAL mode,
-- nested SAVEPOINT transactions, BEGIN IMMEDIATE, lock retries, after_commit(), and query log.
local SqliteFfi = require("lyn.db.sqlite_ffi")
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}

local configs = {}        -- name -> { dsn, wal, opts }
local connections = {}    -- name -> driver instance
local tx_depth = {}       -- name -> int
local not_looked = {}     -- name -> driver instance whose file may have been replaced (look_for_replaced_files)
local commit_hooks = {}   -- name -> list of { level, fn }
local change_listeners = {} -- fn(name_or_nil): told when a connection is (re)connected, dropped or reset (B4)
local query_log_enabled = false
local query_log_entries = {}
local MAX_QUERY_LOG = 500

-- Modules that cache per-connection state ("tables ready" flags) register here, so a new or reset database never
-- inherits another database's cache. Listeners live for the process (Db.reset() keeps them).
function M.on_change(fn)
  change_listeners[#change_listeners + 1] = fn
end

local function notify_change(name)
  for _, fn in ipairs(change_listeners) do pcall(fn, name) end
end

-- While stand_in() runs, the name of the connection that is meant by "default" and by no name
local standing_in = nil

local function named(name)
  if name == nil or name == "default" then return standing_in or "default" end
  return name
end

-- The connection a name stands for now
M.actual_name = named

-- Runs fn() with the connection `name` in the place of the default one: what fn asks of no connection, or of
-- "default", goes to it. For Lyn Studio, which runs the app's migrations on another connection.
function M.stand_in(name, fn)
  local before = standing_in
  standing_in = name
  notify_change("default") -- (what is remembered of the default's tables isn't true of this one)
  local ok, result = pcall(fn)
  standing_in = before
  notify_change("default")
  if not ok then error(result, 0) end
  return result
end

function M.register(dsn_or_name, opts)
  opts = opts or {}
  if type(opts) == "table" and opts.database and not tostring(dsn_or_name):find(":", 1, true) then
    configs[dsn_or_name] = { dsn = "sqlite:" .. opts.database, wal = opts.wal == true, opts = opts }
    return
  end
  local name = opts.name or "default"
  configs[name] = { dsn = dsn_or_name, wal = opts.wal == true, opts = opts }
  notify_change(name)
end

-- For tests (`lynlua test`): every SQLite file becomes an empty database in memory, so no test touches the app's data.
-- Stays on over reset().
local in_memory_only = false
function M.memory_only(on) in_memory_only = on ~= false end

local rolled_back, settle_raw_hooks -- below

-- Connections that were closed in the middle of a Db.transaction, until that one ends: what it still asks for must not
-- go to a new connection, where each write would count at once
local lost = {}

local BAD_FILE = { "file is not a database", "database disk image is malformed", "disk I/O error", "unable to open database file" }
local function file_is_bad(err)
  err = tostring(err):gsub(" %(SQL: .*", "") -- (a statement may hold these words)
  for _, text in ipairs(BAD_FILE) do
    if err:find(text, 1, true) then return true end
  end
  return false
end

local function let_go(name)
  local conn = connections[name]
  connections[name] = nil
  conn:close()
  rolled_back(name)
  notify_change(name)
end

-- Before a request, a job or the scheduler's tasks: a database whose file was replaced (deleted and migrated anew, or a
-- backup put in its place) is opened again by the next query. The open file is the old one, and what is written to it
-- would be lost. As long as no other file is there, the old one stays open. (The disk is asked at that query: a request
-- that uses no database doesn't look.)
function M.look_for_replaced_files()
  for name, conn in pairs(connections) do
    if conn.file_id and not M.in_transaction(name) then not_looked[name] = conn end
  end
end

-- What a module remembers of a database's tables (on_change) is for the file that was open: it calls this before it
-- relies on that. M.connection does it for every query.
function M.look_for_replaced_file(name)
  name = named(name)
  local conn = not_looked[name]
  if not conn then return end
  not_looked[name] = nil
  if conn ~= connections[name] or M.in_transaction(name) then return end
  local file = fs.stat(conn.path)
  if file and file.id ~= conn.file_id then let_go(name) end
end

function M.connect(dsn_or_conn, opts)
  opts = opts or {}
  local name = opts.name or "default"
  if connections[name] then
    pcall(function() connections[name]:close() end)
    connections[name] = nil
  end
  tx_depth[name] = 0
  lost[name] = nil
  commit_hooks[name] = {}
  notify_change(name)

  if type(dsn_or_conn) == "table" and dsn_or_conn.query then
    connections[name] = dsn_or_conn
    return dsn_or_conn
  end

  local dsn = tostring(dsn_or_conn)
  local sqlite_path = dsn:match("^sqlite:(.+)$")
  if not sqlite_path then
    sqlite_path = dsn
  end
  if in_memory_only then
    sqlite_path = ":memory:"
    dsn = "sqlite::memory:"
  end
  if sqlite_path ~= ":memory:" then
    local dir = fs.dirname(sqlite_path)
    if dir and dir ~= "." and dir ~= "" then fs.mkdir_p(dir) end
  end
  local conn = SqliteFfi.open(sqlite_path)
  local usable, why = pcall(conn.exec, conn, "PRAGMA foreign_keys = ON; PRAGMA busy_timeout = 5000;")
  if not usable then
    conn:close()
    error(why, 0)
  end
  if opts.wal and sqlite_path ~= ":memory:" then
    pcall(function() conn:exec("PRAGMA journal_mode = WAL;") end)
  end
  -- (a database in memory has no file that could be put right, and closing it would lose it)
  local file = sqlite_path ~= ":memory:" and fs.stat(sqlite_path)
  conn.file_id = file and file.id or nil
  conn.on_statement = function(sql, err)
    if err and connections[name] == conn and conn.file_id and file_is_bad(err) then
      -- The file can be put right, or another one in its place, while the program runs: the next query opens it again
      lost[name] = (tx_depth[name] or 0) > 0 or nil
      let_go(name)
    else
      settle_raw_hooks(name, conn, sql, err ~= nil) -- (here, so that it holds for a COMMIT given to the driver itself)
    end
  end
  connections[name] = conn
  configs[name] = { dsn = dsn, wal = opts.wal == true, opts = opts }
  return conn
end

function M.enable_wal(name)
  name = named(name)
  local conn = M.connection(name)
  if conn.driver == "sqlite" and conn.path ~= ":memory:" then
    pcall(function() conn:exec("PRAGMA journal_mode = WAL;") end)
  end
end

function M.has_connection(name)
  name = named(name)
  return connections[name] ~= nil or configs[name] ~= nil
end
M.has = M.has_connection

function M.is_connected(name)
  return connections[named(name)] ~= nil
end

function M.connection(name)
  name = named(name)
  if not_looked[name] then M.look_for_replaced_file(name) end
  if connections[name] then return connections[name] end
  if lost[name] then error("The database failed in this transaction, which can't go on", 0) end
  if configs[name] then
    return M.connect(configs[name].dsn, str.merge(configs[name].opts, { name = name, wal = configs[name].wal }))
  end
  error("Database connection '" .. name .. "' is not configured. Call Db.connect('sqlite:...') first.")
end

function M.driver(name)
  return M.connection(name).driver or "sqlite"
end

function M.quote_identifier(ident, name)
  ident = tostring(ident or "")
  if ident == "*" then return "*" end
  local drv = M.has_connection(name) and M.driver(name) or "sqlite"
  local function q1(part)
    if part == "*" then return "*" end
    if not part:match("^[A-Za-z_][A-Za-z0-9_]*$") then
      error("Invalid SQL identifier: '" .. part .. "'")
    end
    if drv == "mysql" then return "`" .. part .. "`"
    elseif drv == "sqlsrv" then return "[" .. part .. "]"
    else return '"' .. part .. '"' end
  end
  if ident:find(".", 1, true) then
    local parts = str.split(ident, ".")
    local quoted = {}
    for i, p in ipairs(parts) do quoted[i] = q1(p) end
    return table.concat(quoted, ".")
  end
  return q1(ident)
end

-- One name, whatever is in it ("order-items", "my table"), for names that came from the database itself.
-- quote_identifier() is for names in code: it takes "table.column" apart and refuses anything odd.
function M.quote_name(ident, name)
  local driver = M.driver(name)
  if driver == "mysql" then return "`" .. ident:gsub("`", "``") .. "`" end
  if driver == "sqlsrv" then return "[" .. ident:gsub("]", "]]") .. "]" end
  return '"' .. ident:gsub('"', '""') .. '"'
end

local function check_bindings(bindings)
  if not bindings then return {} end
  local out = {}
  for i = 1, #bindings do
    local v = bindings[i]
    if type(v) == "table" and not (getmetatable(v) and getmetatable(v).__lyn_json_null) then
      error("Array/table binding is not allowed in SQL parameter #" .. i)
    end
    if type(v) == "string" and v:find("%z") then
      -- H-22: a NUL byte silently truncates in SQLite's text functions and in most clients
      error("NUL byte in SQL parameter #" .. i .. " is not allowed")
    end
    if type(v) == "boolean" then
      out[i] = v and 1 or 0
    else
      out[i] = v
    end
  end
  return out
end

local function record_query(conn_name, sql, bindings, duration_ms, rows_count)
  if not query_log_enabled then return end
  if #query_log_entries >= MAX_QUERY_LOG then
    table.remove(query_log_entries, 1)
  end
  query_log_entries[#query_log_entries + 1] = {
    connection = conn_name,
    sql = sql,
    bindings = bindings or {},
    durationMs = math.floor(duration_ms * 100) / 100,
    rows = rows_count or 0,
    time = os.time(),
  }
end

function M.enable_query_log(enabled)
  query_log_enabled = enabled ~= false
end

function M.is_query_log_enabled()
  return query_log_enabled
end

function M.query_log()
  return query_log_entries
end

function M.flush_query_log()
  query_log_entries = {}
end

function M.select(sql, bindings, name)
  name = named(name)
  local conn = M.connection(name)
  local clean = check_bindings(bindings)
  local t0 = fs.hrtime_ms()
  local rows = conn:query(sql, clean)
  record_query(name, sql, clean, fs.hrtime_ms() - t0, #rows)
  return rows
end

-- A result for showing rather than for working with: { columns = names in order, rows, count }. Whole numbers past 2^53
-- are text there, as a Lua number would round them. opts: keep (only the first so many rows, the rest is counted),
-- seconds (a limit on the time it takes), connection.
function M.read(sql, bindings, opts)
  opts = opts or {}
  local name = named(opts.connection)
  local conn = M.connection(name)
  local clean = check_bindings(bindings)
  local t0 = fs.hrtime_ms()
  local result
  if conn.read then
    result = conn:limited(opts.seconds, function() return conn:read(sql, clean, opts.keep) end)
  else -- a driver of the app's own
    local rows, columns = conn:query(sql, clean), {}
    for column in pairs(rows[1] or {}) do columns[#columns + 1] = column end
    table.sort(columns)
    result = { columns = columns, rows = {}, count = #rows }
    for i = 1, math.min(#rows, opts.keep or #rows) do result.rows[i] = rows[i] end
  end
  record_query(name, sql, clean, fs.hrtime_ms() - t0, result.count)
  return result
end

function M.select_one(sql, bindings, name)
  local rows = M.select(sql, bindings, name)
  return rows[1]
end

local function driver_in_transaction(conn)
  if type(conn) == "table" and type(conn.in_transaction) == "function" then
    local ok, v = pcall(conn.in_transaction, conn)
    return ok and v == true
  end
  return false
end

-- What waits for the end of a transaction, however it ends (after_transaction), once one was taken back. `level`: only
-- a part of it was (a savepoint), and these go on waiting for the rest.
function rolled_back(name, level)
  local kept, ended = {}, {}
  for _, h in ipairs(commit_hooks[name] or {}) do
    if level and (h.always or h.level <= level) then
      h.level = math.min(h.level, level)
      kept[#kept + 1] = h
    elseif h.always then
      ended[#ended + 1] = h
    end
  end
  commit_hooks[name] = kept
  for _, h in ipairs(ended) do pcall(h.fn) end -- (the error that ended the transaction is the one to tell)
end

-- Hooks queued while a transaction begun with raw SQL (Db.execute("BEGIN")) was open have level 0. They run once
-- the connection is back in autocommit mode after a COMMIT/END, and are dropped after anything else (ROLLBACK, or
-- an error that ended the transaction).
function settle_raw_hooks(name, conn, sql, failed)
  local hooks = commit_hooks[name]
  if not hooks or #hooks == 0 or (tx_depth[name] or 0) > 0 then return end
  if driver_in_transaction(conn) then return end
  local words = tostring(sql or ""):upper()
  local committed = not failed and not words:find("%f[%w_]ROLLBACK%f[^%w_]")
    and (words:find("%f[%w_]COMMIT%f[^%w_]") or words:find("%f[%w_]END%f[^%w_]")) ~= nil
  if not committed then return rolled_back(name) end
  commit_hooks[name] = {}
  local first_err = nil
  for _, h in ipairs(hooks) do
    local ok, err = pcall(h.fn)
    if not ok and not first_err then first_err = err end
  end
  if first_err then error(first_err, 0) end
end

function M.statement(sql, bindings, name)
  name = named(name)
  local conn = M.connection(name)
  local t0 = fs.hrtime_ms()
  local ok, affected = pcall(function()
    if not bindings or #bindings == 0 then
      return conn:exec(sql)
    end
    return conn:execute(sql, check_bindings(bindings))
  end)
  if not ok then
    settle_raw_hooks(name, conn, sql, true)
    error(affected, 0)
  end
  record_query(name, sql, bindings or {}, fs.hrtime_ms() - t0, affected)
  settle_raw_hooks(name, conn, sql, false)
  return affected
end
M.execute = M.statement

function M.last_insert_id(name)
  return M.connection(name):last_insert_id()
end

function M.insert(sql, bindings, name)
  name = named(name)
  local conn = M.connection(name)
  local clean = check_bindings(bindings)
  local t0 = fs.hrtime_ms()
  local affected, last_id = conn:execute(sql, clean)
  record_query(name, sql, clean, fs.hrtime_ms() - t0, affected)
  return last_id
end

function M.table(table_name, name)
  local Query = require("lyn.db.query")
  return Query.new(table_name, name or "default")
end

function M.transaction_level(name)
  return tx_depth[named(name)] or 0
end

-- The connections the app registered, "default" first and then by name: { { name, driver }, ... }. Opens none.
function M.list()
  local names, out = {}, {}
  for name in pairs(configs) do names[name] = true end
  for name in pairs(connections) do names[name] = true end
  names = str.keys(names)
  table.sort(names, function(a, b)
    if (a == "default") ~= (b == "default") then return a == "default" end
    return a < b
  end)
  for i, name in ipairs(names) do out[i] = { name = name, driver = connections[name] and connections[name].driver or "sqlite" } end
  return out
end

-- The connections that are inside a transaction now (a set of names).
function M.open_transactions()
  local out = {}
  for name, conn in pairs(connections) do
    if (tx_depth[name] or 0) > 0 or driver_in_transaction(conn) then out[name] = true end
  end
  return out
end

-- Rolls back transactions that were opened since `before` (from open_transactions) and left open: the connection is
-- shared, so the next visitor's writes would join them and never be committed. Returns the names.
function M.rollback_leftover(before)
  local names = {}
  for name in pairs(M.open_transactions()) do
    if not (before and before[name]) then
      names[#names + 1] = name
      pcall(function() connections[name]:exec("ROLLBACK") end)
      tx_depth[name] = 0
      rolled_back(name)
    end
  end
  return names
end

-- True inside any open transaction: the framework's own (Db.transaction, nested savepoints) and ones begun with
-- raw SQL on the connection, which only the driver knows about (B1).
function M.in_transaction(name)
  name = named(name)
  if M.transaction_level(name) > 0 then return true end
  local conn = connections[name]
  return conn ~= nil and driver_in_transaction(conn)
end

local function after(callback, name, always)
  name = named(name)
  local level = tx_depth[name] or 0
  if level == 0 and not (connections[name] and driver_in_transaction(connections[name])) then
    callback()
    return
  end
  commit_hooks[name] = commit_hooks[name] or {}
  commit_hooks[name][#commit_hooks[name] + 1] = { level = level, fn = callback, always = always }
end

-- callback() after the outermost COMMIT, or at once when no transaction is open. A ROLLBACK drops it.
function M.after_commit(callback, name) after(callback, name, false) end

-- callback() when the transaction is over, committed or rolled back
function M.after_transaction(callback, name) after(callback, name, true) end

local function is_retryable_lock_error(err)
  local s = tostring(err or ""):lower()
  return s:find("database is locked", 1, true) ~= nil
    or s:find("database table is locked", 1, true) ~= nil
    or s:find("deadlock", 1, true) ~= nil
    or s:find("serialization failure", 1, true) ~= nil
end

function M.transaction(callback, opts)
  if type(opts) == "string" then opts = { connection = opts } end
  opts = opts or {}
  local name = named(opts.connection)
  local attempts = math.max(1, tonumber(opts.attempts) or 3)
  local immediate = opts.immediate ~= false
  local conn = M.connection(name)

  local depth = tx_depth[name] or 0
  if depth > 0 or driver_in_transaction(conn) then
    -- Nested savepoint (also inside a transaction begun with raw SQL: its hooks then wait for that COMMIT)
    local sp = "lyn_sp_" .. tostring(depth + 1)
    conn:exec("SAVEPOINT " .. sp)
    tx_depth[name] = depth + 1
    local ok, res = pcall(callback)
    tx_depth[name] = depth
    if depth == 0 then lost[name] = nil end
    if ok then
      conn:exec("RELEASE SAVEPOINT " .. sp)
      -- Promote hooks to parent level
      for _, h in ipairs(commit_hooks[name] or {}) do
        if h.level > depth then h.level = depth end
      end
      return res
    else
      pcall(function() conn:exec("ROLLBACK TO SAVEPOINT " .. sp .. "; RELEASE SAVEPOINT " .. sp) end)
      rolled_back(name, depth)
      error(res, 0)
    end
  end

  -- Outer transaction with lock retry
  for try = 1, attempts do
    commit_hooks[name] = {}
    local begin_sql = (conn.driver == "sqlite" and immediate) and "BEGIN IMMEDIATE" or "BEGIN"
    local bok, berr = pcall(function() conn:exec(begin_sql) end)
    if not bok then
      if try < attempts and is_retryable_lock_error(berr) then
        fs.sleep_ms(10 * (2 ^ (try - 1)))
      else
        error(berr, 0)
      end
    else
      tx_depth[name] = 1
      local ok, res = pcall(callback)
      if ok then
        local cok, cerr = pcall(function() conn:exec("COMMIT") end)
        tx_depth[name], lost[name] = 0, nil
        if cok then
          local hooks = commit_hooks[name] or {}
          commit_hooks[name] = {}
          local first_err = nil
          for _, h in ipairs(hooks) do
            local hok, herr = pcall(h.fn)
            if not hok and not first_err then first_err = herr end
          end
          if first_err then error(first_err, 0) end
          return res
        else
          pcall(function() conn:exec("ROLLBACK") end)
          rolled_back(name)
          if try < attempts and is_retryable_lock_error(cerr) then
            fs.sleep_ms(10 * (2 ^ (try - 1)))
          else
            error(cerr, 0)
          end
        end
      else
        pcall(function() conn:exec("ROLLBACK") end)
        tx_depth[name], lost[name] = 0, nil
        rolled_back(name)
        if try < attempts and is_retryable_lock_error(res) then
          fs.sleep_ms(10 * (2 ^ (try - 1)))
        else
          error(res, 0)
        end
      end
    end
  end
end

function M.disconnect(name)
  if name then
    if connections[name] then
      pcall(function() connections[name]:close() end)
      connections[name] = nil
    end
    configs[name] = nil
    tx_depth[name], lost[name] = nil, nil
    commit_hooks[name] = nil
    notify_change(name)
  else
    for k, conn in pairs(connections) do
      pcall(function() conn:close() end)
      connections[k] = nil
    end
    configs = {}
    tx_depth, lost = {}, {}
    commit_hooks, not_looked = {}, {}
    notify_change(nil)
  end
end

function M.reset()
  M.disconnect()
  query_log_enabled = false
  query_log_entries = {}
end

return M
