-- The far ends of the small parts: files that can't be written, links that lead outside, headers for other sites, signing
-- in with a provider that fails, and settings as people write them.
local T = require("harness")
local S = require("support")
local Lyn = require("lyn")
local crypto = require("lyn.util.crypto")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local Request, Response = Lyn.Request, Lyn.Response

T.test("files: what can't be written says so and leaves nothing behind", function()
  S.with_project({ ["a.txt"] = "a", ["folder/x"] = "x" }, function(dir)
    local ok, err = fs.write_atomic(dir .. "/folder", "text")
    T.eq(ok, false)
    T.contains(err, "Failed to rename")
    T.same(fs.list_dir(dir .. "/folder"), { "x" })
    T.eq(#fs.list_dir(dir), 3, "no temporary file")
    T.eq((fs.write_new_file(dir .. "/a.txt", "other")), false)
    T.eq(fs.read_file(dir .. "/a.txt"), "a")
    T.eq((fs.write_file(dir .. "/a.txt/below", "x")), false)
    T.eq((fs.append_file(dir .. "/new/log", "1")), true)
    T.eq((fs.append_file(dir .. "/new/log", "2")), true)
    T.eq((fs.append_file(dir .. "/folder", "2")), false)
    T.eq(fs.read_file(dir .. "/new/log"), "12")
    T.eq(fs.remove(dir .. "/folder"), false, "it isn't empty")
    fs.mkdir(dir .. "/empty")
    T.eq(fs.remove(dir .. "/empty"), true)
    T.eq(fs.remove(dir .. "/none"), false)
    T.eq(fs.mkdir_p(dir .. "/a.txt/x"), false)
    fs.touch(dir .. "/made", 1000)
    T.eq(fs.stat(dir .. "/made").mtime, 1000)
    -- One lock at a time
    local fd = fs.flock_try(dir .. "/locks/a")
    T.ok(fd)
    T.eq(fs.flock_try(dir .. "/locks/a"), nil)
    local since = fs.hrtime_ms()
    T.eq(fs.flock_within(dir .. "/locks/a", 60), nil)
    T.ok(fs.hrtime_ms() - since >= 60, "it is tried again until the time is over")
    fs.flock_unlock(fd)
    fd = fs.flock_lock(dir .. "/locks/a")
    T.ok(fd)
    fs.flock_unlock(fd)
    T.eq(fs.flock_try(dir), nil)
    T.eq(fs.flock_lock(dir), nil)
    fs.setenv("LYN_EDGE", "1")
    fs.setenv("LYN_EDGE", nil)
    T.eq(fs.getenv("LYN_EDGE"), nil)
  end)
end)

T.test("storage: a link that leads outside is never followed", function()
  S.with_project({ ["outside/secret.txt"] = "secret", ["storage/fine.txt"] = "fine" }, function(dir)
    local disk = require("lyn.storage.local_disk").new(dir .. "/storage")
    os.execute("ln -s ../outside '" .. dir .. "/storage/out' && ln -s ../outside/secret.txt '" .. dir .. "/storage/link.txt'")
    T.eq(disk:get("fine.txt"), "fine")
    for what, fn in pairs({
      ["read in a folder"] = function() return disk:get("out/secret.txt") end, ["read"] = function() return disk:get("link.txt") end,
      ["write in a folder"] = function() return disk:put("out/new.txt", "x") end, ["write"] = function() return disk:put("link.txt", "x") end,
      ["path"] = function() return disk:path("link.txt") end, ["deep"] = function() return disk:put("out/a/b/c.txt", "x") end,
      ["up"] = function() return disk:get("../outside/secret.txt") end,
    }) do
      T.ok(not pcall(fn), what)
    end
    T.eq(fs.read_file(dir .. "/outside/secret.txt"), "secret")
    T.eq(#fs.list_dir(dir .. "/outside"), 1)
    T.eq(disk:path("new/a.txt"), dir .. "/storage/new/a.txt")
    T.eq(disk:verify_temporary_url("../x", os.time() + 9, "a"), false)
    T.eq(disk:verify_temporary_url("fine.txt", os.time() - 9, "a"), false)
    T.eq(disk:verify_temporary_url("fine.txt", os.time() + 9, ""), false)
  end)
end)

T.test("other sites: which may read an answer, with cookies or not, and what caches are told", function()
  local Cors = require("lyn.http.cors")
  local function answer(cors, origin, vary, method)
    return cors:handle(Request.new({ method = method or "GET", uri = "/", headers = { Origin = origin, Host = "localhost" } }),
      function() return Response.new(200, vary and { Vary = vary } or {}, "ok") end)
  end
  local cors = Cors.new({ allowed_origins = { "https://app.example" }, credentials = true })
  local res = answer(cors, "https://app.example", "Accept")
  T.same({ res:header("Access-Control-Allow-Origin"), res:header("Access-Control-Allow-Credentials"), res:header("Vary") },
    { "https://app.example", "true", "Accept, Origin" })
  T.eq(answer(cors, "https://app.example", "origin, Accept"):header("Vary"), "origin, Accept")
  T.eq(answer(cors, "https://app.example", "*"):header("Vary"), "*")
  for _, origin in ipairs({ "https://evil.example", "null", "https://app.example.evil.example" }) do
    res = answer(cors, origin)
    T.same({ res:header("Access-Control-Allow-Origin") or "none", res:header("Vary") }, { "none", "Origin" }, origin)
  end
  res = answer(cors, "https://app.example", nil, "OPTIONS")
  T.same({ res.status, res:header("Access-Control-Allow-Credentials") }, { 204, "true" })
  T.eq(answer(cors, "https://evil.example", nil, "OPTIONS"):header("Access-Control-Allow-Methods"), nil)
  T.eq(answer(Cors.new({ allowed_origins = { "*" } }), "https://any.example"):header("Vary"), nil)
end)

T.test("uploads: each limit has its reason, and a picture is one by its first bytes", function()
  local UploadedFile = require("lyn.http.uploaded_file")
  local webp = "RIFF\1\2\3\4WEBPVP8 "
  T.eq(UploadedFile.fake("a.webp", webp):detect_image_mime(), "image/webp")
  T.eq(UploadedFile.fake("a.webp", "RIFF\1\2\3\4WAVE"):detect_image_mime(), nil)
  local file = UploadedFile.fake("notes.txt", "hello")
  local function why(opts, f)
    local ok, errors = pcall(function() return (f or file):validate(opts) end)
    return json.encode(ok and errors or errors.data or tostring(errors))
  end
  for opts, reason in pairs({
    [{ max_bytes = 2 }] = "maximum size of 2 bytes", [{ min_bytes = 9 }] = "at least 9 bytes",
    [{ allowed_extensions = { ".png" } }] = "'.txt' is not allowed", [{ image = true }] = "valid PNG, JPEG, GIF, or WebP image",
  }) do
    T.contains(why(opts), reason)
  end
  T.contains(why({}, UploadedFile.new({ name = "a", data = "", error_code = 1 })), "File upload failed")
  for _, kind in ipairs({ "text/plain", "multipart/form-data", "multipart/form-data; boundary=" }) do
    local fields, sent = UploadedFile.parse_multipart(kind, "--b\r\n")
    T.eq(next(fields) or next(sent), nil, kind)
  end
end)

T.test("signing in with a provider that refuses, fails or answers nonsense", function()
  Lyn.reset_all()
  local OAuth = Lyn.OAuth
  OAuth.github({ client_id = "cid", client_secret = "csec", redirect_uri = "https://app.test/cb" })
  local function come_back(query, token, user)
    local req = Request.new({ method = "GET", uri = "/go", headers = { Host = "app.test" } })
    Lyn.Session.start_from_request(req)
    local sent = OAuth.redirect("github", req, { prompt = "login" })
    local location = sent:header("Location")
    T.contains(location, "prompt=login")
    OAuth.use_http_sender(function(method) return method == "POST" and token or user end)
    local cookie = table.concat(sent.cookies, ";"):match("_lyn_oauth_state=([^;]+)")
    return OAuth.callback("github", Request.new({ method = "GET", uri = "/cb?state=" .. location:match("state=([^&]+)") .. query,
      headers = { Cookie = "_lyn_oauth_state=" .. cookie } }))
  end
  local token = { status = 200, body = '{"access_token":"t"}' }
  for _, case in ipairs({
    { "&error=access_denied&error_description=You+said+no", nil, nil, "OAuth error: You said no" },
    { "&error=access_denied", nil, nil, "OAuth error: access_denied" },
    { "", nil, nil, "Missing authorization code" },
    { "&code=x", { status = 400, body = "" }, nil, "Failed to exchange OAuth token" },
    { "&code=x", { status = 200, body = "{}" }, nil, "did not return an access_token" },
    { "&code=x", { status = 200, body = "junk" }, nil, "did not return an access_token" },
    { "&code=x", token, { status = 500, body = "" }, "Failed to fetch OAuth user profile" },
    { "&code=x", token, { status = 200, body = "junk" }, "Invalid OAuth user profile payload" },
    { "&code=x", token, { status = 200, body = '{"login":"ann","email":"ann@example.com"}' }, "did not return an account id" },
    { "&code=x", token, { status = 200, body = '{"id":null}' }, "did not return an account id" },
    { "&code=x", token, { status = 200, body = '{"id":""}' }, "did not return an account id" },
    { "&code=x", token, { status = 200, body = '{"id":0}' }, "did not return an account id" },
    { "&code=x", token, { status = 200, body = '{"id":true}' }, "did not return an account id" },
    { "&code=x", token, { status = 200, body = '{"id":[7]}' }, "did not return an account id" },
  }) do
    local profile, why = come_back(case[1], case[2], case[3])
    T.eq(profile, nil)
    T.contains(why, case[4])
  end
  T.contains(select(2, OAuth.callback("nobody", Request.new({ method = "GET", uri = "/" }))), "Unknown OAuth provider")
  Lyn.reset_all()
end)

T.test(".env as people write it, and what Studio shows of it", function()
  local Env = require("lyn.config.env")
  Env.reset()
  local parsed = Env.parse('A="tab\\t q\\" b\\\\ r\\r d\\$ x\\y"\nB="two\nlines"\nC=\'as it is\\n\'\nD="never closed  \nE=1\n')
  T.same({ parsed.A, parsed.B, parsed.C }, { "tab\t q\" b\\ r\r d$ x\\y", "two\nlines", "as it is\\n" })
  T.eq(parsed.D, "never closed\nE=1")
  S.with_project({ [".env"] = "API_KEY=\nAPI_TOKEN=abcdefghijklmnop\nNAME=Shop\n" }, function(dir)
    T.same(Env.load(dir .. "/none"), {})
    Env.load(dir .. "/.env", true)
    local shown = {}
    for _, entry in ipairs(Env.partly_masked()) do shown[entry.key] = { entry.value, entry.masked } end
    T.same(shown.API_KEY, { "(empty)", true })
    T.same(shown.NAME, { "Shop", false })
    T.eq(shown.API_TOKEN[2], true)
    T.eq(shown.API_TOKEN[1]:find("efghijkl", 1, true), nil)
  end)
  Env.reset()
  -- Set to nothing is not set; and an empty LYN_ENV doesn't hide what APP_ENV says
  Env.set("LYN_EDGE_PASSWORD", "x")
  Env.set("LYN_EDGE_PASSWORD", nil)
  T.eq(Env.get("LYN_EDGE_PASSWORD"), nil)
  for _, case in ipairs({ { "", "production", true }, { "production", "", true }, { "Prod", nil, true }, { nil, "production", true },
    { "local", "production", false }, { "", "", false }, { nil, nil, false } }) do
    Env.set("LYN_ENV", case[1])
    Env.set("APP_ENV", case[2])
    T.eq(Env.is_production(), case[3], json.encode({ case[1] or "none", case[2] or "none" }))
  end
  Env.set("LYN_ENV", nil)
  Env.set("APP_ENV", nil)
end)

T.test("env: a name that nobody knows is production, and the log says so once", function()
  local Env = require("lyn.config.env")
  local written, stderr = {}, io.stderr
  io.stderr = { write = function(_, ...) written[#written + 1] = table.concat({ ... }) end } -- luacheck: ignore
  local ok, err = pcall(function()
    for _, name in ipairs({ "development", "dev", "local", "test", "testing", " Local ", "TESTING", "null", "(empty)" }) do
      Env.set("APP_ENV", name)
      T.same({ Env.is_production(), Env.unknown_stage() }, { false }, name)
    end
    T.eq(#written, 0)
    for _, name in ipairs({ "staging", "prodution", "live", "local2", "0", "false" }) do
      Env.set("APP_ENV", name)
      T.ok(Env.is_production() and Env.is_production(), name)
      T.eq(Env.unknown_stage(), "APP_ENV=" .. name .. " counts as production. Where you develop, write local, development or test")
    end
    T.eq(#written, 6, "once each")
    T.contains(written[1], "[lyn] APP_ENV=staging counts as production")
    -- LYN_ENV goes first
    Env.set("LYN_ENV", "stag\ning" .. ("x"):rep(500))
    Env.set("APP_ENV", "local")
    T.ok(Env.is_production())
    local note = Env.unknown_stage()
    T.ok(note:find("^LYN_ENV=stag%?ingx+ counts") and #note < 200, note)
    Env.set("LYN_ENV", "local")
    Env.set("APP_ENV", "staging")
    T.eq(Env.is_production(), false)
  end)
  io.stderr = stderr -- luacheck: ignore
  Env.set("LYN_ENV", nil)
  Env.set("APP_ENV", nil)
  if not ok then error(err, 0) end
end)

T.test("env: a comment behind a value isn't part of it, and a file in UTF-16 is refused", function()
  local Env = require("lyn.config.env")
  for text, value in pairs({ ['"production" # live'] = "production", ["'production'\t# the \"live\" one"] = "production", ["production # it's live"] = "production",
    ['"a # b"'] = "a # b", ["a#b"] = "a#b", ['""  # none'] = "" }) do
    T.eq(Env.parse("APP_ENV=" .. text .. "\n", true).APP_ENV, value, text)
  end
  T.eq(Env.parse("\239\187\191APP_ENV=production\r\n", true).APP_ENV, "production")
  S.with_project({ [".env"] = "\255\254" .. ("APP_ENV=production"):gsub(".", "%0\0") }, function(dir)
    T.contains(select(2, pcall(Env.load, dir .. "/.env")), "save it as UTF-8")
  end)
end)

T.test("words and tables: entities, CSV without a last newline, plurals", function()
  T.eq(str.decode_html_entities("&#233;&#x20AC;&#x1F600;&#65;&#xD800;&#9999999999;&eacute;"):sub(1, 10), "é€😀A")
  local rows = str.csv_parse("name,note\nAda,\"a \"\"b\"\", c\"\r\nBob,x")
  T.eq(#rows, 2)
  T.same({ rows[1].name, rows[1].note, rows[2].name, rows[2].note }, { "Ada", 'a "b", c', "Bob", "x" })
  T.eq(#str.csv_parse("name\nAda\n  "), 1)
  T.eq(#str.csv_parse(""), 0)
  for one, many in pairs({ box = "boxes", bus = "buses", city = "cities", day = "days", dish = "dishes", match = "matches", user = "users", [""] = "" }) do
    T.eq(str.pluralize(one), many)
  end
end)

T.test("a session kept for one page more, and one that is over", function()
  S.with_project({}, function(dir)
    local Session = Lyn.Session
    for _, folder in ipairs({ false, dir .. "/sessions" }) do
      Session.reset()
      if folder then Session.configure({ directory = folder }) end
      local function visit(cookie, fn)
        local req = Request.new({ method = "GET", uri = "/", headers = { Host = "localhost", Cookie = cookie } })
        Session.start_from_request(req)
        fn()
        local res = Session.attach_cookie(Response.text("ok"), req)
        local set = (res.cookies or {})[1]
        return set and set:match("^[^;]+") or cookie
      end
      local cookie = visit(nil, function()
        Session.put("n", 1)
        Session.flash("note", "saved")
        T.eq(Session.get_flash("note"), "saved")
        T.eq(Session.get_flash("other", "none"), "none")
      end)
      T.contains(cookie, Session.cookie_name() .. "=")
      cookie = visit(cookie, function() T.same({ Session.get("n"), Session.get_flash("note") }, { 1, "saved" }) end)
      visit(cookie, function()
        T.eq(Session.get_flash("note"), nil)
        T.eq(Session.all().n, 1)
      end)
      -- Two weeks later
      local time = os.time
      os.time = function(...) return ... and time(...) or time() + 14 * 86400 + 3600 end
      local ok, err = pcall(visit, cookie, function() T.eq(Session.get("n"), nil) end)
      os.time = time
      if not ok then error(err, 0) end
    end
  end)
end)

T.test("queue: who may follow a job, its progress in short, jobs from the schedule", function()
  S.with_project({}, function()
    local Queue, Schedule = Lyn.Queue, Lyn.Schedule
    T.same(Queue.stats(), { pending = 0, reserved = 0, delayed = 0, failed = 0, queues = {} })
    Lyn.Db.connect("sqlite::memory:")
    Queue.register("work", function() Queue.report_progress(40, "almost") end)
    T.eq(type(Queue.handlers().work), "function")
    Schedule.job("work", { n = 1 }, { owner_id = "7" })
    local ran = Schedule.run_due()
    T.same({ #ran, ran[1].name, ran[1].status }, { 1, "job:work", "ok" })
    local row = Queue.progress(1)
    T.eq(Queue.can_view_job(row, { id = 7 }), true)
    T.eq(Queue.can_view_job(row, { id = 8 }), false)
    T.eq(Queue.can_view_job(row, nil), false)
    Queue.job_guard(function(_, user) return user ~= nil and user.boss end)
    T.eq(Queue.can_view_job(row, { id = 8, boss = true }), true)
    T.eq(Queue.can_view_job(row, { id = 7 }), false)
    T.eq(Queue.extend_lease(1, 90), 1)
    local seen
    Lyn.Live.on_publish(function(ev) if ev.payload.message == "almost" then seen = ev.payload.progress end end)
    Lyn.Db.table("_lyn_jobs"):where("id", 1):update({ reserved_until = json.null })
    Queue.work()
    T.eq(seen, 40)
    T.eq(Queue.progress(1).status, "completed")
  end)
end)

T.test("the registry of components: by its short name, and debugging never in production", function()
  S.with_app({ ["ui/components/Badge.lynl"] = "function Badge(text)\n  return text\nend\n" }, function(_, app)
    app.project:refresh()
    local Registry = require("lyn.runtime.component_registry")
    T.eq(tostring(Registry.render("Badge", { text = "plain" })), "plain")
    T.eq(tostring(Registry.render("ui.components.Badge.Badge", {})), "")
    T.eq(Registry.get("adge"), nil)
    T.ok(Registry.all()["ui.components.Badge.Badge"])
    T.contains(T.err(function() Registry.render("Nothing") end), "Unknown Lyn component: 'Nothing'")
    S.with_env({ APP_ENV = "production" }, function()
      T.contains(T.err(function() Registry.debug(true) end), "cannot be enabled in production")
      Registry.debug(false)
    end)
  end)
end)

T.test("source maps, which hold whole files, are for the developer at this computer only", function()
  local Registry = require("lyn.runtime.component_registry")
  local Response = require("lyn.http.response")
  local MAP = "sourceMappingURL=data:application/json;charset=utf-8;base64,"
  local PAGE = "function secret_of_the_server()\n  return 'sk-in-the-source'\nend\n\nfunction HomePage()\n  local n = state(0)\n"
    .. "  return <button onClick={function() n = n + 1 end}>{n}</button>\nend\n"
  local HERE, FAR = "127.0.0.1", "192.168.1.20"
  local function decoded(body) return crypto.base64_decode(body:match(MAP:gsub("%p", "%%%0") .. "([%w+/=]+)") or "") or "" end
  S.with_app({ ["ui/pages/index.lynl"] = PAGE }, function(t, app)
    local function get(headers, peer, path) return t:request("GET", path or "/", { headers = headers, ip = peer or HERE }) end
    T.eq(get({}).body:find(MAP, 1, true), nil, "only when asked for")
    Registry.debug(true)
    for _, host in ipairs({ "localhost:8080", "127.0.0.1", "[::1]:8080", "shop.localhost" }) do
      local r = get({ Host = host })
      T.contains(decoded(r.body), "sk-in-the-source")
      T.eq(r:header("Cache-Control"), "no-store", host)
      T.eq(r:header("ETag"), nil)
    end
    local plain = get({ Host = "shop.test" }).body
    for what, r in pairs({ ["from the network"] = get({ Host = "localhost" }, FAR), ["through a tunnel"] = get({ Host = "localhost", ["X-Forwarded-For"] = "203.0.113.9" }),
      ["at another name"] = get({ Host = "shop.test" }), ["at an address of the network"] = get({ Host = "192.168.1.5:8080" }), ["from nobody knows where"] = get({}, "") }) do
      T.eq(r.status, 200, what)
      T.contains(r.body, "window.__lyn.register(", what)
      T.eq(r.body:find("sourceMappingURL", 1, true) or r.body:find("sourceURL", 1, true), nil, what)
      T.ok(r:header("Cache-Control") ~= "no-store", what)
    end

    -- A middleware that keeps pages for everybody, and names them with an ETag
    local kept
    app:use(function(req, next_handler)
      kept = kept or next_handler(req)
      return kept:with_headers({ ETag = '"home"', ["Cache-Control"] = "public, max-age=60", ["Content-Length"] = tostring(#kept.body) })
    end)
    local mine = get({ Host = "localhost" })
    T.contains(mine.body, MAP)
    T.same({ mine:header("Cache-Control"), mine:header("ETag") == nil }, { "no-store", true })
    local theirs = get({ Host = "localhost" }, FAR)
    T.eq(theirs.body:find("sourceMappingURL", 1, true) or theirs.body:find("sourceURL", 1, true), nil)
    T.contains(theirs.body, "window.__lyn.register(")
    T.same({ theirs:header("ETag") == nil, theirs:header("Content-Length") == nil }, { true, true })
    T.contains(kept.body, MAP, "what is kept stays as it was")

    -- Never in production, nor in a component's page of its own
    app.middlewares = {}
    S.with_env({ APP_ENV = "production", APP_KEY = ("k"):rep(40) }, function() T.eq(get({ Host = "localhost" }).body:find(MAP, 1, true), nil) end)
    T.eq(require("lyn.routing.pages").render_component("HomePage", {}):find(MAP, 1, true), nil)
    Registry.debug(false)
    T.ok(#plain > 0 and Response.is_response(kept))
  end)
end)

T.test("calls to other servers: a name that ends with a dot is the same name", function()
  local Outbound = require("lyn.http.outbound")
  for _, host in ipairs({ "localhost.", "LOCALHOST.", "foo.localhost.", "127.0.0.1.", "2130706433.", "printer.local.", "metadata.", "localhost.." }) do
    T.eq(Outbound.is_private_ip(host), true, host)
    local ok, why = Outbound.check_destination("http://" .. host .. ":8080/x")
    T.eq(ok, nil, host)
    T.contains(why, "blocked", host)
  end
  T.eq(Outbound.is_private_ip("example.com."), false)
  T.eq(Outbound.parse_url("https://Example.com./a").host, "example.com")
end)

T.test("mail: Cc, Bcc and the others written as a header do what their methods do", function()
  local Message = require("lyn.mail.message")
  local m = Message.new():from("shop@example.com"):to("ann@example.com"):text("Hi")
    :header("cc", 'bob@example.com, "Doe, Jane" <jane@example.com>'):header("BCC", "boss@example.com,")
    :header("Reply-To", "Help <help@example.com>"):header(" To ", "eve@example.com"):header("Subject", "Your order")
    :header("X-Order", "7, 8")
  T.same(m:all_recipients(), { "ann@example.com", "eve@example.com", "bob@example.com", "jane@example.com", "boss@example.com" })
  local mime = m:to_mime()
  T.contains(mime, 'Cc: bob@example.com, "Doe, Jane" <jane@example.com>\r\n')
  T.contains(mime, "Reply-To: Help <help@example.com>\r\n")
  T.contains(mime, "Subject: Your order\r\n")
  T.contains(mime, "X-Order: 7, 8\r\n")
  T.eq(select(2, mime:gsub("Subject:", "")), 1)
  T.eq(("\n" .. mime:lower()):find("\n%s*bcc%s*:"), nil) -- (the letters alone may be in the random Message-ID)
  T.eq(mime:find("boss@", 1, true), nil)
  T.eq(Message.new():header("From", "Shop <new@example.com>")._from.email, "new@example.com")
  T.same(Message.new():header("Cc", [["A \"b\", c" <a@example.com>, d@example.com]]):all_recipients(), { "a@example.com", "d@example.com" })
  for _, name in ipairs({ "Bcc:", "X Order", "", "X-Order: 1" }) do
    local ok, why = pcall(function() Message.new():header(name, "a@example.com") end)
    T.eq(ok, false, name)
    T.contains(why, "Invalid email header name")
  end
  T.eq((pcall(function() Message.new():header("cc", "not an address") end)), false)
end)

T.test("a row's id sent to Studio or the console: up to the largest a database has, and no further", function()
  local JsonBody = require("lyn.http.json_body")
  local function id(text)
    return JsonBody.of(Request.new({ method = "POST", uri = "/", headers = { ["Content-Type"] = "application/json" }, body = '{"id":' .. text .. "}" })):row_id()
  end
  T.same({ id("7"), id('" +007 "'), id('"9223372036854775807"') }, { 7, 7, "9223372036854775807" })
  T.same({ id("0") == nil, id("null") == nil, id('""') == nil }, { true, true, true })
  for _, text in ipairs({ '"9223372036854775808"', '"10000000000000000000"', '"1.5"', '"-1"', '"x"', "1.5", "[1]" }) do
    local ok, err = pcall(id, text)
    T.eq(ok, false, text)
    T.eq(err.status, 422, text)
  end
end)

T.test("integer and numeric: a line break in the text is refused, it would be stored with it", function()
  local Validator = require("lyn.validation.validator")
  for _, rule in ipairs({ "integer", "numeric" }) do
    for value, fine in pairs({ ["12"] = true, [" 12 "] = true, ["-3"] = true, ["12\n"] = false, ["\r\n12"] = false, ["1\t"] = false }) do
      T.eq((pcall(Validator.validate, { n = value }, { n = rule })), fine, rule .. " " .. string.format("%q", value))
    end
  end
end)

T.test("a database file that is replaced or repaired while the app runs is the one it goes on with", function()
  local files = { ["app/boot.lua"] = "return function(project) Db.connect('sqlite:' .. project.root .. '/app.sqlite', { wal = true }) end",
    ["ui/pages/index.lynl"] = 'function Index()\n  return <p>{db("notes"):count()} notes</p>\nend\n' }
  S.with_app(files, function(t, _, dir)
    local Db, file = Lyn.Db, dir .. "/app.sqlite"
    local function another(path, notes) -- (as a migration in another program, or a backup, makes it)
      Db.connect("sqlite:" .. path, { name = "other" })
      Db.execute("CREATE TABLE notes (id INTEGER PRIMARY KEY)", nil, "other")
      for _ = 1, notes do Db.execute("INSERT INTO notes DEFAULT VALUES", nil, "other") end
      Db.disconnect("other")
    end
    another(file, 1)
    T.contains(t:get("/").body, "1 notes")
    for _, ending in ipairs({ "", "-wal", "-shm" }) do fs.remove(file .. ending) end
    T.contains(t:get("/").body, "1 notes", "no other file is there yet")
    another(file, 2)
    T.contains(t:get("/").body, "2 notes")
    -- A job and the scheduler's tasks look as well
    another(dir .. "/next.sqlite", 3)
    os.rename(dir .. "/next.sqlite", file)
    Lyn.Queue.work_next()
    T.eq(Db.table("notes"):count(), 3)
    another(dir .. "/next.sqlite", 4)
    os.rename(dir .. "/next.sqlite", file)
    Lyn.Schedule.run_due()
    T.eq(Db.table("notes"):count(), 4)
    -- Not in the middle of a transaction
    another(dir .. "/next.sqlite", 5)
    Db.transaction(function()
      os.rename(dir .. "/next.sqlite", file)
      Db.look_for_replaced_files()
      T.eq(Db.table("notes"):count(), 4)
    end)
    T.contains(t:get("/").body, "5 notes")
    -- Damaged, then put right
    for _, ending in ipairs({ "", "-wal", "-shm" }) do fs.remove(file .. ending) end
    fs.write_file(file, ("not a database "):rep(500))
    T.eq(t:get("/").status, 500)
    fs.remove(file)
    another(file, 6)
    T.contains(t:get("/").body, "6 notes")
  end)
end)

T.test("a database file that breaks: a limited read ends with the error, and a transaction doesn't go on in the next file", function()
  S.with_project({}, function(dir)
    local Db, file = Lyn.Db, dir .. "/a.sqlite"
    local function broken() -- (a page of the table is overwritten; what SQLite knows of the file is gone with the connection)
      Db.disconnect()
      fs.remove(file)
      Db.connect("sqlite:" .. file)
      Db.execute("CREATE TABLE good (n INTEGER)")
      Db.execute("CREATE TABLE bad (n INTEGER)")
      local page = Db.select_one("SELECT rootpage AS n FROM sqlite_master WHERE name = 'bad'").n
      local size = Db.select_one("PRAGMA page_size").page_size
      Db.disconnect()
      local f = assert(io.open(file, "r+b"))
      f:seek("set", (page - 1) * size)
      f:write(("\255"):rep(size))
      f:close()
      return Db.connect("sqlite:" .. file)
    end
    broken()
    -- (it ended the whole program where SQLite takes no closed connection, as on Linux)
    local ok, err = pcall(Db.read, "SELECT * FROM bad", nil, { seconds = 5, keep = 10 })
    T.eq(ok, false)
    T.contains(tostring(err), "malformed")
    T.same(Db.read("SELECT * FROM good", nil, { seconds = 5 }).count, 0, "the next query opens the file again")

    broken()
    local seen
    ok = pcall(Db.transaction, function()
      Db.execute("INSERT INTO good VALUES (1)")
      pcall(Db.select, "SELECT * FROM bad")
      seen = { pcall(Db.execute, "INSERT INTO good VALUES (2)") }
    end)
    T.eq(ok, false)
    T.eq(seen[1], false)
    T.contains(tostring(seen[2]), "can't go on")
    T.eq(Db.select_one("SELECT COUNT(*) AS n FROM good").n, 0)
    Db.transaction(function() Db.execute("INSERT INTO good VALUES (3)") end)
    T.eq(Db.select_one("SELECT COUNT(*) AS n FROM good").n, 1)

    -- The words of such an error in a statement are no such error
    local conn = Db.connection()
    pcall(Db.select, "SELECT 'disk I/O error' FROM nowhere")
    T.eq(Db.connection(), conn)
  end)
end)
