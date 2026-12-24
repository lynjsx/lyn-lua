-- What an app answers around its pages: the browser runtime, refusals of guards and middlewares, Live's hub, the
-- OpenResty adapter, and what the project says about itself.
local T = require("harness")
local S = require("support")
local Lyn = require("lyn")
local Attributes = require("lyn.http.attributes")
local OpenResty = require("lyn.integration.openresty")
local Request = require("lyn.http.request")
local Response = require("lyn.http.response")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

local FILES = {
  ["ui/pages/index.lynl"] = [[
-- @middleware('answer')
function guarded_call(word)
  return "got " .. word
end

-- @permission('stock.edit')
function edit_stock()
  return "edited"
end

function HomePage()
  return <main><button type="button" onClick={function() guarded_call("a") edit_stock() end}>Go</button></main>
end
]],
  ["ui/pages/stock.lynl"] = "-- @permission('stock.see')\nfunction StockPage()\n  return <p>Stock</p>\nend\n",
  ["ui/pages/NotFound.lynl"] = "function NotFoundPage()\n  return <h1>Nothing here</h1>\nend\n",
  ["ui/components/Badge.lynl"] = "function Badge(props)\n  return <b>{props.text}</b>\nend\n",
  ["ui/api/a.lynl"] = [[
-- @service('billing')
function charge(n)
  return n
end

-- @route('GET', '/api/things/{id}')
-- @param req request
function api_things(id, req)
  return { id = req:input("id"), q = req:input("q", "none"), other = req:input("other", "default"), file = req:file("f") == nil }
end

-- @route('POST', '/api/things/{id}')
-- @param req request
function api_things_post(id, req)
  return { id = req:input("id"), q = req:input("q", "none"), form = req:input("form", "none") }
end

-- @route('GET', '/api/go')
function api_go()
  return require("lyn.http.response").redirect("/č")
end

-- @route('GET', '/api/stock')
-- @permission('stock.see')
function api_stock()
  return { ok = true }
end
]],
}

-- fn(tester, app, folder) with a middleware called "answer" whose answer is `res()` (nil: goes on)
local function with_app(fn)
  S.with_app(FILES, function(t, app, dir)
    local res = function() return nil end
    Attributes.register_middleware("answer", function(_, next) return res() or next() end)
    fn(t, app, dir, function(f) res = f end)
  end)
end

local function call(t, name, args)
  return json.decode(t:request("POST", "/_lyn/rpc", { headers = { ["Content-Type"] = "application/json", ["X-Lyn-RPC"] = "1",
    Origin = "http://localhost:8000" }, body = json.encode({ fn = name, args = json.array(args or {}) }) }).body)
end

T.test("the runtime's files: each part by its name, kept long only with a version", function()
  with_app(function(t, app)
    local lyn = t:request("GET", "/_lyn/lyn.js")
    T.eq(lyn.status, 200)
    T.eq(lyn:header("Content-Type"), "application/javascript; charset=utf-8")
    T.eq(lyn:header("Cache-Control"), "no-cache")
    T.contains(t:request("GET", "/_lyn/lyn.js?v=1"):header("Cache-Control"), "immutable")
    local nav, hmr = t:request("GET", "/_lyn/lyn.js?part=nav").body, t:request("GET", "/_lyn/lyn.js?part=hmr").body
    T.ok(nav ~= hmr and nav ~= lyn.body, "three different parts")
    T.eq(t:request("GET", "/_lyn/assets/nav.js").body, nav)
    T.eq(t:request("GET", "/_lyn/assets/hmr.js").body, hmr)
    T.eq(t:request("GET", "/_lyn/assets/lyn.js").body, lyn.body)
    for _, part in ipairs({ "blocks", "../lyn", "nav.js", "" }) do
      T.eq(t:request("GET", "/_lyn/lyn.js?part=" .. part).status, 404, part)
    end
    T.ok(lyn:header("Content-Security-Policy") or lyn:header("X-Frame-Options"), "with the security headers")
    app:without_security_headers()
    T.eq(t:request("GET", "/"):header("X-Frame-Options"), nil)
  end)
end)

T.test("a call refused by a middleware says why, in its words when they are for a reader", function()
  with_app(function(t, _, _, answers)
    T.eq(call(t, "guarded_call", { "a" }).result, "got a")
    for _, case in ipairs({
      { Response.json({ ok = false, error = "Closed on Sundays" }, 403), "Closed on Sundays" },
      { Response.json({ ok = false }, 403), "Forbidden" },
      { Response.json({ ok = false, error = "" }, 401), "Unauthenticated" },
      { Response.text("  Come back later  ", 429), "Come back later" },
      { Response.text("   ", 403), "Forbidden" },
      { Response.new(401, {}, ""), "Unauthenticated" },
      { Response.html("<h1>A whole page</h1>", 403), "Forbidden" },
      { Response.text(("long "):rep(500), 403), "Forbidden" },
      { Response.new(409, { ["Content-Type"] = "text/html" }, "<p>x</p>"), "Conflict" },
    }) do
      answers(function() return case[1] end)
      local got = call(t, "guarded_call", { "a" })
      T.eq(got.ok, false)
      T.contains(got.error, case[2])
      T.eq(got.result, nil)
    end
  end)
end)

T.test("@permission sends a guest to sign in, or says 401 to a program", function()
  with_app(function(t)
    local page = t:request("GET", "/stock")
    T.eq(page.status, 302)
    T.contains(page:header("Location"), Lyn.Auth.login_redirect())
    T.eq(t:request("GET", "/stock", { headers = { Accept = "application/json" } }).status, 401)
    T.eq(t:request("GET", "/api/stock", { headers = { Accept = "application/json" } }).status, 401)
    T.contains(call(t, "edit_stock").error, "Unauthenticated")
    T.eq(t:request("PUT", "/api/stock").status, 405)
    T.eq(t:request("PUT", "/api/stock"):header("Allow"), "GET")
  end)
end)

T.test("req:input(): the path first, then JSON, the form and the query", function()
  with_app(function(t)
    local function got(res) return json.decode(res.body) end
    local first = got(t:request("GET", "/api/things/7?id=8&q=red"))
    T.same({ first.id, first.q, first.other, first.file }, { "7", "red", "default", true })
    local JSON_TYPE = { ["Content-Type"] = "application/json", Origin = "http://localhost:8000" }
    local second = got(t:request("POST", "/api/things/7?q=red", { headers = JSON_TYPE, body = '{"q":"blue","id":9}' }))
    T.same({ second.id, second.q }, { "7", "blue" })
    local third = got(t:request("POST", "/api/things/7?q=red", { body = "form=yes&q=green",
      headers = { ["Content-Type"] = "application/x-www-form-urlencoded", Origin = "http://localhost:8000" } }))
    T.same({ third.q, third.form }, { "green", "yes" })
    T.same(Request.limits(), { max_body_bytes = 10 * 1048576, max_json_bytes = 1048576 })
  end)
end)

T.test("a page's error is shown where it is: a broken file, and what a middleware is called", function()
  with_app(function(t, app, dir)
    app:use({ __name = "Logs", handle = function(_, _, next) return next() end },
      setmetatable({ handle = function(_, _, next) return next() end }, { __name = "Counts" }), function(_, next) return next() end)
    local names = app:describe_middlewares()
    T.same({ names[#names - 2], names[#names - 1], names[#names] }, { "Logs", "Counts", "function" })
    fs.write_file(dir .. "/ui/pages/broken.lynl", "function BrokenPage()\n  return <p>\nend\n")
    local page = t:request("GET", "/")
    T.eq(page.status, 500)
    T.contains(page.body, "ui/pages/broken.lynl")
  end)
end)

T.test("Live over a hub: the pages get its address and a token for their channels", function()
  with_app(function(t)
    S.with_env({ APP_KEY = "a-key-that-is-long-enough-for-this-test" }, function()
      Lyn.Live.channel("news", true)
      Lyn.Live.set_hub_url("https://hub.example.com/live")
      local got = json.decode(t:request("GET", "/_lyn/live?channels=news").body)
      T.eq(got.hub, "https://hub.example.com/live")
      T.same(Lyn.Live.verify_token(got.token).channels, { "news" })
      Lyn.Live.set_hub_url(nil)
    end)
    -- As a stream from a server that keeps no connections open: what there is, and when to come back
    local stream = t:request("GET", "/_lyn/live?channels=news&stream=1").body
    T.contains(stream, "retry: 1500\n: cursor 0")
    Lyn.Db.connect("sqlite::memory:")
    Lyn.Live.publish("news", { title = "hello" })
    stream = t:request("GET", "/_lyn/live?channels=news&stream=1").body
    T.ok(stream:find("id: %d+\ndata: {"), stream)
    T.contains(stream, "hello")
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- OpenResty
-- ---------------------------------------------------------------------------------------------------------------

-- An `ngx` for one request, and what it was told to answer
local function nginx(method, uri, opts)
  opts = opts or {}
  local ngx = { header = {}, var = { request_uri = uri, remote_addr = "203.0.113.9", scheme = "http" } }
  ngx.req = {
    read_body = function() ngx.body_read = true end,
    get_method = function() return method end,
    get_headers = function() return opts.headers or { host = "localhost" } end,
    get_body_data = function() return opts.body end,
    get_body_file = function() return opts.body_file end,
  }
  ngx.print = function(text) ngx.printed = text end
  ngx.now = opts.now
  ngx.sleep = opts.sleep
  return ngx
end

T.test("OpenResty: a body nginx put in a file, a header without a value, cookies, HEAD", function()
  with_app(function(_, app, dir)
    local file = dir .. "/body"
    fs.write_file(file, "form=from-the-file")
    local headers = { host = "localhost", ["content-type"] = "application/x-www-form-urlencoded", ["x-empty"] = true,
      origin = "http://localhost", accept = { "application/json", "text/html" } }
    local ngx = nginx("POST", "/api/things/3", { headers = headers, body_file = file })
    OpenResty.handle_ngx(app, ngx)
    T.eq(ngx.status, 200, ngx.printed)
    T.eq(json.decode(ngx.printed).form, "from-the-file")
    -- One byte more than allowed is refused rather than cut
    Request.configure_limits({ max_body_bytes = 10 })
    ngx = nginx("POST", "/api/things/3", { headers = headers, body_file = file })
    OpenResty.handle_ngx(app, ngx)
    Request.configure_limits({ max_body_bytes = Request.DEFAULT_MAX_BODY })
    T.eq(ngx.status, 413)
    T.err(function() OpenResty.handle_ngx(app, nginx("POST", "/api/things/3", { headers = headers, body_file = file .. "-gone" })) end,
      "cannot read the request body file")
    ngx = nginx("GET", "/api/go")
    OpenResty.handle_ngx(app, ngx)
    T.same({ ngx.status, ngx.header.Location }, { 302, "/%C4%8D" })
    app:use(function(_, next) return next():with_cookie("seen", "1") end)
    ngx = nginx("HEAD", "/")
    OpenResty.handle_ngx(app, ngx)
    T.eq(ngx.printed, nil)
    T.contains(table.concat(ngx.header["Set-Cookie"], "\n"), "seen=1")
  end)
end)

T.test("OpenResty: one request at a time in a worker, and an error is a 500 without its text", function()
  with_app(function(_, app)
    local clock = 1000
    local function now() return clock end
    local handle, inside = app.handle, nil
    app.handle = function(self, req)
      -- While this one waits, another comes: it gets its turn too late
      inside = nginx("GET", "/", { now = now, sleep = function(s) clock = clock + s * 1000 end })
      OpenResty.handle_ngx(self, inside)
      return handle(self, req)
    end
    local outer = nginx("GET", "/", { now = now })
    OpenResty.handle_ngx(app, outer)
    T.eq(outer.status, 200)
    T.eq(inside.status, 503)
    T.eq(inside.header["Retry-After"], "1")
    local ServerRegistry = require("lyn.runtime.server_registry")
    local report, reported = ServerRegistry.report, nil
    ServerRegistry.report = function(err) reported = tostring(err) end
    app.handle = function() error("secret detail") end
    local failed = nginx("GET", "/", { now = now })
    OpenResty.handle_ngx(app, failed)
    ServerRegistry.report, app.handle = report, handle
    T.eq(failed.status, 500)
    T.eq(failed.printed:find("secret", 1, true), nil)
    T.contains(reported, "secret detail")
    -- (its turn was given back)
    local after = nginx("GET", "/", { now = now })
    OpenResty.handle_ngx(app, after)
    T.eq(after.status, 200)
    T.contains(OpenResty.island(app, "ui.components.Badge.Badge", { text = "<new>" }), "&lt;new&gt;</b>")
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- What the project says about itself
-- ---------------------------------------------------------------------------------------------------------------

T.test("the project's lyn.json from a folder inside it, its permissions and services, and a fresh start", function()
  with_app(function(t, app, dir)
    local project = app.project
    T.eq(Lyn.Project.find_config(dir .. "/ui/pages"), dir .. "/lyn.json")
    T.eq(Lyn.Project.find_config("/"), nil)
    T.eq(Lyn.Project.from_config(dir).root, project.root)
    T.eq(Lyn.App.from_config(dir .. "/lyn.json").project.root, project.root)
    T.eq(t:request("GET", "/").status, 200)
    local keys = {}
    for _, permission in ipairs(project:permissions()) do keys[permission.key] = true end
    T.same(keys, { ["stock.edit"] = true, ["stock.see"] = true })
    T.same(project:services(), { billing = { "ui.api.a.charge" } })
    T.same(Attributes.describe({ service = "billing" }), { "@service('billing')" })
    T.eq(Attributes.has_middleware("answer"), true)
    T.eq(Attributes.has_middleware("nobody"), false)
    T.ok(fs.is_dir(project.cache_dir))
    project:clear()
    T.eq(fs.is_dir(project.cache_dir), false)
    T.eq(t:request("GET", "/").status, 200)
  end)
end)

T.test("Permissions: what the code names, with what administrators added", function()
  with_app(function(_, app)
    app.project:refresh()
    local Permissions = Lyn.Permissions
    local function keys(list)
      local out = {}
      for i, o in ipairs(list) do out[i] = o.group .. "/" .. o.key .. "/" .. o.source end
      return out
    end
    T.same(#Permissions.list_objects(), 0)
    local found = Permissions.discover_in_project(app.project)
    T.eq(#found, 2)
    T.eq(found[1].label, "Stock — Edit")
    T.eq(found[1].source, "discovered")
    Lyn.Db.connect("sqlite::memory:")
    T.ok(Permissions.save_custom("reports.print", { label = "Print reports", category = "Reports" }))
    local all = keys(Permissions.list_objects())
    T.eq(#all, 3)
    T.contains(table.concat(all, " "), "Reports/reports.print/custom")
    T.eq(#Permissions.discover_in_project(app.project), 3)
  end)
end)

T.test("Studio's graph has the 404 page, and says which file it can't read", function()
  with_app(function(_, app, dir)
    app.project:refresh()
    local function component(graph, name)
      for _, c in ipairs(graph.components) do if c.name == name then return c end end
    end
    local graph = app.project:graph()
    T.eq(component(graph, "NotFoundPage").route, "/*")
    T.eq(component(graph, "NotFoundPage").kind, "page")
    T.eq(#graph.problems, 0)
    local read = fs.read_file
    fs.read_file = function(path) if path:find("Badge", 1, true) then return nil end return read(path) end
    local ok, without = pcall(app.project.graph, app.project)
    fs.read_file = read
    T.ok(ok, without)
    T.eq(component(without, "Badge"), nil)
    T.same(without.problems, { { file = "ui/components/Badge.lynl", line = 0, message = "Cannot read ui/components/Badge.lynl" } })
    -- A component the compiler refuses is still drawn, and the reason is told with its line
    fs.write_file(dir .. "/ui/components/Odd.lynl", "function Odd()\n  local n = state(0)\n  local key = 'a' .. 'b'\n  local theme = context(key, 1)\n  return <b>{n}</b>\nend\n")
    local odd = app.project:graph()
    T.ok(component(odd, "Odd"), "drawn")
    T.same(odd.problems, { { file = "ui/components/Odd.lynl", line = 4,
      message = "context() requires a valid string key (letters, digits, _, ., -)" } })
  end)
end)
