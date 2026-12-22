-- BayaniCoop Cooperative Portal: runs once when the app starts.
local Db = require("lyn.db.db")
local Migrator = require("lyn.db.migrator")
local Auth = require("lyn.auth.auth")
local Admin = require("lyn.admin.admin")

return function(project)
  Db.connect("sqlite:" .. project.database_file, { wal = true })
  Migrator.migrate(project.migrations_dir)

  Auth.configure({ table = "members", identity_column = "email", password_column = "password_hash", login_redirect = "/login" })

  if Db.table("members"):count() == 0 then
    local pw = Auth.hash("coop1234")
    local m1 = Db.table("members"):insert_get_id({ member_no = "BC-0001", name = "Maria Santos", email = "maria@bayanicoop.ph", password_hash = pw, role = "admin", status = "active", share_capital = 25000, savings_balance = 18500 })
    local m2 = Db.table("members"):insert_get_id({ member_no = "BC-0002", name = "Jose Reyes", email = "jose@bayanicoop.ph", password_hash = pw, role = "member", status = "active", share_capital = 12000, savings_balance = 9400 })
    Db.table("loans"):insert({
      { member_id = m2, purpose = "Small Sari-Sari Store Restock", principal = 15000, interest_rate = 0.015, term_months = 12, status = "pending" },
      { member_id = m1, purpose = "Solar Inverter Upgrade", principal = 30000, interest_rate = 0.012, term_months = 18, status = "approved" },
    })
    Db.table("store_products"):insert({
      { name = "Organic Benguet Coffee 500g", category = "Pantry", price = 320, stock = 34 },
      { name = "Sinandomeng Rice 25kg", category = "Staples", price = 1350, stock = 18 },
    })
    Db.table("raffles"):insert({
      { title = "Year-End Cooperative Fiesta Raffle", prize = "Electric Trike + PHP 25,000", ticket_price = 100, status = "open" },
    })
  end

  Admin.group("Cooperative", { icon = "briefcase", order = 10, description = "Members, loans, approvals, and cooperative store" })
end
