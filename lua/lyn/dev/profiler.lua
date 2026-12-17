-- Dev Request & SQL Query Profiler ring buffer (80 entries) with automatic secret redaction.
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local crypto = require("lyn.util.crypto")

local M = {}
M.__index = M

M.MAX_ENTRIES = 80
-- Requests are kept in memory (Studio reads them there) and written to the file at most this often (DC-23: writing
-- 80 entries after every request cost more than the request); the dev server writes what is left when idle
M.SAVE_INTERVAL_MS = 1000

local SENSITIVE_HEADERS = {
  cookie = true, ["set-cookie"] = true, authorization = true,
  ["x-csrf-token"] = true, ["x-api-key"] = true, ["proxy-authorization"] = true,
}

local SENSITIVE_KEYS = {
  "password", "passwd", "secret", "token", "api_key", "apikey", "private_key", "credit_card",
}

local function is_sensitive_key(k)
  local low = tostring(k or ""):lower()
  for _, pat in ipairs(SENSITIVE_KEYS) do
    if low:find(pat, 1, true) then return true end
  end
  return false
end

-- A copy of a request or response body for the profiler: secrets hidden, at most PREVIEW_DEPTH levels deep and
-- PREVIEW_ITEMS keys a level (what is cut becomes "…"). Never the value itself: a body nested 100 deep, kept as it
-- was, made every later save fail, and with it every later request (DC-01).
M.PREVIEW_DEPTH = 8
M.PREVIEW_ITEMS = 200

local function redact_table(tbl, depth)
  depth = depth or 0
  if type(tbl) ~= "table" then return tbl end
  if depth >= M.PREVIEW_DEPTH then return "…" end
  local out = {}
  local n = 0
  for k, v in pairs(tbl) do
    n = n + 1
    if n > M.PREVIEW_ITEMS then
      out["…"] = "…"
      break
    end
    if type(k) ~= "string" and type(k) ~= "number" then
      k = tostring(k)
    end
    if is_sensitive_key(k) then
      out[k] = "••••••••"
    elseif type(v) == "table" then
      out[k] = json.is_null(v) and v or redact_table(v, depth + 1)
    elseif type(v) == "string" or type(v) == "number" or type(v) == "boolean" then
      out[k] = v
    else
      out[k] = tostring(v)
    end
  end
  return out
end

-- A URI with the values of sensitive query parameters hidden.
local function redact_uri(uri)
  return (tostring(uri or ""):gsub("([?&])([^=&#]+)=([^&#]*)", function(sep, k, _)
    if is_sensitive_key(str.url_decode(k)) then return sep .. k .. "=••••••••" end
  end))
end

function M.new(cache_dir)
  local storage_file = cache_dir and fs.join(cache_dir, "profiler.json") or nil
  local inst = setmetatable({
    file = storage_file,
    _entries = {},
    _last_compile = nil,
  }, M)
  inst:load()
  return inst
end

function M:load()
  if self.file and fs.is_file(self.file) then
    local raw = fs.read_file(self.file)
    local dec = raw and json.decode(raw)
    if type(dec) == "table" then
      self._entries = dec.entries or {}
      self._last_compile = dec.lastCompile
    end
  end
end

-- Writes the entries to the file (0600, H-30: requests, SQL bindings and sessions). An entry that can't be written
-- is dropped rather than kept, so that one odd request never stops the profiler or the requests after it.
function M:save()
  if not self.file then return end
  local ok, data = pcall(json.encode, { entries = json.array(self._entries), lastCompile = self._last_compile })
  if not ok then
    local kept = {}
    for _, e in ipairs(self._entries) do
      if pcall(json.encode, e) then kept[#kept + 1] = e end
    end
    self._entries = kept
    ok, data = pcall(json.encode, { entries = json.array(self._entries), lastCompile = self._last_compile })
    if not ok then return end
  end
  pcall(fs.write_private, self.file, data)
end

-- Saves now if the last save is SAVE_INTERVAL_MS old, else leaves it to flush()
function M:save_soon()
  self._dirty = true
  local now = fs.hrtime_ms()
  if now - (self._saved_ms or 0) >= M.SAVE_INTERVAL_MS then self:flush(true) end
end

-- Writes entries recorded since the last save, if any: once SAVE_INTERVAL_MS has passed since that save, or now
-- with force
function M:flush(force)
  if not self._dirty then return end
  if not force and fs.hrtime_ms() - (self._saved_ms or 0) < M.SAVE_INTERVAL_MS then return end
  self._dirty = false
  self._saved_ms = fs.hrtime_ms()
  self:save()
end

function M:record_compile(duration_ms, compiled_files, total_files)
  self._last_compile = {
    durationMs = math.floor((duration_ms or 0) * 100) / 100,
    compiledFiles = compiled_files or 0,
    totalFiles = total_files or 0,
    time = os.date("%H:%M:%S"),
  }
  self:save()
end

function M:last_compile()
  return self._last_compile
end

function M:record(req, res, route_info, queries, duration_ms, error_msg)
  local Auth = require("lyn.auth.auth")
  local Context = require("lyn.runtime.context")

  local red_headers = {}
  for k, v in pairs(req.headers or {}) do
    red_headers[k] = SENSITIVE_HEADERS[k:lower()] and "••••••••" or v
  end

  local red_resp_headers = {}
  for k, v in pairs(res.headers or {}) do
    red_resp_headers[k] = SENSITIVE_HEADERS[k:lower()] and "••••••••" or v
  end

  local total_sql_ms = 0
  local clean_queries = json.array({})
  for i, q in ipairs(queries or {}) do
    total_sql_ms = total_sql_ms + (q.durationMs or 0)
    clean_queries[i] = {
      connection = q.connection or "default",
      sql = q.sql,
      bindings = json.array(q.bindings or {}),
      durationMs = q.durationMs or 0,
      rows = q.rows or 0,
    }
  end

  local req_body_preview = nil
  local j = req:json()
  if j then
    req_body_preview = redact_table(j)
  elseif next(req.form or {}) ~= nil then
    req_body_preview = redact_table(req.form)
  elseif (req:header("content-type") or ""):lower():find("multipart/", 1, true) then
    req_body_preview = "(multipart, " .. #req.body .. " bytes)"
  elseif req.body and req.body ~= "" then
    req_body_preview = req.body:sub(1, 1024)
  end

  local resp_preview = nil
  local ct = (res:header("content-type") or ""):lower()
  if ct:find("application/json", 1, true) then
    local parsed = json.decode(res.body)
    resp_preview = parsed and redact_table(parsed) or res.body:sub(1, 1024)
  elseif ct:find("text/plain", 1, true) then
    resp_preview = res.body:sub(1, 512)
  end

  local u = Auth.user()
  local user_summary = nil
  if type(u) == "table" then
    user_summary = { id = u.id, name = u.name, email = u.email, role = u.role }
  end

  local entry = {
    id = crypto.random_hex(6),
    time = os.date("%H:%M:%S"),
    method = req.method,
    uri = redact_uri(req.uri),
    path = req.path,
    status = res.status,
    durationMs = duration_ms or 0,
    queryCount = #clean_queries,
    totalSqlMs = math.floor(total_sql_ms * 100) / 100,
    memoryMb = math.floor((collectgarbage("count") / 1024) * 100) / 100,
    ip = req.ip,
    error = error_msg,
    route = route_info or {},
    headers = json.object(red_headers),
    params = {
      route = json.object(req.route_params or {}),
      query = json.object(redact_table(req.query or {})),
      body = req_body_preview,
    },
    context = {
      user = user_summary,
      isImpersonating = Auth.is_impersonating(),
      values = json.object(redact_table(Context.all_values())),
    },
    queries = clean_queries,
    response = {
      size = #res.body,
      headers = json.object(red_resp_headers),
      preview = resp_preview,
    },
  }

  table.insert(self._entries, 1, entry)
  while #self._entries > M.MAX_ENTRIES do
    table.remove(self._entries)
  end
  self:save_soon()
  return entry
end

function M:entries()
  return self._entries
end

function M:clear()
  self._entries = {}
  self:save()
end

return M
