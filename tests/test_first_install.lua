-- A new app works from the first command: what `new` prints is done as it stands, every preset is an app that can be
-- used, make:crud ends in a page that opens, and what a command doesn't know it refuses.
local T = require("harness")
local S = require("support")
local AppTester = require("lyn.testing.app_tester")
local Cli = require("lyn.cli.application")
local Lyn = require("lyn")
local Migrator = require("lyn.db.migrator")
local Process = require("lyn.util.process")
local Sockets = require("sockets")
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local ROOT = fs.realpath(T.root)
local COMMAND = fs.join(ROOT, "bin", "lynlua")
local PRESETS = { "default", "minimal", "api", "saas" }

-- fn(run, folder) in a new empty folder; run(app folder, ...) = the exit code and what `lynlua ...` printed there
local function in_folder(fn)
  Lyn.reset_all()
  local dir = fs.realpath(fs.mkdtemp("lyn-first"))
  local function run(where, ...)
    local lines = {}
    local function say(s) lines[#lines + 1] = tostring(s) end
    Lyn.reset_all()
    local code = Cli.new({ cwd = where, out = say, err = say }):run({ ... })
    return code, table.concat(lines, "\n")
  end
  local ok, err = pcall(fn, run, dir)
  Lyn.reset_all()
  fs.chmod(dir, tonumber("755", 8))
  fs.rm_rf(dir)
  if not ok then error(err, 0) end
end

-- A shell script in dir, as a person would type it: its output (with errors) and exit code
local function shell(dir, script, env)
  local log = fs.join(fs.mkdtemp("lyn-shell"), "out")
  local vars = { PATH = os.getenv("PATH"), HOME = dir, TMPDIR = os.getenv("TMPDIR"), LYN_SQLITE_LIB = os.getenv("LYN_SQLITE_LIB") }
  for k, v in pairs(env or {}) do vars[k] = v end
  local pid = Process.spawn_apart({ "/bin/sh", "-c", 'cd "$0" && exec 2>&1 && ' .. script, dir }, { env = vars, stdout = log })
  local code
  local deadline = fs.hrtime_ms() + 60000
  repeat
    code = Process.exited(pid)
    if not code then fs.sleep_ms(20) end
  until code or fs.hrtime_ms() > deadline
  if not code then Process.kill_group(pid) end
  local said = fs.read_file(log) or ""
  fs.rm_rf(fs.dirname(log))
  return said, code
end

local function preset_arguments(preset, name) return name, preset ~= "default" and "--" .. preset or nil end

-- The app of a preset, with its tables: fn(tester, folder)
local function with_new_app(preset, fn)
  in_folder(function(run, dir)
    T.eq((run(dir, "new", preset_arguments(preset, "app"))), 0)
    Lyn.reset_all()
    local app = Lyn.App.new(Lyn.Project.new(dir .. "/app"))
    app.project:boot()
    Lyn.Auth.configure({ pbkdf2_iterations = 1000 })
    fn(AppTester.new(app), dir .. "/app", run)
  end)
end

local function sign_up(t, email)
  return t:rpc("ui.pages.register.register_user", { "Ann", email, "long enough" })
end

T.test("new: every preset checks, migrates and passes its own tests by the steps it prints", function()
  in_folder(function(_, dir)
    for _, preset in ipairs(PRESETS) do
      local folder = "my " .. preset -- (a folder with a space, which the printed steps have to quote)
      local said, code = shell(dir, "'" .. COMMAND .. "' new '" .. folder .. "'" .. (preset == "default" and "" or " --" .. preset))
      T.eq(code, 0, said)
      local steps = said:match("Next:\n(.-)\n\n")
      T.contains(steps, "cd 'my " .. preset .. "'")
      T.contains(steps, " serve")
      T.eq(said:find("http://127.0.0.1:8080/register", 1, true) ~= nil, preset == "default" or preset == "saas", said)
      T.contains(said, "http://127.0.0.1:8080/_lyn/studio")
      local root = dir .. "/" .. folder
      T.eq(fs.stat(root .. "/.env").mode % 512, tonumber("600", 8), "only its owner reads the key")
      local ignored = fs.read_file(root .. "/.gitignore")
      for _, line in ipairs({ ".env", "/dist/", "/build/", ".lyn-cache/" }) do T.contains(ignored, "\n" .. line .. "\n") end
      -- The printed steps, with check and the app's tests instead of a server that stays
      for _, instead in ipairs({ "check", "test", "migrate" }) do
        local out, ended = shell(dir, (steps:gsub("\n", " && "):gsub(" serve$", " " .. instead)))
        T.eq(ended, 0, preset .. ": " .. out)
      end
      for _, path in ipairs(fs.walk and fs.walk(root .. "/ui") or {}) do
        T.eq((fs.read_file(path) or ""):find("@{", 1, true), nil, tostring(path))
      end
    end
  end)
end)

T.test("new: the server starts by the printed steps, and the pages have the app's name", function()
  in_folder(function(run, dir)
    T.eq((run(dir, "new", "tea-shop", "--minimal")), 0)
    fs.write_file(dir .. "/tea-shop/ui/pages/plain.lynl", "function PlainPage()\n  return <p>x</p>\nend\n")
    local port = Sockets.free_port()
    local server = Sockets.lynlua(dir .. "/tea-shop", { "serve", "--port=" .. port }, { port = port })
    local ok, err = pcall(function()
      local page = Sockets.exchange("127.0.0.1", port, "GET /plain HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", 20)
      T.contains(page, "<title>Tea Shop</title>")
    end)
    server.stop()
    if not ok then error(err, 0) end
  end)
end)

T.test("a page without a title has the name of lyn.json, of .env, or of the folder", function()
  local page = { ["ui/pages/index.lynl"] = "function HomePage()\n  return <p>x</p>\nend\n" }
  local function title(files, env)
    local all = {}
    for k, v in pairs(page) do all[k] = v end
    for k, v in pairs(files) do all[k] = v end
    local found
    S.with_project(all, function(dir, project)
      S.with_env({ APP_NAME = env or false }, function()
        found = AppTester.new(Lyn.App.new(project)):get("/"):assert_ok().body:match("<title>(.-)</title>")
      end)
      if found == fs.basename(dir) then found = "the folder" end
    end)
    return found
  end
  T.eq(title({ ["lyn.json"] = '{ "name": "Tea & Co" }' }, "Other"), "Tea &amp; Co")
  T.eq(title({ ["lyn.json"] = "{}" }, "Of the environment"), "Of the environment")
  T.eq(title({ ["lyn.json"] = "{}" }), "the folder")
end)

T.test("sign-up, sign-in and sign-out of a new app, in a browser", function()
  with_new_app("default", function(t)
    T.eq(t:get("/dashboard"):assert_status(302):header("location"):match("^[^?]+"), "/login")
    t:browser("/register", [[
      const type = async (i, v) => { $$('input')[i].value = v; $$('input')[i].dispatchEvent({ type: 'input' }); await settle(); };
      const submitIt = () => $('form').dispatchEvent({ type: 'submit', preventDefault() {} });
      await type(0, 'Ann'); await type(1, 'Ann@Example.com'); await type(2, 'short');
      submitIt();
      await until(() => $('.error'), 'why it is refused');
      assert.match($('.error').textContent, /8/);
    ]])
    T.eq(Lyn.Db.table("users"):count(), 0)
    sign_up(t, "Ann@Example.com"):assert_ok()
    t:get("/dashboard"):assert_ok():assert_see("Hello, Ann (ann@example.com)!")
    local ann = Lyn.Db.table("users"):first()
    T.eq(ann.role, "member", "nobody is made an administrator")
    T.eq(ann.password_hash:find("long enough", 1, true), nil)
    t:rpc("ui.pages.dashboard.sign_out", {}):assert_ok()
    T.eq(t:get("/dashboard").status, 302)

    -- The same words for an address that has an account and one that hasn't
    local function refused(email, password) return t:rpc("ui.pages.login.sign_in", { email, password }):json().error end
    T.eq(refused("ann@example.com", "wrong password"), "Invalid email or password.")
    T.eq(refused("nobody@example.com", "wrong password"), "Invalid email or password.")
    T.contains(sign_up(t, "ann@example.com"):json().error, "This address can't be used")
    t:rpc("ui.pages.login.sign_in", { "ANN@example.com", "long enough" }):assert_ok()
    t:get("/dashboard"):assert_ok()

    -- Tries are limited
    local status
    for _ = 1, 12 do status = t:rpc("ui.pages.login.sign_in", { "ann@example.com", "wrong password" }).status end
    T.eq(status, 429)
  end)
end)

T.test("--saas: projects and settings are for people who are signed in, each with their own", function()
  with_new_app("saas", function(t)
    for _, path in ipairs({ "/projects", "/settings", "/dashboard" }) do T.eq(t:get(path).status, 302, path) end
    for fn, args in pairs({ ["projects.add_project"] = { "X", "free" }, ["projects.remove_project"] = { 1 }, ["settings.save_name"] = { "X" },
      ["settings.save_password"] = { "long enough", "longer still" } }) do
      T.eq(t:rpc("ui.pages." .. fn, args).status, 401, fn)
    end
    sign_up(t, "ann@example.com"):assert_ok()
    t:rpc("ui.pages.projects.add_project", { "Ann's", "pro" }):assert_ok()
    t:get("/projects"):assert_ok():assert_see("Ann&#039;s")
    t:rpc("ui.pages.dashboard.sign_out", {}):assert_ok()

    sign_up(t, "bob@example.com"):assert_ok()
    T.eq(t:get("/projects"):assert_ok().body:find("pro <button", 1, true), nil)
    t:rpc("ui.pages.projects.remove_project", { 1 }):assert_ok()
    T.eq(Lyn.Db.table("projects"):count(), 1, "another person's project stays")
    t:rpc("ui.pages.settings.save_name", { "Robert" }):assert_ok()
    T.same({ Lyn.Db.table("users"):find(1).name, Lyn.Db.table("users"):find(2).name }, { "Ann", "Robert" })
    T.eq(t:rpc("ui.pages.settings.save_password", { "not this one", "longer still" }).status, 422)
    t:rpc("ui.pages.settings.save_password", { "long enough", "longer still" }):assert_ok()
    t:clear_cookies()
    T.eq(t:rpc("ui.pages.login.sign_in", { "bob@example.com", "long enough" }).status, 401)
    t:rpc("ui.pages.login.sign_in", { "bob@example.com", "longer still" }):assert_ok()
  end)
end)

T.test("make:crud: from nothing to a page that works, by the steps and the way in it prints", function()
  in_folder(function(run, dir)
    T.eq((run(dir, "new", "app")), 0)
    local app = dir .. "/app"
    local code, said = run(app, "make:crud", "LogEntry", "title:string", "price:float", "--fields=note:text:nullable")
    T.eq(code, 0, said)
    for _, line in ipairs({ "Created migration ", " migrate\n", " serve\n", "http://127.0.0.1:8080/log-entries", "Everybody who is signed in may",
      "sign up at http://127.0.0.1:8080/register" }) do T.contains(said, line) end
    -- A second one for the same table would make it twice
    fs.remove(app .. "/ui/pages/LogEntries.lynl")
    T.contains(select(2, run(app, "make:crud", "LogEntry", "title:string")), "hasn't run")
    T.eq(fs.exists(app .. "/ui/pages/LogEntries.lynl"), false)
    T.eq((run(app, "make:crud", "LogEntry", "title:string", "price:float", "--fields=note:text:nullable", "--force")), 0, "the same page again")
    T.eq(#fs.list_dir(app .. "/database/migrations") - (fs.exists(app .. "/database/migrations/.gitkeep") and 1 or 0), 2)
    code, said = run(app, "migrate")
    T.eq(code, 0, said)
    T.contains(said, "_create_log_entries_table.lua")
    code, said = run(app, "make:crud", "User")
    T.eq(code, 0, said)
    T.contains(said, "Only accounts that the gate admin lets in")
    local sql = said:match("UPDATE users[^\n]+")
    T.ok(sql, said)
    code, said = run(app, "make:crud", "Notice", "text:string", "--public")
    T.eq(code, 0, said)
    T.contains(said, "Everybody may open the page")
    T.eq((run(app, "migrate")), 0)

    Lyn.reset_all()
    local t = AppTester.new(Lyn.App.new(Lyn.Project.new(app)))
    t.app.project:boot()
    Lyn.Auth.configure({ pbkdf2_iterations = 1000 })
    t:get("/notices"):assert_ok()
    for _, path in ipairs({ "/log-entries", "/users" }) do T.eq(t:get(path):header("location"):match("^[^?]+"), "/login", path) end
    local save = "ui.pages.LogEntries.save_log_entry"
    T.eq(t:rpc(save, { { title = "Tea", price = "2.5" }, false }).status, 401)
    sign_up(t, "you@example.com"):assert_ok()
    t:get("/log-entries"):assert_ok()
    t:rpc(save, { { title = "Tea", price = "2.5" }, false }):assert_ok()
    local row = Lyn.Db.table("log_entries"):first()
    T.same({ row.title, row.price }, { "Tea", 2.5 })
    T.eq(t:get("/users").status, 403)
    T.eq(t:rpc("ui.pages.Users.list_users", { "", "id", "asc", 1, 15 }).status, 403)
    Lyn.Db.statement(sql)
    t:get("/users"):assert_ok():assert_see("you@example.com")
  end)
end)

T.test("make:crud: says so when the app has no sign-in, and refuses types and words it doesn't know", function()
  in_folder(function(run, dir)
    T.eq((run(dir, "new", "app", "--minimal")), 0)
    local app = dir .. "/app"
    local code, said = run(app, "make:crud", "Product", "name:string")
    T.eq(code, 0, said)
    T.contains(said, "This app has no page /login yet")
    T.contains(said, "--public")
    local before = #fs.list_dir(app .. "/database/migrations")
    for _, case in ipairs({ { "name:strin", "Unknown type 'strin'" }, { "name:string:nul", "nul" }, { "--fields", "--fields needs a list" },
      { "../x", "not a path" } }) do
      code, said = run(app, "make:crud", "Order", case[1])
      T.ok(code ~= 0, case[1])
      T.contains(said, case[2])
    end
    T.contains(select(2, run(app, "make:crud", "Order", "--public", "--auth")), "take one of them")
    T.eq(#fs.list_dir(app .. "/database/migrations"), before)
    T.eq(fs.exists(app .. "/ui/pages/Orders.lynl"), false)
  end)
end)

T.test("a command or option that isn't there is refused in one line, and nothing is written", function()
  in_folder(function(run, dir)
    T.eq((run(dir, "new", "app", "--minimal")), 0)
    local app = dir .. "/app"
    for _, case in ipairs({ { "frobnicate" }, { "make:crud", "A", "--feilds=x:int" }, { "build", "--ouput=x" }, { "new", "other", "--blog" }, { "new", "other", "more" },
      { "new", "other", "--api", "--saas" }, { "migrate", "--force" }, { "make:page", "A", "--exit" }, { "serve", "--prot=1" } }) do
      local code, said = run(app, unpack(case))
      T.ok(code ~= 0, table.concat(case, " "))
      T.eq(select(2, said:gsub("\n", "")), 0, said)
      T.eq(fs.exists(app .. "/other"), false)
    end
    T.contains(select(2, run(app, "build", "--ouput=x")), "it has --dir, --out")
    T.contains(select(2, run(app, "schedule:list")), "No scheduled tasks")
    T.eq(select(2, run(app, "queue:failed")), "[]\nNo failed jobs")
    T.contains(select(2, run(app, "migrate:status")), "There are no migrations")
    T.eq((run(app, "make:page", "--help")), 0)
    T.eq((run(app, "service:keygen", "--dir=" .. app)), 0, "as ./lynlua of build --out asks")
    -- The names every port has
    T.contains(select(2, run(app, "make:page", "price list")), "(/price-list)")
    T.contains(select(2, run(app, "make:component", "Badge")), "Badge.lynl")
    T.ok((run(app, "ui:add")) ~= 0)
    T.eq((run(app, "ui:add", "--all")), 0)
    T.contains(select(2, run(app, "ui:add", "--all")), "Every component is there already")
    T.eq((run(app, "check")), 0)
  end)
end)

T.test("a folder without an app is named, and stays empty", function()
  in_folder(function(run, dir)
    for _, case in ipairs({ { "check" }, { "serve" }, { "build" }, { "list" }, { "migrate" }, { "migrate:rollback" }, { "migrate:status" }, { "make:page", "A" },
      { "make:crud", "A", "x:int" }, { "make:component", "A" }, { "make:model", "A" }, { "make:migration", "a" }, { "ui:add", "DataTable" }, { "test" }, { "schedule:list" } }) do
      local code, said = run(dir, unpack(case))
      T.eq(code, 1, case[1])
      T.contains(said, "There is no lyn.json in " .. dir .. " or above: ")
      T.contains(said, " new my-app makes an app")
      T.same(fs.list_dir(dir), {})
    end
    -- From a folder of an app, that app
    T.eq((run(dir, "new", "app", "--minimal")), 0)
    T.eq((run(dir .. "/app/ui/pages", "make:page", "Inner")), 0)
    T.ok(fs.is_file(dir .. "/app/ui/pages/Inner.lynl"))
  end)
end)

T.test("migrations: named by the time in UTC, and after the newest one there", function()
  T.eq(Migrator.next_stamp({}, 1798106400), "2026_12_24_100000")
  T.eq(Migrator.next_stamp({ "2026_12_24_100000_a.lua", "20991231_235959_old.lua" }, 1798106400), "2026_12_24_100001")
  T.eq(Migrator.next_stamp({ "2027_12_31_235959_a.lua" }, 1798106400), "2028_01_01_000000")
  T.eq(Migrator.next_stamp({ "2028_02_28_235959_a.lua" }, 1798106400), "2028_02_29_000000")
  in_folder(function(run, dir)
    T.eq((run(dir, "new", "app")), 0)
    local app = dir .. "/app"
    for _, name in ipairs({ "create_zebras_table", "create_apes_table", "add_age_to_apes" }) do T.eq((run(app, "make:migration", name)), 0) end
    local names = {}
    for _, name in ipairs(fs.list_dir(app .. "/database/migrations")) do if name:find("%.lua$") then names[#names + 1] = name:gsub("^[%d_]+", "") end end
    T.same(names, { "create_users_table.lua", "create_zebras_table.lua", "create_apes_table.lua", "add_age_to_apes.lua" })
  end)
end)

T.test("migrate, migrate:rollback and migrate:status do what they say, though app/boot.lua migrates", function()
  in_folder(function(run, dir)
    T.eq((run(dir, "new", "app")), 0)
    local app = dir .. "/app"
    T.contains(select(2, run(app, "migrate:status")), "[pending]")
    local code, said = run(app, "migrate")
    T.eq(code, 0, said)
    T.contains(said, "Migrated 1 file(s): ")
    T.contains(select(2, run(app, "migrate")), "Migrated 0 file(s)")
    T.contains(select(2, run(app, "migrate:rollback")), "_create_users_table.lua")
    T.contains(select(2, run(app, "migrate:status")), "[pending]")
    Lyn.reset_all()
    local t = AppTester.new(Lyn.App.new(Lyn.Project.new(app)))
    t:get("/"):assert_ok()
    t.app.project:boot()
    T.ok(Lyn.Schema.has_table("users"), "served, the app has its tables")
  end)
end)

T.test("a frozen build leaves a manifest.json that isn't Lyn's alone", function()
  S.with_project({ ["lyn.json"] = '{ "cache": "." }', ["manifest.json"] = '{ "name": "Tea", "start_url": "/" }',
    ["ui/pages/index.lynl"] = "function HomePage()\n  return <p>x</p>\nend\n" }, function(dir, project)
    T.contains(project:freeze()[1], "manifest.json isn't Lyn's")
    T.eq(fs.read_file(dir .. "/manifest.json"), '{ "name": "Tea", "start_url": "/" }')
    fs.remove(dir .. "/manifest.json")
    T.same(Lyn.Project.new(dir):freeze(), {})
    T.same(Lyn.Project.new(dir):freeze(), {}, "its own it writes again")
  end)
end)

T.test("the command works through a link, from another folder, and says what is missing", function()
  in_folder(function(_, dir)
    fs.mkdir_p(dir .. "/bin")
    os.execute("ln -s '" .. COMMAND .. "' '" .. dir .. "/bin/lynlua'")
    local said, code = shell(dir, "lynlua new app --minimal && cd app && lynlua check", { PATH = dir .. "/bin:" .. os.getenv("PATH") })
    T.eq(code, 0, said)
    T.contains(said, "\n  lynlua serve\n", "by its name, which finds this program")
    local listed = fs.list_dir(dir)
    table.sort(listed)
    T.same(listed, { "app", "bin" }, "nothing in the home folder")
    said, code = shell(dir, "'" .. COMMAND .. "' version", { PATH = "/nowhere" })
    T.eq(code, 1)
    T.contains(said, "Lyn Lua needs LuaJIT 2.1, and luajit isn't there")
    T.contains(said, "sudo apt-get install -y git luajit libsqlite3-0 libssl3 curl")
    T.eq(str.contains and str.contains(said, "traceback") or said:find("traceback", 1, true) ~= nil, false)
  end)
end)

T.test("new: a folder with files is refused, an empty one and .git are fine", function()
  in_folder(function(run, dir)
    fs.write_file(dir .. "/full/notes.txt", "mine")
    local code = run(dir, "new", "full")
    T.eq(code, 1)
    T.same(fs.list_dir(dir .. "/full"), { "notes.txt" })
    fs.mkdir_p(dir .. "/fresh/.git")
    T.eq((run(dir, "new", "fresh")), 0)
  end)
end)
