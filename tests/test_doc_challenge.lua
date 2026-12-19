-- Regression tests for the documentation challenge of 2026-12-17 (feedback/doc-challenge-2026-12-17.md).
-- Each test is named after the finding it covers; feedback/doc-challenge-2026-12-17-fixes.md lists them all.
-- (DC-02..DC-06 and DC-13's numbers are fixtures in test_parity; DC-07, DC-09, DC-10 and DC-21 run in the browser
-- runtime in tests/test_browser_js_runtime.mjs.)
local T = require("harness")
local Lyn = require("lyn")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local Request = require("lyn.http.request")
local RouteTable = require("lyn.routing.route_table")
local Profiler = require("lyn.dev.profiler")
local FileCompiler = require("lyn.compiler.file_compiler")
local LuaToJs = require("lyn.compiler.lua_to_js")
local CompileError = require("lyn.compiler.compile_error")
local Validator = require("lyn.validation.validator")

local FILES = {
  ["lyn.json"] = [[{ "name": "doc-challenge", "sourceDir": "ui", "publicDir": "public", "cacheDir": ".lyn-cache", "navigation": "spa" }]],
  ["public/ok.txt"] = "ok\n",
  ["ui/api/ep.lynl"] = [[
-- @route('POST', '/api/echo')
-- @param req Request
function api_echo(req)
  return { got = req:json() }
end

-- @route('GET', '/api/nan')
function api_nan()
  return { nan = 0 / 0, inf = 1 / 0, big = 2 ^ 53, third = 1 / 3 }
end

-- @route('GET', '/api/boom')
function api_boom()
  error("secret-internal-detail")
end

-- @route('GET', '/api/opt')
-- @param n ?int
function api_opt(n)
  return { n = n == nil and "nil" or n }
end

-- @route('GET', '/api/int/{id}')
-- @param id int
function api_int(id)
  return { id = id }
end

-- @route('GET', '/api/query')
-- @param req Request
function api_query(req)
  return { query = req.query, form = req.form }
end

-- @route('POST', '/api/form')
-- @param req Request
function api_form(req)
  return { form = req.form }
end

-- @route('GET', '/storage/{path*}')
-- @param path string
function api_storage(path)
  return { path = path }
end
]],
  ["ui/actions.lynl"] = [[
function save_note(text)
  local v = validate({ text = text }, { text = "required|string|min:2|max:120" })
  return v.text
end

function deep_result(n)
  local t = {}
  for _ = 1, n do t = { t } end
  return t
end

-- @rate_limit(2, 60)
function limited()
  return "ok"
end

function echo(v)
  return v
end
]],
  ["ui/pages/index.lynl"] = [[
-- @route('/')
function Home()
  return <main>home</main>
end
]],
  ["ui/pages/actions.lynl"] = [[
-- @route('/actions')
function ActionsPage()
  local out = ""
  return (
    <main>
      <button onClick={function() out = limited() end}>a</button>
      <button onClick={function() out = echo(save_note("x")) end}>b</button>
      <button onClick={function() out = deep_result(3) end}>c</button>
      <p>{out}</p>
    </main>
  )
end
]],
  ["ui/pages/one.lynl"] = [[
function OneLine(title) return <div class="oneline">{title}</div> end

-- @route('/one')
function OnePage()
  return <main><OneLine title="one" /></main>
end
]],
  ["ui/components/FileUploadCard.lynl"] = [[
function FileUploadCard(taskId)
  local data, status, err, loading, upload, progress = call("/api/tasks/" .. tostring(taskId) .. "/attachments", {
    method = "POST",
    lazy = true,
  })
  local function label(s)
    return "[" .. s .. "]"
  end
  return (
    <div>
      <input type="file" onChange={function(e) upload(e.target.files[1]) end} />
      <p>{label(status)} {progress}%</p>
    </div>
  )
end
]],
  ["ui/pages/upload.lynl"] = [[
-- @route('/upload')
function UploadPage()
  return <main><FileUploadCard taskId={7} /></main>
end
]],
  ["ui/pages/typed.lynl"] = [[
-- @route('/typed/{id}')
-- @param id int
-- @param page int = 1
function TypedPage(id, page)
  return <main>id={id} page={page}</main>
end
]],
  ["ui/pages/deep.lynl"] = [[
-- @route('/deep')
function DeepPage()
  return <main><Nest n={0} /></main>
end

function Nest(n)
  if n > 1000000 then return <b>end</b> end
  return <div><Nest n={n + 1} /></div>
end
]],
  ["ui/pages/broken.lynl"] = [[
-- @route('/broken')
function BrokenPage()
  local value = nil
  return <main>{value.missing}</main>
end
]],
}

local function make_app(extra)
  Lyn.reset_all()
  local dir = fs.mkdtemp("lyn-dc")
  for rel, content in pairs(FILES) do
    fs.mkdir_p(fs.dirname(fs.join(dir, rel)))
    fs.write_file(fs.join(dir, rel), content)
  end
  for rel, content in pairs(extra or {}) do
    fs.mkdir_p(fs.dirname(fs.join(dir, rel)))
    fs.write_file(fs.join(dir, rel), content)
  end
  local app = Lyn.App.new(Lyn.Project.from_config(fs.join(dir, "lyn.json")))
  return app, dir
end

local function req(app, method, uri, headers, body)
  headers = headers or {}
  if headers.Host == nil then headers.Host = "localhost:8000" end
  return app:handle(Request.new({
    method = method, uri = uri, headers = headers, body = body or "", ip = "127.0.0.1", raw_peer = "127.0.0.1",
  }))
end

local function quiet(fn, ...)
  local real = io.stderr
  local logged = {}
  io.stderr = { write = function(_, s) logged[#logged + 1] = s end }
  local res = { pcall(fn, ...) }
  io.stderr = real
  if not res[1] then error(res[2], 0) end
  return res[2], table.concat(logged)
end

local function rpc_raw(app, body)
  return req(app, "POST", "/_lyn/rpc", {
    ["Content-Type"] = "application/json", ["X-Lyn-Rpc"] = "1", Origin = "http://localhost:8000",
  }, body)
end

local function rpc(app, fn, args)
  app.project:refresh()
  local sym = Lyn.ServerRegistry.get_symbol(fn)
  if sym then Lyn.ServerRegistry.expose_rpc(sym.fqn) end
  return rpc_raw(app, json.encode({ fn = fn, args = args or json.array({}) }))
end

local function nested(n)
  return string.rep("[", n) .. "1" .. string.rep("]", n)
end

-- ---------------------------------------------------------------------------------------------------------------

T.test("DC-01 deep JSON gets a 400 on every path, and the dev server keeps serving everyone", function()
  local app = make_app()
  app:hot()
  -- an RPC and an endpoint whose JSON is too deep: a JSON 400 naming the limit
  local r1 = quiet(rpc_raw, app, '{"fn":"ui.actions.echo","args":[' .. nested(200) .. ']}')
  T.eq(r1.status, 400)
  T.contains(json.decode(r1.body).error, "nested deeper than 128 levels")
  local r2 = quiet(req, app, "POST", "/api/echo", { ["Content-Type"] = "application/json" }, nested(200))
  T.eq(r2.status, 400)
  T.contains(r2.body, '"ok":false')
  T.contains(r2.body, "Invalid JSON payload")
  -- a deep body the parser accepts, recorded by the profiler: later requests still work
  local r3 = quiet(rpc, app, "ui.actions.echo", { json.decode(nested(120)) })
  T.eq(r3.status, 200)
  T.eq(quiet(req, app, "GET", "/").status, 200)
  -- a result JSON can't hold: a JSON 500 for that call only
  local r4 = quiet(rpc, app, "ui.actions.deep_result", { 300 })
  T.eq(r4.status, 500)
  T.contains(r4.headers["Content-Type"], "application/json")
  T.eq(json.decode(r4.body).ok, false)
  T.eq(quiet(req, app, "GET", "/").status, 200)
  T.eq(quiet(rpc, app, "ui.actions.echo", { "x" }).status, 200)
end)

T.test("DC-01 the profiler keeps working after an entry it can't write", function()
  local dir = fs.mkdtemp("lyn-dc-prof")
  local p = Profiler.new(dir)
  local deep = {}
  for _ = 1, 400 do deep = { deep } end
  local r = Request.new({ method = "POST", uri = "/x", headers = { ["content-type"] = "application/json" }, body = "{}" })
  r._json_parsed, r._json_val = true, deep
  p:record(r, Lyn.Response.json({ ok = true }), { kind = "rpc", pattern = "/x", handler = "x" }, {}, 1)
  p:record(Request.new({ method = "GET", uri = "/" }), Lyn.Response.html("ok"), { kind = "page", pattern = "/", handler = "Home" }, {}, 1)
  p:flush(true)
  p:save()
  local saved = json.decode(fs.read_file(fs.join(dir, "profiler.json")))
  T.ok(saved and #saved.entries >= 1, "profiler file not written")
  fs.rm_rf(dir)
end)

T.test("DC-08 call() spanning lines in a component (the docs' example) renders on the server", function()
  local app = make_app()
  local res = quiet(req, app, "GET", "/upload")
  T.eq(res.status, 200, res.body)
  T.contains(res.body, "[idle]")
  T.contains(res.body, '"progress":0')
end)

T.test("DC-08 local functions inside a component can be called while rendering", function()
  local app = make_app()
  local res = quiet(req, app, "GET", "/upload")
  T.contains(res.body, "[idle]")
end)

T.test("DC-11 a component written on one line renders", function()
  local app = make_app()
  local res = quiet(req, app, "GET", "/one")
  T.eq(res.status, 200)
  T.contains(res.body, '<div class="oneline">one</div>')
  -- one with a handler on that line can't be split into an island: a compile error with its line
  local ok, err = pcall(FileCompiler.compile, 'function Btn() return <button onClick={function() end}>x</button> end\n',
    { path = "ui/pages/btn.lynl" })
  T.ok(not ok)
  T.ok(CompileError.is_error(err), tostring(err))
  T.eq(err.source_line, 1)
  T.contains(err.message, "put the body on lines of its own")
end)

T.test("DC-12 goto/labels, repeat and multiple assignment compile in handlers; errors name the right line", function()
  local env = { path = "ui/pages/editor.lynl", in_handler = true }
  local js = LuaToJs.transpile_expr([[function()
  local out = {}
  for i = 1, 5 do
    if i == 2 then goto continue end
    out[#out + 1] = i
    ::continue::
  end
  local n = 0
  repeat n = n + 1 until n >= 3
  local a, b = 1, 2
  a, b = b, a
end]], env, 40)
  T.contains(js, "break __c1")
  T.contains(js, "for(;;)")
  local ok, err = pcall(LuaToJs.transpile_expr, "function()\n  local x = 1\n  goto done\nend", env, 40)
  T.ok(not ok)
  T.eq(err.source_line, 42)
  local ok2, err2 = pcall(LuaToJs.transpile_expr, "function()\n\n  local d = os.date()\nend", env, 10)
  T.ok(not ok2)
  T.eq(err2.source_line, 12)
  T.contains(err2.message, "os.date")
end)

T.test("DC-13 NaN and infinities are null; JSON clients get JSON errors also without hot reload", function()
  local app = make_app()
  local res = quiet(req, app, "GET", "/api/nan")
  T.eq(res.status, 200)
  local body = json.decode(res.body)
  T.ok(json.is_null(body.nan) or body.nan == nil)
  T.contains(res.body, '"nan":null')
  T.contains(res.body, '"inf":null')
  T.contains(res.body, '"big":9007199254740992')
  T.contains(res.body, '"third":0.3333333333333333')
  local boom = quiet(req, app, "GET", "/api/boom", { Accept = "application/json" })
  T.eq(boom.status, 500)
  T.contains(boom.headers["Content-Type"], "application/json")
  T.ok(not boom.body:find("secret-internal-detail", 1, true))
end)

T.test("DC-14 validate() min/max count characters, not bytes", function()
  T.ok(pcall(Validator.validate, { t = string.rep("é", 70) }, { t = "max:120" }), "70 characters refused by max:120")
  T.ok(not pcall(Validator.validate, { t = string.rep("é", 121) }, { t = "max:120" }))
  T.ok(not pcall(Validator.validate, { t = "é" }, { t = "min:2" }))
  T.eq(require("lyn.runtime.helpers").utf8_len("héllo wörld"), 11)
end)

T.test("DC-15 an RPC's failed validate() has the documented top-level errors", function()
  local app = make_app()
  local res = quiet(rpc, app, "ui.actions.save_note", { "x" })
  T.eq(res.status, 422)
  local body = json.decode(res.body)
  T.eq(body.ok, false)
  T.ok(type(body.errors) == "table" and type(body.errors.text) == "table", res.body)
  T.ok(type(body.data.errors) == "table") -- still there for clients that read it
end)

T.test("DC-16 {name*} catches the rest of the path (signed storage downloads)", function()
  local app = make_app()
  local res = quiet(req, app, "GET", "/storage/attachments/task_7/23ff.csv?expires=1&sig=x")
  T.eq(res.status, 200)
  T.eq(json.decode(res.body).path, "attachments/task_7/23ff.csv")
  local rt = RouteTable.new()
  rt:add_endpoint({ method = "GET", path = "/storage/{path*}", fn = "x" })
  rt:finalize()
  local ep, params = rt:match_endpoint("GET", "/storage/a/b/c.txt")
  T.ok(ep)
  T.eq(params.path, "a/b/c.txt")
end)

T.test("DC-17 [] keys collect lists in query strings and urlencoded bodies; empty query is an object", function()
  local q = str.parse_query("a=1&a=2&a=3&tag[]=x&tag[]=y&e=")
  T.eq(q.a, "3")
  T.eq(type(q.tag), "table")
  T.eq(#q.tag, 2)
  T.eq(q.tag[2], "y")
  T.eq(q.e, "")
  local app = make_app()
  local res = quiet(req, app, "GET", "/api/query")
  T.contains(res.body, '"query":{}')
  local res2 = quiet(req, app, "POST", "/api/form", { ["Content-Type"] = "application/x-www-form-urlencoded" }, "tags[]=a&tags[]=b&x=1&x=2")
  T.contains(res2.body, '"tags":["a","b"]')
  T.contains(res2.body, '"x":"2"')
end)

T.test("DC-20 a rate-limited RPC sends Retry-After", function()
  local app = make_app()
  quiet(rpc, app, "ui.actions.limited")
  quiet(rpc, app, "ui.actions.limited")
  local res = quiet(rpc, app, "ui.actions.limited")
  T.eq(res.status, 429)
  local retry = tonumber(res.headers["Retry-After"])
  T.ok(retry and retry >= 1 and retry <= 60, "Retry-After: " .. tostring(res.headers["Retry-After"]))
end)

T.test("DC-22 the dev server answers Expect: 100-continue at once", function()
  local root = T.root
  local dir = select(2, make_app())
  local port_file = fs.join(dir, "port.txt")
  local script = fs.join(dir, "serve.lua")
  fs.write_file(script, [[
package.path = ]] .. string.format("%q", root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;") .. [[ .. package.path
local Lyn = require("lyn")
local DevServer = require("lyn.http.dev_server")
local app = Lyn.App.new(Lyn.Project.from_config(]] .. string.format("%q", fs.join(dir, "lyn.json")) .. [[))
local srv = DevServer.new(app, { host = "127.0.0.1", port = 0, quiet = true })
srv:bind()
local f = io.open(]] .. string.format("%q", port_file) .. [[, "w") f:write(tostring(srv.bound_port)) f:close()
local t0 = os.time()
while os.time() - t0 < 20 do srv:step(50) end
]])
  -- the interpreter running this test (CI builds one that isn't on PATH as "luajit")
  local ChildProcess = require("lyn.util.child_process")
  local interp = ChildProcess.which(arg and arg[-1] or "luajit") or ChildProcess.which("luajit")
  T.ok(interp, "LuaJIT interpreter not found")
  local proc = io.popen(ChildProcess.quote(interp) .. " " .. ChildProcess.quote(script) .. " >/dev/null 2>&1 & echo $!")
  local pid = proc:read("*l"); proc:close()
  local port
  for _ = 1, 250 do
    port = tonumber(fs.read_file(port_file) or "")
    if port then break end
    fs.sleep_ms(20)
  end
  T.ok(port, "dev server did not start")
  local body = fs.join(dir, "body.bin")
  fs.write_file(body, string.rep("x", 1500000))
  -- curl waits --expect100-timeout seconds for the 100 before sending the body anyway
  local c = io.popen("curl -s -o /dev/null -w '%{http_code} %{time_total}' --expect100-timeout 6 -H 'Expect: 100-continue' "
    .. "-H 'Content-Type: application/octet-stream' --data-binary @" .. body .. " http://127.0.0.1:" .. port .. "/api/echo")
  local out = c:read("*a"); c:close()
  os.execute("kill " .. pid .. " 2>/dev/null")
  local secs = tonumber(out:match(" ([%d.]+)$") or "99")
  T.ok(secs < 5, "the body waited for the expect timeout: " .. out)
  fs.rm_rf(dir)
end)

T.test("DC-23 the profiler writes its file at most once a second, and the rest when flushed", function()
  local dir = fs.mkdtemp("lyn-dc-prof2")
  local interval = Profiler.SAVE_INTERVAL_MS
  Profiler.SAVE_INTERVAL_MS = 60000 -- the 20 requests below always fall within one interval, however slow the machine
  local p = Profiler.new(dir)
  local saves = 0
  local real = p.save
  p.save = function(self) saves = saves + 1; return real(self) end
  for i = 1, 20 do
    p:record(Request.new({ method = "GET", uri = "/" .. i }), Lyn.Response.html("ok"), { kind = "page", pattern = "/", handler = "H" }, {}, 1)
  end
  T.eq(saves, 1)
  T.eq(#p:entries(), 20)
  p:flush() -- the dev server's loop: not yet, the last save is less than a second old
  T.eq(saves, 1)
  p:flush(true)
  T.eq(saves, 2)
  T.eq(#json.decode(fs.read_file(fs.join(dir, "profiler.json"))).entries, 20)
  Profiler.SAVE_INTERVAL_MS = interval
  fs.rm_rf(dir)
end)

T.test("DC-23 an unchanged project isn't reread on every request", function()
  local app, dir = make_app()
  app.project:refresh()
  local reads = 0
  local real = fs.read_file
  fs.read_file = function(p) if p:find("%.lynl$") then reads = reads + 1 end return real(p) end
  local ok, err = pcall(function()
    -- files written more than 2 s before they were read are trusted while their mtime and size stay the same
    for abs, scan in pairs(app.project._scan) do scan.read_at = scan.read_at + 5; local _ = abs end
    app.project:refresh()
    T.eq(reads, 0)
    fs.write_file(fs.join(dir, "ui/pages/index.lynl"), FILES["ui/pages/index.lynl"]:gsub("home", "home2!"))
    app.project:refresh()
    T.ok(reads >= 1)
  end)
  fs.read_file = real
  if not ok then error(err, 0) end
  T.contains(quiet(req, app, "GET", "/").body, "home2!")
end)

T.test("DC-24 check reports a Lua syntax error at the .lynl line, without a traceback", function()
  local app = make_app({ ["ui/pages/bad.lynl"] = "-- @route('/bad')\nfunction Bad()\n  local x = 1 +\n  return <main>{x}</main>\nend\n" })
  local problems = app.project:check()
  T.eq(#problems, 1)
  T.eq(problems[1].source_path, "ui/pages/bad.lynl")
  T.eq(problems[1].source_line, 4)
  T.contains(problems[1].message, "unexpected symbol")
end)

T.test("DC-25 typed page params: a bad path value is a 404, a bad query value falls back to the default", function()
  local app = make_app()
  T.contains(quiet(req, app, "GET", "/typed/5?page=abc").body, "id=5 page=1")
  T.contains(quiet(req, app, "GET", "/typed/5?page=3").body, "id=5 page=3")
  T.contains(quiet(req, app, "GET", "/typed/5?page=1e400").body, "page=1")
  T.eq(quiet(req, app, "GET", "/typed/abc").status, 404)
  T.eq(quiet(req, app, "GET", "/typed/1.5").status, 404)
  -- endpoints: an empty value of an optional typed param is nil; a non-integer is a 422
  T.contains(quiet(req, app, "GET", "/api/opt?n=").body, '"n":"nil"')
  T.contains(quiet(req, app, "GET", "/api/opt?n=4").body, '"n":4')
  T.eq(quiet(req, app, "GET", "/api/opt?n=x").status, 422)
  T.eq(quiet(req, app, "GET", "/api/int/1.5").status, 422)
end)

T.test("DC-26 a table with both 1 and \"1\" keys encodes one key, the number's value", function()
  local out = json.encode({ [1] = "one", ["1"] = "string-one", [3] = "three" })
  T.eq(select(2, out:gsub('"1":', "")), 1, out)
  T.contains(out, '"1":"one"')
  T.contains(out, '"3":"three"')
end)

T.test("DC-27 invalid UTF-8 and control characters never reach JSON or HTML", function()
  T.eq(json.encode("a\255\254b"), '"a\239\191\189\239\191\189b"')
  local html = require("lyn.runtime.html").escape("a\0b\1c\27d\127e\r\nf")
  T.ok(not html:find("[%z\1\27\127]"), html)
  T.contains(html, "\r\nf")
  local app = make_app()
  local res = quiet(rpc_raw, app, '{"fn":"ui.actions.echo","args":["a\255b"]}')
  T.eq(res.status, 400)
end)

T.test("DC-29 the dev error page shows the .lynl source line", function()
  local app = make_app()
  app:hot()
  local res = quiet(req, app, "GET", "/broken", { Accept = "text/html" })
  T.eq(res.status, 500)
  T.ok(not res.body:find("Source file unavailable", 1, true), "no source shown")
  T.contains(res.body, "value.missing")
  T.contains(res.body, "ui/pages/broken.lynl")
end)

T.test("Decision 7: recursion too deep fails that request only", function()
  local app = make_app()
  local res = quiet(req, app, "GET", "/deep")
  T.eq(res.status, 500)
  T.eq(quiet(req, app, "GET", "/").status, 200)
  T.eq(quiet(req, app, "GET", "/deep").status, 500)
  T.eq(quiet(req, app, "GET", "/one").status, 200)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- The examples the fixes added to the docs compile, and those with a page or endpoint answer as the docs say.

local function doc_block(file, needle)
  local text = fs.read_file(fs.join(T.root, "docs", file))
  for block in text:gmatch("```lua\n(.-)```") do
    if block:find(needle, 1, true) then return block end
  end
  error("no ```lua block with '" .. needle .. "' in docs/" .. file)
end

T.test("DC docs: the new examples compile and render as documented", function()
  local strings = doc_block("browser-stdlib.md", 'local s = "héllo"')
  local add_all = doc_block("browser-stdlib.md", "local function addAll()")
  local app = make_app({
    -- (one app holds them all here, and a name can only be used once in an app)
    ["ui/pages/notes.lynl"] = (doc_block("getting-started.md", "function NotesPage()"):gsub("save_note", "save_note_1")),
    ["ui/pages/noteform.lynl"] = doc_block("browser-stdlib.md", "function NoteForm()"):gsub("save_note", "save_note_2")
      .. "\n-- @route('/noteform')\nfunction NoteFormPage()\n  return <main><NoteForm /></main>\nend\n",
    ["ui/pages/rename.lynl"] = doc_block("components.md", "function RenameForm()")
      .. "\n-- @route('/rename')\nfunction RenamePage()\n  return <main><RenameForm /></main>\nend\n",
    ["ui/pages/namecheck.lynl"] = doc_block("components.md", "function NameCheck()")
      .. "\n-- @route('/namecheck')\nfunction NameCheckPage()\n  return <main><NameCheck /></main>\nend\n",
    ["ui/pages/signup.lynl"] = doc_block("components.md", "function SignupForm()")
      .. "\nfunction sign_up(email)\n  validate({ email = email }, { email = \"required|email\" })\n  return true\nend\n"
      .. "\n-- @route('/signup')\nfunction SignupPage()\n  return <main><SignupForm /></main>\nend\n",
    ["ui/pages/orders.lynl"] = doc_block("pages.md", "function OrdersPage("),
    ["ui/api/search.lynl"] = doc_block("endpoints.md", "function api_search(req)"),
    ["ui/api/files.lynl"] = doc_block("endpoints.md", "function api_file(path)"),
    ["ui/pages/strings.lynl"] = "-- @route('/strings')\nfunction StringsPage()\n" .. strings
      .. "  return <main>{n} {chars} {first} {i}-{j} {word}</main>\nend\n",
    ["ui/pages/addall.lynl"] = "-- @route('/addall')\nfunction AddAllPage()\n  local drafts = { \" a \", \"\" }\n"
      .. "  local items = {}\n  local first, last = 1, 2\n" .. add_all
      .. "  return <button onClick={addAll}>{#items} {first}</button>\nend\n",
  })
  local problems = app.project:check()
  T.eq(#problems, 0, "doc examples don't compile: " .. tostring(problems[1]) .. tostring(problems[2]))
  for _, path in ipairs({ "/notes", "/noteform", "/rename", "/namecheck", "/addall", "/signup" }) do
    T.eq(quiet(req, app, "GET", path).status, 200, path)
  end
  -- call()'s 7th and 8th slots start as nil and 0
  T.contains(quiet(req, app, "GET", "/signup").body, '"code":0')
  T.contains(quiet(req, app, "GET", "/strings").body, "6 5 h 4-5 42")
  local orders = quiet(req, app, "GET", "/orders/42?page=3&archived=1").body
  T.contains(orders, "42")
  T.contains(orders, "archived")
  T.contains(quiet(req, app, "GET", "/orders/42?archived=maybe").body, "current")
  T.eq(quiet(req, app, "GET", "/orders/x").status, 404)
  local search = quiet(req, app, "GET", "/api/search?tag[]=lua&tag[]=web&page=2").body
  T.contains(search, '"tags":["lua","web"]')
  T.contains(search, '"page":"2"')
  T.contains(quiet(req, app, "GET", "/files/reports/2026/q4.csv").body, '"path":"reports/2026/q4.csv"')
  -- the uploads guide's signed download route compiles with its catch-all
  local dl = doc_block("uploads-and-storage.md", "function download_signed_file(")
  T.ok(dl:find("{path*}", 1, true))
  T.ok(pcall(FileCompiler.compile, dl, { path = "ui/api/download.lynl" }))
end)

T.test("DC-13 dev mode answers endpoint and RPC errors with JSON whatever the Accept header", function()
  local app = make_app()
  app:hot()
  local res = quiet(req, app, "GET", "/api/boom")
  T.eq(res.status, 500)
  T.contains(res.headers["Content-Type"], "application/json")
  T.eq(json.decode(res.body).ok, false)
end)
