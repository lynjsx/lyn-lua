-- The Admin Console's pages and API as every Lyn port has them (lyn-php's docs/studio-api.md): what it
-- lists and how that runs. Who gets in is in tests/test_admin_access.lua, Access Control in tests/test_admin_rbac.lua.
local T = require("harness")
local S = require("support")
local Admin = require("lyn.admin.admin")
local AdminDocs = require("lyn.admin.admin_docs")
local AdminPanel = require("lyn.admin.admin_panel")
local AppTester = require("lyn.testing.app_tester")
local Lyn = require("lyn")
local PortInfo = require("lyn.dev.port_info")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local Auth, Db, Permissions, RpcError = Lyn.Auth, Lyn.Db, Lyn.Permissions, Lyn.RpcError

local FILES = {
  ["lyn.json"] = '{ "name": "Corner Shop" }',
  ["ui/pages/index.lynl"] = [[
-- @auth('admin')
function wipe_cache()
  return true
end

function rename_shop(name)
  return name
end

function HomePage()
  return (
    <section>
      <button type="button" onClick={function() wipe_cache() end}>Wipe</button>
      <button type="button" onClick={function() rename_shop("x") end}>Rename</button>
    </section>
  )
end
]],
  ["ui/api/admin/orders.lynl"] = [[
-- Every order, newest first
-- @admin(group="Orders", type="table", title="All orders", icon="table", order=1, group_order=5, columns={"id", "total"}, fields={status={options={open="Open", closed="Closed"}, label="Which", placeholder="any", help="One of both"}})
-- @route("GET", "/api/admin/orders")
-- @param status string = "open"
-- @param page int = 1
function list_orders(status, page)
  return { items = { { id = 1, total = 10, status = status } }, page = page }
end

-- @admin(group="Orders", type="form", title="Close an order")
-- @route("PATCH", "/api/admin/orders/{id}")
-- @param id int
-- @param reason string
-- @param notify bool = true
-- @param ratio ?float
-- @param extra table
function close_order(id, reason, notify, ratio, extra)
  return { id = id, reason = reason, notify = notify, ratio = ratio, extra = extra }
end

-- @admin(type="import", title="Import orders")
-- @route("POST", "/api/admin/orders/import")
-- @param file UploadedFile
function import_orders(file)
  return { size = file.size }
end

-- @admin(hidden=true)
-- @route("GET", "/api/admin/secret")
function secret_orders()
  return {}
end

-- @route("DELETE", "/api/admin/orders/{id}")
-- @param id int
function delete_order(id)
  return { deleted = id }
end
]],
  ["ui/api/reports.lynl"] = [[
-- @admin(group="Reports", type="action", ability="reports.run")
-- @param days int = 30
-- @param req Request
function build_report(days, req)
  return { days = days, host = req:header("host") }
end

-- @route("GET", "/api/reports/public")
function public_report()
  return {}
end

function plain_helper()
  return 1
end
]],
}

local function files(more)
  local out = {}
  for k, v in pairs(FILES) do out[k] = v end
  for k, v in pairs(more or {}) do out[k] = v or nil end
  return out
end

-- fn(tester, app, folder), with the options of app:admin() when given: otherwise as `lynlua serve` has it
local function with_admin(fn, opts, more)
  S.with_project(files(more), function(dir, project)
    local app = Lyn.App.new(project)
    if opts then app:admin(opts) else app:hot() end
    fn(AppTester.new(app), app, dir)
  end)
end

local users, sign_in = S.users, S.sign_in

local function item(schema, id)
  for _, it in ipairs(schema.items) do
    if it.id == id then return it end
  end
  T.ok(false, "no item " .. id)
end

local function param(it, name)
  for _, p in ipairs(it.params) do
    if p.name == name then return p end
  end
  T.ok(false, "no parameter " .. name)
end

-- ---------------------------------------------------------------------------------------------------------------
-- Pages
-- ---------------------------------------------------------------------------------------------------------------

T.test("the console's pages are the shared files, with the app's name, prefix and headers", function()
  with_admin(function(t)
    local page = t:get("/_lyn/admin"):assert_ok()
    S.same_page(page.body, "admin.html")
    T.contains(page.body, "<title>Corner Shop Admin — Application Admin Console</title>")
    T.contains(page.body, [["/_lyn/admin"]])
    local login = t:get("/_lyn/admin/login"):assert_ok()
    S.same_page(login.body, "admin-login.html")
    T.contains(login.body, [["studioUrl":"/_lyn/studio"]])
    T.contains(login.body, '"devAccounts":[]')
    for _, answer in ipairs({ page, login, S.admin(t, "schema"), S.admin(t, "nothing"), t:get("/_lyn/admin/other") }) do
      T.same(answer:header("cache-control"), "no-store")
      T.same(answer:header("x-content-type-options"), "nosniff")
      T.same(answer:header("x-frame-options"), "DENY")
      T.same(answer:header("content-security-policy"), "frame-ancestors 'none'")
      T.same(answer:header("cross-origin-resource-policy"), "same-origin")
      T.same(answer:header("referrer-policy"), "no-referrer")
    end
    T.same(t:get("/_lyn/admin/other").status, 404)
    T.same(t:get("/_lyn/administrator").status, 404)
    T.same(S.admin(t, "nothing").status, 404)
    for _, path in ipairs({ "/_lyn/admin", "/_lyn/admin/", "/_lyn/admin/login" }) do
      local head = t:request("HEAD", path)
      T.same({ head.status, head.body }, { 200, "" }, path)
      local post = t:post(path, {})
      T.same({ post.status, post:header("allow") }, { 405, "GET, HEAD" }, path)
    end
  end)
end)

T.test("the title: the app's own, the project's name, or Lyn Admin", function()
  local function title(opts, lyn_json)
    local out
    with_admin(function(t) out = S.admin(t, "schema"):json().title end, opts, { ["lyn.json"] = lyn_json })
    return out
  end
  T.same(title({}, '{ "name": "Shop" }'), "Shop Admin")
  T.same(title({ title = "Back office" }, '{ "name": "Shop" }'), "Back office")
  T.same(title({ title = "  " }, "{}"), "Lyn Admin")
  T.same(title({}, '{ "name": "Caf\195\169 \240\159\142\137 </script>" }'), "Caf\195\169 \240\159\142\137 </script> Admin")
  with_admin(function(t) T.ok(not t:get("/_lyn/admin").body:find("</script> Admin", 1, true)) end, {}, { ["lyn.json"] = '{ "name": "</script>" }' })
end)

T.test("a prefix of its own", function()
  with_admin(function(t)
    T.contains(t:get("/internal/admin"):assert_ok().body, [["/internal/admin"]])
    T.same(t:get("/internal/admin/api/schema", { ["X-Lyn-Admin"] = "1" }):assert_ok():json().prefix, "/internal/admin")
    T.same(t:get("/_lyn/admin").status, 404)
  end, { prefix = "internal/admin/" })
  T.same(AdminPanel.new({}, { prefix = "/" }).prefix, "/_lyn/admin")
  -- After signing in and out the pages go there: it can't be another site's address
  for _, prefix in ipairs({ "/\t/other.example", "/\n/other.example", "/a\\b", "/a\0b", "\1//other.example" }) do
    T.err(function() AdminPanel.new({}, { prefix = prefix }) end, "the prefix must be a path")
  end
  T.same(AdminPanel.new({}, { prefix = "//other.example" }).prefix, "/other.example")
end)

T.test("the address of Studio is a path of this site or a web address, or left out", function()
  for url, shown in pairs({ ["/studio"] = true, ["https://dev.example/studio"] = true, ["HTTP://dev.example"] = true, ["javascript:alert(1)"] = false,
    ["//other.example"] = false, ["/\t/other.example"] = false, ["http:/other.example"] = false, ["https://"] = false, ["https://a\nb"] = false,
    ["https:\\\\other.example"] = false }) do
    T.same(AdminPanel.new({}, { studio_url = url }):_studio_url(), shown and url or nil, url)
    T.same(AdminPanel.new({}, { studio_url = function() return url end }):_studio_url(), shown and url or nil, url)
  end
  T.same(AdminPanel.new({}, {}):_studio_url(), nil)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- What it lists
-- ---------------------------------------------------------------------------------------------------------------

T.test("schema: the port, its texts, and every item with its fields", function()
  with_admin(function(t)
    Permissions.grant("reports.run", function() return true end)
    local schema = S.admin(t, "schema"):assert_ok():json()
    T.same({ schema.framework.id, schema.framework.lang, schema.framework.fileExt }, { "lyn-lua", "lua", ".lynl" })
    T.same(schema.features, PortInfo.admin_features())
    T.same(schema.text, PortInfo.admin_text())
    T.same({ schema.mode, schema.loggedIn, schema.loginAvailable, schema.user }, { "dev-loopback", false, false, json.null })
    T.same({ schema.rpcPath, schema.studioUrl }, { "/_lyn/rpc", "/_lyn/studio" })
    T.same(schema.counts, { total = 6, groups = 3, endpoints = 4, rpcs = 1, adminRpcs = 1,
      byType = { table = 1, form = 1, import = 1, action = 3 } })
    T.same(schema.rbacSummary, { permissions = 0, roles = 0, groups = 0 })

    local list = item(schema, "endpoint:GET:/api/admin/orders")
    T.same({ list.kind, list.type, list.title, list.description, list.method, list.path, list.discovery },
      { "endpoint", "table", "All orders", "Every order, newest first", "GET", "/api/admin/orders", "attribute" })
    T.same({ list.autoLoad, list.submitLabel, list.columns, list.icon, list.source }, { true, "Load", { "id", "total" }, "table", "ui/api/admin/orders.lynl:6" })
    local status = param(list, "status")
    T.same({ status.input, status.label, status.placeholder, status.help, status.default, status.required, status.source },
      { "select", "Which", "any", "One of both", "open", false, "query" })
    T.same(status.options, { { value = "closed", label = "Closed" }, { value = "open", label = "Open" } })
    local page = param(list, "page")
    T.same({ page.valueType, page.input, page.step, page.default, page.min, page.rows }, { "int", "number", "1", 1, json.null, 3 })

    local close = item(schema, "endpoint:PATCH:/api/admin/orders/{id}")
    T.same({ close.placeholders, close.autoLoad, close.submitLabel, close.path }, { { "id" }, false, "Submit", "/api/admin/orders/{id}" })
    T.same({ param(close, "id").source, param(close, "id").required }, { "path", true })
    T.same({ param(close, "reason").input, param(close, "reason").source, param(close, "reason").required }, { "textarea", "body", true })
    T.same({ param(close, "notify").input, param(close, "notify").default, param(close, "notify").required }, { "checkbox", true, false })
    T.same({ param(close, "ratio").step, param(close, "ratio").nullable, param(close, "ratio").required }, { "any", true, false })
    T.same({ param(close, "extra").input, param(close, "extra").valueType }, { "json", "array" })

    local import = item(schema, "endpoint:POST:/api/admin/orders/import")
    T.same({ import.hasUpload, import.group, param(import, "file").input, param(import, "file").source }, { true, "General", "file", "file" })

    local delete = item(schema, "endpoint:DELETE:/api/admin/orders/{id}")
    T.same({ delete.discovery, delete.type, delete.danger, delete.group }, { "convention", "action", true, "Orders" })
    T.same(delete.confirm, "Are you sure you want to run Delete Order?")

    local wipe = item(schema, "rpc:ui.pages.index.wipe_cache")
    T.same({ wipe.kind, wipe.ability, wipe.path, wipe.attributes, wipe.discovery }, { "rpc", "admin", json.null, { "@auth('admin')" }, "convention" })
    local report = item(schema, "admin_rpc:ui.api.reports.build_report")
    T.same({ report.kind, report.ability, #report.params, report.params[1].source }, { "admin_rpc", "reports.run", 1, "arg" })

    T.same(schema.groups[1], { name = "Orders", slug = "orders", icon = "", order = 5, description = "", count = 3,
      types = { table = 1, form = 1, action = 1 } })
    T.ok(not schema.phpVersion and not schema.luaVersion)
  end)
end)

T.test("only what is annotated, or everything", function()
  local function ids(opts)
    local out = {}
    with_admin(function(t)
      for _, it in ipairs(S.admin(t, "schema"):json().items) do out[#out + 1] = it.id end
    end, opts)
    table.sort(out)
    return out
  end
  T.same(ids({ auto_discover = false }), { "admin_rpc:ui.api.reports.build_report", "endpoint:GET:/api/admin/orders",
    "endpoint:PATCH:/api/admin/orders/{id}", "endpoint:POST:/api/admin/orders/import" })
  T.same(ids({ include_all = true }), { "admin_rpc:ui.api.reports.build_report", "endpoint:DELETE:/api/admin/orders/{id}",
    "endpoint:GET:/api/admin/orders", "endpoint:GET:/api/reports/public", "endpoint:PATCH:/api/admin/orders/{id}",
    "endpoint:POST:/api/admin/orders/import", "rpc:ui.pages.index.rename_shop", "rpc:ui.pages.index.wipe_cache" })
  -- What is only there because everything is says so
  with_admin(function(t)
    local found = S.admin(t, "schema"):json()
    for id, discovery in pairs({ ["endpoint:GET:/api/reports/public"] = "all", ["rpc:ui.pages.index.rename_shop"] = "all",
      ["rpc:ui.pages.index.wipe_cache"] = "convention", ["endpoint:DELETE:/api/admin/orders/{id}"] = "convention",
      ["endpoint:GET:/api/admin/orders"] = "attribute" }) do T.same(item(found, id).discovery, discovery, id) end
  end, { include_all = true })
end)

T.test("only what reads loads by itself, whatever the app says", function()
  with_admin(function(t)
    for _, kind in ipairs({ "table", "stats", "chart", "log", "detail", "form", "action", "import", "custom" }) do
      Admin.register("on " .. kind, function(x) return x end, { type = kind, auto_load = true, params = { { name = "x", type = "string" } } })
      Admin.register("off " .. kind, function() return {} end, { type = kind, auto_load = false })
      Admin.register("as is " .. kind, function() return {} end, { type = kind })
      Admin.register("waits " .. kind, function(x) return x end, { type = kind, params = { { name = "x", type = "string" } } })
    end
    local found = S.admin(t, "schema"):json()
    for _, kind in ipairs({ "table", "stats", "chart", "log", "detail", "form", "action", "import", "custom" }) do
      local reads = not ({ form = true, action = true, import = true, custom = true })[kind]
      local function loads(name) return item(found, "registered:" .. name .. " " .. kind).autoLoad end
      T.same({ loads("on"), loads("off"), loads("as is"), loads("waits") }, { reads, false, reads, false }, kind)
    end
  end)
end)

T.test("types, tabs and warnings are inferred from names, paths and methods as in every port", function()
  local source = {}
  local function add(fn, method, path, params)
    source[#source + 1] = string.format('-- @route("%s", "%s")\n%sfunction %s(%s)\n  return {}\nend\n', method, path,
      params and "-- @param " .. params .. "\n" or "", fn, params and params:match("^%S+") or "")
  end
  local WANT = {
    { "load_members", "GET", "/api/admin/members", nil, "table", "Members" },
    { "csv_members", "POST", "/admin/members/bulk", "file UploadedFile", "import", "Members" },
    { "import_members", "POST", "/api/admin/{shop}/members", nil, "import", "Members" },
    { "sales_summary", "GET", "/api/admin/sales", nil, "stats", "Sales" },
    { "audit_trail", "GET", "/x/admin/audit", nil, "log", "X" },
    { "sales_trend", "GET", "/api/admin/sales-trend", nil, "chart", "Sales Trend" },
    { "show_member", "GET", "/api/admin/member", nil, "detail", "Member" },
    { "search_members", "POST", "/api/admin/members/search", nil, "table", "Members" },
    { "suspend_member", "POST", "/api/admin/members/suspend", nil, "action", "Members", true },
    { "admin_note", "POST", "/notes", "text string", "form", "Notes" },
    { "admin_ping", "POST", "/", nil, "action", "General" },
  }
  for _, w in ipairs(WANT) do add(w[1], w[2], w[3], w[4]) end
  source[#source + 1] = "-- @admin()\nfunction refresh_all()\n  return {}\nend\n"
  with_admin(function(t)
    local schema = S.admin(t, "schema"):json()
    for _, w in ipairs(WANT) do
      local it = item(schema, "endpoint:" .. w[2] .. ":" .. w[3])
      T.same({ it.type, it.group, it.danger }, { w[5], w[6], w[7] == true }, w[1])
    end
    T.same(item(schema, "admin_rpc:ui.api.shop.refresh_all").group, "General")
  end, nil, { ["ui/api/shop.lynl"] = table.concat(source, "\n") })
  -- What the server's own functions are about is their file's name
  with_admin(function(t)
    T.same(item(S.admin(t, "schema"):json(), "rpc:ui.pages.stock.admin_count").group, "Stock")
  end, nil, { ["ui/pages/stock.lynl"] = "function admin_count()\n  return 1\nend\nfunction StockPage()\n  return <button onClick={function() admin_count() end}>n</button>\nend\n" })
end)

T.test("form fields are inferred from types and names", function()
  local Discovery = require("lyn.admin.discovery")
  for name, input in pairs({ password = "password", api_token = "password", client_secret = "password", email = "email", work_email = "email",
    date = "date", birth_date = "date", due_date_at = "date", update = "text", url = "url", home_url = "url", website = "url", webhook = "url",
    curl = "text", body = "textarea", sql_text = "textarea", notes = "textarea", name = "text" }) do
    T.same(Discovery.input_type(name, "string"), input, name)
  end
  for lua_type, value in pairs({ int = "int", integer = "int", number = "float", float = "float", boolean = "bool", bool = "bool",
    table = "array", list = "array", string = "string", Request = "mixed", anything = "mixed" }) do
    T.same(Discovery.value_type(lua_type), value, lua_type)
  end
  T.same(Discovery.input_type("password", "int"), "number")
end)

T.test("a field's choices: a list, names for values, or pairs of them", function()
  with_admin(function(t)
    local function options(given)
      Admin.register("choose", function() end, { group = "Choices", params = { { name = "kind", type = "string" } }, fields = { kind = { options = given } } })
      local field = item(S.admin(t, "schema"):json(), "registered:choose").params[1]
      T.same(field.input, "select")
      local out = {}
      for i, o in ipairs(field.options) do out[i] = o.value .. "=" .. o.label end
      return table.concat(out, " ")
    end
    T.same(options({ "b", "a", 3, true }), "b=b a=a 3=3 true=true")
    T.same(options({ { value = 1, label = "One" }, { value = "two" }, { label = "no value" }, "é" }), "1=One two=two é=é")
    T.same(options({ b = "B", a = "A" }), "a=A b=B")
    T.same(options({ x = "X", [10] = "ten", [2] = "two" }), "2=two 10=ten x=X", "numbers first, in their order")
  end)
end)

T.test("tabs: their order, their settings, and an address of its own for each", function()
  with_admin(function(t)
    Admin.group("orders", { icon = "tasks", order = 50, description = "What was bought" })
    local function add(id, group, opts)
      opts = opts or {}
      opts.group = group
      Admin.register(id, function() end, opts)
    end
    add("a", "R&D", { order = 7 })
    add("b", "R D", { order = 8 })
    add("c", "\230\151\165\230\156\172", { order = 9 })
    add("d", "\228\184\173\229\155\189", { order = 10 })
    add("e", "Docs", { order = 11 })
    add("f", "Overview", { order = 12 })
    add("g", "RBAC", { order = 13, group_order = 40 })
    add("h", "rbac", { order = 1, group_order = 2 })
    add("i", "rbac", { order = 99, group_order = 1.5 }) -- (the smallest of them counts, whatever is listed first)
    local schema = S.admin(t, "schema"):json()
    local seen, slugs = {}, {}
    for i, g in ipairs(schema.groups) do
      T.ok(not seen[g.slug], "two tabs at #" .. g.slug)
      seen[g.slug] = true
      slugs[i] = g.name .. " " .. g.slug .. " " .. g.order
    end
    T.same(slugs, { "rbac rbac-2 1.5", "R&D r-d 7", "R D r-d-2 8", "\230\151\165\230\156\172 general 9", "\228\184\173\229\155\189 general-2 10",
      "Docs docs-2 11", "Overview overview-2 12", "orders orders 50", "General general-3 100", "Reports reports 100" })
    for _, it in ipairs(schema.items) do T.ok(seen[it.groupSlug], it.id) end
    T.same(item(schema, "registered:b").groupSlug, "r-d-2")
    T.same(item(schema, "registered:g").groupSlug, "rbac-2")
    T.same(schema.groups[8].icon, "tasks")
  end)
  T.err(function() Admin.group("  ") end, "name")
end)

T.test("functions of plain Lua code are listed with the names of their parameters, or what they are said to be", function()
  with_admin(function(t, app)
    Admin.register(" greet ", function(name, req, times) return { name = name, times = times, path = req.path } end, { type = "Form", submit_label = "Hi" })
    Admin.register("typed", function(days, day) return days, day end, {
      type = Admin.STATS, columns = { "a", 2 }, params = { { name = "days", type = "int", default = 7 }, "day", { name = "to", type = "string" } },
      fields = { day = { type = "date", options = { 1, { value = false, label = "No" }, { label = "nothing" } }, min = "2026-01-01", max = 5, step = {}, rows = "6",
        required = true, default = false } },
    })
    local schema = S.admin(t, "schema"):json()
    local greet = item(schema, "registered:greet")
    T.same({ greet.kind, greet.discovery, greet.fn, greet.title, greet.type, greet.submitLabel }, { "admin_rpc", "registered", "greet", "Greet", "form", "Hi" })
    T.same({ #greet.params, greet.params[1].name, greet.params[2].name, greet.params[1].required, greet.params[1].valueType },
      { 2, "name", "times", false, "mixed" })
    T.contains(greet.source, "test_admin_contract.lua:")
    T.same(S.admin(t, "invoke", { id = "registered:greet", args = { name = "Ada", times = 2 } }):json().result,
      { name = "Ada", times = 2, path = "/_lyn/admin/api/invoke" })

    local typed = item(schema, "registered:typed")
    T.same({ typed.columns, typed.autoLoad }, { { "a", "2" }, false }, "it waits for the text it needs")
    T.same({ typed.params[1].valueType, typed.params[1].default, typed.params[1].required }, { "int", 7, false })
    local day = typed.params[2]
    T.same({ day.input, day.required, day.default, day.min, day.max, day.step, day.rows },
      { "date", true, false, "2026-01-01", 5, json.null, 6 })
    T.same(day.options, { { value = "1", label = "1" }, { value = "false", label = "No" } })
    T.same(app:admin_panel():discover(false).handlers["registered:typed"].ability, nil)
  end)
  T.err(function() Admin.register("x", function() end, { type = "grid" }) end, "unknown type 'grid'. Use one of action, chart, custom")
  T.err(function() Admin.register(" ", function() end) end, "id")
  T.err(function() Admin.register("x", "y") end, "function")
  T.same(Admin.normalize_meta({ type = "grid", group = " " }).type, "custom")
  T.same(Admin.normalize_meta({ group = " " }).group, "General")
end)

-- ---------------------------------------------------------------------------------------------------------------
-- Running it
-- ---------------------------------------------------------------------------------------------------------------

local function invoke(t, id, args, headers) return S.admin(t, "invoke", { id = id, args = args and json.object(args) }, headers) end

T.test("invoke: what a function answers", function()
  with_admin(function(t)
    local seen
    local Response = Lyn.Response
    local RESULTS = {
      { function() return { items = json.array({}), none = json.null } end, { items = {}, none = json.null } },
      { function() end, json.null },
      { function() return false end, false },
      { function() return "caf\195\169 \255" end, "caf\195\169 \239\191\189" },
      { function() return Response.json({ a = 1, b = json.null }) end, { a = 1, b = json.null } },
      { function() return Response.text("plain text") end, "plain text" },
      { function() return Response.text("") end, "" },
      { function(args) seen = args return true end, true },
    }
    for i, r in ipairs(RESULTS) do
      Admin.register("r" .. i, r[1])
      local answer = invoke(t, "registered:r" .. i, i == 8 and { args = { x = json.null, y = { json.null, 2 } } } or nil):assert_ok():json()
      T.same({ answer.ok, answer.status, answer.result }, { true, 200, r[2] }, "result " .. i)
      T.same(type(answer.durationMs), "number")
    end
    T.same(seen.x, nil, "a null is no value, as in a call from a page")
    T.same(invoke(t, "endpoint:PATCH:/api/admin/orders/{id}", { id = "7", reason = "x", extra = { a = 1 }, notify = "0" }):json().result,
      { id = 7, reason = "x", notify = false, extra = { a = 1 } })
    Admin.register("created", function() return Response.json({ id = 3 }, 201) end)
    T.same({ invoke(t, "registered:created").status, invoke(t, "registered:created"):json().status }, { 200, 201 })
    Admin.register("gone", function() return Response.json({ why = "x" }, 410) end)
    local gone = invoke(t, "registered:gone")
    T.same({ gone.status, gone:json().ok, gone:json().result }, { 410, false, { why = "x" } })
  end)
end)

T.test("invoke: what goes wrong, in the shape the page shows", function()
  with_admin(function(t, app)
    Admin.register("invalid", function() Lyn.ValidationError.raise({ title = { "Required" } }) end)
    Admin.register("refused", function() RpcError.raise("Not today", 409, { try = "tomorrow" }) end)
    Admin.register("broken", function() error("secret detail \255") end)
    Admin.register("unsendable", function() return { f = print } end)
    local invalid = invoke(t, "registered:invalid")
    T.same({ invalid.status, invalid:json().errors, invalid:json().status }, { 422, { title = { "Required" } }, 422 })
    local refused = invoke(t, "registered:refused")
    T.same({ refused.status, refused:json().error, refused:json().data }, { 409, "Not today", { try = "tomorrow" } })
    local broken = invoke(t, "registered:broken")
    T.same(broken.status, 500)
    T.contains(broken:json().error, "secret detail \239\191\189")
    -- An address in a message goes without its password, whatever kind of failure it is
    for kind, status in pairs({ error = 500, refused = 503, invalid = 422 }) do
      Admin.register("leaks", function()
        local message = "can't reach redis://app:S3cr/et@1@cache or app:S3cr/et@1@queue; ask ann@x.example"
        if kind == "refused" then RpcError.raise(message, 503) elseif kind == "invalid" then Lyn.ValidationError.raise({}, message) end
        error(message)
      end)
      local leaks = invoke(t, "registered:leaks")
      T.same(leaks.status, status)
      T.ok(not leaks.body:find("S3cr", 1, true), leaks.body)
      if kind ~= "invalid" then T.contains(leaks:json().error, "ask ann@x.example") end
    end
    T.same(invoke(t, "registered:unsendable").status, 500)

    Lyn.ServerRegistry.configure({ exception_mapper = function(err)
      return tostring(err):find("secret detail", 1, true) and RpcError.new("Mapped", 418) or nil
    end })
    T.same({ invoke(t, "registered:broken").status, invoke(t, "registered:broken"):json().error }, { 418, "Mapped" })
    Lyn.ServerRegistry.configure({ guard = function(fn) return fn ~= "ui.api.reports.build_report" end })
    Permissions.grant("reports.run", function() return true end)
    T.same(invoke(t, "admin_rpc:ui.api.reports.build_report", {}).status, 403, "the app's rule for server functions")
    T.same(invoke(t, "registered:refused").status, 409)

    for _, case in ipairs({
      { {}, 400, "Specify an admin item id" }, { { id = "  " }, 400, "Specify an admin item id" }, { { id = json.null }, 400 },
      { { id = { "x" } }, 422, '"id" must be text' }, { { id = "registered:nothing" }, 404, "Unknown admin action 'registered:nothing'" },
      { { id = "registered:refused", args = "x" }, 422, '"args" must be an object' }, { { id = "registered:refused", args = { 1 } }, 422 },
      { { id = "registered:refused", args = json.array({}) }, 409 }, { { id = "registered:refused", args = json.null }, 409 },
      { { id = "endpoint:GET:/api/admin/secret" }, 404 }, { { id = "rpc:ui.api.reports.plain_helper" }, 404 },
      { { id = "endpoint:PATCH:/api/admin/orders/{id}", args = { id = "x" } }, 422 },
      { { id = "endpoint:PATCH:/api/admin/orders/{id}", args = { nope = 1 } }, 400 },
      { "[1]", 400, "Send a JSON object" }, { "{", 400, "Send a JSON object" }, { "null", 400 }, { "", 400, "Specify an admin item id" },
    }) do
      local answer = S.admin(t, "invoke", case[1])
      T.same(answer.status, case[2], json.encode(case[1]))
      T.same(answer:json().ok, false)
      if case[3] then T.contains(answer:json().error, case[3]) end
    end
    local get = S.admin(t, "invoke")
    T.same({ get.status, get:header("allow") }, { 405, "POST" })

    -- An administrator elsewhere learns no more of it than a visitor does
    Lyn.ServerRegistry.configure({ exception_mapper = function() return nil end })
    app:admin({ guard = function() return true end, allow_loopback_dev = true, hosts = { "localhost" } })
    T.contains(invoke(t, "registered:broken"):json().error, "secret detail")
    T.same(invoke(t, "registered:broken", nil, { ["X-Forwarded-For"] = "192.0.2.7" }):json().error, "Internal Server Error")
    app:admin({ guard = function() return true end })
    Lyn.ServerRegistry.configure({ debug = false, exception_mapper = function() return nil end })
    T.same(invoke(t, "registered:broken"):json().error, "Internal Server Error", "nothing of it outside development")
  end)
end)

T.test("invoke: an item's ability, and the function's own rules", function()
  with_admin(function(t)
    local REPORT, WIPE = "admin_rpc:ui.api.reports.build_report", "rpc:ui.pages.index.wipe_cache"
    -- The developer sees everything; what the function itself asks for still holds
    T.same(invoke(t, REPORT, { days = 3 }):assert_ok():json().result, { days = 3, host = "localhost:8000" })
    T.same(invoke(t, WIPE).status, 401)
    -- With somebody signed in to the app, what they may not do isn't theirs to run
    users()
    Auth.define_gate("reports.run", function(u) return u.name == "Ada" end)
    Auth.define_gate("admin", function() return false end)
    sign_in(t):assert_ok()
    T.same(invoke(t, REPORT, {}).status, 200)
    T.same(invoke(t, WIPE).status, 403)
  end)
  with_admin(function(t)
    users()
    Auth.define_gate("console", function() return true end)
    Auth.define_gate("reports.run", function(u) return u.name == "Ada" end)
    sign_in(t):assert_ok()
    T.ok(item(S.admin(t, "schema"):json(), "admin_rpc:ui.api.reports.build_report"))
    t:clear_cookies()
    sign_in(t, "bob@example.com"):assert_ok()
    for _, it in ipairs(S.admin(t, "schema"):json().items) do T.ok(it.ability == json.null, it.id .. " isn't Bob's") end
    T.same(invoke(t, "admin_rpc:ui.api.reports.build_report", {}).status, 403)
  end, { ability = "console" })
end)

-- ---------------------------------------------------------------------------------------------------------------
-- Docs
-- ---------------------------------------------------------------------------------------------------------------

T.test("docs: the nine sections, with tokens the page knows and samples that compile", function()
  with_admin(function(t)
    local sections = S.admin(t, "docs"):assert_ok():json().sections
    local ids, icons = {}, {}
    for icon in require("lyn.dev.shared_ui").file("admin.html"):match("const ICONS = {(.-)\n};"):gmatch("\n%s*['\"]?([%w-]+)['\"]?%s*:") do icons[icon] = true end
    for i, s in ipairs(sections) do
      ids[i] = s.id
      T.ok(icons[s.icon], s.id .. ": no icon " .. s.icon)
      for token in s.html:gmatch("{{(.-)}}") do
        local icon = token:match("^icon:([%w-]+):%d+$")
        T.ok((icon and icons[icon]) or ({ copy = true, prefix = true, rpcPath = true, mode = true, ["widget:discoveryRows"] = true,
          ["count:total"] = true, ["count:endpoints"] = true, ["count:groups"] = true, ["count:rpcsAll"] = true })[token], s.id .. ": {{" .. token .. "}}")
      end
      T.ok(not (s.html .. s.label):find("PHP") and not s.html:find("#[", 1, true) and not s.html:find("=&gt;", 1, true), s.id .. " is about another language")
    end
    T.same(ids, { "quickstart", "discovery", "attributes", "groups", "types", "fields", "csv", "rbac", "security" })
    local post = S.admin(t, "docs", {})
    T.same({ post.status, post:header("allow") }, { 405, "GET" })
  end)
  for name, sample in pairs(AdminDocs.SAMPLES) do S.compiles(sample[1], sample[2], "sample " .. name) end
  S.compiles("lynl", (PortInfo.admin_text().emptyCode), "emptyCode")
end)

T.test("docs: the members' import does what it says", function()
  with_admin(function(t)
    users()
    Db.execute("ALTER TABLE users ADD COLUMN title TEXT")
    local ADMIN = { ["X-Lyn-Admin"] = "1" }
    sign_in(t):assert_ok()
    Auth.define_gate("admin", function() return true end)
    local csv = "\239\187\191Name,Email,Role,Title\r\nEve,EVE@example.com,,\"Boss, of all\"\r\nBob,bob@example.com,member,\r\n,no-name@example.com,,\r\n"
    local function import(dry)
      return t:upload("/api/admin/users/import", { file = { name = "m.csv", content = csv, type = "text/csv" } }, { dry_run = dry }, ADMIN):assert_ok():json()
    end
    local dry = import("1")
    T.same({ dry.dryRun, dry.totalRows, dry.imported, dry.skipped }, { true, 3, 1, 2 })
    T.same(Db.table("users"):count(), 2)
    local done = import("0")
    T.same({ done.imported, done.created[1].email, done.errors[1].reason, done.errors[2].reason }, { 1, "eve@example.com", "Email already exists", "Invalid name or email" })
    T.same(Db.table("users"):where("email", "eve@example.com"):first().title, "Boss, of all")
  end, nil, { ["ui/api/members.lynl"] = AdminDocs.SAMPLES.import[2] })
end)

T.test("the pages' scripts parse", function()
  with_admin(function(t)
    local dir = fs.mkdtemp("lyn-admin-js")
    for i, body in ipairs({ t:get("/_lyn/admin").body, t:get("/_lyn/admin/login").body, t:get("/_lyn/studio").body,
      require("lyn.dev.shared_ui").admin_forbidden("T", "/x", "r") }) do
      local n = 0
      for script in body:gmatch("<script[^>]*>(.-)</script>") do
        n = n + 1
        local file = fs.join(dir, i .. "-" .. n .. ".js")
        fs.write_file(file, script)
        local res = require("lyn.util.child_process").run({ "node", "--check", file }, { timeout = 60 })
        T.same(res.code, 0, "page " .. i .. ": " .. res.output)
      end
      T.ok(n > 0 or i == 4, "page " .. i .. " has no script")
    end
    fs.rm_rf(dir)
  end)
end)
