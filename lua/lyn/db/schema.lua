-- Cross-dialect DDL Schema Builder & Table/ColumnDef introspection matching Lyn\Db\Schema & Table.
local Db = require("lyn.db.db")
local str = require("lyn.util.str")

local M = {}

local ColumnDef = {}
ColumnDef.__index = ColumnDef

function ColumnDef.new(name, col_type, length)
  return setmetatable({
    name = name,
    col_type = col_type,
    length = length,
    is_nullable = false,
    is_unique = false,
    has_default = false,
    default_val = nil,
    is_default_current = false,
  }, ColumnDef)
end

function ColumnDef:nullable(v) self.is_nullable = (v ~= false); return self end
function ColumnDef:not_null() self.is_nullable = false; return self end
function ColumnDef:unique(v) self.is_unique = (v ~= false); return self end
function ColumnDef:default(v) self.has_default = true; self.default_val = v; return self end
function ColumnDef:default_current() self.is_default_current = true; return self end

function ColumnDef:to_sql(conn_name)
  local qn = Db.quote_identifier(self.name, conn_name)
  if self.col_type == "id" then
    return qn .. " INTEGER PRIMARY KEY AUTOINCREMENT"
  end
  local sql_type = ({
    string = "TEXT",
    text = "TEXT",
    integer = "INTEGER",
    float = "REAL",
    boolean = "INTEGER",
    timestamp = "TEXT",
    json = "TEXT",
  })[self.col_type] or "TEXT"

  local parts = { qn, sql_type }
  if not self.is_nullable then parts[#parts + 1] = "NOT NULL" end
  if self.is_unique then parts[#parts + 1] = "UNIQUE" end
  if self.is_default_current then
    parts[#parts + 1] = "DEFAULT CURRENT_TIMESTAMP"
  elseif self.has_default then
    local v = self.default_val
    if v == nil then parts[#parts + 1] = "DEFAULT NULL"
    elseif type(v) == "boolean" then parts[#parts + 1] = "DEFAULT " .. (v and "1" or "0")
    elseif type(v) == "number" then parts[#parts + 1] = "DEFAULT " .. tostring(v)
    else parts[#parts + 1] = "DEFAULT '" .. tostring(v):gsub("'", "''") .. "'" end
  end
  return table.concat(parts, " ")
end

local Table = {}
Table.__index = Table

function Table.new(name, conn_name)
  return setmetatable({
    name = name,
    conn_name = conn_name or "default",
    columns = {},
    indexes = {},
    foreigns = {},
  }, Table)
end

local function add_col(self, name, t, len)
  local col = ColumnDef.new(name, t, len)
  self.columns[#self.columns + 1] = col
  return col
end

function Table:id(col) return add_col(self, col or "id", "id") end
function Table:string(col, len) return add_col(self, col, "string", len or 255) end
function Table:text(col) return add_col(self, col, "text") end
function Table:integer(col) return add_col(self, col, "integer") end
function Table:float(col) return add_col(self, col, "float") end
function Table:boolean(col) return add_col(self, col, "boolean") end
function Table:timestamp(col) return add_col(self, col, "timestamp") end
function Table:json(col) return add_col(self, col, "json") end

function Table:timestamps()
  self:timestamp("created_at"):default_current()
  self:timestamp("updated_at"):nullable()
  return self
end

function Table:index(cols, name)
  local list = type(cols) == "table" and cols or { cols }
  self.indexes[#self.indexes + 1] = { columns = list, unique = false, name = name }
  return self
end

function Table:unique(cols, name)
  local list = type(cols) == "table" and cols or { cols }
  self.indexes[#self.indexes + 1] = { columns = list, unique = true, name = name }
  return self
end

local ALLOWED_ON_DELETE = { CASCADE = true, ["SET NULL"] = true, RESTRICT = true, ["NO ACTION"] = true }
function Table:foreign(col, ref_table, ref_col, on_delete)
  local od = tostring(on_delete or "CASCADE"):upper()
  if not ALLOWED_ON_DELETE[od] then error("Invalid ON DELETE action: " .. od) end
  self.foreigns[#self.foreigns + 1] = {
    column = col,
    ref_table = ref_table,
    ref_column = ref_col or "id",
    on_delete = od,
  }
  return self
end

function Table:to_sql(if_not_exists)
  local defs = {}
  for _, c in ipairs(self.columns) do
    defs[#defs + 1] = c:to_sql(self.conn_name)
  end
  for _, fk in ipairs(self.foreigns) do
    defs[#defs + 1] = string.format(
      "FOREIGN KEY (%s) REFERENCES %s(%s) ON DELETE %s",
      Db.quote_identifier(fk.column, self.conn_name),
      Db.quote_identifier(fk.ref_table, self.conn_name),
      Db.quote_identifier(fk.ref_column, self.conn_name),
      fk.on_delete
    )
  end
  local stmts = {
    "CREATE TABLE " .. (if_not_exists and "IF NOT EXISTS " or "")
      .. Db.quote_identifier(self.name, self.conn_name)
      .. " (" .. table.concat(defs, ", ") .. ")"
  }
  for _, idx in ipairs(self.indexes) do
    local iname = idx.name or (self.name .. "_" .. table.concat(idx.columns, "_") .. (idx.unique and "_uniq" or "_idx"))
    local qcols = {}
    for i, c in ipairs(idx.columns) do qcols[i] = Db.quote_identifier(c, self.conn_name) end
    stmts[#stmts + 1] = "CREATE " .. (idx.unique and "UNIQUE " or "") .. "INDEX IF NOT EXISTS "
      .. Db.quote_identifier(iname, self.conn_name) .. " ON "
      .. Db.quote_identifier(self.name, self.conn_name) .. " (" .. table.concat(qcols, ", ") .. ")"
  end
  return stmts
end

M.Table = Table
M.ColumnDef = ColumnDef

function M.create(table_name, definition_fn, opts)
  opts = opts or {}
  local conn = opts.connection or "default"
  local tb = Table.new(table_name, conn)
  definition_fn(tb)
  for _, sql in ipairs(tb:to_sql(opts.if_not_exists == true)) do
    Db.statement(sql, nil, conn)
  end
end

function M.drop_if_exists(table_name, conn_name)
  conn_name = conn_name or "default"
  Db.statement("DROP TABLE IF EXISTS " .. Db.quote_identifier(table_name, conn_name), nil, conn_name)
end

function M.tables(conn_name)
  conn_name = conn_name or "default"
  local rows = Db.select("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name ASC", nil, conn_name)
  local out = {}
  for i, r in ipairs(rows) do out[i] = r.name end
  return out
end

function M.has_table(table_name, conn_name)
  conn_name = conn_name or "default"
  local row = Db.select_one("SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?", { table_name }, conn_name)
  return row ~= nil
end

function M.columns(table_name, conn_name)
  conn_name = conn_name or "default"
  -- A name out of the database can be anything ("order-items", "a.b")
  local plain = table_name:find("^[%a_][%w_]*$") or (table_name:find(".", 1, true) and not M.has_table(table_name, conn_name))
  local quoted = plain and Db.quote_identifier(table_name, conn_name) or Db.quote_name(table_name, conn_name)
  local rows = Db.select("PRAGMA table_info(" .. quoted .. ")", nil, conn_name)
  local out = {}
  for i, r in ipairs(rows) do
    out[i] = {
      name = r.name,
      type = r.type or "",
      nullable = (tonumber(r.notnull) or 0) == 0,
      default = r.dflt_value,
      pk = (tonumber(r.pk) or 0) > 0,
    }
  end
  return out
end

return M
