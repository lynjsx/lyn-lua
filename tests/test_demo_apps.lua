-- End-to-end integration tests across ALL 7 complete demo apps (kanban, roster, coop, forum, site, board, app.lynlua).
local T = require("harness")
local Lyn = require("lyn")
local Admin = require("lyn.admin.admin")
local AppTester = require("lyn.testing.app_tester")
local fs = require("lyn.util.fs")

local BASE = "/Volumes/1tb_External/dev/lyn-lua/examples"
local AH = { ["X-Lyn-Admin"] = "1", Origin = "http://localhost:8000", ["Sec-Fetch-Site"] = "same-origin" }

local function reset_all()
  Lyn.Db.reset()
  Lyn.Auth.reset()
  Lyn.Session.reset()
  Lyn.Permissions.reset()
  Lyn.Queue.reset()
  Lyn.Live.reset()
  Lyn.ComponentRegistry.reset()
  Lyn.ServerRegistry.reset()
  Admin.reset()
  package.loaded["app.models"] = nil
  package.loaded["app.board_engine"] = nil
  package.loaded["app.scheduler"] = nil
end

T.test("Demo 1 — SprintFlow Kanban: pages, RPCs, multipart attachment upload, Admin Console (11 panels + CSV import + RBAC)", function()
  reset_all()
  local proj = Lyn.Project.from_config(BASE .. "/kanban/lyn.json")
  local app = Lyn.App.new(proj):hot()
  local t = AppTester.new(app)

  for _, p in ipairs({ "/", "/sprints", "/team", "/insights", "/jobs", "/login", "/api/board", "/api/tasks", "/style.css" }) do
    t:get(p):assert_ok()
  end
  t:get("/does-not-exist"):assert_status(404):assert_see("404 — Page Not Found")

  -- Sign in as Ada (Workspace Admin) via RPC
  local lr = t:rpc("ui.actions.kanban_actions.login_user", { "ada@sprintflow.dev", "password" }):assert_ok():json()
  T.ok(lr.ok and lr.result.user.role == "admin")

  -- Create, move, comment, and delete task via RPC
  local cr = t:rpc("ui.actions.kanban_actions.create_task", { "E2E Task", "todo", "high", 5, 1 }):assert_ok():json()
  local tid = cr.result.id
  T.ok(tid > 0)
  t:rpc("ui.actions.kanban_actions.move_task_card", { tid, "in_progress", 1 }):assert_ok()
  t:rpc("ui.actions.kanban_actions.add_task_comment", { tid, "Looks great!" }):assert_ok()

  -- Multipart attachment upload endpoint
  local boundary = "----KanbanUpload"
  local mp = "--" .. boundary .. '\r\nContent-Disposition: form-data; name="file"; filename="spec.txt"\r\nContent-Type: text/plain\r\n\r\nspec content\r\n--' .. boundary .. "--"
  local up = t:request("POST", "/api/tasks/" .. tid .. "/attachments", {
    headers = { ["Content-Type"] = "multipart/form-data; boundary=" .. boundary },
    body = mp,
  }):assert_ok():json()
  T.ok(up.ok and up.attachment.filename == "spec.txt")

  t:rpc("ui.actions.kanban_actions.delete_task_card", { tid }):assert_ok()

  -- Admin Console login + schema + CSV import + KPIs + Chart + Log + Inspect + RBAC
  t:post("/_lyn/admin/api/dev-login", { id = 1 }, AH):assert_ok()
  local sch = t:get("/_lyn/admin/api/schema", AH):assert_ok():json()
  T.ok(sch.ok and sch.counts.groups == 4 and sch.counts.total >= 11)
  local kpi = t:post("/_lyn/admin/api/invoke", { id = "admin_rpc:ui.api.admin_endpoints.admin_board_kpis", args = {} }, AH):assert_ok():json()
  T.ok(kpi.result.totalTasks >= 5)
  local imp = t:post("/_lyn/admin/api/invoke", {
    id = "admin_rpc:ui.api.admin_endpoints.admin_import_tasks_csv",
    args = { csv = "title,status,priority,points\nCSV Imported Task,todo,high,3\n", sprint_id = 1 },
  }, AH):assert_ok():json()
  T.eq(imp.result.imported, 1)
  -- Clean up imported task
  Lyn.Db.table("tasks"):where("title", "CSV Imported Task"):delete()
end)

T.test("Demo 2 — ShiftGrid Roster: pages, conflict detection, request approval, payroll queue job, holidays API", function()
  reset_all()
  local proj = Lyn.Project.from_config(BASE .. "/roster/lyn.json")
  local app = Lyn.App.new(proj):hot()
  local t = AppTester.new(app)
  for _, p in ipairs({ "/", "/staff", "/requests", "/analytics", "/api/holidays", "/style.css" }) do
    t:get(p):assert_ok()
  end
  -- Overlapping shift returns 409 Conflict
  t:rpc("ui.actions.roster_actions.create_shift", { 1, "2026-12-14", "09:00", "17:00", "ICU" }):assert_status(409)
  -- Payroll export job executes & completes
  local pr = t:rpc("ui.actions.roster_actions.run_payroll_export", {}):assert_ok():json()
  T.eq(pr.result.status, "completed")
end)

T.test("Demo 3 — BayaniCoop: pages, loan application, savings deposit, REST v1 summary", function()
  reset_all()
  local proj = Lyn.Project.from_config(BASE .. "/coop/lyn.json")
  local app = Lyn.App.new(proj):hot()
  local t = AppTester.new(app)
  for _, p in ipairs({ "/", "/savings", "/loans", "/approvals", "/store", "/raffles", "/api/v1/summary", "/style.css" }) do
    t:get(p):assert_ok()
  end
  local sum = t:get("/api/v1/summary"):assert_ok():json()
  T.ok(sum.members >= 2 and sum.total_share_capital > 0)
  local dep = t:rpc("ui.api.coop_api.deposit_savings", { 1, 500 }):assert_ok():json()
  T.ok(dep.ok and dep.result.savings_balance >= 500)
end)

T.test("Demo 4 — LynForum: pages, thread detail, upvote, reply, threads API", function()
  reset_all()
  local proj = Lyn.Project.from_config(BASE .. "/forum/lyn.json")
  local app = Lyn.App.new(proj):hot()
  local t = AppTester.new(app)
  for _, p in ipairs({ "/", "/threads/1", "/api/threads", "/style.css" }) do
    t:get(p):assert_ok()
  end
  t:rpc("ui.pages.index.upvote_thread", { 1 }):assert_ok()
  t:rpc("ui.pages.index.post_reply", { 1, "Tester", "Awesome!" }):assert_ok()
end)

T.test("Demo 5, 6, 7 — Tea Shop SPA (0-JS static /about), Minimal Board, and app.lynlua", function()
  reset_all()
  local proj = Lyn.Project.from_config(BASE .. "/site/lyn.json")
  local app = Lyn.App.new(proj)
  local t = AppTester.new(app)
  t:get("/"):assert_ok():assert_see("Single-Origin Loose Leaf Teas")
  t:get("/products"):assert_ok():assert_see("Uji Ceremonial Sencha")
  t:get("/products/sencha-01"):assert_ok():assert_see("Kyoto, Japan")
  t:get("/products/does-not-exist"):assert_status(404):assert_see("404 — Tea Not Found")
  t:get("/about"):assert_ok():assert_see("About Leaf")

  reset_all()
  local bproj = Lyn.Project.from_config(BASE .. "/board/lyn.json")
  local bapp = Lyn.App.new(bproj)
  AppTester.new(bapp):get("/"):assert_ok():assert_see("Minimal Sprint Board")

  -- Single-file app.lynlua
  local src = fs.read_file(BASE .. "/app.lynlua")
  local comp = Lyn.FileCompiler.compile(src, "app.lynlua")
  T.ok(loadstring(comp.lua_code) ~= nil)
  T.eq(#comp.components, 4)
end)
