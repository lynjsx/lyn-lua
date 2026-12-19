-- What an app's own tests use: AppTester's upload, live and browser helpers, and `lynlua test`.
local T = require("harness")
local Lyn = require("lyn")
local AppTester = require("lyn.testing.app_tester")
local UploadedFile = require("lyn.http.uploaded_file")
local ChildProcess = require("lyn.util.child_process")
local fs = require("lyn.util.fs")

local function write(dir, files)
  for rel, src in pairs(files) do fs.write_file(fs.join(dir, rel), src) end
end

local function make_app(files)
  Lyn.reset_all()
  local dir = fs.realpath(fs.mkdtemp("lyn-apptest"))
  files["lyn.json"] = files["lyn.json"] or '{ "bootstrap": "bootstrap.lua" }'
  write(dir, files)
  return Lyn.App.new(Lyn.Project.from_config(fs.join(dir, "lyn.json"))), dir
end

T.test("AppTester:upload sends files and fields as a browser's form does", function()
  local app = make_app({
    ["bootstrap.lua"] = "return function() end",
    ["ui/api.lynl"] = [[
-- @route('POST', '/api/up')
-- @param pic UploadedFile
-- @param req Request
function up(note, pic, req)
  local docs = req.files["docs"] or req.files["docs[]"]
  return { note = note, name = pic.name, type = pic.mime_type, size = #pic:contents(), docs = #docs, second = docs[2]:contents() }
end
]],
  })
  local t = AppTester.new(app)
  local bytes = "\0\1\r\n--x\r\n\255"
  local got = t:upload("/api/up", {
    pic = UploadedFile.fake('a "b".png', bytes, "image/png"),
    docs = { { name = "1.txt", content = "one", type = "text/plain" }, { name = "2.txt", content = "two" } },
  }, { note = "Grüße" }):assert_ok():json()
  T.eq(got.note, "Grüße")
  T.eq(got.size, #bytes)
  T.eq(got.type, "image/png")
  T.eq(got.docs, 2)
  T.eq(got.second, "two")
  T.err(function() t:upload("/api/up", { pic = "bytes" }) end, "UploadedFile.fake")
end)

local BOARD = {
  ["bootstrap.lua"] = [[
return function(project)
  Db.connect("sqlite::memory:")
  Schema.create("notes", function(t) t:id(); t:string("title") end)
  Schema.create("users", function(t) t:id(); t:string("name"); t:string("role") end)
  db("users"):insert({ id = 1, name = "Ann", role = "admin" })
  Live.watch("notes")
  Live.channel("staff", function(user) return user ~= nil end)
end]],
  ["ui/pages/index.lynl"] = [[
function list_notes()
  return db("notes"):order_by("id"):get()
end

function add_note(title)
  validate({ title = title }, { title = "required" })
  db("notes"):insert({ title = title })
  return { ok = true }
end

function HomePage()
  local msg = ""
  local notes = live(list_notes())
  return (
    <main>
      <button id="add" onClick={function()
        add_note("from the browser")
        msg = "saved"
      end}>Add</button>
      <i>{msg}</i>
      <ul>{table_map(notes, function(n)
        return <li key={n.id}>{n.title}</li>
      end)}</ul>
    </main>
  )
end
]],
  ["ui/pages/me.lynl"] = "-- @auth\nfunction MePage()\n  return (<b>hello {Auth.user().name}</b>)\nend\n",
  ["ui/pages/login.lynl"] = "function LoginPage()\n  return (<b>please sign in</b>)\nend\n",
}

T.test("AppTester:live and live_events show what a page would be told", function()
  local t = AppTester.new((make_app(BOARD)))
  local events, at = t:live_events("table:notes")
  T.eq(#events, 0)
  Lyn.Db.table("notes"):insert({ title = "x" })
  events, at = t:live_events({ "table:notes" }, at)
  T.eq(#events, 1)
  T.eq(events[1].channel, "table:notes")
  T.eq(#(t:live_events("table:notes", at)), 0)
  t:live("staff"):assert_status(403)
  t:acting_as({ id = 1 }):live("staff"):assert_ok()
end)

T.test("The test browser calls server functions, sees live updates and keeps its sign-in", function()
  local app = make_app(BOARD)
  local t = AppTester.new(app)
  local info = t:browser("/", [[
    assert.equal($$('li').length, 0);
    $('#add').click();
    await until(() => $('i').textContent === 'saved');
    await until(() => $$('li').length === 1);
    assert.equal($('li').textContent, 'from the browser');
  ]])
  T.contains(info.text, "from the browser")
  T.eq(info.status, 200)
  T.eq(Lyn.Db.table("notes"):count(), 1, "the test sees the browser's row")
  -- redirects are followed; signing in on the tester signs the browser in
  info = t:browser("/me")
  T.eq(info.url:match("^[^?]+"), "/login")
  T.contains(t:acting_as({ id = 1 }):browser("/me").text, "hello Ann")
  T.contains(T.err(function() t:browser("/", "assert.equal(1, 2)") end), "1 !== 2")
  T.err(function() t:browser("/", "await fetch('http://127.0.0.1:1/x')") end, "only reaches")
end)

-- The command, in a process of its own
local function lynlua(dir, ...)
  return ChildProcess.run({ arg and arg[-1] or "luajit", T.root .. "/bin/lynlua", "test", "--dir=" .. dir, ... }, { timeout = 60 })
end

T.test("lynlua test runs an app's tests on an empty database and fakes", function()
  local dir = fs.realpath(fs.mkdtemp("lyn-testcmd"))
  write(dir, {
    ["lyn.json"] = '{ "bootstrap": "bootstrap.lua" }',
    [".env"] = "APP_ENV=production\nAPP_KEY=0123456789abcdef0123456789abcdef\n",
    ["bootstrap.lua"] = 'return function(project)\n  Db.connect("sqlite:" .. project.root .. "/storage/app.sqlite", { wal = true })\nend\n',
    ["database/migrations/001_notes.lua"] = 'local Schema = require("lyn.db.schema")\nreturn { up = function() Schema.create("notes", function(t) t:id(); t:string("title") end) end }\n',
    ["ui/pages/index.lynl"] = 'function HomePage()\n  return (<b>{db("notes"):count()} notes</b>)\nend\n',
    ["tests/helper.lua"] = "error('not a test file')",
    ["tests/test_notes.lua"] = [[
test("starts empty", function(t)
  t:get("/"):assert_ok():assert_see("0 notes")
  db("notes"):insert({ title = "one" })
  t:get("/"):assert_see("1 notes")
end)
test("starts empty again", function(t)
  t:get("/"):assert_see("0 notes")
  assert_eq({ a = { 1, 2 } }, { a = { 1, 2 } })
  assert_error(function() error("boom") end, "boom")
  assert_eq(env("APP_ENV"), "testing")
  Mailer.send(Mailer.message():to("a@x.test"):subject("Hi"):text("x"))
  assert_eq(#Mailer.sent(), 1)
  Storage.put("a.txt", "x")
  local res, why = pcall(require("lyn.http.outbound").get, "https://example.com/")
  assert(not res and why:find("doesn't call other servers"), tostring(why))
end)
]],
  })
  local res = lynlua(dir)
  T.eq(res.code, 0, res.output)
  T.contains(res.output, "2 passed, 0 failed")
  T.ok(not fs.exists(dir .. "/storage/app.sqlite"), "the app's database is left alone")
  T.ok(not fs.exists(dir .. "/storage/a.txt") and not fs.exists(dir .. "/a.txt"))
  T.contains(lynlua(dir, "--filter", "AGAIN").output, "1 passed, 0 failed")

  write(dir, { ["tests/test_bad.lua"] = 'test("fails", function() assert_eq({ 1 }, { 2 }, "list") end)\n' })
  res = lynlua(dir)
  T.eq(res.code, 1)
  T.contains(res.output, "list: expected [2], got [1]")
  T.contains(res.output, "2 passed, 1 failed")
  T.eq(lynlua(dir, "test_notes").code, 0)
  T.eq(lynlua(dir, "nope").code, 1)
  write(dir, { ["tests/test_bad.lua"] = "local x = \n" })
  T.eq(lynlua(dir, "test_bad.lua").code, 1)
  fs.rm_rf(dir)
end)
