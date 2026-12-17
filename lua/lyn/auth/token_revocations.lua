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
    local p = fs.join(self.dir, "jti_" .. crypto.sha256(tostring(jti)))
    fs.write_private(p, tostring(exp))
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
  local k = tostring(user_id)
  local ts = math.max(tonumber(before_ts) or os.time(), self:user_revoked_before(k) or 0) -- never moves back
  self.users[k] = ts
  if self.dir then
    fs.write_private(fs.join(self.dir, "usr_" .. crypto.sha256(k)), tostring(ts))
  end
end

function M:user_revoked_before(user_id)
  local k = tostring(user_id)
  local ts = self.users[k]
  if self.dir then
    -- Always read: another process may have revoked the user's tokens again since this one last looked.
    local raw = fs.read_file(fs.join(self.dir, "usr_" .. crypto.sha256(k)))
    local file_ts = raw and tonumber(raw) or nil
    if file_ts and (not ts or file_ts > ts) then
      ts = file_ts
      self.users[k] = ts
    end
  end
  return ts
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
