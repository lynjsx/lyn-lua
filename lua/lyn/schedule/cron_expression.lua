-- Standard 5-field Vixie Cron expression parser & evaluator with aliases.
local str = require("lyn.util.str")

local M = {}
M.__index = M

local ALIASES = {
  ["@yearly"] = "0 0 1 1 *",
  ["@annually"] = "0 0 1 1 *",
  ["@monthly"] = "0 0 1 * *",
  ["@weekly"] = "0 0 * * 0",
  ["@daily"] = "0 0 * * *",
  ["@midnight"] = "0 0 * * *",
  ["@hourly"] = "0 * * * *",
  ["@every_minute"] = "* * * * *",
}

local LIMITS = {
  { 0, 59 }, -- minute
  { 0, 23 }, -- hour
  { 1, 31 }, -- day of month
  { 1, 12 }, -- month
  { 0, 6 },  -- day of week (0=Sunday, 7=Sunday)
}

local function parse_field(field, min_v, max_v, is_dow)
  local allowed = {}
  for part in field:gmatch("[^,]+") do
    local base, step_s = part:match("^([^/]+)/?(%d*)$")
    if not base then error("Invalid cron field segment: " .. part) end
    local step = step_s ~= "" and tonumber(step_s) or 1
    if not step or step < 1 then error("Invalid cron step: " .. part) end

    local lo, hi
    if base == "*" then
      lo, hi = min_v, max_v
    elseif base:find("-", 1, true) then
      local a, b = base:match("^(%d+)%-(%d+)$")
      lo, hi = tonumber(a), tonumber(b)
      if not lo or not hi then error("Invalid cron range: " .. part) end
    else
      lo = tonumber(base)
      if not lo then error("Invalid cron value: " .. part) end
      hi = step_s ~= "" and max_v or lo
    end

    if is_dow and lo == 7 then lo = 0 end
    if is_dow and hi == 7 then hi = 7 end
    local max_check = is_dow and 7 or max_v
    if lo < min_v or hi > max_check or lo > hi then
      error("Cron value out of range: " .. part)
    end
    for v = lo, hi, step do
      local norm = (is_dow and v == 7) and 0 or v
      allowed[norm] = true
    end
  end
  return allowed
end

function M.parse(expr)
  local raw = str.trim(tostring(expr or ""))
  local resolved = ALIASES[raw:lower()] or raw
  local parts = {}
  for p in resolved:gmatch("%S+") do parts[#parts + 1] = p end
  if #parts ~= 5 then
    error("Cron expression must have 5 fields: " .. raw)
  end
  local fields = {}
  for i = 1, 5 do
    fields[i] = parse_field(parts[i], LIMITS[i][1], LIMITS[i][2], i == 5)
  end
  return setmetatable({ expression = raw, fields = fields }, M)
end

function M:is_due(ts)
  ts = ts or os.time()
  local dt = os.date("*t", ts)
  -- Lua os.date wday is 1=Sunday..7=Saturday -> convert to 0=Sunday..6=Saturday
  local dow = dt.wday - 1
  return self.fields[1][dt.min] == true
    and self.fields[2][dt.hour] == true
    and self.fields[3][dt.day] == true
    and self.fields[4][dt.month] == true
    and self.fields[5][dow] == true
end

function M:next_run_date(from_ts)
  local ts = (from_ts or os.time())
  -- Advance to start of next minute
  ts = ts - (ts % 60) + 60
  -- Scan up to 1 year (527040 minutes)
  for _ = 1, 527040 do
    if self:is_due(ts) then return ts end
    ts = ts + 60
  end
  return nil
end

return M
