-- The last requests of the dev server, for Lyn Studio: parameters, headers, body, route, context, user, SQL queries
-- with their bindings, response and error. Kept in memory and in a private file of the cache folder.
--
-- Secrets are taken out before anything is kept: sensitive headers and keys; server function arguments, which are sent
-- by position, through the function's parameter names; SQL bindings that go to a sensitive column or look like a
-- password hash. What isn't parsed (cut-off JSON, a form, a page) is redacted as text, and a value redacted in one
-- place is redacted wherever else the entry repeats it: the URL, a header, an error message.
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

local MASK = "••••••••"
M.MASK = MASK
local MAX_BODY, MAX_PREVIEW, MAX_TEXT = 4096, 512, 1024

local SENSITIVE_HEADERS = {
  cookie = true, ["set-cookie"] = true, authorization = true,
  ["x-csrf-token"] = true, ["x-api-key"] = true, ["proxy-authorization"] = true,
}

local SENSITIVE_KEYS = {
  "password", "passwd", "pwd", "passphrase", "secret", "token", "apikey", "privatekey", "credential", "authorization",
  "creditcard", "cardnumber", "cvv",
}

local function is_sensitive_key(k)
  k = tostring(k or "")
  local low = k:gsub("[^%w]+", ""):lower() -- apiKey, api_key, api-key
  for _, word in ipairs(SENSITIVE_KEYS) do
    if low:find(word, 1, true) then return true end
  end
  return (" " .. k:lower() .. " "):find("[^%a]ssn[^%a]") ~= nil -- not className
end
M.is_sensitive_key = is_sensitive_key

-- The first `bytes` of a text, without half a character at the end
local function cut(text, bytes)
  if #text <= bytes then return text end
  text = text:sub(1, bytes)
  return (text:gsub("[\194-\244][\128-\191]*$", function(tail)
    local first = tail:byte()
    local len = first >= 240 and 4 or (first >= 224 and 3 or 2)
    if #tail < len then return "" end
  end)) .. "…"
end

-- A copy of a request or response body for the profiler: secrets hidden, at most PREVIEW_DEPTH levels deep and
-- PREVIEW_ITEMS keys a level (what is cut becomes "…"). Never the value itself: a body nested 100 deep, kept as it
-- was, made every later save fail, and with it every later request (DC-01).
M.PREVIEW_DEPTH = 8
M.PREVIEW_ITEMS = 200

-- ---------------------------------------------------------------------------------------------------------------
-- The secrets of one request
-- ---------------------------------------------------------------------------------------------------------------

local Secrets = {}
Secrets.__index = Secrets

local function as_text(value)
  if type(value) == "number" then return json.encode_number(value) end
  return type(value) == "string" and value or nil
end

function Secrets:remember(value)
  local text = as_text(value)
  if text and text ~= "" and (type(value) == "string" or #text >= 4) then self.values[text] = true end
end

function Secrets:collect(value, key, depth)
  depth = depth or 0
  if depth > 8 then return end
  if type(value) == "table" then
    for k, v in pairs(value) do self:collect(v, type(k) == "string" and k or key, depth + 1) end
  elseif key and is_sensitive_key(key) then
    self:remember(value)
  end
end

-- Takes the remembered values out of a text (not ones so short that they are in every text)
function Secrets:forget(text)
  local forms = {}
  for secret in pairs(self.values) do
    if #secret >= 4 then
      for _, form in ipairs({ secret, str.raw_url_encode(secret), str.url_encode(secret), json.encode(secret):sub(2, -2),
        str.escape_html(secret) }) do
        forms[#forms + 1] = form
      end
    end
  end
  table.sort(forms, function(a, b) return #a > #b end)
  for _, form in ipairs(forms) do text = text:gsub(str.lua_pattern(form), MASK) end
  return text
end

-- (strings: what is remembered goes from them too, "wrong password hunter2")
function Secrets:string(value) return cut(next(self.values) and self:forget(value) or value, MAX_TEXT) end

function Secrets:table(tbl, depth)
  depth = depth or 0
  if type(tbl) ~= "table" then return type(tbl) == "string" and self:string(tbl) or tbl end
  if depth >= M.PREVIEW_DEPTH then return "…" end
  local out = {}
  if json.is_array(tbl) then json.array(out) end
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
    if type(k) == "string" and is_sensitive_key(k) then
      out[k] = MASK
    elseif type(v) == "table" then
      if json.is_null(v) then out[k] = v else out[k] = self:table(v, depth + 1) end
    elseif type(v) == "string" then
      out[k] = self:string(v)
    elseif type(v) == "number" or type(v) == "boolean" then
      out[k] = v
    else
      out[k] = tostring(v)
    end
  end
  return out
end

-- The content of the quoted text that opens at `at`, and where it ends; nil when the closing quote is missing
local function quoted_end(text, at)
  local i = at + 1
  while true do
    i = text:find('["\\]', i)
    if not i then return nil end
    if text:sub(i, i) == '"' then return i end
    i = i + 2
  end
end

-- "password": "abc, also when the end is missing
local function mask_json(text)
  local out, from, at = {}, 1, 1
  while true do
    at = text:find('"', at, true)
    if not at then break end
    local close = quoted_end(text, at)
    local value_at = close and text:match('^%s*:%s*()', close + 1)
    if not value_at then
      at = at + 1
    else
      local key, first = text:sub(at + 1, close - 1), text:sub(value_at, value_at)
      local secret = is_sensitive_key(key)
      if (first == "[" or first == "{") and (secret or key == "args") then
        -- Where it ends isn't known, and arguments go by position: all that follows goes
        out[#out + 1] = text:sub(from, value_at) .. MASK
        return table.concat(out)
      end
      local value_end
      if first == '"' then
        value_end = quoted_end(text, value_at) or #text
      else
        value_end = (text:find('[%s,}%]"%[{]', value_at) or #text + 1) - 1
      end
      if secret and value_end >= value_at then
        out[#out + 1] = text:sub(from, value_at - 1) .. MASK
        from = value_end + 1
      end
      at = math.max(value_end + 1, value_at)
    end
  end
  return table.concat(out) .. text:sub(from)
end

-- The parts of a multipart body, named in a header with an empty line after it
local function mask_parts(text)
  local out, from = {}, 1
  while true do
    local _, name_end, name = text:find('%f[%w]name="([^"]*)"', from)
    if not name_end then break end
    local _, head_end = text:find("\r?\n\r?\n", name_end)
    if not head_end then break end
    local value_end = (text:find("\r?\n%-%-", head_end + 1) or #text + 1) - 1
    if is_sensitive_key(name) then
      out[#out + 1] = text:sub(from, head_end) .. MASK
      from = value_end + 1
    else
      out[#out + 1] = text:sub(from, name_end)
      from = name_end + 1
    end
  end
  return table.concat(out) .. text:sub(from)
end

-- Redacts the values of sensitive names in text that isn't parsed: JSON that is cut off or broken, a form or a URL's
-- query, the parts of a multipart body, the fields of a page; and tokens and password hashes anywhere
function Secrets:text(text)
  text = mask_json(self:forget(tostring(text)))
  text = text:gsub("([^=&?;%s\"<>]+)=([^&;%s\"<>]+)", function(key, value)
    if is_sensitive_key(str.url_decode(key)) then return key .. "=" .. MASK end
  end)
  text = mask_parts(text)
  for _, attr in ipairs({ "value", "content" }) do
    text = text:gsub('(%f[%w]name="([^"]*)"[^<>]-%s' .. attr .. '=")[^"]+', function(before, key)
      if is_sensitive_key(key) then return before .. MASK end
    end)
  end
  return (text:gsub("%$2[abxy]%$[^%s\"'<>&]+", MASK):gsub("%$argon2id?%$[^%s\"'<>&]+", MASK)
    :gsub("%$lyn%$[^%s\"'<>&]+", MASK):gsub("%f[%w]eyJ[%w_-]+%.[%w_-]+%.?[%w_-]*", MASK))
end

function Secrets:headers(headers)
  local out = {}
  for name, value in pairs(headers or {}) do
    local secret = SENSITIVE_HEADERS[tostring(name):lower()] or is_sensitive_key(name)
    out[name] = secret and MASK or self:text(value) -- Referer and Location have URLs
  end
  return json.object(out)
end

-- The arguments of {"fn": ..., "args": [...]} and of each call of a batch, by the server function's parameter names:
-- the browser sends them by position, so their keys say nothing
function Secrets:rpc(payload)
  if type(payload.batch) == "table" then
    for i, call in ipairs(payload.batch) do
      if type(call) == "table" then payload.batch[i] = self:rpc(call) end
    end
    return payload
  end
  if type(payload.fn) ~= "string" or type(payload.args) ~= "table" then return payload end
  local sym = require("lyn.runtime.server_registry").get_symbol(payload.fn)
  local params = sym and sym.params
  local args = json.array({})
  for i = 1, #payload.args do
    local value = payload.args[i]
    local param = params and (params[i] or params[#params])
    -- A function that isn't there can't be matched by name: keep nothing that could be a secret
    local secret = (params == nil and type(value) == "string") or (param and is_sensitive_key(param.name))
    if secret then self:remember(value) end
    args[i] = secret and MASK or value
  end
  if #args > 0 or next(payload.args) == nil then payload.args = args end
  return payload
end

-- A statement without the texts and comments in it, and with none of ? ( ) , in its quoted names: each of those that is
-- left means what it says
local function plain_sql(sql)
  local out, from = {}, 1
  while true do
    local at, _, open = sql:find("(['\"`%[%-/])", from)
    if not at then break end
    local close, instead
    if open == "-" or open == "/" then
      if sql:sub(at, at + 1) == "--" then
        close = (sql:find("\n", at, true) or #sql + 1) - 1
      elseif sql:sub(at, at + 1) == "/*" then
        close = select(2, sql:find("*/", at + 2, true)) or #sql
      end
      instead = close and " " or open
    else
      close = sql:find(open == "[" and "]" or open, at + 1, true) or #sql -- (a doubled quote is two quoted parts)
      instead = open == "'" and "''" or sql:sub(at, close):gsub("[?(),]", "_")
    end
    out[#out + 1] = sql:sub(from, at - 1) .. instead
    from = (close or at) + 1
  end
  return table.concat(out) .. sql:sub(from)
end

-- INSERT INTO t (a, b) VALUES (1, ?), (?, lower(?)): the column of each ? in the rows by where it is in `plain`, and
-- where the rows end
local function inserted_columns(plain)
  local verb, list, at = plain:match("^%s*(%a+)%s[^(]-%(([^)]*)%)%s*[vV][aA][lL][uU][eE][sS]()")
  if not verb or (verb:upper() ~= "INSERT" and verb:upper() ~= "REPLACE") then return {}, 0 end
  local names, out, depth, column = {}, {}, 0, 1
  for name in list:gmatch("[^,]+") do names[#names + 1] = str.trim(name):gsub('^["`%[]', ""):gsub('["`%]]$', "") end
  while true do
    local found, _, c = plain:find("([^%s])", at)
    if not found or (depth == 0 and c ~= "(" and c ~= ",") then return out, found or #plain + 1 end
    if c == "(" then
      depth = depth + 1
      if depth == 1 then column = 1 end
    elseif c == ")" then
      depth = depth - 1
    elseif c == "," and depth == 1 then
      column = column + 1
    elseif c == "?" then
      out[found] = names[column]
    end
    at = found + 1
  end
end

-- The column each ? of a statement is compared with or inserted into; nil when unknown
local function placeholder_columns(sql)
  local plain = plain_sql(sql)
  local inserted, rows_end = inserted_columns(plain)
  local out, at, n = {}, 0, 0
  while true do
    at = plain:find("?", at + 1, true)
    if not at then break end
    n = n + 1
    if at < rows_end then
      out[n] = inserted[at]
    else
      local before = plain:sub(1, at - 1)
      local tail = before:sub(-120):gsub("%(%s*[%?%s,]*$", ""):gsub("%s+[iI][nN]%s*$", " ="):gsub("%s+[lL][iI][kK][eE]%s*$", " =")
      out[n] = tail:match("([%a_][%w_]*)[\"`%]]?%s*[=<>!]+%s*$")
    end
  end
  return out
end

function Secrets:query(q)
  local sql = tostring(q.sql or "")
  local columns = placeholder_columns(sql)
  local bindings = json.array({})
  for i, value in ipairs(q.bindings or {}) do
    local text = as_text(value)
    local secret = (columns[i] and is_sensitive_key(columns[i]))
      or (text and (self.values[text] or text:find("^%$2[abxy]%$") or text:find("^%$argon2") or text:find("^%$lyn%$")))
    if secret then
      bindings[i] = MASK
    else
      bindings[i] = type(value) == "string" and cut(value, MAX_TEXT) or value
    end
  end
  return {
    connection = q.connection or "default",
    sql = self:forget(sql),
    bindings = bindings,
    durationMs = q.durationMs or 0,
    rows = q.rows or 0,
  }
end

-- ---------------------------------------------------------------------------------------------------------------
-- The profiler
-- ---------------------------------------------------------------------------------------------------------------

-- opts.params_of: fn(path), the parameters of the page at that path, to find the secrets of /reset/{token} in a Referer
function M.new(cache_dir, opts)
  local inst = setmetatable({
    file = cache_dir and fs.join(cache_dir, "profiler.json") or nil,
    params_of = opts and opts.params_of,
    _entries = {},
  }, M)
  inst:load()
  return inst
end

function M:load()
  if self.file and fs.is_file(self.file) then
    local raw = fs.read_file(self.file)
    local saved = raw and json.decode(raw)
    if type(saved) == "table" and type(saved.entries) == "table" then self._entries = saved.entries end
  end
end

-- Writes the entries to the file (0600, H-30: requests, SQL bindings and sessions). An entry that can't be written
-- is dropped rather than kept, so that one odd request never stops the profiler or the requests after it.
function M:save()
  if not self.file then return end
  local ok, data = pcall(json.encode, { entries = json.array(self._entries) })
  if not ok then
    local kept = {}
    for _, e in ipairs(self._entries) do
      if pcall(json.encode, e) then kept[#kept + 1] = e end
    end
    self._entries = kept
    data = json.encode({ entries = json.array(kept) })
  end
  fs.write_private(self.file, data)
end

function M:save_soon()
  self._dirty = true
  self:flush()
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

local function body_preview(req, secrets)
  local body = req.body or ""
  if str.trim(body) == "" then return nil end
  local parsed = req:json()
  if type(parsed) ~= "table" and next(req.form or {}) ~= nil then parsed = req.form end
  if type(parsed) == "table" then
    secrets:collect(parsed)
    local shown = secrets:table(parsed)
    if parsed.fn ~= nil or parsed.batch ~= nil then
      shown = secrets:rpc(shown)
      return shown, shown
    end
    return shown
  end
  if (req:header("content-type") or ""):lower():find("multipart/", 1, true) then
    return "(multipart, " .. #body .. " bytes)"
  end
  return secrets:text(cut(body, MAX_BODY))
end

local TEXT_TYPES = { "^text/", "json", "javascript", "xml" }

local function response_preview(res, secrets)
  local body = type(res.body) == "string" and res.body or ""
  if body == "" then return nil end
  local ctype = (res:header("content-type") or ""):lower()
  if ctype:find("json", 1, true) then
    local parsed = json.decode(body)
    if type(parsed) == "table" then return secrets:table(parsed) end
  end
  for _, pattern in ipairs(TEXT_TYPES) do
    -- (the known secrets go before the cut, which could leave half of one)
    if ctype:find(pattern) then return secrets:text(cut(secrets:forget(body:sub(1, 65536)), MAX_PREVIEW)) end
  end
  return nil
end

-- The page the visitor came from or is sent to: what its address has as a secret
function M:_linked_params(url)
  local path = type(url) == "string" and self.params_of and url:gsub("^%a[%w+.-]*://[^/?#]*", ""):match("^/[^?#]*")
  if not path then return nil end
  local ok, params = pcall(self.params_of, path)
  return ok and type(params) == "table" and params or nil
end

function M:record(req, res, route_info, queries, duration_ms, error_msg)
  local Auth = require("lyn.auth.auth")
  local Context = require("lyn.runtime.context")
  local secrets = setmetatable({ values = {} }, Secrets)
  secrets:collect(req.query)
  secrets:collect(req.route_params)
  secrets:collect(self:_linked_params(req:header("referer")))
  secrets:collect(self:_linked_params(res:header("location")))
  local body, rpc = body_preview(req, secrets)

  local total_sql_ms, clean_queries = 0, json.array({})
  for i, q in ipairs(queries or {}) do
    total_sql_ms = total_sql_ms + (q.durationMs or 0)
    if i <= 50 then clean_queries[i] = secrets:query(q) end
  end

  local u = Auth.user()
  local route = secrets:table(route_info or {})
  route.params = json.object(secrets:table(req.route_params or {}))

  local entry = {
    id = crypto.random_hex(6),
    time = os.date("%H:%M:%S"),
    timestamp = math.floor(fs.hrtime_ms()) / 1000,
    method = req.method,
    uri = secrets:text(req.uri or ""),
    path = secrets:forget(req.path or ""),
    status = res.status,
    durationMs = tonumber(duration_ms) or 0,
    queryCount = #(queries or {}),
    totalSqlMs = math.floor(total_sql_ms * 100) / 100,
    memoryMb = math.floor((collectgarbage("count") / 1024) * 100) / 100,
    ip = req.ip,
    error = error_msg and secrets:text(error_msg) or json.null,
    route = route,
    headers = secrets:headers(req.headers),
    params = {
      route = route.params,
      query = json.object(secrets:table(req.query or {})),
      body = body == nil and json.null or body,
      rpc = rpc or json.null,
    },
    context = {
      user = type(u) == "table" and { id = Auth.account(u).id, name = u.name, email = u.email, role = u.role } or json.null,
      isImpersonating = Auth.is_impersonating(),
      values = json.object(secrets:table(Context.all_values())),
    },
    queries = clean_queries,
    response = {
      status = res.status,
      size = #(res.body or ""),
      headers = secrets:headers(res.headers),
      preview = response_preview(res, secrets) or json.null,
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
