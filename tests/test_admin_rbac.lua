-- The Admin Console's Access Control: what an app's code asks for, roles, user groups, what a user may do, and who may
-- change that.
local T = require("harness")
local S = require("support")
local AppTester = require("lyn.testing.app_tester")
local Lyn = require("lyn")
local json = require("lyn.util.json")
local Auth, Db, Permissions = Lyn.Auth, Lyn.Db, Lyn.Permissions

local FILES = {
  ["lyn.json"] = '{ "name": "Shop" }',
  ["ui/pages/index.lynl"] = [[
function Badge(text)
  return <b>{text}</b>
end

function HomePage()
  local can_manage = is_allowed("board.manage")
  return (
    <section>
      <div class="x" permission="tasks.delete">Delete</div>
      <Badge permission="tasks.view|tasks.admin" text="new" />
      {isAllowed("tasks.create") and <b>New</b>}
      {can_manage and <i>Manage</i>}
    </section>
  )
end
]],
  ["ui/pages/reports.lynl"] = [[
-- @permission('reports.view', label='View reports', group='Analytics', description='Charts & numbers')
function ReportsPage()
  return <p>reports</p>
end

-- @permission('tasks.delete')
function delete_task()
  return true
end
]],
  ["app/rules.lua"] = "return function() return is_allowed('from.code') end\n",
}

local function with_rbac(fn, opts, more)
  local files = {}
  for k, v in pairs(FILES) do files[k] = v end
  for k, v in pairs(more or {}) do files[k] = v or nil end
  S.with_project(files, function(dir, project)
    local app = Lyn.App.new(project)
    if opts then app:admin(opts) else app:hot() end
    fn(AppTester.new(app), app, dir)
  end)
end

-- With a database and Ada, an administrator, signed in
local function as_ada(fn)
  with_rbac(function(t, app, dir)
    local add = S.users()
    S.sign_in(t):assert_ok()
    fn(t, app, dir, add)
  end)
end

local function delete(t, action, body, query)
  local headers = { ["X-Lyn-Admin"] = "1" }
  local answer = t:delete("/_lyn/admin/api/" .. action .. (query or ""), body, headers)
  return answer.status, (json.decode(answer.body, { null_value = json.null }))
end

local function role(t, body) return S.admin(t, "rbac/roles", body):assert_ok():json().role end
local function group(t, body) return S.admin(t, "rbac/groups", body):assert_ok():json().group end

T.test("the permissions an app's code asks for, with the places", function()
  with_rbac(function(t)
    Permissions.define("billing.refund", { group = "Money", label = "Give back" })
    local state = S.admin(t, "rbac"):assert_ok():json()
    T.same({ state.dbAvailable, state.roles, state.groups, state.users }, { false, {}, {}, {} })
    local by_key, keys = {}, {}
    for i, p in ipairs(state.permissions) do by_key[p.key], keys[i] = p, p.key end
    T.same(keys, { "reports.view", "board.manage", "from.code", "billing.refund", "tasks.admin", "tasks.create", "tasks.delete", "tasks.view" })
    T.same({ by_key["reports.view"].label, by_key["reports.view"].category, by_key["reports.view"].description, by_key["reports.view"].isCustom },
      { "View reports", "Analytics", "Charts & numbers", false })
    T.same(by_key["reports.view"].sources, { { kind = "component_attr", tag = "-- @permission", component = "ReportsPage", file = "ui/pages/reports.lynl", line = 1 } })
    T.same(by_key["tasks.delete"].sources, {
      { kind = "jsx_tag", tag = "<div permission>", component = "HomePage", file = "ui/pages/index.lynl", line = 9 },
      { kind = "function_attr", tag = "-- @permission", component = "delete_task", file = "ui/pages/reports.lynl", line = 6 },
    })
    T.same({ by_key["tasks.view"].sources[1].kind, by_key["tasks.admin"].sources[1].tag }, { "jsx_component", "<Badge permission>" })
    T.same({ by_key["board.manage"].sources[1].kind, by_key["tasks.create"].sources[1].kind }, { "component_body", "jsx_flow" })
    T.same({ by_key["from.code"].sources[1].file, by_key["from.code"].label, by_key["from.code"].category }, { "app/rules.lua", "From — Code", "From" })
    T.same({ by_key["billing.refund"].label, by_key["billing.refund"].category, by_key["billing.refund"].sources[1].kind }, { "Give back", "Money", "defined" })
    T.same(S.admin(t, "schema"):json().rbacSummary, { permissions = 8, roles = 0, groups = 0 })
    -- Nothing can be kept without a database
    for _, action in ipairs({ "permissions", "roles", "groups" }) do
      local answer = S.admin(t, "rbac/" .. action, { key = "a.b", name = "x" })
      T.same(answer.status, 400, action)
      T.contains(answer:json().error, "Connect a database first")
    end
  end)
end)

T.test("a permission of the administrators' own", function()
  as_ada(function(t)
    local saved = S.admin(t, "rbac/permissions", { key = " Tasks.Export ", label = "", description = " As CSV " }):assert_ok():json().permission
    T.same(saved, { key = "tasks.export", label = "Tasks — Export", category = "Tasks", description = "As CSV", isCustom = true })
    S.admin(t, "rbac/permissions", { key = "tasks.export", label = "Export", category = "Work" }):assert_ok()
    local found
    for _, p in ipairs(S.admin(t, "rbac"):json().permissions) do if p.key == "tasks.export" then found = p end end
    T.same({ found.label, found.category, found.isCustom, found.sources }, { "Export", "Work", true, { { kind = "custom", tag = "Admin Custom" } } })
    for _, case in ipairs({ { {}, 422 }, { { key = "" }, 422, "Invalid permission key ''" }, { { key = "a b" }, 422 }, { { key = "a|b" }, 422 }, { { key = "<b>" }, 422 }, { { key = ".x" }, 422 },
      { { key = ("x"):rep(190) }, 422 }, { { key = ("x"):rep(189) }, 200 }, { { key = "a\0b" }, 422 }, { { key = "caf\195\169" }, 422 }, { { key = { "x" } }, 422, '"key" must be text' },
      { { key = "ok.key", label = { 1 } }, 422, '"label"' }, { "[]", 400 }, { "", 400, "Send a JSON object" } }) do
      local answer = S.admin(t, "rbac/permissions", case[1])
      T.same(answer.status, case[2], json.encode(case[1]))
      if case[3] then T.contains(answer:json().error, case[3]) end
    end
    local r = role(t, { name = "Exporter", permissions = { "tasks.export", "tasks.view" } })
    T.same({ delete(t, "rbac/permissions", { key = "tasks.export" }) }, { 200, { ok = true, deleted = true } })
    T.same({ delete(t, "rbac/permissions", nil, "?key=tasks.export") }, { 200, { ok = true, deleted = false } })
    T.same(S.admin(t, "rbac"):json().roles[1].permissions, { "tasks.view" }, "nor has a role it any more")
    T.same((delete(t, "rbac/permissions", {})), 400)
    T.same((delete(t, "rbac/permissions", nil, "?key[]=x")), 400)
    T.same(r.permissionCount, 2)
    local put = t:put("/_lyn/admin/api/rbac/permissions", {}, { ["X-Lyn-Admin"] = "1" })
    T.same({ put.status, put:header("allow") }, { 405, "POST, DELETE" })
  end)
end)

T.test("roles: saved, changed, refused, deleted", function()
  as_ada(function(t)
    local lead = role(t, { name = " Sprint Lead ", description = "Runs sprints", permissions = { "tasks.*", "sprints.run", "tasks.*", " " } })
    T.same({ lead.slug, lead.name, lead.description, lead.permissions, lead.permissionCount, lead.isSystem, lead.groupIds, lead.groupCount },
      { "sprint_lead", "Sprint Lead", "Runs sprints", { "sprints.run", "tasks.*" }, 2, false, {}, 0 })
    local renamed = role(t, { id = lead.id, name = "Lead", permissions = {} })
    T.same({ renamed.id, renamed.slug, renamed.name, renamed.permissions }, { lead.id, "sprint_lead", "Lead", {} }, "its slug stays")
    T.same(role(t, { id = tostring(lead.id), name = "Lead", slug = "Team-Lead", permissions = {} }).slug, "team-lead")
    local odd = role(t, { name = "\240\159\142\137 </script> \"'" })
    T.same({ odd.name, odd.slug }, { "\240\159\142\137 </script> \"'", "script" })
    T.same(role(t, { name = "\230\151\165\230\156\172" }).slug, "custom")
    for _, case in ipairs({
      { {}, 422, "Role name is required." }, { { name = "  " }, 422, "Role name is required." }, { { name = json.null }, 422 }, { { name = { "x" } }, 422, '"name" must be text' },
      { { name = "Team Lead", slug = "team-lead" }, 422, "Role slug 'team-lead' is already in use." }, { { name = "\230\151\165" }, 422, "Role slug 'custom'" },
      { { id = odd.id, name = "x", slug = "team-lead" }, 422, "already in use" }, { { id = 99, name = "x" }, 422, "Role #99 not found." },
      { { id = "x", name = "x" }, 422, '"id" must be' }, { { id = -1, name = "x" }, 422 }, { { id = "99999999999999999999", name = "x" }, 422 },
      { { name = "x", permissions = "tasks.*" }, 422, '"permissions" must be a list' }, { { name = "x", permissions = { a = 1 } }, 422 },
      { { name = "x", permissions = { json.null } }, 422 }, { { name = "x", permissions = { ("k"):rep(191) } }, 422, "Invalid permission key" },
      { { name = "x", permissions = { "a|b" } }, 422 }, { { name = "x", permissions = { "a\0" } }, 422 }, { { name = "a\0b" }, 422, "can't be kept" }, { "[]", 400 }, { "", 400 },
    }) do
      local answer = S.admin(t, "rbac/roles", case[1])
      T.same(answer.status, case[2], json.encode(case[1]))
      if case[3] then T.contains(answer:json().error, case[3]) end
    end
    T.same(#S.admin(t, "rbac"):json().roles, 3)
    T.same(S.admin(t, "schema"):json().rbacSummary.roles, 3)
    for _, case in ipairs({ { {}, 400 }, { { id = 0 }, 400 }, { { id = "" }, 400 }, { { id = "x" }, 422 }, { { id = { 1 } }, 422 } }) do
      T.same((delete(t, "rbac/roles", case[1])), case[2], json.encode(case[1]))
    end
    T.same({ delete(t, "rbac/roles", { id = lead.id }) }, { 200, { ok = true, deleted = true } })
    T.same({ delete(t, "rbac/roles", { id = lead.id }) }, { 200, { ok = true, deleted = false } }, "twice, as two administrators do")
    T.same((delete(t, "rbac/roles", nil, "?id=" .. odd.id)), 200)
    T.same(#S.admin(t, "rbac"):json().roles, 1)
    T.same(S.admin(t, "rbac/roles").status, 405)
  end)
end)

T.test("groups: roles and members, and what their members may do because of them", function()
  as_ada(function(t, _, _, add)
    local desk, money = role(t, { name = "Desk", permissions = { "tasks.*", "chat" } }), role(t, { name = "Money", permissions = { "billing.view", "chat" } })
    local g = group(t, { name = "Front desk", description = "d", roleIds = { desk.id, tostring(money.id) }, memberIds = { "2", 2, " 7 ", "" } })
    T.same({ g.slug, g.name, g.description, g.roleIds, g.memberIds, g.memberCount }, { "front_desk", "Front desk", "d", { desk.id, money.id }, { "2", "7" }, 2 })
    T.same(g.roles, { { id = desk.id, slug = "desk", name = "Desk", permissionCount = 2 }, { id = money.id, slug = "money", name = "Money", permissionCount = 2 } })
    T.same(g.effectivePermissions, { "billing.view", "chat", "tasks.*" })
    local state = S.admin(t, "rbac"):json()
    T.same({ state.roles[1].groupIds, state.roles[1].groupCount }, { { g.id }, 1 })
    T.same(state.users, { { id = "1", name = "Ada", email = "ada@example.com", role = "Admin " }, { id = "2", name = "Bob", email = "bob@example.com", role = "member" } })

    Permissions.assign_role_to_user(2, desk.id)
    local bob = S.admin(t, "rbac/inspect?userId=2&check=tasks.delete"):assert_ok():json()
    T.same(bob.user, { id = 2, name = "Bob", email = "bob@example.com", role = "member" })
    T.same(bob.groups, { { id = g.id, slug = "front_desk", name = "Front desk" } })
    T.same(bob.roles, {
      { id = desk.id, slug = "desk", name = "Desk", sources = { "direct assignment", "group: Front desk" }, permissions = { "chat", "tasks.*" } },
      { id = money.id, slug = "money", name = "Money", sources = { "group: Front desk" }, permissions = { "billing.view", "chat" } },
    })
    T.same({ bob.permissions, bob.check }, { { "billing.view", "chat", "tasks.*" }, { key = "tasks.delete", allowed = true } })
    T.same(S.admin(t, "rbac/inspect?userId=2&check=x|chat"):json().check.allowed, true)
    T.same(S.admin(t, "rbac/inspect?userId=1&check=billing.pay"):json().check.allowed, false)
    T.same(S.admin(t, "rbac/inspect?userId=2"):json().check, nil)
    for _, case in ipairs({ { "", 400, "Specify userId" }, { "?userId=", 400 }, { "?userId[]=2", 400 }, { "?userId=99", 404, "No user has the id 99" }, { "?userId=7", 404 },
      { "?userId=02", 404 }, { "?userId=2x", 404 }, { "?userId=%00", 404 }, { "?userId=%FF", 404 }, { "?userId=99999999999999999999", 404 }, { "?userId=2.0", 404 } }) do
      local answer = S.admin(t, "rbac/inspect" .. case[1])
      T.same(answer.status, case[2], case[1])
      if case[3] then T.contains(answer:json().error, case[3]) end
    end
    T.same(S.admin(t, "rbac/inspect", {}).status, 405)

    g = group(t, { id = g.id, name = "Desk team", roleIds = json.null, memberIds = { "1" } })
    T.same({ g.slug, g.roles, g.effectivePermissions, g.memberIds }, { "front_desk", {}, {}, { "1" } })
    for _, case in ipairs({
      { {}, 422, "User group name is required." }, { { name = "x", roleIds = { 99 } }, 422, "Role #99 not found." }, { { name = "x", roleIds = { "a" } }, 422 }, { { name = "x", roleIds = 1 }, 422 },
      { { name = "x", roleIds = { "" } }, 422 }, { { name = "x", memberIds = { true } }, 422 }, { { name = "x", memberIds = { "a\0" } }, 422 }, { { id = 99, name = "x" }, 422, "User group #99 not found." },
      { { name = "x", slug = "front_desk" }, 422, "User group slug 'front_desk' is already in use." }, { "[]", 400 },
    }) do
      local answer = S.admin(t, "rbac/groups", case[1])
      T.same(answer.status, case[2], json.encode(case[1]))
      if case[3] then T.contains(answer:json().error, case[3]) end
    end
    T.same(#S.admin(t, "rbac"):json().groups, 1, "a refused change leaves nothing behind")
    T.same((delete(t, "rbac/groups", {})), 400)
    T.same({ delete(t, "rbac/groups", { id = g.id }) }, { 200, { ok = true, deleted = true } })
    T.same({ delete(t, "rbac/groups", { id = g.id }) }, { 200, { ok = true, deleted = false } })

    -- The list has 200 accounts; the others' memberships are kept as they are
    for i = 3, 230 do add(nil, "u" .. i .. "@example.com", nil) end
    local listed = S.admin(t, "rbac"):json().users
    T.same({ #listed, listed[3] }, { 200, { id = "3", name = "u3@example.com", email = "u3@example.com", role = "" } })
    T.same(group(t, { name = "All", memberIds = { "229", "230" } }).memberIds, { "229", "230" })
    T.same(S.admin(t, "rbac/inspect?userId=230"):json().groups[1].name, "All")
  end)
end)

T.test("without a users table a user is an id somebody gave", function()
  with_rbac(function(t)
    Db.connect("sqlite::memory:")
    local r = role(t, { name = "Desk", permissions = { "chat" } })
    group(t, { name = "G", roleIds = { r.id }, memberIds = { "u-1" } })
    local info = S.admin(t, "rbac/inspect?userId=u-1&check=chat"):assert_ok():json()
    T.same({ info.user, info.check.allowed }, { { id = "u-1", name = json.null, email = json.null, role = json.null }, true })
    T.same(S.admin(t, "rbac/inspect?userId=u-2").status, 404)
    T.same(S.admin(t, "rbac"):json().users, {})
  end)
end)

T.test("who may change it: administrators; with admin.rbac only what they hold themselves", function()
  with_rbac(function(t)
    local add = S.users()
    Auth.define_gate("console", function() return true end)
    local eve = add("Eve", "eve@example.com", "member")
    S.sign_in(t, "bob@example.com"):assert_ok()
    for _, action in ipairs({ "rbac", "rbac/inspect?userId=1", "rbac/nothing" }) do T.same(S.admin(t, action).status, 403, action) end
    T.same(S.admin(t, "rbac/roles", { name = "Me", permissions = { "*" } }).status, 403)
    T.contains(S.admin(t, "rbac"):json().error, "'admin.rbac' permission")

    local boss = Permissions.save_role({ name = "Boss", permissions = { "*" } })
    local bosses = Permissions.save_group({ name = "Bosses", role_ids = { boss } })
    Permissions.assign_role_to_user(eve, Permissions.save_role({ name = "Keeper", permissions = { "admin.rbac", "tasks.*" } }))
    t:clear_cookies()
    S.sign_in(t, "eve@example.com"):assert_ok()
    T.same(S.admin(t, "rbac").status, 200)
    T.same(S.admin(t, "rbac/nothing").status, 404)
    local mine = role(t, { name = "Tasks", permissions = { "tasks.view", "admin.rbac" } })
    T.same(#group(t, { name = "Mine", roleIds = { mine.id } }).roles, 1)
    local function refused(what, status, body)
      T.same(status, 403, what)
      T.contains(body.error, "permission, which your account doesn't have", what)
    end
    for what, body in pairs({ ["every permission"] = { name = "x", permissions = { "*" } }, ["another"] = { name = "x", permissions = { "tasks.view", "billing.view" } },
      ["one of two"] = { name = "x", permissions = { "tasks." } }, ["a role that holds more"] = { id = boss, name = "x", permissions = {} } }) do
      local answer = S.admin(t, "rbac/roles", body)
      if what == "one of two" then T.same(answer.status, 200) else refused(what, answer.status, answer:json()) end
    end
    for _, body in ipairs({ { name = "x", roleIds = { boss } }, { id = bosses, name = "x", roleIds = {}, memberIds = { tostring(eve) } } }) do
      local answer = S.admin(t, "rbac/groups", body)
      refused(json.encode(body), answer.status, answer:json())
    end
    refused("a permission", S.admin(t, "rbac/permissions", { key = "billing.new" }).status, S.admin(t, "rbac/permissions", { key = "billing.new" }):json())
    for _, key in ipairs({ "tasks.view|billing.view", "a b", ("k"):rep(300) }) do T.same(S.admin(t, "rbac/permissions", { key = key }).status, 403, key) end
    refused("taking one away", delete(t, "rbac/permissions", { key = "billing.view" }))
    refused("a role", delete(t, "rbac/roles", { id = boss }))
    refused("a group", delete(t, "rbac/groups", { id = bosses }))
    T.same(#Permissions.list_roles(), 4)
    T.same((delete(t, "rbac/roles", { id = mine.id })), 200)

    -- Every permission makes an administrator
    Permissions.assign_role_to_user(eve, boss)
    T.same(S.admin(t, "rbac/roles", { name = "y", permissions = { "*" } }).status, 200)
  end, { ability = "console" })
  -- Whoever the app itself lets in, by a password or a guard; and the developer, signed in or not
  S.with_env({ LYN_ADMIN_PASSWORD = "s3cret" }, function()
    with_rbac(function(t)
      S.users()
      S.sign_in(t, "admin", "s3cret"):assert_ok()
      T.same(S.admin(t, "rbac").status, 200)
    end, {})
  end)
  with_rbac(function(t)
    T.same(S.admin(t, "rbac").status, 200)
    S.users()
    t:acting_as({ id = 2 })
    T.same(S.admin(t, "rbac").status, 403, "but not somebody it knows, who isn't one")
  end, { guard = function() return true end })
  with_rbac(function(t)
    S.sign_in(t, "x", "y"):assert_ok()
    T.same(S.admin(t, "rbac").status, 200)
  end, { authenticate = function() return true end })
end)

T.test("roles and groups an older version or the app's code saved keep their short names", function()
  with_rbac(function(t)
    Db.connect("sqlite::memory:")
    Permissions.ensure_tables()
    Db.execute("INSERT INTO lyn_roles (slug, name) VALUES ('tech-lead', 'Tech Lead')")
    local id = Permissions.save_role({ name = "Tech Lead", permissions = { "a" } })
    T.same({ #Permissions.list_roles(), Permissions.list_roles()[1].slug, id }, { 1, "tech-lead", 1 })
    T.same(Permissions.save_role({ id = id, name = "Lead of tech" }), id)
    T.same(Permissions.list_roles()[1].slug, "tech-lead")
    Permissions.save_role({ name = "Head Of" })
    T.same(Permissions.save_role({ name = "Head Of" }), 2, "the same name is the same role")
    T.same(Permissions.save_group({ name = "Core Platform", slug = "core-platform" }), Permissions.save_group({ name = "Core Platform" }))
    T.err(function() Permissions.assign_role_to_user(1, "nobody") end, "Unknown role")
  end)
end)

T.test("a group, a user and a change name only roles and groups that are there", function()
  with_rbac(function(t)
    Db.connect("sqlite::memory:")
    local desk = Permissions.save_role({ name = "Desk", permissions = { "chat" } })
    local ops = Permissions.save_group({ name = "Ops", role_ids = { desk }, member_ids = { "7" } })
    local function rows(name) return tonumber(Db.select_one("SELECT COUNT(*) AS n FROM " .. name).n) end
    local before = { rows("lyn_group_roles"), rows("lyn_user_groups"), rows("lyn_role_permissions"), rows("lyn_user_roles"), rows("lyn_user_group_members") }
    for why, change in pairs({
      ["Role #99 not found"] = function() Permissions.save_group({ name = "New", role_ids = { desk, 99 } }) end,
      ["Role #98 not found"] = function() Permissions.save_group({ id = ops, name = "Renamed", role_ids = { "98" } }) end,
      ["Unknown role slug: x"] = function() Permissions.save_group({ id = ops, name = "Renamed", role_ids = { "x" } }) end,
      ["Role #97 not found"] = function() Permissions.assign_role_to_user(7, 97) end,
      ["Role #96 not found"] = function() Permissions.save_role({ id = 96, name = "Gone", permissions = { "*" } }) end,
      ["User group #95 not found"] = function() Permissions.add_user_to_group(7, 95) end,
      ["Unknown user group slug: gone"] = function() Permissions.add_user_to_group(7, "gone") end,
      ["User group #94 not found"] = function() Permissions.save_group({ id = 94, name = "Gone", role_ids = { desk } }) end,
    }) do T.contains(T.err(change), why) end
    T.same({ rows("lyn_group_roles"), rows("lyn_user_groups"), rows("lyn_role_permissions"), rows("lyn_user_roles"), rows("lyn_user_group_members") }, before)
    T.same({ Permissions.list_groups()[1].name, Permissions.list_groups()[1].role_ids }, { "Ops", { desk } })
    -- By a slug or a number written as text too
    Permissions.save_group({ id = ops, name = "Ops", role_ids = { "desk" } })
    Permissions.save_group({ id = tostring(ops), name = "Ops", role_ids = { tostring(desk) } })
    T.same(Permissions.list_groups()[1].role_ids, { desk })
    -- The console: the group stays as it was
    T.same(S.admin(t, "rbac/groups", { name = "More", roleIds = { 99 } }).status, 422)
    T.same(#Permissions.list_groups(), 1)
  end)
end)

T.test("a change that fails half way leaves nothing", function()
  with_rbac(function(t)
    Db.connect("sqlite::memory:")
    local r = role(t, { name = "Desk", permissions = { "chat" } })
    Db.execute("CREATE TRIGGER stop BEFORE INSERT ON lyn_role_permissions WHEN NEW.permission_key = 'bad' BEGIN SELECT RAISE(ABORT, 'no'); END")
    T.same(S.admin(t, "rbac/roles", { id = r.id, name = "Other", permissions = { "good", "bad" } }).status, 500)
    local now = S.admin(t, "rbac"):json().roles[1]
    T.same({ now.name, now.permissions }, { "Desk", { "chat" } })
  end)
end)

T.test("a database that can only be read, with names that aren't text", function()
  with_rbac(function(t)
    Db.connect("sqlite::memory:")
    Db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role BLOB)")
    Db.execute("INSERT INTO users (name, email, role) VALUES (CAST(x'41FF' AS TEXT), NULL, x'00FF')")
    Db.execute("PRAGMA query_only = ON")
    local state = S.admin(t, "rbac"):assert_ok():json()
    T.same({ state.dbAvailable, state.roles, state.groups, #state.permissions }, { true, {}, {}, 7 })
    T.same({ state.users[1].id, state.users[1].name }, { "1", "A\239\191\189" })
    T.same(S.admin(t, "rbac/inspect?userId=1&check=chat"):assert_ok():json().check.allowed, false)
    T.same(S.admin(t, "rbac/roles", { name = "Desk" }).status, 500)
    T.same(S.admin(t, "schema").status, 200)
  end, { guard = function() return true end })
end)

T.test("reading makes no tables: the first change does, and one that is refused doesn't", function()
  with_rbac(function(t)
    S.users()
    local function tables() return Lyn.Schema.tables() end
    local before = tables()
    S.sign_in(t):assert_ok()
    for _, uri in ipairs({ "/", "/reports", "/_lyn/admin", "/_lyn/studio" }) do t:get(uri) end
    T.same(S.admin(t, "rbac"):assert_ok():json().roles, {})
    T.same(S.admin(t, "rbac/inspect?userId=2&check=chat"):assert_ok():json().check.allowed, false)
    T.same(S.admin(t, "schema"):assert_ok():json().rbacSummary, { permissions = 7, roles = 0, groups = 0 })
    T.same({ Permissions.list_roles(), Permissions.list_groups(), Permissions.direct_role_ids(1), Permissions.inspect_user(1).groups, Permissions.allowed("x", { id = 1 }) }, { {}, {}, {}, {}, false })
    T.ok(#Permissions.list_objects() >= 0)
    T.same(tables(), before)
    T.same(S.admin(t, "rbac/roles", { id = 9, name = "x" }).status, 422)
    T.same(S.admin(t, "rbac/groups", { name = "x", roleIds = { 9 } }).status, 422)
    T.same(tables(), before, "refused")
    role(t, { name = "Desk", permissions = { "chat" } })
    T.same(#tables(), #before + 7)
  end)
end)

T.test("rows left over from a role or a group that is gone aren't listed and give nothing", function()
  as_ada(function(t)
    local desk = role(t, { name = "Desk", permissions = { "chat" } })
    local g = group(t, { name = "Ops", roleIds = { desk.id }, memberIds = { "2" } })
    for _, sql in ipairs({ "INSERT INTO lyn_role_permissions VALUES (77, 'secret.read')", "INSERT INTO lyn_group_roles VALUES (" .. g.id .. ", 77)",
      "INSERT INTO lyn_user_roles VALUES ('2', 77)", "INSERT INTO lyn_group_roles VALUES (88, " .. desk.id .. ")",
      "INSERT INTO lyn_user_group_members VALUES (88, '1')", "INSERT INTO lyn_role_permissions VALUES (" .. desk.id .. ", 'tasks.view')" }) do Db.execute(sql) end
    Permissions.clear_cache()
    local bob = S.admin(t, "rbac/inspect?userId=2&check=secret.read"):assert_ok():json()
    T.same({ bob.permissions, bob.check.allowed, #bob.roles, #bob.groups }, { { "chat", "tasks.view" }, false, 1, 1 })
    T.same(Permissions.effective_permissions({ id = 1 }), {})
    T.same(S.admin(t, "rbac"):json().groups[1].roleIds, { desk.id })
    T.same({ Permissions.direct_role_ids(2), Permissions.list_groups()[1].role_ids }, { {}, { desk.id } })
  end)
end)

T.test("the check of a change and the change are one: nothing comes between them", function()
  as_ada(function(t)
    local desk = role(t, { name = "Desk", permissions = { "chat" } })
    local save_group, open = Permissions.save_group, nil
    Permissions.save_group = function(opts)
      open = Db.transaction_level()
      return save_group(opts)
    end
    local ok, err = pcall(group, t, { name = "Ops", roleIds = { desk.id } })
    Permissions.save_group = save_group
    T.ok(ok, err)
    T.same(open, 1)
    -- An error of the database names no secret, and says what is wrong to the developer
    Db.execute("CREATE TRIGGER no_more BEFORE INSERT ON lyn_roles BEGIN SELECT RAISE(ABORT, 'redis://app:S3cr/et@1@cache is down'); END")
    local answer = S.admin(t, "rbac/roles", { name = "x" })
    T.same(answer.status, 500)
    T.contains(answer:json().error, "@cache is down")
    T.ok(not answer.body:find("S3cr", 1, true), answer.body)
  end)
end)
