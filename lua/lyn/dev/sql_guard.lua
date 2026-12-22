-- Keeps Lyn Studio's SQL runner read-only unless "Allow write queries" is on: one statement that starts as a read, no
-- word or function that writes, locks or opens files, on a connection that refuses writes while it runs.
--
-- Databases disagree about where comments and quotes end, and a write hides wherever this module and the server
-- disagree, so spellings that could be read two ways are refused instead of guessed.
local Db = require("lyn.db.db")

local M = {}

local function set(words)
  local out = {}
  for w in words:gmatch("%S+") do out[w] = true end
  return out
end

local DENIED = set("INSERT UPDATE DELETE MERGE UPSERT CREATE DROP ALTER TRUNCATE RENAME ATTACH DETACH VACUUM REINDEX "
  .. "ANALYZE ANALYSE GRANT REVOKE INTO COPY CALL EXEC EXECUTE DO LOCK UNLOCK SET RESET LOAD HANDLER PREPARE DEALLOCATE "
  .. "LISTEN NOTIFY CHECKPOINT CLUSTER BEGIN COMMIT ROLLBACK SAVEPOINT RELEASE OUTFILE DUMPFILE UESCAPE SHUTDOWN KILL "
  .. "DBCC BACKUP RESTORE DENY RECONFIGURE WAITFOR WRITETEXT UPDATETEXT BULK")

-- Functions that read or write the server's files, change something, wait, or run SQL given as text; the second list
-- holds the beginnings of names
local FUNCTIONS = set("LOAD_EXTENSION LOAD_FILE READFILE WRITEFILE EDIT FTS3_TOKENIZER LOWRITE LOREAD NEXTVAL SETVAL LASTVAL "
  .. "SET_CONFIG SLEEP BENCHMARK OPENROWSET OPENQUERY OPENDATASOURCE GET_LOCK RELEASE_LOCK RELEASE_ALL_LOCKS "
  .. "SOURCE_POS_WAIT SYS_EXEC SYS_EVAL")
local FUNCTION_STARTS = {
  "LO_", "XP_", "SP_", "DBLINK", "QUERY_TO_XML", "CURSOR_TO_XML", "TABLE_TO_XML", "SCHEMA_TO_XML", "DATABASE_TO_XML",
  "PG_READ_", "PG_LS_", "PG_FILE_", "PG_SLEEP", "PG_ADVISORY_", "PG_TRY_ADVISORY_", "PG_LOGICAL_", "PG_REPLICATION_",
  "PG_CREATE_", "PG_DROP_", "PG_COPY_", "PG_BACKUP_", "PG_START_BACKUP", "PG_STOP_BACKUP", "PG_STAT_RESET", "PG_STAT_FILE",
  "PG_WAL_REPLAY_", "PG_LOG_", "PG_TERMINATE_", "PG_CANCEL_", "PG_RELOAD_CONF", "PG_ROTATE_LOGFILE", "PG_SWITCH_WAL",
  "PG_PROMOTE", "PG_NOTIFY", "PG_EXPORT_SNAPSHOT",
}

-- These take a table's or an index's name in parentheses; for the others, parentheses set the value
local TABLE_PRAGMAS = set("table_info table_xinfo index_list index_info index_xinfo foreign_key_list foreign_key_check "
  .. "integrity_check quick_check")
local PRAGMAS = set("database_list collation_list compile_options function_list module_list pragma_list table_list "
  .. "user_version schema_version application_id page_count page_size freelist_count encoding journal_mode foreign_keys "
  .. "data_version auto_vacuum cache_size synchronous busy_timeout query_only")

local FIRST_WORDS = set("SELECT WITH VALUES EXPLAIN SHOW DESCRIBE DESC")

local function is_file_function(name)
  if FUNCTIONS[name] or name:find("^MASTER_.*_WAIT$") then return true end
  for _, start in ipairs(FUNCTION_STARTS) do
    if name:sub(1, #start) == start then return true end
  end
  return false
end

-- Spaces other than the ordinary ones that a server may take for one: U+0085, U+00A0, U+1680, U+2000-U+200A,
-- U+2028, U+2029, U+202F, U+205F, U+3000
local function has_odd_space(word)
  return word:find("\194[\133\160]") ~= nil or word:find("\225\154\128", 1, true) ~= nil
    or word:find("\226\128[\128-\138\168\169\175]") ~= nil or word:find("\226\129\159", 1, true) ~= nil
    or word:find("\227\128\128", 1, true) ~= nil
end

local WORD = "^[%w_\128-\255][%w_$\128-\255]*"

-- sql as { kind, text } tokens (word, name: a quoted one, string, mark), without comments; or nil and why it can't be
-- told for sure
local function tokens(sql, driver)
  if sql:find("%z") then return nil, "it contains a NUL byte" end
  local out, i, n = {}, 1, #sql
  while i <= n do
    local char, two = sql:sub(i, i), sql:sub(i, i + 1)
    if char:find("[ \t\n\r\f\v]") then
      i = i + 1
    elseif two == "--" then
      if driver == "mysql" and i + 2 <= n and not sql:sub(i + 2, i + 2):find("[ \t\r\n]") then
        return nil, "a -- comment needs a space after the dashes (MySQL reads --1 as arithmetic)"
      end
      local line = sql:match("^[^\n]*", i)
      if line:gsub("\r+$", ""):find("\r", 1, true) then return nil, "a comment contains a carriage return" end
      i = i + #line
    elseif two == "/*" then
      local close = sql:find("*/", i + 2, true)
      local comment = close and sql:sub(i + 2, close) or ""
      if not close or comment:find("/*", 1, true) or comment:find("^[!+]") or comment:find("^M!") then
        return nil, "a comment is nested, not closed, or one that the server runs (/*! */)"
      end
      i = close + 2
    elseif char == "#" and driver == "mysql" then
      return nil, "it has a # comment; use -- instead"
    elseif char == "$" and driver == "pgsql" and (two == "$$" or sql:find("^%$[%a_\128-\255][%w_\128-\255]*%$", i)) then
      return nil, "it has a dollar-quoted string"
    elseif char == "'" or char == '"' or (char == "`" and driver ~= "pgsql")
      or (char == "[" and driver ~= "pgsql" and driver ~= "mysql") then
      local close = char == "[" and "]" or char
      local e, doubled = i, true
      while doubled do
        e = sql:find(close, e + 1, true)
        if not e then return nil, "a quote is not closed" end
        doubled = sql:sub(e + 1, e + 1) == close and (close ~= "]" or driver == "sqlsrv")
        if doubled then e = e + 1 end
      end
      local text = sql:sub(i, e)
      if driver ~= "sqlite" and char ~= "[" and text:find("\\", 1, true) then
        return nil, "a backslash inside quotes can be read two ways"
      end
      out[#out + 1] = { char == "'" and "string" or "name", text }
      i = e + 1
    else
      local word = sql:match(WORD, i)
      if word then
        if has_odd_space(word) then return nil, "it has a space outside quotes that is not an ordinary one" end
        if driver == "pgsql" and word:find("^%d") and word:find("$", 1, true) then return nil, "it has a dollar-quoted string" end
        out[#out + 1] = { "word", word }
        i = i + #word
      else
        out[#out + 1] = { "mark", char }
        i = i + 1
      end
    end
  end
  return out
end

-- list: the tokens after PRAGMA
local function pragma_problem(list)
  local at = 1
  if list[2] and list[2][2] == "." then at = 3 end -- main.
  local first = list[at]
  local name = first and first[2]:lower() or ""
  if not first or first[1] ~= "word" or not (PRAGMAS[name] or TABLE_PRAGMAS[name]) then
    return "PRAGMA " .. name .. " is not one of those that only read"
  end
  local rest = #list - at
  local of_table = rest == 3 and list[at + 1][2] == "(" and list[at + 2][1] ~= "mark" and list[at + 3][2] == ")"
    and TABLE_PRAGMAS[name]
  if rest == 0 or of_table then return nil end
  return "PRAGMA " .. name .. " would set a value"
end

-- Why sql can't run as a read on a `driver` database (sqlite, mysql, pgsql, ...), or nil when it can
function M.problem(sql, driver)
  local list, why = tokens(sql, driver)
  if not list then return why end
  while #list > 0 and list[#list][2] == ";" do list[#list] = nil end
  for _, t in ipairs(list) do
    if t[2] == ";" then return "only one statement at a time" end
  end
  local first = list[1] and list[1][1] == "word" and list[1][2]:upper() or ""
  if first == "PRAGMA" then
    table.remove(list, 1)
    return pragma_problem(list)
  end
  if not FIRST_WORDS[first] then return "a read starts with SELECT, WITH, VALUES, EXPLAIN, SHOW, DESCRIBE or PRAGMA" end
  for i, t in ipairs(list) do
    local kind, upper = t[1], t[2]:upper()
    if kind == "name" then upper = upper:sub(2, -2):gsub("^%s+", ""):gsub("%s+$", "") end
    if kind == "word" and i > 1 and (first ~= "SHOW" or upper == "INTO") then -- (SHOW CREATE TABLE is a read)
      -- Servers read 1.0INTO as 1.0 INTO
      for at = 1, upper:find("^%d") and #upper or 1 do
        if DENIED[upper:sub(at)] then return upper:sub(at) .. " is not for reading" end
      end
    end
    if (kind == "word" or kind == "name") and list[i + 1] and list[i + 1][2] == "(" and is_file_function(upper) then
      return upper .. "() does more than read the database"
    end
  end
  return nil
end

-- How the other databases begin a transaction that is rolled back, one that can't write where they have it
local BEGIN = { pgsql = "BEGIN READ ONLY", mysql = "START TRANSACTION READ ONLY", sqlsrv = "BEGIN TRANSACTION" }

-- Runs a statement problem() accepted, on a connection that refuses writes meanwhile or takes them back, and keeps the
-- first `keep` rows and only counts the rest: a table of millions doesn't fill the memory. Returns { columns, rows,
-- count }, or nil when the connection has no way to do that.
function M.read(sql, keep, seconds, name)
  local options = { keep = keep, seconds = seconds, connection = name }
  local conn, driver = Db.connection(name), Db.driver(name)
  if type(conn.exec) ~= "function" then return nil end
  local ok, result
  if driver == "sqlite" then
    -- Back to what it was, whatever happens to the query: the app uses this connection too
    local before = Db.select_one("PRAGMA query_only", nil, name)
    Db.statement("PRAGMA query_only = ON", nil, name)
    ok, result = pcall(Db.read, sql, nil, options)
    Db.statement("PRAGMA query_only = " .. ((before and tonumber(before.query_only) or 0) == 1 and "ON" or "OFF"), nil, name)
  else
    Db.statement(BEGIN[driver] or "BEGIN", nil, name)
    ok, result = pcall(Db.read, sql, nil, options)
    Db.statement("ROLLBACK", nil, name)
  end
  if not ok then error(result, 0) end
  return result
end

return M
