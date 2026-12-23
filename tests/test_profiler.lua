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
    -- An address in an address, however it is encoded
    for _, next_page in ipairs({ "/x?reset_token=" .. url, str.url_encode("/x?reset_token=" .. url), str.url_encode(str.url_encode("/x?a=1&reset_token=" .. url)) }) do
      t:get("/?next=" .. next_page, { Referer = "http://localhost:8000/?back=" .. next_page }):assert_ok()
      e = entry(SECRET)
      T.same({ e.uri, e.headers.referer }, { "/?next=" .. MASK, "http://localhost:8000/?back=" .. MASK })
      T.contains(e.params.query.next, MASK)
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
    { "-- (why?)\nINSERT /* a, ? */ INTO \"us(e?r)s\" (\"a?b\", [n m], token) VALUES (1, -- 2, ?\n ?, ?)", { "x", "t1" }, { "x", MASK } },
    { "INSERT INTO users (id, token) VALUES (1, ?) ON CONFLICT (id) DO UPDATE SET n = ?, token = ? RETURNING id", { "t1", 2, "t2" }, { MASK, 2, MASK } },
    { "INSERT INTO users (id, token) VALUES (1 - 1, 4 / ?)", { "t1" }, { MASK } },
    { "INSERT INTO users (id, token) VALUES (1, ?, ?", { "t1", "more" }, { MASK, MASK } },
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

-- lyn-php has the same cases, for its SqlPlaceholders
T.test("profiler: which column each ? of a statement belongs to", function()
  local Placeholders = require("lyn.dev.sql_placeholders")
  local function numbered(format, count)
    local out = {}
    for i = 1, count do out[i] = format:format(i) end
    return out
  end
  local function columns(sql, count)
    local out = {}
    for i, names in ipairs(Placeholders.columns(sql, count)) do out[i] = table.concat(names, "+") end
    return table.concat(out, " ")
  end
  for _, case in ipairs({
    { "INSERT INTO t (a, secret) VALUES (1, ?), (?, lower(?))", "secret a secret" },
    { [=[INSERT INTO "my db"."my (t)" ("a, b", "secret"" (x)") VALUES (1, ?)]=], [=[secret" (x)]=], 1 },
    { [=[INSERT INTO `s`.`t` (`a`, `VALUES`, `secret`) VALUES (1, 2, ?)]=], [=[secret]=] },
    { [=[INSERT INTO [dbo].[my t] ([a], [secret (x)]) OUTPUT inserted.id VALUES (1, ?)]=], [=[secret (x)]=], 1 },
    { "insert\n into\tt(a,secret)values(1,?)", [=[secret]=] },
    { [=[INSERT INTO t ("ключ", пароль) VALUES (1, ?)]=], [=[пароль]=] },
    { [=[INSERT OR REPLACE INTO t (a, secret) VALUES (1, ?)]=], [=[secret]=] },
    { [=[INSERT IGNORE INTO t (a, secret) VALUE (1, ?)]=], [=[secret]=] },
    { [=[REPLACE INTO t (a, secret) VALUES (1, ?)]=], [=[secret]=] },
    { [=[INSERT INTO t AS x (a, secret) OVERRIDING SYSTEM VALUE VALUES (1, ?)]=], [=[secret]=] },
    { [=[INSERT INTO t (a, secret) VALUES (1, ?) ON CONFLICT (a) DO UPDATE SET b = ?, secret = excluded.secret, c = ? RETURNING id]=], [=[secret b c]=] },
    { [=[INSERT INTO t (a, secret) VALUES (1, ?) ON DUPLICATE KEY UPDATE a = VALUES(a), secret = ?, b = ?]=], [=[secret secret b]=] },
    { [=[INSERT INTO t SET a = ?, secret = ?]=], [=[a secret]=] },
    { [=[INSERT INTO t (a, secret, b) SELECT 1, ?, ? FROM u WHERE id = ? UNION ALL SELECT ?, ?, 3]=], [=[secret b id a secret]=] },
    { [=[INSERT INTO t (a, secret) (SELECT 1, ? FROM u WHERE id = ?)]=], [=[secret id]=] },
    { [=[WITH u AS (SELECT id FROM v WHERE n = ?) INSERT INTO t (a, secret) SELECT id, ? FROM u]=], [=[n secret]=] },
    { [=[INSERT INTO t (a, secret) WITH u AS (SELECT 1 WHERE n = ?) SELECT 1, ? FROM u]=], [=[n secret]=] },
    { [=[INSERT INTO a (x, y) VALUES (?, ?); UPDATE b SET z = ?]=], [=[x y z]=] },
    { [=[INSERT INTO t DEFAULT VALUES]=], "" },
    { [=[INSERT INTO t VALUES (1, ?, ?)]=], [=[? ?]=] },
    { [=[INSERT INTO t SELECT ?, ? FROM u WHERE id = ?]=], [=[? ? id]=] },
    { [=[INSERT INTO t (a) VALUES (?, ?)]=], [=[a ?]=] },
    { [=[INSERT INTO t]=], "" },
    { [=[INSERT]=], "" },
    { [=[MERGE INTO t USING (SELECT ? AS [a], ? AS [secret]) AS [s] ON (t.a = s.a) WHEN NOT MATCHED THEN INSERT ([a], [secret]) VALUES ([s].[a], ?);]=], [=[a secret secret]=] },
    { [=[MERGE INTO t USING (VALUES (1, ?, ?), (?, ?, ?)) AS s (a, secret, b) ON t.a = s.a]=], [=[secret b a secret b]=] },
    { [=[SELECT * FROM (VALUES (?, ?)) v]=], [=[? ?]=] },
    { [=[SELECT * FROM (VALUES ROW(?, 1), ROW(2, ?)) AS v (a, secret)]=], [=[a+? secret+?]=] },
    { [=[SELECT * FROM t WHERE a = 1 AND "t"."secret" = ? OR b <> ? LIMIT ? OFFSET ?]=], [=[secret b  ]=] },
    { [=[SELECT * FROM t WHERE secret IN (?, ?) AND b NOT IN (?) AND c NOT LIKE ? AND ? < d]=], [=[secret secret b c d]=] },
    { [=[SELECT * FROM t WHERE secret BETWEEN ? AND ? AND ? = b]=], [=[secret secret b]=] },
    { [=[UPDATE t SET a = a + ?, secret = COALESCE(?, secret), b = CASE WHEN c = ? THEN ? ELSE b END WHERE LOWER(d) = ?]=], [=[a secret b+c b d]=] },
    { [=[UPDATE t SET a = REPLACE(a, ?, ?), b = INSERT(b, 1, 2, ?), secret = ?]=], [=[a a b secret]=] },
    { [=[SELECT * FROM t WHERE LOWER(?) = secret]=], [=[secret]=] },
    { [=[SELECT * FROM t WHERE CAST(? AS TEXT) = secret]=], [=[secret+TEXT]=] },
    { [=[SELECT ?, secret FROM t WHERE x->>'a' = ? AND data ?? 'k' AND e = ?]=], [=[ x e]=] },
    { [=[SELECT '?', "a?", `b?` FROM t WHERE a = $$ ? $$ AND b = $x$ ? $$ $x$ AND c = ? /* ? */ -- ?]=], [=[c]=] },
    { "INSERT INTO t (a, secret, b) VALUES ('x, (?', ?, NULL), (?, 'it''s', ?)", "secret a b" },
    { "INSERT INTO t (a, secret, b) VALUES (COALESCE(?, 1, 2), LOWER(?), ?)", "a secret b" },
    { "INSERT INTO t (a, b, secret) VALUES (?, -1.5e3, ?),(?,?,?)", "a secret a b secret" },
    { "INSERT INTO t (a, tags, secret) VALUES (1, ARRAY[?, ?], ?)", "tags tags secret" },
    { "INSERT INTO t (a, secret) VALUES (CASE WHEN ? THEN 1 ELSE 2 END, ?)", "a secret" },
    { "INSERT INTO t (a, owner) VALUES (?, (SELECT id FROM u WHERE token = ?))", "a owner+token" },
    -- Several columns at once, by their place where it tells (lyn-php names all of them there)
    { "SELECT * FROM t WHERE (secret, a) = (?, ?) AND b = ?", "secret a b" },
    { "SELECT * FROM t WHERE (secret, a) IN ((?, ?), (?, ?)) AND b = ?", "secret a secret a b" },
    { "SELECT * FROM t WHERE (secret, a) NOT IN ((?, ?)) AND (b, LOWER(secret)) <> (?, ?)", "secret a b secret" },
    { "SELECT * FROM t WHERE (?, ?) = (secret, a)", "secret+a secret+a" },
    { "SELECT * FROM t WHERE (a, secret) = (SELECT ?, ? FROM u WHERE n = ?)", "a+secret a+secret a+secret+n" },
    { "SELECT * FROM t WHERE (a) = (?) AND ((secret, a)) = (?, ?)", "a secret+a secret+a" },
    { "SELECT * FROM t WHERE (a || secret, b) = (?, ?) AND (a, ?) = (?, secret)", "a+secret+b a+secret+b secret+a a+secret" },
    { "SELECT * FROM t WHERE f(a, secret) = (?, ?) AND (a, b, secret) = (?, ?)", "a+secret a+secret a b" },
    { "SELECT * FROM t WHERE (a, b) = (?, ?, ?)", "a b ?", 3 },
    { "UPDATE t SET (a, secret) = (?, ?), b = ?", "a secret b" },
    { "UPDATE t SET (secret, a) = ROW(?, ?), b = ?", "secret a b" },
    -- All columns of the expression, on both sides
    { "SELECT * FROM t WHERE COALESCE(secret, '') = ? AND COALESCE(secret, a) = LOWER(?) AND ? = COALESCE(a, secret)", "secret secret+a a+secret" },
    { "SELECT * FROM t WHERE COALESCE(a, secret) = (?)", "a+secret" },
    { "UPDATE t SET tags = ARRAY[?, ?], secret = ARRAY[?]", "tags tags secret" },
    { "SELECT * FROM t WHERE ? = LOWER(t.secret) OR ? = b", "secret b" },
    { "SELECT * FROM t WHERE secret || a = ? AND ? IN (b, secret)", "secret+a b+secret" },
    { "SELECT * FROM t WHERE (a = ? OR secret = ?) AND NOT (secret = 1 AND a = 2) AND b = ?", "a secret b" },
    { "SELECT * FROM t WHERE secret IS NOT DISTINCT FROM ? AND SUBSTRING(secret FROM ? FOR 2) = b", "secret b+secret" },
    { "SELECT * FROM t WHERE ? = (SELECT secret FROM u WHERE id = ? LIMIT 1) AND a = ?::text", "secret id a" },
    { "SELECT ARRAY[?], b FROM t WHERE secret && ARRAY[?] AND ARRAY[?, 1] = a AND secret = ANY(ARRAY[?])", " secret a secret" },
    { "SELECT * FROM t WHERE a = ? :: secret AND CASE secret WHEN 1 THEN b END = ?", "a b" },
    { "SELECT * FROM t WHERE ? = (SELECT * FROM u WHERE n = ?) AND a IN (SELECT u.* FROM u) AND a = 2 * ?", "? n a" },
    { "SELECT * FROM t WHERE (SELECT a, secret FROM u) = (?, ?)", "a+secret a+secret" },
    { "UPDATE t SET a = ARRAY[?], secret = ARRAY[b, ?]", "a secret+b" },
    { "SELECT * FROM t WHERE CASE secret WHEN ? THEN 1 WHEN ? THEN ? ELSE ? END = b", "b+secret b+secret b b" },
    { "SELECT * FROM t WHERE CASE ? WHEN 1 THEN 2 WHEN secret THEN a END = b", "b+secret" },
    { "SELECT CASE WHEN secret = ? AND c = ? THEN b WHEN c = ? THEN ? END, CASE a WHEN 1 THEN 2 WHEN ? END FROM t", "secret c c  a" },
    { "SELECT * FROM t WHERE at > TIMESTAMP WITH TIME ZONE ? AND secret = ?", "at+TIMESTAMP+TIME+ZONE secret" },
    -- Every SELECT that an INSERT stores
    { "INSERT INTO t (a, secret) SELECT ?, ? UNION SELECT ?, ? INTERSECT SELECT ?, ?", "a secret a secret a secret" },
    { "INSERT INTO t (a, secret) (SELECT ?, ?) UNION ALL ((SELECT ?, ?)) ORDER BY 1 LIMIT ?", "a secret a secret " },
    { "INSERT INTO t (a, secret) SELECT u.*, ? FROM u", "?" },
    { "INSERT INTO t (a, secret) SELECT 1, 2 * ? FROM u ON CONFLICT (a) DO UPDATE SET b = ?", "secret b" },
    { "INSERT INTO t (a, secret) (VALUES (?, ?))", "a secret" },
    { "INSERT INTO t (secret) SELECT 1; SELECT b = ?", "b" },
    -- A table made on the spot: where its values go isn't followed
    { "INSERT INTO t (a, secret) WITH u AS (SELECT ?) SELECT x, ? FROM u", "? secret" },
    { "INSERT INTO t (a, secret) WITH u AS (SELECT ? AS x, ? AS y WHERE n = ?), v AS (SELECT 1) SELECT x, ? FROM u", "?+x ?+y n secret" },
    { "INSERT INTO t (a, secret) WITH u (x, secret) AS (VALUES (?, 1)) VALUES (?, ?)", "x+secret+? a secret" },
    { "UPDATE t SET secret = v.x FROM (SELECT ? AS x FROM w WHERE n = ?) v WHERE t.id = ?", "?+x n id" },
    { "SELECT COUNT(*) FROM (SELECT * FROM t WHERE a = ? AND secret = ?) AS s JOIN unnest(?) AS token ON b = ?", "a secret ?+token b" },
    { "WITH secrets AS (INSERT INTO t (a, secret) VALUES (?, ?) RETURNING id), d AS (UPDATE t SET a = ?, secret = ? WHERE b = ?) SELECT 1", "a secret a secret b" },
    { "MERGE INTO t USING (SELECT 1 AS b, ?) AS s ON (t.a = s.a) WHEN MATCHED THEN UPDATE SET c = ?", "? c" },
    -- The key of a secret in JSON, and a function that says what it takes
    { "SELECT * FROM t WHERE data->>'secret' = ? AND data->>'a' = ? AND b = 'secret'", "data+'secret' data" },
    { "UPDATE t SET data = json_set(data, '$.secret', ?), b = ? WHERE kind = 'secret' AND c = ?", "data+'$.secret' b c" },
    { "SELECT * FROM t WHERE (data->>'secret', a) = (?, ?)", "data+'secret'+a data+'secret'+a" },
    { "SELECT set_secret(?, ?), LOWER(?)", "set_secret set_secret " },
    { "SELECT '" .. ("secret"):rep(40) .. "' || ?", "" },
    -- Another name for a column
    { "WITH u AS (SELECT LOWER(secret) AS s, b AS c FROM t AS b) SELECT * FROM u WHERE s = ? AND C = ?", "s+secret C+b" },
    { "SELECT x AS y, CAST(b AS y) FROM (SELECT secret AS X FROM t) AS u WHERE y = ? AND b = ?", "y+x+secret b" },
    { "SELECT " .. table.concat(numbered("c%d AS k", 60), ", ") .. " WHERE k = ?", "k+" .. table.concat(numbered("c%d", 49), "+") .. "+?" },
    -- A query of all columns: which one it gives isn't said
    { "SELECT 1 FROM t WHERE (SELECT * FROM u) = ? AND a = ?", "? a" },
    { "SELECT 1 FROM t WHERE ? IN (SELECT u.* FROM u) AND ? = (SELECT COUNT(*) FROM u)", "? " },
    { "SELECT 1 FROM t WHERE ? IN (SELECT a, * FROM u) OR ? IN (SELECT DISTINCT * FROM u) OR ? IN (TABLE u) OR 2 * ? = b", "a+? ? ?+TABLE+u b" },
    -- What a function makes rows of
    { "UPDATE t SET secret = u.s FROM unnest(?, ?) AS u (id, s) WHERE t.id = u.id AND b = ?", "?+id+s ?+id+s b" },
    { "SELECT * FROM login(?, LOWER(?)) WHERE a = ?", "? ? a" },
  }) do
    local sql, expected = case[1], case[2]
    -- (an unread one says "?" for each: the count is that of the names expected)
    local count = case[3] or expected == "" and (sql:find("?", 1, true) and 1 or 0) or #str.split(expected, " ")
    T.eq(columns(sql, count), expected, sql)
  end

  -- In SQLite \' ends a text, elsewhere it may not: the number of values tells which it is
  T.eq(columns([[INSERT INTO t (a, b) VALUES ('x\', ?)]], 1), "b")
  T.eq(columns([[INSERT INTO t (a, b, secret) VALUES ('x\'?', 2, ?)]], 1), "secret")
  for times = 1, 3 do T.eq(columns("UPDATE t SET a = '" .. ("it\\'s ?"):rep(times) .. "', secret = ?", 1), "secret", times) end
  -- Another number of values than placeholders, or a statement too long to be read: nothing is said
  T.eq(columns("SELECT 1 WHERE a = ?", 3), "? ? ?")
  T.eq(columns("UPDATE t SET a = '" .. ("x"):rep(200000) .. "', secret = ?", 1), "?")
  -- Both can be: a value has the columns of either
  T.eq(columns("INSERT INTO t (a, secret, b) VALUES ('x\\',\\'', ?, 1) ON CONFLICT DO UPDATE SET c = ?", 2), "b+secret c")
  -- Words and brackets where they can't be: the statement is wrong, or was misread, and nothing is said
  for _, sql in ipairs({ ")) ] END , ? (", "SELECT CASE a ? THEN 1 SELECT ? ; ELSE 3 END", "CASE 0 ? ELSE UPDATE THEN USING (THEN",
    "SELECT CASE a WHEN 1 THEN ? SELECT ? END", "SELECT CASE a WHEN ? THEN 1 FROM t", "CASE [ ? ] THEN INSERT INSERT t (a) THEN",
    "SELECT 1 WHERE a = ?) OR b = ?", "SELECT 1 WHERE a = (? ; b = ?", "INSERT INTO t (a, b) VALUES (?, ?", "INSERT INTO t (a, b) VALUES (? ; ?)",
    "SELECT (CASE WHEN a = ?) FROM t" }) do
    local marks = select(2, sql:gsub("%?", ""))
    T.eq(columns(sql, marks), str.trim(("? "):rep(marks)), sql)
  end
  T.eq(columns("INSERT INTO t (a, secret) VALUES ('it''s ?', ?)", 1), "secret")
  T.eq(columns("-- nobody ends this", 0), "")
  T.eq(columns("SELECT 1 /* nor this ?", 0), "")
  -- A text without an end began somewhere else than it looks; ?1 says itself which value it gets, and so may a name
  for _, sql in ipairs({ "SELECT 'nor this ?", "SELECT 1 # it's\n WHERE a = ?", "SELECT 1 WHERE $x$ = $y$ AND a = ?", 'SELECT "a = ?',
    "SELECT `a = ?", "SELECT 1 WHERE a = ?1", "SELECT 1 WHERE a = :a" }) do
    T.eq(columns(sql, 1), "?", sql)
  end

  -- One with more names than are kept, and those that would take for ever
  local names = {}
  for i = 1, 60 do names[i] = "c" .. i end
  T.contains(columns("SELECT 1 WHERE f(" .. table.concat(names, ", ") .. ", secret) = ?", 1), "c50+?")
  T.contains(columns("SELECT 1 WHERE ? = " .. table.concat(names, " + ") .. " + secret", 1), "c50+?")
  -- A request waits for these: none may take long (they do while tests/coverage.lua notes each line: then short ones)
  local measured = not os.getenv("LYN_COVERAGE_DIR")
  local length = measured and 190000 or 5000
  local function soon(sql)
    local since = os.clock()
    local found = Placeholders.columns(sql, select(2, sql:gsub("%?", "")))
    local took = os.clock() - since
    T.ok(not measured or took < 2, sql:sub(1, 40) .. " took " .. took .. " s")
    return found
  end
  for part, start in pairs({ ["("] = "", ["CASE "] = "", ["[x"] = "", ["? "] = "", ["? a "] = "", [":a"] = "", ["INSERT("] = "",
    ["INSERT(a "] = "", ["REPLACE(a,"] = "", ["INSERT INTO t OUTPUT a "] = "", ["$a "] = "", ["(?)"] = "", ["VALUES (?),"] = "",
    ["(VALUES (?)) AS s (a) "] = "", ["CASE a WHEN ? END "] = "", ["CASE WHEN ? THEN "] = "", ["(a,b) IN ((?,?)) "] = "",
    ["UNION SELECT ?, ? "] = "INSERT INTO t (a, b) SELECT 1, 2 ", ["?,"] = ("a = ("):rep(490), b = ("? "):rep(40000),
    ["f(a,b,c,d,e,f)+"] = ("? + "):rep(20000), ["(?,?),"] = "(a,b) IN (" }) do
    soon(start .. part:rep(math.floor(length / #part)))
  end
  local nested, equal, tags = {}, {}, {}
  for i = 1, 490 do nested[i] = "a" .. i .. " = (" end
  for i = 1, measured and 18000 or 200 do equal[i], tags[i] = "b" .. i .. "=?", "$a" .. i .. "$" end
  soon(table.concat(nested) .. table.concat(equal, ","))
  soon(table.concat(tags, " "))
  soon((("("):rep(400) .. "a,b,?" .. (")"):rep(400) .. "="):rep(measured and 200 or 2))

  -- Fifty names that stand for fifty others each, in thousands of brackets
  local renamed, those, brackets = {}, numbered("k%d", 50), numbered("(b%d = ?)", measured and 3000 or 60)
  for k = 1, 50 do renamed[k] = table.concat(numbered("c" .. k .. "x%d", 50), "+") .. " AS k" .. k end
  local found = soon("SELECT " .. table.concat(renamed, ", ") .. " WHERE " .. table.concat(those, "+") .. " = " .. table.concat(brackets, "+"))
  T.eq(#found, #brackets)
  T.contains(table.concat(found[#found], "+"), "+?", "more names than are kept: not all are known")

  local many = Placeholders.columns("INSERT INTO t (a, secret) VALUES " .. ("(?, ?),"):rep(5000) .. "(1, 2) -- '" .. ("x"):rep(50000), 10000)
  T.same({ #many, many[9999][1], many[10000][1] }, { 10000, "a", "secret" })
  for _, part in ipairs({ "it''s ", "\\'" }) do
    T.eq(columns("UPDATE t SET a = '" .. part:rep(30000) .. "', secret = ?", 1), "secret")
  end
  for start, part in pairs({ ["("] = "(", ["VALUES ("] = "(", ["CASE "] = "CASE ", x = "[x" }) do -- too many to be read
    T.eq(columns(start .. part:rep(math.floor(length / #part)) .. " ?", 1), "?", part)
  end
end)

T.test("profiler: a long statement takes little memory, and a value of an unknown column doesn't stay", function()
  profiled(function(_, _, profiler)
    local function bindings(sql, given)
      local entry = profiler:record(Request.new({ uri = "/" }), Response.text("ok"), {},
        { { sql = sql, bindings = given, durationMs = 1, rows = 0 } }, 1)
      return entry.queries[1].bindings, entry.queries[1].sql
    end
    T.same(bindings("INSERT INTO users VALUES (?, ?, ?)", { 7, "Ann", SECRET }), { 7, MASK, MASK })
    T.same(bindings("UPDATE users SET name = ? WHERE ? = token", { "Ann", SECRET }), { "Ann", MASK })
    for sql, shown in pairs({
      ["SELECT 1 FROM t WHERE data->>'token' = ? AND name = ?"] = "Ann", ["UPDATE t SET data = json_set(data, '$.password', ?), name = ?"] = "Ann",
      ["SELECT k FROM (SELECT token AS k FROM t) WHERE k = ? AND name = ?"] = "Ann", ["SELECT set_password(?), ?"] = "Ann",
      ["SELECT 1 FROM t WHERE (a = ? AND name = ?"] = MASK, ["SELECT 1 FROM t WHERE a = ?) AND name = ?"] = MASK,
      ["SELECT * FROM login(?) WHERE name = ?"] = "Ann",
    }) do
      T.same(bindings(sql, { SECRET, "Ann" }), { MASK, shown }, sql)
    end
    T.eq(bindings("SELECT * FROM users WHERE (name, token) IN ((?, ?))", { "Ann", SECRET })[2], MASK)
    T.same(bindings("INSERT INTO users (name, password) SELECT ?, ?", { "Ann", SECRET }), { "Ann", MASK })
    T.same(bindings("UPDATE jobs SET target = ?", { "app:S3cr/et@1@cache.example" }), { MASK .. "@cache.example" })
    local _, shown = bindings("UPDATE jobs SET target = 'redis://app:S3cr/et@1@cache' WHERE mail = 'ann@x.example'", {})
    T.eq(shown, "UPDATE jobs SET target = 'redis://" .. MASK .. "@cache' WHERE mail = 'ann@x.example'")

    local long = "INSERT INTO notes (body) VALUES (('" .. ("x"):rep(5 * 1024 * 1024) .. "', ?"
    collectgarbage()
    local before = collectgarbage("count")
    collectgarbage("stop")
    local got = bindings(long, { SECRET })
    local used = collectgarbage("count") - before
    collectgarbage("restart")
    T.same(got, { MASK })
    T.ok(used < 40 * 1024, math.floor(used) .. " KB for a statement of 5 MB")
  end)
end)

T.test("profiler: the password of an address in a body, a header, an answer and an error", function()
  profiled(function(_, _, profiler)
    local address = "redis://app:S3cr/et@1@cache.example"
    local entry = profiler:record(
      Request.new({ method = "POST", uri = "/", headers = { ["content-type"] = "application/json", ["x-upstream"] = address },
        body = json.encode({ dsn = address, to = "ann@x.example" }) }),
      Response.new(200, { ["Content-Type"] = "application/json" }, '{"to":"ann@x.example","dsn":"' .. address .. '","cc":"bob@x.example'),
      {}, {}, 1, "can't reach " .. address)
    T.ok(not json.encode(entry):find("S3cr", 1, true), json.encode(entry))
    T.eq(entry.params.body.to, "ann@x.example")
    T.contains(entry.response.preview, '{"to":"ann@x.example","dsn":"redis://')
    T.contains(entry.response.preview, '@cache.example","cc":"bob@x.example')
    T.contains(entry.error, "@cache.example")
  end)
end)

T.test("profiler: a statement of megabytes isn't kept whole, nor half of a secret in it", function()
  local profiler = Profiler.new(nil)
  local function kept(sql)
    local request = Request.new({ method = "POST", uri = "/", headers = { ["Content-Type"] = "application/json" }, body = '{"password":"hunter2-secret"}' })
    profiler:record(request, Response.html("ok"), {}, { { sql = sql, bindings = {} } }, 1)
    return profiler:entries()[1].queries[1].sql
  end
  local text = kept("SELECT '" .. ("é"):rep(1000000) .. "'")
  local note = "… (cut at 100,000 characters)"
  T.ok(text == "SELECT '" .. ("é"):rep(100000 - 8) .. note, #text)
  T.ok(kept(("😀"):rep(100000)) == ("😀"):rep(100000), "as long as it may be")
  T.ok(kept(("😀"):rep(100001)) == ("😀"):rep(100000) .. note, "one more")
  T.ok(kept(("x"):rep(99990) .. "redis://app:S3cr@cache") == ("x"):rep(99990) .. "redis://" .. MASK:sub(1, 6) .. note)
  text = kept(("x"):rep(100000 - 7) .. "hunter2-secret and more")
  T.ok(not text:find("hunt", 1, true), text:sub(-40))
  T.eq(kept("SELECT 'hunter2-secret'"), "SELECT '" .. MASK .. "'")
end)
