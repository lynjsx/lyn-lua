-- The language server reports what Lua itself would: syntax errors (a trailing `+`) at the line to fix, and reads
-- of globals nothing defines (a misspelled local) at their line and column. Clean pages and the demo apps give none.
local T = require("harness")
local LspAnalyzer = require("lyn.lsp.analyzer")
local LspServer = require("lyn.lsp.server")
local HostCheck = require("lyn.lsp.host_check")
local json = require("lyn.util.json")
local fs = require("lyn.util.fs")

local CLEAN = table.concat({
  "-- @route('/')",
  "function CounterPage()",
  "  local count = state(0)",
  "  local label = \"Clicks: \" .. tostring(count)",
  "  return (",
  "    <div>",
  "      <p>{label}</p>",
  "      <button onClick={function() count = count + 1 end}>+</button>",
  "    </div>",
  "  )",
  "end",
  "",
}, "\n")

-- The diagnostics the server publishes for `text`, opened through JSON-RPC like an editor does
local function published(text, uri)
  local frames = {}
  local srv = LspServer.new({ write_fn = function(s) frames[#frames + 1] = s end })
  srv:feed(LspServer.encode_frame({ jsonrpc = "2.0", id = 1, method = "initialize", params = {} })
    .. LspServer.encode_frame({ jsonrpc = "2.0", method = "textDocument/didOpen",
      params = { textDocument = { uri = uri or "file:///nowhere/page.lynl", languageId = "lynl", version = 1, text = text } } }))
  for i = #frames, 1, -1 do
    local msg = json.decode(frames[i]:match("\r\n\r\n(.*)$"))
    if msg.method == "textDocument/publishDiagnostics" then return msg.params.diagnostics end
  end
  return nil
end

T.test("LSP host check: a clean page gives no diagnostics", function()
  local diags = published(CLEAN)
  T.ok(diags ~= nil, "diagnostics were published")
  T.eq(#diags, 0)
end)

T.test("LSP host check: an undefined name is reported at its line and column, in Lua's words", function()
  local src = CLEAN:gsub("tostring%(count%)", "tostring(nosuchvar)")
  local diags = published(src)
  T.eq(#diags, 1)
  T.eq(diags[1].range.start.line, 3)
  T.eq(diags[1].range.start.character, src:match("[^\n]*\n[^\n]*\n[^\n]*\n([^\n]*)"):find("nosuchvar", 1, true) - 1)
  T.eq(diags[1].severity, 1)
  T.contains(diags[1].message, "accessing undefined variable 'nosuchvar'")
end)

T.test("LSP host check: a trailing + is a syntax error on the line of the +", function()
  local src = CLEAN:gsub('tostring%(count%)', 'tostring(count) +', 1)
  local diags = published(src)
  T.eq(#diags, 1)
  T.eq(diags[1].range.start.line, 3)
  T.eq(diags[1].severity, 1)
  T.contains(diags[1].message, "'+' at the end of this line has nothing after it")
  T.contains(diags[1].message, "unexpected symbol")
  -- an operator that doesn't end its line keeps Lua's own message and line
  local d2 = LspAnalyzer.diagnostics("function f()\n  return 1 + * 2\nend\n", "file:///nowhere/f.lynl")
  T.eq(#d2, 1)
  T.eq(d2[1].range.start.line, 1)
  T.contains(d2[1].message, "unexpected symbol near '*'")
end)

T.test("LSP host check: handlers, markup, attributes and server functions are checked; fields and strings are not", function()
  local function names(src)
    local out = {}
    for _, d in ipairs(LspAnalyzer.diagnostics(src, "file:///nowhere/x.lynl")) do
      out[#out + 1] = (d.range.start.line + 1) .. ":" .. d.message:match("'([^']+)'")
    end
    return table.concat(out, " ")
  end
  T.eq(names("function P()\n  local n = state(0)\n  return <button onClick={function() n = nosuch1 + 1 end}>{n}</button>\nend\n"), "3:nosuch1")
  T.eq(names("function P()\n  return <ul>{table_map(itemz, function(i) return <li>{i}</li> end)}</ul>\nend\n"), "2:itemz")
  T.eq(names("function P()\n  return <div class={klass}>x</div>\nend\n"), "2:klass")
  T.eq(names("function total(a)\n  return a + nosuch2\nend\n"), "2:nosuch2")
  T.eq(names("function f(a)\n  return 'nosuch' .. a.nosuch .. string.format('%d', a) .. os.time() .. Engine:go() -- nosuch\nend\n"), "2:Engine")
  -- names this file sets, Lyn's helpers, the browser's globals in a handler: all defined
  T.eq(names("counter = 0\nfunction P()\n  counter = counter + 1\n  return <button onClick={function() window.alert(json_encode({ c = counter })) end}>{trim(' x ')}</button>\nend\n"), "")
  -- a missing `end` is found where the page ends, and reported on the line that needs it
  local d = LspAnalyzer.diagnostics("function P()\n  if true then\n  return <p>x</p>\nend\n", "file:///nowhere/x.lynl")
  T.eq(#d, 1)
  T.eq(d[1].range.start.line, 0)
  T.contains(d[1].message, "'end' expected")
end)

T.test("LSP host check: functions and globals of the project's other files are defined", function()
  local dir = fs.mkdtemp("lyn-lsp-host")
  fs.write_file(fs.join(dir, "lyn.json"), '{"sources": ["ui"]}')
  fs.mkdir_p(fs.join(dir, "ui", "pages"))
  fs.mkdir_p(fs.join(dir, "ui", "actions"))
  fs.mkdir_p(fs.join(dir, "app"))
  fs.write_file(fs.join(dir, "ui", "actions", "tasks.lynl"), "function list_tasks()\n  return {}\nend\n")
  fs.write_file(fs.join(dir, "app", "money.lua"), "function format_money(n) return tostring(n) end\nCURRENCY = 'PHP'\n")
  fs.write_file(fs.join(dir, "bootstrap.lua"), "return function(project) end\n")
  local page = fs.join(dir, "ui", "pages", "index.lynl")
  local src = "function Index()\n  local tasks = list_tasks()\n  return <p>{format_money(#tasks)} {CURRENCY}</p>\nend\n"
  fs.write_file(page, src)
  T.eq(HostCheck.project_root(page), dir)
  T.eq(#LspAnalyzer.diagnostics(src, "file://" .. page), 0)
  local typo = src:gsub("list_tasks", "list_taskz")
  local d = LspAnalyzer.diagnostics(typo, "file://" .. page)
  T.eq(#d, 1)
  T.eq(d[1].range.start.line, 1)
  T.contains(d[1].message, "'list_taskz'")
  -- the text the editor sent counts, not the file on disk: a function removed from the open page is gone
  fs.write_file(fs.join(dir, "ui", "pages", "other.lynl"), "function Other()\n  return <p>{helper_here()}</p>\nend\nfunction helper_here() return 1 end\n")
  T.eq(#LspAnalyzer.diagnostics("function Other()\n  return <p>{helper_here()}</p>\nend\n", "file://" .. fs.join(dir, "ui", "pages", "other.lynl")), 1)
  -- a single file with no project: the .lynl files next to it are the app
  local solo = fs.mkdtemp("lyn-lsp-solo")
  fs.write_file(fs.join(solo, "lib.lynl"), "function shout(s) return s .. '!' end\n")
  T.eq(#LspAnalyzer.diagnostics("function P()\n  return <p>{shout('hi')}</p>\nend\n", "file://" .. fs.join(solo, "app.lynl")), 0)
  T.eq(HostCheck.uri_path("file:///a%20b/c.lynl"), "/a b/c.lynl")
  T.eq(HostCheck.uri_path("untitled:Untitled-1"), nil)
  fs.rm_rf(dir)
  fs.rm_rf(solo)
end)

T.test("LSP host check: every page and component of the demo apps and the UI kit gives no diagnostics", function()
  local root = fs.realpath(".") or fs.getcwd()
  local files = {}
  for _, sub in ipairs({ "examples", "lua/lyn/ui/components" }) do
    for _, f in ipairs(fs.walk(fs.join(root, sub), { extensions = { lynl = true } })) do files[#files + 1] = f end
  end
  T.ok(#files >= 30, "found the demo apps' .lynl files")
  for _, f in ipairs(files) do
    local diags = LspAnalyzer.diagnostics(fs.read_file(f), "file://" .. f)
    T.eq(#diags, 0, f .. ": " .. (diags[1] and diags[1].message or ""))
  end
end)
