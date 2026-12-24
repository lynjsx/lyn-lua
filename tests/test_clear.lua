-- `lynlua clear` never deletes the app or somebody else's files, whatever folder lyn.json's "cache" names. Every app here is
-- a throwaway one in <a new temporary folder>/outer/app, with a folder `outside` beside it.
local T = require("harness")
local S = require("support")
local ActivityStore = require("lyn.dev.activity_store")
local AppTester = require("lyn.testing.app_tester")
local Cli = require("lyn.cli.application")
local Lyn = require("lyn")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

local KEY = ("0123456789"):rep(4)

local function set_cache(app, cache, database)
  fs.write_file(app .. "/lyn.json", json.encode({ sources = { "ui" }, cache = cache, database = database or "data/app.sqlite" }))
end

-- fn(the app's folder, the box it is in)
local function with_app(cache, fn, database)
  S.with_project({ ["outside/precious.txt"] = "precious" }, function(box)
    local tmp = fs.realpath(fs.temp_dir())
    assert(#tmp > 1 and box:sub(1, #tmp + 1) == tmp .. "/" and #box > #tmp + 1, box .. " isn't in the temporary folder")
    local app = box .. "/outer/app"
    for path, text in pairs({
      ["ui/pages/index.lynl"] = "function HomePage()\n  return <h1>home</h1>\nend\n", ["ui/components/Card.lynl"] = "function Card()\n  return <p>card</p>\nend\n",
      ["public/style.css"] = "p {}", ["data/app.sqlite"] = "", ["database/migrations/.gitkeep"] = "", ["app/rules.lua"] = "return {}\n", ["storage/up.txt"] = "an upload",
      [".git/HEAD"] = "ref", [".env"] = "", ["studio/mail/welcome.json"] = "{}", ["compiled/mine.lua"] = "mine", ["manifest.json"] = '{ "name": "My web app" }',
    }) do fs.write_file(app .. "/" .. path, text) end
    set_cache(app, cache, database)
    fn(app, box)
  end)
end

local function link(to, at)
  local done = os.execute("ln -s '" .. to .. "' '" .. at .. "'")
  assert(done == true or done == 0) -- (LuaJIT built for Lua 5.2 says true, any other 0)
end

-- Everything in the box, with what is in the files
local function all(box)
  local out = {}
  local function visit(dir, rel)
    for _, name in ipairs(fs.list_dir(dir)) do
      local path, r = dir .. "/" .. name, rel .. name
      out[r] = fs.is_symlink(path) and "link " .. tostring(fs.realpath(path)) or fs.is_dir(path) and "folder" or fs.read_file(path)
      if fs.lstat(path).is_dir then visit(path, r .. "/") end
    end
  end
  visit(box, "")
  return out
end

local function lynlua(app, command)
  local out, err = {}, {}
  local code = Cli.new({ cwd = app, out = function(s) out[#out + 1] = s end, err = function(s) err[#err + 1] = s end }):run({ command })
  T.same({ #out > 0, #err > 0 }, { code == 0, code ~= 0 }, "errors, and only they, are errors")
  return code, table.concat(out, "\n") .. table.concat(err, "\n")
end

-- Lyn's files, as `lynlua build`, the app, Studio and the store of online components leave them
local function fill(app)
  T.eq((lynlua(app, "build")), 0)
  local project = Lyn.Project.new(app)
  T.same(project:freeze(), {})
  local path = project:cache_path()
  local store = ActivityStore.new(path)
  store:renew()
  store:add_mail(Lyn.Message.new():to("a@example.com"):subject("Hi"):text("x"), "log", "logged", os.time() * 1000)
  store:run_ended(store:run_started(KEY), "ran", 1, nil, { KEY })
  local hash = ("a"):rep(64)
  for _, name in ipairs({ "remote-ui-" .. hash .. ".json", "ratelimit/" .. hash .. ".json", "ratelimit/" .. hash .. ".json.lock", "schedule-locks/" .. hash .. ".lock", "lyn-ui.flock",
    "studio/run-now-" .. KEY .. ".lock", "studio/on.json.12.345.6.tmp" }) do fs.write_file(path .. "/" .. name, "{}") end
  fs.write_file(path .. "/profiler.json", '{"entries":[]}')
  for _, name in ipairs({ "compiled", "manifest.json", "studio/on.json", "studio/mail", "studio/runs", "studio/schedule.json" }) do
    T.ok(fs.exists(path .. "/" .. name), name)
  end
  T.eq(#store:mails(), 1)
end

T.test("lynlua clear: a folder with something of the app is refused", function()
  with_app(nil, function(app, box)
    local function refused(cache, holds)
      set_cache(app, cache)
      local before = all(box)
      T.same({ lynlua(app, "clear") }, { 1, 'lyn.json\'s "cache" is ' .. cache .. ", which holds " .. holds .. ": nothing was deleted" })
      T.same(all(box), before, cache)
      local project = Lyn.Project.new(app)
      T.eq((pcall(project.clear, project)), false, "Project:clear() refuses it too")
      T.same(all(box), before, cache)
    end
    for _, cache in ipairs({ ".", "./", "..", "../..", "ui/..", app }) do refused(cache, "the app itself") end
    for cache, held in pairs({
      ui = "ui", ["ui/pages/.."] = "ui", public = "public", data = "data/app.sqlite", ["data/app.sqlite"] = "data/app.sqlite", app = "app", database = "database/migrations",
      ["database/migrations"] = "database/migrations", storage = "storage", [".git"] = ".git", ["lyn.json"] = "lyn.json",
    }) do refused(cache, "the app's " .. held) end
    if fs.exists(app .. "/UI") then refused("UI", "the app's ui") end -- (upper and lower case are the same here)
    link(app, box .. "/outer/link")
    refused("../link", "the app itself")
    link(app .. "/ui", app .. "/sources")
    refused("sources", "the app's ui")
  end)
  with_app(nil, function(app, box) -- (a database that doesn't exist yet)
    fs.write_file(app .. "/.lyn-cache/other.txt", "x")
    local before = all(box)
    T.same({ lynlua(app, "clear") }, { 1, 'lyn.json\'s "cache" is .lyn-cache, which holds the app\'s .lyn-cache/app.sqlite: nothing was deleted' })
    T.same(all(box), before)
  end, ".lyn-cache/app.sqlite")
end)

T.test("lynlua clear: of another folder only Lyn's files go", function()
  for _, cache in ipairs({ "tmp/lyn", "../shared", "storage/cache", "ui/cache" }) do
    with_app(cache, function(app, box)
      local before, path = all(box), fs.join(app, cache)
      fill(app)
      T.same({ lynlua(app, "clear") }, { 0, "Cleared cache at " .. path })
      local after = all(box)
      if cache == "tmp/lyn" then after["outer/app/tmp"] = nil end
      T.same(after, before, cache)
      for _, name in ipairs({ "README.txt", "Budget/2026.txt", "studio/plan.json", "studio/mail/letter.json", "compiled/a.lua", "ratelimit/a.json" }) do fs.write_file(path .. "/" .. name, "theirs") end
      before = all(box)
      fill(app)
      T.same({ lynlua(app, "clear") }, { 0, "Cleared cache at " .. path .. " (files that aren't Lyn's stay)" })
      T.same(all(box), before, cache)
      fs.write_file(path .. "/manifest.json", '{ "name": "A web app" }')
      fs.write_file(path .. "/profiler.json", "theirs")
      before = all(box)
      T.eq((lynlua(app, "clear")), 0)
      T.same(all(box), before, "a manifest.json that isn't Lyn's stays")
    end)
  end
end)

T.test("lynlua clear: .lyn-cache goes whole, and the app still runs", function()
  with_app(nil, function(app, box)
    local before = all(box)
    T.same({ lynlua(app, "clear") }, { 0, "Cleared cache at " .. app .. "/.lyn-cache" }, "without a cache folder")
    T.same(all(box), before)
    fill(app)
    fs.write_file(app .. "/.lyn-cache/store/x.json", "{}")
    T.same({ lynlua(app, "clear") }, { 0, "Cleared cache at " .. app .. "/.lyn-cache" })
    T.same(all(box), before)
    AppTester.new(Lyn.App.new(Lyn.Project.new(app))):get("/"):assert_ok():assert_see("home")
  end)
end)

T.test("lynlua clear: links are not followed", function()
  for _, cache in ipairs({ ".lyn-cache", "tmp/lyn" }) do
    with_app(cache, function(app, box)
      local mail, dir = box .. "/outside/mail/1700000000000000-0a1b2c3d.json", app .. "/" .. cache
      fs.write_file(mail, "theirs")
      fs.mkdir_p(dir .. "/sub")
      link(box .. "/outside", dir .. "/sub/link")
      link(box .. "/outside", dir .. "/studio")
      link(box .. "/nothing", dir .. "/nowhere")
      T.eq((lynlua(app, "clear")), 0)
      T.same({ fs.read_file(box .. "/outside/precious.txt"), fs.read_file(mail) }, { "precious", "theirs" })
      T.eq(fs.exists(dir), cache ~= ".lyn-cache")
    end)
  end
  for _, real in ipairs({ "outside", "outside/.lyn-cache" }) do
    with_app("tmp", function(app, box)
      fs.mkdir_p(box .. "/" .. real)
      link(box .. "/" .. real, app .. "/tmp")
      local before = all(box)
      fill(app)
      T.eq((lynlua(app, "clear")), 0)
      T.same(all(box), before, "a cache folder that is a link stays")
    end)
  end
end)

T.test("lynlua clear: what can't be deleted is named", function()
  with_app("notes.txt", function(app)
    fs.write_file(app .. "/notes.txt", "mine")
    T.same({ lynlua(app, "clear") }, { 1, 'lyn.json\'s "cache" is notes.txt, which isn\'t a folder: nothing was deleted' })
    T.eq(fs.read_file(app .. "/notes.txt"), "mine")
  end)
  with_app("notes.txt/deeper", function(app)
    fs.write_file(app .. "/notes.txt", "mine")
    T.same({ lynlua(app, "clear") }, { 1, 'lyn.json\'s "cache" is notes.txt/deeper, which can\'t be read: nothing was deleted' })
  end)
  with_app(nil, function(app)
    local locked = app .. "/.lyn-cache/locked"
    fs.write_file(locked .. "/a.txt", "a")
    fs.write_file(app .. "/.lyn-cache/free.txt", "b")
    fs.chmod(locked, 0x140) -- 0500
    if not fs.write_file(locked .. "/b.txt", "") then -- (root writes anywhere)
      T.same({ lynlua(app, "clear") }, { 1, "Couldn't delete " .. locked .. "/a.txt" })
      T.eq(fs.exists(app .. "/.lyn-cache/free.txt"), false, "the rest is gone")
    end
    fs.chmod(locked, 0x1C0)
  end)
end)

T.test("With \"cache\": \".\", Studio's list of mails deletes none of the app's files", function()
  with_app(".", function(app, box)
    assert(os.remove(app .. "/manifest.json")) -- (a frozen build has one there: with the app's own it is refused)
    local before = all(box)
    fill(app)
    ActivityStore.new(app):clear_mails()
    local after = all(box)
    for path, text in pairs(before) do T.eq(after[path], text, path) end
    T.same(fs.list_dir(app .. "/studio/mail"), { "welcome.json" })
  end)
end)
