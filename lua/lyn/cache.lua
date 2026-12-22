-- Application cache: Cache.remember/get/put/forget/flush over one store. Memory (this process) by default; files
-- (all processes of one machine), Redis (all machines) or an OpenResty shared dictionary when configured.
-- Values are kept as JSON in every store: what you get is a copy, and the same whichever store is used.
local crypto = require("lyn.util.crypto")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}

local function report(err)
  require("lyn.runtime.server_registry").report(err, "cache")
end

-- ---------------------------------------------------------------------------------------------------------------
-- Stores: get(key) -> string or nil, put(key, string, ttl or nil), forget(key), flush(). Expiry is the store's job.
-- A store that can list what it keeps also has entries(limit) -> { { key, bytes, expiresAt (Unix time) or nil }, ... },
-- or nil and an error; Lyn Studio shows them (never the values).
-- ---------------------------------------------------------------------------------------------------------------

local MemoryStore = { NAME = "MemoryStore" }
MemoryStore.__index = MemoryStore

local function by_key(a, b) return a.key < b.key end

local function first(list, limit)
  table.sort(list, by_key)
  for i = #list, limit + 1, -1 do list[i] = nil end
  return list
end

function MemoryStore.new(opts)
  opts = opts or {}
  return setmetatable({ items = {}, size = 0, seq = 0, max = math.max(1, tonumber(opts.max_entries) or 10000) }, MemoryStore)
end

function MemoryStore:get(key)
  local e = self.items[key]
  if not e then return nil end
  if e.expires and e.expires <= fs.hrtime_ms() then
    self:forget(key)
    return nil
  end
  return e.value
end

-- Full: what has expired goes first, then the tenth that was stored longest ago
function MemoryStore:make_room()
  local now, list = fs.hrtime_ms(), {}
  for k, e in pairs(self.items) do
    if e.expires and e.expires <= now then
      self.items[k] = nil
      self.size = self.size - 1
    else
      list[#list + 1] = { k, e.seq }
    end
  end
  if self.size < self.max then return end
  table.sort(list, function(a, b) return a[2] < b[2] end)
  for i = 1, math.max(1, math.floor(self.max / 10)) do
    if list[i] then
      self.items[list[i][1]] = nil
      self.size = self.size - 1
    end
  end
end

function MemoryStore:put(key, value, ttl)
  if not self.items[key] then
    if self.size >= self.max then self:make_room() end
    self.size = self.size + 1
  end
  self.seq = self.seq + 1
  self.items[key] = { value = value, expires = ttl and (fs.hrtime_ms() + ttl * 1000) or nil, seq = self.seq }
  return true
end

function MemoryStore:forget(key)
  if self.items[key] then
    self.items[key] = nil
    self.size = self.size - 1
  end
  return true
end

function MemoryStore:flush()
  self.items, self.size = {}, 0
  return true
end

function MemoryStore:entries(limit)
  local now, list = fs.hrtime_ms(), {}
  for key, e in pairs(self.items) do
    if not e.expires or e.expires > now then
      list[#list + 1] = { key = key, bytes = #e.value, expiresAt = e.expires and math.floor(e.expires / 1000) or nil }
    end
  end
  return first(list, limit)
end

-- One file per key, named by the key's hash, in a private directory (0700, files 0600). Written to a temporary file
-- and renamed, so a reader never sees half a value.
local FileStore = { NAME = "FileStore" }
FileStore.__index = FileStore

function FileStore.new(dir)
  if type(dir) ~= "string" or dir == "" then error("Cache.use_file needs a directory", 3) end
  return setmetatable({ dir = dir, writes = 0 }, FileStore)
end

function FileStore:path(key) return fs.join(self.dir, crypto.sha256(key) .. ".cache") end

-- A file is "<expiry in ms, or 0> <the key, URL-encoded>\n<value>" (without the key before 0.8.0)
local function expired(head)
  local at = tonumber((head:match("^%d+")))
  return at == nil or (at ~= 0 and at <= fs.hrtime_ms())
end

function FileStore:get(key)
  local raw = fs.read_file(self:path(key))
  if not raw then return nil end
  local head, value = raw:match("^(%d+[^\n]*)\n(.*)$")
  if not head or expired(head) then return nil end
  return value
end

-- Deletes what has expired. put() does it now and then; a scheduled task may too.
function FileStore:prune()
  local n = 0
  for _, name in ipairs(fs.list_dir(self.dir)) do
    if name:find("%.cache$") then
      local path = fs.join(self.dir, name)
      local fh = io.open(path, "rb")
      local head = fh and fh:read("*l")
      if fh then fh:close() end
      if head and expired(head) and fs.remove(path) then n = n + 1 end
    end
  end
  return n
end

function FileStore:put(key, value, ttl)
  self.writes = self.writes + 1
  if self.writes % 500 == 1 then self:prune() end
  local head = ttl and string.format("%.0f", fs.hrtime_ms() + ttl * 1000) or "0"
  return fs.write_private(self:path(key), head .. " " .. str.raw_url_encode(key) .. "\n" .. value)
end

function FileStore:entries(limit)
  local list = {}
  for _, name in ipairs(fs.list_dir(self.dir)) do
    local path = fs.join(self.dir, name)
    local fh = name:find("%.cache$") and io.open(path, "rb")
    local head = fh and fh:read("*l")
    if fh then fh:close() end
    local at, key = (head or ""):match("^(%d+) (.+)$")
    local st = key and not expired(head) and fs.stat(path)
    if st then
      list[#list + 1] = {
        key = str.url_decode((key:gsub("%+", "%%2B"))), bytes = st.size - #head - 1,
        expiresAt = at ~= "0" and math.floor(tonumber(at) / 1000) or nil,
      }
    end
  end
  return first(list, limit)
end

function FileStore:forget(key)
  local path = self:path(key)
  return fs.remove(path) or not fs.exists(path)
end

function FileStore:flush()
  local ok = true
  for _, name in ipairs(fs.list_dir(self.dir)) do
    if name:find("%.cache$") then
      local path = fs.join(self.dir, name)
      ok = (fs.remove(path) or not fs.exists(path)) and ok
    end
  end
  return ok
end

-- Redis. While it can't be reached the cache is simply empty (every read is a miss), and for RETRY_MS nobody waits
-- for it again.
local RedisStore = { NAME = "RedisStore" }
RedisStore.__index = RedisStore
RedisStore.RETRY_MS = 2000

function RedisStore.new(opts)
  opts = opts or {}
  return setmetatable({
    client = require("lyn.util.redis_client").new(opts),
    prefix = opts.prefix or "lyn:cache:",
    down_until = 0,
  }, RedisStore)
end

function RedisStore:command(...)
  if fs.hrtime_ms() < self.down_until then return nil, "Redis is unreachable" end
  local value, err, broken = self.client:command(...)
  if err then
    if broken then self.down_until = fs.hrtime_ms() + RedisStore.RETRY_MS end
    report("Redis: " .. tostring(err):gsub(", with args.*$", "")) -- (which would repeat the cached value)
  end
  return value, err
end

function RedisStore:get(key)
  local v = self:command("GET", self.prefix .. key)
  return type(v) == "string" and v or nil -- (lua-resty-redis gives ngx.null for a miss)
end

function RedisStore:put(key, value, ttl)
  local _, err
  if ttl then
    _, err = self:command("SET", self.prefix .. key, value, "PX", string.format("%.0f", math.max(1, ttl * 1000)))
  else
    _, err = self:command("SET", self.prefix .. key, value)
  end
  return err == nil
end

function RedisStore:forget(key)
  local _, err = self:command("DEL", self.prefix .. key)
  return err == nil
end

function RedisStore:pattern() return self.prefix:gsub("([%*%?%[%]\\])", "\\%1") .. "*" end

function RedisStore:entries(limit)
  local list, seen, cursor = {}, {}, "0"
  repeat
    local page, err = self:command("SCAN", cursor, "MATCH", self:pattern(), "COUNT", "500")
    if err or type(page) ~= "table" then return nil, tostring(err or "Redis gave no list of keys") end
    cursor = tostring(page[1])
    for _, full in ipairs(page[2] or {}) do
      if #list >= limit then break end
      if not seen[full] then
        seen[full] = true
        local ttl = tonumber((self:command("PTTL", full))) or -2
        if ttl ~= -2 then -- (-2: gone in the meantime, -1: never expires)
          list[#list + 1] = {
            key = full:sub(#self.prefix + 1), bytes = tonumber((self:command("STRLEN", full))) or 0,
            expiresAt = ttl >= 0 and math.floor((fs.hrtime_ms() + ttl) / 1000) or nil,
          }
        end
      end
    end
  until cursor == "0" or #list >= limit
  return first(list, limit)
end

-- Only the keys under this cache's prefix: the same Redis may hold sessions or another app's data
function RedisStore:flush()
  if self.prefix == "" then error("Cache.flush() needs a prefix: without one it would empty the whole Redis database", 0) end
  local pattern = self:pattern()
  local cursor = "0"
  repeat
    local page, err = self:command("SCAN", cursor, "MATCH", pattern, "COUNT", "500")
    if err or type(page) ~= "table" then return false end
    cursor = tostring(page[1])
    if #(page[2] or {}) > 0 then
      local _, derr = self:command("DEL", unpack(page[2]))
      if derr then return false end
    end
  until cursor == "0"
  return true
end

-- ngx.shared.<name>: one cache for all workers of an OpenResty server
local SharedStore = { NAME = "SharedStore" }
SharedStore.__index = SharedStore

function SharedStore.new(name)
  local dict = _G.ngx and _G.ngx.shared and _G.ngx.shared[name]
  if not dict then error("Cache.use_shared: no `lua_shared_dict " .. tostring(name) .. "` in nginx.conf", 3) end
  return setmetatable({ dict = dict }, SharedStore)
end

function SharedStore:get(key) return (self.dict:get(key)) end
function SharedStore:put(key, value, ttl) return self.dict:set(key, value, ttl or 0) == true end
function SharedStore:forget(key) self.dict:delete(key) return true end
function SharedStore:flush() self.dict:flush_all() return true end
function SharedStore:entries(limit)
  local list = {}
  for _, key in ipairs(self.dict:get_keys(limit)) do
    local value, ttl = self.dict:get(key), self.dict:ttl(key)
    if value ~= nil then
      list[#list + 1] = { key = key, bytes = #tostring(value), expiresAt = ttl and ttl > 0 and os.time() + math.floor(ttl) or nil }
    end
  end
  return first(list, limit)
end

-- ---------------------------------------------------------------------------------------------------------------
-- The cache
-- ---------------------------------------------------------------------------------------------------------------

local store = MemoryStore.new()

function M.use_memory(opts) store = MemoryStore.new(opts) return store end
function M.use_file(dir) store = FileStore.new(dir) return store end
function M.use_redis(opts) store = RedisStore.new(opts) return store end
function M.use_shared(name) store = SharedStore.new(name) return store end
-- A store of your own: an object with get, put, forget and flush (see MemoryStore)
function M.use_store(s) store = s return store end
function M.store() return store end

local function check_key(key)
  if type(key) ~= "string" or key == "" then error("A cache key is a non-empty string", 3) end
  return key
end

local function check_ttl(ttl)
  if ttl == nil then return nil end
  if type(ttl) ~= "number" or ttl ~= ttl or ttl == math.huge then
    error("A cache time is a number of seconds (nil: until it is forgotten)", 3)
  end
  return ttl
end

-- JSON is text: bytes that aren't UTF-8 would come back as something else
local function has_binary(v)
  if type(v) == "string" then return not str.utf8_valid(v) end
  if type(v) ~= "table" then return false end
  for k, x in pairs(v) do
    if has_binary(k) or has_binary(x) then return true end
  end
  return false
end

-- value -> JSON text, and what reading that gives back
local function encode(value)
  local text = json.encode(value) -- (refuses functions, cycles and endless nesting)
  local back, err = json.decode(text)
  if err or has_binary(value) then
    error("The cache keeps values as JSON, and this one can't be read back: "
      .. tostring(err or "it has bytes that aren't UTF-8 text (crypto.base64_encode them)"), 3)
  end
  return text, back
end

-- Returns found, value
local function read(key)
  local raw = store:get(key)
  if raw == nil then return false end
  local value, err = json.decode(raw)
  if err then return false end
  return true, value
end

-- The value, or `default` when there is none (or it has expired)
function M.get(key, default)
  local found, value = read(check_key(key))
  if not found then return default end
  return value
end

function M.has(key)
  return (read(check_key(key)))
end

-- Keeps a value for `ttl` seconds (nil: until it is forgotten). Returns false when the store couldn't take it.
function M.put(key, value, ttl)
  check_key(key)
  check_ttl(ttl)
  if value == nil then error("Cache.put: there is nothing to keep (nil); use Cache.forget()", 2) end
  if ttl and ttl <= 0 then return M.forget(key) end
  return store:put(key, (encode(value)), ttl) == true
end

-- The value under `key`, or what fn() returns, kept for `ttl` seconds. An error in fn is raised and nothing is kept;
-- nor is nil.
function M.remember(key, ttl, fn)
  check_key(key)
  check_ttl(ttl)
  if type(fn) ~= "function" then error("Cache.remember(key, seconds, function) needs a function", 2) end
  local found, value = read(key)
  if found then return value end
  value = fn()
  if value == nil then return nil end
  local text, back = encode(value)
  if not ttl or ttl > 0 then store:put(key, text, ttl) end
  return back -- the same thing a later call gets from the store
end

-- Returns false when the store couldn't be reached: an old value may come back
function M.forget(key)
  return store:forget(check_key(key)) == true
end

function M.flush()
  return store:flush() == true
end

-- What is kept, for Lyn Studio: { store = name, listed = whether it can say, entries, error }
function M.inspect(limit)
  local out = { store = store.NAME or "custom", listed = type(store.entries) == "function", entries = {} }
  if out.listed then
    local ok, list, err = pcall(store.entries, store, limit or 200)
    if ok and list then out.entries = list else out.error = tostring(ok and err or list) end
  end
  return out
end

function M.reset()
  if store and store.client then store.client:close() end
  store = MemoryStore.new()
end

return M
