-- ShiftGrid Roster conflict detection & payroll calculator.
local Db = require("lyn.db.db")

local M = {}

function M.has_conflict(staff_id, day_date, start_time, end_time)
  local existing = Db.table("shifts"):where("staff_id", staff_id):where("day_date", day_date):get()
  for _, s in ipairs(existing) do
    if start_time < s.end_time and end_time > s.start_time then
      return true, "Overlaps with shift #" .. s.id .. " (" .. s.start_time .. "-" .. s.end_time .. ")"
    end
  end
  return false, nil
end

function M.coverage_summary()
  local shifts = Db.table("shifts"):get()
  local by_dept = {}
  local total_hours = 0
  for _, s in ipairs(shifts) do
    by_dept[s.department] = (by_dept[s.department] or 0) + (tonumber(s.hours) or 8)
    total_hours = total_hours + (tonumber(s.hours) or 8)
  end
  return { total_shifts = #shifts, total_hours = total_hours, by_department = by_dept }
end

return M
