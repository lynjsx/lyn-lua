-- .lynl files: markup in plain functions, what the compiler refuses and at which line, attributes as they are written, and
-- who may read which context.
local T = require("harness")
local S = require("support")
local Lyn = require("lyn")
local Html = require("lyn.runtime.html")
local LuaToJs = require("lyn.compiler.lua_to_js")
local Context = Lyn.Context

local function main_of(files)
  local out
  S.with_app(files, function(t)
    local page = t:request("GET", "/")
    out = page.body:match("<main[^>]*>(.*)</main>") or page.status .. " " .. page.body:sub(1, 600)
  end)
  return out
end

T.test("markup in a plain function: escaped once, with its components, lists and permissions", function()
  local out = main_of({
    ["ui/components/Box.lynl"] = "function Box(props)\n  return <section title={props.title} hidden={props.open}>{props.children}</section>\nend\n",
    ["ui/pages/index.lynl"] = [[
function row_of(name)
  return <Box title={name} open><i>a & b</i> text & more {name}<>{name} & <b class="x" onClick={name} permission="p.q">secret</b></></Box>
end

function list_of(name, items)
  return <ul class={name} hidden>{table_map(items, function(i) return <li key={i}>{i}</li> end)}{name}{nil}!</ul>
end

function closed()
  return <Box title="t" permission={"p." .. "q"}>never</Box>
end

function HomePage()
  return <main>{row_of("<x>")}{list_of("<c>", { 1, "<y>" })}{closed()}</main>
end
]],
  })
  T.eq(out, '<section hidden title="&lt;x&gt;"><i>a &amp; b</i> text &amp; more &lt;x&gt;&lt;x&gt; &amp; </section>'
    .. '<ul class="&lt;c&gt;" hidden><li>1</li><li>&lt;y&gt;</li>&lt;c&gt;!</ul>')
end)

T.test("a function's head over several lines, with comments, and page text that starts like Lua", function()
  local out = main_of({ ["ui/pages/index.lynl"] = [==[
-- it's a comment above an import
local json = require("lyn.util.json") -- it's one behind it
--[[ and "one"
between them ]]
local log = require "lyn.util.json"

function Child(
  n, -- it's five, (really)
  t --[[ (a "word" ]]
)
  n = n or 5
  return <b>{n}|{t or "none"}</b>
end

function double(
  n
)
  return n * 2
end

-- @auth
function secret(
  n) return n end

function Index()
  local answer = state(0)
  local own = state("")
  return (
    <main>
      {/* it's a "comment */}
      <Child /><Child n={double(4)} t="x" />
      <p>
require "zero"
local text = here
      </p>
      <input pattern="\d+" />
      {double(1) == 2 and <i>it's {/* don't } */}"</i>}
      <button onClick={function() answer = double(2); own = secret(1) end}>{answer}{own}</button>
    </main>
  )
end
]==] })
  for _, part in ipairs({ "<b>5|none</b><b>8|x</b>", "<i>it&#039;s &quot;</i>", "require &quot;zero&quot; local text = here</p>", [[pattern="\d+"]] }) do
    T.ok(out:find(part, 1, true), part .. " in " .. out)
  end
end)

T.test("a comment after the code in {...}, on the server and in the browser", function()
  local out = main_of({ ["ui/pages/index.lynl"] = [==[
function label(n)
  return <i class={n -- the class
  }>{n -- the text
  }</i>
end

function HomePage()
  local n = state(1)
  local name = "-- not a comment"
  return <main><b class={name -- the class
  } onClick={function() n = n + 1 end -- counts
  }>{n -- the count
  }</b>{name -- the name
  }{label("x")}{-- first
    n}</main>
end
]==] })
  T.eq((out:gsub("<[^>]*>", "|"):gsub("|+", "|")), "|1|-- not a comment|x|1|")
  T.contains(out, 'class="-- not a comment"')
end)

T.test("comments in markup, a script's text, and quotes in what they say", function()
  local out = main_of({ ["ui/pages/index.lynl"] = [==[
function HomePage()
  return <main>
    {/* not "shown" } */}
    {-- nor this }
    }
    {--[[ or this } ]]}
    {--[=[ or ]] this } ]=]}
    <style>{"a{}"} b < c </style>
    {[[a long } string]]}
    {"a } in a string" -- and a comment
    }
    <img src="/a.png" alt="x" />
  </main>
end
]==] })
  T.eq((out:gsub("%s+", " ")), '<style>a{} b &lt; c </style>a long } stringa } in a string<img alt="x" src="/a.png">')
end)

-- The compile error of ui/pages/index.lynl with this in HomePage: "line: message"
local function refusal(markup)
  local problem
  S.with_project({ ["ui/pages/index.lynl"] = "function HomePage()\n  return " .. markup .. "\nend\n" }, function(_, project)
    problem = project:check()[1]
  end)
  return problem and problem.source_line .. ": " .. problem.message or "compiles"
end

T.test("markup that isn't right is refused, at its line", function()
  for _, case in ipairs({
    { "<p>\n    {/* never closed }</p>", "3: Unterminated JSX comment" },
    { "<p>{n</p>", "2: Unterminated '{' expression in JSX" },
    { "<p>\n    < b>x</b></p>", "3: Expected JSX tag name" },
    { "<p\n    class='a'", "2: Unterminated opening tag <p>" },
    { "<p {...props}>x</p>", "2: JSX spread attributes ({...props}) are not supported" },
    { "<p {n}>x</p>", "2: Unexpected '{' in JSX opening tag <p>" },
    { "<p =a>x</p>", "2: Invalid attribute name in <p>" },
    { '<p id="a"\n    id="b">x</p>', "3: Duplicate attribute 'id' on <p>" },
    { '<p id="a>x</p>', "Unterminated string attribute 'id'" },
    { "<p id={}>x</p>", "2: Empty expression in attribute 'id'" },
    { "<p id=5>x</p>", "2: Expected quoted string or '{...}' for attribute 'id'" },
    { "<iframe srcdoc={n}></iframe>", "2: Dynamic 'srcdoc' attribute is disallowed" },
    { "<>x</p>", "2: Expected closing fragment '</>'" },
    { "<p>x</b>", "2: Mismatched closing tag '</b>', expected '</p>'" },
    { "<p>x", "2: Unclosed JSX element <p>" },
    { "<p html={n}>x</p>", "2: <p html={...}> cannot have children" },
  }) do
    T.contains(refusal(case[1]), case[2], case[1])
  end
  T.eq(refusal("<p>fine</p>"), "compiles")
  T.contains(tostring(T.err(function() require("lyn.compiler.jsx_parser").extract("return <p class='a' ", "x.lynl") end)), "Unterminated opening tag <p>")
end)

T.test("Lua the browser can't run is refused in an event handler, with the reason", function()
  local env = { path = "ui/pages/index.lynl", states = { n = true } }
  for _, case in ipairs({
    { "x = io.open('a')", "io" },
    { "db('t')", "'db' runs on the server only" },
    { "local s = string.gmatch('a', 'b')", "string.gmatch compiles to the browser only as `for ... in" },
    { "local s = ('a'):gmatch('b')", "s:gmatch compiles to the browser only as `for ... in" },
    { "local s = string.dump(f)", "'string.dump' isn't available in browser code" },
    { "local x <const> = 1", "Local attributes (<const>, <close>) aren't Lua 5.1" },
    { "return 1, 2", "A browser function returns one value" },
    { "::here:: local x = 1", "A label compiles to the browser only as the last statement of a loop's body" },
    { "for k in each(t) do end", "`for ... in` compiles to the browser for pairs(t), ipairs(t) and string.gmatch" },
    { "repeat local done = true if n then goto continue end ::continue:: until done", "`until` reads 'done', a local of the loop body" },
    { "local t = { 1, 2", "Expected }" },
    { "local x = 1 +", "Unexpected token" },
    { "local x = f(1", "Expected )" },
    { "async()", "Do not use" },
    { "await(x)", "Do not use" },
    { "local f = x => { return x", "Unexpected token 'end'" },
    { "= 5", "Unexpected" },
  }) do
    local ok, err = pcall(LuaToJs.transpile_handler, "function() " .. case[1] .. " end", env, 12)
    if case[1] == "async()" or case[1] == "await(x)" then ok, err = pcall(LuaToJs.transpile_handler, "function() " .. case[1]:match("%a+") .. " x end", env, 12) end
    T.eq(ok, false, case[1])
    T.contains(err.message, case[2], case[1])
    T.eq(err.source_line, 12, case[1])
  end
end)

T.test("a page's title, address and head from an event handler", function()
  local env = { path = "x.lynl", in_handler = true, states = { n = true }, calls = { save = 0 } }
  for lua, js in pairs({
    ["function() Page.title('T' .. n) end"] = "document.title=",
    ["function() Page.head('<meta>') end"] = "window.__lyn.head(",
    ["function() local at = Page.path() end"] = "location.pathname",
    ["function() Page.redirect('/there') end"] = 'window.__lyn.navigate("/there",{replace:true})',
    ["function() navigate('/a', { replace = true }) end"] = 'window.__lyn.navigate("/a",{"replace":true})',
    ["function() save(n) end"] = "s.__call(0,s.n)",
    ["save"] = "s.__call(0);",
    ["function() each(save) end"] = "((...__a)=>s.__call(0,...__a))",
  }) do
    T.contains((LuaToJs.transpile_handler(lua, env)), js, lua)
  end
end)

T.test("attributes: lists of classes, true and false, addresses, choices", function()
  for _, case in ipairs({
    { { "class", { "a", "", "b", on = true, off = false, also = 1 } }, ' class="a b also on"' },
    { { "class", {} }, "" },
    { { "class", false }, "" },
    { { "className", "x" }, ' class="x"' },
    { { "htmlFor", "x" }, ' for="x"' },
    { { "aria-expanded", false }, ' aria-expanded="false"' },
    { { "draggable", true }, ' draggable="true"' },
    { { "data-on", true }, " data-on" },
    { { "data-on", false }, "" },
    { { "checked", false }, "" },
    { { "checked", 1 }, " checked" },
    { { "rel", { "me", "nofollow" } }, ' rel="me nofollow"' },
    { { "style", { color = "red", ["--x"] = "a;b" } }, ' style="--x:a\\;b;color:red"' },
    { { "style", {} }, "" },
    { { "style", false }, "" },
    { { "style", 'a:"b"' }, ' style="a:&quot;b&quot;"' },
    { { "onclick", "alert(1)" }, "" },
    { { "a b", "x" }, "" },
    { { "href", "javascript:alert(1)" }, ' href="about:blank"' },
    { { "href", " JaVa\tScript:alert(1)" }, ' href="about:blank"' },
    { { "href", "mailto:a@example.com" }, ' href="mailto:a@example.com"' },
    { { "src", "data:image/png;base64,AA" }, ' src="data:image/png;base64,AA"' },
    { { "href", "data:image/png;base64,AA" }, ' href="about:blank"' },
    { { "srcset", "/a.png 1x, /b.png 2x" }, ' srcset="/a.png 1x, /b.png 2x"' },
    { { "srcset", "/a.png 1x, javascript:x 2x" }, ' srcset="about:blank"' },
  }) do
    T.eq(Html.attribute(case[1][1], case[1][2]), case[2], tostring(case[1][1]))
  end
  local function element(...) return tostring(Html.element(...)) end
  T.eq(element("select", { value = { 1, "b" }, multiple = true }, { Html.raw('<option value="1">x</option><option>b</option><option selected>c</option>') }),
    '<select multiple><option value="1" selected>x</option><option selected>b</option><option>c</option></select>')
  T.eq(element("textarea", { value = "<a>" }), "<textarea>&lt;a&gt;</textarea>")
  T.eq(element("textarea", { value = false }), "<textarea></textarea>")
  T.eq(element("div", { html = "<b>x</b>" }), "<div data-pe-html><b>x</b></div>")
  T.eq(element("style", {}, { Html.raw("a</style><script>") }), "<style>a<\\/style><script></style>")
  T.eq(tostring(Html.fragment("<a>")), "&lt;a&gt;")
  T.eq(Html.handler_attr("not a handler", "click"), nil)
  T.contains(T.err(function() Html.element("a b", {}) end), "Invalid element name")
end)

T.test("context: who may read it, and what never reaches the browser", function()
  Context.reset_all()
  local asked = 0
  Context.define("user", function() asked = asked + 1 return { name = "Ada" } end, { allow = { "ui.components.*", "ui.pages.index.HomePage" } })
  T.eq(Context.get("user", nil, "ui.components.Menu").name, "Ada")
  T.eq(Context.get("user", nil, "UI.Pages.Index.HomePage").name, "Ada")
  T.eq(asked, 1, "made once in a request")
  T.contains(tostring(T.err(function() Context.get("user", nil, "ui.pages.other.OtherPage") end)), "is not allowed to read context 'user'")
  Context.define("till", function() return 5 end, { guard = function(component) return component == "ui.Till" end })
  T.eq(Context.get("till", nil, "ui.Till"), 5)
  T.contains(tostring(T.err(function() Context.get("till", nil, "ui.Other") end)), "Access denied to context 'till'")
  Context.set("key", "s3cret", { server_only = true })
  Context.set("theme", "dark")
  T.eq(Context.get("key"), "s3cret")
  T.contains(tostring(T.err(function() Context.get("key", nil, "ui.X", true) end)), "server-only")
  T.eq(Context.all_values().key, nil)
  T.eq(Context.all_values().theme, "dark")
  T.eq(Context.policy("key").server_only, true)
  T.same({ Context.has("theme"), Context.has("nothing"), Context.get("nothing", "default") }, { true, false, "default" })
  -- Strict: a key nobody declared is a mistake
  T.eq(Context.is_strict(), false)
  Context.strict()
  T.eq(Context.is_strict(), true)
  T.contains(tostring(T.err(function() Context.get("usr") end)), "Undeclared context key 'usr'. Did you mean 'user'?")
  Context.strict(false)
  Context.reset()
  T.eq(Context.get("theme"), nil)
  T.eq(Context.get("user", nil, "ui.components.Menu").name, "Ada")
  T.eq(asked, 2, "again in the next request")
  Context.reset_all()
end)

T.test("an expression in markup that can't be read is an error with its place, not one inside the compiler", function()
  local FileCompiler = require("lyn.compiler.file_compiler")
  local function compile(expr)
    return pcall(FileCompiler.compile, "function P(a, x)\n  local on = state(true)\n  return <p onClick={function() on = not on end}>\n    {" .. expr .. "}\n  </p>\nend\n",
      { path = "ui/P.lynl" })
  end
  for _, expr in ipairs({ "on ? a : f(x)", "on ? a : f'x'" }) do -- (reads as the method call a:f(x))
    local ok, err = compile(expr)
    T.eq(ok, false, expr)
    T.contains(tostring(err), "ui/P.lynl:4:6: This can't be read as a Lua expression: write `cond and a or b`")
  end
  for _, expr in ipairs({ "on and a or f(x)", "(on and a) or x:upper()" }) do
    local ok, out = compile(expr)
    T.ok(ok, tostring(out))
    T.contains(out.js_code, "texts:", expr)
  end
end)
