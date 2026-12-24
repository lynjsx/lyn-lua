-- Database Migrator (_lyn_migrations table) supporting .lua and .sql (with `-- down`) migrations.
local Db = require("lyn.db.db")
local Schema = require("lyn.db.schema")
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}
M.__index = M

M.TABLE = "_lyn_migrations"

function M.new(directory, conn_name)
  return setmetatable({
    directory = directory,
    conn_name = conn_name or "default",
  }, M)
end

function M:ensure_table()
  Db.enable_wal(self.conn_name)
  Schema.create(M.TABLE, function(t)
    t:id()
    t:string("migration", 255):unique()
    t:integer("batch")
    t:timestamp("ran_at"):default_current()
  end, { if_not_exists = true, connection = self.conn_name })
end

function M:discover_files()
  if not self.directory or not fs.is_dir(self.directory) then return {} end
  local out = {}
  for _, name in ipairs(fs.list_dir(self.directory)) do
    if (name:sub(-4) == ".lua" or name:sub(-4) == ".sql") and not name:find("..", 1, true) then
      out[#out + 1] = name
    end
  end
  table.sort(out)
  return out
end

-- fn(...), whose error gets the migration's file in front of its message
local function named(file, fn, ...)
  local ok, a, b = pcall(fn, ...)
  if ok then return a, b end
  local function with_file(message)
    local at_line = message:match("^[^\n:]*" .. file:gsub("%p", "%%%0") .. "(:%d+: .*)$") -- (after a path that Lua may shorten)
    return at_line and file .. at_line or file .. ": " .. message
  end
  if type(a) ~= "table" then error(with_file(tostring(a)), 0) end
  if type(a.message) == "string" then a.message = with_file(a.message) end
  error(a, 0)
end

local function load_migration(path)
  if path:sub(-4) == ".lua" then
    local chunk, err = loadfile(path, "t")
    if not chunk then error("Migration syntax error: " .. tostring(err), 0) end
    local res = chunk()
    if type(res) ~= "table" or type(res.up) ~= "function" then error("Lua migration must return { up = fn, down = fn }", 0) end
    return res.up, res.down
  else
    local raw = assert(fs.read_file(path))
    local up_sql, down_sql = raw, nil
    local s, e = raw:find("\n%-%-%s*[dD][oO][wW][nN]%s*\n")
    if s then
      up_sql = raw:sub(1, s - 1)
      down_sql = raw:sub(e + 1)
    end
    return function(conn)
      if str.trim(up_sql) ~= "" then Db.statement(up_sql, nil, conn) end
    end, down_sql and function(conn)
      if str.trim(down_sql) ~= "" then Db.statement(down_sql, nil, conn) end
    end or nil
  end
end

-- What ran: a map by name, and the number of the last batch. Makes nothing: without the table, nothing ran.
function M:ran_map()
  if not Schema.has_table(M.TABLE, self.conn_name) then return {}, 0 end
  local rows = Db.table(M.TABLE, self.conn_name):order_by("id", "ASC"):get()
  local map = {}
  local max_batch = 0
  for _, r in ipairs(rows) do
    map[r.migration] = r
    local b = tonumber(r.batch) or 0
    if b > max_batch then max_batch = b end
  end
  return map, max_batch
end

function M:migrate()
  if type(self) == "string" then return M.new(self):migrate() end
  self:ensure_table()
  local ran, max_batch = self:ran_map()
  local batch = max_batch + 1
  local applied = {}
  for _, name in ipairs(self:discover_files()) do
    if not ran[name] then
      local full = fs.join(self.directory, name)
      local up_fn = named(name, load_migration, full)
      local done_here = Db.transaction(function()
        -- The transaction holds the database's write lock: another process that ran the same migration in the
        -- meantime has written it down by now
        if Db.table(M.TABLE, self.conn_name):where("migration", name):exists() then return false end
        named(name, up_fn, self.conn_name)
        Db.table(M.TABLE, self.conn_name):insert({
          migration = name,
          batch = batch,
        })
        return true
      end, { connection = self.conn_name })
      if done_here then applied[#applied + 1] = name end
    end
  end
  return applied
end

function M:rollback(steps)
  if type(self) == "string" then return M.new(self):rollback(steps) end
  steps = math.max(1, tonumber(steps) or 1)
  self:ensure_table()
  local rolled_back = {}
  for _ = 1, steps do
    local latest = Db.select_one("SELECT MAX(batch) AS b FROM " .. Db.quote_identifier(M.TABLE, self.conn_name), nil, self.conn_name)
    local batch = latest and tonumber(latest.b) or 0
    if batch == 0 then break end
    local rows = Db.table(M.TABLE, self.conn_name):where("batch", batch):order_by("id", "DESC"):get()
    for _, r in ipairs(rows) do
      local full = fs.join(self.directory, r.migration)
      if fs.is_file(full) then
        local _, down_fn = named(r.migration, load_migration, full)
        local done_here = Db.transaction(function()
          if Db.table(M.TABLE, self.conn_name):where("id", r.id):delete() == 0 then return false end
          if type(down_fn) == "function" then named(r.migration, down_fn, self.conn_name) end
          return true
        end, { connection = self.conn_name })
        if done_here then rolled_back[#rolled_back + 1] = r.migration end
      elseif Db.table(M.TABLE, self.conn_name):where("id", r.id):delete() > 0 then
        rolled_back[#rolled_back + 1] = r.migration
      end
    end
  end
  return rolled_back
end

function M:status()
  if type(self) == "string" then return M.new(self):status() end
  local ran = self:ran_map()
  local out = {}
  for _, name in ipairs(self:discover_files()) do
    local rec = ran[name]
    out[#out + 1] = {
      migration = name,
      status = rec and "ran" or "pending",
      batch = rec and tonumber(rec.batch) or nil,
      ran_at = rec and rec.ran_at or nil,
    }
  end
  return out
end

return M
