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
  once = true, split = true, freeze = true,
}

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
    self.out("  cache [dir] / clear [dir]            Pre-warm or clear .lyn/cache")
    self.out("  make <Name> | make:model | make:crud | make:migration")
    self.out("  ui:list | ui:add | ui:export | ui:install")
    self.out("  migrate | migrate:rollback | migrate:status")
    self.out("  queue:work | queue:status | queue:failed | queue:retry")
    self.out("  schedule:list | schedule:run | schedule:work [--once]")
    self.out("  split:plan | service:keygen | lsp | hmr | version")
    return 0
  end

  if cmd == "version" or cmd == "--version" then
    self.out("lyn-lua " .. Version.VERSION .. " (" .. ((jit and jit.version) or _VERSION) .. ")")
    return 0
  end

  if cmd == "new" then
    local target = pos[1]
    if not target or target == "" then self.err("Usage: lynlua new <dir> [--minimal|--api|--saas] [--ext=llua]"); return 1 end
    local dir = str.starts_with(target, "/") and target or fs.join(self.cwd, target)
    local preset = flags.preset or (flags.api and "api") or (flags.saas and "saas") or (flags.minimal and "minimal")
    local res = require("lyn.cli.new_app").create(dir, { preset = preset or "default", extension = flags.ext })
    if not res.ok then self.err(res.error); return 1 end
    self.out("Created " .. res.name .. " (" .. res.preset .. ") in " .. res.dir .. "\n")
    self.out("  cd " .. target .. "\n  lynlua serve      http://127.0.0.1:8080, with Lyn Studio at /_lyn/studio"
      .. "\n  lynlua test       its tests, in tests/")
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
    local root = self:_load_project(flags.dir).root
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

  local project = self:_load_project(flags.dir or ((cmd == "build" or cmd == "serve" or cmd == "check" or cmd == "list" or cmd == "cache" or cmd == "clear" or cmd == "split:plan" or cmd == "hmr") and pos[1] or nil))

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
    fs.rm_rf(project:cache_path())
    self.out("Cleared cache at " .. project:cache_path())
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

  if cmd == "make" then
    local name = pos[1]
    if not name then self.err("Usage: lynlua make <ComponentName>"); return 1 end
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
    project:boot()
    local res = Scaffold.generate_crud(project, {
      model = name, fields = flags.fields, virtual = flags.virtual == true,
      auth = flags.auth == true, force = flags.force == true,
    })
    if not res.ok then self.err(res.error); return 1 end
    self.out("Created CRUD page " .. res.path .. " (" .. res.route .. ")")
    return 0
  end

  if cmd == "make:migration" then
    local res = Scaffold.make_migration(project, pos[1] or "migration")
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
    local res = UiKit.add(project, pos[1], flags.force == true)
    if not res.ok then self.err(res.error); return 1 end
    self.out("Installed " .. res.name .. " -> " .. res.path)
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
    project:boot()
    local mdir = project.migrations_dir
    if flags.migrations == true or flags.migrations == "" then self.err("--migrations needs a folder"); return 1 end
    if flags.migrations then mdir = str.starts_with(flags.migrations, "/") and flags.migrations or fs.join(self.cwd, flags.migrations) end
    if cmd == "migrate" then
      local ran = Migrator.migrate(mdir)
      self.out("Migrated " .. #ran .. " file(s)")
    elseif cmd == "migrate:rollback" then
      local rolled = Migrator.rollback(mdir)
      self.out("Rolled back " .. #rolled .. " file(s)")
    else
      for _, r in ipairs(Migrator.status(mdir)) do
        self.out(string.format("  [%s] %s (batch %s)", r.status, r.migration, tostring(r.batch or "-")))
      end
    end
    return 0
  end

  if cmd == "queue:work" or cmd == "queue:status" or cmd == "queue:failed" or cmd == "queue:retry" then
    project:boot()
    if cmd == "queue:work" then
      keep_activity(project)
      require("lyn.mail.mailer").ensure_queue_handler() -- (the app only calls Mailer.queue() in another process)
      local res = Queue.work({ queue = flags.queue or "default", max_jobs = tonumber(flags.max) or 100 })
      self.out("Processed " .. #res .. " job(s)")
    elseif cmd == "queue:status" then
      self.out(json.pretty(Queue.stats()))
    elseif cmd == "queue:failed" then
      self.out(json.pretty(Queue.failed(50)))
    elseif cmd == "queue:retry" then
      if flags.all or pos[1] == "all" then
        self.out("Retried " .. Queue.retry_all() .. " job(s)")
      else
        local nid = Queue.retry(tonumber(pos[1]) or 0)
        self.out(nid and ("Re-queued as job #" .. nid) or "Failed job not found")
      end
    end
    return 0
  end

  if cmd == "schedule:list" or cmd == "schedule:run" or cmd == "schedule:work" then
    Schedule.use_lock_directory(fs.join(project:cache_path(), "schedule-locks"))
    project:boot()
    if cmd ~= "schedule:list" then keep_activity(project) end
    if type(flags.studio) == "string" then -- Run now in Lyn Studio: this one task
      require("lyn.dev.task_runs").child(project, flags.studio)
    elseif cmd == "schedule:list" then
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
    local app = App.new(project)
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

  self.err("Unknown command: " .. tostring(cmd))
  return 1
end

return M
