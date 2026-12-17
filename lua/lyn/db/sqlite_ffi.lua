-- Zero-dependency native SQLite3 driver via LuaJIT FFI (libsqlite3).
local ffi = require("ffi")

local M = {}
M.__index = M

pcall(ffi.cdef, [[
  typedef struct sqlite3 sqlite3;
  typedef struct sqlite3_stmt sqlite3_stmt;
  typedef void (*sqlite3_destructor_type)(void*);
  int sqlite3_open_v2(const char *filename, sqlite3 **ppDb, int flags, const char *zVfs);
  int sqlite3_close_v2(sqlite3 *db);
  const char *sqlite3_errmsg(sqlite3 *db);
  int sqlite3_exec(sqlite3 *db, const char *sql, void *cb, void *arg, char **errmsg);
  void sqlite3_free(void *ptr);
  int sqlite3_prepare_v2(sqlite3 *db, const char *zSql, int nByte, sqlite3_stmt **ppStmt, const char **pzTail);
  int sqlite3_step(sqlite3_stmt *pStmt);
  int sqlite3_finalize(sqlite3_stmt *pStmt);
  int sqlite3_bind_null(sqlite3_stmt *pStmt, int idx);
  int sqlite3_bind_int64(sqlite3_stmt *pStmt, int idx, int64_t val);
  int sqlite3_bind_double(sqlite3_stmt *pStmt, int idx, double val);
  int sqlite3_bind_text(sqlite3_stmt *pStmt, int idx, const char *val, int n, sqlite3_destructor_type dtor);
  int sqlite3_bind_blob(sqlite3_stmt *pStmt, int idx, const void *val, int n, sqlite3_destructor_type dtor);
  int sqlite3_column_count(sqlite3_stmt *pStmt);
  const char *sqlite3_column_name(sqlite3_stmt *pStmt, int iCol);
  int sqlite3_column_type(sqlite3_stmt *pStmt, int iCol);
  int64_t sqlite3_column_int64(sqlite3_stmt *pStmt, int iCol);
  double sqlite3_column_double(sqlite3_stmt *pStmt, int iCol);
  const unsigned char *sqlite3_column_text(sqlite3_stmt *pStmt, int iCol);
  int sqlite3_column_bytes(sqlite3_stmt *pStmt, int iCol);
  int sqlite3_changes(sqlite3 *db);
  int64_t sqlite3_last_insert_rowid(sqlite3 *db);
  int sqlite3_get_autocommit(sqlite3 *db);
]])

-- The unversioned libsqlite3.so only ships with the -dev package on Debian/Ubuntu; fall back to the runtime soname.
local function load_sqlite()
  local names = { "sqlite3", "libsqlite3.so.0", "libsqlite3.so", "/usr/lib/libsqlite3.dylib", "libsqlite3.dylib" }
  local env_path = os.getenv("LYN_SQLITE_LIB")
  if env_path and env_path ~= "" then table.insert(names, 1, env_path) end
  local errs = {}
  for _, n in ipairs(names) do
    local ok, l = pcall(ffi.load, n)
    if ok then return l end
    errs[#errs + 1] = tostring(l)
  end
  error("Lyn: could not load the SQLite library (install libsqlite3, or set LYN_SQLITE_LIB): " .. table.concat(errs, "; "))
end

-- Loaded on first use, not when Lyn is required, so LYN_SQLITE_LIB can come from the project's .env.
local lib = setmetatable({}, {
  __index = function(t, k)
    local real = load_sqlite()
    setmetatable(t, { __index = real })
    return real[k]
  end,
})

local SQLITE_OK = 0
local SQLITE_ROW = 100
local SQLITE_DONE = 101
local SQLITE_OPEN_READWRITE = 2
local SQLITE_OPEN_CREATE = 4
local SQLITE_INTEGER = 1
local SQLITE_FLOAT = 2
local SQLITE_TEXT = 3
local SQLITE_BLOB = 4
local SQLITE_NULL = 5
local SQLITE_TRANSIENT = ffi.cast("sqlite3_destructor_type", -1)

function M.open(path)
  local pp = ffi.new("sqlite3*[1]")
  local rc = lib.sqlite3_open_v2(path, pp, SQLITE_OPEN_READWRITE + SQLITE_OPEN_CREATE, nil)
  if rc ~= SQLITE_OK then
    local msg = pp[0] ~= nil and ffi.string(lib.sqlite3_errmsg(pp[0])) or ("sqlite3_open failed: " .. rc)
    if pp[0] ~= nil then lib.sqlite3_close_v2(pp[0]) end
    error("SQLite open error (" .. tostring(path) .. "): " .. msg)
  end
  return setmetatable({ handle = pp[0], path = path, driver = "sqlite" }, M)
end

-- True while a transaction is open on this connection, however it was started (raw BEGIN included).
function M:in_transaction()
  if self.handle == nil then return false end
  return lib.sqlite3_get_autocommit(self.handle) == 0
end

function M:close()
  if self.handle ~= nil then
    lib.sqlite3_close_v2(self.handle)
    self.handle = nil
  end
end

function M:exec(sql)
  assert(self.handle ~= nil, "SQLite connection is closed")
  local errmsg = ffi.new("char*[1]")
  local rc = lib.sqlite3_exec(self.handle, sql, nil, nil, errmsg)
  if rc ~= SQLITE_OK then
    local msg = errmsg[0] ~= nil and ffi.string(errmsg[0]) or ffi.string(lib.sqlite3_errmsg(self.handle))
    if errmsg[0] ~= nil then lib.sqlite3_free(errmsg[0]) end
    error("SQLite error: " .. msg .. " (SQL: " .. tostring(sql):sub(1, 200) .. ")")
  end
  return tonumber(lib.sqlite3_changes(self.handle))
end

local function bind_params(stmt, bindings)
  if not bindings then return end
  for i = 1, #bindings do
    local v = bindings[i]
    local tv = type(v)
    if v == nil or (tv == "table" and getmetatable(v) and getmetatable(v).__lyn_json_null) then
      lib.sqlite3_bind_null(stmt, i)
    elseif tv == "boolean" then
      lib.sqlite3_bind_int64(stmt, i, v and 1 or 0)
    elseif tv == "number" then
      if v == math.floor(v) and math.abs(v) < 9007199254740992 then
        lib.sqlite3_bind_int64(stmt, i, v)
      else
        lib.sqlite3_bind_double(stmt, i, v)
      end
    elseif tv == "string" then
      lib.sqlite3_bind_text(stmt, i, v, #v, SQLITE_TRANSIENT)
    else
      error("Invalid SQL binding at index " .. i .. ": unsupported type " .. tv)
    end
  end
end

function M:query(sql, bindings)
  assert(self.handle ~= nil, "SQLite connection is closed")
  local pp = ffi.new("sqlite3_stmt*[1]")
  local rc = lib.sqlite3_prepare_v2(self.handle, sql, #sql, pp, nil)
  if rc ~= SQLITE_OK then
    error("SQLite prepare error: " .. ffi.string(lib.sqlite3_errmsg(self.handle)) .. " (SQL: " .. sql:sub(1, 200) .. ")")
  end
  local stmt = pp[0]
  local ok, rows_or_err = pcall(function()
    bind_params(stmt, bindings)
    local col_count = lib.sqlite3_column_count(stmt)
    local col_names = {}
    for c = 0, col_count - 1 do
      col_names[c + 1] = ffi.string(lib.sqlite3_column_name(stmt, c))
    end
    local rows = {}
    while true do
      local step_rc = lib.sqlite3_step(stmt)
      if step_rc == SQLITE_ROW then
        local row = {}
        for c = 0, col_count - 1 do
          local ctype = lib.sqlite3_column_type(stmt, c)
          if ctype == SQLITE_NULL then
            row[col_names[c + 1]] = nil
          elseif ctype == SQLITE_INTEGER then
            row[col_names[c + 1]] = tonumber(lib.sqlite3_column_int64(stmt, c))
          elseif ctype == SQLITE_FLOAT then
            row[col_names[c + 1]] = tonumber(lib.sqlite3_column_double(stmt, c))
          else
            local ptr = lib.sqlite3_column_text(stmt, c)
            local sz = lib.sqlite3_column_bytes(stmt, c)
            row[col_names[c + 1]] = ptr ~= nil and ffi.string(ptr, sz) or ""
          end
        end
        rows[#rows + 1] = row
      elseif step_rc == SQLITE_DONE then
        break
      else
        error("SQLite step error: " .. ffi.string(lib.sqlite3_errmsg(self.handle)))
      end
    end
    return rows
  end)
  lib.sqlite3_finalize(stmt)
  if not ok then error(rows_or_err, 0) end
  return rows_or_err
end

function M:execute(sql, bindings)
  assert(self.handle ~= nil, "SQLite connection is closed")
  local pp = ffi.new("sqlite3_stmt*[1]")
  local rc = lib.sqlite3_prepare_v2(self.handle, sql, #sql, pp, nil)
  if rc ~= SQLITE_OK then
    error("SQLite prepare error: " .. ffi.string(lib.sqlite3_errmsg(self.handle)) .. " (SQL: " .. sql:sub(1, 200) .. ")")
  end
  local stmt = pp[0]
  local ok, res_or_err = pcall(function()
    bind_params(stmt, bindings)
    local step_rc = lib.sqlite3_step(stmt)
    if step_rc ~= SQLITE_DONE and step_rc ~= SQLITE_ROW then
      error("SQLite execute error: " .. ffi.string(lib.sqlite3_errmsg(self.handle)))
    end
    return tonumber(lib.sqlite3_changes(self.handle)), tonumber(lib.sqlite3_last_insert_rowid(self.handle))
  end)
  lib.sqlite3_finalize(stmt)
  if not ok then error(res_or_err, 0) end
  return res_or_err, tonumber(lib.sqlite3_last_insert_rowid(self.handle))
end

function M:last_insert_id()
  return tonumber(lib.sqlite3_last_insert_rowid(self.handle))
end

return M
