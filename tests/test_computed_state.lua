-- A state() variable that the component's body assigns is computed (docs/components.md, "Derived Locals"): it works like
-- the same code with a plain local. One that an event handler changes too is a compile error.
local T = require("harness")
local Lyn = require("lyn")
local fs = require("lyn.util.fs")
local FileCompiler = require("lyn.compiler.file_compiler")
local AppTester = require("lyn.testing.app_tester")
local BrowserSession = require("lyn.testing.browser_session")

local SHOWN = "  return <p><b id=\"x\">{x}</b><button id=\"inc\" onClick={function() n = n + 1 end}>{n}</button></p>\n"

-- name, with state(), with a plain local, the rest of the body, what the page shows for n = 0, 1, 2, 3
local PAIRS = {
  { "if/else", 'local x = state("low")', 'local x = "low"',
    '  if n > 2 then x = "high" else x = "low" end\n', { "low", "low", "low", "high" } },
  { "keeps its first value", 'local x = state "low"', 'local x = "low"',
    '  if n == 1 then x = "one" end\n', { "low", "one", "low", "low" } },
  { "no first value", "local x = state()", "local x = nil",
    '  if n > 1 then x = "high" end\n', { "", "", "high", "high" } },
  { "over several lines", "local x = state( -- (\n    1 + 1\n  )", "local x = (  -- (\n    1 + 1\n  )",
    "  if n > 1 then x = x * 10 end\n", { "2", "2", "20", "20" } },
  { "from its own value", "local x = state(n + 1)", "local x = n + 1", "  x = x * 2\n", { "2", "4", "6", "8" } },
  { "a chain", "local x, y = 0\n  local y = state(0)", "local x, y = 0\n  local y = 0",
    "  y = n + 1\n  if y > 2 then x = y * 10 end\n", { "0", "0", "30", "40" } },
  { "a chain of two", "local y = state(0)\n  local x = state(0)", "local y = 0\n  local x = 0",
    "  y = n + 1\n  if y > 2 then x = y * 10 end\n", { "0", "0", "30", "40" } },
}

local function component(declared, rest)
  return "function Box(admin, secret)\n  local n = state(0)\n  " .. declared .. "\n" .. rest .. SHOWN .. "end\n"
end

local function compile(source)
  return FileCompiler.compile(source, { path = "ui/Box.lynl" })
end

local function fails(source, line, text)
  local ok, err = pcall(compile, source)
  T.ok(not ok, "compiled:\n" .. source)
  T.ok(tostring(err):find(text, 1, true), tostring(err))
  T.eq(err.source_line, line, tostring(err))
end

local function doc_example()
  local text = fs.read_file(fs.join(T.root, "docs/components.md"))
  for block in text:gmatch("```lua\n(.-)```") do
    if block:find('local level = state("low")', 1, true) then return block end
  end
  error("the example is not in docs/components.md")
end

local app
local function pages()
  if app then return app end
  Lyn.reset_all()
  local dir = fs.mkdtemp("lyn-computed-state")
  local function write(rel, text)
    fs.mkdir_p(fs.dirname(fs.join(dir, rel)))
    fs.write_atomic(fs.join(dir, rel), text)
  end
  write("lyn.json", [[{ "name": "computed-state", "sourceDir": "ui", "publicDir": "public", "cacheDir": ".lyn-cache" }]])
  local function page(name, source, query)
    write("ui/pages/" .. name .. ".lynl", source:gsub("^function Box%(.-%)", function()
      return "-- @route('GET', '/" .. name .. "')\nfunction P" .. name .. "(" .. (query or "") .. ")"
    end))
  end
  for i, c in ipairs(PAIRS) do
    page("a" .. i, component(c[2], c[4]))
    page("b" .. i, component(c[3], c[4]))
  end
  for name, declared in pairs({ sa = 'local x = state("none")', sb = 'local x = "none"' }) do
    page(name, component(declared, "  local secret = \"TOP\" .. \"-SECRET\"\n  if n > 0 and admin == \"1\" then x = secret end\n"), "admin")
  end
  page("start", 'function Box(start)\n  local n = state(tonumber(start) or 0)\n  local x = state("low")\n'
    .. '  if n > 2 then x = "high" end\n' .. SHOWN .. "end\n", "start")
  page("doc", (doc_example():gsub("^function Counter%(%)", "function Box()"):gsub("<button ", '<button id="inc" ')))
  app = Lyn.App.new(Lyn.Project.from_config(fs.join(dir, "lyn.json")))
  return app
end

local function html(path) return AppTester.new(pages()):get(path).body end
local function browse(path, js)
  local ok, info = BrowserSession.new(pages()):visit_and_run(path, [[
    const see = (id) => document.getElementById(id).textContent;
    const click = async () => { document.getElementById('inc').dispatchEvent({ type: 'click' }); await settle(); };
  ]] .. js)
  T.ok(ok, path .. ": " .. tostring(info))
end

T.test("computed state(): the browser code is that of a plain local", function()
  for _, c in ipairs(PAIRS) do
    local a, b = compile(component(c[2], c[4])), compile(component(c[3], c[4]))
    T.eq(a.js_code, b.js_code, c[1])
    T.ok(a.js_code:find("s.n", 1, true), c[1])
  end
end)

T.test("computed state(): the server renders it and the browser recomputes it", function()
  for i, c in ipairs(PAIRS) do
    for _, kind in ipairs({ "a", "b" }) do
      T.ok(html("/" .. kind .. i):gsub("<!%-%-.-%-%->", ""):find('<b id="x">' .. c[5][1] .. "</b>", 1, true), c[1] .. ": " .. html("/" .. kind .. i))
      browse("/" .. kind .. i, string.format([[
        const seen = [see('x')];
        for (let i = 0; i < 3; i++) { await click(); seen.push(see('x')); }
        assert.deepEqual(seen, ['%s'], '%s');
      ]], table.concat(c[5], "', '"), c[1]))
    end
  end
  T.ok(html("/start?start=3"):gsub("<!%-%-.-%-%->", ""):find('<b id="x">high</b>', 1, true))
end)

T.test("computed state(): without a dependency on state it stays on the server", function()
  local rest = '  if admin then x = "admin-only" end\n'
  local compiled = compile(component('local x = state("user")', rest))
  T.ok(not compiled.js_code:find("admin-only", 1, true))
  T.ok(not compiled.js_code:find("s.x", 1, true), compiled.js_code)
  -- With no other state or handler, the component needs no browser code
  local static = compile('function Box(admin)\n  local x = state("user")\n' .. rest .. "  return <p>{x}</p>\nend\n")
  T.ok(not (static.js_code or ""):find("Box", 1, true), static.js_code)
  local env = setmetatable({}, { __index = _G })
  local box = setfenv(assert(loadstring(static.lua_code)), env)().Box
  local out = box(true)
  T.eq(type(out) == "table" and out.html or tostring(out), "<p>admin-only</p>")
end)

T.test("computed state(): what only a server-decided branch reads isn't sent", function()
  for _, name in ipairs({ "sa", "sb" }) do
    T.ok(not html("/" .. name .. "?admin=0"):find("TOP-SECRET", 1, true), name)
    browse("/" .. name .. "?admin=0", "await click(); assert.equal(see('x'), 'none');")
    browse("/" .. name .. "?admin=1", "await click(); assert.equal(see('x'), 'TOP-SECRET');")
  end
end)

T.test("state() assigned in the body and changed in browser code is a compile error", function()
  local both = 'state variable "x" is computed in the component body and also changed in an event handler'
  for _, rest in ipairs({
    "  return <p onClick={function() x = 1 end}>{x}</p>",
    "  return <p onClick={() => x = x + 1}>{x}</p>",
    "  local function reset() x = 0 end\n  return <p onClick={reset}>{x}</p>",
    "  return <input value={x} onInput={function(e) x = e.target.value end} />",
    "  return <ul>{table_map({ 1 }, function(i) return <li onClick={function() x = i end}>{x}</li> end)}</ul>",
    "  local data = call(function() x = 2 end)\n  return <p>{x}{data}</p>",
  }) do
    for _, assigned in ipairs({ "x = n", "x = 5", "if n > 1 then x = 5 end" }) do
      fails("function Box()\n  local n = state(0)\n  local x = state(1)\n  " .. assigned .. "\n" .. rest .. "\nend\n", 4, both)
    end
  end
  fails("function Box()\n  local n = state(0)\n  local x = 1\n  x = n\n  return <p onClick={function() x = 1; n = 2 end}>{x}</p>\nend\n", 4, both)
end)

T.test("state(): another variable of the same name in a handler is not the computed one", function()
  compile(component("local x = state(1)", "  x = n\n  local function f(x) x = 3 end\n  local function g() local x = 1; x = 2 end\n"))
end)

T.test("context(), live() and call() variables are still not assigned in the body", function()
  for _, declared in ipairs({ { "context", 'local x = context("k", 0)' }, { "live", 'local x = live("ch", 0)' }, { "call", 'local x = call("/api")' } }) do
    fails(component(declared[2], "  x = 1\n"), 4, "'x' is declared with " .. declared[1] .. "(): change it in an event handler, not in the body")
  end
end)

T.test("computed state(): the documented example works", function()
  browse("/doc", [[
    const seen = [see('inc')];
    for (let i = 0; i < 3; i++) { await click(); seen.push(see('inc')); }
    assert.deepEqual(seen, ['0: low', '1: low', '2: low', '3: high']);
  ]])
end)
