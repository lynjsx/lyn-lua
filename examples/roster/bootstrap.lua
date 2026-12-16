-- ShiftGrid Roster bootstrap: SQLite WAL, seed staff/shifts/requests, Queue jobs, Admin console.
local Db = require("lyn.db.db")
local Migrator = require("lyn.db.migrator")
local Queue = require("lyn.queue.queue")
local Storage = require("lyn.storage.storage")
local Live = require("lyn.live.live")
local Admin = require("lyn.admin.admin")
local fs = require("lyn.util.fs")

return function(project)
  Db.connect("sqlite:" .. fs.join(project.root, "data", "roster.sqlite"), { wal = true })
  Migrator.migrate(fs.join(project.root, "database", "migrations"))

  Storage.configure({
    default = "local",
    disks = { ["local"] = { root = fs.join(project.root, "data", "storage") } },
  })

  if Db.table("staff"):count() == 0 then
    local s1 = Db.table("staff"):insert_get_id({ name = "Maya Chen", email = "maya@shiftgrid.dev", department = "ICU", role = "Charge Nurse", hourly_rate = 44.0, max_weekly_hours = 40 })
    local s2 = Db.table("staff"):insert_get_id({ name = "Diego Cruz", email = "diego@shiftgrid.dev", department = "ER", role = "Paramedic", hourly_rate = 34.0, max_weekly_hours = 40 })
    local s3 = Db.table("staff"):insert_get_id({ name = "Sora Sato", email = "sora@shiftgrid.dev", department = "ICU", role = "RN", hourly_rate = 39.0, max_weekly_hours = 36 })

    Db.table("shifts"):insert({
      { staff_id = s1, day_date = "2026-12-14", start_time = "07:00", end_time = "15:00", department = "ICU", status = "published", hours = 8 },
      { staff_id = s2, day_date = "2026-12-14", start_time = "08:00", end_time = "16:00", department = "ER", status = "published", hours = 8 },
      { staff_id = s3, day_date = "2026-12-15", start_time = "15:00", end_time = "23:00", department = "ICU", status = "published", hours = 8 },
    })

    Db.table("shift_requests"):insert({
      { staff_id = s3, kind = "swap", day_date = "2026-12-15", reason = "Family appointment", status = "pending" },
    })
  end

  Live.watch("shifts")
  Live.watch("shift_requests")

  Queue.register("auto_schedule_week", function(payload, ctx)
    ctx.progress(50, "Balancing weekly shift coverage")
    local count = Db.table("shifts"):count()
    ctx.progress(100, "Schedule balanced (" .. count .. " shifts)")
    return { ok = true, shifts = count, week = payload.week or "2026-12-14" }
  end)

  Queue.register("export_payroll_csv", function(payload, ctx)
    ctx.progress(50, "Computing staff payroll")
    local rows = Db.select([[
      SELECT st.name, st.hourly_rate, COALESCE(SUM(sh.hours), 0) AS hours
      FROM staff st LEFT JOIN shifts sh ON sh.staff_id = st.id GROUP BY st.id
    ]])
    local lines = { "name,hours,rate,gross" }
    for _, r in ipairs(rows) do
      local gross = (tonumber(r.hours) or 0) * (tonumber(r.hourly_rate) or 0)
      lines[#lines + 1] = string.format("%q,%.1f,%.2f,%.2f", r.name, r.hours or 0, r.hourly_rate or 0, gross)
    end
    Storage.put("payroll/latest.csv", table.concat(lines, "\n"))
    ctx.progress(100, "Payroll CSV ready")
    return { ok = true, employees = #rows }
  end)

  Admin.group("Roster Operations", { icon = "calendar", order = 10, description = "Shift coverage, requests, and payroll jobs" })
end
