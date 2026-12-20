-- Breakpoints (docs/hot-reloading.md, "Debug in VS Code"): the source maps of dev pages, `lynlua serve --reuse`, and
-- the .vscode files `lynlua new` writes.
local T = require("harness")
local Lyn = require("lyn")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local crypto = require("lyn.util.crypto")
local FileCompiler = require("lyn.compiler.file_compiler")
local Hmr = require("lyn.dev.hmr")
local AppTester = require("lyn.testing.app_tester")
local BrowserSession = require("lyn.testing.browser_session")

local PAGE = [=[
function secret_rows()
  return os.getenv("SECRET_TABLE")
end

local function shout(text)
  return text .. "!"
end

function Row(n)
  local shown = n * 2
  return <li>{shown}</li>
end

-- @route('GET', '/')
function Index()
  local count = 0
  local note = ""

  local function add(e)
    local step = 1
    if count > 5 then
      step = 2
    elseif count > 3 then
      step = 3
    end
    for i = 1, step do
      count = count + 1
    end
    repeat
      step = step - 1
    until step < 1
  end

  return (
    <main>
      <button id="b" onClick={add}>{"n" .. count}</button>
      <i id="c" onClick={
        function()
          count = 0
          note = "reset"
        end
      }>{note}</i>
      <u id="d" onClick={() => note = "short"}>x</u>
      <ul>{table_map({ 1, 2 }, function(i)
        if count < i then return nil end
        return <Row n={i} />
      end)}</ul>
    </main>
  )
end
]=]
-- The lines of the statements in handlers
local HANDLER_LINES = { 20, 21, 22, 23, 24, 26, 27, 29, 30, 31, 39, 40, 43 }

local ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

-- A script's source map, and { line in the source, the generated line } for each mapped line
local function decode(script)
  local map = json.decode(crypto.base64_decode(script:match("base64,(%S+)")))
  local out, line, generated = {}, 0, {}
  for text in (script .. "\n"):gmatch("(.-)\n") do generated[#generated + 1] = text end
  local at = 0
  for segments in (map.mappings .. ";"):gmatch("(.-);") do
    at = at + 1
    for segment in segments:gmatch("[^,]+") do
      local fields, value, shift = {}, 0, 1
      for c in segment:gmatch(".") do
        local digit = ALPHABET:find(c, 1, true) - 1
        value = value + (digit % 32) * shift
        shift = shift * 32
        if digit < 32 then
          fields[#fields + 1] = value % 2 == 1 and -(value - 1) / 2 or value / 2
          value, shift = 0, 1
        end
      end
      line = line + fields[3]
      out[#out + 1] = { line = line + 1, js = generated[at] }
    end
  end
  return map, out
end

local dir
local function app(hot)
  Lyn.reset_all()
  if not dir then
    dir = fs.mkdtemp("lyn vscode é")
    fs.mkdir_p(fs.join(dir, "ui/pages"))
    fs.write_atomic(fs.join(dir, "lyn.json"), [[{ "name": "debug", "sourceDir": "ui", "publicDir": "public", "cacheDir": ".lyn-cache" }]])
    fs.write_atomic(fs.join(dir, "ui/pages/index.lynl"), PAGE)
  end
  local a = Lyn.App.new(Lyn.Project.from_config(fs.join(dir, "lyn.json")))
  if hot then a:hot() end
  return a
end

local function scripts_of(page)
  local out = {}
  for js in page:gmatch("<script data%-lyn%-components>(.-)</script>") do out[#out + 1] = js end
  return out
end

T.test("source maps: each statement of a handler has a line of its own, which points to the .lynl file", function()
  local scripts = scripts_of(AppTester.new(app(true)):get("/").body)
  T.eq(#scripts, 2, "the runtime's part and the component's")
  local script = scripts[2]
  T.ok(script:find("//# sourceURL=lyn:///ui/pages/index.lynl.ui.pages.index.Index.js", 1, true))
  local map, mapped = decode(script)
  T.eq(#map.sources, 1)
  local path = map.sources[1]:match("^file://(/.*)$"):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
  T.eq(fs.realpath(path), fs.realpath(fs.join(dir, "ui/pages/index.lynl")))
  T.eq(map.sourcesContent, nil)

  local lines = {}
  for _, m in ipairs(mapped) do lines[#lines + 1] = m.line end
  table.sort(lines)
  T.eq(table.concat(lines, ","), table.concat(HANDLER_LINES, ","))
  for _, m in ipairs(mapped) do
    for _, loading in ipairs({ "register(", "events:", "texts:", "blocks:", "fn:" }) do
      T.ok(not m.js:find(loading, 1, true), m.js)
    end
    if m.line == 27 then T.eq(m.js:sub(1, 34), "s.count=__pe.php.lua_add(s.count,1") end
    if m.line == 40 then T.eq(m.js, 's.note="reset"') end
  end
  T.ok(not script:find("SECRET_TABLE", 1, true) and not json.encode(map):find("SECRET_TABLE", 1, true))
end)

T.test("source maps: the page works the same with them", function()
  for _, hot in ipairs({ true, false }) do
    local ok, info = BrowserSession.new(app(hot)):visit_and_run("/", [[
      const see = (id) => document.getElementById(id).textContent;
      const click = async (id) => { document.getElementById(id).dispatchEvent({ type: 'click' }); await settle(); };
      const seen = [];
      for (let i = 0; i < 5; i++) { await click('b'); seen.push(see('b')); }
      assert.deepEqual(seen, ['n1', 'n2', 'n3', 'n4', 'n7']);
      await click('c');
      assert.deepEqual([see('b'), see('c')], ['n0', 'reset']);
      await click('d');
      assert.equal(see('c'), 'short');
    ]])
    T.ok(ok, tostring(info))
  end
end)

T.test("source maps: pages without hot reloading have none", function()
  local scripts = scripts_of(AppTester.new(app(false)):get("/").body)
  T.eq(#scripts, 1)
  T.ok(not scripts[1]:find("sourceMappingURL", 1, true) and not scripts[1]:find("sourceURL", 1, true))
  local compiled = FileCompiler.compile(PAGE, { path = "ui/pages/index.lynl" })
  T.ok(not compiled.js_code:find("[\5\6\n]"), "marks or lines in the code of production pages")
  T.ok(compiled.js_code:find("{s.count=0;s.note=\"reset\"}", 1, true), compiled.js_code)
end)

-- ---------------------------------------------------------------------------------------------------------------

local CLI = fs.join(fs.realpath(T.root), "bin/lynlua")

local function run(cmd)
  local p = io.popen("{ " .. cmd .. "; } 2>&1; echo \"exit=$?\"")
  local out = p:read("*a")
  p:close()
  return out:match("^(.*)exit=%d+%s*$"), tonumber(out:match("exit=(%d+)%s*$"))
end

local function new_app(preset)
  local path = fs.join(fs.mkdtemp("lyn-vscode-new"), "app")
  local out, code = run(string.format("'%s' new '%s' %s", CLI, path, preset or ""))
  T.eq(code, 0, out)
  return path
end

-- Starts `lynlua serve` in project (or another program) on a free port, calls fn(port, output so far), and stops it
local function serving(project, fn)
  local log = fs.join(fs.mkdtemp("lyn-vscode-serve"), "log")
  local p = io.popen(string.format("cd '%s' && { exec '%s' serve --port=0 > '%s' 2>&1 & echo $!; }", project, CLI, log))
  local pid = p:read("*l")
  p:close()
  local port, text
  for _ = 1, 200 do
    text = fs.read_file(log) or ""
    port = text:match("listening on http://127%.0%.0%.1:(%d+) %(")
    if port then break end
    os.execute("sleep 0.05")
  end
  local ok, err = pcall(function()
    T.ok(port, "serve said: " .. text)
    fn(port, text)
  end)
  os.execute("kill " .. pid .. " 2>/dev/null")
  if not ok then error(err, 0) end
end

local function vscode(project, name)
  return json.decode(assert(fs.read_file(fs.join(project, ".vscode", name))))
end

-- endsPattern as a JavaScript regular expression, as VS Code reads it
local function ends(project, text)
  local pattern = vscode(project, "tasks.json").tasks[1].problemMatcher.background.endsPattern
  local dir_ = fs.mkdtemp("lyn-vscode-match")
  fs.write_atomic(fs.join(dir_, "in.json"), json.encode({ pattern = pattern, text = text }))
  local out = run(string.format("node -e 'const i = JSON.parse(require(\"fs\").readFileSync(process.argv[1]));"
    .. "console.log(i.text.split(/\\n/).some((l) => new RegExp(i.pattern).test(l)))' '%s'", fs.join(dir_, "in.json")))
  return out:match("^true") ~= nil
end

T.test("lynlua new: the .vscode files name each other, and keep what is there", function()
  for _, preset in ipairs({ "", "--api", "--saas" }) do
    local project = new_app(preset)
    local labels = {}
    for _, task in ipairs(vscode(project, "tasks.json").tasks) do
      labels[task.label] = task
      T.eq(task.command, "lynlua serve --reuse")
      T.eq(task.isBackground, true)
      T.eq(task.problemMatcher.pattern.regexp, "^(__lyn_none__)(\\d+)(.*)$")
    end
    local launch = vscode(project, "launch.json").configurations
    T.eq(#launch, 1)
    T.eq(launch[1].name, "Lyn: browser only")
    T.eq(launch[1].type, "chrome")
    T.eq(launch[1].url, "http://127.0.0.1:8000")
    T.eq(launch[1].skipFiles[1], "**/_lyn/**")
    T.ok(labels[launch[1].preLaunchTask])
    T.eq(vscode(project, "settings.json")["debug.allowBreakpointsEverywhere"], true)
  end
  local project = new_app()
  local settings = fs.join(project, ".vscode/settings.json")
  fs.write_atomic(settings, '{ "mine": 1 }')
  run(string.format("'%s' new '%s'", CLI, project))
  T.eq(fs.read_file(settings), '{ "mine": 1 }')
end)

T.test("lynlua new: the docs show the same .vscode files", function()
  local docs = fs.read_file(fs.join(T.root, "docs/hot-reloading.md"))
  for name, text in pairs(require("lyn.ui.scaffold").VSCODE) do
    T.ok(docs:find("```json\n" .. text .. "```", 1, true), name)
  end
end)

T.test("lynlua serve: a taken port, and --reuse for the dev server of the same project", function()
  local project, other = new_app(), new_app()
  serving(project, function(port, text)
    T.ok(ends(project, text), text)
    T.ok(not ends(project, "Lyn Lua serving on http://127.0.0.1:1"))
    local function serve(where, flags)
      return run(string.format("cd '%s' && '%s' serve --port=%s %s", where, CLI, port, flags))
    end
    local out, code = serve(project, "--reuse")
    T.eq(code, 0, out)
    T.ok(out:find("already running on http://127.0.0.1:" .. port, 1, true) and ends(project, out), out)
    for _, c in ipairs({ { project, "" }, { other, "--reuse" } }) do
      out, code = serve(c[1], c[2])
      T.eq(code, 1, out)
      T.ok(out:find("127.0.0.1:" .. port .. " is in use by another server", 1, true), out)
      T.ok(not ends(project, out), out)
    end
  end)
end)

T.test("lynlua serve --reuse: a free port is taken, and another kind of server is not this project's", function()
  local DevServer = require("lyn.http.dev_server")
  T.eq(DevServer.port_taken("127.0.0.1", 0), false)
  local idle = DevServer.new(app(false), { port = 0, quiet = true }) -- (takes connections and never answers)
  local port = idle:bind()
  local taken, at = DevServer.port_taken("127.0.0.1", port), DevServer.project_at("127.0.0.1", port, 100)
  idle:stop()
  T.eq(taken, true)
  T.eq(at, nil)
  T.eq(DevServer.port_taken("127.0.0.1", port), false)
  T.eq(DevServer.project_at("127.0.0.1", port), nil)
end)

T.test("the project's id is only on the hot reload address, and doesn't say its path", function()
  local tester = AppTester.new(app(true))
  local id = tester:get("/_lyn/hmr", { Host = "localhost:8000" }).headers["X-Lyn-Project"]
  T.eq(id, Hmr.project_id(dir))
  T.ok(id:match("^%x+$") and #id == 16, id)
  T.eq(tester:get("/").headers["X-Lyn-Project"], nil)
  T.eq(AppTester.new(app(false)):get("/_lyn/hmr").status, 404)
end)
