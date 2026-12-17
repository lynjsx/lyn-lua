-- Fixed-window rate limiter with atomic file-backed flock persistence and in-memory mode.
local crypto = require("lyn.util.crypto")
local json = require("lyn.util.json")
local fs = require("lyn.util.fs")

local M = {}

local directory = nil
local default_directory = nil
local mem_buckets = {}
local mem_count = 0
local clock_fn = os.time
local last_sweep = 0

M.MAX_MEMORY_BUCKETS = 10000
M.SWEEP_INTERVAL = 60

-- H-14: expired buckets are evicted. Memory: whenever there are more than MAX_MEMORY_BUCKETS keys, or once a
-- minute. Files: the bucket file and its lock are removed once a minute when the window has passed.
local function sweep(now, force)
  -- (over the cap: at most once a second, or with many live buckets every hit would walk them all)
  if not force and now - last_sweep < M.SWEEP_INTERVAL and (mem_count <= M.MAX_MEMORY_BUCKETS or now == last_sweep) then return end
  last_sweep = now
  local n = 0
  for k, rec in pairs(mem_buckets) do
    if rec.reset_at <= now then mem_buckets[k] = nil else n = n + 1 end
  end
  mem_count = n
  local d = directory or default_directory
  if d and fs.is_dir(d) then
    for _, name in ipairs(fs.list_dir(d)) do
      if name:match("^%x+%.json$") then
        local fpath = fs.join(d, name)
        local lock_path = fpath .. ".lock"
        local fd = fs.flock_try(lock_path)
        if fd then
          local raw = fs.read_file(fpath)
          local dec = raw and json.decode(raw)
          if type(dec) ~= "table" or (tonumber(dec.reset_at) or 0) <= now then
            fs.remove(fpath)
            fs.remove(lock_path)
          end
          fs.flock_unlock(fd)
        end
      elseif name:match("^%x+%.json%.lock$") and not fs.exists(fs.join(d, name:sub(1, -6))) then
        local lp = fs.join(d, name)
        local fd = fs.flock_try(lp)
        if fd then fs.remove(lp); fs.flock_unlock(fd) end
      end
    end
  end
end

function M.sweep(now)
  sweep(now or clock_fn(), true)
end

function M.memory_size()
  return mem_count
end

local function active_dir()
  return directory or default_directory
end

local function bucket_file(key)
  local d = active_dir()
  if not d then return nil end
  fs.mkdir_private(d)
  return fs.join(d, crypto.sha256(tostring(key)) .. ".json")
end

local function with_bucket(key, mutate_fn)
  local now = clock_fn()
  sweep(now, false)
  local fpath = bucket_file(key)
  if not fpath then
    local rec = mem_buckets[key]
    if rec and rec.reset_at <= now then rec = nil end
    local had = mem_buckets[key] ~= nil
    local new_rec, result = mutate_fn(rec, now)
    mem_buckets[key] = new_rec
    if had and new_rec == nil then mem_count = mem_count - 1 elseif not had and new_rec ~= nil then mem_count = mem_count + 1 end
    return result
  end

  local lock_path = fpath .. ".lock"
  local fd = fs.flock_lock(lock_path)
  local ok, res = pcall(function()
    local rec = nil
    local raw = fs.read_file(fpath)
    if raw then
      local dec, err = json.decode(raw)
      if not err and type(dec) == "table" and (dec.reset_at or 0) > now then
        rec = dec
      end
    end
    local new_rec, result = mutate_fn(rec, now)
    if new_rec == nil then
      fs.remove(fpath)
    else
      fs.write_private(fpath, json.encode(new_rec))
    end
    return result
  end)
  if fd then fs.flock_unlock(fd) end
  if not ok then error(res, 0) end
  return res
end

function M.use_directory(dir)
  directory = dir
end

function M.use_default_directory(dir)
  default_directory = dir
end

function M.use_clock(fn)
  clock_fn = fn or os.time
end

function M.hit(key, decay_seconds)
  decay_seconds = math.max(1, tonumber(decay_seconds) or 60)
  return with_bucket(key, function(rec, now)
    if not rec then
      rec = { count = 1, reset_at = now + decay_seconds }
    else
      rec.count = rec.count + 1
    end
    return rec, rec.count
  end)
end

function M.too_many_attempts(key, max_attempts)
  max_attempts = tonumber(max_attempts) or 60
  return with_bucket(key, function(rec)
    return rec, (rec ~= nil and rec.count >= max_attempts)
  end)
end

function M.remaining(key, max_attempts)
  max_attempts = tonumber(max_attempts) or 60
  return with_bucket(key, function(rec)
    local used = rec and rec.count or 0
    return rec, math.max(0, max_attempts - used)
  end)
end

function M.available_in(key)
  return with_bucket(key, function(rec, now)
    if not rec then return nil, 0 end
    return rec, math.max(0, rec.reset_at - now)
  end)
end

function M.attempt(key, max_attempts, decay_seconds)
  max_attempts = tonumber(max_attempts) or 60
  decay_seconds = math.max(1, tonumber(decay_seconds) or 60)
  return with_bucket(key, function(rec, now)
    if rec and rec.count >= max_attempts then
      return rec, false
    end
    if not rec then
      rec = { count = 1, reset_at = now + decay_seconds }
    else
      rec.count = rec.count + 1
    end
    return rec, true
  end)
end

function M.clear(key)
  with_bucket(key, function() return nil, true end)
end

function M.reset()
  mem_buckets = {}
  mem_count = 0
  last_sweep = 0
  directory = nil
  default_directory = nil
  clock_fn = os.time
end

return M
