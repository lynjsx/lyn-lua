-- Regression tests for the common hardening baseline (H-01..H-35) and the CI bug classes (B1-B4).
-- Each test is named after the item it covers; see feedback/hardening-baseline.md.
local T = require("harness")
local Lyn = require("lyn")
local ffi = require("ffi")
local bit = require("bit")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local crypto = require("lyn.util.crypto")
local Env = require("lyn.config.env")
local Request = require("lyn.http.request")
local Response = require("lyn.http.response")
local Security = require("lyn.http.security")
local Signing = require("lyn.auth.signing")
local Outbound = require("lyn.http.outbound")
local ChildProcess = require("lyn.util.child_process")
local UploadedFile = require("lyn.http.uploaded_file")
local Db = Lyn.Db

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

local function mode_of(path)
  local st = fs.stat(path)
  return st and bit.band(st.mode, 0x1FF) or nil
end

local APP_FILES = {
  ["lyn.json"] = [[{ "name": "hardening", "sources": ["ui"], "public": "public", "cache": ".lyn-cache", "navigation": "spa" }]],
  ["public/.env"] = "SECRET=1\n",
  ["public/.git/config"] = "[core]\n",
  ["public/.well-known/security.txt"] = "Contact: mailto:security@example.test\n",
  ["public/ok.txt"] = "ok\n",
  ["ui/api/ep.lynl"] = [[
local Response = require("lyn.http.response")

-- @route('POST', '/api/note')
function api_note(text)
  return { reached = true, got = text }
end

-- @csrf(false)
-- @route('POST', '/api/public')
function api_public(text)
  return { reached = true }
end

-- @middleware('not_registered_auth')
-- @route('GET', '/api/mw')
function api_mw()
  return { reached = true }
end

-- @route('GET', '/api/go')
function api_go(next)
  return Response.redirect(next)
end

-- @route('GET', '/api/boom')
function api_boom()
  error("secret-internal-detail")
end
]],
  ["ui/actions.lynl"] = [[
-- @param n int
function add_one(n)
  return n + 1
end

-- @rate_limit(1, 60)
function limited_a()
  return "a"
end

-- @rate_limit(1, 60)
function limited_b()
  return "b"
end

-- @route('/actions')
function ActionsPage()
  local v = state("")
  return (<button onClick={function() v = limited_a() .. limited_b() end}>{v}</button>)
end
]],
  ["ui/pages/index.lynl"] = [[
-- @route('/')
function HomePage(next)
  if next and next ~= "" then Page.redirect(next) end
  return (<div>home</div>)
end
]],
}

local function make_app(opts)
  Lyn.reset_all()
  local dir = fs.mkdtemp("lyn-hardening")
  for rel, content in pairs(APP_FILES) do
    fs.mkdir_p(fs.dirname(fs.join(dir, rel)))
    fs.write_file(fs.join(dir, rel), content)
  end
  local app = Lyn.App.new(Lyn.Project.from_config(fs.join(dir, "lyn.json")), opts)
  return app, dir
end

local function req(app, method, uri, headers, body, peer)
  headers = headers or {}
  if headers.Host == nil then headers.Host = "app.example" end
  return app:handle(Request.new({
    method = method, uri = uri, headers = headers, body = body or "",
    ip = peer or "203.0.113.9", raw_peer = peer or "203.0.113.9",
  }))
end

local function rpc(app, fn, args, peer)
  -- server functions become RPCs when a client component calls them; expose the test ones directly
  app.project:refresh()
  local sym = Lyn.ServerRegistry.get_symbol(fn)
  if sym then Lyn.ServerRegistry.expose_rpc(sym.fqn) end
  return req(app, "POST", "/_lyn/rpc", {
    ["Content-Type"] = "application/json", ["X-Lyn-Rpc"] = "1",
    Origin = "http://app.example", ["Sec-Fetch-Site"] = "same-origin",
  }, json.encode({ fn = fn, args = args or json.array({}) }), peer)
end

-- ---------------------------------------------------------------------------------------------------------------
-- A. Dev tooling and environment
-- ---------------------------------------------------------------------------------------------------------------

T.test("H-01 HMR endpoint answers loopback peers only (raw socket peer, never X-Forwarded-For)", function()
  local app = make_app()
  app:hot()
  T.eq(req(app, "GET", "/_lyn/hmr", { Host = "localhost:8000" }, "", "127.0.0.1").status, 200)
  T.eq(req(app, "GET", "/_lyn/hmr", { Host = "localhost:8000" }, "", "192.168.1.20").status, 403)
  T.eq(req(app, "GET", "/_lyn/hmr", { Host = "localhost:8000", ["X-Forwarded-For"] = "127.0.0.1" }, "", "192.168.1.20").status, 403)
end)

T.test("H-02 unexpected errors are logged server-side and the production body says nothing", function()
  local app = make_app()
  local logged = {}
  local real_stderr = io.stderr
  io.stderr = { write = function(_, s) logged[#logged + 1] = s end }
  local ok, res = pcall(req, app, "GET", "/api/boom")
  io.stderr = real_stderr
  T.ok(ok, tostring(res))
  T.eq(res.status, 500)
  T.ok(not res.body:find("secret-internal-detail", 1, true), "error detail leaked into the 500 body")
  T.contains(table.concat(logged), "secret-internal-detail")
end)

T.test("H-03 production refuses to boot or sign without a 32-byte APP_KEY", function()
  with_env({ LYN_ENV = "production", APP_KEY = false, LYN_APP_KEY = false }, function()
    T.err(function() Signing.base_key() end, "APP_KEY is not set")
    T.err(function() Lyn.App.new(Lyn.Project.new(fs.mkdtemp("lyn-h03"))) end, "APP_KEY")
    T.err(function() Lyn.Auth.issue_token(1) end, "APP_KEY")
  end)
  with_env({ LYN_ENV = "production", APP_KEY = string.rep("k", 16) }, function()
    T.err(function() Lyn.Auth.issue_token(1) end, "at least 32 bytes")
  end)
  with_env({ LYN_ENV = "production", APP_KEY = string.rep("k", 32) }, function()
    T.ok(Lyn.Auth.issue_token(1))
  end)
  with_env({ LYN_ENV = false, APP_KEY = false, LYN_APP_KEY = false }, function()
    -- dev: one random key per process, so tokens verify across modules and calls
    local tok = Lyn.Auth.issue_token(7)
    T.eq(Lyn.Auth.verify_token(tok).sub, 7)
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- B. HTTP layer
-- ---------------------------------------------------------------------------------------------------------------

T.test("H-05 COOP by default; HSTS only when opted in and the request is HTTPS from a trusted proxy", function()
  local app = make_app()
  local res = req(app, "GET", "/", { ["X-Forwarded-Proto"] = "https" })
  T.eq(res:header("Cross-Origin-Opener-Policy"), "same-origin")
  T.eq(res:header("Strict-Transport-Security"), nil)
  local app2 = make_app({ hsts = true, trusted_proxies = { "10.0.0.0/8" } })
  T.eq(req(app2, "GET", "/", { ["X-Forwarded-Proto"] = "https" }, "", "203.0.113.9"):header("Strict-Transport-Security"), nil)
  T.contains(req(app2, "GET", "/", { ["X-Forwarded-Proto"] = "https" }, "", "10.1.2.3"):header("Strict-Transport-Security"), "max-age=")
  T.eq(req(app2, "GET", "/", {}, "", "10.1.2.3"):header("Strict-Transport-Security"), nil)
end)

T.test("H-06 body limits: 413 for big forms and JSON, multipart part cap", function()
  local app = make_app({ max_body_bytes = 64 * 1024, max_json_bytes = 1024 })
  local same = { Origin = "http://app.example", ["Sec-Fetch-Site"] = "same-origin" }
  same["Content-Type"] = "application/x-www-form-urlencoded"
  T.eq(req(app, "POST", "/api/note", same, "text=" .. string.rep("a", 70 * 1024)).status, 413)
  T.eq(req(app, "POST", "/api/note", same, "text=ok").status, 200)
  same["Content-Type"] = "application/json"
  T.eq(req(app, "POST", "/api/note", same, json.encode({ text = string.rep("a", 2000) })).status, 413)
  local parts = {}
  for i = 1, UploadedFile.MAX_PARTS + 1 do
    parts[#parts + 1] = "--B\r\nContent-Disposition: form-data; name=\"f" .. i .. "\"\r\n\r\nx\r\n"
  end
  same["Content-Type"] = "multipart/form-data; boundary=B"
  T.eq(req(app, "POST", "/api/note", same, table.concat(parts) .. "--B--\r\n").status, 413)
end)

pcall(ffi.cdef, [[
  int connect(int sockfd, const void *addr, uint32_t addrlen);
  int socket(int domain, int type, int protocol);
  long send(int sockfd, const void *buf, size_t len, int flags);
  long recv(int sockfd, void *buf, size_t len, int flags);
  int close(int fd);
]])

T.test("H-06 dev server answers 413 from Content-Length before reading the body", function()
  local app = make_app()
  local DevServer = require("lyn.http.dev_server")
  local srv = DevServer.new(app, { host = "127.0.0.1", port = 0, quiet = true })
  local port = srv:bind()
  local is_osx = jit.os == "OSX"
  local fd = ffi.C.socket(2, 1, 0)
  T.ok(fd >= 0)
  local addr
  if is_osx then
    addr = ffi.new("struct lyn_sockaddr_in_osx")
    addr.sin_len = ffi.sizeof(addr)
  else
    addr = ffi.new("struct lyn_sockaddr_in_linux")
  end
  addr.sin_family = 2
  addr.sin_port = bit.rshift(bit.bswap(port), 16)
  addr.sin_addr.s_addr = ffi.C.inet_addr("127.0.0.1")
  T.eq(ffi.C.connect(fd, addr, ffi.sizeof(addr)), 0)
  local head = "POST /api/note HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/x-www-form-urlencoded\r\n"
    .. "Content-Length: 50000000\r\n\r\n"
  ffi.C.send(fd, head, #head, 0)
  for _ = 1, 20 do srv:step(10) end
  local pfd = ffi.new("struct lyn_pollfd[1]")
  pfd[0].fd = fd
  pfd[0].events = 1
  T.ok(ffi.C.poll(pfd, 1, 2000) > 0, "no answer from the dev server")
  local buf = ffi.new("uint8_t[4096]")
  local n = tonumber(ffi.C.recv(fd, buf, 4096, 0))
  ffi.C.close(fd)
  srv:stop()
  T.ok(n and n > 0)
  T.contains(ffi.string(buf, n), "413")
end)

T.test("H-07 endpoints refuse cross-site state changes; same-origin, Bearer-only, tokens and @csrf(false) pass", function()
  local app = make_app()
  local form = "application/x-www-form-urlencoded"
  local r1 = req(app, "POST", "/api/note", { ["Content-Type"] = form, ["Sec-Fetch-Site"] = "cross-site", Origin = "https://evil.example" }, "text=pwned")
  T.eq(r1.status, 403)
  T.ok(not r1.body:find("reached", 1, true))
  T.eq(req(app, "POST", "/api/note", { ["Content-Type"] = "text/plain", Origin = "https://evil.example" }, "x").status, 403)
  T.eq(req(app, "POST", "/api/note", { ["Content-Type"] = form, Referer = "https://evil.example/page" }, "text=x").status, 403)
  T.eq(req(app, "POST", "/api/note", { ["Content-Type"] = form, Origin = "null" }, "text=x").status, 403)
  T.eq(req(app, "POST", "/api/note", { ["Content-Type"] = form, ["Sec-Fetch-Site"] = "same-site", Origin = "https://sub.app.example" }, "text=x").status, 403)
  -- allowed
  T.eq(req(app, "POST", "/api/note", { ["Content-Type"] = form, ["Sec-Fetch-Site"] = "same-origin", Origin = "http://app.example" }, "text=ok").status, 200)
  T.eq(req(app, "POST", "/api/note", { ["Content-Type"] = form }, "text=ok").status, 200) -- non-browser client
  T.eq(req(app, "POST", "/api/note", { ["Content-Type"] = form, Origin = "https://evil.example", Authorization = "Bearer abc" }, "text=ok").status, 200)
  T.eq(req(app, "POST", "/api/note", { ["Content-Type"] = form, Origin = "https://evil.example", Authorization = "Bearer abc", Cookie = "lyn_session=x" }, "text=ok").status, 403)
  T.eq(req(app, "POST", "/api/public", { ["Content-Type"] = form, ["Sec-Fetch-Site"] = "cross-site", Origin = "https://evil.example" }, "text=ok").status, 200)
  local app2 = make_app({ allowed_origins = { "https://partner.example" } })
  T.eq(req(app2, "POST", "/api/note", { ["Content-Type"] = form, ["Sec-Fetch-Site"] = "cross-site", Origin = "https://partner.example" }, "text=ok").status, 200)
end)

T.test("H-08 no CR/LF/NUL in headers on the wire; cookie names and values are validated", function()
  local wire = Response.new(200, { Location = "/a\0b\r\nX-Evil: 1", ["Bad Name"] = "x" }, ""):to_http_bytes()
  T.ok(not wire:find("%z"), "NUL on the wire")
  T.ok(not wire:find("\r\nX-Evil", 1, true), "header injection")
  T.ok(not wire:find("Bad Name", 1, true), "invalid header name written")
  T.err(function() Response.new(200, {}, ""):with_cookie("a", "1; Domain=evil.example") end, "Invalid cookie value")
  T.err(function() Response.new(200, {}, ""):with_cookie("a b", "1") end, "Invalid cookie name")
end)

T.test("H-09 redirects stay on the site unless redirect_external or an allow-listed host", function()
  for _, bad in ipairs({ "https://evil.example/x", "//evil.example", "/\\evil.example", "/a\tb", "javascript:alert(1)",
    "/\t/evil.example", "/\n/evil.example", "/\r\n/evil.example", "\t//evil.example", "/\t\\evil.example", "/x\\y", "\\\\evil.example", " //evil.example", "",
    "\1//evil.example", "\0//evil.example", "/\0/evil.example", "http:/evil.example", "http:evil.example", "https:\\\\evil.example", "HTTPS://evil.example",
    "/\127/evil.example", "data:text/html,x", "evil.example" }) do
    T.eq(Response.redirect(bad):header("Location"), "/", bad)
  end
  T.eq(Response.redirect("/dashboard?x=1"):header("Location"), "/dashboard?x=1")
  T.eq(Response.redirect_external("https://pay.example/c"):header("Location"), "https://pay.example/c")
  T.err(function() Response.redirect_external("javascript:alert(1)") end, "absolute http")
  T.err(function() Response.redirect_external("https://u:p@evil.example/") end, "credentials")
  Security.allow_redirect_hosts({ "pay.example" })
  T.eq(Response.redirect("https://pay.example/c"):header("Location"), "https://pay.example/c")
  Security.reset()
  local app = make_app()
  T.eq(req(app, "GET", "/api/go?next=https://evil.example/x"):header("Location"), "/")
  T.eq(req(app, "GET", "/?next=//evil.example"):header("Location"), "/")
  for _, next_url in ipairs({ "/%09/evil.example", "/%0a/evil.example", "/%0D%0A/evil.example", "/%5Cevil.example", "/%09%5Cevil.example", "%09//evil.example" }) do
    T.eq(req(app, "GET", "/api/go?next=" .. next_url):header("Location"), "/", next_url)
    T.eq(req(app, "GET", "/?next=" .. next_url):header("Location"), "/", next_url)
  end
  T.eq(req(app, "GET", "/?next=/inside"):header("Location"), "/inside")
end)

T.test("H-10 static files: dotfiles and dot-directories are not served, /.well-known/ is", function()
  local app = make_app()
  T.eq(req(app, "GET", "/.env").status, 404)
  T.eq(req(app, "GET", "/.git/config").status, 404)
  T.eq(req(app, "GET", "/ok.txt").status, 200)
  T.eq(req(app, "GET", "/.well-known/security.txt").status, 200)
  T.eq(req(app, "GET", "/%2e%2e/lyn.json").status, 404)
end)

T.test("H-11 Secure cookie in production / on HTTPS; no session per cookieless page view; bounded memory store", function()
  local app = make_app()
  local function login_cookie(headers, peer)
    local Session = Lyn.Session
    Session.start_from_request(Request.new({ headers = headers, raw_peer = peer or "203.0.113.9" }))
    Session.put("x", 1)
    local res = Session.attach_cookie(Response.text("ok"), Request.new({ headers = headers, raw_peer = peer or "203.0.113.9" }))
    return res.cookies[1] or ""
  end
  T.ok(not login_cookie({}):find("Secure", 1, true))
  T.ok(not login_cookie({ ["X-Forwarded-Proto"] = "https" }):find("Secure", 1, true), "X-Forwarded-Proto from an untrusted peer")
  Request.trust_proxies({ "10.0.0.1" })
  T.contains(login_cookie({ ["X-Forwarded-Proto"] = "https" }, "10.0.0.1"), "Secure")
  Security.reset()
  with_env({ LYN_ENV = "production", APP_KEY = string.rep("p", 32) }, function()
    T.contains(login_cookie({}), "Secure")
  end)
  Lyn.Session.reset()
  for _ = 1, 50 do req(app, "GET", "/") end
  T.eq(Lyn.Session.memory_size(), 0, "cookieless page views created sessions")
  Lyn.Session.configure({ max_memory_sessions = 10 })
  for _ = 1, 30 do login_cookie({}) end
  T.ok(Lyn.Session.memory_size() <= 10, "memory store not capped: " .. Lyn.Session.memory_size())
  Lyn.Session.reset()
end)

T.test("H-12 client IP: rightmost untrusted X-Forwarded-For entry, CIDR proxies, proto only from proxies", function()
  Security.reset()
  T.eq(Request.new({ headers = { ["X-Forwarded-For"] = "1.2.3.4" }, raw_peer = "203.0.113.9" }).ip, "203.0.113.9")
  Request.trust_proxies({ "10.0.0.0/8", "::1" })
  T.eq(Request.new({ headers = { ["X-Forwarded-For"] = "6.6.6.6, 198.51.100.7" }, raw_peer = "10.0.0.1" }).ip, "198.51.100.7")
  T.eq(Request.new({ headers = { ["X-Forwarded-For"] = "6.6.6.6, 198.51.100.7, 10.2.3.4" }, raw_peer = "10.9.9.9" }).ip, "198.51.100.7")
  T.eq(Request.new({ headers = { ["X-Forwarded-For"] = "198.51.100.7" }, raw_peer = "::1" }).ip, "198.51.100.7")
  T.ok(not Request.new({ headers = { ["X-Forwarded-Proto"] = "https" }, raw_peer = "203.0.113.9" }):is_https())
  T.ok(Request.new({ headers = { ["X-Forwarded-Proto"] = "https" }, raw_peer = "10.0.0.1" }):is_https())
  T.err(function() Request.trust_proxies({ "not-an-ip" }) end, "Invalid trusted proxy")
  Security.reset()
end)

-- ---------------------------------------------------------------------------------------------------------------
-- C. Auth and access control
-- ---------------------------------------------------------------------------------------------------------------

T.test("H-13 unknown @middleware fails closed; each rate-limited RPC has its own bucket", function()
  local app = make_app()
  local res = req(app, "GET", "/api/mw")
  T.ok(res.status >= 500, "unknown middleware ran the handler: " .. res.status)
  T.ok(not res.body:find("reached", 1, true))
  T.eq(rpc(app, "limited_a").status, 200)
  T.eq(rpc(app, "limited_b").status, 200, "limited_b shared limited_a's bucket")
  T.eq(rpc(app, "limited_a").status, 429)
end)

T.test("H-14 rate-limit buckets are evicted (memory and files)", function()
  local RL = Lyn.RateLimiter
  RL.reset()
  local now = 1000
  RL.use_clock(function() return now end)
  for i = 1, RL.MAX_MEMORY_BUCKETS + 50 do RL.hit("k" .. i, 10) end
  now = now + 20
  RL.hit("fresh", 10)
  T.ok(RL.memory_size() <= 2, "expired buckets kept: " .. RL.memory_size())
  local dir = fs.mkdtemp("lyn-rl")
  RL.use_directory(dir)
  for i = 1, 5 do RL.hit("f" .. i, 10) end
  T.ok(#fs.list_dir(dir) >= 5)
  T.eq(mode_of(dir), 0x1C0)
  now = now + 100
  RL.sweep(now)
  T.eq(#fs.list_dir(dir), 0, "expired bucket files kept: " .. table.concat(fs.list_dir(dir), ","))
  RL.reset()
  fs.rm_rf(dir)
end)

T.test("H-15 PBKDF2 at 600k, bounded stored parameters, legacy hashes verify and are flagged for rehash", function()
  T.eq(crypto.DEFAULT_PBKDF2_ITERS, 600000)
  local h = crypto.password_hash("pw")
  T.contains(h, "$600000$")
  T.ok(crypto.password_verify("pw", h))
  T.ok(not crypto.password_verify("px", h))
  local legacy = crypto.password_hash("pw", 20000)
  T.ok(crypto.password_verify("pw", legacy))
  T.ok(crypto.password_needs_rehash(legacy, 600000))
  local huge = legacy:gsub("%$20000%$", "$" .. (crypto.MAX_PBKDF2_ITERS + 1) .. "$")
  T.ok(not crypto.password_verify("pw", huge), "unbounded iteration count accepted")
  -- native and pure-Lua PBKDF2 agree (RFC 7914 test vector)
  T.eq(crypto.to_hex(crypto.pbkdf2_sha256("passwd", "salt", 1, 16)), "55ac046e56e3089fec1691c22544b605")
  T.eq(crypto.to_hex(crypto.pbkdf2_sha256_lua("passwd", "salt", 1, 16)), "55ac046e56e3089fec1691c22544b605")
end)

T.test("H-17 signed tokens are purpose-bound: API, Live, OAuth state, session and storage URL keys differ", function()
  Lyn.reset_all()
  with_env({ APP_KEY = string.rep("z", 32) }, function()
    local live = Lyn.Live.sign_token({ "board:1" }, 300)
    T.eq(Lyn.Auth.verify_token(live), nil)
    local api = Lyn.Auth.issue_token(1, { claims = { channels = { "private:admin" } } })
    T.eq(Lyn.Live.verify_token(api), nil)
    T.eq(Lyn.Auth.verify_token(api).sub, 1)
    T.ok(Lyn.Live.verify_token(live).channels)
    local forged = Signing.sign("oauth-state", { sub = 1, exp = os.time() + 60 })
    T.eq(Lyn.Auth.verify_token(forged), nil)
    T.ok(Signing.mac("session", "abc") ~= Signing.mac("storage-url", "abc"))
    -- caller-supplied claims can't change the purpose
    local tok = Lyn.Auth.issue_token(1, { claims = { pur = "live" } })
    T.eq(Lyn.Auth.verify_token(tok).pur, "api")
  end)
end)

T.test("H-18 service tokens cover method, path and body", function()
  local SA = Lyn.ServiceAuth
  SA.reset()
  SA.configure(string.rep("s", 32))
  local body = '{"fn":"x","args":[]}'
  local tok = SA.issue({ audience = "billing", method = "POST", path = "/_lyn/rpc", body = body })
  local function rq(b) return Request.new({ method = "POST", uri = "/_lyn/rpc", headers = { Authorization = "Bearer " .. tok }, body = b }) end
  T.ok(not SA.verify_request(rq('{"fn":"admin.drop","args":[]}'), { audience = "billing" }), "tampered body accepted")
  T.ok(SA.verify_request(rq(body), { audience = "billing" }))
  SA.reset()
end)

T.test("H-19 owner-less job channels are private; table events carry no filter values", function()
  Lyn.reset_all()
  Db.connect("sqlite::memory:")
  T.ok(not Lyn.Queue.can_view_job({ id = 1, owner_id = nil }, nil))
  T.ok(not Lyn.Queue.can_view_job({ id = 1, owner_id = "" }, { id = 5 }))
  T.ok(Lyn.Queue.can_view_job({ id = 1, owner_id = 5 }, { id = 5 }))
  Db.execute("CREATE TABLE notes (id INTEGER PRIMARY KEY, email TEXT, body TEXT)")
  Db.table("notes"):insert({ email = "ada@example.test", body = "x" })
  Lyn.Live.watch("notes")
  local seen = {}
  Lyn.Live.on_publish(function(ev) seen[#seen + 1] = ev end)
  Db.table("notes"):where("email", "ada@example.test"):update({ body = "y" })
  T.eq(#seen, 1)
  local encoded = json.encode(seen[1].payload)
  T.ok(not encoded:find("ada@example.test", 1, true), "filter value leaked: " .. encoded)
  T.contains(encoded, "email")
  Lyn.reset_all()
end)

T.test("H-20 OAuth state is bound to the session and single-use", function()
  Lyn.reset_all()
  local OAuth = Lyn.OAuth
  OAuth.github({ client_id = "cid", client_secret = "csec", redirect_uri = "https://app.test/cb" })
  OAuth.use_http_sender(function(_, url)
    if url:find("access_token", 1, true) then return { status = 200, body = '{"access_token":"t"}' } end
    if url:find("/emails", 1, true) then return { status = 200, body = '[{"email":"a@b.c","primary":true,"verified":true}]' } end
    return { status = 200, body = '{"id":1,"login":"a"}' }
  end)
  Lyn.Session.start_from_request(Request.new({}))
  local red = OAuth.redirect("github", Request.new({}))
  local cookie = red.cookies[1]:match("^_lyn_oauth_state=([^;]+)")
  local state = red:header("Location"):match("[?&]state=([^&]+)")
  local cb = Request.new({ uri = "/cb?code=c&state=" .. state, headers = { Cookie = "_lyn_oauth_state=" .. cookie } })
  local profile = OAuth.callback("github", cb)
  T.ok(profile and profile.email == "a@b.c")
  local again, err = OAuth.callback("github", cb)
  T.eq(again, nil, "state reused")
  T.contains(err, "session")
  -- another session presenting a valid state cookie is refused
  OAuth.redirect("github", Request.new({}))
  Lyn.Session.start_from_request(Request.new({}))
  local other, err2 = OAuth.callback("github", cb)
  T.eq(other, nil)
  T.ok(err2)
  T.eq(OAuth.forget_state(Response.text("x")).cookies[1]:match("Max%-Age=(%d+)"), "0")
  Lyn.reset_all()
end)

-- ---------------------------------------------------------------------------------------------------------------
-- D. Data
-- ---------------------------------------------------------------------------------------------------------------

T.test("H-21 guarded/fillable compare names trimmed and case-insensitively", function()
  Lyn.reset_all()
  Db.connect("sqlite::memory:")
  Db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, is_admin INTEGER DEFAULT 0, created_at TEXT, updated_at TEXT)")
  local User = Lyn.Model.define("User", { table = "users", guarded = { "id", "is_admin" } })
  local u = User.create({ name = "eve", IS_ADMIN = 1, [" is_admin "] = 1, ["is_admin\""] = 1 })
  T.eq(Db.select_one("SELECT is_admin FROM users WHERE id = ?", { u.id or u:get_key() }).is_admin, 0)
  local Post = Lyn.Model.define("Post", { table = "users", fillable = { "Name" } })
  T.ok(Post.new():is_fillable("name"))
  Lyn.reset_all()
end)

T.test("H-22 NUL bytes and non-AND/OR booleans are refused", function()
  Lyn.reset_all()
  Db.connect("sqlite::memory:")
  Db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")
  T.err(function() Db.table("t"):insert({ v = "nul\0byte" }) end, "NUL")
  T.err(function() Db.table("t"):where("v", "=", "x", "OR 1=1 --"):get() end, "Invalid where boolean")
  T.ok(Db.table("t"):where("v", "=", "x", "or"):get())
  Lyn.reset_all()
end)

T.test("H-23 unknown validation rules and bad rule arguments raise", function()
  local V = Lyn.Validator
  T.err(function() V.check({ a = "x" }, { a = "requird" }) end, "Unknown validation rule 'requird'")
  T.err(function() V.check({ a = "x" }, { a = "min:abc" }) end, "needs a number")
  T.err(function() V.check({ a = "x" }, { a = "between:1" }) end, "two numbers")
  local ok = V.check({ a = "100" }, { a = "integer|max:10" })
  T.ok(not ok, "numeric max compared the string length")
end)

T.test("H-24 RPC arguments are coerced to @param types; unknown and extra arguments are refused", function()
  local app = make_app()
  local r = rpc(app, "add_one", { "41" })
  T.eq(r.status, 200, r.body)
  T.eq(json.decode(r.body).result, 42)
  T.eq(rpc(app, "add_one", { "abc" }).status, 422)
  T.eq(rpc(app, "add_one", { 1, 2 }).status, 400)
  T.eq(rpc(app, "add_one", { n = 1, is_admin = true }).status, 400)
  T.eq(json.decode(rpc(app, "add_one", { n = 1 }).body).result, 2)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- E. Output
-- ---------------------------------------------------------------------------------------------------------------

T.test("H-27 state JSON escapes U+2028/U+2029 along with < > &", function()
  local out = json.encode({ s = "a\226\128\168b\226\128\169</script>" }, { hex_tag = true })
  T.ok(not out:find("\226\128\168", 1, true) and not out:find("\226\128\169", 1, true))
  T.contains(out, "\\u2028")
  T.contains(out, "\\u003c/script\\u003e")
end)

-- ---------------------------------------------------------------------------------------------------------------
-- F. Mail, uploads, storage, outbound
-- ---------------------------------------------------------------------------------------------------------------

local function fake_smtp(opts)
  opts = opts or {}
  local sent = {}
  local script = {}
  local function push(l) script[#script + 1] = l end
  push("220 hi")
  local stream = { tls = opts.tls }
  stream.write = function(data)
    sent[#sent + 1] = data
    local cmd = data:match("^(%u+)") or ""
    if cmd == "EHLO" then
      if opts.starttls then push("250-mx"); push("250 STARTTLS") else push("250 mx") end
    elseif cmd == "STARTTLS" then push("220 go")
    elseif cmd == "AUTH" then push("235 ok")
    elseif cmd == "MAIL" or cmd == "RCPT" then push("250 ok")
    elseif cmd == "DATA" then push("354 go")
    elseif cmd == "QUIT" then push("221 bye")
    elseif data:find("\r\n%.\r\n$") then push("250 queued") end
  end
  stream.read_line = function() return table.remove(script, 1) end
  if opts.starttls then stream.starttls = function() stream.did_tls = true; return true end end
  return stream, sent
end

T.test("H-28 SMTP: no AUTH over plain text to a remote host; STARTTLS is used when offered", function()
  local Transports = require("lyn.mail.transports")
  local msg = Lyn.Message.new():from("app@example.test"):to("u@example.test"):subject("s"):text("b")
  local s1 = fake_smtp()
  local t1 = Transports.SmtpTransport.new({ host = "smtp.example.test", username = "u", password = "p", stream_factory = function() return s1 end })
  T.err(function() t1:send(msg) end, "unencrypted")
  local s2, sent2 = fake_smtp({ starttls = true })
  local t2 = Transports.SmtpTransport.new({ host = "smtp.example.test", username = "u", password = "p", stream_factory = function() return s2 end })
  T.ok(t2:send(msg).ok)
  T.ok(s2.did_tls)
  T.contains(table.concat(sent2), "STARTTLS")
  local s3 = fake_smtp({ tls = true })
  T.ok(Transports.SmtpTransport.new({ host = "smtp.example.test", username = "u", password = "p", stream_factory = function() return s3 end }):send(msg).ok)
  local s4 = fake_smtp()
  T.err(function() Transports.SmtpTransport.new({ host = "smtp.example.test", require_tls = true, stream_factory = function() return s4 end }):send(msg) end, "require_tls")
  T.err(function() Lyn.Message.new():to("u@example.test> NOTIFY=NEVER") end, "Invalid email address")
  local bad = Lyn.Message.new():from("app@example.test"):to("u@example.test"):subject("s"):text("b")
  bad._to[1].email = "u@example.test> NOTIFY=NEVER" -- e.g. from an old queue payload: the transport checks again
  local s5 = fake_smtp({ tls = true })
  T.err(function() Transports.SmtpTransport.new({ host = "h", stream_factory = function() return s5 end }):send(bad) end, "Invalid SMTP address")
end)

T.test("H-29 uploads: extension from content, names sanitized", function()
  local png = UploadedFile.fake("photo.html", "\137PNG\r\n\26\n" .. string.rep("\0", 16), "text/html")
  T.eq(png:safe_extension(), "png")
  T.eq(UploadedFile.fake("x.png", "<html><script>alert(1)</script>"):safe_extension(), "bin")
  T.eq(UploadedFile.fake("x.svg", "<svg onload=alert(1)>"):safe_extension(), "bin")
  T.eq(UploadedFile.fake("notes.txt", "hello"):safe_extension(), "txt")
  T.eq(UploadedFile.fake("a.txt", "<script>x</script>"):safe_extension(), "bin")
  T.eq(UploadedFile.fake("d.pdf", "%PDF-1.7 ..."):safe_extension(), "pdf")
  T.eq(UploadedFile.sanitize_name("../../.ev\1il\r\n.txt"), "evil.txt")
  T.eq(UploadedFile.sanitize_name("..."), "upload.bin")
  T.eq(UploadedFile.sanitize_name("a\n/b\\c.txt"), "c.txt")
  -- A name of 400,000 characters costs no time: each of these took minutes when the time grew with its square
  local started = os.clock()
  for _, long in ipairs({ ("a"):rep(400000), ("."):rep(400000) .. "a", ("/"):rep(400000) .. "a", "a" .. (" "):rep(400000) .. "b" }) do
    local _, files = UploadedFile.parse_multipart("multipart/form-data; boundary=XX",
      '--XX\r\nContent-Disposition: form-data; name="f"; filename="' .. long .. '"\r\n\r\nx\r\n--XX--\r\n')
    T.ok(#files.f.name <= 200)
  end
  T.ok(os.clock() - started < 5, "long file names took " .. (os.clock() - started) .. " s")
  Lyn.Storage.reset()
  Lyn.Storage.fake("local")
  local rel = png:store("avatars")
  T.ok(rel:match("^avatars/%x+%.png$"), rel)
  T.eq(png:store("avatars", nil, "../../x.html"):match("[^/]+$"), "x.html")
  Lyn.Storage.reset()
end)

T.test("H-30 private files 0600 / dirs 0700; storage keys can't escape", function()
  local dir = fs.mkdtemp("lyn-h30")
  T.eq(mode_of(dir), 0x1C0)
  T.ok(fs.write_private(fs.join(dir, "sub", "s.json"), "{}"))
  T.eq(mode_of(fs.join(dir, "sub", "s.json")), 0x180)
  T.eq(mode_of(fs.join(dir, "sub")), 0x1C0)
  local LocalDisk = require("lyn.storage.local_disk")
  local disk = LocalDisk.new(fs.join(dir, "disk"))
  disk:put("a/b.txt", "x")
  T.eq(mode_of(fs.join(dir, "disk", "a", "b.txt")), 0x180)
  T.err(function() disk:put("../escape.txt", "x") end, "traversal")
  local S3 = require("lyn.storage.s3_disk")
  for _, k in ipairs({ "../tenant-b/x", "a/./b", "a//b", "a\\b", "a\0b", "" }) do
    T.err(function() S3.check_key(k) end, "Invalid storage key")
  end
  T.eq(S3.check_key("/photos/a.png"), "photos/a.png")
  -- session files
  Lyn.Session.reset()
  Lyn.Session.configure({ directory = fs.join(dir, "sessions") })
  Lyn.Session.start_from_request(Request.new({}))
  Lyn.Session.put("k", "v")
  Lyn.Session.attach_cookie(Response.text("x"), Request.new({}))
  local files = fs.list_dir(fs.join(dir, "sessions"))
  T.eq(#files, 1)
  T.eq(mode_of(fs.join(dir, "sessions", files[1])), 0x180)
  T.eq(mode_of(fs.join(dir, "sessions")), 0x1C0)
  Lyn.Session.reset()
  fs.rm_rf(dir)
end)

T.test("H-31 outbound: strict URLs, every resolved address checked, pinned, secrets off argv", function()
  Outbound.reset()
  for _, u in ipairs({ "http://evil@127.0.0.1/", "http://2130706433/", "http://127.1/", "http://0x7f000001/",
    "http://0177.0.0.1/", "http://[::ffff:127.0.0.1]/", "http://[::1]/", "http://[64:ff9b::a9fe:a9fe]/",
    "http://localhost/", "http://x.localhost/", "http://169.254.169.254/", "http://100.64.0.1/", "http://a\\@b/",
    "gopher://example.com/" }) do
    local p, e = Outbound.check_destination(u)
    T.eq(p, nil, "not blocked: " .. u)
    T.ok(e, u)
  end
  T.ok(not Outbound.is_private_ip("fcc.gov"), "hostnames starting with fc/fd are not IPv6 ranges")
  Outbound.use_resolver(function(host)
    if host == "rebind.example" then return { "93.184.216.34", "10.0.0.5" } end
    return { "93.184.216.34" }
  end)
  T.eq(Outbound.check_destination("https://rebind.example/"), nil, "a private address among the results")
  local p = Outbound.check_destination("https://api.example/x?y=1#frag")
  T.eq(p.addresses[1], "93.184.216.34")
  T.eq(p.path, "/x?y=1")
  -- real getaddrinfo (no network needed): literals and localhost
  T.eq(Outbound.resolve("203.0.113.5")[1], "203.0.113.5")
  Outbound.use_resolver(nil)
  local ok_lh, addrs = pcall(Outbound.resolve, "localhost")
  T.ok(ok_lh and #addrs >= 1, "getaddrinfo(localhost) failed: " .. tostring(addrs))
  for _, a in ipairs(addrs) do T.ok(Outbound.is_blocked_address(a), a) end
  -- the transport: a fake curl that reports its argv and its config file
  local bin = fs.mkdtemp("lyn-fake-curl")
  fs.write_file(fs.join(bin, "curl"), "#!/bin/sh\nprintf 'HTTP/1.1 200 OK\\r\\nX: y\\r\\n\\r\\n'\necho \"ARGV: $*\"\nls -l \"$3\"\ncat \"$3\"\n")
  fs.chmod(fs.join(bin, "curl"), 0x1ED)
  local old_path = fs.getenv("PATH")
  fs.setenv("PATH", bin .. ":" .. old_path)
  Outbound.reset()
  ChildProcess.reset()
  Outbound.use_resolver(function() return { "93.184.216.34" } end)
  local res, err = Outbound.post("https://api.example/hook", "secret-body", { headers = { Authorization = "Bearer s3cr3t" }, timeout = 5 })
  fs.setenv("PATH", old_path)
  Outbound.reset()
  ChildProcess.reset()
  fs.rm_rf(bin)
  T.ok(res, tostring(err))
  T.eq(res.status, 200)
  local argv = res.body:match("ARGV: ([^\n]*)")
  T.ok(argv and not argv:find("s3cr3t", 1, true) and not argv:find("api.example", 1, true), "secrets on argv: " .. tostring(argv))
  T.contains(res.body, "-rw-------")
  T.contains(res.body, 'header = "Authorization: Bearer s3cr3t"')
  T.contains(res.body, 'resolve = "api.example:443:93.184.216.34"')
  T.contains(res.body, "max-redirs = 0")
  T.contains(res.body, "connect-timeout")
end)

-- ---------------------------------------------------------------------------------------------------------------
-- G. Repo hygiene
-- ---------------------------------------------------------------------------------------------------------------

T.test("H-32/H-33/H-34 SECURITY.md, dependabot, .gitignore (repo and `lynlua new`)", function()
  local sec = fs.read_file(fs.join(T.root, "SECURITY.md")) or ""
  T.contains(sec, "Report a vulnerability")
  T.ok(not sec:find("@[%w%-]+%.%a%a", 1) or sec:find("mailto:", 1, true) == nil, "personal email in SECURITY.md")
  local dep = fs.read_file(fs.join(T.root, ".github", "dependabot.yml")) or ""
  T.contains(dep, '"npm"')
  T.contains(dep, '"github-actions"')
  local gi = fs.read_file(fs.join(T.root, ".gitignore")) or ""
  for _, pat in ipairs({ ".env", "*.pem", "*.key", "*.db", "/storage/", "coverage/" }) do T.contains(gi, pat) end
  local dir = fs.mkdtemp("lyn-scaffold")
  require("lyn.ui.scaffold").scaffold_app(fs.join(dir, "app"), {})
  local app_gi = fs.read_file(fs.join(dir, "app", ".gitignore")) or ""
  for _, pat in ipairs({ "\n.env\n", "/storage/", "database/*.sqlite", ".lyn-cache/", "*.pem" }) do T.contains(app_gi, pat) end
  fs.rm_rf(dir)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- CI bug classes
-- ---------------------------------------------------------------------------------------------------------------

T.test("B1 table notifications wait for the outermost COMMIT and are dropped on ROLLBACK (raw BEGIN too)", function()
  Lyn.reset_all()
  Db.connect("sqlite::memory:")
  Db.execute("CREATE TABLE tasks (id INTEGER PRIMARY KEY, title TEXT)")
  Lyn.Live.watch("tasks")
  local seen = 0
  Lyn.Live.on_publish(function() seen = seen + 1 end)
  Db.transaction(function()
    Db.table("tasks"):insert({ title = "a" })
    Db.transaction(function() Db.table("tasks"):insert({ title = "b" }) end)
    T.eq(seen, 0, "published inside the transaction")
  end)
  T.eq(seen, 2)
  seen = 0
  pcall(Db.transaction, function()
    Db.table("tasks"):insert({ title = "c" })
    error("boom")
  end)
  T.eq(seen, 0, "published after ROLLBACK")
  -- raw BEGIN on the connection
  Db.execute("BEGIN")
  T.ok(Db.in_transaction())
  Db.table("tasks"):insert({ title = "d" })
  Lyn.Live.publish("custom", { x = 1 })
  T.eq(seen, 0, "published inside a raw transaction")
  Db.execute("COMMIT")
  T.eq(seen, 2)
  seen = 0
  Db.execute("BEGIN IMMEDIATE")
  Db.table("tasks"):insert({ title = "e" })
  Db.execute("ROLLBACK")
  T.eq(seen, 0, "published after a raw ROLLBACK")
  T.eq(Db.select_one("SELECT COUNT(*) AS n FROM tasks WHERE title = 'e'").n, 0)
  -- a framework transaction inside a raw one becomes a savepoint and waits for the raw COMMIT
  Db.execute("BEGIN")
  Db.transaction(function() Db.table("tasks"):insert({ title = "f" }) end)
  T.eq(seen, 0)
  Db.execute("COMMIT")
  T.eq(seen, 1)
  Lyn.reset_all()
end)

T.test("B2 cron across DST (America/New_York 2026), minute by minute", function()
  local CronExpression = require("lyn.schedule.cron_expression")
  local function utc(y, mo, d, h, mi)
    return CronExpression.with_zone("UTC", function()
      return os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = 0, isdst = false })
    end)
  end
  local function runs(expr, from, to)
    local e = CronExpression.parse(expr)
    local out = {}
    for t = from, to - 60, 60 do
      if e:is_due(t, "America/New_York") then out[#out + 1] = os.date("!%H:%M", t) end
    end
    return table.concat(out, ",")
  end
  -- fall back, 2026-11-01: 01:30 EDT runs, 01:30 EST does not
  T.eq(runs("30 1 * * *", utc(2026, 11, 1, 4, 0), utc(2026, 11, 1, 8, 0)), "05:30")
  -- every real hour: 00:00 EDT, 01:00 EDT, 01:00 EST, 02:00 EST
  T.eq(runs("0 * * * *", utc(2026, 11, 1, 4, 0), utc(2026, 11, 1, 8, 0)), "04:00,05:00,06:00,07:00")
  -- spring forward, 2026-03-08: 02:30 doesn't exist, runs once at 03:00 EDT (07:00Z)
  T.eq(runs("30 2 * * *", utc(2026, 3, 8, 5, 0), utc(2026, 3, 8, 9, 0)), "07:00")
  -- Vixie day rule: both day fields restricted -> either matches
  local e = CronExpression.parse("0 0 1 * 1")
  T.ok(e:is_due(utc(2026, 6, 1, 0, 0), "UTC"))  -- Monday the 1st
  T.ok(e:is_due(utc(2026, 6, 8, 0, 0), "UTC"))  -- a Monday
  T.ok(e:is_due(utc(2026, 7, 1, 0, 0), "UTC"))  -- the 1st (a Wednesday)
  -- the process zone is restored
  T.eq(fs.getenv("TZ"), nil)
end)

T.test("B3 child processes: clear error for a missing binary, real exit status, timeout", function()
  T.err(function() ChildProcess.run({ "lyn-no-such-binary-xyz" }) end, "lyn-no-such-binary-xyz")
  T.err(function() ChildProcess.run({ "/nonexistent/dir/tool" }) end, "/nonexistent/dir/tool")
  local r = ChildProcess.run({ "sh", "-c", "echo out; exit 3" })
  T.eq(r.code, 3)
  T.eq(r.output, "out\n")
  local t = ChildProcess.run({ "sh", "-c", "sleep 5" }, { timeout = 1 })
  T.ok(t.timed_out, "no timeout (code " .. tostring(t.code) .. ")")
  local BrowserSession = require("lyn.testing.browser_session")
  BrowserSession.node_binary = "/nonexistent/node"
  local app = make_app()
  T.err(function() BrowserSession.new(app):visit_and_run("/", "") end, "/nonexistent/node")
  BrowserSession.node_binary = nil
end)

T.test("B4 caches don't survive a database switch or Lyn.reset_all()", function()
  Lyn.reset_all()
  Db.connect("sqlite::memory:")
  T.ok(Lyn.Permissions.ensure_tables())
  Lyn.Queue.ensure_tables()
  Lyn.Live.ensure_table()
  Db.connect("sqlite::memory:") -- a fresh database under the same name
  T.ok(Lyn.Permissions.ensure_tables())
  T.ok(pcall(Db.select, "SELECT 1 FROM lyn_roles LIMIT 1"), "Permissions kept its 'tables ready' flag")
  T.ok(Lyn.Queue.dispatch("noop", {}))
  T.ok(Lyn.Live.publish("c", { a = 1 }).id)
  Db.reset()
  Db.connect("sqlite::memory:")
  T.ok(Lyn.Queue.dispatch("noop", {}), "Queue kept its flag across Db.reset()")
  Lyn.RateLimiter.hit("k", 60)
  Lyn.reset_all()
  T.eq(Lyn.RateLimiter.memory_size(), 0)
  T.ok(not Db.is_connected())
end)

Lyn.reset_all()
