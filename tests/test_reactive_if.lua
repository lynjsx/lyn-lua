-- `if`/`elseif`/`else` in a component's body (docs/components.md, "Conditions: if"): what the browser recomputes,
-- which return it shows, what is a compile error, and that values the server ruled out never reach the page.
local T = require("harness")
local Lyn = require("lyn")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local FileCompiler = require("lyn.compiler.file_compiler")
local CompileError = require("lyn.compiler.compile_error")
local BodyParser = require("lyn.compiler.body_parser")
local AppTester = require("lyn.testing.app_tester")
local BrowserSession = require("lyn.testing.browser_session")

local FILES = {
  ["lyn.json"] = [[{ "name": "reactive-if", "sources": ["ui"], "public": "public", "cache": ".lyn-cache" }]],
  ["ui/components/Parts.lynl"] = [[
function Shell(title, children)
  return <section class="shell"><h2>{title}</h2>{children}</section>
end

function Counter(start)
  local n = state(start or 0)
  return <button class="counter" onClick={function() n = n + 1 end}>c{n}</button>
end
]],
  ["ui/pages/values.lynl"] = [[
-- @route('GET', '/values')
function Values()
  local n = state(0)
  local label
  local size = "small"
  do
    local base = "v"
    if n == 0 then label = base .. "0"
    elseif n == 1 then label = base .. "1"
    else
      if n > 2 then label = nil else label = base .. "2" end
    end
  end
  if n > 1 then size = "big" end
  local box = <i>none</i>
  if n > 0 then box = <b id="reset" onClick={function() n = 0 end}>{n} {size}</b> end
  local total, big = 0, {}
  for _, r in ipairs({ 1, 2, 3 }) do
    total = total + r * n
    if r > n then table.insert(big, r) end
  end
  local function say() return (label or "nil") .. "/" .. size end
  return <main>
    <button id="inc" onClick={function() n = n + 1 end}>inc</button>
    <p id="label">{label or "nil"}</p><p id="size" class={size}>{size}</p><p id="box">{box}</p>
    <p id="total">{total}:{table.concat(big, ",")}</p>
    <button id="say" onClick={function() document.title = say() end}>say</button>
  </main>
end
]],
  ["ui/pages/returns.lynl"] = [[
-- @route('GET', '/returns')
function Returns()
  local step = state(1)
  local name = state("")
  if step == 2 then
    return <section id="two"><p>Hi {name}</p><button id="back" onClick={function() step = 1 end}>back</button><button id="end" onClick={function() step = 3 end}>end</button></section>
  elseif step > 2 then
    if name == "x" then return <p id="x">X</p> end
    return nil
  end
  return <section id="one"><input id="name" value={name} onInput={function(e) name = e.target.value end} /><button id="next" onClick={function() step = 2 end}>next</button></section>
end

-- @route('GET', '/both')
function Both(which)
  local n = state(0)
  if which == "a" then
    return <main><button id="a" onClick={function() n = n + 1 end}>a{n}</button></main>
  else
    return <main><button id="b" onClick={function() n = n + 10 end}>b{n}</button></main>
  end
end

function Note(text)
  local shown = state(true)
  if not shown then return end
  return <div id="note">{text}<button id="hide" onClick={function() shown = false end}>x</button></div>
end

-- @route('GET', '/pairs')
function PairsPage()
  local a, plain, b, c = state(1), "p", state({ n = 2 })
  local twice, word = a * 2, state()
  return <main>
    <button id="pairs" onClick={function() a = a + 1; b.n = b.n + a; word = "w" .. a end}>{a}-{plain}-{b.n}-{c or "nil"}-{twice}-{word or "nil"}</button>
  </main>
end

-- @route('GET', '/note')
function NotePage()
  return <main><Note text="hello" /></main>
end
]],
  ["ui/pages/children.lynl"] = [[
function Dialog(title, children)
  local open = state(false)
  if not open then return <button id="show" onClick={function() open = true end}>show</button> end
  return <div id="dialog"><h1>{title}</h1>{children}<button id="close" onClick={function() open = false end}>close</button></div>
end

-- @route('GET', '/children')
function ChildrenPage()
  local n = state(0)
  return <main><Dialog title="T & U"><button id="own" onClick={function() n = n + 1 end}>n{n}</button><Counter start={5} /></Dialog></main>
end

-- @route('GET', '/parts')
function PartsPage()
  local user = { name = "Ann", password = "HASH-1" }
  local done = state(false)
  if done then
    return <main><Shell title={user.name}><Counter start={3} /></Shell><button id="undo" onClick={function() done = false end}>undo</button></main>
  end
  local greeting = "Hi " .. user.name
  return <main><h1>{greeting}</h1><button id="do" onClick={function() done = true end}>do</button></main>
end

-- @route('GET', '/rows')
function RowsPage()
  local rows = { { id = 1, t = "one" }, { id = 2, t = "two" } }
  local picked = state(0)
  return <main><ul>{table_map(rows, function(r)
    return <li key={r.id} class={picked == r.id and "on" or ""} onClick={function() picked = r.id end}>{r.t}</li>
  end)}</ul><p id="picked">{picked}</p></main>
end
]],
  ["ui/pages/page.lynl"] = [[
-- @route('GET', '/title')
function TitlePage()
  local n = state(0)
  Page.title("none")
  if n == 1 then Page.title("one") elseif n > 1 then Page.title("n" .. n) end
  if n == 2 then Page.head("<meta name='two' content='" .. n .. "'>") end
  return <button id="inc" onClick={function() n = n == 3 and 0 or n + 1 end}>inc</button>
end

-- (word and zero are read as a value and as a condition; "" and 0 are true in Lua)
-- @route('GET', '/both-ways')
function BothWays(q)
  local word = q or ""
  local n = state(0)
  local zero, text = 0, "none"
  if n == 1 then
    text = word .. "!"
    zero = #word
  end
  local a, b = "no", "no"
  if text then a = text end
  if zero then b = "n" .. zero end
  if n == 2 then text = word .. "" end
  local c = text and "yes" or "no"
  Page.title(text and "[" .. text .. "]" or "nothing")
  return <main><p id="out">{a} {b} {c}</p><button id="inc" onClick={function() n = n + 1 end}>inc</button></main>
end

-- @route('GET', '/title-return')
function TitleReturn()
  local n = state(0)
  if n > 1 then
    Page.title("many")
    return <button id="inc" onClick={function() n = 0 end}>again</button>
  end
  Page.title("few " .. n)
  return <button id="inc" onClick={function() n = n + 1 end}>inc</button>
end
]],
  ["ui/pages/secret.lynl"] = [[
function load_secret() return "TOP" .. "-SECRET" end
function load_other() return "TOP" .. "-OTHER" end

-- @route('GET', '/s/early')
function SEarly(admin)
  local is_admin = admin == "1"
  local open = state(false)
  local secret = load_secret()
  if not is_admin then return <p id="out">denied</p> end
  if open then return <p id="out">{secret}</p> end
  return <button id="go" onClick={function() open = true end}>open</button>
end

-- @route('GET', '/s/value')
function SValue(admin)
  local is_admin = admin == "1"
  local open = state(false)
  local secret = load_secret()
  local label = "none"
  if is_admin then label = secret end
  return <main><p id="out">{open and label or "closed"}</p><button id="go" onClick={function() open = true end}>open</button></main>
end

-- @route('GET', '/s/and')
function SAnd(admin)
  local is_admin = admin == "1"
  local open = state(false)
  local secret = load_secret()
  if is_admin and open then return <p id="out">{secret}</p> end
  return <main><p id="out">closed</p><button id="go" onClick={function() open = true end}>open</button></main>
end

-- @route('GET', '/s/and-reversed')
function SAndReversed(admin)
  local is_admin = admin == "1"
  local open = state(false)
  local secret = load_secret()
  if (open and (is_admin)) then return <p id="out">{secret}</p> end
  return <main><p id="out">closed</p><button id="go" onClick={function() open = true end}>open</button></main>
end

-- @route('GET', '/s/or')
function SOr(admin)
  local guest = admin ~= "1"
  local closed = state(true)
  local secret = load_secret()
  if closed or guest then return <main><p id="out">closed</p><button id="go" onClick={function() closed = false end}>open</button></main> end
  return <p id="out">{secret}</p>
end

-- @route('GET', '/s/operand')
function SOperand(admin)
  local is_admin = admin == "1"
  local code = state("")
  local secret = load_secret()
  local label = "wrong"
  if is_admin and code == secret then label = "right" end
  return <main><p id="out">{label}</p><input id="code" value={code} onInput={function(e) code = e.target.value end} /></main>
end

-- @route('GET', '/s/call')
function SCall(admin)
  local is_admin = admin == "1"
  local open = state(false)
  local label = "none"
  if open then
    if is_admin then label = load_other() end
  end
  if open and is_admin then return <p id="out">{load_secret()} {label}</p> end
  return <main><p id="out">{label}</p><button id="go" onClick={function() open = true end}>open</button></main>
end

-- @route('GET', '/s/page')
function SPage(admin)
  local is_admin = admin == "1"
  local n = state(0)
  local secret = load_secret()
  if not is_admin then return <button id="go" onClick={function() n = n + 1 end}>guest {n}</button> end
  Page.title(secret .. " " .. n)
  Page.head("<meta name='s' content='" .. secret .. n .. "'>")
  if n > 1 then return <p id="out">many</p> end
  return <button id="go" onClick={function() n = n + 1 end}>admin {n}</button>
end

-- @route('GET', '/s/page-after')
function SPageAfter()
  local n = state(0)
  if n > 1 then return <button id="go" onClick={function() n = 0 end}>many</button> end
  Page.head("<meta name='few' content='" .. n .. "'>")
  return <button id="go" onClick={function() n = n + 1 end}>few</button>
end

-- @route('GET', '/s/binding')
function SBinding(admin)
  local is_admin = admin == "1"
  local out = state("-")
  local secret, other = load_secret(), load_other()
  local panel = <button id="go" onClick={function() out = secret end}>show</button>
  if not is_admin then return <main><p id="out">{out}</p></main> end
  return <main><p id="out">{out}</p>{panel}{admin == "2" and <i onClick={function() out = other end}>x</i>}</main>
end

-- @route('GET', '/later')
function Later()
  local n = state(0)
  local low, high = "LO" .. "W", "HI" .. "GH"
  local label = low
  if n > 0 then label = high end
  if n > 0 then
    return <main><p id="out">{label}</p><button id="back" onClick={function() n = 0; document.title = label end}>back</button></main>
  end
  return <main><p id="out">{label}</p><button id="go" onClick={function() n = 1 end}>go</button></main>
end

-- @route('GET', '/many')
function Many(admin)
  local is_admin = admin == "1"
  local a = state(false)
  local b = state(false)
  local secret = load_secret()
  local v = "closed"
  if a and not is_admin then v = "a" elseif b and not is_admin then v = "b" elseif a and b then v = secret end
  return <main><p id="out">{v}</p><button id="a" onClick={function() a = true end}>a</button><button id="b" onClick={function() b = true end}>b</button></main>
end

-- @route('GET', '/s/expr')
function SExpr(admin)
  local is_admin = admin == "1"
  local open = state(false)
  local secret, other = load_secret(), load_other()
  return <main><button id="go" onClick={function() open = true end}>open</button>
    <p id="out" title={open and (is_admin and other or "no")}>{open and is_admin and <b>{secret}</b> or "-"}</p></main>
end

-- @route('GET', '/s/markup')
function SMarkup(admin)
  local is_admin = admin == "1"
  local open = state(false)
  local card = <Shell title="t"><b>{load_secret()}</b></Shell>
  if open and is_admin then return <main id="out">{card}</main> end
  return <button id="go" onClick={function() open = true end}>open</button>
end
]],
}

-- R6e, R6f: the same guard (an admin, and open), with the condition in a local or negated: each a page of its own
local OUT, CLOSED = [[return <p id="out">{secret}</p>]], [[<p id="out">closed</p>]]
local V = [[<p id="out">{v}</p>]]
local GO = [[<button id="go" onClick={function() open = not open end}>open</button>]]
local HELD = {
  { "held", "local show = is_admin and open", "if show then " .. OUT .. " end" },
  { "reversed", "local show = open and is_admin", "if show then " .. OUT .. " end" },
  { "hide", "local hide = not is_admin or not open", "if not hide then " .. OUT .. " end" },
  { "else", "local hide = not open or not is_admin", "if hide then Page.title('x') else " .. OUT .. " end" },
  { "negated", "", "if not (not is_admin or open == false) then " .. OUT .. " end" },
  { "again", "local show = open and is_admin local again = (show)", "if again and not not show then " .. OUT .. " end" },
  { "assigned", "local show = false if open then show = is_admin end", "if show then " .. OUT .. " end" },
  { "branches", "local show if is_admin then show = open else show = false end", "if show then " .. OUT .. " end" },
  { "both", "local show if open then show = is_admin else show = is_admin and open end", "if show then " .. OUT .. " end" },
  { "after", "local show = is_admin and open", "if (open or secret == 'x') and show then " .. OUT .. " end" },
  { "label", "local show = is_admin and open local label = 'closed' if show then label = secret end", "", [[<p id="out">{label}</p>]] },
  { "markup", "local show = is_admin and open", "", [[<p id="out">{show and secret or "closed"}</p>]] },
  { "attr", "local hide = not open or not is_admin", "", [[<p id="out">{not hide and <b title={secret}>{secret}</b> or "closed"}</p>]] },
  -- (a flag set in several steps, R6f)
  { "flagelse", "local show if is_admin then show = open else show = false end local v = 'closed' if show then v = secret end", "", V },
  { "flagassigned", "local show = false if is_admin then show = open end local v = 'closed' if show then v = secret end", "", V },
  { "flagreset", "local show = open if not is_admin then show = false end local v = 'closed' if show then v = secret end", "", V },
  { "flagsteps", "local show = open show = show and is_admin local v = 'closed' if show then v = secret end", "", V },
  { "flagsteps2", "local show = is_admin show = show and open local v = 'closed' if show then v = secret end", "", V },
  { "flagnil", "local show = open if not is_admin then show = nil end local v = 'closed' if show then v = secret end", "", V },
  { "hidesteps", "local hide = false if not is_admin then hide = true elseif not open then hide = true end local v = 'closed' if not hide then v = secret end", "", V },
  { "hidereturn", "local hide = false if not is_admin then hide = true elseif not open then hide = true end", "if not hide then " .. OUT .. " end" },
  { "early", "local show = open if not is_admin then show = false end", "if not show then return <main>" .. CLOSED .. GO .. "</main> end local v = secret", V },
  { "tern", "local show = is_admin and open or false local v = show and secret or 'closed'", "", V },
  { "ternif", "local show = is_admin and open or false local v = 'closed' if show then v = secret end", "", V },
  { "terncomp", "local show = is_admin and (open == true) or false", "if show then " .. OUT .. " end" },
  { "ternnot", "local hide = not is_admin and true or not open local v = hide and 'closed' or secret", "", V },
  { "nested", "local a = open if not is_admin then a = false end local b = false if a then b = true end local v = 'closed' if b then v = secret end", "", V },
  { "handler", "local show = open if not is_admin then show = false end", "if show then Page.title(secret) end", [[<p id="out">{show and <b onClick={function() document.title = secret end}>{secret}</b> or "closed"}</p>]] },
  -- (an and/or inside another operator, a call, a table or a loop)
  { "inside", "local v = (is_admin and open and secret or 'closed') .. '' .. (open and '' or '')", "", V },
  { "insidecall", "", "", [[<p id="out" title={string.len(is_admin and secret or "x") .. tostring(open)}>{string.format("%s", is_admin and open and secret or "closed")}</p>]] },
  { "insidetable", "local t = { open = open, v = is_admin and secret or 'closed' }", "", [[<p id="out">{t.open and t.v or "closed"}</p>]] },
  { "insideloop", "local v = '' for i = 1, open and 1 or 0 do v = v .. (is_admin and secret or 'closed') end", "", [[<p id="out">{v == "" and "closed" or v}</p>]] },
  { "solid", "local v = not is_admin and 'clos' .. (open and 'ed' or 'ed') or open and secret or 'closed'", "", V },
  { "solidmarkup", "", "", [[<p id="out">{not is_admin and <i>{open and "closed" or "closed"}</i> or open and secret or "closed"}</p>]] },
  { "insidecond", "", "if open and (is_admin and secret or 'x') .. '!' == 'TOP-SECRET!' then " .. OUT .. " end" },
  -- (a value set after a return in the same branch)
  { "past", "local v = 'closed' if open then if not is_admin then return <main>" .. CLOSED .. "</main> end v = secret end", "", V },
  { "pastelse", "local v = 'closed' if not open then Page.title('x') else if not is_admin then return <main>" .. CLOSED .. "</main> end v = secret end", "", V },
  { "pastdo", "local v = 'closed' if open then do if is_admin then Page.title('x') else return <main>" .. CLOSED .. "</main> end end do v = secret end end", "", V },
  { "pastelseif", "local v = secret if not open then v = 'closed' elseif not is_admin then return <main>" .. CLOSED .. "</main> end", "", V },
  { "pastflag", "local show = false if open then if not is_admin then return <main>" .. CLOSED .. "</main> end show = true end", "if show then " .. OUT .. " end" },
}
-- (the same condition on state written twice: what the first one ruled out stays ruled out in the second)
local DENIED = "return <main>" .. CLOSED .. GO .. "</main>"
for i, h in ipairs({
  { "", "if open and not is_admin then " .. DENIED .. " end if open then " .. OUT .. " end" },
  { "local v = 'closed'", "if open then if not is_admin then " .. DENIED .. " end end if open then v = secret end", V },
  { "local v = 'closed' if open and not is_admin then v = 'closed' elseif open then v = secret end", "", V },
  { "local up = open == true local v = 'closed' if up and not is_admin then v = 'closed' elseif up then v = secret end", "", V },
  { "local up = open local v = 'closed' if up and not is_admin then v = 'closed' elseif open then v = secret end", "", V },
  { "local v = 'closed' if not open then v = 'closed' elseif not is_admin then v = 'closed' else if open then v = secret end end", "", V },
  { "local v = 'closed' if (open) ~= true then v = 'closed' end if open == true and not is_admin then v = 'closed' elseif not (open ~= true) then v = secret end", "", V },
  { "local s = open and 'up' or 'down'", "if s == 'up' and not is_admin then " .. DENIED .. " end if not (s ~= 'up') then " .. OUT .. " end" },
  { "", "", [[<p id="out">{open and not is_admin and "closed" or open and secret or "closed"}</p>]] },
  { "", "", [[<p id="out">{(not open or not is_admin) and "closed" or <b title={secret}>{secret}</b>}</p>]] },
  { "local show = open if open and not is_admin then show = false end local v = 'closed' if show and open then v = secret end", "", V },
}) do HELD[#HELD + 1] = { "twice" .. i, h[1], h[2], h[3] } end
-- (a flag compared with true, false or nil: FLAG is never false for an admin only, HIDE the opposite, MAYBE is nil)
local FLAG = "local show = open if not is_admin then show = false end "
local HIDE = "local hide = not open if not is_admin then hide = true end "
local MAYBE = "local show = nil if is_admin and open then show = true end "
for i, f in ipairs({
  { FLAG, "show == true" }, { FLAG, "true == show" }, { FLAG, "show ~= false" }, { FLAG, "false ~= show" },
  { FLAG, "not (show == false)" }, { FLAG, "not (show ~= true)" }, { FLAG, "(show) == (true)" }, { FLAG, "(show == true) == true" },
  { HIDE, "hide == false" }, { HIDE, "hide ~= true" }, { HIDE, "not (hide == true)" }, { HIDE, "(not hide) == true" },
  { HIDE, "not hide ~= false" }, { MAYBE, "show ~= nil" }, { MAYBE, "not (nil == show)" }, { MAYBE, "show == true" },
  { "", "(is_admin and open) == true" }, { "", "(not is_admin or not open) == false" }, { "", "(open == true and is_admin) ~= false" },
  { "local show = open == true and is_admin == true ", "show == true" }, { FLAG .. "local also = show ~= false ", "also" },
  { "local on = open and 'yes' or nil local show = on if not is_admin then show = nil end ", "show ~= nil" },
}) do
  HELD[#HELD + 1] = { "cmp" .. i, f[1] .. "local v = 'closed' if " .. f[2] .. " then v = secret end", "", V }
  HELD[#HELD + 1] = { "cmpret" .. i, f[1], "if " .. f[2] .. " then " .. OUT .. " end" }
  HELD[#HELD + 1] = { "cmpval" .. i, f[1], "", '<p id="out">{(' .. f[2] .. ') and secret or "closed"}</p>' }
end
local held = { 'function load_held() return "TOP" .. "-SECRET" end' }
for _, h in ipairs(HELD) do
  held[#held + 1] = "-- @route('GET', '/h/" .. h[1] .. "')\nfunction H" .. h[1] .. [[(admin)
  local is_admin = admin == "1"
  local open = state(false)
  local secret = load_held()
  ]] .. h[2] .. "\n  " .. h[3] .. [[

  return <main>]] .. (h[4] or CLOSED) .. GO .. "</main>\nend"
end
FILES["ui/pages/held.lynl"] = table.concat(held, "\n") .. "\n"

-- The examples of docs/components.md, "Conditions: if"
local function doc_example(name)
  local text = assert(fs.read_file(fs.join(T.root, "docs", "components.md")))
  return assert(text:match("```lua\n(function " .. name .. "%(.-\nend\n)```"), "no example " .. name .. " in the docs")
end
FILES["ui/pages/docs.lynl"] = [[
function load_messages(user)
  return { { id = 1, subject = "One", body = "Body 1 for " .. user }, { id = 2, subject = "Two", body = "Body 2" } }
end
function db() return { select = function(self) return self end, get = function() return { { name = "Ann", salary = "TOP-PAY" } } end } end

-- @route('GET', '/doc/inbox')
function InboxPage() return <main><Inbox user="ann" /></main> end

-- @route('GET', '/doc/salaries')
function SalariesPage(admin) return <main><Salaries is_admin={admin == "1"} /></main> end

]] .. doc_example("Inbox") .. "\n" .. doc_example("Salaries")

local apps = {}
local function app()
  if apps.app then return apps.app end
  Lyn.reset_all()
  apps.dir = fs.mkdtemp("lyn-reactive-if")
  for rel, text in pairs(FILES) do
    local path = fs.join(apps.dir, rel)
    fs.mkdir_p(fs.dirname(path))
    fs.write_atomic(path, text)
  end
  apps.app = Lyn.App.new(Lyn.Project.from_config(fs.join(apps.dir, "lyn.json")))
  return apps.app
end

local function html(path) return AppTester.new(app()):get(path).body end

-- Runs js against a page in the browser runtime. see(x): the text of #x; click(x)
local PRELUDE = [[
  const see = (id) => { const el = document.getElementById(id); return el ? el.textContent : null; };
  const click = async (id) => { const el = document.getElementById(id); assert.ok(el, 'no #' + id + ' in: ' + document.body.textContent); el.dispatchEvent({ type: 'click' }); await settle(); };
  const type = async (id, v) => { const el = document.getElementById(id); el.value = v; el.dispatchEvent({ type: 'input', target: el }); await settle(); };
]]
local function browse(path, js)
  local ok, info = BrowserSession.new(app()):visit_and_run(path, PRELUDE .. js)
  T.ok(ok, path .. ": " .. tostring(info))
end

T.test("if: values assigned in branches follow the state, also in handlers, markup, do blocks and loops", function()
  browse("/values", [[
    assert.deepEqual([see('label'), see('size'), see('box'), see('total')], ['v0', 'small', 'none', '0:1,2,3']);
    await click('inc');
    assert.deepEqual([see('label'), see('size'), see('box'), see('total')], ['v1', 'small', '1 small', '6:2,3']);
    await click('inc');
    assert.deepEqual([see('label'), see('size'), see('box'), see('total')], ['v2', 'big', '2 big', '12:3']);
    assert.equal(document.getElementById('size').getAttribute('class'), 'big');
    await click('inc');
    assert.deepEqual([see('label'), see('total')], ['nil', '18:']);
    await click('say');
    assert.equal(document.title, 'nil/big');
    await click('reset');
    assert.deepEqual([see('label'), see('size'), see('box'), see('total')], ['v0', 'small', 'none', '0:1,2,3']);
    await click('say');
    assert.equal(document.title, 'v0/small');
  ]])
end)

T.test("if: the browser switches between returns, both ways, with their handlers; nil shows nothing", function()
  browse("/returns", [[
    assert.ok(see('one') !== null && see('two') === null);
    await type('name', 'Bo');
    await click('next');
    assert.equal(document.getElementById('two').querySelector('p').textContent, 'Hi Bo');
    await click('back');
    assert.ok(see('one') !== null && see('two') === null);
    await click('next');
    await click('end');
    assert.ok(see('one') === null && see('two') === null && see('x') === null);
  ]])
  browse("/note", [[
    assert.equal(see('note'), 'hellox');
    await click('hide');
    assert.equal(see('note'), null);
  ]])
end)

T.test("if: every return is an island, whichever the server picks", function()
  browse("/both?which=a", "assert.equal(see('a'), 'a0'); await click('a'); assert.equal(see('a'), 'a1'); assert.equal(see('b'), null);")
  -- several state() in one local
  browse("/pairs", "assert.equal(see('pairs'), '1-p-2-nil-2-nil'); await click('pairs'); assert.equal(see('pairs'), '2-p-4-nil-4-w2');")
  browse("/both?which=b", "assert.equal(see('b'), 'b0'); await click('b'); assert.equal(see('b'), 'b10'); assert.equal(see('a'), null);")
  T.ok(html("/both?which=a"):find("data%-pe%-id"))
end)

T.test("if: children and components of other files keep their handlers and state in a return shown later", function()
  browse("/children", [[
    await click('show');
    const own = () => document.getElementById('dialog').querySelector('[id="own"]');
    assert.equal(own().textContent, 'n0');
    await click('own');
    assert.equal(own().textContent, 'n1');
    const counter = () => document.getElementById('dialog').querySelector('.counter');
    counter().dispatchEvent({ type: 'click' }); await settle();
    assert.equal(counter().textContent, 'c6');
    await click('close');
    assert.equal(see('dialog'), null);
    await click('show');
    await click('own');
    assert.equal(own().textContent, 'n2');
    counter().dispatchEvent({ type: 'click' }); await settle();
    assert.equal(counter().textContent, 'c7');
  ]])
  browse("/parts", [[
    await click('do');
    assert.equal($('.shell').querySelector('h2').textContent, 'Ann');
    $('.counter').dispatchEvent({ type: 'click' }); await settle();
    assert.equal($('.shell').querySelector('.counter').textContent, 'c4');
    await click('undo');
    assert.equal($('h1').textContent, 'Hi Ann');
  ]])
  T.ok(not html("/parts"):find("HASH-1", 1, true), "the browser got the whole table for one of its fields")
end)

T.test("a list with handlers that read its rows works when the rows are the server's", function()
  browse("/rows", [[
    $$('li')[1].dispatchEvent({ type: 'click' }); await settle();
    assert.equal(see('picked'), '2');
    assert.equal($$('li')[1].getAttribute('class'), 'on');
  ]])
end)

T.test("if: Page.title and Page.head follow the conditions and returns around them", function()
  browse("/title", [[
    const two = () => document.head.querySelectorAll('meta').filter((m) => m.getAttribute('name') === 'two').length;
    const seen = [];
    for (let i = 0; i < 4; i++) { await click('inc'); seen.push(document.title + two()); }
    assert.deepEqual(seen, ['one0', 'n21', 'n30', 'none0']);
  ]])
  browse("/title-return", [[
    const seen = [];
    for (let i = 0; i < 3; i++) { await click('inc'); seen.push(document.title); }
    assert.deepEqual(seen, ['few 1', 'many', 'few 0']);
  ]])
end)

T.test("a handler waits for a server function in an and/or, also in a local it reads", function()
  local js = FileCompiler.compile([[
function save(x) return x end
function Card()
  local n = state(0)
  local out = ""
  local label = n > 1 and save(n) or "few"
  if n > 2 then return <p onClick={function() out = label end}>{out}</p> end
  return <p onClick={function() out = n > 1 and save(1) or save(2) end}>{out}</p>
end]], { path = "c.lynl" }).js_code
  T.ok(js:find("async __v=>", 1, true), js)
  T.ok(not js:find("serverValue", 1, true), "a handler doesn't use what markup shows until the answer is there")
  local dir = fs.mkdtemp("lyn-if-js")
  fs.write_atomic(fs.join(dir, "c.js"), js)
  local res = require("lyn.util.child_process").run({ "node", "--check", fs.join(dir, "c.js") }, { timeout = 60 })
  fs.rm_rf(dir)
  T.eq(res.code, 0, res.output)
end)

T.test("a handler waits for a server function in a value that a loop reads", function()
  local js = FileCompiler.compile([[
function load(x) return "r" .. x end
function Card()
  local n = state(0)
  local out = ""
  local word = n > 1 and load(n) or "few"
  local all = "-"
  for i = 1, n do all = all .. word end
  return <p onClick={function() out = all end}>{out}{all}</p>
end]], { path = "c.lynl" }).js_code
  local handler = js:match("events:(.-)texts:")
  T.ok(handler:find("await window.__lyn.callServer(\"load\"", 1, true), handler)
  T.ok(not handler:find("serverValue", 1, true), handler)
  local dir = fs.mkdtemp("lyn-if-js")
  fs.write_atomic(fs.join(dir, "c.js"), js)
  local res = require("lyn.util.child_process").run({ "node", "--check", fs.join(dir, "c.js") }, { timeout = 60 })
  fs.rm_rf(dir)
  T.eq(res.code, 0, res.output)
end)

T.test("if: the examples in the docs work", function()
  browse("/doc/inbox", [[
    const text = (tag) => document.querySelector(tag).textContent;
    assert.ok(text('section').includes('2 messages'));
    document.querySelectorAll('li')[0].dispatchEvent({ type: 'click' });
    await settle();
    assert.equal(text('article'), 'BackBody 1 for ann');
    document.querySelector('button').dispatchEvent({ type: 'click' });
    await settle();
    assert.equal(text('ul'), 'OneTwo');
  ]])
  T.ok(not html("/doc/salaries?admin=0"):find("TOP-PAY", 1, true), "a guest's page has the rows")
  browse("/doc/salaries?admin=1", [[
    document.querySelector('button').dispatchEvent({ type: 'click' });
    await settle();
    assert.equal(document.querySelector('ul').textContent, 'Ann: TOP-PAY');
  ]])
end)

T.test("if: a value that is also a condition is sent as both", function()
  for _, word in ipairs({ "", "abc", "0" }) do
    browse("/both-ways?q=" .. word, ([[
      const seen = [];
      for (let i = 0; i < 3; i++) { seen.push(see('out') + document.title); await click('inc'); }
      assert.deepEqual(seen, ['none n0 yes[none]', 'W! nL yes[W!]', 'none n0 yes[W]']);
    ]]):gsub("W", word):gsub("L", #word))
  end
end)

T.test("if: an if on props adds no JavaScript to a component without state", function()
  local c = FileCompiler.compile([[
function Badge(kind)
  local label = "other"
  if kind == "a" then label = "A" end
  if kind == "b" then return <b>{label}</b> end
  return <i>{label}</i>
end]], { path = "b.lynl" })
  T.eq(c.js_code, "")
  T.ok(not c.components[1].interactive)
end)

-- What the server ruled out isn't anywhere in the page; what it allows is there, and works
local function guarded(path, words, js)
  local guest, admin = html(path .. "?admin=0"), html(path .. "?admin=1")
  for _, word in ipairs(words) do
    T.ok(not guest:find(word, 1, true), path .. ": a guest's page has " .. word)
    T.ok(admin:find(word, 1, true), path .. ": an admin's page doesn't have " .. word)
  end
  if js then browse(path .. "?admin=1", js) end
end

T.test("R6: values only a branch the server ruled out needs are not in the page", function()
  local show = "await click('go'); assert.equal(see('out'), 'TOP-SECRET');"
  guarded("/s/early", { "TOP-SECRET" }, show)
  guarded("/s/value", { "TOP-SECRET" }, show)
  guarded("/s/expr", { "TOP-SECRET", "TOP-OTHER" }, show .. " assert.equal(document.getElementById('out').getAttribute('title'), 'TOP-OTHER');")
  guarded("/s/markup", { "TOP-SECRET" }, "await click('go'); assert.equal(see('out'), 'tTOP-SECRET');")
end)

T.test("R6b: and/or with a part the server decides, in both orders", function()
  local show = "await click('go'); assert.equal(see('out'), 'TOP-SECRET');"
  guarded("/s/and", { "TOP-SECRET" }, show)
  guarded("/s/and-reversed", { "TOP-SECRET" }, show)
  guarded("/s/or", { "TOP-SECRET" }, show)
  guarded("/s/operand", { "TOP-SECRET" }, "await type('code', 'TOP-SECRET'); assert.equal(see('out'), 'right');")
  browse("/s/and-reversed?admin=0", "await click('go'); assert.equal(see('out'), 'closed');")
  browse("/s/operand?admin=0", "await type('code', 'TOP-SECRET'); assert.equal(see('out'), 'wrong');")
end)

T.test("R6e, R6f: a condition held in a local, set in steps or negated, are decided like the condition itself", function()
  for i, h in ipairs(HELD) do
    local path = "/h/" .. h[1]
    guarded(path, { "TOP-SECRET" }, "assert.equal(see('out'), 'closed'); await click('go'); assert.equal(see('out'), 'TOP-SECRET');")
    if i % 5 == 1 and not h[1]:find("^past") then browse(path .. "?admin=0", "await click('go'); assert.equal(see('out'), 'closed'); await click('go'); assert.equal(see('out'), 'closed');") end
  end
end)

T.test("a comparison with true, false or nil is the server's only as far as it is sure", function()
  -- (show is nil or the state's own value here, which isn't true or false: nothing a visitor may see gets lost)
  local compiled = FileCompiler.compile([[
function Card(is_admin, secret)
  local word = state("")
  local show = word
  if not is_admin then show = nil end
  local a, b, c, d = "-", "-", "-", "-"
  if show == false then a = "never" end
  if show ~= true then b = secret end
  if show ~= false then c = secret end
  if show == nil then d = "nil" end
  return <p onClick={function() word = "x" end}>{a}|{b}|{c}|{d}</p>
end]], { path = "c.lynl" })
  local card = setfenv(assert(loadstring(compiled.lua_code)), setmetatable({}, { __index = _G }))().Card
  T.ok(tostring(card(false, "SECRET")):find("SECRET", 1, true))
  T.ok(tostring(card(false, "SECRET").html or card(false, "SECRET")):find('"secret":"SECRET"', 1, true))
end)

-- The props of the first island on a page
local function props_of(path)
  return json.decode(html(path):match("data%-pe%-state[^>]*>(.-)</script>")).props
end

T.test("a handler gets what it reads in any state, not only in the one that shows it", function()
  browse("/later", [[
    assert.equal(see('out'), 'LOW');
    await click('go');
    assert.equal(see('out'), 'HIGH');
    await click('back');
    assert.equal(document.title, 'LOW');
  ]])
end)

T.test("too many conditions for a formula send more, never less", function()
  local Ctx = require("lyn.runtime.component_context")
  local full = props_of("/many?admin=0")
  T.eq(full.secret, nil)
  local nodes, steps = Ctx.max_nodes, Ctx.max_steps
  for _, limit in ipairs({ { 2, steps }, { nodes, 1 } }) do
    Ctx.max_nodes, Ctx.max_steps = limit[1], limit[2]
    local ok, props = pcall(props_of, "/many?admin=0")
    local ran, why = pcall(browse, "/many?admin=1", "await click('a'); await click('b'); assert.equal(see('out'), 'TOP-SECRET');")
    Ctx.max_nodes, Ctx.max_steps = nodes, steps
    T.ok(ok, tostring(props))
    T.ok(ran, tostring(why))
    for name in pairs(full) do T.ok(props[name] ~= nil or name:find("^%$c"), name .. " is missing") end
  end
end)

T.test("a condition that can change its answer isn't taken for the same one", function()
  local compiled = FileCompiler.compile([[
function Card(is_admin, secret)
  local n = state(0)
  local v = "no"
  if math.random() > n and not is_admin then v = "denied" elseif math.random() > n then v = secret end
  return <p onClick={function() n = n + 1 end}>{v}</p>
end]], { path = "c.lynl" })
  local card = setfenv(assert(loadstring(compiled.lua_code)), setmetatable({}, { __index = _G }))().Card
  local page = card(false, "SECRET")
  T.ok((page.html or tostring(page)):find('"secret":"SECRET"', 1, true))
end)

T.test("R6: server functions of a branch the server ruled out don't run, and stay off the RPC endpoint", function()
  guarded("/s/call", { "TOP-SECRET", "TOP-OTHER" }, "await click('go'); assert.equal(see('out'), 'TOP-SECRET TOP-OTHER');")
  local project = app().project
  T.eq(#project:compile_file(fs.join(apps.dir, "ui/pages/secret.lynl")).server_functions, 0)
  local compiled = FileCompiler.compile([[
function fetch_it() Calls = Calls + 1; return "x" end
function Card(admin)
  local open = state(false)
  if open and admin then return <p>{fetch_it()}</p> end
  return <button onClick={function() open = true end}>o</button>
end]], { path = "c.lynl" })
  local env = setmetatable({ Calls = 0 }, { __index = _G })
  local card = setfenv(assert(loadstring(compiled.lua_code)), env)().Card
  card(false)
  T.eq(env.Calls, 0)
  card(true)
  T.eq(env.Calls, 1)
end)

T.test("R6c: Page.* after a return applies only where that return isn't taken", function()
  guarded("/s/page", { "TOP-SECRET" }, [[
    await click('go');
    assert.equal(document.title, 'TOP-SECRET 1');
    await click('go');
    assert.equal(see('out'), 'many');
    assert.equal(document.title, 'TOP-SECRET 2');
  ]])
  browse("/s/page?admin=0", [[
    const title = document.title;
    await click('go');
    assert.equal(see('go'), 'guest 1');
    assert.equal(document.title, title);
    assert.equal(document.head.querySelectorAll('meta').filter((m) => m.getAttribute('name') === 's').length, 0);
  ]])
  browse("/s/page-after", [[
    const few = () => document.head.querySelectorAll('meta').filter((m) => m.getAttribute('name') === 'few').map((m) => m.getAttribute('content')).join();
    const seen = [];
    for (let i = 0; i < 3; i++) { await click('go'); seen.push(few()); }
    assert.deepEqual(seen, ['1', '', '0']);
  ]])
end)

T.test("R6d: a value only markup that wasn't rendered reads is not in the page", function()
  guarded("/s/binding", { "TOP-SECRET" }, "await click('go'); assert.equal(see('out'), 'TOP-SECRET');")
  T.ok(not html("/s/binding?admin=1"):find("TOP-OTHER", 1, true))
  T.ok(html("/s/binding?admin=0"):find("data-pe-state", 1, true))
end)

T.test("text on the page can't ask for a value that wasn't rendered", function()
  -- (bindings are marked while a page renders; the mark is random, and text is escaped)
  local page = html("/s/binding?admin=1")
  T.ok(not page:find("~%x+:pe%-"), "a mark was left in the page")
end)

-- ---------------------------------------------------------------------------------------------------------------

local ERRORS = {
  { "a return in a loop", 6, "This return is in a loop", [[
  for _, r in ipairs(rows) do
    if r.id == n then
      return <p>{r.t}</p>
    end
  end
  return <p>{n}</p>]] },
  { "context() beside another value", 4, "context() needs a line of its own: local b = context(...)", [[
  local a, b = state(0), context("k")
  return <p>{a}{b}</p>]] },
  { "state() without a name", 4, "state() needs a line of its own: local x = state(...)", [[
  local a = 1, state(0)
  return <p>{a}{n}</p>]] },
  { "two state() in a branch", 5, "state() must be declared at the top level of a component", [[
  if rows then
    local a, b = state(0), state(1)
  end
  return <p>{n}</p>]] },
  { "two state() after a return that depends on state", 5, "'a' is declared after a return that depends on state", [[
  if n > 1 then return <p>a</p> end
  local a, b = state(0), state(1)
  return <p>{a}{b}</p>]] },
  { "state assigned under a condition on state", 5, "'n' is state", [[
  if n > 3 then
    n = 3
  end
  return <p>{n}</p>]] },
  { "state assigned from state", 4, "what is assigned here depends on state", [[
  n = n + 1
  return <p>{n}</p>]] },
  { "state declared in a branch", 5, "state() must be declared at the top level of a component", [[
  if rows then
    local m = state(0)
  end
  return <p>{n}</p>]] },
  { "a local of a branch that a handler changes", 5, "move `local m` above", [[
  if rows then
    local m = 0
    return <p onClick={function() m = 1 end}>{m}</p>
  end
  return <p>{n}</p>]] },
  { "state declared after a return that depends on state", 5, "declared after a return that depends on state", [[
  if n > 1 then return <p>a</p> end
  local m = state(0)
  return <p>{m}</p>]] },
  { "a value after a return that the browser can't have", 6, "'list' is computed after a return that depends on state", [[
  if n > 1 then return <p>a</p> end
  local list = {}
  table.insert(list, os.time())
  return <p>{list[1]}</p>]] },
  { "a server table changed in place", 4, "'rows' is changed in place here", [[
  if n > 1 then table.insert(rows, n) end
  return <p>{#rows}</p>]] },
  { "several results of a call", 5, "'b' is one of several results of a call", [[
  local a, b
  if n > 1 then a, b = pick() end
  return <p>{b}</p>]] },
  { "a local changed by a function in an expression", 5, "'t' is changed by a function inside an expression", [[
  local t = 0
  if n > 1 then table_map(rows, function(r) t = t + 1 end) end
  return <p>{t}</p>]] },
  { "Page.title in a loop on state", 4, "Page.title() is in a loop that depends on state", [[
  for i = 1, n do Page.title(i) end
  return <p>{n}</p>]] },
  { "goto on state", 4, "This goto depends on state", [[
  if n > 1 then goto done end
  do return <p>a</p> end
  ::done::
  return <p>b</p>]] },
  { "a server-decided part of a loop the browser runs", 6, "Decide it before the loop", [[
  local key, t = pick(), ""
  for i = 1, n do
    if rows then t = t .. key end
  end
  return <p>{t}</p>]] },
  { "a component of another file with parts that change", 4, "<Layout> is in another file", [[
  if n > 1 then return <Layout><p>{n}</p></Layout> end
  return <p>b</p>]] },
  { "a handler of the parent in markup the browser renders", 4, "'on_pick' is a handler of the component around Card", [[
  if n > 1 then return <p onClick={on_pick}>a</p> end
  return <p>b</p>]] },
  { "a server function while rendering, through a local function", 5, "'f' calls the server", [[
  local function f() return pick(n) end
  if n > 1 then return <p>{f()}</p> end
  return <p>b</p>]] },
}

local function compile(body)
  return FileCompiler.compile("function pick(x) return 1, 2 end\nfunction Card(rows, on_pick)\n  local n = state(0)\n" .. body
    .. "\nend\n", { path = "ui/Card.lynl", resolve_component = function(name) return name == "Layout" and "ui.Layout" or nil end })
end

T.test("if: what the browser can't follow is a compile error at its line", function()
  for _, c in ipairs(ERRORS) do
    local ok, err = pcall(compile, c[4])
    T.ok(not ok, c[1] .. ": compiled")
    T.ok(CompileError.is_error(err), c[1] .. ": " .. tostring(err))
    T.ok(tostring(err):find(c[3], 1, true), c[1] .. ": " .. tostring(err))
    T.eq(err.source_line, c[2], c[1] .. ": " .. tostring(err))
    T.eq(err.source_path, "ui/Card.lynl")
  end
end)

T.test("if: the same code compiles when no browser code reads it, or no return depends on state", function()
  for _, body in ipairs({
    -- server-only work after a return, in a loop, with several results or in place
    "  if n > 1 then return <p>a</p> end\n  local list = {}\n  table.insert(list, 1)\n  return <p>b</p>",
    "  local a, b\n  if rows then a, b = pick() end\n  return <p>{b}{n}</p>",
    "  if rows then table.insert(rows, 1) end\n  return <p>{#rows}{n}</p>",
    "  for _, r in ipairs(rows) do\n    if r.id == 1 then return <p onClick={function() n = r.id end}>{r.t}</p> end\n  end\n  return <p>{n}</p>",
    "  if rows then n = 2 end\n  return <p>{n}</p>",
    "  if rows then return <p onClick={on_pick}>{n}</p> end\n  return <p>{n}</p>",
    "  if rows then return <Layout><p>{n}</p></Layout> end\n  return <p>{n}</p>",
    "  if n > 1 then return <Layout title=\"x\"><p>still</p></Layout> end\n  return <p>{n}</p>",
    "  if rows then goto done end\n  do return <p>{n}</p> end\n  ::done::\n  return <p>b{n}</p>",
  }) do
    local ok, res = pcall(compile, body)
    T.ok(ok, body .. "\n" .. tostring(res))
    local chunk, err = loadstring(res.lua_code)
    T.ok(chunk, body .. "\n" .. tostring(err))
  end
end)

T.test("if: an editor without the other files gets no errors about their components", function()
  local ok, err = pcall(FileCompiler.compile, "function Card()\n  local n = state(0)\n  if n > 1 then return <Layout><p>{n}</p></Layout> end\n"
    .. "  return <p onClick={function() n = 2 end}>b</p>\nend\n", { path = "ui/Card.lynl" })
  T.ok(ok, tostring(err))
end)

T.test("body parser: blocks per line, strings, comments and one-line statements", function()
  local depths = BodyParser.line_depths("do\n  if x then y() end -- if\n  local s = [[ for\n end ]]\nend\nrepeat z() until a")
  T.eq(depths[1], 1)
  T.eq(depths[2], 0)
  T.eq(depths[3] or 0, 0)
  T.eq(depths[5], -1)
  T.eq(depths[6], 0)
  local stmts = BodyParser.parse_body("local a <const> = 1; if a then return b else return end")
  T.eq(#stmts, 2)
  T.eq(stmts[2].k, "if")
  T.eq(#stmts[2].branches, 2)
  local none, err = BodyParser.parse_body("local = 1")
  T.ok(none == nil and err.pos == 7)
end)

T.test("reactive if: remove the app", function()
  if apps.dir then fs.rm_rf(apps.dir) end
  Lyn.reset_all()
end)
