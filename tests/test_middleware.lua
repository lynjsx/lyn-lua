-- Middleware for the whole app from bootstrap.lua (project:use) and for a folder (@middleware on its layout).
local T = require("harness")
local Lyn = require("lyn")
local AppTester = require("lyn.testing.app_tester")
local fs = require("lyn.util.fs")

ROUND2_HELPERS = true
local net = dofile(T.root .. "/tests/test_hardening_round2.lua")
ROUND2_HELPERS = nil

local function make_project(files)
  Lyn.reset_all()
  local dir = fs.realpath(fs.mkdtemp("lyn-mw"))
  files["lyn.json"] = files["lyn.json"] or '{ "bootstrap": "bootstrap.lua" }'
  for rel, src in pairs(files) do fs.write_file(fs.join(dir, rel), src) end
  return Lyn.Project.from_config(fs.join(dir, "lyn.json"))
end

local PAGE = "function Page%s()\n  return (<b>%s</b>)\nend\n"
local function page(name) return (PAGE:format(name, "page " .. name)) end

T.test("project:use in bootstrap.lua: pages, endpoints, server functions, files and live updates", function()
  local proj = make_project({
    ["bootstrap.lua"] = [[
return function(project)
  Live.channel("news", true)
  project:use(function(req, next_fn)
    if req:header("x-key") ~= "open" then return Response.json({ error = "Closed" }, 401) end
    return next_fn(req):with_header("X-Outer", "1")
  end)
end]],
    ["public/a.txt"] = "file",
    ["ui/pages/index.lynl"] = page("Home"),
    ["ui/api.lynl"] = "-- @route('GET', '/api/x')\nfunction api_x() return { x = 1 } end\n"
      .. "-- @rpc\nfunction ping() return 'pong' end\n",
  })
  local app = Lyn.App.new(proj)
  local t = AppTester.new(app)
  for _, uri in ipairs({ "/", "/api/x", "/a.txt", "/nothing", "/_lyn/live?channels=news" }) do
    t:get(uri):assert_status(401)
    local res = t:get(uri, { ["X-Key"] = "open" })
    T.ok(res.response.status ~= 401, uri)
    res:assert_header("X-Outer", "1")
  end
  t:rpc("ping"):assert_status(401)
  -- the open stream of the server, which App:handle doesn't answer
  local srv, port = net.serve(app)
  local head = "GET /_lyn/live?channels=news HTTP/1.1\r\nHost: localhost\r\nAccept: text/event-stream\r\n"
  local closed = net.exchange(srv, port, head .. "\r\n")
  local open = net.exchange(srv, port, head .. "X-Key: open\r\n\r\n")
  local denied = net.exchange(srv, port, (head:gsub("news", "private")) .. "X-Key: open\r\n\r\n")
  srv:stop()
  T.eq(closed, "401")
  T.eq(open, "200")
  T.eq(denied, "403")
end)

T.test("project:use refuses what isn't a middleware; app:use comes after it", function()
  local proj = make_project({ ["bootstrap.lua"] = "return function() end", ["ui/pages/index.lynl"] = page("Home") })
  T.err(function() proj:use("auth") end, "not a middleware")
  T.err(function() proj:use(nil) end, "not a middleware")
  local order = {}
  local function mark(name) return function(req, next_fn) order[#order + 1] = name; return next_fn(req) end end
  proj:use(mark("a"), { handle = function(_, req, next_fn) order[#order + 1] = "b"; return next_fn(req) end })
  Lyn.App.new(proj):use(mark("c"))
  local app = Lyn.App.new(proj):use(mark("d")) -- an app's own middleware stays its own
  AppTester.new(app):get("/"):assert_ok()
  T.eq(table.concat(order, ""), "abd")
end)

T.test("@middleware on a layout runs for every page in its folder, before the page's own guards", function()
  local proj = make_project({
    ["bootstrap.lua"] = [[
local Attributes = require("lyn.http.attributes")
RAN = {}
return function()
  for _, name in ipairs({ "root", "staff", "own" }) do
    Attributes.register_middleware(name, function(req, next_fn)
      RAN[#RAN + 1] = name
      if name == "staff" and req:header("x-staff") ~= "1" then return Response.redirect("/sign-in") end
      return next_fn(req)
    end)
  end
end]],
    ["ui/pages/layout.lynl"] = "-- @middleware('root')\nfunction RootLayout(children)\n  return (<main>{children}</main>)\nend\n",
    ["ui/pages/NotFound.lynl"] = "function NotFound()\n  return (<i>nothing here</i>)\nend\n",
    ["ui/pages/index.lynl"] = page("Home"),
    ["ui/pages/staff/Layout.lynl"] = "-- @middleware('staff', 'root')\nfunction StaffLayout(children)\n  return (<aside>{children}</aside>)\nend\n",
    ["ui/pages/staff/index.lynl"] = page("Staff"),
    ["ui/pages/staff/deep/one.lynl"] = "-- @middleware('own', 'staff')\n" .. page("One"),
    ["ui/pages/staff/gone.lynl"] = "function PageGone()\n  Page.not_found()\n  return (<b>x</b>)\nend\n",
  })
  T.eq(#proj:check(), 0, tostring(proj:check()[1]))
  local t = AppTester.new(Lyn.App.new(proj))
  local function ran(uri, headers)
    RAN = {}
    local res = t:get(uri, headers)
    return table.concat(RAN, " "), res
  end
  local staff = { ["X-Staff"] = "1" }
  T.eq((ran("/")), "root")
  local names, res = ran("/staff")
  T.eq(names, "root staff")
  res:assert_redirect("/sign-in")
  T.ok(not res.response.body:find("page Staff", 1, true))
  names, res = ran("/staff", staff)
  T.eq(names, "root staff")
  res:assert_ok():assert_see("page Staff")
  T.eq((ran("/staff/deep/one", staff)), "root staff own")
  t:get("/staff/deep/one"):assert_redirect("/sign-in")
  -- 404: the root layout is shown around it, so its middleware runs, once
  names, res = ran("/no/such/page")
  T.eq(names, "root")
  res:assert_status(404):assert_see("nothing here"):assert_see("<main>")
  names, res = ran("/staff/gone", staff)
  T.eq(names, "root staff")
  res:assert_status(404)
  RAN = nil
end)

T.test("@middleware on a layout fails closed when nobody registered it", function()
  local proj = make_project({
    ["bootstrap.lua"] = "return function() end",
    ["ui/pages/Layout.lynl"] = "-- @middleware('nobody')\nfunction Layout(children)\n  return (<main>{children}</main>)\nend\n",
    ["ui/pages/index.lynl"] = page("Home"),
  })
  Lyn.ServerRegistry.configure({ error_reporter = function() end })
  local res = AppTester.new(Lyn.App.new(proj)):get("/"):assert_status(500)
  T.ok(not res.response.body:find("page Home", 1, true))
  Lyn.ServerRegistry.reset()
end)
