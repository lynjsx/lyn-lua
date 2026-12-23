-- File-backed & in-memory token revocation store with mtime/TTL expiry and pruning. A file that is there and can't be
-- read counts: the token, or all of that user, is refused until it can be read again, is written anew or is deleted.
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

-- The time in a file: nil when there is no file, false when there is one that can't be read
local function time_in(path)
  local raw, why = fs.read_file(path)
  local time = raw and tonumber(raw)
  if time then return time end
  if not raw and tostring(why):find("No such file or directory", 1, true) then return nil end
  io.stderr:write("[lyn] Tokens are refused, because " .. path .. " says which were revoked and can't be read\n")
  return false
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
    local file_exp = time_in(p)
    if file_exp == false then return true end
    if file_exp then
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
  local ts, had = tonumber(before_ts) or os.time(), self:user_revoked_before(k)
  if had == math.huge then had = self.users[k] end
  if had then ts = math.max(ts, had) end -- never moves back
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
    local file_ts = time_in(fs.join(self.dir, "usr_" .. crypto.sha256(k)))
    if file_ts == false then return math.huge end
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
        local exp = time_in(p)
        if exp and exp < now then
          fs.remove(p)
          removed = removed + 1
        end
      end
    end
  end
  return removed
end

return M
