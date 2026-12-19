-- Global helper functions automatically in scope inside compiled .lynl components & endpoints.
local str = require("lyn.util.str")
local json = require("lyn.util.json")
local ZIndex = require("lyn.runtime.z_index")
local Env = require("lyn.config.env")
local Config = require("lyn.config.config")

local M = {}

M.env = Env.get
M.config = Config.get
M.escape_html = str.escape_html
M.urlencode = str.url_encode
M.rawurlencode = str.raw_url_encode
M.trim = str.trim
M.split = str.split
M.str_contains = str.contains
M.str_starts_with = str.starts_with
M.str_ends_with = str.ends_with
M.json_encode = json.encode
M.json_decode = function(s) return (json.decode(s)) end
M.z_index = ZIndex.layer
M.z_index_next = ZIndex.next
M.z_index_current = ZIndex.current
M.z_index_release = ZIndex.release

function M.db(table_name, connection)
  local Db = require("lyn.db.db")
  return Db.table(table_name, connection)
end

function M.validate(data, rules, messages)
  local Validator = require("lyn.validation.validator")
  return Validator.validate(data, rules, messages)
end

function M.dispatch(job_name, payload, opts)
  local Queue = require("lyn.queue.queue")
  return Queue.dispatch(job_name, payload, opts)
end

function M.job_progress(job_id, connection)
  local Queue = require("lyn.queue.queue")
  return Queue.progress(job_id, connection)
end

function M.is_allowed(key, user)
  local Permissions = require("lyn.permissions")
  return Permissions.allowed(key, user)
end
M.isAllowed = M.is_allowed

function M.navigate(url)
  -- Server-side fallback triggers Page.redirect
  local Page = require("lyn.runtime.page")
  Page.redirect(url)
end

function M.str_replace(search, replace, subject)
  search = tostring(search or "")
  if search == "" then return tostring(subject or "") end
  local pat = search:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
  local rep = tostring(replace or ""):gsub("%%", "%%%%")
  return (tostring(subject or ""):gsub(pat, rep))
end

-- |n| rounded to `decimals` places, half away from zero on the exact value of the double (as the browser's toFixed
-- does: 0.125 -> "0.13", 1.005 -> "1.00" because 1.005 is 1.00499999...). Digits of %.99f: exact for these sizes.
local function fixed_away(a, decimals)
  local s = string.format("%.99f", a)
  local ip, fp = s:match("^(%d+)%.(%d+)$")
  local keep = ip .. fp:sub(1, decimals)
  if fp:byte(decimals + 1) >= 53 then -- "5" or more: up (a tie goes away from zero)
    local digits = {}
    for i = 1, #keep do digits[i] = keep:byte(i) - 48 end
    local i = #digits
    while i >= 1 do
      if digits[i] == 9 then digits[i] = 0; i = i - 1 else digits[i] = digits[i] + 1; break end
    end
    if i == 0 then table.insert(digits, 1, 1) end
    for k = 1, #digits do digits[k] = string.char(48 + digits[k]) end
    keep = table.concat(digits)
  end
  local int_len = #keep - decimals
  return keep:sub(1, int_len), keep:sub(int_len + 1)
end

-- number_format(n, decimals = 0, dec_point = ".", thousands_sep = ","): rounds half away from zero (DC-06); never
-- "-0"; the same digits as the browser for every double, 1e21 and up included
function M.number_format(num, decimals, dec_point, thousands_sep)
  decimals = math.min(99, math.max(0, math.floor(tonumber(decimals) or 0)))
  dec_point = dec_point == nil and "." or tostring(dec_point)
  thousands_sep = thousands_sep == nil and "," or tostring(thousands_sep)
  local n = tonumber(num) or 0
  if n ~= n then return "nan" end
  if n == math.huge or n == -math.huge then return n > 0 and "inf" or "-inf" end
  local int_p, frac_p = fixed_away(math.abs(n), decimals)
  int_p = int_p:gsub("^0+(%d)", "%1")
  local zero = not (int_p .. frac_p):find("[1-9]")
  local neg = (n < 0 and not zero) and "-" or ""
  local groups = {}
  local first = #int_p % 3
  if first > 0 then groups[1] = int_p:sub(1, first) end
  for i = first + 1, #int_p, 3 do groups[#groups + 1] = int_p:sub(i, i + 2) end
  local grouped = table.concat(groups, thousands_sep)
  if decimals > 0 then
    return neg .. grouped .. dec_point .. frac_p
  end
  return neg .. grouped
end

function M.sprintf(fmt, ...)
  return string.format(fmt, ...)
end

function M.len(v)
  if v == nil then return 0 end
  if type(v) == "string" then return #v end
  if type(v) == "table" then
    local n = 0
    for _ in pairs(v) do n = n + 1 end
    return n
  end
  return 0
end
M.count = M.len

function M.table_map(t, fn)
  local out = {}
  for i, v in ipairs(t or {}) do
    out[i] = fn(v, i)
  end
  return out
end

function M.table_filter(t, fn)
  local out = {}
  for i, v in ipairs(t or {}) do
    if fn then
      if fn(v, i) then out[#out + 1] = v end
    elseif v then
      out[#out + 1] = v
    end
  end
  return out
end

function M.table_reduce(t, fn, init)
  local acc = init
  for k, v in pairs(t or {}) do
    acc = fn(acc, v, k)
  end
  return acc
end

function M.table_find(t, fn)
  for k, v in pairs(t or {}) do
    if type(fn) == "function" then
      if fn(v, k) then return v end
    elseif v == fn then
      return v
    end
  end
  return nil
end

function M.table_contains(t, needle)
  for _, v in pairs(t or {}) do
    if v == needle then return true end
  end
  return false
end

function M.table_keys(t)
  return str.keys(t)
end

function M.table_values(t)
  local out = {}
  for _, v in pairs(t or {}) do out[#out + 1] = v end
  return out
end

function M.table_sum(t)
  local s = 0
  for _, v in pairs(t or {}) do s = s + (tonumber(v) or 0) end
  return s
end

function M.table_slice(t, first, last)
  local out = {}
  local n = #(t or {})
  local s = math.max(1, first or 1)
  local e = math.min(n, last or n)
  for i = s, e do out[#out + 1] = t[i] end
  return out
end

function M.table_reverse(t)
  local out = {}
  local n = #(t or {})
  for i = n, 1, -1 do out[#out + 1] = t[i] end
  return out
end

-- ---------------------------------------------------------------------------------------------------------------
-- The other helpers browser code has (runtime/lua.js, LuaToJs.BUILTINS): the same names and results on the server,
-- so a derived local or markup that uses one renders there too (DC-03). Strings are bytes, as Lua's are.
-- ---------------------------------------------------------------------------------------------------------------

-- A value as these helpers read a string: nil and false are "", true is "1", numbers as tostring() writes them
local function sv(v)
  if v == nil or v == false then return "" end
  if v == true then return "1" end
  if type(v) == "table" then return "Array" end
  return tostring(v)
end

local function num(v)
  return tonumber(v) or 0
end

function M.strlen(s) return #sv(s) end
-- Characters (code points), as validate()'s min/max count them; an invalid byte counts as one
function M.utf8_len(s) return str.utf8_len(sv(s)) end
function M.strtolower(s) return (sv(s):lower()) end
function M.strtoupper(s) return (sv(s):upper()) end
function M.ltrim(s) return (sv(s):gsub("^[ \t\n\v\f\r]+", "")) end
function M.rtrim(s) return str.rtrim(sv(s)) end
M.trim = function(s) return str.trim(sv(s)) end
function M.explode(sep, s) return str.split(sv(s), sv(sep)) end

-- implode(sep, list) or implode(list): the list's items (t[1], t[2], ...), joined
function M.implode(sep, t)
  if t == nil then t, sep = sep, "" end
  local out = {}
  for i, v in ipairs(type(t) == "table" and t or {}) do out[i] = sv(v) end
  return table.concat(out, sv(sep))
end

-- substr(s, start, length): PHP's, on bytes (start is 0-based; a negative start or length counts from the end)
function M.substr(s, start, length)
  s = sv(s)
  local n = #s
  local st = math.floor(num(start))
  if st < 0 then st = math.max(0, n + st) end
  if st >= n then return "" end
  if length == nil then return s:sub(st + 1) end
  local l = math.floor(num(length))
  if l < 0 then return s:sub(st + 1, math.max(st, n + l)) end
  return s:sub(st + 1, st + l)
end

-- http_build_query(t): "k=v&..." with the keys sorted, true/false as 1/0, nil left out
function M.http_build_query(t)
  local keys = {}
  for k, v in pairs(type(t) == "table" and t or {}) do
    if v ~= nil then keys[#keys + 1] = { tostring(k), v } end
  end
  table.sort(keys, function(a, b) return a[1] < b[1] end)
  local parts = {}
  for i, kv in ipairs(keys) do
    local v = kv[2]
    parts[i] = str.url_encode(kv[1]) .. "=" .. str.url_encode(v == true and "1" or v == false and "0" or sv(v))
  end
  return table.concat(parts, "&")
end

M.escape_html = function(s) return str.escape_html(sv(s)) end
M.htmlspecialchars = M.escape_html

-- nl2br(s): "<br />" before each line break (\r\n, \n\r, \n or \r)
function M.nl2br(s)
  s = sv(s)
  local out, i, n = {}, 1, #s
  while i <= n do
    local c = s:sub(i, i)
    local two = s:sub(i, i + 1)
    if two == "\r\n" or two == "\n\r" then
      out[#out + 1] = "<br />" .. two
      i = i + 2
    elseif c == "\n" or c == "\r" then
      out[#out + 1] = "<br />" .. c
      i = i + 1
    else
      local j = s:find("[\r\n]", i) or (n + 1)
      out[#out + 1] = s:sub(i, j - 1)
      i = j
    end
  end
  return table.concat(out)
end

function M.slugify(s) return str.slugify(sv(s)) end
function M.humanize(s) return str.humanize(sv(s)) end

function M.in_array(needle, t) return M.table_contains(t, needle) end

-- table_unique(t): the list's items without repeats (by value and type), first seen first
function M.table_unique(t)
  local seen, out = {}, {}
  for _, v in ipairs(type(t) == "table" and t or {}) do
    local key = type(v) .. ":" .. tostring(v)
    if not seen[key] then
      seen[key] = true
      out[#out + 1] = v
    end
  end
  return out
end

function M.table_count(t) return M.len(t) end
function M.array_sum(t) return M.table_sum(t) end

function M.array_values(t) return M.table_values(t) end
function M.array_keys(t) return M.table_keys(t) end
function M.array_map(fn, t) return M.table_map(t, fn) end
function M.array_filter(t, fn) return M.table_filter(t, fn) end
function M.array_merge(...)
  local out = {}
  for i = 1, select("#", ...) do
    local t = select(i, ...)
    if type(t) == "table" then
      if str.is_list(t) then
        for _, v in ipairs(t) do out[#out + 1] = v end
      else
        for k, v in pairs(t) do out[k] = v end
      end
    end
  end
  return out
end
-- array_slice(t, offset, length): the list's items from the 0-based offset (negative: from the end)
function M.array_slice(t, offset, length)
  local vals = {}
  for _, v in ipairs(type(t) == "table" and t or {}) do vals[#vals + 1] = v end
  local n = #vals
  local st = math.floor(num(offset))
  if st < 0 then st = math.max(0, n + st) end
  local e = length == nil and n or math.min(n, st + math.floor(num(length)))
  local out = {}
  for i = st + 1, e do out[#out + 1] = vals[i] end
  return out
end

function M.abs(n) return math.abs(num(n)) end
function M.floor(n) return math.floor(num(n)) end
function M.ceil(n) return math.ceil(num(n)) end

-- round(n, precision = 0): half away from zero, after the value times 10^precision is rounded to 15 significant
-- digits (so round(1.005, 2) is 1.01, as people expect and PHP does). The browser does the same steps.
function M.round(n, precision)
  local v = num(n)
  if v ~= v or v == math.huge or v == -math.huge then return v end
  local m = 10 ^ math.floor(num(precision))
  local pre = tonumber(string.format("%.15g", math.abs(v) * m))
  local r = math.floor(pre + 0.5) / m
  return v < 0 and -r or r
end

function M.min(...)
  local args = { ... }
  if select("#", ...) == 1 and type(args[1]) == "table" then args = args[1] end
  local best
  for _, v in ipairs(args) do v = num(v); if best == nil or v < best then best = v end end
  return best
end
function M.max(...)
  local args = { ... }
  if select("#", ...) == 1 and type(args[1]) == "table" then args = args[1] end
  local best
  for _, v in ipairs(args) do v = num(v); if best == nil or v > best then best = v end end
  return best
end
function M.time() return os.time() end

-- math.round and math.clamp (math.* otherwise is Lua's): compiled files see `math` with these two added
function M.clamp(n, lo, hi) return math.max(num(lo), math.min(num(hi), num(n))) end
M.math = setmetatable({ round = M.round, clamp = M.clamp }, { __index = math })

function M.table_merge(a, b)
  if str.is_list(a) and str.is_list(b) then
    local out = {}
    for _, v in ipairs(a) do out[#out + 1] = v end
    for _, v in ipairs(b) do out[#out + 1] = v end
    return out
  end
  return str.merge(a, b)
end

-- ---------------------------------------------------------------------------------------------------------------
-- bootstrap.lua and test files see the names a .lynl file has (db, dispatch, Queue, Schedule, ...), as their own
-- environment: nothing is added to _G, a global of the app with the same name wins, and what the file assigns is an
-- ordinary global.
-- ---------------------------------------------------------------------------------------------------------------
local SCRIPT_HELPERS = {
  "validate", "env", "config", "db", "dispatch", "job_progress", "is_allowed", "isAllowed", "number_format", "sprintf",
  "urlencode", "rawurlencode", "escape_html", "trim", "split", "str_contains", "str_starts_with", "str_ends_with",
  "str_replace", "table_map", "table_filter", "table_reduce", "table_find", "table_contains", "table_keys",
  "table_values", "table_sum", "table_slice", "table_reverse", "table_merge", "count", "len", "json_encode",
  "json_decode",
}
local SCRIPT_MODULES = {
  Lyn = "lyn", Db = "lyn.db.db", Schema = "lyn.db.schema", Model = "lyn.db.model", Auth = "lyn.auth.auth",
  Session = "lyn.auth.session", Live = "lyn.live.live", Queue = "lyn.queue.queue", Mailer = "lyn.mail.mailer",
  Storage = "lyn.storage.storage", Schedule = "lyn.schedule.schedule", Admin = "lyn.admin.admin",
  Permissions = "lyn.permissions", Attributes = "lyn.http.attributes", Mesh = "lyn.service.mesh",
  Cache = "lyn.cache", Context = "lyn.runtime.context", RpcError = "lyn.runtime.rpc_error",
  Response = "lyn.http.response", UploadedFile = "lyn.http.uploaded_file", Page = "lyn.runtime.page",
}
local script_helpers = {}
for _, name in ipairs(SCRIPT_HELPERS) do script_helpers[name] = true end

function M.script_scope()
  return setmetatable({}, {
    __index = function(_, name)
      local v = _G[name]
      if v ~= nil then return v end
      if script_helpers[name] then return M[name] end
      if SCRIPT_MODULES[name] then return require(SCRIPT_MODULES[name]) end
      return nil
    end,
    __newindex = _G,
  })
end

return M
