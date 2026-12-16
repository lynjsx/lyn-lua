-- File-backed & in-memory token revocation store with mtime/TTL expiry and pruning.
local crypto = require("lyn.util.crypto")
local fs = require("lyn.util.fs")

local M = {}
M.__index = M

function M.new(dir)
  return setmetatable({
    dir = dir,
    mem = {},      -- jti -> exp_ts
    users = {},    -- tostring(uid) -> revoked_before_ts
  }, M)
end

function M:revoke(jti, expires_at)
  local exp = tonumber(expires_at) or (os.time() + 3600)
  self.mem[tostring(jti)] = exp
  if self.dir then
    fs.mkdir_p(self.dir)
    local p = fs.join(self.dir, "jti_" .. crypto.sha256(tostring(jti)))
    fs.write_atomic(p, tostring(exp))
  end
end

function M:is_revoked(jti)
  local now = os.time()
  local k = tostring(jti)
  local exp = self.mem[k]
  if exp then
    if exp >= now then return true end
    self.mem[k] = nil
  end
  if self.dir then
    local p = fs.join(self.dir, "jti_" .. crypto.sha256(k))
    local raw = fs.read_file(p)
    if raw then
      local file_exp = tonumber(raw) or 0
      if file_exp >= now then
        self.mem[k] = file_exp
        return true
      end
      fs.remove(p)
    end
  end
  return false
end

function M:revoke_user(user_id, before_ts)
  local ts = tonumber(before_ts) or os.time()
  local k = tostring(user_id)
  self.users[k] = ts
  if self.dir then
    fs.mkdir_p(self.dir)
    fs.write_atomic(fs.join(self.dir, "usr_" .. crypto.sha256(k)), tostring(ts))
  end
end

function M:user_revoked_before(user_id)
  local k = tostring(user_id)
  local ts = self.users[k]
  if ts then return ts end
  if self.dir then
    local p = fs.join(self.dir, "usr_" .. crypto.sha256(k))
    local raw = fs.read_file(p)
    if raw then
      ts = tonumber(raw)
      if ts then self.users[k] = ts end
      return ts
    end
  end
  return nil
end

function M:prune(now)
  now = now or os.time()
  local removed = 0
  for k, exp in pairs(self.mem) do
    if exp < now then
      self.mem[k] = nil
      removed = removed + 1
    end
  end
  if self.dir and fs.is_dir(self.dir) then
    for _, ent in ipairs(fs.readdir(self.dir)) do
      if ent.name:sub(1, 4) == "jti_" then
        local p = fs.join(self.dir, ent.name)
        local raw = fs.read_file(p)
        local exp = tonumber(raw) or 0
        if exp < now then
          fs.remove(p)
          removed = removed + 1
        end
      end
    end
  end
  return removed
end

return M
