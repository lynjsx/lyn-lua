-- What comes in from outside and what is done with it: arguments of calls and endpoints by their types, uploads, pages'
-- parameters, validation, messages, and the assertions of an app's own tests.
local T = require("harness")
local S = require("support")
local Lyn = require("lyn")
local ServerRegistry = require("lyn.runtime.server_registry")
local Validator = require("lyn.validation.validator")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

local FILES = {
  ["ui/pages/index.lynl"] = [[
-- @param n int
-- @param f float
-- @param b bool
-- @param s string
-- @param t table
function typed(n, f, b, s, t)
  return { n = n, f = f, b = b, s = s, t = t }
end

function odd_answer(kind)
  if kind == "function" then return { f = print } end
  return "fine"
end

function HomePage()
  return <main><button type="button" onClick={function() typed(1, 1.5, true, "s", {}) odd_answer("x") end}>Go</button></main>
end
]],
  ["ui/pages/price.lynl"] = "-- @route('/price/{amount}')\n-- @param amount float\n-- @param word string\n-- @param open bool\nfunction PricePage(amount, word, open)\n  return <main>{amount}|{word or 'none'}|{tostring(open)}</main>\nend\n",
  ["ui/pages/members/Layout.lynl"] = [[
function MembersLayout(props)
  local go = require("lyn.runtime.context").get("go")
  if go == "home" then Page.redirect("/") end
  if go == "away" then Page.redirect_external("https://example.com/") end
  if go == "nowhere" then Page.not_found() end
  if go == "broken" then error("the layout broke") end
  Page.meta("description", 'about "members"')
  return <section>{props.children}</section>
end
]],
  ["ui/pages/members/index.lynl"] = "function MembersPage()\n  return <main>members at {Page.path()}</main>\nend\n",
  ["ui/api/a.lynl"] = [[
-- @route('POST', '/api/typed')
-- @param f float
-- @param b bool
-- @param t table
-- @param list table
function api_typed(f, b, t, list)
  return { f = f, b = b, t = t, list = list }
end

-- @route('POST', '/api/upload')
-- @param photo file
function api_upload(photo)
  return { name = photo.name, size = photo.size }
end

-- @route('POST', '/api/refuse')
function api_refuse(kind)
  if kind == "data" then RpcError.raise("No", 409, { have = 1 }) end
  RpcError.raise("No", 409)
end
]],
}

local ORIGIN = "http://localhost:8000"
local function rpc(t, body, headers)
  local all = { ["Content-Type"] = "application/json", ["X-Lyn-RPC"] = "1", Origin = ORIGIN }
  for k, v in pairs(headers or {}) do all[k] = v or nil end
  return t:request("POST", "/_lyn/rpc", { headers = all, body = type(body) == "table" and json.encode(body) or body })
end

T.test("a call's arguments fit their types, or the call is refused", function()
  S.with_app(FILES, function(t)
    local function call(args) return rpc(t, { fn = "typed", args = args }) end
    local got = call({ n = "7", f = "1.5", b = "true", s = 12, t = { 1 } }):json()
    T.same(got.result, { n = 7, f = 1.5, b = true, s = "12", t = { 1 } })
    T.eq(call({ 1, 2, 0, "", { a = 1 } }):json().result.b, false)
    for _, case in ipairs({
      { { n = 1.5 }, "'n' must be an integer" }, { { n = "x" }, "'n' must be an integer" },
      { { n = 1, f = "1,5" }, "'f' must be a number" }, { { n = 1, f = 1, b = "yes" }, "'b' must be a boolean" },
      { { n = 1, f = 1, b = 2 }, "'b' must be a boolean" }, { { n = 1, f = 1, b = true, s = { 1 } }, "'s' must be a string" },
      { { n = 1, f = 1, b = true, s = "", t = "x" }, "'t' must be an array or object" },
    }) do
      local res = call(case[1])
      T.eq(res.status, 422, case[2])
      T.contains(res:json().error, case[2])
    end
    T.eq(call({ 1, 2, 3, 4, 5, 6 }).status, 400)
    T.eq(call({ other = 1 }).status, 400)
  end)
end)

T.test("a call from another site, too large, too many at once, or not JSON is refused", function()
  S.with_app(FILES, function(t)
    local fine = { fn = "odd_answer", args = { "x" } }
    T.eq(rpc(t, fine):json().result, "fine")
    T.eq(rpc(t, fine, { ["Sec-Fetch-Site"] = "cross-site" }).status, 403)
    T.eq(rpc(t, fine, { ["Sec-Fetch-Site"] = "same-site" }).status, 403)
    T.eq(rpc(t, fine, { Origin = "null" }).status, 403)
    T.eq(rpc(t, fine, { Origin = "https://evil.example" }).status, 403)
    T.eq(rpc(t, fine, { Origin = "http://localhost:9999" }).status, 403)
    T.eq(rpc(t, fine, { ["X-Lyn-RPC"] = "0" }).status, 403)
    T.eq(rpc(t, fine, { ["Content-Type"] = "text/plain" }).status, 415)
    T.eq(t:request("GET", "/_lyn/rpc").status, 405)
    for hop, status in pairs({ ["1"] = 200, [" 2 "] = 200, ["99"] = 508, ["-1"] = 400, nan = 400, ["1e9"] = 400 }) do
      T.eq(rpc(t, fine, { ["X-Lyn-Hop"] = hop }).status, status, hop)
    end
    T.eq(rpc(t, "5").status, 400)
    T.eq(rpc(t, "{").status, 400)
    T.eq(rpc(t, {}).status, 400)
    T.eq(rpc(t, { fn = "  " }).status, 400)
    local many = {}
    for i = 1, ServerRegistry.MAX_BATCH + 1 do many[i] = fine end
    T.eq(rpc(t, { batch = many }).status, 400)
    -- In a batch each call has its own end
    local report = ServerRegistry.report
    ServerRegistry.report = function() end
    local ok, results = pcall(function()
      local answer = rpc(t, { batch = { fine, "junk", { fn = 5 }, { fn = "odd_answer", args = { "function" } }, { fn = "nothing" } } }):json().results
      T.eq(rpc(t, { fn = "odd_answer", args = { "function" } }).status, 500)
      return answer
    end)
    ServerRegistry.report = report
    if not ok then error(results, 0) end
    T.eq(results[1].result, "fine")
    T.same({ results[2].status, results[3].status, results[4].status }, { 400, 400, 500 })
    T.eq(results[4].error:find("print", 1, true), nil)
    T.eq(results[5].ok, false)
    ServerRegistry.configure({ max_body_bytes = 50 })
    T.eq(ServerRegistry.max_body_bytes(), 50)
    T.eq(rpc(t, { fn = "odd_answer", args = { ("x"):rep(60) } }).status, 413)
    ServerRegistry.configure({ max_body_bytes = ServerRegistry.DEFAULT_MAX_BODY })
  end)
end)

T.test("an endpoint's parameters by their types, and its uploads", function()
  S.with_app(FILES, function(t)
    local function post(path, body, kind)
      return t:request("POST", path, { headers = { ["Content-Type"] = kind or "application/x-www-form-urlencoded", Origin = ORIGIN }, body = body })
    end
    T.same(post("/api/typed", "f=1.5&b=on&t=%7B%22a%22%3A1%7D&list=nope"):json(), { f = 1.5, b = true, t = { a = 1 }, list = {} })
    T.same(post("/api/typed", '{"f":2,"b":false,"t":{"a":[1]},"list":[3]}', "application/json"):json(), { f = 2, b = false, t = { a = { 1 } }, list = { 3 } })
    T.eq(post("/api/typed", "f=1&b=off"):json().b, false)
    T.eq(post("/api/typed", "f=1&b=perhaps"):json().b, true)
    T.eq(post("/api/typed", "f=abc").status, 422)
    local function upload(field)
      return post("/api/upload", "--b\r\nContent-Disposition: form-data; name=\"" .. field .. "\"; filename=\"a.txt\"\r\n\r\nhello\r\n--b--\r\n",
        "multipart/form-data; boundary=b")
    end
    T.same(upload("photo"):json(), { name = "a.txt", size = 5 })
    T.same(upload("other"):json(), { name = "a.txt", size = 5 })
    local missing = post("/api/upload", "photo=not-a-file")
    T.eq(missing.status, 422)
    T.same(missing:json().errors, { photo = { "File is required" } })
    T.same(post("/api/refuse", "kind=data"):json(), { ok = false, error = "No", data = { have = 1 } })
    T.eq(post("/api/refuse", "").status, 409)
  end)
end)

T.test("a page's parameters, and a layout that sends the visitor elsewhere", function()
  S.with_app(FILES, function(t)
    local function text(path) return t:get(path).body:match("<main>(.-)</main>") end
    T.eq(text("/price/1.5?word=hi&open=no"), "1.5|hi|false")
    T.eq(text("/price/2?word[]=a&word[]=b&open=maybe"), "2|none|nil")
    T.eq(t:get("/price/abc").status, 404)
    local page = t:get("/members")
    T.contains(page.body, "<section>")
    T.contains(page.body, "members at /members")
    T.contains(page.body, '<meta name="description" content="about &quot;members&quot;">')
    local function going(where)
      Lyn.Context.define("go", function() return where end)
      return t:get("/members")
    end
    going("home"):assert_redirect("/")
    going("away"):assert_redirect("https://example.com/")
    T.eq(going("nowhere").status, 404)
    local broken = going("broken")
    T.eq(broken.status, 500)
    T.contains(broken.body, "the layout broke")
  end)
end)

T.test("validation: each rule says what is wrong, and gives back only what was checked", function()
  Lyn.reset_all()
  Lyn.Db.connect("sqlite::memory:")
  Lyn.Db.statement("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT)")
  Lyn.Db.table("users"):insert({ email = "ada@example.com" })
  local function first(rule, value)
    local ok, res = Validator.check({ x = value, y = 5 }, { x = rule })
    if ok then T.same(res, { x = value }) end
    return ok and "fine" or res.x[1]
  end
  for _, case in ipairs({
    { "string", 5, "must be a string" }, { "bool", "perhaps", "must be a boolean" }, { "boolean", 2, "must be a boolean" },
    { "bool", { 1 }, "must be a boolean" }, { "bool", "on", "fine" }, { "array", "x", "must be an array" }, { "array", { 1 }, "fine" },
    { "email", "nobody", "valid email address" }, { "url", "ftp://x", "valid HTTP(S) URL" }, { "url", "https://example.com/a", "fine" },
    { "uuid", "123", "valid UUID" }, { "uuid", "123e4567-e89b-12d3-a456-426614174000", "fine" },
    { "ip", "300.1.1.1", "valid IP address" }, { "ip", "::1", "fine" }, { "ip", "x", "valid IP address" },
    { "alpha", "a1", "only contain letters" }, { "alpha_num", "a-1", "letters and numbers" }, { "alpha_num", "a1", "fine" },
    { "slug", "a--b", "valid slug" }, { "date", "2026-02-30", "valid YYYY-MM-DD date" }, { "date", "2028-02-29", "fine" },
    { "between:2,4", "abcde", "between 2 and 4" }, { "between:2,4", { 1, 2, 3 }, "fine" }, { "int|between:2,4", 5, "between 2 and 4" },
    { "min:2", true, "at least 2" }, { "in:a,b", "c", "is invalid" }, { "not_in:a,b", "a", "is not allowed" },
    { "exists:users,email", "bob@example.com", "does not exist" }, { "exists:users,email", "ada@example.com", "fine" },
    { "unique:users,email", "ada@example.com", "already been taken" }, { "unique:users,email,1", "ada@example.com", "fine" },
    { "different:y", 5, "must be different" }, { "same:y", 6, "must match" }, { "confirmed", "a", "confirmation does not match" },
    { "regex:/^[a-c|x]+$/i|max:3", "ABCA", "may not exceed 3" }, { "regex:/^[a-c]+$/", "xyz", "format is invalid" },
    { { "required", function(value) return value == "ok" or "Say ok" end }, "no", "Say ok" },
    { { function(value) return value == "ok" end }, "no", "is invalid" },
    { { function(_, fail) fail("Not this") end }, "no", "Not this" },
    { { function() return true end }, "no", "fine" },
  }) do
    T.contains(first(case[1], case[2]), case[3], tostring(case[1]) .. " " .. tostring(case[2]))
  end
  T.contains(T.err(function() Validator.check({}, { x = "nothing" }) end), "Unknown validation rule 'nothing'")
  T.contains(T.err(function() Validator.check({}, { x = "min:a" }) end), "needs a number")
  T.contains(T.err(function() Validator.check({}, { x = "between:1" }) end), "needs two numbers")
  Lyn.reset_all()
end)

T.test("mail: who it is from, lists of people, a component as its text, what tests may ask", function()
  S.with_app({ ["ui/emails/Hello.lynl"] = "function Hello(props)\n  return <p>Hello {props.name}</p>\nend\n" }, function(_, app)
    app.project:refresh()
    local Mailer = Lyn.Mailer
    Mailer.fake()
    T.contains(T.err(function() Mailer.assert_sent() end), "at least one email")
    Mailer.configure({ from = { email = "shop@example.com", name = "Zoë's shop" } })
    Mailer.send(Mailer.message():to({ { "ada@example.com", "Ada" }, "bob@example.com", { email = "cy@example.com" } })
      :subject("Hi"):component("ui.emails.Hello.Hello", { name = "<Ada>" }))
    local sent = Mailer.assert_sent(function(m) return m._subject == "Hi" end)
    T.eq(#sent:all_recipients(), 3)
    T.eq(sent._text, "Hello <Ada>")
    local mime = sent:to_mime()
    T.contains(mime, "From: =?UTF-8?")
    T.contains(mime, "To: Ada <ada@example.com>, bob@example.com, cy@example.com")
    T.contains(mime, "multipart/alternative")
    T.contains(T.err(function() Mailer.assert_sent(function() return false end) end), "No sent email matched")
    -- Only HTML, or only text with a file
    local only_html = Mailer.message():to("a@example.com")
    only_html._html = "<p>x</p>"
    T.contains(only_html:to_mime(), "Content-Type: text/html; charset=UTF-8")
    local with_file = Mailer.message():to("a@example.com"):text("see the file"):attach("a.txt", "hello"):to_mime()
    T.contains(with_file, "multipart/mixed")
    T.contains(with_file, "Content-Type: text/plain; charset=UTF-8")
    T.contains(with_file, 'filename="a.txt"')
    Mailer.configure({ from = "plain@example.com" })
    local message = require("lyn.mail.message").new():to("a@example.com"):text("x")
    Mailer.send(message)
    T.contains(message:to_mime(), "From: plain@example.com")
  end)
end)

T.test("an app's tests: each assertion says what it found instead", function()
  local TestResponse = require("lyn.testing.test_response")
  local Response = Lyn.Response
  local page = TestResponse.new(Response.html("<p>hello</p>"))
  page:assert_ok():assert_see("hello"):assert_dont_see("bye"):assert_header("Content-Type")
  for _, case in ipairs({
    { function() page:assert_status(404) end, "Expected HTTP 404, got 200" },
    { function() page:assert_redirect() end, "Expected redirect 3xx, got HTTP 200" },
    { function() TestResponse.new(Response.redirect("/a")):assert_redirect("/b") end, "Expected redirect to '/b', got '/a'" },
    { function() page:assert_header("X-None") end, "Missing expected header: X-None" },
    { function() page:assert_header("Content-Type", "text/plain") end, "Expected header Content-Type='text/plain'" },
    { function() page:assert_see("bye") end, "Expected body to contain: bye" },
    { function() page:assert_dont_see("hello") end, "Expected body NOT to contain: hello" },
    { function() page:json() end, "not valid JSON" },
    { function() TestResponse.new(Response.json({ a = 1 })):assert_json({ a = 2 }) end, "Expected JSON[a]=2, got 1" },
  }) do
    T.contains(T.err(case[1]), case[2])
  end
  TestResponse.new(Response.json({ a = 1, b = 2 })):assert_json({ a = 1 })
end)

T.test("config from files and folders, one over the other", function()
  S.with_project({
    ["config/app.lua"] = "return { name = 'Shop', mail = { from = 'a', to = 'b' }, list = { 1, 2 } }\n",
    ["config/more.lua"] = "return { x = 1 }\n",
    ["base.lua"] = "return { app = { mail = { from = 'z' }, list = { 3 } } }\n",
    ["broken.lua"] = "return {",
  }, function(dir)
    local Config = Lyn.Config
    Config.load(dir .. "/config")
    T.eq(Config.get("app.mail.from"), "a")
    Config.load(dir .. "/base.lua")
    T.same(Config.get("app.mail"), { from = "z", to = "b" })
    T.same(Config.get("app.list"), { 3 })
    Config.load(dir .. "/config/more.lua", "deep.er")
    T.eq(Config.get("deep.er.x"), 1)
    T.eq(Config.has("deep.er.y"), false)
    T.eq(Config.get("app.name.first", "none"), "none")
    T.contains(T.err(function() Config.load(dir .. "/broken.lua") end), "Failed to load config")
    Config.load(dir .. "/nothing.lua")
    T.eq(Config.all().app.name, "Shop")
  end)
end)

T.test("hot reloading looks at a plain folder too, and at files that are gone", function()
  S.with_project({ ["a.lua"] = "return 1\n", ["views/x.html"] = "<p>x</p>\n", ["public/a.css"] = "a{}\n" }, function(dir)
    local hmr = require("lyn.dev.hmr").new(dir .. "/a.lua", dir .. "/public", { dir .. "/views", dir .. "/none" })
    local first = hmr:fingerprint()
    local watched = hmr:watch_list()
    T.eq(watched.code[1], dir .. "/a.lua")
    T.same({ watched.views, watched.css }, { { dir .. "/views" }, { dir .. "/public" } })
    fs.write_file(dir .. "/views/x.html", "<p>changed</p>\n")
    local second = hmr:fingerprint()
    T.ok(second.code ~= first.code)
    T.eq(second.css, first.css)
    fs.remove(dir .. "/a.lua")
    T.ok(hmr:fingerprint().code ~= second.code)
  end)
end)

T.test("one page from a script, and tokens that were taken back", function()
  S.with_project(FILES, function(dir, project)
    T.eq(Lyn.render_page(dir, "/members").status, 200)
    T.eq(Lyn.render_page(project, "/nothing", { method = "GET", headers = { Host = "localhost" } }).status, 404)
    T.contains(Lyn.compile_source("function A()\n  return <b>x</b>\nend\n").lua_code, "function A()")
    T.ok(Lyn.build(dir))
    -- Two processes with the same folder: what one takes back is gone for the other
    local Revocations = require("lyn.auth.token_revocations")
    local one, other = Revocations.new(dir .. "/revoked"), Revocations.new(dir .. "/revoked")
    local now = os.time()
    one:revoke("a", now + 100)
    one:revoke("b", now - 1)
    T.same({ other:is_revoked("a"), other:is_revoked("b"), other:is_revoked("c"), one:is_revoked("b") }, { true, false, false, false })
    T.eq(other:is_revoked("a"), true)
    other:revoke_user(7, now - 5)
    T.eq(one:user_revoked_before(7), now - 5)
    one:revoke_user(7, now)
    T.eq(other:user_revoked_before(7), now)
    -- A file that is damaged, or that this user may not read, doesn't make a token good again
    local files = {}
    for _, entry in ipairs(fs.readdir(dir .. "/revoked")) do files[#files + 1] = dir .. "/revoked/" .. entry.name end
    T.ok(#files >= 2)
    local function refuses()
      local fresh = Revocations.new(dir .. "/revoked") -- (a process that remembers nothing)
      T.eq(fresh:is_revoked("a"), true)
      T.eq(fresh:user_revoked_before(7), math.huge)
      T.eq(fresh:is_revoked("c"), false)
      T.eq(fresh:user_revoked_before(8), nil)
      fresh:prune()
    end
    for _, damage in ipairs({ "", "{", "soon" }) do
      for _, file in ipairs(files) do fs.write_file(file, damage) end
      refuses()
    end
    for _, file in ipairs(files) do os.execute("chmod 0 '" .. file .. "'") end
    refuses()
    -- Taken back anew, it is whole again
    one:revoke_user(7, now)
    T.eq(Revocations.new(dir .. "/revoked"):user_revoked_before(7), now)
  end)
end)

T.test("passwords without OpenSSL: the same hashes, made in Lua", function()
  local crypto = require("lyn.util.crypto")
  T.eq(crypto.to_hex(crypto.pbkdf2_sha256_lua("password", "salt", 2, 40)), "ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43830651afcb5c862f")
  T.eq(crypto.from_hex("00fF"), "\0\255")
  T.eq(crypto.from_hex("0"), nil)
  T.eq(crypto.from_hex("zz"), nil)
  T.contains(T.err(function() crypto.password_hash("x", 0) end), "PBKDF2 iterations")
  T.eq(crypto.password_verify("x", nil), false)
  T.eq(crypto.password_verify("x", "$lyn$pbkdf2-sha256$99999999$YWFhYWFhYWFhYWFhYWFhYQ$YWFhYWFhYWFhYWFhYWFhYQ"), false)
  -- The whole way: a process that has none
  local luajit = require("lyn.util.process").luajit()
  local p = io.popen("cd '" .. T.root .. "' && LYN_LIBCRYPTO=none '" .. luajit .. [[' -e '
    package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path
    local c = require("lyn.util.crypto")
    print(c.has_native_pbkdf2(), c.password_verify("pw", c.password_hash("pw", 10)), c.password_verify("no", c.password_hash("pw", 10)))
    c.pbkdf2_sha256_lua = function() return "in Lua" end
    print(c.pbkdf2_sha256("pw", "salt", 100000))' 2>&1]])
  local said = p:read("*a")
  p:close()
  T.contains(said, "false\ttrue\tfalse")
  T.contains(said, "libcrypto not found")
  T.contains(said, "in Lua")
end)
