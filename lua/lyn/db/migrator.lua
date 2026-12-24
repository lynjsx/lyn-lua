-- Database Migrator (_lyn_migrations table) supporting .lua and .sql (with `-- down`) migrations.
local Db = require("lyn.db.db")
local Schema = require("lyn.db.schema")
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}
M.__index = M

M.TABLE = "_lyn_migrations"

-- What a new migration's name begins with: the time (UTC), 2026_12_24_101500. They run in the order of their names, so
-- when the newest of `names` isn't older, the second after it. (An older name, 20261224_101500_..., sorts before these.)
function M.next_stamp(names, now)
  local newest = ""
  for _, name in ipairs(names) do
    local stamp = name:match("^(%d%d%d%d_%d%d_%d%d_%d%d%d%d%d%d)_")
    if stamp and stamp > newest then newest = stamp end
  end
  local stamp = os.date("!%Y_%m_%d_%H%M%S", now)
  if newest < stamp then return stamp end
  local y, mo, d, h, mi, s = newest:match("^(%d+)_(%d+)_(%d+)_(%d%d)(%d%d)(%d%d)$")
  -- Days since 1970 of that date; what a name made by hand has too much (month 13) rolls over
  local month = tonumber(mo) - 1
  local year = tonumber(y) + math.floor(month / 12)
  month = month % 12
  local shifted = month < 2 and year - 1 or year
  local day_of_year = math.floor((153 * ((month + 10) % 12) + 2) / 5) + tonumber(d) - 1
  local era_years = shifted * 365 + math.floor(shifted / 4) - math.floor(shifted / 100) + math.floor(shifted / 400)
  local seconds = (era_years + day_of_year - 719468) * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(s) + 1
  return os.date("!%Y_%m_%d_%H%M%S", seconds)
end

-- The path of a new migration in this folder
function M.new_file(directory, name, extension)
  return fs.join(directory, M.next_stamp(fs.is_dir(directory) and fs.list_dir(directory) or {}) .. "_" .. name .. (extension or ".lua"))
end

-- fn(), in which migrate() does nothing: an app's bootstrap may call it, which is meant for serving the app. A command
-- that is about migrations (migrate:rollback, make:crud) starts the app this way.
local paused = false
function M.without_migrating(fn)
  local before = paused
  paused = true
  local ok, res = pcall(fn)
  paused = before
  if not ok then error(res, 0) end
  return res
end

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
  if paused then return {} end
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
