-- Hot Module Replacement (HMR) source & stylesheet fingerprinter with content hashing & change tracking.
-- Works in push mode via DevServer SSE (GET /_lyn/hmr, Accept: text/event-stream) AND JSON poll fallback.
local fs = require("lyn.util.fs")
local crypto = require("lyn.util.crypto")
local json = require("lyn.util.json")
local Response = require("lyn.http.response")
local BrowserRuntime = require("lyn.runtime.browser_runtime")

local M = {}
M.__index = M

M.PATH = "/_lyn/hmr"
M.RECENT_SECONDS = 2
M.SKIP_DIRS = { node_modules = true, vendor = true, [".git"] = true, storage = true, [".lyn-cache"] = true }

-- Names a project to `lynlua serve --reuse` (the X-Lyn-Project header), without saying its path
function M.project_id(root)
  return crypto.sha256(fs.realpath(root) or root):sub(1, 16)
end

function M.new(project_or_file, public_dir, template_dirs)
  return setmetatable({
    source = project_or_file,
    public_dir = public_dir,
    template_dirs = template_dirs or {},
    hashes = {},       -- abs_path -> { mtime, size, hash }
    prev_files = nil,  -- abs_path -> entry_str (for changed[] diffing)
  }, M)
end

function M:entry(path)
  local st = fs.stat(path)
  if not st or not st.is_file then
    return path .. ":missing"
  end
  local cached = self.hashes[path]
  local now = os.time()
  local h
  if not cached or cached[1] ~= st.mtime or cached[2] ~= st.size or (now - st.mtime) <= M.RECENT_SECONDS then
    local data = fs.read_file(path) or ""
    h = crypto.sha256(data):sub(1, 16)
    self.hashes[path] = { st.mtime, st.size, h }
  else
    h = cached[3]
  end
  return string.format("%s:%d:%d:%s", path, st.mtime, st.size, h)
end

local function hash_entries(list)
  table.sort(list)
  return crypto.sha256(table.concat(list, "\n")):sub(1, 16)
end

function M:watch_list()
  local code = {}
  if type(self.source) == "table" and self.source.source_dirs then
    for dir in pairs(self.source:source_dirs()) do
      code[#code + 1] = dir
    end
  elseif type(self.source) == "string" then
    code[#code + 1] = self.source
  end
  for _, rf in ipairs(BrowserRuntime.files()) do
    code[#code + 1] = rf
  end
  local views = {}
  for _, d in ipairs(self.template_dirs) do
    if fs.is_dir(d) then views[#views + 1] = d end
  end
  local css = {}
  if self.public_dir and fs.is_dir(self.public_dir) then
    css[1] = self.public_dir
  end
  return { code = code, views = views, css = css }
end

function M:fingerprint()
  local t0 = fs.hrtime_ms()
  local code_entries = {}
  local css_entries = {}
  local current_map = {}

  local function add_file(path, bucket)
    local ent = self:entry(path)
    bucket[#bucket + 1] = ent
    current_map[path] = ent
  end

  if type(self.source) == "table" and self.source.source_dirs then
    for root in pairs(self.source:source_dirs()) do
      if fs.is_dir(root) then
        for _, f in ipairs(fs.walk(root, { extensions = { lynl = true, lua = true }, skip_dirs = M.SKIP_DIRS })) do
          add_file(f, code_entries)
        end
      else
        add_file(root, code_entries)
      end
    end
  elseif type(self.source) == "string" then
    add_file(self.source, code_entries)
  end

  for _, dir in ipairs(self.template_dirs) do
    if fs.is_dir(dir) then
      for _, f in ipairs(fs.walk(dir, { extensions = { lua = true, html = true }, skip_dirs = M.SKIP_DIRS })) do
        add_file(f, code_entries)
      end
    end
  end

  for _, rf in ipairs(BrowserRuntime.files()) do
    add_file(rf, code_entries)
  end

  if self.public_dir and fs.is_dir(self.public_dir) then
    for _, f in ipairs(fs.walk(self.public_dir, { extensions = { css = true }, skip_dirs = M.SKIP_DIRS })) do
      add_file(f, css_entries)
    end
  end

  -- Prune removed paths from in-memory hash cache
  for p in pairs(self.hashes) do
    if not current_map[p] then self.hashes[p] = nil end
  end

  local changed = {}
  if self.prev_files then
    local base = (type(self.source) == "table" and self.source.base_dir) and self.source:base_dir() or fs.getcwd()
    for p, ent in pairs(current_map) do
      if self.prev_files[p] ~= ent then
        changed[#changed + 1] = fs.relpath(p, base)
      end
    end
    for p in pairs(self.prev_files) do
      if not current_map[p] then
        changed[#changed + 1] = fs.relpath(p, base)
      end
    end
    table.sort(changed)
  end
  self.prev_files = current_map

  local scan_ms = math.floor((fs.hrtime_ms() - t0) * 100) / 100
  local fp = {
    code = hash_entries(code_entries),
    css = hash_entries(css_entries),
  }
  if #changed > 0 then
    fp.changed = json.array(changed)
    fp.timing = { scan = scan_ms, settle = 0, lag = scan_ms }
  end
  return fp
end

function M:snapshot()
  return self:fingerprint()
end

function M:response()
  local root = type(self.source) == "table" and self.source.base_dir and self.source:base_dir()
  return Response.new(200, {
    ["Content-Type"] = "application/json; charset=utf-8",
    ["Cache-Control"] = "no-store",
    ["X-Content-Type-Options"] = "nosniff",
    ["X-Lyn-Project"] = root and M.project_id(root) or nil,
  }, json.encode(self:fingerprint()))
end

return M
