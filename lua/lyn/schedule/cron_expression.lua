-- Standard 5-field Vixie Cron expression parser & evaluator with aliases.
--
-- Follows Vixie cron where implementations differ (same rules as Lyn PHP):
--  * When both day-of-month and day-of-week are restricted (neither starts with "*"), a day matches if EITHER
--    matches: "0 0 1 * 1" runs on the 1st and on every Monday.
--  * Daylight saving only affects fixed-time entries (minute and hour both not starting with "*"). When clocks go
--    back, the repeated hour doesn't run them a second time. When clocks go forward, entries whose time fell in the
--    skipped hour run in the first minute after the change. Entries whose minute or hour starts with "*" follow the
--    real clock (they run in both copies of a repeated hour and not at all in a skipped one).
-- Transitions are found by comparing UTC offsets at instants (no transition-listing API, so it works with any
-- zoneinfo). is_due(ts, tz) evaluates in the IANA zone `tz` (e.g. "America/New_York"), or the process zone.
local str = require("lyn.util.str")
local ffi = require("ffi")

pcall(ffi.cdef, "void tzset(void);")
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
  { 0, 7 },  -- day of week (0 and 7 are Sunday)
}

local function parse_field(field, min_v, max_v, is_dow)
  local allowed = {}
  local function invalid(what, part) error("Invalid cron expression: " .. what .. " '" .. part .. "'", 0) end
  for part in (field .. ","):gmatch("([^,]*),") do
    local base, slash, step_s = part:match("^([^/]+)(/?)(%d*)$")
    if not base or (slash ~= "") ~= (step_s ~= "") then invalid("can't read", part) end
    local step = step_s ~= "" and tonumber(step_s) or 1
    if step < 1 then invalid("a step of nothing in", part) end

    local lo, hi
    if base == "*" then
      lo, hi = min_v, is_dow and 6 or max_v
    elseif base:find("-", 1, true) then
      local a, b = base:match("^(%d+)%-(%d+)$")
      lo, hi = tonumber(a), tonumber(b)
      if not lo or not hi then invalid("no range of numbers:", part) end
    else
      lo = base:match("^%d+$") and tonumber(base)
      if not lo then invalid("not a number:", part) end
      hi = step_s ~= "" and max_v or lo
    end

    if lo < min_v or hi > max_v or lo > hi then invalid("out of range:", part) end
    for v = lo, hi, step do allowed[is_dow and v % 7 or v] = true end
  end
  return allowed
end

function M.parse(expr)
  local raw = str.trim(tostring(expr or ""))
  local resolved = ALIASES[raw:lower()] or raw
  local parts = {}
  for p in resolved:gmatch("%S+") do parts[#parts + 1] = p end
  if #parts ~= 5 then
    error("Cron expression must have 5 fields: " .. raw, 0)
  end
  local fields = {}
  for i = 1, 5 do
    fields[i] = parse_field(parts[i], LIMITS[i][1], LIMITS[i][2], i == 5)
  end
  return setmetatable({
    expression = raw,
    fields = fields,
    day_star = parts[3]:sub(1, 1) == "*" or parts[5]:sub(1, 1) == "*",
    fixed_time = parts[1]:sub(1, 1) ~= "*" and parts[2]:sub(1, 1) ~= "*",
  }, M)
end

local ZONES = { "/usr/share/zoneinfo", "/usr/lib/zoneinfo", "/usr/share/lib/zoneinfo", "/etc/zoneinfo" }

-- Whether this computer knows a time zone: a name of its zone files, or a rule such as "CET-1CEST". The C library takes
-- any other text for UTC, without a word.
function M.is_zone(tz)
  if type(tz) ~= "string" or tz:find("%c") or tz:find("..", 1, true) then return false end
  tz = tz:gsub("^:", "")
  if tz == "UTC" or tz == "GMT" or tz:find("^%a%a%a+[+-]?%d") or tz:find("^<[%w+-]+>[+-]?%d") then return true end
  local fs = require("lyn.util.fs")
  if tz:sub(1, 1) == "/" then return fs.is_file(tz) end
  for _, dir in ipairs({ fs.getenv("TZDIR") or "", unpack(ZONES) }) do
    if dir ~= "" and tz ~= "" and fs.is_file(dir .. "/" .. tz) then return true end
  end
  return false
end

-- Runs fn() with the process time zone set to `tz` (TZ + tzset), restoring it afterwards.
function M.with_zone(tz, fn)
  if tz == nil or tz == "" then return fn() end
  local fs = require("lyn.util.fs")
  local old = fs.getenv("TZ")
  fs.setenv("TZ", tz)
  ffi.C.tzset()
  local ok, a, b = pcall(fn)
  if old then fs.setenv("TZ", old) else fs.unsetenv("TZ") end
  ffi.C.tzset()
  if not ok then error(a, 0) end
  return a, b
end

-- Days since 1970-01-01 for a civil date (proleptic Gregorian).
local function days_from_civil(y, m, d)
  if m <= 2 then y = y - 1 end
  local era = math.floor(y / 400)
  local yoe = y - era * 400
  local mp = (m + 9) % 12
  local doy = math.floor((153 * mp + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  return era * 146097 + doe - 719468
end

-- UTC offset (seconds) of the current process zone at instant t.
local function offset_at(t)
  local l = os.date("*t", t)
  return days_from_civil(l.year, l.month, l.day) * 86400 + l.hour * 3600 + l.min * 60 + l.sec - t
end
M.offset_at = offset_at

function M:matches_wall_clock(minute, hour, day, month, weekday)
  local f = self.fields
  return f[1][minute] == true and f[2][hour] == true and self:matches_day(day, month, weekday)
end

-- Offset change in the 3 hours up to ts (Vixie cron's window): { at, delta, offset_before } or nil.
local function transition_before(ts)
  local lo = ts - 10800
  local before, after = offset_at(lo), offset_at(ts)
  if before == after then return nil end
  local hi = ts
  while hi - lo > 1 do
    local mid = math.floor((lo + hi) / 2)
    if offset_at(mid) == before then lo = mid else hi = mid end
  end
  return { at = hi, delta = after - before, before = before }
end

-- True if the entry should run in the minute containing `ts`, read as wall-clock time in zone `tz` (default: the
-- process zone), with the DST rules described at the top of this file.
function M:is_due(ts, tz)
  ts = ts or os.time()
  return M.with_zone(tz, function()
    local dt = os.date("*t", ts)
    -- Lua os.date wday is 1=Sunday..7=Saturday -> 0=Sunday..6=Saturday
    if self:matches_wall_clock(dt.min, dt.hour, dt.day, dt.month, dt.wday - 1) then
      if not self.fixed_time then return true end
      -- Second pass through a repeated hour: a fixed-time entry already ran in the first one.
      local tr = transition_before(ts)
      return not (tr and tr.delta < 0 and ts >= tr.at and ts < tr.at - tr.delta)
    end
    if not self.fixed_time then return false end
    -- First minute after the clocks went forward: run entries whose time fell in the skipped minutes.
    local tr = transition_before(ts)
    if not tr or tr.delta <= 0 or ts < tr.at or ts >= tr.at + 60 then return false end
    local wall = tr.at + tr.before
    local stop = wall + tr.delta
    while wall < stop do
      local g = os.date("!*t", wall)
      if self:matches_wall_clock(g.min, g.hour, g.day, g.month, g.wday - 1) then return true end
      wall = wall + 60
    end
    return false
  end)
end

-- Whether the entry can match in some minute of this day
function M:matches_day(day, month, weekday)
  local f = self.fields
  if not f[4][month] then return false end
  if self.day_star then return f[3][day] == true and f[5][weekday] == true end
  return f[3][day] == true or f[5][weekday] == true
end

local FOUR_YEARS = 1461 * 86400 -- the 29th of February comes back within them

-- The next minute after from_ts that is_due() says yes to, within four years; nil when there is none
function M:next_run_date(from_ts, tz)
  local ts = (from_ts or os.time())
  -- Advance to start of next minute
  ts = ts - (ts % 60) + 60
  local last = ts + FOUR_YEARS
  return M.with_zone(tz, function()
    while ts <= last do
      if self:is_due(ts) then return ts end
      local l = os.date("*t", ts)
      local midnight = ts + 86400 - (l.hour * 3600 + l.min * 60 + l.sec)
      -- A day that can't match is skipped whole, unless the clocks change in it
      if not self:matches_day(l.day, l.month, l.wday - 1) and offset_at(ts) == offset_at(midnight) then
        ts = midnight
      else
        ts = ts + 60
      end
    end
    return nil
  end)
end

return M
