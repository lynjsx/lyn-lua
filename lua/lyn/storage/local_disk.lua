-- Local filesystem storage disk with atomic writes, path-traversal & symlink escape protection,
-- and HMAC-SHA256 signed temporary download URLs.
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")
local crypto = require("lyn.util.crypto")
local Signing = require("lyn.auth.signing")

local M = {}
M.__index = M

-- Files are written 0600 and directories 0700 by default (H-30); pass file_mode/dir_mode to change that (for
-- example when a web server reads the directory directly).
function M.new(root, opts)
  opts = opts or {}
  local dir_mode = opts.dir_mode or fs.PRIVATE_DIR_MODE
  fs.mkdir_p(root, dir_mode)
  return setmetatable({
    root = fs.realpath(root) or root,
    url_prefix = (opts.url_prefix or "/storage"):gsub("/+$", ""),
    secret = opts.secret,
    file_mode = opts.file_mode or fs.PRIVATE_FILE_MODE,
    dir_mode = dir_mode,
  }, M)
end

-- Temporary URLs are signed with the "storage-url" purpose key (H-17).
local function url_sig(self, norm, exp)
  return Signing.mac("storage-url", norm .. "|" .. tostring(exp), self.secret)
end

function M:_normalize_key(rel)
  rel = tostring(rel or ""):gsub("\\", "/"):gsub("^/+", "")
  if rel == "" or rel:find("%z") then
    error("Invalid storage path: empty or NUL byte")
  end
  for seg in rel:gmatch("[^/]+") do
    if seg == ".." or seg == "." then
      error("Path traversal denied in storage path: " .. rel)
    end
  end
  return rel
end

function M:_resolve(rel, must_exist)
  local norm = self:_normalize_key(rel)
  local full = fs.join(self.root, norm)
  local real_root = fs.realpath(self.root) or self.root
  if must_exist then
    local real = fs.realpath(full)
    if not real then return nil, norm end
    if real ~= real_root and not str.starts_with(real, real_root .. "/") then
      error("Symlink escape denied: " .. rel)
    end
    return real, norm
  end
  -- Check parent directory symlink escape when writing
  local parent = fs.dirname(full)
  local cur = parent
  while cur and cur ~= "/" and cur ~= "." do
    if fs.exists(cur) then
      local rp = fs.realpath(cur)
      if rp and rp ~= real_root and not str.starts_with(rp, real_root .. "/") then
        error("Symlink escape denied in parent directory: " .. rel)
      end
      break
    end
    cur = fs.dirname(cur)
  end
  if fs.is_symlink(full) then
    local rp = fs.realpath(full)
    if rp and not str.starts_with(rp, real_root .. "/") then
      error("Symlink escape denied: " .. rel)
    end
  end
  return full, norm
end

function M:put(path, content)
  local full = self:_resolve(path, false)
  local ok, err = fs.write_atomic(full, tostring(content or ""), self.file_mode, self.dir_mode)
  if not ok then error("Storage put failed: " .. tostring(err)) end
  return true
end

function M:get(path)
  local full = self:_resolve(path, true)
  if not full or not fs.is_file(full) then return nil end
  return fs.read_file(full)
end

function M:exists(path)
  local ok, full = pcall(self._resolve, self, path, true)
  return ok and full ~= nil and fs.is_file(full)
end

function M:delete(path)
  local full = self:_resolve(path, true)
  if not full then return false end
  return fs.remove(full)
end

function M:size(path)
  local full = self:_resolve(path, true)
  if not full then return nil end
  local st = fs.stat(full)
  return st and st.size or nil
end

function M:last_modified(path)
  local full = self:_resolve(path, true)
  if not full then return nil end
  local st = fs.stat(full)
  return st and st.mtime or nil
end

function M:copy(from, to)
  local data = self:get(from)
  if data == nil then error("Source file not found: " .. tostring(from)) end
  return self:put(to, data)
end

function M:move(from, to)
  self:copy(from, to)
  self:delete(from)
  return true
end

function M:files(prefix)
  local base = self.root
  if prefix and prefix ~= "" then
    base = self:_resolve(prefix, true)
    if not base or not fs.is_dir(base) then return {} end
  end
  local real_root = fs.realpath(self.root) or self.root
  local found = fs.walk(base)
  local out = {}
  for _, p in ipairs(found) do
    local rp = fs.realpath(p)
    if rp and str.starts_with(rp, real_root .. "/") then
      out[#out + 1] = rp:sub(#real_root + 2)
    end
  end
  table.sort(out)
  return out
end

function M:url(path)
  local norm = self:_normalize_key(path)
  return self.url_prefix .. "/" .. norm
end

function M:temporary_url(path, ttl_seconds)
  local norm = self:_normalize_key(path)
  local exp = os.time() + (tonumber(ttl_seconds) or 300)
  local sig = url_sig(self, norm, exp)
  return self.url_prefix .. "/" .. norm .. "?expires=" .. exp .. "&sig=" .. sig
end

function M:verify_temporary_url(path, expires, sig)
  local ok_norm, norm = pcall(self._normalize_key, self, path)
  if not ok_norm then return false end
  local exp = tonumber(expires)
  if not exp or exp < os.time() then return false end
  if type(sig) ~= "string" or sig == "" then return false end
  return crypto.timing_safe_equal(sig, url_sig(self, norm, exp))
end

function M:path(rel)
  local full = self:_resolve(rel, false)
  return full
end

return M
