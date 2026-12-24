-- Hardened, immutable fluent SQL Query Builder matching Lyn\Db\Query (select, joins, wheres,
-- pagination, locking, increment/decrement, upsert, and automatic Live read/write hooks).
local Db = require("lyn.db.db")
local str = require("lyn.util.str")

local M = {}
M.__index = M

local ALLOWED_OPS = {
  ["="] = true, ["!="] = true, ["<>"] = true, ["<"] = true, ["<="] = true,
  [">"] = true, [">="] = true, ["LIKE"] = true, ["NOT LIKE"] = true,
  ["ILIKE"] = true, ["NOT ILIKE"] = true,
}

local ALLOWED_JOINS = {
  INNER = true, LEFT = true, RIGHT = true, CROSS = true,
}

local function clone_query(q)
  return setmetatable({
    table_name = q.table_name,
    conn_name = q.conn_name,
    columns = str.deep_copy(q.columns),
    is_distinct = q.is_distinct,
    wheres = str.deep_copy(q.wheres),
    joins = str.deep_copy(q.joins),
    groups = str.deep_copy(q.groups),
    orders = str.deep_copy(q.orders),
    lim = q.lim,
    off = q.off,
    lock_mode = q.lock_mode,
    has_or = q.has_or,
    is_exact = q.is_exact,
  }, M)
end

function M.new(table_name, conn_name)
  Db.quote_identifier(table_name, conn_name)
  return setmetatable({
    table_name = table_name,
    conn_name = conn_name or "default",
    columns = { "*" },
    is_distinct = false,
    wheres = {},
    joins = {},
    groups = {},
    orders = {},
    lim = nil,
    off = nil,
    lock_mode = nil,
    has_or = false,
  }, M)
end

function M:select(...)
  local q = clone_query(self)
  local cols = {}
  for i = 1, select("#", ...) do
    local arg = select(i, ...)
    if type(arg) == "table" then
      for _, c in ipairs(arg) do cols[#cols + 1] = c end
    elseif type(arg) == "string" then
      cols[#cols + 1] = arg
    end
  end
  q.columns = #cols > 0 and cols or { "*" }
  return q
end

function M:distinct()
  local q = clone_query(self)
  q.is_distinct = true
  return q
end

-- Whole numbers past 2^53, which a Lua number would round, come as text: ids that go to the browser and back
function M:exact()
  local q = clone_query(self)
  q.is_exact = true
  return q
end

-- The boolean joining a where clause goes into SQL as-is, so only AND / OR are accepted (H-22).
local function norm_boolean(b)
  local up = tostring(b or "AND"):upper()
  if up ~= "AND" and up ~= "OR" then error("Invalid where boolean (expected AND or OR): " .. tostring(b), 3) end
  return up
end

-- LIMIT / OFFSET from user input: a whole number >= 0 written without an exponent; anything else is 0.
local MAX_COUNT = 9007199254740991
local function to_count(n)
  n = str.decimal(n)
  if not n or n <= 0 then return 0 end
  return math.min(math.floor(n), MAX_COUNT)
end

-- where(column, value): always an equality test, even when the value is "=" or "!=" (it may be user input).
-- where(column, operator, value[, boolean]): the operator is only read when a third argument is passed.
-- where(function(q) ... end): a nested group.
function M:where(...)
  return self:_where(select("#", ...), ...)
end

function M:_where(argc, col_or_fn, op_or_val, val, boolean)
  local q = clone_query(self)
  boolean = norm_boolean(boolean)
  if boolean == "OR" then q.has_or = true end

  if type(col_or_fn) == "function" then
    local nested = M.new(self.table_name, self.conn_name)
    nested = col_or_fn(nested) or nested
    if #nested.wheres > 0 then
      q.wheres[#q.wheres + 1] = { kind = "nested", boolean = boolean, wheres = nested.wheres }
    end
    return q
  end

  local op, value
  if argc <= 2 or (val == nil and not ALLOWED_OPS[tostring(op_or_val or ""):upper()]) then
    op = "="
    value = op_or_val
  else
    op = tostring(op_or_val or "="):upper()
    value = val
  end
  if not ALLOWED_OPS[op] then
    error("Unsupported SQL operator: '" .. op .. "'")
  end
  if type(value) == "table" and not (getmetatable(value) and getmetatable(value).__lyn_json_null) then
    error("Array/table values are not allowed in where(); use where_in()")
  end
  if value == nil and (op == "=" or op == "!=" or op == "<>") then
    q.wheres[#q.wheres + 1] = {
      kind = "null",
      boolean = boolean,
      column = col_or_fn,
      not_null = (op ~= "="),
    }
    return q
  end
  q.wheres[#q.wheres + 1] = {
    kind = "basic",
    boolean = boolean,
    column = col_or_fn,
    operator = op,
    value = value == nil and require("lyn.util.json").null or value, -- a nil binding would shift the ones after it
  }
  return q
end

function M:or_where(...)
  local col_or_fn, op_or_val, val = ...
  return self:_where(select("#", ...), col_or_fn, op_or_val, val, "OR")
end

-- The same conditions as one group in brackets, so that what is added next holds for all of them: "a OR b AND deleted_at IS
-- NULL" also finds deleted rows with a. For the model's own scope.
function M:together()
  if not self.has_or then return self end
  local q = clone_query(self)
  q.wheres = { { kind = "nested", boolean = "AND", wheres = q.wheres } }
  return q
end

function M:where_in(column, values, boolean, is_not)
  local q = clone_query(self)
  boolean = norm_boolean(boolean)
  if boolean == "OR" then q.has_or = true end
  q.wheres[#q.wheres + 1] = {
    kind = "in",
    boolean = boolean,
    column = column,
    values = values or {},
    is_not = is_not == true,
  }
  return q
end

function M:where_not_in(column, values, boolean)
  return self:where_in(column, values, boolean, true)
end

function M:where_null(column, boolean, is_not)
  local q = clone_query(self)
  boolean = norm_boolean(boolean)
  if boolean == "OR" then q.has_or = true end
  q.wheres[#q.wheres + 1] = {
    kind = "null",
    boolean = boolean,
    column = column,
    not_null = is_not == true,
  }
  return q
end

function M:where_not_null(column, boolean)
  return self:where_null(column, boolean, true)
end

function M:where_between(column, lo, hi, boolean)
  return self:where(column, ">=", lo, boolean):where(column, "<=", hi, "AND")
end

function M:join(table_name, first, op, second, join_type)
  local q = clone_query(self)
  local jt = (join_type or "INNER"):upper()
  if not ALLOWED_JOINS[jt] then error("Unsupported JOIN type: " .. jt) end
  if not ALLOWED_OPS[(op or "="):upper()] then error("Unsupported JOIN operator: " .. tostring(op)) end
  q.joins[#q.joins + 1] = { type = jt, table = table_name, first = first, op = op, second = second }
  return q
end

function M:left_join(table_name, first, op, second)
  return self:join(table_name, first, op, second, "LEFT")
end

function M:group_by(...)
  local q = clone_query(self)
  for i = 1, select("#", ...) do
    q.groups[#q.groups + 1] = select(i, ...)
  end
  return q
end

function M:order_by(column, direction)
  local q = clone_query(self)
  local dir = tostring(direction or "ASC"):upper()
  if dir ~= "ASC" and dir ~= "DESC" then error("Invalid ORDER BY direction: " .. dir) end
  q.orders[#q.orders + 1] = { column = column, direction = dir }
  return q
end

function M:limit(n)
  local q = clone_query(self)
  q.lim = to_count(n)
  return q
end

function M:offset(n)
  local q = clone_query(self)
  q.off = to_count(n)
  return q
end

function M:lock_for_update()
  local q = clone_query(self)
  q.lock_mode = "update"
  return q
end

function M:shared_lock()
  local q = clone_query(self)
  q.lock_mode = "share"
  return q
end

local function compile_wheres(wheres, conn_name, bindings)
  if #wheres == 0 then return "" end
  local parts = {}
  for i, w in ipairs(wheres) do
    local prefix = i == 1 and "" or (" " .. w.boolean .. " ")
    if w.kind == "basic" then
      parts[#parts + 1] = prefix .. Db.quote_identifier(w.column, conn_name) .. " " .. w.operator .. " ?"
      bindings[#bindings + 1] = w.value
    elseif w.kind == "null" then
      parts[#parts + 1] = prefix .. Db.quote_identifier(w.column, conn_name) .. (w.not_null and " IS NOT NULL" or " IS NULL")
    elseif w.kind == "in" then
      if #w.values == 0 then
        parts[#parts + 1] = prefix .. (w.is_not and "1 = 1" or "1 = 0")
      else
        local ph = {}
        for j, v in ipairs(w.values) do
          ph[j] = "?"
          bindings[#bindings + 1] = v
        end
        parts[#parts + 1] = prefix .. Db.quote_identifier(w.column, conn_name)
          .. (w.is_not and " NOT IN (" or " IN (") .. table.concat(ph, ", ") .. ")"
      end
    elseif w.kind == "nested" then
      local inner = compile_wheres(w.wheres, conn_name, bindings)
      parts[#parts + 1] = prefix .. "(" .. inner .. ")"
    end
  end
  return table.concat(parts)
end

function M:to_sql()
  local bindings = {}
  local cols = {}
  for i, c in ipairs(self.columns) do
    cols[i] = Db.quote_identifier(c, self.conn_name)
  end
  local sql = "SELECT " .. (self.is_distinct and "DISTINCT " or "")
    .. table.concat(cols, ", ") .. " FROM " .. Db.quote_identifier(self.table_name, self.conn_name)

  for _, j in ipairs(self.joins) do
    sql = sql .. " " .. j.type .. " JOIN " .. Db.quote_identifier(j.table, self.conn_name)
      .. " ON " .. Db.quote_identifier(j.first, self.conn_name) .. " " .. j.op .. " " .. Db.quote_identifier(j.second, self.conn_name)
  end

  local wsql = compile_wheres(self.wheres, self.conn_name, bindings)
  if wsql ~= "" then sql = sql .. " WHERE " .. wsql end

  if #self.groups > 0 then
    local gcols = {}
    for i, g in ipairs(self.groups) do gcols[i] = Db.quote_identifier(g, self.conn_name) end
    sql = sql .. " GROUP BY " .. table.concat(gcols, ", ")
  end

  if #self.orders > 0 then
    local ocols = {}
    for i, o in ipairs(self.orders) do
      ocols[i] = Db.quote_identifier(o.column, self.conn_name) .. " " .. o.direction
    end
    sql = sql .. " ORDER BY " .. table.concat(ocols, ", ")
  end

  if self.lim ~= nil then
    sql = sql .. " LIMIT " .. string.format("%.0f", self.lim)
  end
  if self.off ~= nil then
    if self.lim == nil then sql = sql .. " LIMIT -1" end
    sql = sql .. " OFFSET " .. string.format("%.0f", self.off)
  end

  local drv = Db.has_connection(self.conn_name) and Db.driver(self.conn_name) or "sqlite"
  if self.lock_mode == "update" and drv ~= "sqlite" then
    sql = sql .. " FOR UPDATE"
  elseif self.lock_mode == "share" and drv ~= "sqlite" then
    sql = sql .. (drv == "mysql" and " LOCK IN SHARE MODE" or " FOR SHARE")
  end

  return sql, bindings
end

function M:simple_where_map()
  if self.has_or then return {} end
  local out = {}
  for _, w in ipairs(self.wheres) do
    if w.kind == "basic" and w.operator == "=" then
      out[w.column] = w.value
    end
  end
  return out
end

function M:get()
  local Live = require("lyn.live.live")
  if Live.is_tracking_reads() then
    Live.record_read(self.table_name, self:simple_where_map())
  end
  local sql, bindings = self:to_sql()
  if self.is_exact then return Db.read(sql, bindings, { connection = self.conn_name }).rows end
  return Db.select(sql, bindings, self.conn_name)
end

function M:first()
  local rows = self:limit(1):get()
  return rows[1]
end

function M:find(id, pk)
  return self:where(pk or "id", id):first()
end

function M:value(column)
  local row = self:select(column):first()
  return row and row[column] or nil
end

function M:pluck(column, key_col)
  local rows = self:get()
  local out = {}
  if key_col then
    for _, r in ipairs(rows) do out[r[key_col]] = r[column] end
  else
    for i, r in ipairs(rows) do out[i] = r[column] end
  end
  return out
end

function M:count(column)
  local Live = require("lyn.live.live")
  if Live.is_tracking_reads() then
    Live.record_read(self.table_name, self:simple_where_map())
  end
  local bindings = {}
  local sql
  if self.is_distinct or #self.groups > 0 then
    local inner_sql, inner_b = self:to_sql()
    sql = "SELECT COUNT(*) AS aggregate FROM (" .. inner_sql .. ") AS _lyn_cnt"
    bindings = inner_b
  else
    local col = (column and column ~= "*") and Db.quote_identifier(column, self.conn_name) or "*"
    sql = "SELECT COUNT(" .. col .. ") AS aggregate FROM " .. Db.quote_identifier(self.table_name, self.conn_name)
    for _, j in ipairs(self.joins) do
      sql = sql .. " " .. j.type .. " JOIN " .. Db.quote_identifier(j.table, self.conn_name)
        .. " ON " .. Db.quote_identifier(j.first, self.conn_name) .. " " .. j.op .. " " .. Db.quote_identifier(j.second, self.conn_name)
    end
    local wsql = compile_wheres(self.wheres, self.conn_name, bindings)
    if wsql ~= "" then sql = sql .. " WHERE " .. wsql end
  end
  local row = Db.select_one(sql, bindings, self.conn_name)
  return row and tonumber(row.aggregate) or 0
end

function M:exists()
  return self:count() > 0
end

function M:paginate(per_page, page)
  per_page = math.max(1, math.min(1000, math.floor(str.decimal(per_page) or 15)))
  page = math.max(1, math.min(1e12, math.floor(str.decimal(page) or 1)))
  local total = self:count()
  local last_page = math.max(1, math.ceil(total / per_page))
  local items = self:limit(per_page):offset((page - 1) * per_page):get()
  return {
    items = items,
    total = total,
    page = page,
    perPage = per_page,
    lastPage = last_page,
    hasMore = page < last_page,
  }
end

local function notify_write(table_name, action, ctx, conn_name)
  local Live = require("lyn.live.live")
  if Live.has_watchers() then
    Live.notify_table(table_name, action, ctx, conn_name)
  end
end

function M:insert(data)
  if type(data) ~= "table" or next(data) == nil then return 0 end
  local rows = str.is_list(data) and data or { data }
  local cols = str.keys(rows[1])
  table.sort(cols)
  local qcols = {}
  for i, c in ipairs(cols) do qcols[i] = Db.quote_identifier(c, self.conn_name) end

  local row_phs = {}
  local bindings = {}
  for r = 1, #rows do
    local ph = {}
    for c_i, col in ipairs(cols) do
      ph[c_i] = "?"
      local v = rows[r][col]
      bindings[#bindings + 1] = v == nil and require("lyn.util.json").null or v
    end
    row_phs[r] = "(" .. table.concat(ph, ", ") .. ")"
  end

  local sql = "INSERT INTO " .. Db.quote_identifier(self.table_name, self.conn_name)
    .. " (" .. table.concat(qcols, ", ") .. ") VALUES " .. table.concat(row_phs, ", ")
  local affected = Db.statement(sql, bindings, self.conn_name)
  notify_write(self.table_name, "insert", { count = #rows }, self.conn_name)
  return affected
end

function M:insert_get_id(data)
  local cols = str.keys(data)
  table.sort(cols)
  local qcols, phs, bindings = {}, {}, {}
  local json = require("lyn.util.json")
  for i, c in ipairs(cols) do
    qcols[i] = Db.quote_identifier(c, self.conn_name)
    phs[i] = "?"
    local v = data[c]
    bindings[i] = v == nil and json.null or v
  end
  local sql = "INSERT INTO " .. Db.quote_identifier(self.table_name, self.conn_name)
    .. " (" .. table.concat(qcols, ", ") .. ") VALUES (" .. table.concat(phs, ", ") .. ")"
  local id = Db.insert(sql, bindings, self.conn_name)
  notify_write(self.table_name, "insert", { id = id }, self.conn_name)
  return id
end

-- An UPDATE or DELETE has only the where conditions: a limit, offset, join or group left out without a word would
-- change every matching row.
local function only_wheres(q, method)
  local part = (#q.joins > 0 and "join") or (#q.groups > 0 and "group_by") or (q.lim ~= nil and "limit") or (q.off ~= nil and "offset")
  if part then
    error(method .. "() can't follow " .. part .. "(), which it would leave out: pick the rows first, for example "
      .. 'local ids = query:pluck("id"), then where_in("id", ids):' .. method .. "()", 3)
  end
end

function M:update(data)
  only_wheres(self, "update")
  if type(data) ~= "table" or next(data) == nil then return 0 end
  local cols = str.keys(data)
  table.sort(cols)
  local sets, bindings = {}, {}
  local json = require("lyn.util.json")
  for i, c in ipairs(cols) do
    sets[i] = Db.quote_identifier(c, self.conn_name) .. " = ?"
    local v = data[c]
    bindings[i] = v == nil and json.null or v
  end
  local sql = "UPDATE " .. Db.quote_identifier(self.table_name, self.conn_name) .. " SET " .. table.concat(sets, ", ")
  local wsql = compile_wheres(self.wheres, self.conn_name, bindings)
  if wsql ~= "" then sql = sql .. " WHERE " .. wsql end
  local affected = Db.statement(sql, bindings, self.conn_name)
  if affected > 0 then
    notify_write(self.table_name, "update", { where = self:simple_where_map(), affected = affected }, self.conn_name)
  end
  return affected
end

function M:increment(column, amount)
  only_wheres(self, "increment")
  amount = tonumber(amount) or 1
  local qc = Db.quote_identifier(column, self.conn_name)
  local bindings = { amount }
  local sql = "UPDATE " .. Db.quote_identifier(self.table_name, self.conn_name) .. " SET " .. qc .. " = " .. qc .. " + ?"
  local wsql = compile_wheres(self.wheres, self.conn_name, bindings)
  if wsql ~= "" then sql = sql .. " WHERE " .. wsql end
  local affected = Db.statement(sql, bindings, self.conn_name)
  if affected > 0 then
    notify_write(self.table_name, "update", { where = self:simple_where_map(), affected = affected }, self.conn_name)
  end
  return affected
end

function M:decrement(column, amount)
  only_wheres(self, "decrement")
  return self:increment(column, -(tonumber(amount) or 1))
end

function M:delete()
  only_wheres(self, "delete")
  local bindings = {}
  local sql = "DELETE FROM " .. Db.quote_identifier(self.table_name, self.conn_name)
  local wsql = compile_wheres(self.wheres, self.conn_name, bindings)
  if wsql ~= "" then sql = sql .. " WHERE " .. wsql end
  local affected = Db.statement(sql, bindings, self.conn_name)
  if affected > 0 then
    notify_write(self.table_name, "delete", { where = self:simple_where_map(), affected = affected }, self.conn_name)
  end
  return affected
end

function M:upsert(data, unique_by, update_cols)
  local rows = str.is_list(data) and data or { data }
  if #rows == 0 then return 0 end
  local cols = str.keys(rows[1])
  table.sort(cols)
  local qcols = {}
  for i, c in ipairs(cols) do qcols[i] = Db.quote_identifier(c, self.conn_name) end

  local json = require("lyn.util.json")
  local row_phs, bindings = {}, {}
  for r = 1, #rows do
    local ph = {}
    for c_i, col in ipairs(cols) do
      ph[c_i] = "?"
      local v = rows[r][col]
      bindings[#bindings + 1] = v == nil and json.null or v
    end
    row_phs[r] = "(" .. table.concat(ph, ", ") .. ")"
  end

  local uq = {}
  for i, c in ipairs(unique_by) do uq[i] = Db.quote_identifier(c, self.conn_name) end
  local ucols = update_cols
  if ucols == nil then
    local uq_set = {}
    for _, c in ipairs(unique_by) do uq_set[c] = true end
    ucols = {}
    for _, c in ipairs(cols) do
      if not uq_set[c] then ucols[#ucols + 1] = c end
    end
  end

  local conflict_clause
  if #ucols == 0 then
    conflict_clause = "ON CONFLICT (" .. table.concat(uq, ", ") .. ") DO NOTHING"
  else
    local sets = {}
    for i, c in ipairs(ucols) do
      local qc = Db.quote_identifier(c, self.conn_name)
      sets[i] = qc .. " = excluded." .. qc
    end
    conflict_clause = "ON CONFLICT (" .. table.concat(uq, ", ") .. ") DO UPDATE SET " .. table.concat(sets, ", ")
  end

  local sql = "INSERT INTO " .. Db.quote_identifier(self.table_name, self.conn_name)
    .. " (" .. table.concat(qcols, ", ") .. ") VALUES " .. table.concat(row_phs, ", ") .. " " .. conflict_clause
  local affected = Db.statement(sql, bindings, self.conn_name)
  notify_write(self.table_name, "upsert", { count = #rows }, self.conn_name)
  return affected
end

return M
