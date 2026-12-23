-- What a visitor typed or chose in a served page before its scripts ran, in inputs inside a block: it stays when the
-- server wrote the input for the state's value. The page is run by js/typed-before.js in a small DOM and in jsdom
-- (`npm ci --ignore-scripts`), which has a browser's own rules for inputs. And textareas as the server writes them.
local T = require("harness")
local S = require("support")
local AppTester = require("lyn.testing.app_tester")
local Lyn = require("lyn")
local Process = require("lyn.util.process")
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

-- Each input, once alone in a block (IN: keep) and once with a condition around it (copy)
local FIELDS = [[
<input id="IN-text" value={text} onInput={function(ev) text = ev.target.value end}/>
<input id="IN-search" type="search" value={text}/>
<input id="IN-email" type="email" value={mail}/>
<input id="IN-number" type="number" value={num} onInput={function(ev) num = tonumber(ev.target.value) end}/>
<input id="IN-range" type="range" value={num}/>
<input id="IN-date" type="date" value={day}/>
<input id="IN-null" value={none}/>
<input id="IN-false" value={no}/>
<input id="IN-zero" value={zero}/>
<input id="IN-true" value={yes}/>
<input id="IN-free" type="range"/>
<input id="IN-hidden" type="hidden" value={text}/>
<input id="IN-file" type="file"/>
<input id="IN-on" type="checkbox" value={text} checked={yes} onChange={function(ev) yes = ev.target.checked end}/>
<input id="IN-off" type="checkbox" value={none} checked={no}/>
<input id="IN-left" type="checkbox" checked={yes}/>
<input id="IN-alone" type="radio" value={none} checked={yes}/>
<input id="IN-a" type="radio" name="IN" value="a" checked={pick == "a"}/>
<input id="IN-b" type="radio" name="IN" value="b" checked={pick == "b"}/>
<input id="IN-c" type="radio" name="IN" value="c" checked={pick == "c"}/>
]]

local PAGE = [[
function HomePage()
  local n = state(0)
  local open = state(true)
  local text = state("saved")
  local mail = state("saved@example.com")
  local num = state(5)
  local day = state("2026-01-02")
  local none = state(nil)
  local no = state(false)
  local zero = state(0)
  local yes = state(true)
  local pick = state("a")
  local rows = state({ 1, 2, 3 })
  return <form>
    <p id="n">{n}</p>
    <div>{open and <section>{n}KEEP<input id="both-keep" type="radio" name="both" checked={pick == "b"}/></section> or nil}</div>
    <div>{open and <section><b>x</b><i>{n}</i>{n >= 0 and <u>COPY<input id="both-copy" type="radio" name="both" checked={pick == "a"}/></u> or nil}</section> or nil}</div>
    <ul>{table_map(rows, function(r) return <li key={r}><b>{n}</b>{r > 0 and <u><input id={"row-" .. r} type="radio" name="row" checked={r == zero + 1}/></u> or nil}</li> end)}</ul>
  </form>
end
]]

local CASES = { "inputs", "untouched", "typed", "reported", "chosen", "anotherState", "anotherChoice", "chosenFile" }
local IN_CI = (os.getenv("CI") or "") ~= ""

local function node(...)
  local pid, pipes = Process.spawn_apart({ "node", ... }, { pipes = true, env = { PATH = os.getenv("PATH"), HOME = os.getenv("HOME") } })
  local said = assert(Process.listen(pid, pipes, { seconds = 120, bytes = 1000000 }))
  return str.trim(said.output .. said.errors), said.code
end

T.test("what a visitor typed before the page's scripts ran stays", function()
  local found = os.execute("command -v node >/dev/null 2>&1")
  if found ~= true and found ~= 0 then
    T.ok(not IN_CI, "CI has Node to run the page with")
    return
  end
  local source = PAGE:gsub("KEEP", (str.replace_all(FIELDS, "IN-", "keep-"):gsub('"IN"', '"keep"')))
    :gsub("COPY", (str.replace_all(FIELDS, "IN-", "copy-"):gsub('"IN"', '"copy"')))
  S.with_project({ ["ui/pages/index.lynl"] = source, ["lyn.json"] = '{ "name": "Typed", "navigation": "mpa" }' }, function(dir, project)
    local t = AppTester.new(Lyn.App.new(project)) -- (without hot reloading: its script asks the server)
    -- The served page, with the runtime's scripts in it instead of their addresses
    local page = t:get("/"):assert_ok().body:gsub('<script data%-lyn%-runtime src="([^"]*)"></script>', function(src)
      return "<script>" .. t:get(str.decode_html_entities(src)):assert_ok().body:gsub("</script", "<\\/script") .. "</script>"
    end)
    T.contains(page, '<input id="keep-text" value="saved"', "the server fills the inputs in")
    T.ok(not page:find("<script[^>]*%ssrc="), "all of its scripts are in it")
    fs.write_file(dir .. "/page.html", page)
    local jsdom = fs.is_dir(T.root .. "/node_modules/jsdom")
    T.ok(jsdom or not IN_CI, "CI has jsdom (npm ci --ignore-scripts)")
    for _, dom in ipairs({ "fake", jsdom and "jsdom" or nil }) do
      for _, case in ipairs(CASES) do
        local said, code = node(fs.realpath(T.root .. "/tests/js/typed-before.js"), dir .. "/page.html", case, dom)
        T.same({ said, code }, { case .. ": ok", 0 }, case .. " in " .. dom)
      end
    end
  end)
end)

T.test("a textarea's value: its first line break stays, true is 1, the text is escaped", function()
  S.with_app({ ["ui/pages/index.lynl"] = [[
function HomePage()
  return <form>
    <textarea name="a" value={"\nfirst"}></textarea>
    <textarea name="b" value={"\r\nfirst"}></textarea>
    <textarea name="c" value={"first\n"}></textarea>
    <textarea name="d" value={true}></textarea>
    <textarea name="e" value={false}></textarea>
    <textarea name="f" value={1.5}></textarea>
    <textarea name="g" value={"\n</textarea><b>&"}></textarea>
  </form>
end
]] }, function(t)
    local shown = {}
    for name, text in t:get("/"):assert_ok().body:gmatch('<textarea name="(%a)">(.-)</textarea>') do shown[name] = text end
    T.same(shown, { a = "\n\nfirst", b = "\n\r\nfirst", c = "first\n", d = "1", e = "", f = "1.5", g = "\n\n&lt;/textarea&gt;&lt;b&gt;&amp;" })
  end)
end)
