-- Lyn Lua CLI Application (bin/lynlua): the same commands as lyn-php's bin/lyn.
local Version = require("lyn.version")
local Project = require("lyn.project")
local App = require("lyn.http.app")
local FileCompiler = require("lyn.compiler.file_compiler")
local ServerRegistry = require("lyn.runtime.server_registry")
local Migrator = require("lyn.db.migrator")
local Queue = require("lyn.queue.queue")
local Schedule = require("lyn.schedule.schedule")
local Mesh = require("lyn.service.mesh")
local ServiceAuth = require("lyn.service.service_auth")
local UiKit = require("lyn.ui.ui_kit")
local Scaffold = require("lyn.ui.scaffold")
local LspServer = require("lyn.lsp.server")
local json = require("lyn.util.json")
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}
M.__index = M

-- Flags without a value: what follows them is an argument of its own.
local BOOLEAN_FLAGS = {
  ["no-hot"] = true, force = true, virtual = true, auth = true, minimal = true, api = true, saas = true, all = true,
  once = true, split = true, freeze = true, public = true,
}

-- What each command takes besides its arguments. (--dir names the app's folder.)
local OPTIONS = {}
for line in ([[
new: minimal api saas preset ext
compile:
build: dir out
cache: dir
clear: dir
check: dir
list: dir
test: dir filter
make: dir force
make:component: dir force
make:page: dir force
make:model: dir force
make:migration: dir
make:crud: dir fields virtual auth public force
ui:list: dir
ui:add: dir all force
ui:export: dir name version author description
ui:install: dir force
migrate: dir migrations
migrate:rollback: dir migrations
migrate:status: dir migrations
queue:work: dir queue max once
queue:status: dir
queue:failed: dir
queue:retry: dir all
schedule:list: dir
schedule:run: dir studio
schedule:work: dir once studio
split:plan: dir
hmr: dir
serve: dir host port no-hot split replicas service service-port freeze
service:keygen:
]]):gmatch("[^\n]+") do
  local command, options = line:match("^(.-):%s(.*)$")
  if not command then command, options = line:match("^(.*):$"), "" end
  OPTIONS[command] = str.split(options, " ")
end

-- From now on this process notes the mails it sends and the tasks it runs for Lyn Studio, when it may (in development, and
-- Studio was in use lately). Returns the store.
local function keep_activity(project)
  local ActivityStore = require("lyn.dev.activity_store")
  ActivityStore.keep_in(project:cache_path())
  require("lyn.mail.mailer").watch(ActivityStore.note_mail)
  Schedule.watch(ActivityStore.note_run)
  return ActivityStore.new(project:cache_path())
end

local function parse_args(argv)
  local cmd = argv[1] or "help"
  local pos = {}
  local flags = {}
  local i = 2
  while i <= #argv do
    local a = argv[i]
    if a:sub(1, 2) == "--" then
      local k, v = a:sub(3):match("^([^=]+)=(.*)$")
      if k then
        flags[k] = v
      else
        local key = a:sub(3)
        if argv[i + 1] and argv[i + 1]:sub(1, 1) ~= "-" and not BOOLEAN_FLAGS[key] then
          flags[key] = argv[i + 1]
          i = i + 1
        else
          flags[key] = true
        end
      end
    else
      pos[#pos + 1] = a
    end
    i = i + 1
  end
  return cmd, pos, flags
end

function M.new(opts)
  opts = opts or {}
  return setmetatable({
    cwd = opts.cwd or fs.cwd(),
    out = opts.out or function(s) io.stdout:write(tostring(s) .. "\n") end,
    err = opts.err or function(s) io.stderr:write(tostring(s) .. "\n") end,
  }, M)
end

-- The most arguments a command takes, after its name. Those of "folder" take one: the app's folder.
local FOLDER_COMMANDS = {}
for name in ([[build cache clear check list serve split:plan hmr ui:list migrate migrate:rollback migrate:status
  queue:work queue:status queue:failed schedule:list schedule:run schedule:work]]):gmatch("%S+") do FOLDER_COMMANDS[name] = true end
local ONE_ARGUMENT = {
  make = "a component's name", ["make:component"] = "a component's name", ["make:page"] = "a page's name", ["make:model"] = "a name", ["make:crud"] = "a model or a table", ["make:migration"] = "a name",
  ["ui:export"] = "a file", ["ui:install"] = "a bundle", ["queue:retry"] = "a job's number",
}
-- These would make a name of a path
local NAME_ONLY = { ["make:model"] = true, ["make:crud"] = true, ["make:migration"] = true, ["make:page"] = true, ["ui:add"] = true }

-- What is wrong with a command's arguments, so none is left out silently; nil when nothing is.
local function wrong_arguments(cmd, pos, flags)
  if cmd == "ui:add" or cmd == "make:crud" then
    for i, name in ipairs(pos) do
      if name:find("[/\\]") or name:find("^%.+$") then
        return cmd .. " takes " .. (cmd == "ui:add" and "components' names" or i == 1 and ONE_ARGUMENT[cmd] or "fields after it, such as name:string")
          .. ", not a path: '" .. name .. "' (the app's folder is --dir=" .. name .. ")"
      end
    end
    return nil
  end
  local takes = FOLDER_COMMANDS[cmd] and "the app's folder" or ONE_ARGUMENT[cmd]
  if not takes then return nil end
  if cmd == "queue:retry" and flags.all and pos[1] then
    return "queue:retry --all takes no argument: '" .. pos[1] .. "' (the app's folder is --dir=" .. pos[1] .. ")"
  end
  if #pos > 1 then
    return cmd .. " takes one argument, " .. takes .. ": '" .. pos[2] .. "' is one too many"
      .. (FOLDER_COMMANDS[cmd] and "" or " (the app's folder is --dir=" .. pos[2] .. ")")
  end
  if pos[1] and NAME_ONLY[cmd] and (pos[1]:find("[/\\]") or pos[1]:find("^%.+$")) then
    return cmd .. " takes " .. takes .. ", not a path: '" .. pos[1] .. "' (the app's folder is --dir=" .. pos[1] .. ")"
  end
  return nil
end

function M:_full_path(path)
  return str.starts_with(path, "/") and path or fs.join(self.cwd, path)
end

-- fn() starts the app: what goes wrong is one line, not a stack of Lyn's own files. Returns what fn returned, or nil after
-- saying it.
function M:_start(fn)
  local ok, res = pcall(fn)
  if ok then return res end
  self.err("The app doesn't start: " .. (type(res) == "table" and tostring(res.message) or tostring(res)))
  return nil
end

-- without_migrating: for a command about migrations, which an app/boot.lua that migrates would undo or do first
function M:_boot(project, without_migrating)
  return self:_start(function()
    if without_migrating then Migrator.without_migrating(function() project:boot() end) else project:boot() end
    return true
  end)
end

-- The app's folder: this one or the nearest above it with a lyn.json. (An app may have none: then it is a folder with
-- ui/, a source folder of older projects, or app/boot.lua.) nil when there is no app.
local function app_folder(dir)
  local found = Project.find_config(dir)
  if found then return fs.dirname(found) end
  for _, name in ipairs({ "ui", "src", "app/boot.lua", "bootstrap.lua" }) do
    if fs.exists(fs.join(dir, name)) then return dir end
  end
  return nil
end

function M:_no_app(dir)
  self.err("There is no lyn.json in " .. (fs.realpath(dir) or dir) .. " or above: " .. self.command .. " new my-app makes an app")
  return 1
end

function M:_load_project(dir_opt)
  local root = dir_opt or self.cwd
  if not str.starts_with(root, "/") then root = fs.join(self.cwd, root) end
  local cfg = fs.join(root, "lyn.json")
  if fs.is_file(cfg) then
    return Project.from_config(cfg)
  end
  return Project.new(root)
end

-- Runs the tasks that are due now and says what happened. Returns false when one failed.
function M:_run_schedule()
  return self:_report_schedule(Schedule.run_due())
end

function M:_report_schedule(results)
  local done, failed, skipped = 0, 0, 0
  for _, r in ipairs(results) do
    if r.status == "error" then
      failed = failed + 1
      self.err("Scheduled task '" .. r.name .. "' failed: " .. tostring(r.error))
    elseif r.status == "skipped_overlap" then
      skipped = skipped + 1
      self.out("Skipped '" .. r.name .. "': its last run hasn't finished")
    else
      done = done + 1
    end
  end
  self.out("Ran " .. done .. " scheduled task(s)" .. (failed > 0 and ", " .. failed .. " failed" or "")
    .. (skipped > 0 and ", " .. skipped .. " skipped" or ""))
  return failed == 0
end

-- The lyn-lua folder this file is in
local function framework_dir()
  return fs.realpath((debug.getinfo(1, "S").source:gsub("^@", ""):gsub("lua/lyn/cli/application%.lua$", "") .. "."))
end

-- One word for a shell
local function shell_word(text)
  if text:find("^[%w_./:@%%+,=-]+$") then return text end
  return "'" .. text:gsub("'", "'\\''") .. "'"
end

-- This program as a person types it from any folder: its name when that is this program, else its path
local function command_name()
  local own = fs.join(framework_dir(), "bin", "lynlua")
  for _, folder in ipairs(str.split(fs.getenv("PATH") or "", ":")) do
    local named = str.starts_with(folder, "/") and fs.join(folder, "lynlua")
    if named and fs.is_file(named) then -- (the first one is what the shell runs)
      if fs.realpath(named) == own then return "lynlua" end
      break
    end
  end
  return shell_word(own)
end

-- Who may open a page of make:crud, and the way in
function M:_who_may_open(project, made, address)
  if made.access == "public" then
    self.out("Everybody may open the page and change its rows, also signed out (--public).")
    return
  end
  local has = function(name) return project:routes():match_page("/" .. name) ~= nil end
  local admin = made.access == "admin"
  self.out(admin and "Only accounts that the gate admin lets in may open the page and call its functions."
    or "Everybody who is signed in may open the page and change its rows. For admins only, write -- @auth('admin') instead of -- @auth.")
  if not has("login") then
    self.out("This app has no page /login yet: make one (`" .. self.command .. " new` without --minimal starts with one), or make the page again with"
      .. " --public --force, open to everybody.")
    return
  end
  self.out("The way in: " .. (has("register") and "sign up at " .. address .. "/register" or "sign in at " .. address .. "/login")
    .. (admin and ", then give your account the role admin in Studio (" .. address .. "/_lyn/studio, Database, SQL Runner, with \"Allow write queries\" ticked):\n"
      .. "  UPDATE users SET role = 'admin' WHERE email = 'you@example.com'" or ""))
  if admin and not require("lyn.auth.auth").gates().admin then
    self.out("The gate admin isn't defined yet: in app/boot.lua, Auth.define_gate(\"admin\", function(user) return user.role == \"admin\" end)")
  end
end

-- --port, else "port" in lyn.json, else 8080; or nil and what is wrong with it
local function serve_port(project, flags)
  if flags.port == nil then return project.port or 8080 end
  local port = tostring(flags.port):match("^%d+$") and tonumber(flags.port)
  if not port or port > 65535 then return nil, "--port needs a number from 1 to 65535 (0: any free port)" end
  return port
end

-- A server that already has its port: nothing is started, or said to be, before that. nil after saying what is wrong.
function M:_bind(app, opts)
  local server = require("lyn.http.dev_server").new(app, opts)
  local ok, err = pcall(server.bind, server)
  if ok then return server end
  if server.port_in_use then
    err = string.format("Port %d is already in use on %s, perhaps by another `lynlua serve`. Stop that program, or choose another port: --port=%d",
      server.port, server.host, server.port < 65535 and server.port + 1 or 8081)
  end
  self.err(err)
  return nil
end

-- The node of one service: no hot reloading, Studio or admin console.
function M:_serve_node(app, host, port)
  local Split = require("lyn.service.split")
  if not ServiceAuth.secret() then
    self.err("LYN_SERVICE_SECRET is not set, so this node would refuse every call: give it the gateway's (lynlua service:keygen makes one)")
    return 1
  end
  local orphaned = Split.orphan_check()
  local server = self:_bind(app, { host = host, port = port, quiet = true, on_tick = orphaned })
  if not server then return 1 end
  if not orphaned then self.out(string.format("Service '%s' listening on http://%s:%d", Mesh.self_name(), host, server.bound_port)) end
  io.stdout:flush()
  server:start()
  return 0
end

function M:_serve(app, host, port)
  local server = self:_bind(app, { host = host, port = port, quiet = true })
  if not server then return 1 end
  self.out(server:banner() .. "\nPress Ctrl+C to stop.")
  io.stdout:flush()
  server:start()
  return 0
end

-- The gateway, with the node(s) of every @service next to it.
function M:_serve_split(project, app, host, port, flags)
  local Split = require("lyn.service.split")
  project:refresh()
  local luajit = require("lyn.util.process").luajit()
  local framework = framework_dir()
  self.out("Lyn Lua services:")
  local split = Split.new({
    replicas = flags.replicas, first_port = tonumber(flags["service-port"]), taken = port,
    out = self.out, err = self.err,
    command = function(service, node_port)
      return { luajit, fs.join(framework, "bin", "lynlua"), "serve", "--dir=" .. project.root,
        "--service=" .. service, "--port=" .. node_port, flags.freeze and "--freeze" or "--no-hot" }
    end,
  })
  if not split then
    self.out("  none: no function has -- @service('name'), so everything runs in this process")
    return self:_serve(app, host, port)
  end
  local server = self:_bind(app, { host = host, port = port, on_tick = function() split:tick() end })
  if not server then return 1 end
  local ok, err = pcall(function()
    split:start()
    self.out(string.format("  %-12s http://%s:%d", "gateway", host, server.bound_port))
    io.stdout:flush()
    server:start()
  end)
  split:stop()
  if not ok then error(err, 0) end
  return 0
end

function M:run(argv)
  local cmd, pos, flags = parse_args(argv or {})
  self.command = command_name()
  if cmd ~= "lsp" and (flags.help or str.contains_value(pos, "-h")) then cmd = "help" end
  if OPTIONS[cmd] then
    local names = str.keys(flags)
    table.sort(names)
    for _, name in ipairs(names) do
      -- (--dir always: ./lynlua of `build --out` gives it to every command)
      if name ~= "dir" and not str.contains_value(OPTIONS[cmd], name) then
        self.err("There is no option --" .. str.log_safe(name, 60) .. " for " .. cmd
          .. (#OPTIONS[cmd] == 0 and ", it has none" or "; it has --" .. table.concat(OPTIONS[cmd], ", --")) .. " (see " .. self.command .. " help)")
        return 1
      end
    end
  end

  if cmd == "help" or cmd == "--help" or cmd == "-h" then
    self.out("Lyn Lua v" .. Version.VERSION .. " — Full-stack LuaJIT + JSX framework\n")
    self.out("Commands:")
    self.out("  new <dir> [--minimal|--api|--saas]   Scaffold a new Lyn Lua app (--ext=llua: its files are named .llua)")
    self.out("  compile <file.lynl>                Compile a single .lynl file and inspect output")
    self.out("  build [dir] [--out=dist]             Compile all .lynl files; --out writes a folder to deploy")
    self.out("  serve [dir] [--host=127.0.0.1] [--port=8080] [--no-hot] [--split [--replicas=1]] [--service=name]")
    self.out("  check [dir]                          Static diagnostics across all .lynl files")
    self.out("  test [file...] [--filter=text]       Run the app's tests/test_*.lua")
    self.out("  list [dir]                           List pages, endpoints, and RPC functions")
    self.out("  cache [dir] / clear [dir]            Fill or delete the compile cache (.lyn-cache)")
    self.out("  make:page <Name> | make:component <Name> | make:model <Name> | make:migration <name>")
    self.out("  make:crud <Name> [--fields=name:string,price:float] [--public] [--virtual] [--force]")
    self.out("                                       A page for a table, for people who are signed in; --public: for everybody")
    self.out("  ui:list [dir] | ui:add <Name>|--all | ui:export | ui:install")
    self.out("  migrate [dir] | migrate:rollback [dir] | migrate:status [dir]")
    self.out("  queue:work [dir] | queue:status [dir] | queue:failed [dir] | queue:retry <id>|--all")
    self.out("  schedule:list [dir] | schedule:run [dir] | schedule:work [dir] [--once]")
    self.out("  split:plan [dir] | service:keygen | lsp | hmr [dir] | version")
    self.out("The app's folder is [dir], or --dir=folder with every command; without it, the current folder.")
    return 0
  end

  if cmd == "version" or cmd == "--version" then
    self.out("lyn-lua " .. Version.VERSION .. " (" .. ((jit and jit.version) or _VERSION) .. ")")
    return 0
  end

  if cmd == "new" then
    local target = pos[1]
    if not target or target == "" then self.err("Usage: lynlua new <dir> [--minimal|--api|--saas] [--ext=llua]"); return 1 end
    if #pos > 1 then self.err("new takes one argument, the new app's folder: '" .. pos[2] .. "' is one too many"); return 1 end
    if (flags.api and 1 or 0) + (flags.saas and 1 or 0) + (flags.minimal and 1 or 0) + (flags.preset and 1 or 0) > 1 then
      self.err("Take one preset: --minimal, --api or --saas"); return 1
    end
    local dir = str.starts_with(target, "/") and target or fs.join(self.cwd, target)
    local preset = flags.preset or (flags.api and "api") or (flags.saas and "saas") or (flags.minimal and "minimal")
    local res = require("lyn.cli.new_app").create(dir, { preset = preset or "default", extension = flags.ext })
    if not res.ok then self.err(res.error); return 1 end
    self.out("Created " .. res.name .. " (" .. res.preset .. ") in " .. res.dir .. "\n")
    local with_accounts = res.preset == "default" or res.preset == "saas"
    self.out("Next:\n  cd " .. shell_word(target) .. "\n  " .. self.command .. " serve\n")
    self.out("The app: http://127.0.0.1:8080" .. (with_accounts and " (sign up at http://127.0.0.1:8080/register)" or "")
      .. "\nStudio:  http://127.0.0.1:8080/_lyn/studio\nTests:   " .. self.command .. " test")
    return 0
  end

  if cmd == "compile" then
    local file = pos[1]
    if not file then self.err("Usage: lynlua compile <file.lynl>"); return 1 end
    local full = str.starts_with(file, "/") and file or fs.join(self.cwd, file)
    local src = fs.read_file(full)
    if not src then self.err("File not found: " .. full); return 1 end
    local ok, res = pcall(FileCompiler.compile, src, { path = file })
    if not ok then self.err("Compile error: " .. tostring(res)); return 1 end
    self.out("-- Lua output (" .. #res.lua_code .. " bytes), JS output (" .. #res.js_code .. " bytes)")
    self.out(res.lua_code)
    return 0
  end

  if cmd == "service:keygen" then
    self.out(ServiceAuth.keygen())
    return 0
  end

  if cmd == "test" then
    -- Before .env is read: a test never runs as production
    for _, name in ipairs({ "APP_ENV", "LYN_ENV" }) do fs.setenv(name, "testing") end
    local Runner = require("lyn.testing.runner")
    if #pos == 1 and not flags.dir and fs.is_file(fs.join(self:_full_path(pos[1]), "lyn.json")) then
      flags.dir, pos = pos[1], {} -- another app's folder: its tests, on that app
    end
    local folder = app_folder(flags.dir and self:_full_path(flags.dir) or self.cwd)
    if not folder then return self:_no_app(flags.dir and self:_full_path(flags.dir) or self.cwd) end
    flags.dir = folder
    local root = self:_load_project(folder).root
    local files, why = Runner.resolve(root, pos, self.cwd)
    if not files then self.err(why); return 1 end
    if #files == 0 then
      self.err("No tests: write one in tests/test_*.lua (see docs/testing.md)")
      return 1
    end
    local _, failed = Runner.run({
      root = root, files = files, filter = type(flags.filter) == "string" and flags.filter or nil,
      out = self.out, err = self.err, make_project = function() return self:_load_project(flags.dir) end,
    })
    return failed == 0 and 0 or 1
  end

  if cmd == "lsp" then
    LspServer.new():run_stdio()
    return 0
  end

  local wrong = wrong_arguments(cmd, pos, flags)
  if wrong then self.err(wrong); return 1 end
  local folder = flags.dir
  if FOLDER_COMMANDS[cmd] and pos[1] then
    if folder then self.err("The app's folder is given twice: '" .. pos[1] .. "' and --dir=" .. tostring(folder)); return 1 end
    folder = pos[1]
  end
  if folder == true or folder == "" then self.err("--dir needs a folder"); return 1 end
  if folder and not fs.is_dir(self:_full_path(folder)) then self.err("No such folder: " .. folder); return 1 end
  if not OPTIONS[cmd] then
    self.err("There is no command " .. str.log_safe(tostring(cmd), 60) .. " (see " .. self.command .. " help)")
    return 1
  end
  local start = folder and self:_full_path(folder) or self.cwd
  local root = app_folder(start)
  if not root then return self:_no_app(start) end
  local project = self:_load_project(root)

  if cmd == "build" or cmd == "cache" then
    local res = project:build()
    if #res.problems > 0 then
      for _, p in ipairs(res.problems) do self.err(tostring(p)) end
      return 1
    end
    self.out(string.format("Built %d file(s) in %.1f ms", res.compiled_files, res.duration_ms))
    if flags.out then
      if cmd ~= "build" or flags.out == true or flags.out == "" then self.err("Usage: lynlua build [dir] --out=dist"); return 1 end
      local out = str.starts_with(flags.out, "/") and flags.out or fs.join(self.cwd, flags.out)
      local ok, made = pcall(require("lyn.cli.deploy").build, project, framework_dir(), out)
      if not ok then self.err(tostring(made)); return 1 end
      self.out(string.format("Wrote %d file(s) to %s: copy it to the server and run ./start there", made.files, made.out))
      if #made.left_out > 0 then
        self.out("Left out (secrets or local data): " .. table.concat(made.left_out, ", "))
      end
    end
    return 0
  end

  if cmd == "clear" then
    local cleared, why = pcall(project.clear, project)
    if not cleared then self.err(tostring(why)); return 1 end
    local path = project:cache_path()
    local others = fs.is_dir(path) and not fs.is_symlink(path)
    self.out("Cleared cache at " .. path .. (others and " (files that aren't Lyn's stay)" or ""))
    return 0
  end

  if cmd == "check" then
    project:refresh()
    local probs = project:all_problems()
    if #probs == 0 then
      self.out("OK — 0 problems across " .. #(project:source_files()) .. " file(s)")
      return 0
    end
    for _, p in ipairs(probs) do self.err(tostring(p)) end
    return 1
  end

  if cmd == "list" then
    project:refresh()
    local rt = project:routes()
    self.out("Pages (" .. #rt.pages .. "):")
    for _, p in ipairs(rt.pages) do self.out("  GET  " .. p.path .. "  -> " .. p.component) end
    self.out("Endpoints (" .. #rt.endpoints .. "):")
    for _, e in ipairs(rt.endpoints) do self.out("  " .. e.method .. "  " .. e.path .. "  -> " .. e.fn) end
    local rpcs = ServerRegistry.rpc_functions()
    local keys = str.keys(rpcs); table.sort(keys)
    self.out("RPC Functions (" .. #keys .. "):")
    for _, k in ipairs(keys) do self.out("  RPC  " .. k) end
    return 0
  end

  if cmd == "make:page" then
    if not pos[1] then self.err("Usage: lynlua make:page <Name>"); return 1 end
    local res = Scaffold.make_page(project, pos[1], flags.force == true)
    if not res.ok then self.err(res.error); return 1 end
    self.out("Created " .. res.path .. (res.route and " (" .. res.route .. ")" or ""))
    return 0
  end

  if cmd == "make" or cmd == "make:component" then
    local name = pos[1]
    if not name then self.err("Usage: lynlua " .. cmd .. " <ComponentName>"); return 1 end
    local res = Scaffold.make_component(project, name, flags.force == true)
    if not res.ok then self.err(res.error); return 1 end
    self.out("Created " .. res.path)
    return 0
  end

  if cmd == "make:model" then
    local name = pos[1]
    if not name then self.err("Usage: lynlua make:model <ModelName>"); return 1 end
    local res = Scaffold.make_model(project, name, flags.force == true)
    if not res.ok then self.err(res.error); return 1 end
    self.out("Created " .. res.path)
    return 0
  end

  if cmd == "make:crud" then
    local name = pos[1]
    if not name then self.err("Usage: lynlua make:crud <ModelOrTable>"); return 1 end
    if flags.fields == true then self.err("--fields needs a list: --fields=name:string,price:float"); return 1 end
    if not self:_boot(project, true) then return 1 end
    local fields = { flags.fields, unpack(pos, 2) }
    if not flags.fields then fields = { unpack(pos, 2) } end
    local res = Scaffold.generate_crud(project, {
      model = name, fields = table.concat(fields, ","), virtual = flags.virtual == true,
      auth = flags.auth == true, public = flags.public == true, force = flags.force == true,
    })
    if not res.ok then self.err(res.error); return 1 end
    local address = "http://127.0.0.1:" .. tostring(project.port or 8080)
    self.out("Created CRUD page " .. res.path .. " (" .. res.route .. ")")
    if res.migration then self.out("Created migration " .. res.migration) end
    self.out("\nNext:\n" .. (res.migration and "  " .. self.command .. " migrate\n" or "") .. "  " .. self.command .. " serve\nThen open " .. address .. res.route)
    self:_who_may_open(project, res, address)
    return 0
  end

  if cmd == "make:migration" then
    if not pos[1] then self.err("Usage: lynlua make:migration <name>"); return 1 end
    local res = Scaffold.make_migration(project, pos[1])
    if not res.ok then self.err(res.error); return 1 end
    self.out("Created migration " .. res.path)
    return 0
  end

  if cmd == "ui:list" then
    for _, c in ipairs(UiKit.catalog(project)) do
      self.out(string.format("  %-14s v%s %s — %s", c.name, c.version, c.installed and "[installed]" or "           ", c.description))
    end
    return 0
  end

  if cmd == "ui:add" then
    local names = pos
    if flags.all then
      names = {}
      for _, c in ipairs(UiKit.catalog(project)) do
        if flags.force or not c.installed then names[#names + 1] = c.name end
      end
      if #names == 0 then self.out("Every component is there already (--force writes them again)") end
    elseif #names == 0 then
      self.err("Say which component, or --all: " .. self.command .. " ui:list shows them")
      return 1
    end
    for _, name in ipairs(names) do
      local res = UiKit.add(project, name, flags.force == true)
      if not res.ok then self.err(res.error); return 1 end
      self.out("Installed " .. res.name .. " -> " .. res.path)
    end
    return 0
  end

  if cmd == "ui:export" then
    local res = UiKit.export_bundle(project, pos[1], { name = flags.name, version = flags.version, author = flags.author, description = flags.description })
    if not res.ok then self.err(res.error); return 1 end
    self.out(json.pretty(res.bundle))
    return 0
  end

  if cmd == "ui:install" then
    local src = pos[1]
    if not src then self.err("Usage: lynlua ui:install <bundle.json>"); return 1 end
    local raw = fs.is_file(src) and fs.read_file(src) or src
    local res = UiKit.install_bundle(project, raw, flags.force == true)
    if not res.ok then self.err(res.error); return 1 end
    self.out("Installed bundle " .. res.name .. " -> " .. res.path)
    return 0
  end

  if cmd == "migrate" or cmd == "migrate:rollback" or cmd == "migrate:status" then
    if not self:_boot(project, true) then return 1 end
    local mdir = project.migrations_dir
    if flags.migrations == true or flags.migrations == "" then self.err("--migrations needs a folder"); return 1 end
    if flags.migrations then mdir = str.starts_with(flags.migrations, "/") and flags.migrations or fs.join(self.cwd, flags.migrations) end
    if cmd ~= "migrate:status" then
      local ok, done = pcall(cmd == "migrate" and Migrator.migrate or Migrator.rollback, mdir)
      if not ok then self.err(type(done) == "table" and tostring(done.message) or tostring(done)); return 1 end
      self.out((cmd == "migrate" and "Migrated " or "Rolled back ") .. #done .. " file(s)" .. (#done > 0 and ": " .. table.concat(done, ", ") or ""))
    else
      if #Migrator.new(mdir):discover_files() == 0 then self.out("There are no migrations") end
      for _, r in ipairs(Migrator.status(mdir)) do
        self.out(string.format("  [%s] %s (batch %s)", r.status, r.migration, tostring(r.batch or "-")))
      end
    end
    return 0
  end

  if cmd == "queue:work" or cmd == "queue:status" or cmd == "queue:failed" or cmd == "queue:retry" then
    if not self:_boot(project) then return 1 end
    if cmd == "queue:work" then -- (it ends when the queue is empty; --once says so)
      keep_activity(project)
      require("lyn.mail.mailer").ensure_queue_handler() -- (the app only calls Mailer.queue() in another process)
      local res = Queue.work({ queue = flags.queue or "default", max_jobs = tonumber(flags.max) or 100 })
      self.out("Processed " .. #res .. " job(s)")
    elseif cmd == "queue:status" then
      self.out(json.pretty(Queue.stats()))
    elseif cmd == "queue:failed" then
      local failed = Queue.failed(50)
      self.out(json.pretty(json.array(failed))) -- (JSON in any case: scripts read it)
      if #failed == 0 then self.err("No failed jobs") end
    elseif cmd == "queue:retry" then
      if flags.all or pos[1] == "all" then
        self.out("Retried " .. Queue.retry_all() .. " job(s)")
      else
        local id = pos[1] and pos[1]:match("^%d+$")
        if not id then self.err("Usage: lynlua queue:retry <id> or --all (the numbers are in queue:failed)"); return 1 end
        local nid = Queue.retry(tonumber(id))
        self.out(nid and ("Re-queued as job #" .. nid) or "Failed job not found")
      end
    end
    return 0
  end

  if cmd == "schedule:list" or cmd == "schedule:run" or cmd == "schedule:work" then
    Schedule.use_lock_directory(fs.join(project:cache_path(), "schedule-locks"))
    if not self:_boot(project) then return 1 end
    if cmd ~= "schedule:list" then keep_activity(project) end
    if type(flags.studio) == "string" then -- Run now in Lyn Studio: this one task
      require("lyn.dev.task_runs").child(project, flags.studio)
    elseif cmd == "schedule:list" then
      if #Schedule.tasks() == 0 then self.out("No scheduled tasks") end
      for _, t in ipairs(Schedule.tasks()) do
        local problem = t:problem()
        self.out(string.format("  %-15s %s %s", t.expression, t.name, t.description) .. (problem and "\n    Never runs: " .. problem or ""))
      end
    elseif cmd == "schedule:run" or flags.once then
      if not self:_run_schedule() then return 1 end
    else
      if #Schedule.tasks() == 0 then
        self.err("No scheduled tasks: register them in app/boot.lua with Schedule.call or Schedule.job")
        return 1
      end
      self.out("Running " .. #Schedule.tasks() .. " scheduled task(s) when they are due. Ctrl-C stops.")
      io.stdout:flush()
      Schedule.work({ report = function(results, minute)
        if #results > 0 then
          self.out(os.date("%Y-%m-%d %H:%M", minute))
          self:_report_schedule(results)
          io.stdout:flush()
        end
      end })
    end
    return 0
  end

  if cmd == "split:plan" then
    project:refresh()
    local svcs = Mesh.discover_services(ServerRegistry.symbols())
    local names = str.keys(svcs); table.sort(names)
    self.out("Microservice split plan (" .. #names .. " service(s)):")
    for _, s in ipairs(names) do
      self.out("  " .. s .. ": " .. table.concat(svcs[s], ", "))
    end
    return 0
  end

  if cmd == "hmr" then
    local Hmr = require("lyn.dev.hmr")
    local h = Hmr.new(project, project:public_path())
    self.out(json.pretty(h:snapshot()))
    return 0
  end

  if cmd == "serve" then
    if flags.freeze then flags["no-hot"] = true end
    local app = self:_start(function() return App.new(project) end)
    if not app then return 1 end
    if flags.freeze then
      -- Compiled once, here: later changes to the files are not looked at
      local problems = project:freeze()
      if #problems > 0 then
        for _, p in ipairs(problems) do self.err(tostring(p)) end
        return 1
      end
    end
    if flags.service == true or flags.service == "" then self.err("--service needs a name: --service=billing"); return 1 end
    if flags.service then Mesh.identify(flags.service) end
    local host = flags.host or "127.0.0.1"
    local port, wrong = serve_port(project, flags)
    if not port then self.err(wrong); return 1 end
    if Mesh.is_isolated_service() then
      if flags.split then self.err("--split starts the services itself: leave out --service and LYN_SERVICE_NAME"); return 1 end
      return self:_serve_node(app, host, port)
    end
    if not flags["no-hot"] then app:hot() end
    local activity = keep_activity(project)
    if app:studio_panel() then
      pcall(activity.renew, activity)
      pcall(activity.prune_mails, activity)
    end
    if flags.split then return self:_serve_split(project, app, host, port, flags) end
    return self:_serve(app, host, port)
  end

  error("no code for " .. cmd)
end

return M
