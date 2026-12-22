-- What the profiler keeps of a request (Studio shows it and it is in a file): enough to see what happened, and no secret.
local T = require("harness")
local S = require("support")
local Lyn = require("lyn")
local Profiler = require("lyn.dev.profiler")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local Request, Response = Lyn.Request, Lyn.Response

local SECRET = [[S3cr"t&<é>'x/y]]
local MASK = Profiler.MASK

local FILES = {
  ["ui/pages/index.lynl"] = [[
-- @param email string
-- @param password string
function sign_in(email, password)
  local row = db("people"):where("email", email):where("password_hash", password):first()
  if not row then error("no account with " .. email .. " and " .. password) end
  return { ok = true }
end

function save(note)
  return note
end

function HomePage()
  return <button type="button" onClick={function() sign_in("a", "b") save("x") end}>Go</button>
end
]],
  ["ui/pages/reset.lynl"] = "-- @route('/reset/{token}')\nfunction ResetPage(token)\n  return <p>Reset {token}</p>\nend\n",
  ["ui/api/a.lynl"] = [[
-- @route('POST', '/api/echo')
-- @param req request
function api_echo(req)
  return { got = req:json(), access_token = "tok-in-answer" }
end

-- @route('GET', '/api/fail')
function api_fail(password)
  error("no account with " .. password)
end

-- @route('GET', '/api/go/{to}')
function api_go(to)
  return require("lyn.http.response").redirect("/reset/" .. to .. "?api_key=" .. to)
end

-- @route('POST', '/api/form')
-- @param req request
function api_form(req)
  return { ok = true }
end

-- @route('GET', '/api/page/{kind}')
function api_page(kind)
  local Response = require("lyn.http.response")
  if kind == "text" then return Response.text(("x"):rep(505) .. "é and more") end
  if kind == "image" then return Response.new(200, { ["Content-Type"] = "image/png" }, "\137PNG") end
  if kind == "broken" then return Response.new(200, { ["Content-Type"] = "application/json" }, '{"password":"hunter2-half') end
  if kind == "list" then return { { name = "Ada", token = "tok-in-list" } } end
  return Response.html('<input name="password" value="typed-secret"><input value="shown" name="city"><meta name="csrf-token" content="csrf-secret">')
end
]],
}

-- fn(t, entry): entry() is the newest request as the profiler has it, after a look for `secrets` anywhere in it and in
-- the file
local function profiled(fn)
  S.with_app(FILES, function(t, app, dir)
    Lyn.Db.connect("sqlite::memory:")
    Lyn.Db.statement("CREATE TABLE people (email TEXT, password_hash TEXT)")
    local profiler = app:profiler()
    fn(t, function(...)
      profiler:flush(true)
      local entry = profiler:entries()[1]
      local kept = json.encode(entry)
      local file = fs.read_file(profiler.file)
      for _, secret in ipairs({ ... }) do
        for _, form in ipairs({ secret, str.raw_url_encode(secret), str.url_encode(secret), json.encode(secret):sub(2, -2), str.escape_html(secret) }) do
          T.ok(not kept:find(form, 1, true), form .. " is in " .. kept)
          T.ok(not file:find(form, 1, true), form .. " is in the file")
        end
      end
      return entry
    end, profiler, dir)
  end)
end

T.test("profiler: a function's arguments, sent by position, go by the names of its parameters", function()
  profiled(function(t, entry)
    T.eq(t:rpc("ui.pages.index.sign_in", { "ada@example.com", SECRET }).status, 500)
    local e = entry(SECRET)
    T.same(e.params.body, { fn = "ui.pages.index.sign_in", args = { "ada@example.com", MASK } })
    T.same(e.params.rpc, e.params.body)
    T.eq(e.error, json.null)
    T.same(e.queries[1].bindings, { "ada@example.com", MASK })
    T.eq(e.queryCount, 1)
    T.eq(t:get("/api/fail?password=" .. str.url_encode(SECRET)).status, 500)
    e = entry(SECRET)
    T.contains(e.error, "no account with " .. MASK)
    T.contains(e.response.preview.error, "no account with " .. MASK)
    T.eq(e.params.query.password, MASK)
    -- Several calls at once, one of a function that isn't there: its texts can't be told apart
    t:post("/_lyn/rpc", { batch = { { fn = "ui.pages.index.sign_in", args = { "a", SECRET } }, { fn = "ui.pages.index.nothing", args = { SECRET, 5 } },
      { fn = "ui.pages.index.save", args = { { password = SECRET, note = "kept" } } }, "junk" } })
    T.same(entry(SECRET).params.body.batch, { { fn = "ui.pages.index.sign_in", args = { "a", MASK } }, { fn = "ui.pages.index.nothing", args = { MASK, 5 } },
      { fn = "ui.pages.index.save", args = { { password = MASK, note = "kept" } } }, "junk" })
  end)
end)

T.test("profiler: addresses, headers and cookies", function()
  profiled(function(t, entry)
    local url = str.url_encode(SECRET)
    t:get("/reset/" .. str.raw_url_encode(SECRET) .. "?next=/home&access_token=" .. url, { ["X-Api-Key"] = SECRET, Authorization = "Bearer " .. SECRET,
      Cookie = "a=" .. url, ["X-Refresh-Token"] = SECRET, Accept = "text/html" }):assert_ok()
    local e = entry(SECRET)
    T.same({ e.uri, e.path, e.params.route.token }, { "/reset/" .. MASK .. "?next=/home&access_token=" .. MASK, "/reset/" .. MASK, MASK })
    T.same({ e.headers["x-api-key"], e.headers.authorization, e.headers.cookie, e.headers["x-refresh-token"], e.headers.accept },
      { MASK, MASK, MASK, MASK, "text/html" })
    T.contains(e.response.preview, "<p>Reset " .. MASK .. "</p>")
    -- The page the visitor comes from, and where they are sent
    for _, from in ipairs({ "http://localhost:8000/reset/" .. str.raw_url_encode(SECRET), "/reset/" .. str.raw_url_encode(SECRET) .. "#x",
      "http://localhost:8000/?reset_token=" .. url }) do
      t:get("/", { Referer = from }):assert_ok()
      T.contains(entry(SECRET).headers.referer, MASK)
    end
    t:get("/", { Referer = "http://other.example" }):assert_ok()
    T.eq(entry().headers.referer, "http://other.example")
    t:get("/api/go/Value-of-9")
    e = entry()
    T.same({ e.status, e.response.headers.Location }, { 302, "/reset/" .. MASK .. "?api_key=" .. MASK })
  end)
end)

T.test("profiler: bodies that are JSON, forms, uploads, and what isn't what it says", function()
  profiled(function(t, entry)
    local function sent(kind, body)
      t:post("/api/form", body, { ["Content-Type"] = kind, ["Sec-Fetch-Site"] = "same-origin" })
      return entry(SECRET).params.body
    end
    t:post("/api/echo", { { user = "Ada", apiKey = SECRET, card = { cardNumber = SECRET, ssn = SECRET } } }):assert_ok()
    local e = entry(SECRET, "tok-in-answer")
    T.same(e.params.body, { { user = "Ada", apiKey = MASK, card = { cardNumber = MASK, ssn = MASK } } })
    T.same(e.response.preview, { got = { { user = "Ada", apiKey = MASK, card = { cardNumber = MASK, ssn = MASK } } }, access_token = MASK })
    T.same(sent("application/x-www-form-urlencoded", "city=Rome&password=" .. str.url_encode(SECRET)), { city = "Rome", password = MASK })
    -- Cut off, or not JSON at all
    T.eq(sent("text/plain", '{"city":"Rome","password":' .. json.encode(SECRET):sub(1, -2)), '{"city":"Rome","password":' .. MASK)
    T.eq(sent("text/plain", '{"a":1,"secrets":["' .. "x" .. '"], "b":2'), '{"a":1,"secrets":[' .. MASK)
    T.eq(sent("text/plain", '{"fn":"x","args":["a", "b"]'), '{"fn":"x","args":[' .. MASK)
    T.eq(sent("text/plain", '{"pin_token": 1234567, "n": 5'), '{"pin_token": ' .. MASK .. ', "n": 5')
    T.eq(sent("text/plain", "say \"hi\" to password=" .. "hunter2" .. "; ok"), "say \"hi\" to password=" .. MASK .. "; ok")
    T.eq(sent("text/plain", "hash $2y$10$abcdefghijklmnop and $argon2id$v=19$m=1$aa$bb and $lyn$pbkdf2-sha256$1$a$b and eyJhbGciOi.eyJzdWIi.c2ln"),
      ("hash M and M and M and M"):gsub("M", MASK))
    T.eq(sent("text/plain", "   "), json.null)
    T.eq(sent("text/plain", ("é"):rep(3000)), ("é"):rep(2048) .. "…", "whole characters")
    -- The parts of an upload that didn't say it is one
    T.eq(sent("text/plain", "--b\r\nContent-Disposition: form-data; name=\"city\"\r\n\r\nRome\r\n--b\r\nContent-Disposition: form-data; name=\"password\"\r\n\r\n"
      .. SECRET .. "\r\n--b\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\nkept\r\n--b--"),
      "--b\r\nContent-Disposition: form-data; name=\"city\"\r\n\r\nRome\r\n--b\r\nContent-Disposition: form-data; name=\"password\"\r\n\r\n"
      .. MASK .. "\r\n--b\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\nkept\r\n--b--")
    T.eq(sent("text/plain", 'name="token" and no value'), 'name="token" and no value')
    T.ok(sent("multipart/form-data; boundary=b", "--b\r\nContent-Disposition: form-data; name=\"password\"\r\n\r\n" .. SECRET .. "\r\n--b--"))
  end)
end)

T.test("profiler: answers that are pages, texts, files and broken JSON", function()
  profiled(function(t, entry)
    local function answer(kind, ...)
      t:get("/api/page/" .. kind):assert_ok()
      return entry(...).response.preview
    end
    local page = answer("html", "typed-secret", "csrf-secret")
    T.contains(page, '<input name="password" value="' .. MASK .. '"')
    T.contains(page, 'value="shown"')
    T.same(answer("list", "tok-in-list"), { { name = "Ada", token = MASK } })
    T.eq(answer("text"), ("x"):rep(505) .. "é and …")
    T.eq(answer("image"), json.null)
    T.eq(answer("broken", "hunter2-half"), '{"password":' .. MASK)
  end)
end)

T.test("profiler: secrets among the values of SQL statements, by their column", function()
  local profiler = Profiler.new(nil)
  local function bindings(sql, values)
    profiler:record(Request.new({ method = "GET", uri = "/" }), Response.html("ok"), {}, { { sql = sql, bindings = values } }, 1)
    return profiler:entries()[1].queries[1].bindings
  end
  for _, case in ipairs({
    { "INSERT INTO users (name, password_hash) VALUES (?, ?), (?, ?)", { "Ada", "h1", "Bob", "h2" }, { "Ada", MASK, "Bob", MASK } },
    { 'INSERT INTO users ("name", `api_token`, [n]) VALUES (?, ?, ?) ON CONFLICT DO UPDATE SET secret = ?, n = ?', { "Ada", "h1", 1, "h2", 2 }, { "Ada", MASK, 1, MASK, 2 } },
    { "INSERT INTO users (id, name, password) VALUES (1, ?, ?)", { "Ada", "h1" }, { "Ada", MASK } },
    { "INSERT INTO users (password, id, name) VALUES (?, 1, ?), ('x', 2, ?), (?, NULL, 'Bob')", { "h1", "Ada", "Eve", "h2" }, { MASK, "Ada", "Eve", MASK } },
    { "INSERT INTO users (name, password, n) VALUES (lower(trim(?, ?)), coalesce(?, 'a,b'), (? + 1))", { "Ada", " ", "h1", 5 }, { "Ada", " ", MASK, 5 } },
    { "insert or replace into users (note, token) values ('a, (? ''b', ?)", { "t1" }, { MASK } },
    { "REPLACE INTO users (n, token)\nVALUES (0, ?)", { "t1" }, { MASK } },
    { "-- (why?)\nINSERT /* a, ? */ INTO \"us(e?r)s\" (\"a?b\", [n,m], token) VALUES (1, -- 2, ?\n ?, ?)", { "x", "t1" }, { "x", MASK } },
    { "INSERT INTO users (id, token) VALUES (1, ?) ON CONFLICT (id) DO UPDATE SET n = ?, token = ? RETURNING id", { "t1", 2, "t2" }, { MASK, 2, MASK } },
    { "INSERT INTO users (id, token) VALUES (1 - 1, 4 / ?)", { "t1" }, { MASK } },
    { "INSERT INTO users (id, token) VALUES (1, ?, ?", { "t1", "more" }, { MASK, "more" } },
    { "INSERT INTO users (id, token) SELECT id, 1 FROM t WHERE token = ? AND name = 'open", { "t1" }, { MASK } },
    { "INSERT INTO t (a) VALUES (?) RETURNING id", { "x" }, { "x" } },
    { "SELECT * FROM users WHERE note = 'a ? b' AND token IN (?, ?) AND n > ?", { "t1", "t2", 3 }, { MASK, MASK, 3 } },
    { "UPDATE users SET \"password\" = ?, name LIKE ? WHERE id = ?", { "new", "A%", 7 }, { MASK, "A%", 7 } },
    { "SELECT ?", { "$2y$10$abcdefgh" }, { MASK } },
    { "SELECT ?, ?", { ("x"):rep(2000), true }, { ("x"):rep(1024) .. "…", true } },
  }) do
    T.same(bindings(case[1], case[2]), case[3], case[1])
  end
end)

T.test("profiler: large and odd values are cut, the oldest requests go, and a broken file is a fresh start", function()
  local wide, deep = {}, "bottom"
  for i = 1, 300 do wide["k" .. i] = i end
  for _ = 1, 20 do deep = { deep } end
  local dir = fs.mkdtemp("lyn-profiler")
  local profiler = Profiler.new(dir)
  local function record(body, uri)
    local request = Request.new({ method = "POST", uri = uri or "/", headers = { ["Content-Type"] = "application/json" }, body = json.encode(body) })
    return profiler:record(request, Response.json({}), {}, {}, 1.239, nil)
  end
  local entry = record({ wide = wide, deep = deep, long = ("x"):rep(5000) })
  T.eq(#str.keys(entry.params.body.wide), Profiler.PREVIEW_ITEMS + 1)
  T.eq(entry.params.body.wide["…"], "…")
  T.ok(json.encode(entry.params.body.deep):find("…", 1, true))
  T.eq(#entry.params.body.long, 1024 + #"…")
  T.eq(entry.durationMs, 1.239)
  for i = 1, Profiler.MAX_ENTRIES + 5 do record({}, "/" .. i) end
  T.eq(#profiler:entries(), Profiler.MAX_ENTRIES)
  T.eq(profiler:entries()[1].path, "/" .. (Profiler.MAX_ENTRIES + 5))
  profiler:flush(true)
  T.eq(fs.stat(profiler.file).mode % 512, tonumber("600", 8), "for this user only")
  T.eq(#Profiler.new(dir):entries(), Profiler.MAX_ENTRIES, "read again at the next start")
  -- A request with something in it that can't be written goes; the others stay
  profiler:entries()[2].odd = print
  profiler:save()
  T.eq(#Profiler.new(dir):entries(), Profiler.MAX_ENTRIES - 1)
  for _, text in ipairs({ "{", "5", '{"entries":5}', "" }) do
    fs.write_file(profiler.file, text)
    T.eq(#Profiler.new(dir):entries(), 0, text)
  end
  fs.rm_rf(dir)
end)
