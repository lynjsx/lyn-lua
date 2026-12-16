-- Database connection manager: lazy register(), SQLite FFI connect(), WAL mode,
-- nested SAVEPOINT transactions, BEGIN IMMEDIATE, lock retries, after_commit(), and query log.
local SqliteFfi = require("lyn.db.sqlite_ffi")
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}

local configs = {}        -- name -> { dsn, wal, opts }
local connections = {}    -- name -> driver instance
local tx_depth = {}       -- name -> int
local commit_hooks = {}   -- name -> list of { level, fn }
local query_log_enabled = false
local query_log_entries = {}
local MAX_QUERY_LOG = 500

function M.register(dsn_or_name, opts)
  opts = opts or {}
  if type(opts) == "table" and opts.database and not tostring(dsn_or_name):find(":", 1, true) then
    configs[dsn_or_name] = { dsn = "sqlite:" .. opts.database, wal = opts.wal == true, opts = opts }
    return
  end
  local name = opts.name or "default"
  configs[name] = { dsn = dsn_or_name, wal = opts.wal == true, opts = opts }
end

function M.connect(dsn_or_conn, opts)
  opts = opts or {}
  local name = opts.name or "default"
  if connections[name] then
    pcall(function() connections[name]:close() end)
    connections[name] = nil
  end
  tx_depth[name] = 0
  commit_hooks[name] = {}

  if type(dsn_or_conn) == "table" and dsn_or_conn.query then
    connections[name] = dsn_or_conn
    return dsn_or_conn
  end

  local dsn = tostring(dsn_or_conn)
  local sqlite_path = dsn:match("^sqlite:(.+)$")
  if not sqlite_path then
    sqlite_path = dsn
  end
  if sqlite_path ~= ":memory:" then
    local dir = fs.dirname(sqlite_path)
    if dir and dir ~= "." and dir ~= "" then fs.mkdir_p(dir) end
  end
  local conn = SqliteFfi.open(sqlite_path)
  conn:exec("PRAGMA foreign_keys = ON; PRAGMA busy_timeout = 5000;")
  if opts.wal and sqlite_path ~= ":memory:" then
    pcall(function() conn:exec("PRAGMA journal_mode = WAL;") end)
  end
  connections[name] = conn
  configs[name] = { dsn = dsn, wal = opts.wal == true, opts = opts }
  return conn
end

function M.enable_wal(name)
  name = name or "default"
  local conn = M.connection(name)
  if conn.driver == "sqlite" and conn.path ~= ":memory:" then
    pcall(function() conn:exec("PRAGMA journal_mode = WAL;") end)
  end
end

function M.has_connection(name)
  name = name or "default"
  return connections[name] ~= nil or configs[name] ~= nil
end
M.has = M.has_connection

function M.is_connected(name)
  return connections[name or "default"] ~= nil
end

function M.connection(name)
  name = name or "default"
  if connections[name] then return connections[name] end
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

local function check_bindings(bindings)
  if not bindings then return {} end
  local out = {}
  for i = 1, #bindings do
    local v = bindings[i]
    if type(v) == "table" and not (getmetatable(v) and getmetatable(v).__lyn_json_null) then
      error("Array/table binding is not allowed in SQL parameter #" .. i)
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
  name = name or "default"
  local conn = M.connection(name)
  local clean = check_bindings(bindings)
  local t0 = fs.hrtime_ms()
  local rows = conn:query(sql, clean)
  record_query(name, sql, clean, fs.hrtime_ms() - t0, #rows)
  return rows
end

function M.select_one(sql, bindings, name)
  local rows = M.select(sql, bindings, name)
  return rows[1]
end

function M.statement(sql, bindings, name)
  name = name or "default"
  local conn = M.connection(name)
  local t0 = fs.hrtime_ms()
  local affected
  if not bindings or #bindings == 0 then
    affected = conn:exec(sql)
  else
    local clean = check_bindings(bindings)
    affected = conn:execute(sql, clean)
  end
  record_query(name, sql, bindings or {}, fs.hrtime_ms() - t0, affected)
  return affected
end
M.execute = M.statement

function M.last_insert_id(name)
  return M.connection(name or "default"):last_insert_id()
end

function M.insert(sql, bindings, name)
  name = name or "default"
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
  return tx_depth[name or "default"] or 0
end

function M.in_transaction(name)
  return M.transaction_level(name) > 0
end

function M.after_commit(callback, name)
  name = name or "default"
  local level = tx_depth[name] or 0
  if level == 0 then
    callback()
    return
  end
  commit_hooks[name] = commit_hooks[name] or {}
  commit_hooks[name][#commit_hooks[name] + 1] = { level = level, fn = callback }
end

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
  local name = opts.connection or "default"
  local attempts = math.max(1, tonumber(opts.attempts) or 3)
  local immediate = opts.immediate ~= false
  local conn = M.connection(name)

  local depth = tx_depth[name] or 0
  if depth > 0 then
    -- Nested savepoint
    local sp = "lyn_sp_" .. tostring(depth + 1)
    conn:exec("SAVEPOINT " .. sp)
    tx_depth[name] = depth + 1
    local ok, res = pcall(callback)
    tx_depth[name] = depth
    if ok then
      conn:exec("RELEASE SAVEPOINT " .. sp)
      -- Promote hooks to parent level
      for _, h in ipairs(commit_hooks[name] or {}) do
        if h.level > depth then h.level = depth end
      end
      return res
    else
      pcall(function() conn:exec("ROLLBACK TO SAVEPOINT " .. sp .. "; RELEASE SAVEPOINT " .. sp) end)
      local kept = {}
      for _, h in ipairs(commit_hooks[name] or {}) do
        if h.level <= depth then kept[#kept + 1] = h end
      end
      commit_hooks[name] = kept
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
        tx_depth[name] = 0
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
          commit_hooks[name] = {}
          if try < attempts and is_retryable_lock_error(cerr) then
            fs.sleep_ms(10 * (2 ^ (try - 1)))
          else
            error(cerr, 0)
          end
        end
      else
        pcall(function() conn:exec("ROLLBACK") end)
        tx_depth[name] = 0
        commit_hooks[name] = {}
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
    tx_depth[name] = nil
    commit_hooks[name] = nil
  else
    for k, conn in pairs(connections) do
      pcall(function() conn:close() end)
      connections[k] = nil
    end
    configs = {}
    tx_depth = {}
    commit_hooks = {}
  end
end

function M.reset()
  M.disconnect()
  query_log_enabled = false
  query_log_entries = {}
end

return M
