-- Global helper functions automatically in scope inside compiled .lynlua components & endpoints.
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

function M.number_format(num, decimals, dec_point, thousands_sep)
  decimals = math.max(0, math.floor(tonumber(decimals) or 0))
  dec_point = dec_point or "."
  thousands_sep = thousands_sep or ","
  local n = tonumber(num) or 0
  local neg = n < 0 and "-" or ""
  local fmt = string.format("%." .. decimals .. "f", math.abs(n))
  local int_p, frac_p = fmt:match("^([^%.]+)%.?(.*)$")
  local rev = int_p:reverse():gsub("(%d%d%d)", "%1" .. thousands_sep):reverse()
  if rev:sub(1, #thousands_sep) == thousands_sep then
    rev = rev:sub(#thousands_sep + 1)
  end
  if decimals > 0 then
    return neg .. rev .. dec_point .. frac_p
  end
  return neg .. rev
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

function M.table_merge(a, b)
  if str.is_list(a) and str.is_list(b) then
    local out = {}
    for _, v in ipairs(a) do out[#out + 1] = v end
    for _, v in ipairs(b) do out[#out + 1] = v end
    return out
  end
  return str.merge(a, b)
end

return M
