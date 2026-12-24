-- lyn.json and the layout every Lyn port shares (docs/project-structure.md): the keys, older projects that keep
-- working, wrong values, what `lynlua new` writes, and the commands that go by it.
local T = require("harness")
local S = require("support")
local Sockets = require("sockets")
local AppTester = require("lyn.testing.app_tester")
local ChildProcess = require("lyn.util.child_process")
local Cli = require("lyn.cli.application")
local Env = require("lyn.config.env")
local HostCheck = require("lyn.lsp.host_check")
local Lyn = require("lyn")
local NewApp = require("lyn.cli.new_app")
local Process = require("lyn.util.process")
local ProjectConfig = require("lyn.config.project_config")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local Db, Project = Lyn.Db, Lyn.Project

local PAGE = "function HomePage()\n  return <h1>home</h1>\nend\n"
local CARD = "function Card()\n  return <p>card</p>\nend\n"

local function messages(problems)
  local out = {}
  for i, p in ipairs(problems) do out[i] = p.message or tostring(p) end
  return out
end

-- Runs `lynlua` in this process: exit code, what it said, its errors
local function lynlua(dir, ...)
  local out, err = {}, {}
  local cli = Cli.new({ cwd = dir, out = function(s) out[#out + 1] = tostring(s) end, err = function(s) err[#err + 1] = tostring(s) end })
  local code = cli:run({ ... })
  return code, table.concat(out, "\n"), table.concat(err, "\n")
end

T.test("lyn.json: every key", function()
  S.with_project({
    ["lyn.json"] = json.encode({ name = "My app", sources = { "ui" }, pages = "ui/pages", components = "ui/components", public = "public", cache = ".lyn-cache", navigation = "mpa",
      bootstrap = "app/boot.lua", database = "database/app.sqlite", migrations = "database/migrations", port = 8081 }),
    ["app/boot.lua"] = "return function(project)\n  BOOTED_NAME = project.name\nend\n", ["ui/pages/index.lynl"] = PAGE, ["ui/components/Card.lynl"] = CARD, ["public/robots.txt"] = "",
  }, function(dir, project, said)
    T.same({ project.name, project.source_list, project:pages_path(), project.components_dir, project:public_path(), project:cache_path(), project:navigation_mode() },
      { "My app", { dir .. "/ui" }, dir .. "/ui/pages", dir .. "/ui/components", dir .. "/public", dir .. "/.lyn-cache", "mpa" })
    T.same({ project.bootstrap_file, project.database_file, project.migrations_dir, project.port }, { dir .. "/app/boot.lua", dir .. "/database/app.sqlite", dir .. "/database/migrations", 8081 })
    T.same({ project:build().problems, said }, { {}, {} })
    T.same(#project:routes().pages, 1)
    AppTester.new(Lyn.App.new(project)):get("/"):assert_ok():assert_see("home")
    T.same(BOOTED_NAME, "My app")
    BOOTED_NAME = nil
    -- Absolute paths, a port in digits, folders that aren't there yet, and keys of other ports
    fs.write_file(dir .. "/other/lyn.json", json.encode({ sources = json.object({ src = "App\\Ui", ["more/ui"] = "" }), components = dir .. "/elsewhere", migrations = dir .. "/m", port = "9001",
      cache = "./x/../cache/", theme = { "not a key Lyn knows" }, database = json.null }))
    local other = Project.new(dir .. "/other")
    T.same({ other.source_list, other.components_dir, other.migrations_dir, other.port, other.cache_dir, other.database_file, other.config_problems },
      { { dir .. "/other/more/ui", dir .. "/other/src" }, dir .. "/elsewhere", dir .. "/m", 9001, dir .. "/other/cache", nil, {} })
  end)
end)

T.test("lyn.json: what is left out has a default, in a project without the file too", function()
  S.with_project({ ["lyn.json"] = "{}", ["ui/pages/index.lynl"] = PAGE }, function(dir)
    for _, with_file in ipairs({ true, false }) do
      if not with_file then fs.remove(dir .. "/lyn.json") end
      local project = Project.new(dir)
      T.same({ project.name, project.port, project.database_file, project:public_path(), project.bootstrap_file }, {})
      T.same({ project:pages_path(), project.components_dir, project.migrations_dir, project:cache_path(), project:navigation_mode() },
        { dir .. "/ui/pages", dir .. "/ui/components", dir .. "/database/migrations", dir .. "/.lyn-cache", "spa" })
    end
    fs.mkdir_p(dir .. "/public")
    fs.write_file(dir .. "/app/boot.lua", "return function() end\n")
    T.same({ Project.new(dir):public_path(), Project.new(dir).bootstrap_file }, { dir .. "/public", dir .. "/app/boot.lua" })
    T.same(HostCheck.project_root(dir .. "/ui/pages/index.lynl"), dir, "the editor finds the project by it")
    fs.write_file(dir .. "/lyn.json", '{ "pages": false }')
    T.same(Project.new(dir):pages_path(), nil)
  end)
end)

T.test("older projects keep working, and are told the new names once", function()
  S.with_project({
    ["lyn.json"] = '{ "sourceDir": "src", "publicDir": "static", "cacheDir": ".lyn/cache", "navigation": "ssr" }',
    ["bootstrap.lua"] = "return function() OLD_BOOT = true end\n", ["src/Pages/index.lynl"] = "function HomePage()\n  return <Card />\nend\n", ["src/Components/Card.lynl"] = CARD, ["static/a.css"] = "b{}",
  }, function(dir, project, said)
    T.same({ project.source_list, project:public_path(), project:cache_path(), project:navigation_mode(), project.bootstrap_file },
      { { dir .. "/src" }, dir .. "/static", dir .. "/.lyn/cache", "mpa", dir .. "/bootstrap.lua" })
    T.same({ project:pages_path(), project.components_dir }, { dir .. "/src/Pages", dir .. "/src/Components" }, "the folders' names as they are on disk")
    T.same(project:build().problems, {})
    local t = AppTester.new(Lyn.App.new(project))
    t:get("/"):assert_ok():assert_see("<p>card</p>")
    t:get("/a.css"):assert_ok()
    T.same(OLD_BOOT, true)
    OLD_BOOT = nil
    T.same(said, {
      dir .. '/lyn.json: "sourceDir" is now "sources", "publicDir" is now "public", "cacheDir" is now "cache"',
      dir .. '/bootstrap.lua: the bootstrap is now app/boot.lua, named in lyn.json ("bootstrap": "app/boot.lua")',
    })
    Project.new(dir)
    T.same(#said, 2, "once")
    -- Both names: the new one counts, and that is said
    fs.write_file(dir .. "/lyn.json", '{ "sources": ["src"], "sourceDir": "x", "public": "static", "publicDir": 5 }')
    local both = Project.new(dir)
    T.same({ both.source_list, both:public_path(), both.config_problems }, { { dir .. "/src" }, dir .. "/static", {} })
    T.same(said[3], dir .. '/lyn.json: "sourceDir" is not used next to "sources", "publicDir" is not used next to "public"')
    -- app/boot.lua next to an old bootstrap.lua: the one that ran until now
    fs.write_file(dir .. "/app/boot.lua", "return function() end\n")
    T.same(Project.new(dir).bootstrap_file, dir .. "/bootstrap.lua")
  end)
end)

T.test("lyn.json: a wrong value is named, once; the rest of the file and the app still work", function()
  S.with_project({ ["ui/a.lynl"] = CARD }, function(dir, _, said)
    local cases = {
      { '"port": 0', '"port" is a port number (1-65535)' }, { '"port": 70000', '"port" is a port number (1-65535)' }, { '"port": 8080.5', '"port" is a port number (1-65535)' },
      { '"port": "http"', '"port" is a port number (1-65535)' }, { '"port": {"dev": 1}', '"port" is a port number (1-65535)' }, { '"port": -1', '"port" is a port number (1-65535)' },
      { '"components": ["ui/components"]', '"components" is the path of a folder' }, { '"components": "a\\u0000b"', '"components" is the path of a folder' }, { '"database": ""', '"database" is the path of a SQLite file' },
      { '"migrations": false', '"migrations" is the path of a folder' }, { '"public": 1', '"public" is the path of a folder' }, { '"cache": ["x"]', '"cache" is the path of a folder' },
      { '"pages": true', '"pages" is a folder path, or false for none' }, { '"navigation": 1', '"navigation" is "spa" or "mpa"' }, { '"navigation": "static"', '"navigation" is "spa" or "mpa"' },
      { '"env": 5', '"env" is the path of the .env file, or false for none' },
    }
    for i, case in ipairs(cases) do
      ProjectConfig.reset()
      fs.write_file(dir .. "/lyn.json", '{ "name": "Shop",\n' .. case[1] .. ' }')
      local project = Project.new(dir)
      T.same(said[i], dir .. "/lyn.json: " .. case[2] .. " (the default is used)", case[1])
      T.same(messages(project:build().problems), { "lyn.json: " .. case[2] }, "a build and `lynlua check` fail")
      T.same({ project.config_problems[1].source_line, project.name, project.port, project:navigation_mode(), project:cache_path(), project.components_dir, project.database_file },
        { 2, "Shop", nil, "spa", dir .. "/.lyn-cache", dir .. "/ui/components", nil })
      local code, _, err = lynlua(dir, "check")
      T.same(code, 1)
      T.contains(err, case[2])
    end
    fs.write_file(dir .. "/lyn.json", '{ "name": 5, "port": -1 }')
    T.same(#Project.new(dir).config_problems, 2)
    T.same(said[#cases + 1], dir .. '/lyn.json: "name" is the app\'s name, a string; "port" is a port number (1-65535) (the default is used)')

    -- No source folders, no app; no bootstrap, no access rules
    for _, case in ipairs({
      { '{ "sources": 5 }', '"sources" is a list of folders' }, { '{ "sources": {"ui": ["App"]} }', '"sources" is a list of folders' }, { '{ "sources": [""] }', '"sources" is a list of folders' },
      { '{ "sources": ["ui", 1] }', '"sources" is a list of folders' }, { '{ "sourceDir": 5 }', '"sources" is a list of folders' }, { '{ "bootstrap": ["app/boot.lua"] }', '"bootstrap" is the path of a Lua file' },
      { '{ "bootstrap": "app/none.lua" }', "app/none.lua does not exist" }, { '{ "sources": ["ui"], }', "is not valid JSON" }, { "", "is not valid JSON" }, { '"ui"', "must be a JSON object" },
      { "null", "must be a JSON object" }, { "[]", "must be a JSON object" }, { '["ui"]', "must be a JSON object" }, { "\255\254", "is not valid JSON" },
    }) do
      fs.write_file(dir .. "/lyn.json", case[1])
      T.err(function() Project.new(dir) end, case[2])
    end

    -- As a Windows editor saves it, with a name of many kinds of characters
    fs.write_file(dir .. "/lyn.json", '\239\187\191{\r\n  "sources": ["ui"],\r\n  "name": "Caf\195\169 \226\152\149 </script> \\"x\\""\r\n}\r\n')
    local project = Project.new(dir)
    T.same(project.name, 'Caf\195\169 \226\152\149 </script> "x"')
    local app = Lyn.App.new(project)
    app:hot()
    T.same(S.admin(AppTester.new(app), "schema"):assert_ok():json().title, project.name .. " Admin")
  end)
end)

T.test('"database" opens its file with the first query, unless the bootstrap connected another', function()
  S.with_project({ ["lyn.json"] = '{ "database": "db/app.sqlite" }', ["ui/pages/index.lynl"] = PAGE }, function(dir, project)
    local app = Lyn.App.new(project)
    AppTester.new(app):get("/"):assert_ok()
    T.same(fs.exists(dir .. "/db"), false)
    T.same(Db.select("SELECT 1 AS x")[1].x, 1)
    T.same(fs.is_file(dir .. "/db/app.sqlite"), true)
  end)
  S.with_project({ ["lyn.json"] = '{ "database": "db/app.sqlite", "bootstrap": "app/boot.lua" }', ["app/boot.lua"] = 'return function() Db.connect("sqlite::memory:") end\n' }, function(dir, project)
    project:boot()
    Db.select("SELECT 1")
    T.same(fs.exists(dir .. "/db"), false)
  end)
end)

T.test("the commands go by lyn.json's folders", function()
  S.with_project({ ["lyn.json"] = '{ "name": "Keys", "components": "ui/widgets", "migrations": "db/changes", "database": "db/app.sqlite" }', ["ui/pages/index.lynl"] = PAGE }, function(dir)
    local code, out = lynlua(dir, "make:migration", "create_things_table")
    T.same(code, 0)
    T.contains(out, dir .. "/db/changes/")
    code, out = lynlua(dir, "migrate")
    T.same({ code, (out:gsub("%d", "0")) }, { 0, "Migrated 0 file(s): 0000_00_00_000000_create_things_table.lua" })
    T.same(fs.is_file(dir .. "/db/app.sqlite"), true)
    code, out = lynlua(dir, "migrate:status")
    T.same(code, 0)
    T.contains(out, "create_things_table")
    fs.write_file(dir .. "/elsewhere/2001_more.lua", 'return { up = function() require("lyn.db.db").execute("CREATE TABLE more (id INTEGER)") end }\n')
    T.same({ lynlua(dir, "migrate", "--migrations=elsewhere") }, { 0, "Migrated 1 file(s): 2001_more.lua", "" })
    T.same({ lynlua(dir, "migrate", "--migrations=" .. dir .. "/elsewhere") }, { 0, "Migrated 0 file(s)", "" })
    T.same(lynlua(dir, "migrate", "--migrations"), 1)
    T.same(lynlua(dir, "migrate:rollback"), 0)
    code, out = lynlua(dir, "ui:add", "Pagination")
    T.same(code, 0)
    T.contains(out, dir .. "/ui/widgets/Pagination.lynl")
    T.same(lynlua(dir, "check"), 0)
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- lynlua new
-- ---------------------------------------------------------------------------------------------------------------

T.test("lynlua new: the layout of every port, for each preset; the app checks, runs and passes its tests", function()
  local root = fs.realpath(fs.mkdtemp("lyn-new"))
  local function fresh() -- (the .env of the app before stays in the process)
    Lyn.reset_all()
    for _, name in ipairs({ "APP_NAME", "APP_KEY", "APP_ENV", "APP_DEBUG" }) do Env.unset(name) end
  end
  for _, preset in ipairs(NewApp.PRESETS) do
    fresh()
    local dir = root .. "/my-" .. preset .. "-app"
    local code, out = lynlua(root, "new", "my-" .. preset .. "-app", "--preset=" .. preset)
    T.same(code, 0)
    local name = "My " .. preset:sub(1, 1):upper() .. preset:sub(2) .. " App"
    T.contains(out, "Created " .. name)
    for _, file in ipairs({ "lyn.json", ".env", ".gitignore", "app/boot.lua" }) do T.ok(fs.is_file(dir .. "/" .. file), preset .. ": " .. file) end
    for _, folder in ipairs({ "app", "ui/pages", "ui/components", "public", "database/migrations", "tests" }) do T.ok(fs.is_dir(dir .. "/" .. folder), preset .. ": " .. folder .. "/") end
    for _, entry in ipairs(fs.list_dir(dir .. "/ui")) do T.ok(entry == "pages" or entry == "components" or entry == "api", entry) end
    local text = assert(fs.read_file(dir .. "/lyn.json"))
    local at = 0
    for _, key in ipairs({ "name", "sources", "pages", "components", "extension", "public", "cache", "navigation", "bootstrap", "database", "migrations", "port" }) do
      local found = text:find('"' .. key .. '": ', at + 1, true)
      T.ok(found, preset .. ": " .. key .. ", in the same order everywhere")
      at = found
    end
    T.same(json.decode(text), { name = name, sources = { "ui" }, pages = "ui/pages", components = "ui/components", extension = "lynl", public = "public", cache = ".lyn-cache", navigation = "spa", bootstrap = "app/boot.lua",
      database = "database/app.sqlite", migrations = "database/migrations", port = 8080 })
    local env = assert(fs.read_file(dir .. "/.env"))
    for _, line in ipairs({ 'APP_NAME="' .. name .. '"\n', "APP_ENV=local\n" }) do T.contains(env, line) end
    T.ok(env:find("APP_KEY=" .. ("%x"):rep(64) .. "\n"), "a random APP_KEY")
    T.same(fs.stat(dir .. "/.env").mode % 512, 384, ".env is for its owner alone")
    for _, line in ipairs({ ".env", "database/*.sqlite", ".lyn-cache/" }) do T.contains(fs.read_file(dir .. "/.gitignore"), "\n" .. line .. "\n") end

    local checked, _, err = lynlua(dir, "check")
    T.same({ checked, err }, { 0, "" }, preset)
    local tested = ChildProcess.run({ Process.luajit(), fs.realpath(T.root) .. "/bin/lynlua", "test", "--dir=" .. dir }, { timeout = 60 })
    if #fs.walk(dir .. "/tests", { extensions = { lua = true } }) > 0 then
      T.same(tested.code, 0, tested.output)
    else
      T.contains(tested.output, "No tests")
    end
    T.same(fs.exists(dir .. "/database/app.sqlite"), false, "its tests have a database of their own")
    fresh()
    local app = Lyn.App.new(Project.new(dir))
    app:hot()
    local t = AppTester.new(app)
    if preset == "api" then t:get("/api/health"):assert_ok() else t:get("/"):assert_ok():assert_see(name) end
    S.studio(t, "overview"):assert_ok()
  end
  fresh()
  fs.rm_rf(root)
end)

T.test("lynlua new: names, and folders that are there already", function()
  local root = fs.realpath(fs.mkdtemp("lyn-new"))
  for folder, name in pairs({ ["my shop"] = "My Shop", ["caf\195\169-\230\151\165"] = "Caf\195\169 \230\151\165", ["it's \"x\" <b>"] = "It S X B", ["___"] = "Lyn App", ["a/b/deep"] = "Deep", ["./dot"] = "Dot" }) do
    T.same(lynlua(root, "new", folder, "--minimal"), 0, folder)
    T.same(json.decode(assert(fs.read_file(fs.join(root, folder) .. "/lyn.json"))).name, name)
    T.contains(fs.read_file(fs.join(root, folder) .. "/.env"), "APP_NAME=" .. json.encode(name))
  end
  T.same(lynlua(root, "new", root .. "/absolute"), 0)

  local function refused(folder, why)
    local code, _, err = lynlua(root, "new", folder)
    T.same(code, 1, folder)
    T.contains(err, why)
  end
  refused("my shop", "already exists and is not empty")
  fs.write_file(root .. "/file", "x")
  refused("file", "is a file")
  refused("file/app", "Cannot create")
  fs.write_file(root .. "/notes/a.txt", "mine")
  refused("notes", "not empty")
  T.same({ fs.list_dir(root .. "/notes"), fs.read_file(root .. "/file") }, { { "a.txt" }, "x" })
  refused("", "Usage")
  T.same(lynlua(root, "new"), 1)
  local code, _, err = lynlua(root, "new", "z", "--preset=sass")
  T.same(code, 1)
  T.contains(err, "Valid presets: default, minimal, api, saas")
  T.same(fs.exists(root .. "/z"), false)

  -- `git init` and a README first; an empty folder
  fs.write_file(root .. "/repo/.git/HEAD", "ref")
  fs.write_file(root .. "/repo/README.md", "# mine")
  fs.write_file(root .. "/repo/.gitignore", "secret.txt")
  T.same(lynlua(root, "new", "repo"), 0)
  T.same(fs.read_file(root .. "/repo/README.md"), "# mine")
  T.ok(assert(fs.read_file(root .. "/repo/.gitignore")):find("^secret%.txt\n%.env\n"), "its own lines stay, and .env is in it")
  fs.mkdir_p(root .. "/empty")
  T.same(lynlua(root, "new", "empty"), 0)
  fs.rm_rf(root)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- lynlua serve
-- ---------------------------------------------------------------------------------------------------------------

T.test("lynlua serve: --port, else lyn.json's, and what it says when it can't have it", function()
  S.with_project({ ["ui/pages/index.lynl"] = PAGE }, function(dir)
    local port = Sockets.free_port()
    fs.write_file(dir .. "/lyn.json", '{ "port": ' .. port .. " }")
    local server = Sockets.lynlua(dir, { "serve" }, { port = port })
    local ok, err = pcall(function()
      local status, page = Sockets.status("127.0.0.1", port, "GET /", "Host: localhost")
      T.same(status, 200)
      T.contains(page, "home")
      T.same(server.output(), "Lyn Lua listening on http://127.0.0.1:" .. port .. "\n  Lyn Studio: http://127.0.0.1:" .. port .. "/_lyn/studio\n  Lyn Admin:  http://127.0.0.1:" .. port
        .. "/_lyn/admin\nPress Ctrl+C to stop.\n")
      for _, args in ipairs({ { "serve" }, { "serve", "--host=localhost", "--port=" .. port }, { "serve", "--no-hot" } }) do
        local code, out, said = lynlua(dir, unpack(args))
        T.same({ code, out }, { 1, "" })
        T.contains(said, "Port " .. port .. " is already in use on ")
        T.contains(said, "another `lynlua serve`. Stop that program, or choose another port: --port=" .. port + 1)
      end
    end)
    server.stop()
    if not ok then error(err, 0) end
    for _, bad in ipairs({ "http", "70000", "-1", "80.5", "" }) do
      T.same({ lynlua(dir, "serve", "--port=" .. bad) }, { 1, "", "--port needs a number from 1 to 65535 (0: any free port)" })
    end
    T.same(lynlua(dir, "serve", "--port"), 1)
    for _, bad in ipairs({ "my-mac.local", "::1", "1.2.3", "a b" }) do
      local code, _, said = lynlua(dir, "serve", "--host=" .. bad, "--port=0")
      T.same(code, 1)
      T.contains(said, "give an IPv4 address of this computer, or localhost")
    end
    T.contains(select(3, lynlua(dir, "serve", "--host=203.0.113.1", "--port=0")), "Cannot bind to 203.0.113.1")
  end)
end)
