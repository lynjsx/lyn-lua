-- Exhaustive compiler tests: CompileError, JsxParser, SourceMap, LuaToJs, Analyzer, FileCompiler.
local T = require("harness")
local CompileError = require("lyn.compiler.compile_error")
local JsxParser = require("lyn.compiler.jsx_parser")
local SourceMap = require("lyn.compiler.source_map")
local LuaToJs = require("lyn.compiler.lua_to_js")
local Analyzer = require("lyn.compiler.analyzer")
local FileCompiler = require("lyn.compiler.file_compiler")

T.test("CompileError formatting and line/col mapping", function()
  local src = "line1\nline2\nline3"
  local l, c = CompileError.line_col(src, 8)
  T.eq(l, 2); T.eq(c, 2)
  local err = T.err(function() CompileError.raise("bad tag", src, 8, "demo.lynl") end, "demo.lynl:2:2")
  T.ok(CompileError.is_error(err))
  T.ok(not CompileError.is_error("plain"))
end)

T.test("JsxParser elements, fragments, void tags, raw text, expressions, XSS rejections", function()
  local src = [[
function Demo()
  return (
    <div class="box" disabled data-id={x + 1} onClick={function() x = x + 1 end}>
      <br />
      <style>.a { color: red; }</style>
      <script>const z = 1 < 2;</script>
      <>
        <span>Hello {name}</span>
        <CustomCard title="Hi" />
      </>
    </div>
  )
end
]]
  local tmpl, nodes = JsxParser.extract(src, "demo.lynl")
  T.ok(#nodes == 1)
  T.contains(tmpl, "__LYN_JSX_1__")
  T.eq(nodes[1].tag, "div")
  T.ok(nodes[1].children ~= nil)

  -- Reject dangerous inline string event handlers (XSS prevention)
  T.err(function()
    JsxParser.extract('function X() return <button onClick="alert(1)">x</button> end', "x.lynl")
  end, "event")
  -- Reject lowercase event attribute
  T.err(function()
    JsxParser.extract('function X() return <button onclick={fn}>x</button> end', "x.lynl")
  end, "camelCase")
  -- Reject mismatched closing tag
  T.err(function()
    JsxParser.extract('function X() return <div><span></div> end', "x.lynl")
  end)
  -- Reject unclosed tag
  T.err(function()
    JsxParser.extract('function X() return <div>hello end', "x.lynl")
  end)
  -- Reject nested Lua comments/strings containing `<` without confusing JSX scanner
  local t2, n2 = JsxParser.extract('function X() local a = "<div>"; local b = 1 < 2; return <p>{b}</p> end', "x.lynl")
  T.eq(#n2, 1)
  T.eq(n2[1].tag, "p")
end)

T.test("SourceMap VLQ encoding, inline debug map, and JS minifier", function()
  T.eq(SourceMap.vlq_encode(0), "A")
  T.eq(SourceMap.vlq_encode(1), "C")
  T.eq(SourceMap.vlq_encode(-1), "D")
  T.eq(SourceMap.vlq_encode(16), "gB")
  local sm = SourceMap.build_v3("a.lynl", "function A() end", {
    { gen_line = 1, gen_col = 0, src_line = 1, src_col = 0 },
    { gen_line = 1, gen_col = 10, src_line = 2, src_col = 4 },
    { gen_line = 2, gen_col = 2, src_line = 3, src_col = 2 },
  })
  local sm_tbl = require("lyn.util.json").decode_strict(sm)
  T.eq(sm_tbl.version, 3)
  T.ok(#sm_tbl.mappings > 0)
  local dbg = SourceMap.inline_debug_js("window.__lyn.register('A',{});", "a.lynl", "A", "src", {})
  T.contains(dbg, "sourceMappingURL=data:application/json;charset=utf-8;base64,")
  local min = SourceMap.minify_js("/* cmt */\nconst x = 1 + 2; // tail\nreturn 'a // b';")
  T.contains(min, "'a // b'")
  T.ok(not min:find("cmt", 1, true))
end)

T.test("LuaToJs transpiler covers expressions, operators, loops, tables, closures, server RPC", function()
  local props_read = {}
  local env = {
    states = { count = true, items = true, flag = true },
    props = { title = true, step = true },
    derived = { doubled = "(s.count * 2)" },
    local_handlers = { inc = { js_expr = "()=>{s.count=s.count+1}" } },
    on_prop_read = function(k) props_read[k] = true end,
    resolve_server_fn = function(name) return name == "save_item" and "ui.save_item" or nil end,
    emit_jsx = function(node) return "__pe.h('span',null)" end,
  }

  local e1 = LuaToJs.transpile_expr('count + step * 2 - 1 % 3 .. "!"', env)
  T.contains(e1, "s.count")
  T.contains(e1, "p.step")
  T.ok(props_read.step)

  local e2 = LuaToJs.transpile_expr("flag and title or 'none'", env)
  T.contains(e2, "?")
  T.contains(e2, "p.title")

  local e3 = LuaToJs.transpile_expr("#items == 0 or count ~= 5 and not flag", env)
  T.contains(e3, "__pe.php.lua_len(s.items)") -- # is the border; len()/count() count every key
  T.contains(e3, "!==")

  local e4 = LuaToJs.transpile_expr("{ a = 1, b = count, [title] = true }", env)
  -- a computed key could be integer-like, which a JS object literal would move first: built in source order
  T.contains(e4, '__pe.php.lua_table([["a",1],["b",s.count],[p.title,true]])')
  T.eq(LuaToJs.transpile_expr("{ a = 1, b = nil }", env), '{"a":1}')
  T.contains(LuaToJs.transpile_expr("{ 'x', y = 2 }", env), '__pe.php.lua_table([[null,"x"],["y",2]])')
  T.contains(LuaToJs.transpile_expr("{ [10] = 'a', [2] = 'b' }", env), "__pe.php.lua_table(")

  local e5 = LuaToJs.transpile_expr("table_map(items, function(it, i) return it.name end)", env)
  T.contains(e5, "__pe.php.table_map")

  local h1 = LuaToJs.transpile_handler("function(e) local x = 1; if x > 0 then count = count + 1 elseif x == 0 then count = 0 else count = -1 end; for i = 1, 3 do count = count + i end; while false do break end; local r = save_item(count) end", env)
  T.contains(h1, "async")
  T.contains(h1, "callServer")
  T.contains(h1, "ui.save_item")

  local h2 = LuaToJs.transpile_handler("inc", env)
  T.contains(h2, "s.count")

  -- Math / string / table stdlib mappings
  local e6 = LuaToJs.transpile_expr("math.floor(math.max(1, 2)) + string.len('abc')", env)
  T.contains(e6, "__pe.php.math_floor")
  T.contains(e6, "__pe.php.math_max")
end)

T.test("FileCompiler static zero-JS, interactive minimal props, context, live, call, Page, RBAC, @admin, @service", function()
  local src = [[
-- @service('billing')
-- @rate_limit(10, 60)
-- @auth('billing.write')
-- @permission('billing.charge')
-- @param amount float = 9.99
function charge_card(amount)
  return { charged = amount }
end

-- @route('GET', '/api/ping')
function api_ping()
  return { pong = true }
end

-- @admin(group="Billing", type="stats", title="Revenue")
function admin_revenue()
  return { mrr = 12000 }
end

function StaticHero(heading)
  return <section><h1>{heading}</h1></section>
end

-- @route('/pay')
function PayPage(currency, unused_secret)
  Page.title("Pay (" .. currency .. ")")
  local amount = 10
  local theme = context("theme", "dark")
  local feed = live("payments:1", {})
  local data, loading, err, run = call(function() return charge_card(amount) end)
  local doubled = amount * 2
  local function bump()
    amount = amount + 5
  end
  return (
    <div class={"pay-" .. theme}>
      <StaticHero heading="Checkout" />
      <p>{currency} {amount} (2x: {doubled})</p>
      <button type="button" permission="billing.charge" onClick={bump}>+5</button>
      <button type="button" onClick={run}>Charge</button>
      <button type="button" onClick={function() navigate("/done") end}>Done</button>
    </div>
  )
end
]]
  local comp = FileCompiler.compile(src, "pay.lynl", "app.pay")
  T.ok(loadstring(comp.lua_code) ~= nil, "Compiled Lua must parse cleanly")
  T.eq(#comp.components, 2)
  T.eq(comp.components[1].name, "StaticHero")
  T.eq(comp.components[1].interactive, false)
  T.eq(comp.components[1].js, "") -- 0 bytes JS for static component!
  T.eq(comp.components[2].name, "PayPage")
  T.eq(comp.components[2].interactive, true)
  T.ok(#comp.components[2].js > 50)
  -- Unused prop must NOT be projected into set_props
  T.contains(comp.lua_code, '"currency"')
  T.ok(not comp.lua_code:find('set_props.-unused_secret'))
  -- Permissions & services discovered
  T.ok(#comp.permissions >= 1)
  T.eq(comp.functions[1].meta.service, "billing")
  T.eq(comp.functions[3].meta.admin.group, "Billing")
  T.eq(#comp.routes, 2)
end)

T.test("LuaToJs alpha-renames s/p/e locals and FileCompiler inlines stateless child components", function()
  local src = [[
function Badge(label)
  return <span class="badge">{label}</span>
end

function Card(item, onPick)
  local tags = item.tags or {}
  local count = 0
  for _, tag in ipairs(tags) do count = count + 1 end
  return (
    <article class="card">
      <strong>{item.name}</strong>
      <Badge label={item.dept} />
      <span>{count}</span>
      {onPick and <button type="button" onClick={function() onPick(item.id) end}>Pick</button> or ""}
    </article>
  )
end

-- @route('/')
function GridPage(items)
  local dept = ""
  local picked = 0
  local visible = table_filter(items, function(s)
    return dept == "" or s.dept == dept
  end)
  local function choose(id) picked = id end
  return (
    <div>
      <button type="button" onClick={function() dept = "ICU" end}>ICU</button>
      {table_map(visible, function(s)
        return <Card key={s.id} item={s} onPick={choose} />
      end)}
    </div>
  )
end
]]
  local comp = FileCompiler.compile(src, { path = "grid.lynl", module_prefix = "ui.grid" })
  T.ok(loadstring(comp.lua_code) ~= nil, "Compiled Lua must parse cleanly")
  local grid_js = comp.components[3].js
  T.contains(grid_js, "_l_s")
  T.contains(grid_js, "s.dept")
  T.ok(not grid_js:find('__pe%.h%("Card"'), "Child component <Card> must not emit raw HTML tag")
  T.ok(not grid_js:find('__pe%.h%("Badge"'), "Nested component <Badge> must not emit raw HTML tag")
  T.ok(not grid_js:find("__pe%.php%.values"), "ipairs loop must not reference non-existent __pe.php.values")
  T.contains(grid_js, "__cp1")
  T.contains(grid_js, "__cp2")
end)

T.test("call() binds error_data (7th) and code (8th) to call.js's errorData and code; a 9th is refused", function()
  local src = [[
function Save()
  local data, status, err, loading, save, _, error_data, code = call("/api/save", { method = "POST" })
  return (
    <form>
      <p>{status} {code} {error_data and error_data.errors.name[1]}</p>
      <button type="button" onClick={function() save({ name = "" }) end}>Save</button>
    </form>
  )
end
]]
  local comp = FileCompiler.compile(src, { path = "save.lynl", module_prefix = "ui.save" })
  T.ok(loadstring(comp.lua_code) ~= nil, "Compiled Lua must parse cleanly")
  local js = comp.components[1].js
  T.contains(js, 'errorData:"error_data"')
  T.contains(js, 'code:"code"')
  T.ok(not js:find("progress:", 1, true), "an unbound slot (_) is left out")
  T.contains(comp.lua_code, '"error_data", "code"}')
  local nine = src:gsub("error_data, code =", "error_data, code, extra =")
  local ok, err = pcall(FileCompiler.compile, nine, { path = "save.lynl", module_prefix = "ui.save" })
  T.ok(not ok)
  T.contains(tostring(err.message or err), "between 1 and 8 variables")
end)

T.test("A local given a table on a line of its own in a multi-line handler becomes reactive state", function()
  local src = [[
function Rows()
  local rows = { 1, 2 }
  local box = nil
  return (
    <main>
      <ul>{table_map(rows, function(r) return <li>{r}</li> end)}</ul>
      <button type="button" onClick={function()
        rows = { 5 }
        box = (rows)
      end}>+</button>
      <p>{box and box[1]}</p>
    </main>
  )
end
]]
  local comp = FileCompiler.compile(src, { path = "rows.lynl", module_prefix = "ui.rows" })
  local js = comp.components[1].js
  T.contains(js, "s.rows=[5]")
  T.contains(js, "s.box=")
  T.ok(not js:find("p.rows=", 1, true), "rows must not be a prop")
end)
