-- Regression tests for the second hardening round (H-36..H-53). Each test is named after the item it covers; see
-- feedback/hardening-round2.md. They fail on v0.2.0.
local T = require("harness")
local Lyn = require("lyn")
local ffi = require("ffi")
local bit = require("bit")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local Env = require("lyn.config.env")
local Request = require("lyn.http.request")
local Response = require("lyn.http.response")
local Html = require("lyn.runtime.html")
local Session = require("lyn.auth.session")
local Signing = require("lyn.auth.signing")
local Outbound = require("lyn.http.outbound")
local UploadedFile = require("lyn.http.uploaded_file")
local AppTester = require("lyn.testing.app_tester")
local Db, Auth, Permissions, Queue = Lyn.Db, Lyn.Auth, Lyn.Permissions, Lyn.Queue

-- ---------------------------------------------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------------------------------------------

local function with_env(vars, fn)
  local saved = {}
  for k, v in pairs(vars) do
    saved[k] = Env.raw(k) or false
    if v == false then Env.unset(k) else Env.set(k, v) end
  end
  Signing.reset()
  local ok, err = pcall(fn)
  for k, v in pairs(saved) do
    if v == false then Env.unset(k) else Env.set(k, v) end
  end
  Signing.reset()
  if not ok then error(err, 0) end
end

local PROD = { APP_ENV = "production", APP_KEY = ("k"):rep(40) }

local FILES = {
  ["lyn.json"] = [[{ "name": "round2", "sources": ["ui"], "public": "public", "cache": ".lyn-cache" }]],
  ["public/site.css"] = "a{}\n",
  ["public/big.bin"] = ("x"):rep(4 * 1048576),
  ["ui/pages/index.lynl"] = [[
-- @route('/')
function HomePage()
  return (<div>home</div>)
end
]],
  ["ui/api/ep.lynl"] = [[
local Auth = require("lyn.auth.auth")
local Db = require("lyn.db.db")
local Session = require("lyn.auth.session")

-- @rate_limit(2, 60)
-- @route('GET', '/api/limited')
function api_limited()
  return { ok = true }
end

-- @route('GET', '/api/login')
function api_login()
  Auth.login(1)
  return { id = Auth.id() }
end

-- @route('GET', '/api/me')
function api_me()
  return { id = Auth.id() or "guest" }
end

-- @route('GET', '/api/visit')
function api_visit()
  Session.put("seen", true)
  return { ok = true }
end

-- @route('GET', '/api/begin')
function api_begin()
  Db.execute("BEGIN")
  error("stopped half way")
end

-- @route('GET', '/api/write')
function api_write()
  Db.execute("INSERT INTO notes (body) VALUES ('kept')")
  return { ok = true }
end
]],
}

local function make_app(files)
  Lyn.reset_all()
  local dir = fs.mkdtemp("lyn-round2")
  for rel, content in pairs(FILES) do
    if not (files and files[rel]) then fs.write_file(fs.join(dir, rel), content) end
  end
  for rel, content in pairs(files or {}) do fs.write_file(fs.join(dir, rel), content) end
  return Lyn.App.new(Lyn.Project.from_config(fs.join(dir, "lyn.json"))), dir
end

local function users_table()
  Db.connect("sqlite::memory:")
  Db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, password_hash TEXT, role TEXT, api_token TEXT)")
end

local function add_user(id, role, password)
  Db.execute("INSERT INTO users (id, name, email, password_hash, role, api_token) VALUES (?, ?, ?, ?, ?, ?)",
    { id, "User" .. id, "u" .. id .. "@t.io", Auth.hash(password or "pw"), role, "tok" .. id })
end

-- Runs fn in a separate LuaJIT process (so a crash is a result, not the end of the suite). Returns exit code, output.
local function run_lua(code)
  local dir = fs.mkdtemp("lyn-round2-proc")
  local file = fs.join(dir, "main.lua")
  fs.write_file(file, "package.path = " .. string.format("%q", T.root .. "/lua/?.lua;" .. T.root .. "/lua/?/init.lua;")
    .. " .. package.path\n" .. code)
  local res = require("lyn.util.child_process").run({ arg and arg[-1] or "luajit", file }, { timeout = 20 })
  fs.rm_rf(dir)
  return res.code, res.output
end

-- seconds of CPU time fn takes
local function cost(fn)
  collectgarbage("collect")
  local t0 = os.clock()
  fn()
  return os.clock() - t0
end

local function ids(rows)
  local out = {}
  for _, r in ipairs(rows) do out[#out + 1] = tostring(r.id) end
  return table.concat(out, ",")
end

-- ---------------------------------------------------------------------------------------------------------------
-- Live server (in this process, driven with srv:step())
-- ---------------------------------------------------------------------------------------------------------------

pcall(ffi.cdef, [[
  int connect(int sockfd, const void *addr, uint32_t addrlen);
  int socket(int domain, int type, int protocol);
  long send(int sockfd, const void *buf, size_t len, int flags);
  long recv(int sockfd, void *buf, size_t len, int flags);
  int close(int fd);
]])

local DevServer = require("lyn.http.dev_server")

local function serve(app)
  local srv = DevServer.new(app, { host = "127.0.0.1", port = 0, quiet = true })
  return srv, srv:bind()
end

local function dial(port)
  local fd = ffi.C.socket(2, 1, 0)
  local addr
  if jit.os == "OSX" then
    addr = ffi.new("struct lyn_sockaddr_in_osx")
    addr.sin_len = ffi.sizeof(addr)
  else
    addr = ffi.new("struct lyn_sockaddr_in_linux")
  end
  addr.sin_family = 2
  addr.sin_port = bit.rshift(bit.bswap(port), 16)
  addr.sin_addr.s_addr = ffi.C.inet_addr("127.0.0.1")
  T.eq(ffi.C.connect(fd, addr, ffi.sizeof(addr)), 0, "connect")
  return fd
end

local function send(fd, data) ffi.C.send(fd, data, #data, 0) end

local function readable(fd, ms)
  local p = ffi.new("struct lyn_pollfd[1]")
  p[0].fd, p[0].events = fd, 1
  return ffi.C.poll(p, 1, ms or 0) > 0
end

-- The first bytes the server answers with (nil when there is no answer in time)
local function answer(srv, fd)
  for _ = 1, 40 do
    srv:step(5)
    if readable(fd) then
      local buf = ffi.new("uint8_t[8192]")
      local n = tonumber(ffi.C.recv(fd, buf, 8192, 0))
      return n > 0 and ffi.string(buf, n) or ""
    end
  end
  return nil
end

local function exchange(srv, port, data)
  local fd = dial(port)
  send(fd, data)
  local res = answer(srv, fd)
  ffi.C.close(fd)
  return tostring(res):match("^HTTP/1%.1 (%d+)") or tostring(res)
end

-- The test that needs a process of its own loads this file for these helpers only.
if ROUND2_HELPERS then return { serve = serve, dial = dial, send = send, exchange = exchange, make_app = make_app } end

-- ---------------------------------------------------------------------------------------------------------------
-- H-36 algorithmic cost
-- ---------------------------------------------------------------------------------------------------------------

T.test("H-36 text helpers, cookies, mail text and CSV stay linear on hostile input", function()
  local gap = "a" .. (" "):rep(60000) .. "b"
  T.ok(cost(function() str.trim(gap) end) < 0.5, "str.trim is quadratic in spaces")
  T.ok(cost(function() Request.parse_cookies("a=" .. gap) end) < 0.5, "parse_cookies is quadratic in spaces")
  T.ok(cost(function() Lyn.Message.new():html("<p>" .. gap .. "</p>") end) < 0.5, "HTML to text is quadratic in spaces")
  local csv = ("h,"):rep(8000) .. "\n" .. ("1\n"):rep(8000)
  T.ok(cost(function() pcall(str.csv_parse, csv) end) < 0.5, "csv_parse costs rows x columns")
  T.err(function() str.csv_parse(("h,"):rep(1001) .. "\n") end, "too many columns")
  T.err(function() str.csv_parse(("a\n"):rep(12), { max_rows = 10 }) end, "too many rows")
  T.eq(#(str.csv_parse("a,b\n1,2\n3,4\n")), 2)
end)

T.test("H-36 a component registry or annotation can't hang the compiler", function()
  local FileCompiler = require("lyn.compiler.file_compiler")
  local page = "function P()\n  return (<b>x</b>)\nend\n"
  T.err(function() FileCompiler.compile('-- @auth({ ability = ("x"):rep(10) })\n' .. page, "a.lynl") end, "plain values")
  T.err(function() FileCompiler.compile("-- @auth((function() return 1 end)())\n" .. page, "a.lynl") end, "plain values")
  T.ok(FileCompiler.compile('-- @auth({ ability = "a (b) -- c", redirect = \'/x\' })\n' .. page, "a.lynl"))
end)

-- Seeded, so a failure repeats. Any parser that raises a plain Lua error (they carry a file path) or takes long fails.
T.test("H-36 mutated input never makes a parser raise an internal error", function()
  local Redis = require("lyn.live.redis_transport")
  local corpora = {
    { '{"a":[1,2.5e3,"\\u00e9",null,true],"b":{"c":"x"}}', function(v) json.decode(v) end },
    { '--B\r\nContent-Disposition: form-data; name="a"\r\n\r\nx\r\n--B\r\nContent-Disposition: form-data; name="a[]"; filename="f"\r\n\r\ny\r\n--B--',
      function(v)
        local r = Request.new({ method = "POST", uri = "/", body = v, headers = { ["content-type"] = "multipart/form-data; boundary=B" } })
        T.ok(not tostring(r.body_error):find(".lua", 1, true), r.body_error)
      end },
    { "GET /a?b=c HTTP/1.1\r\nHost: localhost:80\r\nContent-Length: 5\r\nCookie: a=b; c=d\r\n\r\nhello", DevServer.parse_http_request },
    { "*2\r\n$3\r\nfoo\r\n*1\r\n:42\r\n", function(v) Redis.decode_reply(v) end },
    { "http://[::ffff:1.2.3.4]:80/a?b#c", function(v) Outbound.parse_url(v); Outbound.is_private_ip(v) end },
  }
  local bits = { "\0", "\r\n", "\n", " ", '"', "{", "[", "%", ":", ";", "=", "-", "$", "\255", "1e999", "nan", "0x10", "-1", "99999999999999999999" }
  math.randomseed(36)
  local t0 = os.clock()
  for _, c in ipairs(corpora) do
    for _ = 1, 1500 do
      local v = c[1]
      for _ = 1, math.random(3) do
        local p = math.random(0, #v)
        local q = math.min(#v, p + math.random(0, 6))
        v = v:sub(1, p) .. (math.random(2) == 1 and bits[math.random(#bits)] or v:sub(p + 1, q):rep(math.random(0, 9))) .. v:sub(q + 1)
      end
      local ok, err = pcall(c[2], v)
      if not ok then error(string.format("%s for %q", tostring(err), v), 0) end
    end
  end
  T.ok(os.clock() - t0 < 10, "too slow")
end)

-- ---------------------------------------------------------------------------------------------------------------
-- H-37 built-in server
-- ---------------------------------------------------------------------------------------------------------------

T.test("H-37 the server refuses ambiguous and oversized request heads", function()
  local srv, port = serve((make_app()))
  local function get(head) return exchange(srv, port, "GET /site.css HTTP/1.1\r\nHost: localhost\r\n" .. head .. "\r\n") end
  T.eq(get(""), "200")
  T.eq(get("Content-Length: 3\r\nTransfer-Encoding: chunked\r\n"), "400", "CL+TE")
  T.eq(get("Transfer-Encoding: chunked\r\n"), "501", "TE")
  T.eq(get("Content-Length: 0\r\nContent-Length: 5\r\n"), "400", "two Content-Length")
  T.eq(get("Content-Length: 0x1\r\n"), "400", "hex Content-Length")
  T.eq(get("Host: evil.example\r\n"), "400", "two Host")
  T.eq(get("A: b\0c\r\n"), "400", "NUL")
  T.eq(get("Content-Length : 5\r\n"), "400", "space before the colon")
  T.eq(get("A: b\nContent-Length: 5\r\n"), "400", "bare LF")
  T.eq(get(("X: y\r\n"):rep(500)), "431", "500 headers")
  T.eq(exchange(srv, port, "GET /" .. ("a"):rep(20000) .. " HTTP/1.1\r\nHost: localhost\r\n\r\n"), "414", "long target")
  srv:stop()
end)

T.test("H-37 a live channel guard that raises an error denies, and doesn't end the server", function()
  local app = make_app()
  Lyn.Live.channel("user:{id}", function(user, p) return user.id == p.id end) -- user is nil for a guest
  local srv, port = serve(app)
  local live = "GET /_lyn/live?channels=user:1 HTTP/1.1\r\nHost: localhost\r\nAccept: text/event-stream\r\n\r\n"
  T.eq(exchange(srv, port, live), "403")
  T.eq(exchange(srv, port, "GET /site.css HTTP/1.1\r\nHost: localhost\r\n\r\n"), "200")
  srv:stop()
end)

T.test("H-37 a client that doesn't read holds up nobody, and one that hangs up doesn't end the server", function()
  -- in a process of its own: v0.2.0 was killed by SIGPIPE here
  local _, out = run_lua(string.format([[
    arg = { [0] = "x" }
    package.path = %q .. "/tests/?.lua;" .. package.path
    ROUND2_HELPERS = true
    local h = require("test_hardening_round2")
    local srv, port = h.serve((h.make_app()))
    local slow = h.dial(port)
    h.send(slow, "GET /big.bin HTTP/1.1\r\nHost: localhost\r\n\r\n")
    local t0 = require("lyn.util.fs").hrtime_ms()
    for _ = 1, 10 do srv:step(5) end
    print("other", h.exchange(srv, port, "GET /site.css HTTP/1.1\r\nHost: localhost\r\n\r\n"))
    print(require("lyn.util.fs").hrtime_ms() - t0 < 1500 and "quick" or "waited")
    require("ffi").C.close(slow)
    for _ = 1, 10 do srv:step(5) end
    print("after hang-up", h.exchange(srv, port, "GET /site.css HTTP/1.1\r\nHost: localhost\r\n\r\n"))
  ]], T.root))
  T.contains(out, "other\t200")
  T.contains(out, "quick")
  T.contains(out, "after hang-up\t200")
end)

T.test("H-37 streams are capped, per address too, and a closed one gives its place back", function()
  local app = make_app()
  Lyn.Live.channel("pub", true)
  local srv, port = serve(app)
  local live = "GET /_lyn/live?channels=pub HTTP/1.1\r\nHost: localhost\r\nAccept: text/event-stream\r\n\r\n"
  local open = {}
  local function status()
    local fd = dial(port)
    send(fd, live)
    open[#open + 1] = fd
    return tostring(answer(srv, fd)):match("^HTTP/1%.1 (%d+)")
  end
  local max = DevServer.MAX_SSE_CLIENTS
  DevServer.MAX_SSE_CLIENTS = 5
  local ok, err = pcall(function()
    for _ = 1, 5 do T.eq(status(), "200") end
    T.eq(status(), "503")
    for _, fd in ipairs(open) do ffi.C.close(fd) end
    open = {}
    for _ = 1, 10 do srv:step(5) end
    T.eq(status(), "200", "after the others hung up")
  end)
  DevServer.MAX_SSE_CLIENTS = max
  for _, fd in ipairs(open) do ffi.C.close(fd) end
  -- one address can't take every place
  srv.live_sse_clients = {}
  for i = 1, DevServer.MAX_SSE_PER_ADDRESS do srv.live_sse_clients[-i] = { ip = "203.0.113.7" } end
  T.eq(srv:streams_full("203.0.113.7"), true)
  T.eq(srv:streams_full("203.0.113.8"), false)
  srv.live_sse_clients = {}
  srv:stop()
  if not ok then error(err, 0) end
end)

-- ---------------------------------------------------------------------------------------------------------------
-- H-38..H-40 cookies, caching, logs
-- ---------------------------------------------------------------------------------------------------------------

T.test("H-38 cookie attributes can't be injected", function()
  local function cookie(opts) return function() Response.text("x"):with_cookie("a", "b", opts) end end
  T.err(cookie({ path = "/; Domain=evil.example" }))
  T.err(cookie({ same_site = "None; Secure; Domain=x" }))
  T.ok(Response.text("x"):with_cookie("a", "b", { path = "/app", same_site = "Strict", max_age = 5 }))
end)

T.test("H-39 responses for a signed-in visitor aren't cacheable by others; static files never set the session cookie", function()
  local t = AppTester.new((make_app()))
  t:get("/api/visit")
  T.ok(next(t.cookies) ~= nil, "no session cookie")
  local home = t:get("/").response
  T.contains(home:header("cache-control"), "private")
  local css = t:get("/site.css").response
  T.eq(#(css.cookies or {}), 0, "static file with Set-Cookie")
  -- an app's own "public" doesn't survive a Set-Cookie
  local app = make_app({ ["ui/api/pub.lynl"] = [[
-- @route('GET', '/api/pub')
function api_pub()
  require("lyn.auth.session").put("a", 1)
  return require("lyn.http.response").json({ ok = true }, 200, { ["Cache-Control"] = "public, max-age=60" })
end
]] })
  local res = AppTester.new(app):get("/api/pub").response
  T.ok(#res.cookies > 0)
  T.ok(not res:header("cache-control"):find("public", 1, true), res:header("cache-control"))
end)

T.test("H-40 an error outside the routes is a plain 500, also in production", function()
  local app = make_app()
  app._studio = { handles = function() error("secret-path-detail") end }
  local res = app:handle(Request.new({ method = "GET", uri = "/", headers = { Host = "x" } }))
  T.eq(res.status, 500)
  T.ok(not res.body:find("secret-path-detail", 1, true))
end)

T.test("H-40 a multipart error doesn't name a server file", function()
  local body = '--B\r\nContent-Disposition: form-data; name="a"\r\n\r\n1\r\n--B\r\nContent-Disposition: form-data; name="a[]"\r\n\r\n2\r\n--B--\r\n'
  local r = Request.new({ method = "POST", uri = "/", headers = { ["Content-Type"] = "multipart/form-data; boundary=B" }, body = body })
  T.ok(not tostring(r.body_error):find(".lua", 1, true), r.body_error)
  T.eq(table.concat(r.form.a, ","), "1,2")
end)

T.test("H-40 a failed job shows its owner a general message, not the error, in development too", function()
  make_app()
  for _, env in ipairs({ PROD, { LYN_ENV = false, APP_ENV = "local" } }) do with_env(env, function()
    Db.connect("sqlite::memory:")
    Queue.register("boom", function() error("SQLSTATE at /srv/app/secret.lua") end)
    local id = Queue.dispatch("boom", {}, { max_attempts = 1, owner_id = "7" })
    Queue.work()
    local p = Queue.progress(id)
    T.same({ p.status, p.error, p.message }, { "failed", "The job failed", "The job failed" })
    T.contains(Queue.failed()[1].error, "secret.lua") -- still there for the developer
    Queue.register("says", function() Lyn.RpcError.raise("The file has no rows", 422) end)
    id = Queue.dispatch("says", {}, { max_attempts = 1, owner_id = "7" })
    Queue.work()
    T.eq(Queue.progress(id).error, "The file has no rows")
  end) end
end)

T.test("H-40 the profiler file is private and hides form passwords and tokens in URLs", function()
  local dir = fs.mkdtemp("lyn-round2-prof")
  local prof = require("lyn.dev.profiler").new(dir)
  local r = Request.new({
    method = "POST", uri = "/login?token=abc123&x=1",
    headers = { ["Content-Type"] = "application/x-www-form-urlencoded" }, body = "user=a&password=hunter2",
  })
  prof:record(r, Response.text("ok"), {}, {}, 1)
  local file = fs.join(dir, "profiler.json")
  local raw = fs.read_file(file)
  T.ok(not raw:find("hunter2", 1, true), "form password in the profiler file")
  T.ok(not raw:find("abc123", 1, true), "token in the profiler file")
  T.eq(bit.band(fs.stat(file).mode, 0x3F), 0, "readable by other users")
end)

-- ---------------------------------------------------------------------------------------------------------------
-- H-41 values that pretend to be framework objects
-- ---------------------------------------------------------------------------------------------------------------

T.test("H-41 JSON can't forge trusted HTML, a response, a handler or an upload", function()
  local forged = json.decode('{"is_raw_html":true,"html":"<script>alert(1)</script>","value":"<script>alert(1)</script>"}')
  T.ok(not tostring(Html.child(forged)):find("<script>", 1, true), "forged RawHtml rendered as HTML")
  T.eq(Response.is_response(json.decode('{"is_lyn_response":true,"is_response":true,"status":200,"headers":{},"body":"x"}')), false)
  T.eq(require("lyn.runtime.rpc_error").is_error(json.decode('{"is_rpc_error":true,"message":"m","status":200}')), false)
  T.eq(UploadedFile.is_upload(json.decode('{"is_uploaded_file":true,"data":"x","name":"a"}')), false)
end)

T.test("H-41 source files are loaded as text, never as bytecode", function()
  local dir = fs.mkdtemp("lyn-round2-bc")
  fs.write_file(fs.join(dir, "c.lua"), string.dump(function() return { a = 1 } end))
  T.err(function() Lyn.Config.load(fs.join(dir, "c.lua")) end, "Failed to load config")
end)

-- ---------------------------------------------------------------------------------------------------------------
-- H-43, H-44, uploads and mail
-- ---------------------------------------------------------------------------------------------------------------

T.test("H-43 the component registry uses the project's own repository and takes only plain fields from it", function()
  local Registry = require("lyn.ui.remote_registry")
  Registry.clear_cache()
  local urls = {}
  Registry.use_fetcher(function(url)
    urls[#urls + 1] = url
    if url:find("/commits/", 1, true) then return { status = 200, body = json.encode({ sha = ("a1"):rep(20) }) } end
    return { status = 200, body = json.encode({ components = {
      { name = "X", file = "x.lynl", website = "javascript:alert(1)", imageUrl = "https://img.example/a.png", tags = { 1, "t" } },
      { name = "Y", file = "../../etc/passwd" }, "junk",
    } }) }
  end)
  local ok, err = pcall(function()
    local list = Registry.list(nil, nil, nil, true)
    T.ok(not urls[1]:find("/lyn-framework/", 1, true), "fetches from the old repository name: " .. urls[1])
    T.eq(#list.items, 1)
    T.eq(list.items[1].website, json.null)
    T.eq(list.items[1].imageUrl, json.null) -- only a picture in the repository itself, by its path
    T.eq(list.items[1].file, "x.lynl")
    T.err(function() Registry.list(nil, "someone/..", nil, true) end, "Invalid GitHub repository") -- '..' as a name
    Registry.use_fetcher(function() return { status = 200, body = ("x"):rep(Registry.MAX_FILE_BYTES + 1) } end)
    T.err(function() Registry.preview(nil, ("a1"):rep(20), "x.lynl") end, "is larger than")
  end)
  Registry.use_fetcher(nil)
  Registry.clear_cache()
  if not ok then error(err, 0) end
end)

T.test("H-43 an outbound response has a size limit", function()
  local ChildProcess = require("lyn.util.child_process")
  local res = ChildProcess.run({ "head", "-c", "3000000", "/dev/zero" }, { max_output = 100000 })
  T.eq(res.truncated, true)
  T.eq(ChildProcess.run({ "printf", "abc" }, { max_output = 100000 }).output, "abc")
  local blocked = Outbound.is_blocked_address("64:ff9b:1::7f00:1")
  T.eq(blocked and true, true)
end)

T.test("H-44 CSV export neutralises formulas and leaves numbers alone", function()
  local out = str.csv_encode({ "v" }, {
    { v = '=HYPERLINK("http://x")' }, { v = "+1+cmd" }, { v = "-2+3" }, { v = "@SUM(A1)" }, { v = "\tx" }, { v = "-5.25" },
    { v = -7 }, { v = "plain" },
  })
  for _, want in ipairs({ [["'=HYPERLINK(]], [["'+1+cmd"]], [["'-2+3"]], [["'@SUM(A1)"]], "\"'\tx\"", [["-5.25"]], [["-7"]], [["plain"]] }) do
    T.contains(out, want)
  end
end)

T.test("H-38 multipart: `name` isn't read from inside `filename`; stored type comes from the content", function()
  local body = '--B\r\nContent-Disposition: form-data; filename="evil.html"; name="doc"\r\nContent-Type: text/html\r\n\r\n<script>1</script>\r\n--B--\r\n'
  local _, files = UploadedFile.parse_multipart("multipart/form-data; boundary=B", body)
  T.ok(files.doc, "the field is called doc")
  local put_type
  local Storage = require("lyn.storage.storage")
  local disk = Storage.disk
  Storage.disk = function() return { put = function(_, _, _, ct) put_type = ct end } end
  local ok, err = pcall(function() files.doc:store("up") end)
  Storage.disk = disk
  if not ok then error(err, 0) end
  T.eq(put_type, "application/octet-stream")
end)

T.test("H-38 mail: one address is one recipient, and a display name can't add another", function()
  local M = Lyn.Message
  T.err(function() M.new():to("a@x.test, victim@y.test") end)
  T.err(function() M.new():reply_to("a@x.test,b@y.test") end)
  local mime = M.new():from("app@x.test", 'Eve" <eve@evil.test>, "App'):to("u@x.test"):subject("s"):text("t"):to_mime()
  T.contains(mime, 'From: "Eve\\" <eve@evil.test>, \\"App" <app@x.test>')
  T.contains(M.new():from("App <app@x.test>"):to("u@x.test"):text("t"):to_mime(), "From: App <app@x.test>")
  local dir = fs.mkdtemp("lyn-round2-mail")
  local log = require("lyn.mail.transports").LogTransport.new({ path = fs.join(dir, "mail.log") })
  log:send(M.new():to("u@x.test"):text("reset link"))
  T.eq(bit.band(fs.stat(fs.join(dir, "mail.log")).mode, 0x3F), 0, "mail log readable by other users")
end)

-- ---------------------------------------------------------------------------------------------------------------
-- H-45 admin and access control
-- ---------------------------------------------------------------------------------------------------------------

local AH = { ["X-Lyn-Admin"] = "1", Origin = "http://localhost:8000", ["Sec-Fetch-Site"] = "same-origin" }

local function admin_app(opts)
  for _, k in ipairs({ "USER", "EMAIL", "PASSWORD", "PASSWORD_HASH" }) do Env.unset("LYN_ADMIN_" .. k) end
  local app = make_app()
  users_table()
  add_user(1, "admin", "rootpw")
  add_user(2, "editor", "editpw")
  add_user(3, "member", "memberpw")
  app:admin(opts)
  return app
end

T.test("H-45 a limited admin can't give themselves more through the access control API", function()
  local app = admin_app({ ability = "console" })
  local role = Permissions.save_role({ name = "Console", permissions = { "console" } })
  Permissions.assign_role_to_user(2, role)
  local t = AppTester.new(app)
  t:post("/_lyn/admin/api/login", { email = "u2@t.io", password = "editpw" }, AH):assert_ok()
  t:post("/_lyn/admin/api/rbac/roles", { id = role, name = "Console", permissions = { "*" } }, AH):assert_status(403)
  t:get("/_lyn/admin/api/rbac", AH):assert_status(403)
  -- With admin.rbac: what they hold, and nothing above it
  Permissions.save_role({ id = role, name = "Console", permissions = { "console", "admin.rbac", "reports.*" } })
  local boss = Permissions.save_role({ name = "Boss", permissions = { "*" } })
  t:post("/_lyn/admin/api/rbac/roles", { name = "Readers", permissions = { "reports.read" } }, AH):assert_ok()
  t:post("/_lyn/admin/api/rbac/roles", { name = "Payers", permissions = { "payments.send" } }, AH):assert_status(403)
  t:post("/_lyn/admin/api/rbac/roles", { id = boss, name = "Boss", permissions = {} }, AH):assert_status(403)
  t:delete("/_lyn/admin/api/rbac/roles", { id = boss }, AH):assert_status(403)
  t:post("/_lyn/admin/api/rbac/groups", { name = "Mine", roleIds = { boss }, memberIds = { "2" } }, AH):assert_status(403)
  -- An administrator may
  local root = AppTester.new(app)
  Permissions.assign_role_to_user(1, role)
  root:post("/_lyn/admin/api/login", { email = "u1@t.io", password = "rootpw" }, AH):assert_ok()
  root:post("/_lyn/admin/api/rbac/roles", { name = "Payers", permissions = { "payments.send" } }, AH):assert_ok()
end)

T.test("H-45 admin logins are limited per account, whatever address they come from", function()
  local app = admin_app({ ability = "console" })
  local last
  for i = 1, 40 do
    last = app:handle(Request.new({
      method = "POST", uri = "/_lyn/admin/api/login",
      headers = { Host = "localhost:8000", ["Content-Type"] = "application/json", ["X-Lyn-Admin"] = "1" },
      body = json.encode({ email = "u1@t.io", password = "guess" .. i }), ip = "198.51.100." .. i, raw_peer = "198.51.100." .. i,
    })).status
    if last == 429 then break end
  end
  T.eq(last, 429)
end)

T.test("H-45 the quick sign-in doesn't answer to a website that points its domain at this machine", function()
  local open, ruled = admin_app({}), nil
  local function quick(host, app)
    return (app or open):handle(Request.new({
      method = "POST", uri = "/_lyn/admin/api/dev-login",
      headers = { Host = host, Origin = "http://" .. host, ["Content-Type"] = "application/json", ["X-Lyn-Admin"] = "1" },
      body = json.encode({ id = 1 }), ip = "127.0.0.1", raw_peer = "127.0.0.1",
    })).status
  end
  T.eq(quick("rebind.evil.example:8000"), 403)
  T.eq(quick("localhost:8000"), 200)
  ruled = admin_app({ ability = "console" })
  T.eq(quick("localhost:8000", ruled), 403, "nor where the app has a rule about who may come in")
end)

T.test("H-45 local means local: a forwarded visitor is not the developer", function()
  local Security = require("lyn.http.security")
  local app = make_app()
  app:studio()
  local function status(headers)
    headers.Host = "localhost:8000"
    return app:handle(Request.new({ method = "GET", uri = "/_lyn/studio", headers = headers, ip = "127.0.0.1", raw_peer = "127.0.0.1" })).status
  end
  T.eq(status({}), 200)
  T.eq(status({ ["X-Forwarded-For"] = "203.0.113.5" }), 403)
  T.eq(Security.limit_key("2001:db8:1:2::1"), Security.limit_key("2001:db8:1:2:ffff::9"), "one IPv6 /64 is one client")
end)

-- ---------------------------------------------------------------------------------------------------------------
-- H-46 CORS
-- ---------------------------------------------------------------------------------------------------------------

T.test("H-46 CORS: misspelled options are errors, no reflected or null origin with credentials, Vary is sent", function()
  local Cors = require("lyn.http.cors")
  local cors = Cors.new({ origins = { "https://app.example" }, credentials = true })
  T.eq(cors:match_origin("https://evil.example"), nil)
  T.eq(cors:match_origin("null"), nil)
  T.eq(cors:match_origin("https://app.example"), "https://app.example")
  T.err(function() Cors.new({ allow_origins = { "https://app.example" } }) end, "unknown option")
  T.err(function() Cors.new({ credentials = true }) end, "credentials")
end)

-- ---------------------------------------------------------------------------------------------------------------
-- H-47 queue, transactions, rate limits
-- ---------------------------------------------------------------------------------------------------------------

T.test("H-47 a worker whose lease ran out can't end or requeue the job another worker has", function()
  make_app()
  Db.connect("sqlite::memory:")
  local id = Queue.dispatch("slow", {})
  Queue.register("slow", function()
    Db.execute("UPDATE _lyn_jobs SET reserved_until = 0 WHERE id = ?", { id }) -- the lease runs out ...
    T.ok(Queue.reserve("default", 60)) -- ... and another worker takes the job
    return "late"
  end)
  Queue.work_next()
  T.eq(#Queue.list(), 1, "the first worker removed the second one's job")
  T.eq(Queue.progress(id).status, "running")
end)

T.test("H-47 a job that another worker takes between the look and the claim isn't taken twice", function()
  make_app()
  local select_one = Db.select_one
  local function claims(others) -- what reserve() gets when others(job) runs right after it saw a job
    Db.select_one = function(...)
      local job = select_one(...)
      if job then others(job) end
      return job
    end
    local ok, job = pcall(Queue.reserve, "default", 60)
    Db.select_one = select_one
    T.ok(ok, job)
    return job and job.id
  end
  local function take(job) Db.execute("UPDATE _lyn_jobs SET attempts = attempts + 1, reserved_until = ? WHERE id = ?", { os.time() + 60, job.id }) end
  local function attempts() return Db.select("SELECT id, attempts FROM _lyn_jobs ORDER BY id") end
  local function fresh(n)
    Db.connect("sqlite::memory:")
    for _ = 1, n do Queue.dispatch("slow", {}) end
  end

  fresh(1) -- the only one
  T.eq(claims(take), nil)
  T.same(attempts(), { { id = 1, attempts = 1 } })
  fresh(3) -- the first: the next one is taken instead
  local first = true
  T.eq(claims(function(job) if first then first = false; take(job) end end), 2)
  T.same(attempts(), { { id = 1, attempts = 1 }, { id = 2, attempts = 1 }, { id = 3, attempts = 0 } })
  fresh(3) -- every time
  T.eq(claims(take), nil)
  T.same(attempts(), { { id = 1, attempts = 1 }, { id = 2, attempts = 1 }, { id = 3, attempts = 1 } })
  fresh(1) -- one whose worker died, taken over by another
  Db.execute("UPDATE _lyn_jobs SET attempts = 1, reserved_until = ?", { os.time() - 1 })
  T.eq(claims(take), nil)
  T.same(attempts(), { { id = 1, attempts = 2 } })
  T.eq(claims(function() end), nil)
  Db.execute("UPDATE _lyn_jobs SET reserved_until = ?", { os.time() })
  T.eq(claims(function() end), 1, "a lease that ends now is over")
  fresh(1) -- put off, or gone
  T.eq(claims(function() Db.execute("UPDATE _lyn_jobs SET available_at = ?", { os.time() + 60 }) end), nil)
  fresh(1)
  T.eq(claims(function() Db.execute("DELETE FROM _lyn_jobs") end), nil)
  fresh(101) -- others are always faster: it gives up, and the worker looks again later
  T.eq(claims(take), nil)
  T.eq(Queue.reserve("default", 60).id, 101)
end)

T.test("H-47 a job that kills its worker is given up after max_attempts", function()
  make_app()
  Db.connect("sqlite::memory:")
  local runs = 0
  Queue.register("crash", function() runs = runs + 1 end)
  Queue.dispatch("crash", {}, { max_attempts = 2 })
  for _ = 1, 2 do -- two workers that died while running it
    Queue.reserve("default", 60)
    Db.execute("UPDATE _lyn_jobs SET reserved_until = 0")
  end
  T.eq(Queue.work_next().status, "failed")
  T.eq(runs, 0)
  T.eq(#Queue.failed(), 1)
end)

T.test("H-47 a result that can't be stored doesn't make the job run again", function()
  make_app()
  Db.connect("sqlite::memory:")
  local runs = 0
  Queue.register("pay", function() runs = runs + 1; return { f = function() end, n = 0 / 0 } end)
  Queue.dispatch("pay", {})
  pcall(Queue.work_next)
  T.eq(#Queue.list(), 0, "the job is still queued")
  T.eq(runs, 1)
end)

T.test("H-47 a transaction a request leaves open doesn't swallow the next visitor's writes", function()
  local app, dir = make_app()
  local file = fs.join(dir, "t.sqlite")
  Db.connect("sqlite:" .. file)
  Db.execute("CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)")
  local t = AppTester.new(app)
  t:get("/api/begin"):assert_status(500)
  t:get("/api/write"):assert_ok()
  T.eq(Db.in_transaction(), false)
  Db.connect("sqlite:" .. file, { name = "other" })
  T.eq(Db.select_one("SELECT COUNT(*) AS c FROM notes", nil, "other").c, 1, "the write isn't committed")
end)

T.test("H-47 a rate limit is per route: another spelling of the path doesn't start a new one", function()
  local app = make_app()
  local function hit(path)
    return app:handle(Request.new({ method = "GET", uri = path, headers = { Host = "x" }, ip = "203.0.113.5", raw_peer = "203.0.113.5" })).status
  end
  hit("/api/limited"); hit("/api/limited")
  T.eq(hit("/api/limited"), 429)
  for _, p in ipairs({ "/api/limited/", "/api/limited//" }) do T.ok(hit(p) ~= 200, p .. " got a budget of its own") end
end)

-- ---------------------------------------------------------------------------------------------------------------
-- H-48, H-49 values: queries, numbers, names
-- ---------------------------------------------------------------------------------------------------------------

T.test("H-49 where(column, value) compares for equality, whatever the value says", function()
  make_app()
  users_table()
  add_user(1); add_user(2)
  Db.execute("INSERT INTO users (id, name) VALUES (3, 'no token')")
  T.eq(ids(Db.table("users"):where("api_token", "!="):get()), "", "an operator as the value")
  T.eq(ids(Db.table("users"):where("api_token", "="):get()), "")
  T.eq(ids(Db.table("users"):where("api_token", "tok2"):get()), "2")
  T.eq(ids(Db.table("users"):where("id", ">", 1):order_by("id", "asc"):get()), "2,3")
end)

T.test("H-49 numbers: inf, nan and hex aren't numbers in JSON or validation", function()
  local _, err = json.decode('{"n":1e999}')
  T.ok(err, "1e999 became inf")
  local Validator = require("lyn.validation.validator")
  for _, v in ipairs({ "nan", "inf", "0x1F", "1e999" }) do
    T.ok(not pcall(Validator.validate, { n = v }, { n = "required|numeric" }), v .. " passed as numeric")
  end
  T.ok(pcall(Validator.validate, { n = "-12.5" }, { n = "required|numeric" }))
end)

T.test("H-48 attribute and tag names are validated", function()
  local out = tostring(Html.element("p", { ["x onmouseover=alert(1) y"] = "v", title = "t" }, {}))
  T.ok(not out:find("onmouseover", 1, true), out)
  T.err(function() Html.element("p onclick=alert(1)", {}, {}) end)
  -- Compiled markup passes the tag names written in its source; anything else as a tag name would be markup
  T.eq(tostring(Html.element("my-el_2", { a = 1 }, {})), '<my-el_2 a="1"></my-el_2>')
  for _, tag in ipairs({ "img src=x onerror=alert(1)", "p><script>alert(1)</script", "", "1p", "p\n", "#node", 42 }) do
    T.err(function() Html.element(tag, {}, { "x" }) end, "Invalid element name", "tag " .. json.encode(tag))
  end
end)

T.test("H-43 generated CRUD pages don't show secret columns or take code as a field name", function()
  local Scaffold = require("lyn.ui.scaffold")
  local app = make_app()
  users_table()
  local res = Scaffold.generate_crud(app.project, { model = "users" })
  T.ok(res.ok, res.error)
  local code = fs.read_file(res.path)
  for _, w in ipairs({ "password_hash", "api_token" }) do T.ok(not code:find(w, 1, true), w .. " in the generated page") end
  T.contains(code, ":select(")
  T.eq(Scaffold.generate_crud(app.project, { model = "notes", fields = 'a = os.exit() --' }).ok, false)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- H-49 RPC between services; OAuth; Mercure
-- ---------------------------------------------------------------------------------------------------------------

T.test("H-49 X-Lyn-Hop must be a small whole number", function()
  local app = make_app()
  local function rpc(hop)
    return app:handle(Request.new({
      method = "POST", uri = "/_lyn/rpc", body = '{"fn":"nothing"}',
      headers = { Host = "x", ["Content-Type"] = "application/json", ["X-Lyn-Rpc"] = "1", ["X-Lyn-Hop"] = hop },
    })).status
  end
  T.eq(rpc("nan"), 400)
  T.eq(rpc("-1000000"), 400)
  T.ok(rpc("1") ~= 400)
end)

T.test("H-40 another service gets the user without password hash and tokens", function()
  local Mesh, ServiceAuth = require("lyn.service.mesh"), require("lyn.service.service_auth")
  make_app()
  users_table()
  add_user(1, "admin")
  with_env({ LYN_SERVICE_SECRET = ("s"):rep(40) }, function()
    Session.start_from_request(Request.new({ method = "GET", uri = "/", headers = {} }))
    Auth.login(Db.table("users"):where("id", 1):first())
    Mesh.register("billing", { "http://127.0.0.1:9" })
    local token
    Mesh.use_transport(function(_, _, headers) token = headers.Authorization; return { status = 200, body = '{"ok":true}' } end)
    Mesh.call("billing", "f", {})
    local claims = ""
    for part in token:gmatch("[A-Za-z0-9_%-]+") do claims = claims .. tostring(require("lyn.util.crypto").base64url_decode(part)) end
    T.contains(claims, "u1@t.io")
    T.ok(not claims:find("pbkdf2", 1, true), "password hash in the service token")
    T.ok(not claims:find("tok1", 1, true), "api_token in the service token")
  end)
  Mesh.reset(); ServiceAuth.reset()
end)

T.test("H-49 OAuth: an account id that is missing or inexact is refused", function()
  make_app()
  local OAuth = Lyn.OAuth
  local function sign_in(profile)
    OAuth.reset()
    OAuth.register("custom", {
      client_id = "c", client_secret = "s", redirect_uri = "http://localhost/cb", authorize_url = "https://id.example/a",
      token_url = "https://id.example/t", userinfo_url = "https://id.example/u", require_verified_email = false,
    })
    OAuth.use_http_sender(function(_, url)
      return { status = 200, body = url:find("/t$") and '{"access_token":"x"}' or profile }
    end)
    local first = Request.new({ method = "GET", uri = "/", headers = { Host = "localhost" } })
    Session.start_from_request(first)
    local res = OAuth.redirect("custom", first)
    local state = res:header("location"):match("[?&]state=(%x+)")
    local name, val = res.cookies[1]:match("^([^=]+)=([^;]*)")
    return OAuth.callback("custom", Request.new({
      method = "GET", uri = "/cb?code=c&state=" .. state, headers = { Host = "localhost", Cookie = name .. "=" .. val },
    }))
  end
  T.eq(sign_in('{"name":"A"}'), nil, "no id")
  T.eq(sign_in('{"id":12345678901234567890,"name":"A"}'), nil, "an id beyond 2^53 is several accounts")
  T.eq(sign_in('{"id":1234567890123456,"name":"A"}').id, "1234567890123456")
end)

T.test("H-49 Mercure updates are private, and the development secret is refused in production", function()
  local Mercure = require("lyn.live.mercure_transport")
  local sent
  local hub = Mercure.new({ sender = function(_, _, _, body) sent = body end })
  hub:publish("user:1", { id = 1, payload = "secret" })
  T.contains(sent, "private=on")
  with_env(PROD, function()
    T.err(function() Mercure.new({ hub_url = "https://hub.example" }) end, "32 bytes")
    T.ok(Mercure.new({ hub_url = "https://hub.example", jwt_secret = ("m"):rep(32) }))
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- H-53 sessions and the current user
-- ---------------------------------------------------------------------------------------------------------------

T.test("H-53 a password change ends the sessions signed in before it", function()
  local app = make_app()
  users_table()
  add_user(1, "member", "old")
  local t = AppTester.new(app):acting_as(Db.table("users"):where("id", 1):first())
  T.eq(t:get("/api/me"):json().id, 1)
  Db.execute("UPDATE users SET password_hash = ? WHERE id = 1", { Auth.hash("new") })
  T.eq(t:get("/api/me"):json().id, "guest")
end)

T.test("H-53 impersonation belongs to one session and is worth nothing in production", function()
  with_env({ APP_KEY = ("k"):rep(40) }, function()
  local app = make_app()
  users_table()
  add_user(1, "admin"); add_user(2, "member")
  local req = Request.new({ method = "GET", uri = "/", headers = { Host = "localhost:8000" } })
  Session.start_from_request(req)
  Auth.login(1)
  Auth.impersonate(2)
  local res = Session.attach_cookie(Response.text(""), req)
  local t, other = AppTester.new(app), AppTester.new(app)
  t:_capture_cookies(res)
  T.eq(t:get("/api/me"):json().id, 2)
  T.eq(other:get("/api/me"):json().id, "guest")
  Env.set("APP_ENV", "production")
  local ok, err = pcall(function()
    T.eq(t:get("/api/me"):json().id, "guest")
    T.err(function() Auth.impersonate(2) end, "production")
  end)
  Env.unset("APP_ENV")
  if not ok then error(err, 0) end
  end)
end)

-- A worker of nginx with two requests in it: each runs in a coroutine and waits at ngx.sleep().
T.test("H-53 OpenResty: a request that waits doesn't go on as another visitor", function()
  local OpenResty = require("lyn.integration.openresty")
  local app = make_app({ ["ui/api/wait.lynl"] = [[
-- @route('GET', '/api/wait')
function api_wait()
  coroutine.yield()
  return { id = require("lyn.auth.auth").id() or "guest" }
end
]] })
  users_table()
  add_user(1); add_user(2)
  app:handle(Request.new({ method = "GET", uri = "/", headers = { Host = "x" } })) -- boot
  local function cookie_for(id)
    local t = AppTester.new(app):acting_as(Db.table("users"):where("id", id):first())
    return t:_cookie_header()
  end
  local clock = 0
  local function request(id)
    local out = {}
    local ngx = {
      var = { request_uri = "/api/wait", remote_addr = "127.0.0.1", scheme = "http" }, header = {},
      req = {
        get_method = function() return "GET" end, read_body = function() end, get_body_data = function() end,
        get_headers = function() return { host = "localhost:8000", cookie = cookie_for(id) } end,
      },
      print = function(b) out.body = (out.body or "") .. b end,
      sleep = function(s) clock = clock + s; coroutine.yield() end, now = function() return clock end,
    }
    local hdrs = ngx.req.get_headers()
    ngx.req.get_headers = function() return hdrs end
    return coroutine.create(function() OpenResty.handle_ngx(app, ngx) end), out
  end
  local a, out_a = request(1)
  local b, out_b = request(2)
  for _ = 1, 10 do
    for _, co in ipairs({ a, b }) do
      if coroutine.status(co) ~= "dead" then assert(coroutine.resume(co)) end
    end
  end
  T.eq(json.decode(out_a.body).id, 1, "visitor 1")
  T.eq(json.decode(out_b.body).id, 2, "visitor 2")
end)

-- ---------------------------------------------------------------------------------------------------------------
-- Guards that would be skipped
-- ---------------------------------------------------------------------------------------------------------------

local GUARDED_PAGE = [[

function Secret()
  return (<b>TOPSECRET</b>)
end

function Board()
  local open = state(false)
  return (<div><button onClick={function() open = true end}>x</button>%s</div>)
end
]]

T.test("H-48 a guarded component isn't compiled into browser JavaScript", function()
  local FileCompiler = require("lyn.compiler.file_compiler")
  for _, guard in ipairs({ "@permission('pay.view')", "@auth", "@auth('admin')", "@middleware('audit')" }) do
    local head = "-- " .. guard
    T.err(function()
      FileCompiler.compile(head .. GUARDED_PAGE:format("{open and <Secret /> or <i>no</i>}"), { path = "a.lynl" })
    end, "can't be used in markup that changes")
    -- rendered by the server it's fine, and nothing of it is in the script
    local ok = FileCompiler.compile(head .. GUARDED_PAGE:format("<Secret />"), { path = "a.lynl" })
    T.ok(not tostring(ok.js_code):find("TOPSECRET", 1, true))
  end
  -- without a guard it's still inlined
  T.contains(FileCompiler.compile(GUARDED_PAGE:format("{open and <Secret /> or <i>no</i>}"), { path = "a.lynl" }).js_code, "TOPSECRET")
end)

T.test("H-48 guard annotations that would do nothing are compile errors", function()
  local FileCompiler = require("lyn.compiler.file_compiler")
  local fn = "function P()\n  return (<div>x</div>)\nend\n"
  local function compile(src) return FileCompiler.compile(src, { path = "a.lynl" }) end
  for _, case in ipairs({
    { "-- @atuh\n" .. fn, "did you mean @auth" },
    { "-- @permision('x')\n" .. fn, "did you mean @permission" },
    { "-- @rate-limit(5, 60)\n" .. fn, "did you mean @rate_limit" },
    { "-- @authorize('admin')\n" .. fn, "did you mean @auth" },
    { "--- @auth\n" .. fn, "three dashes" },
    { "--[[ @auth ]]\n" .. fn, "block comment" },
    { "-- @auth('admin') -- staff only\n" .. fn, "Can't read @auth" },
    { "-- @auth 'admin'\n" .. fn, "Can't read @auth" },
    { "-- @permission('x',\n--   { label = 'X' })\n" .. fn, "Can't read @permission" },
    { "-- @permission\n" .. fn, "needs a key" },
    { "-- @middleware\n" .. fn, "needs a name" },
    { "-- @auth({ abilty = 'admin' })\n" .. fn, "unknown option 'abilty'" },
    { "-- @rate_limit('five')\n" .. fn, "takes numbers" },
    { "-- @auth\n\n-- The page.\n" .. fn, "no effect here" },
    { "-- @param n int = 31e999\nfunction P(n)\n  return (<div>x</div>)\nend\n", "out of range" },
    { "-- @auth(ADMIN)\n" .. fn, "plain values" },
    { "-- @auth(Roles.ADMIN)\n" .. fn, "plain values" },
    { "-- @auth('admin', 'editor')\n" .. fn, "where to send guests" },
    { "-- @auth('admin', '/in', 'x')\n" .. fn, "too many arguments" },
    { "-- @permission('a', 'b')\n" .. fn, "one key per annotation" },
    { "-- @permission('a', { enforced = true })\n" .. fn, "unknown option 'enforced'" },
    { "-- @rate_limit(5, 60, 'login')\n" .. fn, "too many arguments" },
    { "-- @rate_limit({ limit = 5 })\n" .. fn, "unknown option 'limit'" },
    { "-- @middleware({ 'audit' })\n" .. fn, "takes names" },
    { "-- @auth\nlocal x = 1\n" .. fn, "no effect here" },
    { "-- @auth\nlocal function load_it()\n  return 1\nend\n" .. fn, "no effect here" },
    { "function Q()\n  -- @auth\n  return (<div>x</div>)\nend\n", "no effect here" },
  }) do
    local ok, err = pcall(compile, case[1])
    T.ok(not ok, "compiled without a word: " .. case[1])
    T.contains(tostring(err), case[2])
  end
  -- the line is the annotation's
  local _, err = pcall(compile, "function A()\n  return (\n    <div>\n      it's\n    </div>\n  )\nend\n\n-- @atuh\n" .. fn)
  T.contains(tostring(err), "a.lynl:9:")
  -- ordinary comments, sample code in strings, and annotations somebody commented out
  for _, src in ipairs({
    "-- @author me\n-- @return string\n-- @see auth\n-- @deprecated\n-- mail me @auth\n" .. fn,
    "local SAMPLE = [[\n-- @auth\nlocal x = 1\n]]\nlocal q = '-- @auth'\n" .. fn,
    "-- -- @auth\n" .. fn,
    "--[[\n@auth goes above a page\n]]\nlocal x = 1\n" .. fn,
    "-- @auth\n\n" .. fn,
  }) do
    local ok, e = pcall(compile, src)
    T.ok(ok, tostring(e))
  end
  T.eq(compile("-- @auth(redirect='/in')\n" .. fn).components[1].meta.auth.redirect, "/in")
end)

T.test("H-48 @auth on a component that isn't a page counts; request guards there are reported", function()
  local app = make_app({ ["ui/pages/index.lynl"] = [[
-- @auth
function Salaries()
  return (<b>SALARY</b>)
end

-- @route('/')
function HomePage()
  return (<div>home <Salaries /></div>)
end
]] })
  users_table()
  add_user(1, "member")
  local t = AppTester.new(app)
  local guest = t:get("/")
  T.contains(guest.body, "home")
  T.ok(not guest.body:find("SALARY", 1, true), "a guest sees it")
  t:get("/api/login")
  T.contains(t:get("/").body, "SALARY")

  local _, dir = make_app({ ["ui/pages/index.lynl"] = [[
-- @middleware('staff')
function Salaries()
  return (<b>SALARY</b>)
end

-- @route('/')
function HomePage()
  return (<div>home <Salaries /></div>)
end
]] })
  local problems = Lyn.Project.from_config(fs.join(dir, "lyn.json")):check()
  T.eq(#problems, 1)
  T.contains(tostring(problems[1]), "@middleware has no effect on Salaries")
end)

T.test("H-49 a call another service runs passes this node's guards before it is signed and sent", function()
  local Mesh, ServiceAuth = require("lyn.service.mesh"), require("lyn.service.service_auth")
  local app = make_app({ ["ui/pages/index.lynl"] = [[
-- @auth
-- @rate_limit(2, 60)
-- @service('billing')
function refund(id)
  return id
end

-- @route('/')
function HomePage()
  local n = state(0)
  return (<button onClick={function() n = refund(n) end}>go</button>)
end
]] })
  users_table()
  add_user(1, "member")
  with_env({ LYN_SERVICE_SECRET = ("s"):rep(40) }, function()
    Mesh.register("billing", { "http://127.0.0.1:9" })
    local sent = 0
    Mesh.use_transport(function() sent = sent + 1; return { status = 200, body = '{"ok":true,"result":1}' } end)
    local function call(t)
      return t:post("/_lyn/rpc", { fn = "ui.pages.index.refund", args = { 1 } }, { ["X-Lyn-Rpc"] = "1" })
    end
    call(AppTester.new(app))
    T.eq(sent, 0, "calls sent for a guest")
    require("lyn.auth.rate_limiter").reset()
    local t = AppTester.new(app)
    t:get("/api/login")
    for _ = 1, 4 do call(t) end
    T.eq(sent, 2, "calls sent")
  end)
  Mesh.reset(); ServiceAuth.reset()
end)

T.test("H-45 the admin console runs a function's own guards", function()
  local app = make_app({ ["ui/api/jobs.lynl"] = [[
-- @admin({ label = 'Purge' })
-- @permission('data.purge')
function admin_purge()
  return 'purged'
end
]] })
  users_table()
  add_user(2, "editor", "editpw")
  app:admin({ ability = "console" })
  local role = Permissions.save_role({ name = "Console", permissions = { "console" } })
  Permissions.assign_role_to_user(2, role)
  local t = AppTester.new(app)
  t:post("/_lyn/admin/api/login", { email = "u2@t.io", password = "editpw" }, AH):assert_ok()
  local res = t:post("/_lyn/admin/api/invoke", { id = "admin_rpc:ui.api.jobs.admin_purge", args = {} }, AH)
  T.eq(res.status, 403)
  T.ok(not res.body:find("purged", 1, true))
end)

T.test("H-45 a path has one spelling for middleware and router", function()
  local app = make_app({ ["public/reports/q1.txt"] = "numbers" })
  app:use(function(req, next_fn)
    if req.path == "/api/limited" or req.path:sub(1, 9) == "/reports/" then return Response.text("closed", 403) end
    return next_fn(req)
  end)
  local t = AppTester.new(app)
  for _, p in ipairs({ "/api/limited", "/api/limited/", "/api/limited//", "/api/limited/?x=1", "/reports/q1.txt" }) do
    T.eq(t:get(p).status, 403, p)
  end
  for _, p in ipairs({ "/api/limited%0A", "/api/limited%20", "/api/limited%2F", "//api/limited", "/%61pi/limited", "//reports/q1.txt", "/./reports/q1.txt" }) do
    local s = t:get(p).status
    T.ok(s == 404 or s == 403, p .. " gave " .. s)
  end
end)

T.test("H-36 the regex rule doesn't backtrack over long input", function()
  local V = require("lyn.validation.validator")
  local seconds = cost(function()
    for _, rule in ipairs({ "regex:/[a-z]+\\d/", "regex:/^[^@]+@[^@]+\\.[^@]+$/" }) do
      T.err(function() V.validate({ a = "a@" .. ("a"):rep(30000) .. ("."):rep(30000) .. "@" }, { a = rule }) end)
    end
  end)
  T.ok(seconds < 1, "took " .. seconds .. " s")
  T.eq(V.validate({ a = "ab1" }, { a = "regex:/^[a-z]+\\d$/" }).a, "ab1")
end)

T.test("H-53 an open live stream ends when its visitor signs out or loses the right to it", function()
  local app = make_app()
  users_table()
  add_user(1, "member")
  Lyn.Live.channel("user:{id}", function(user, p) return user ~= nil and tostring(user.id) == tostring(p.id) end)
  local t = AppTester.new(app)
  local cookie = tostring(t:get("/api/login"):header("Set-Cookie") or ""):match("^[^;]+")
  if not cookie then
    for k, v in pairs(t.cookies or {}) do cookie = k .. "=" .. tostring(v) end
  end
  local srv, port = serve(app)
  local fd = dial(port)
  send(fd, "GET /_lyn/live?channels=user:1 HTTP/1.1\r\nHost: localhost\r\nAccept: text/event-stream\r\nCookie: " .. cookie .. "\r\n\r\n")
  T.contains(tostring(answer(srv, fd)), "200 OK")
  local function later() -- 20 seconds pass
    for _, cl in pairs(srv.live_sse_clients) do
      cl.last_ping_ms = cl.last_ping_ms - 20000
      if cl.checked_ms then cl.checked_ms = cl.checked_ms - 20000 end
    end
    srv:step(5)
    return next(srv.live_sse_clients) ~= nil
  end
  T.eq(later(), true, "open while signed in")
  Db.execute("DELETE FROM users WHERE id = 1")
  local still = later()
  ffi.C.close(fd)
  srv:stop()
  T.eq(still, false, "open after the account is gone")
end)

-- Every guard on every kind of target. `%s` is the guard annotation; each target says "REACHED" when it runs.
local MATRIX = {
  ["ui/pages/index.lynl"] = "-- @route('/')\nfunction HomePage()\n  return (<div>home</div>)\nend\n",
  ["ui/pages/guarded.lynl"] = [[
%s
function GuardedPage()
  return (<div>REACHED</div>)
end
]],
  ["ui/pages/part.lynl"] = [[
%s
function Part()
  return (<b>REACHED</b>)
end

-- @route('/part')
function PartPage()
  return (<div>page <Part /></div>)
end
]],
  ["ui/pages/first.lynl"] = [[
%s
function first_value()
  return "REACHED"
end

-- @route('/live')
function LivePage()
  local v = live(first_value())
  return (<div>{v}</div>)
end
]],
  ["ui/api/matrix.lynl"] = [[
%s
-- @route('GET', '/api/guarded')
function guarded_endpoint()
  return "REACHED"
end

%s
-- @admin({ label = 'Run' })
function admin_run()
  return "REACHED"
end
]],
}

T.test("H-45 every guard refuses on every target: page, part of a page, endpoint, RPC, batch, console", function()
  for _, g in ipairs({
    { "-- @auth", guest = true },
    { "-- @auth('boss')" },
    { "-- @permission('boss')" },
    { "-- @middleware('closed')", part = false },
    { "-- @rate_limit(1, 60)", part = false, limit = true },
  }) do
    local files = {}
    for path, text in pairs(MATRIX) do files[path] = text:gsub("%%s", function() return g[1] end) end
    if g.part == false then files["ui/pages/part.lynl"] = nil end
    local app = make_app(files)
    users_table()
    add_user(1, "member")
    add_user(2, "editor", "editpw")
    Permissions.assign_role_to_user(2, Permissions.save_role({ name = "Console", permissions = { "console" } }))
    app:admin({ ability = "console" })
    require("lyn.http.attributes").register_middleware("closed", function() return Response.text("closed", 403) end)
    local rpc = { ["X-Lyn-Rpc"] = "1" }
    local id = "ui.pages.first.first_value"
    local targets = {
      page = function(t) return t:get("/guarded") end,
      endpoint = function(t) return t:get("/api/guarded") end,
      rpc = function(t) return t:post("/_lyn/rpc", { fn = id, args = {} }, rpc) end,
      batch = function(t) return t:post("/_lyn/rpc", { batch = { { fn = id, args = {} } } }, rpc) end,
    }
    if g.part ~= false then targets.part = function(t) return t:get("/part") end end
    if not g.guest then
      targets.console = function(t)
        return t:post("/_lyn/admin/api/invoke", { id = "admin_rpc:ui.api.matrix.admin_run", args = {} }, AH)
      end
    end
    for name, hit in pairs(targets) do
      require("lyn.auth.rate_limiter").reset()
      local t = AppTester.new(app)
      t:get("/")
      if name == "console" then
        t:post("/_lyn/admin/api/login", { email = "u2@t.io", password = "editpw" }, AH):assert_ok()
      elseif not g.guest then
        t:get("/api/login")
      end
      if g.limit then T.contains(hit(t).body, "REACHED", name .. " within the limit") end
      local res = hit(t)
      T.ok(not tostring(res.body):find("REACHED", 1, true), g[1] .. " did nothing on: " .. name)
      T.ok(res.status ~= 500 and res.status ~= 404, g[1] .. " on " .. name .. " gave " .. res.status)
    end
    -- What a page calls itself while rendering runs: the page's own guard decides (the same in every Lyn port)
    local t = AppTester.new(app)
    T.contains(t:get("/live").body, "REACHED")
  end
end)

T.test("H-45 a guard on a layout or the 404 page, where it can't work, is an error", function()
  for _, case in ipairs({
    { "ui/pages/Layout.lynl", "-- @auth\nfunction Layout(children)\n  return (<main>{children}</main>)\nend\n", "@auth has no effect on Layout" },
    { "ui/pages/Layout.lynl", "-- @rate_limit(1, 60)\nfunction Layout(children)\n  return (<main>{children}</main>)\nend\n", "@rate_limit has no effect on Layout" },
    { "ui/pages/NotFound.lynl", "-- @middleware('x')\nfunction NotFound()\n  return (<i>no</i>)\nend\n", "@middleware has no effect on NotFound" },
    { "ui/pages/NotFound.lynl", "-- @rate_limit(1, 60)\nfunction NotFound()\n  return (<i>no</i>)\nend\n", "@rate_limit has no effect on NotFound" },
  }) do
    local _, dir = make_app({ [case[1]] = case[2] })
    local problems = Lyn.Project.from_config(fs.join(dir, "lyn.json")):check()
    T.eq(#problems, 1, case[3])
    T.contains(tostring(problems[1]), case[3])
  end
  -- @permission on a layout hides the page in it, title included
  local app = make_app({
    ["ui/pages/Layout.lynl"] = "-- @permission('staff')\nfunction Layout(children)\n  return (<main>{children}</main>)\nend\n",
    ["ui/pages/index.lynl"] = "-- @route('/')\nfunction HomePage()\n  Page.title('Merger with Acme')\n  return (<div>body</div>)\nend\n",
  })
  local body = AppTester.new(app):get("/").body
  T.ok(not body:find("Merger", 1, true), "the title of a hidden page")
  T.ok(not body:find("<div>body", 1, true))
end)

T.test("H-45 the guard for all server functions also decides about console calls", function()
  local app = make_app({ ["ui/api/jobs.lynl"] = "-- @admin({ label = 'Run' })\nfunction admin_run()\n  return 'REACHED'\nend\n" })
  users_table()
  add_user(1, "admin", "rootpw")
  Permissions.assign_role_to_user(1, Permissions.save_role({ name = "Console", permissions = { "console" } }))
  app:admin({ ability = "console" })
  local seen
  require("lyn.runtime.server_registry").configure({ guard = function(fqn) seen = fqn; return false end })
  local t = AppTester.new(app)
  t:post("/_lyn/admin/api/login", { email = "u1@t.io", password = "rootpw" }, AH):assert_ok()
  local res = t:post("/_lyn/admin/api/invoke", { id = "admin_rpc:ui.api.jobs.admin_run", args = {} }, AH)
  T.eq(res.status, 403)
  T.eq(seen, "ui.api.jobs.admin_run")
end)

T.test("H-53 a login or impersonation at startup signs no visitor in", function()
  for _, start in ipairs({
    function() Auth.login(1) end,
    function() Auth.impersonate(1) end,
    function() Auth.set_propagated_user({ id = 1 }) end,
  }) do
    local app = make_app()
    users_table()
    add_user(1, "admin")
    start()
    T.eq(AppTester.new(app):get("/api/me"):json().id, "guest")
    T.eq(AppTester.new(app):get("/api/me"):json().id, "guest", "second visitor")
  end
end)

T.test("H-48 a guard on a function nothing outside can reach is an error", function()
  local page = [[

function load_salaries()
  return "x"
end

-- @route('/')
function HomePage()
  local v = %s
  return (<button onClick={function() %s end}>{v}</button>)
end
]]
  local function problems(head, init, click)
    local _, dir = make_app({ ["ui/pages/index.lynl"] = head .. page:format(init, click) })
    return Lyn.Project.from_config(fs.join(dir, "lyn.json")):check()
  end
  for _, guard in ipairs({ "-- @auth", "-- @permission('pay')", "-- @rate_limit(1, 60)", "-- @middleware('m')" }) do
    local found = problems(guard, "load_salaries()", "print(1)")
    T.eq(#found, 1, guard)
    T.contains(tostring(found[1]), "no effect on load_salaries()")
    T.eq(#problems(guard, "state('')", "v = load_salaries()"), 0, guard .. " on an RPC")
    T.eq(#problems(guard .. "\n-- @admin({ label = 'x' })", "state('')", "v = 'y'"), 0, guard .. " on an admin function")
  end
  T.eq(#problems("-- Loads them.", "load_salaries()", "print(1)"), 0)
end)

T.test("H-47 a permission rule added while a request is handled ends with the request", function()
  local app = make_app({
    ["ui/api/perm.lynl"] = [[
local Permissions = require("lyn.permissions")

-- @route('GET', '/api/raise')
function api_raise()
  Permissions.grant("pay", function() return true end)
  Permissions.resolve_using(function() return { "reports" } end)
  return { pay = Permissions.allowed("pay"), reports = Permissions.allowed("reports") }
end

-- @route('GET', '/api/has')
function api_has()
  return { pay = Permissions.allowed("pay"), reports = Permissions.allowed("reports"), boot = Permissions.allowed("boot") }
end
]],
  })
  users_table()
  add_user(1, "member")
  Permissions.grant("boot", function() return true end)
  local first, second = AppTester.new(app), AppTester.new(app)
  first:get("/api/login")
  second:get("/api/login")
  local own = first:get("/api/raise"):json()
  T.eq(own.pay, true)
  T.eq(own.reports, true)
  local other = second:get("/api/has"):json()
  T.eq(other.pay, false, "a rule from another visitor's request")
  T.eq(other.reports, false, "a resolver from another visitor's request")
  T.eq(other.boot, true, "a rule from startup")
end)

T.test("H-47 permission rules in bootstrap.lua hold for the process, whoever triggers the start", function()
  local dir = select(2, make_app({ ["bootstrap.lua"] = [[
require("lyn.permissions").grant("boot", function() return true end)
]] }))
  local project = Lyn.Project.from_config(fs.join(dir, "lyn.json"))
  if not project.bootstrap_file then project.bootstrap_file = fs.join(dir, "bootstrap.lua") end
  Permissions.for_request(function() project:boot() end)
  T.eq(Permissions.allowed("boot", { id = 1 }), true)
end)
