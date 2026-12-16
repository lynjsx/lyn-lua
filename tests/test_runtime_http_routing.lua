-- Exhaustive tests for runtime/*, http/*, routing/*, project, and integration/openresty.
local T = require("harness")
local RawHtml = require("lyn.runtime.raw_html")
local RpcError = require("lyn.runtime.rpc_error")
local Handler = require("lyn.runtime.handler")
local Html = require("lyn.runtime.html")
local Context = require("lyn.runtime.context")
local Page = require("lyn.runtime.page")
local ZIndex = require("lyn.runtime.z_index")
local BrowserFunctions = require("lyn.runtime.browser_functions")
local BrowserRuntime = require("lyn.runtime.browser_runtime")
local ComponentContext = require("lyn.runtime.component_context")
local ComponentRegistry = require("lyn.runtime.component_registry")
local ServerRegistry = require("lyn.runtime.server_registry")
local Helpers = require("lyn.runtime.helpers")
local Response = require("lyn.http.response")
local UploadedFile = require("lyn.http.uploaded_file")
local Request = require("lyn.http.request")
local Pipeline = require("lyn.http.pipeline")
local SecurityHeaders = require("lyn.http.security_headers")
local Cors = require("lyn.http.cors")
local Outbound = require("lyn.http.outbound")
local Attributes = require("lyn.http.attributes")
local RouteTable = require("lyn.routing.route_table")
local OpenResty = require("lyn.integration.openresty")
local Project = require("lyn.project")
local App = require("lyn.http.app")
local AppTester = require("lyn.testing.app_tester")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

T.test("RawHtml, RpcError, Handler, ZIndex, BrowserFunctions, BrowserRuntime", function()
  local r = RawHtml.new("<b>ok</b>")
  T.ok(RawHtml.is_raw(r))
  T.eq(tostring(r), "<b>ok</b>")
  T.eq(tostring(Html.raw("<i>x</i>")), "<i>x</i>")

  local re = RpcError.new("nope", 403, { k = 1 })
  T.ok(RpcError.is_error(re))
  T.eq(re.status, 403)
  T.err(function() RpcError.raise("boom", 418) end)

  local h = Handler.new("pe-0-1", 2)
  T.ok(Handler.is_handler(h))
  T.eq(h:attr_entry("click"), "pe-0-1:2:click")

  ZIndex.reset()
  T.eq(ZIndex.layer("modal"), 500)
  T.eq(ZIndex.layer("modal", 5), 505)
  local v1 = ZIndex.next("modal")
  local v2 = ZIndex.next("modal")
  T.eq(v1, 501)
  T.eq(v2, 502)
  T.eq(ZIndex.current("modal"), 502)
  T.eq(#ZIndex.stack("modal"), 2)
  T.ok(ZIndex.release("modal", v2))
  T.ok(not ZIndex.release("modal", 9999))
  T.ok(ZIndex.release("modal"))
  T.eq(ZIndex.current("modal"), 500)
  ZIndex.define("custom_overlay", 5500)
  T.eq(ZIndex.layer("custom_overlay"), 5500)
  T.ok(ZIndex.layers().custom_overlay == 5500)
  T.contains(ZIndex.css_vars(), "--z-custom_overlay:5500")
  T.err(function() ZIndex.configure({ ["123bad"] = 1 }) end)
  T.err(function() ZIndex.layer("unknown_layer_xyz") end)

  T.ok(BrowserFunctions.is_supported("trim"))
  T.ok(not BrowserFunctions.is_supported("nonexistent_fn_99"))
  local bundle = BrowserFunctions.bundle_for({ "trim", "len" })
  T.contains(bundle, "trim")

  T.ok(#BrowserRuntime.part("lyn") > 500)
  T.ok(#BrowserRuntime.part("nav") > 200)
  T.ok(#BrowserRuntime.part("hmr") > 200)
  T.ok(#BrowserRuntime.files() >= 3)
  local sc = BrowserRuntime.scripts_for({ component_js = "window.__lyn.register('A',{});", spa = true, hot = true })
  T.contains(sc, "/_lyn/lyn.js")
  T.contains(sc, "part=nav")
  T.contains(sc, "part=hmr")
  local sc_static = BrowserRuntime.scripts_for({ component_js = "", spa = false, hot = false })
  T.eq(sc_static, "")
end)

T.test("Html rendering, XSS URL filtering, CSS escape, select/textarea, attributes", function()
  T.eq(Html.safe_url("https://example.com/a"), "https://example.com/a")
  T.eq(Html.safe_url("/local"), "/local")
  T.eq(Html.safe_url("javascript:alert(1)"), "about:blank")
  T.eq(Html.safe_url("data:text/html,<script>"), "about:blank")
  T.eq(Html.css_escape("a;color:red"), "a\\;color:red")
  local el = Html.element("a", { href = "javascript:evil()", class = "btn", disabled = true, hidden = false, style = { color = "red", fontSize = "12px" } }, { "Click" })
  T.contains(tostring(el), 'href="about:blank"')
  T.contains(tostring(el), "disabled")
  T.ok(not tostring(el):find("hidden", 1, true))
  T.contains(tostring(el), "color:red")
  local sel = Html.element("select", { value = "b" }, {
    Html.element("option", { value = "a" }, { "A" }),
    Html.element("option", { value = "b" }, { "B" }),
  })
  T.contains(tostring(sel), 'value="b" selected')
  local ta = Html.element("textarea", { value = "hello<x>" }, {})
  T.contains(tostring(ta), "hello&lt;x&gt;</textarea>")
  local br = Html.element("br", {}, {})
  T.eq(tostring(br), "<br>")
  T.eq(Html.child({ "a", nil, false, RawHtml.new("<b>c</b>") }), "a<b>c</b>")
  T.eq(Html.join_handlers({ "a:1:0", "", "b:2:1" }), "a:1:0 b:2:1")
end)

T.test("Context policies, strict mode, server_only, Page signals", function()
  Context.reset_all()
  Context.define("secret", function() return "hidden" end, { server_only = true })
  Context.define("theme", function() return "light" end, {})
  Context.set("secret", "hidden")
  Context.set("theme", "dark")
  T.eq(Context.get("theme"), "dark")
  T.eq(Context.get("secret"), "hidden")
  local pub = Context.all_values()
  T.eq(pub.theme, "dark")
  T.eq(pub.secret, nil)
  Context.strict(true)
  T.err(function() Context.get("unregistered_key") end)
  Context.reset_all()

  Page.reset("/posts")
  Page.title("Posts")
  Page.head('<meta name="a" content="b">')
  Page.status(201)
  local snap = Page.snapshot()
  T.eq(snap.title, "Posts"); T.eq(snap.status, 201); T.contains(snap.head, "meta")
  local redir = T.err(function() Page.redirect("/login", 302) end)
  T.ok(Page.is_redirect_signal(redir))
  local nf = T.err(function() Page.not_found() end)
  T.ok(Page.is_not_found_signal(nf))
end)

T.test("Helpers pure utility functions", function()
  T.eq(Helpers.str_replace("foo", "bar", "foo baz foo"), "bar baz bar")
  T.eq(Helpers.number_format(1234567.89, 2), "1,234,567.89")
  T.eq(Helpers.number_format(-42, 0), "-42")
  T.eq(Helpers.sprintf("%s=%d", "x", 5), "x=5")
  T.eq(Helpers.len("abc"), 3)
  T.eq(Helpers.len({ a = 1, b = 2 }), 2)
  T.eq(Helpers.len(nil), 0)
  T.eq(Helpers.table_sum({ 1, 2, 3 }), 6)
  T.eq(Helpers.table_reverse({ 1, 2, 3 })[1], 3)
  T.eq(Helpers.table_slice({ 10, 20, 30, 40 }, 2, 3)[2], 30)
  T.ok(Helpers.table_contains({ "a", "b" }, "b"))
  T.eq(Helpers.table_find({ 1, 5, 9 }, function(x) return x > 4 end), 5)
  T.eq(Helpers.table_reduce({ 1, 2, 3 }, function(a, b) return a + b end, 0), 6)
  T.eq(#Helpers.table_values({ a = 1, b = 2 }), 2)
  T.eq(#Helpers.table_keys({ a = 1, b = 2 }), 2)
  T.eq(#Helpers.table_merge({ 1 }, { 2 }), 2)
  T.eq(Helpers.table_merge({ a = 1 }, { b = 2 }).b, 2)
end)

T.test("HTTP Request, UploadedFile, Multipart, Response, Pipeline, SecurityHeaders, Cors, Outbound SSRF", function()
  local boundary = "----LynBound123"
  local mp = table.concat({
    "--" .. boundary,
    'Content-Disposition: form-data; name="title"',
    "",
    "My Upload",
    "--" .. boundary,
    'Content-Disposition: form-data; name="doc"; filename="hello.txt"',
    "Content-Type: text/plain",
    "",
    "file-body-123",
    "--" .. boundary .. "--",
  }, "\r\n")
  local req = Request.new({
    method = "POST",
    uri = "/upload?page=2",
    headers = {
      ["Content-Type"] = "multipart/form-data; boundary=" .. boundary,
      ["Cookie"] = "a=1; b=two",
      ["Authorization"] = "Bearer tok123",
      ["Accept"] = "application/json",
      ["X-Forwarded-Proto"] = "https",
    },
    body = mp,
  })
  T.eq(req.query.page, "2")
  T.eq(req.form.title, "My Upload")
  T.eq(req:cookie("b"), "two")
  T.eq(req:bearer_token(), "tok123")
  T.ok(req:expects_json())
  T.ok(req.files.doc ~= nil and UploadedFile.is_upload(req.files.doc))
  T.eq(req.files.doc:bytes(), "file-body-123")
  T.eq(req.files.doc:extension(), "txt")
  local td = fs.mkdtemp("lyn-up")
  local saved = req.files.doc:move_to(fs.join(td, "saved.txt"))
  T.eq(fs.read_file(saved), "file-body-123")
  fs.rm_rf(td)

  -- Response helpers
  local r1 = Response.json({ ok = true }, 201):with_header("X-Test", "1"):with_cookie("c", "v", { http_only = true, secure = true, same_site = "Strict", max_age = 60 })
  T.ok(Response.is_response(r1))
  T.eq(r1.status, 201)
  T.contains(r1.cookies[1], "HttpOnly")
  T.eq(Response.text("hi", 200).status, 200)
  T.eq(Response.redirect("/x", 301).headers.Location, "/x")
  T.eq(Response.sse("data: 1\n\n").headers["Content-Type"], "text/event-stream; charset=utf-8")

  -- Pipeline, SecurityHeaders, Cors
  local cors = Cors.new({ origins = { "https://app.example" }, credentials = true })
  local preflight = Request.new({ method = "OPTIONS", uri = "/api", headers = { Origin = "https://app.example", ["Access-Control-Request-Method"] = "POST" } })
  local pres = Pipeline.run(preflight, { SecurityHeaders.new(), cors }, function() return Response.text("ok") end)
  T.eq(pres.status, 204)
  T.eq(pres.headers["Access-Control-Allow-Origin"], "https://app.example")
  T.ok(pres.headers["X-Content-Type-Options"] == "nosniff")

  -- Outbound SSRF protection
  T.ok(Outbound.is_private_ip("127.0.0.1"))
  T.ok(Outbound.is_private_ip("10.0.0.1"))
  T.ok(Outbound.is_private_ip("169.254.169.254"))
  T.ok(Outbound.is_private_ip("192.168.1.5"))
  T.ok(Outbound.is_private_ip("172.16.0.1"))
  T.ok(Outbound.is_private_ip("::1"))
  T.ok(not Outbound.is_private_ip("93.184.216.34"))
  T.err(function() Outbound.validate_url("http://169.254.169.254/latest/meta-data") end, "private")
  T.err(function() Outbound.validate_url("file:///etc/passwd") end, "scheme")
  T.ok(Outbound.validate_url("https://example.com/ok"))
  -- Mocked outbound sender
  Outbound.use_sender(function(m, u) return { status = 200, headers = {}, body = m .. " " .. u } end)
  local oget = Outbound.get("https://example.com/ping")
  T.eq(oget.status, 200)
  Outbound.use_sender(nil)
end)

T.test("RouteTable matching, ServerRegistry single + batch + CSRF/Origin, OpenResty adapter", function()
  local rt = RouteTable.new()
  rt:add_page({ path = "/", component = "Home" })
  rt:add_page({ path = "/users/{id}", component = "User" })
  rt:add_page({ path = "/files/{path*}", component = "Files" })
  rt:add_endpoint({ method = "POST", path = "/api/items/{id}", fn = "update_item" })

  local p1, pr1 = rt:match_page("/users/42")
  T.eq(p1.component, "User"); T.eq(pr1.id, "42")
  local p2, pr2 = rt:match_page("/files/a/b/c.txt")
  T.eq(p2.component, "Files"); T.eq(pr2.path, "a/b/c.txt")
  local ep, epr = rt:match_endpoint("POST", "/api/items/9")
  T.eq(ep.fn, "update_item"); T.eq(epr.id, "9")
  local ep_nil, _, allowed = rt:match_endpoint("GET", "/api/items/9")
  T.eq(ep_nil, nil); T.eq(allowed[1], "POST")

  -- ServerRegistry single + batch + security
  ServerRegistry.reset()
  ServerRegistry.register("math.add", function(a, b) return a + b end, {
    params = { { name = "a" }, { name = "b" } },
  })
  ServerRegistry.register("math.fail", function() RpcError.raise("bad input", 422, { field = "x" }) end, { params = {} })

  local base_hdrs = { ["Content-Type"] = "application/json", ["X-Lyn-Rpc"] = "1", Host = "localhost:8000", Origin = "http://localhost:8000", ["Sec-Fetch-Site"] = "same-origin" }
  -- Missing X-Lyn-Rpc -> 403
  T.eq(ServerRegistry.handle(Request.new({ method = "POST", uri = "/_lyn/rpc", headers = { ["Content-Type"] = "application/json" }, body = "{}" })).status, 403)
  -- Wrong method -> 405
  T.eq(ServerRegistry.handle(Request.new({ method = "GET", uri = "/_lyn/rpc" })).status, 405)
  -- Wrong content-type -> 415
  T.eq(ServerRegistry.handle(Request.new({ method = "POST", uri = "/_lyn/rpc", headers = { ["Content-Type"] = "text/plain" } })).status, 415)
  -- Cross-origin -> 403
  T.eq(ServerRegistry.handle(Request.new({ method = "POST", uri = "/_lyn/rpc", headers = { ["Content-Type"] = "application/json", ["X-Lyn-Rpc"] = "1", Host = "localhost:8000", Origin = "https://evil.test" }, body = "{}" })).status, 403)
  -- Single RPC call
  local r_ok = ServerRegistry.handle(Request.new({ method = "POST", uri = "/_lyn/rpc", headers = base_hdrs, body = json.encode({ fn = "math.add", args = { 3, 4 } }) }))
  T.eq(r_ok.status, 200)
  T.eq(json.decode(r_ok.body).result, 7)
  -- Batch RPC call
  local r_bat = ServerRegistry.handle(Request.new({ method = "POST", uri = "/_lyn/rpc", headers = base_hdrs, body = json.encode({ batch = { { fn = "math.add", args = { a = 10, b = 5 } }, { fn = "math.fail", args = {} } } }) }))
  T.eq(r_bat.status, 200)
  local dec_b = json.decode(r_bat.body)
  T.eq(dec_b.results[1].result, 15)
  T.eq(dec_b.results[2].ok, false)
  T.eq(dec_b.results[2].status, 422)

  -- OpenResty adapter with mocked ngx table
  local sent_status, sent_body, sent_headers = nil, "", {}
  local mock_ngx = {
    var = { request_uri = "/_lyn/rpc", remote_addr = "127.0.0.1", scheme = "http" },
    req = {
      get_method = function() return "POST" end,
      get_headers = function() return base_hdrs end,
      read_body = function() end,
      get_body_data = function() return json.encode({ fn = "math.add", args = { 2, 3 } }) end,
    },
    header = sent_headers,
    print = function(b) sent_body = sent_body .. b end,
    exit = function(code) sent_status = code end,
  }
  local fake_app = { handle = function(_, req) return ServerRegistry.handle(req) end }
  OpenResty.handle_ngx(fake_app, mock_ngx)
  T.eq(mock_ngx.status, 200)
  T.eq(json.decode(sent_body).result, 5)
end)
