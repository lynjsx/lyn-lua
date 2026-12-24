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

-- What the editor sees around the check: later edits, closing, other open files, line endings, wide characters, big
-- pages, and a LuaJIT without jit.util

local BAD = CLEAN:gsub("tostring%(count%)", "tostring(nosuchvar)")

-- The diagnostics of each publishDiagnostics the server writes for these messages ({method, params}), in order
local function session(messages)
  local frames = {}
  local srv = LspServer.new({ write_fn = function(s) frames[#frames + 1] = s end })
  local input = LspServer.encode_frame({ jsonrpc = "2.0", id = 1, method = "initialize", params = {} })
  for _, m in ipairs(messages) do input = input .. LspServer.encode_frame({ jsonrpc = "2.0", method = m[1], params = m[2] }) end
  srv:feed(input)
  local out = {}
  for _, f in ipairs(frames) do
    local msg = json.decode(f:match("\r\n\r\n(.*)$"))
    if msg.method == "textDocument/publishDiagnostics" then
      local names = {}
      for _, d in ipairs(msg.params.diagnostics) do names[#names + 1] = (d.range.start.line + 1) .. ":" .. (d.message:match("'([^']+)'") or d.message) end
      out[#out + 1] = msg.params.uri:match("[^/]*$") .. " " .. table.concat(names, ",")
    end
  end
  return table.concat(out, " | ")
end

local function open(uri, text) return { "textDocument/didOpen", { textDocument = { uri = uri, languageId = "lynl", version = 1, text = text } } } end
local function change(uri, text) return { "textDocument/didChange", { textDocument = { uri = uri, version = 2 }, contentChanges = { { text = text } } } } end

T.test("LSP host check: a newer change replaces the result, and closing the file clears it", function()
  local uri = "file:///nowhere/page.lynl"
  T.eq(session({ open(uri, BAD), change(uri, CLEAN) }), "page.lynl 4:nosuchvar | page.lynl ")
  T.eq(session({ open(uri, CLEAN), change(uri, BAD) }), "page.lynl  | page.lynl 4:nosuchvar")
  T.eq(session({ open(uri, BAD), { "textDocument/didClose", { textDocument = { uri = uri } } } }), "page.lynl 4:nosuchvar | page.lynl ")
end)

T.test("LSP host check: what another open file defines counts before it is saved", function()
  local dir = fs.mkdtemp("lyn-lsp-open")
  fs.write_file(fs.join(dir, "lyn.json"), "{}")
  fs.mkdir_p(fs.join(dir, "ui", "pages"))
  local lib = fs.join(dir, "ui", "pages", "lib.lynl")
  fs.write_file(lib, "function old_name() return 1 end\n")
  local page_uri = "file://" .. fs.join(dir, "ui", "pages", "index.lynl")
  local page = "function Index()\n  return <p>{new_name()} {brand_new()}</p>\nend\n"
  -- (on disk: neither; in the editor: lib.lynl renamed its function, and new.lynl isn't saved yet)
  T.eq(session({ open(page_uri, page) }), "index.lynl 2:new_name,2:brand_new")
  T.eq(session({
    open("file://" .. lib, "function new_name() return 1 end\n"),
    open("file://" .. fs.join(dir, "ui", "pages", "new.lynl"), "function brand_new() return 2 end\n"),
    open(page_uri, page),
  }), "lib.lynl  | new.lynl  | index.lynl ")
  -- (a file open from another folder isn't part of this app)
  T.eq(session({ open("file:///elsewhere/x.lynl", "function new_name() end\n"), open(page_uri, page) }), "x.lynl  | index.lynl 2:new_name,2:brand_new")
  -- the disk again once the file changes there (the cache follows its size and time)
  fs.write_file(lib, "function new_name() return 10 end\n")
  T.eq(#LspAnalyzer.diagnostics(page, page_uri), 1)
  -- and a file of its own: the open .lynl files next to it
  local solo = fs.mkdtemp("lyn-lsp-solo2")
  T.eq(session({
    open("file://" .. fs.join(solo, "lib.lynl"), "function shout(s) return s end\n"),
    open("file://" .. fs.join(solo, "app.lynl"), "function P()\n  return <p>{shout('a')}{whisper('b')}</p>\nend\n"),
  }), "lib.lynl  | app.lynl 2:whisper")
  T.eq(#HostCheck.diagnostics("x = whisper()\n", "x = whisper()\n", "/no/such/dir/app.lynl", { ["file:///no/such/dir/w.lynl"] = "function whisper() end\n" }), 0)
  fs.rm_rf(dir)
  fs.rm_rf(solo)
end)

T.test("LSP host check: Windows line endings, and columns in UTF-16 units", function()
  T.eq(session({ open("file:///nowhere/page.lynl", (BAD:gsub("\n", "\r\n"))) }), "page.lynl 4:nosuchvar")
  T.eq(session({ open("file:///nowhere/page.lynl", (CLEAN:gsub("\n", "\r\n"))) }), "page.lynl ")
  local plus = LspAnalyzer.diagnostics((CLEAN:gsub("tostring%(count%)", "tostring(count) +", 1):gsub("\n", "\r\n")), "file:///nowhere/p.lynl")
  T.eq(#plus, 1)
  T.eq(plus[1].range.start.line, 3)
  T.eq(plus[1].range.start.character, #'  local label = "Clicks: " .. tostring(count) ')
  -- (é is one unit and two bytes, the emoji two units and four bytes)
  local wide = BAD:gsub('"Clicks: "', '"é😀"')
  local d = LspAnalyzer.diagnostics(wide, "file:///nowhere/p.lynl")
  T.eq(#d, 1)
  local before = '  local label = "é😀" .. tostring('
  T.eq(d[1].range.start.character, #before - 3)
  T.eq(d[1].range["end"].character, #before - 3 + #"nosuchvar")
  local s = LspAnalyzer.diagnostics('function f()\n  local s = "é😀" +\n  return s\nend\n', "file:///nowhere/p.lynl")
  T.eq(s[1].range["end"].character, #'  local s = "é😀" +' - 3)
  T.eq(HostCheck.utf16("ab", 5), 5)
end)

T.test("LSP host check: a page Lyn rejects gives Lyn's error alone; untitled files; several names in order", function()
  local d = LspAnalyzer.diagnostics((BAD:gsub("</div>", "")), "file:///nowhere/p.lynl")
  T.eq(#d, 1)
  T.eq(d[1].source, "lynlua")
  T.contains(d[1].message, "Unclosed JSX element <div>")
  T.eq(#LspAnalyzer.diagnostics(BAD, "untitled:Untitled-1"), 1)
  local names = {}
  for _, x in ipairs(LspAnalyzer.diagnostics("function f()\n  return zeta + alpha, beta\nend\nfunction g() return gamma end\n", "file:///nowhere/p.lynl")) do
    names[#names + 1] = (x.range.start.line + 1) .. ":" .. x.message:match("'([^']+)'")
  end
  T.eq(table.concat(names, " "), "2:zeta 2:alpha 2:beta 4:gamma")
end)

T.test("LSP host check: reads in code Lyn wrote are not reported", function()
  -- (when the page can't be read as Lua for the scope check, the compiled Lua is: a name that the page has only in a
  -- comment, or not at all, on that line is Lyn's)
  T.eq(#HostCheck.diagnostics("local a = 1 -- missing_x\nlocal b = (\n", "local a = missing_x\nlocal b = missing_y\n", "/nowhere/p.lynl"), 0)
end)

T.test("LSP host check: a big page", function()
  local parts = { BAD }
  for i = 1, 2000 do parts[#parts + 1] = string.format("function helper_%d(x)\n  local y = x + %d\n  return y\nend\n", i, i) end
  parts[#parts + 1] = "function last()\n  return nosuch2\nend\n"
  local big = table.concat(parts)
  local started = os.clock()
  local d = LspAnalyzer.diagnostics(big, "file:///nowhere/big.lynl")
  T.eq(#d, 2)
  T.eq(d[1].range.start.line, 3)
  T.eq(d[2].range.start.line, select(2, big:gsub("\n", "")) - 2)
  T.ok(os.clock() - started < 20, "checked in " .. (os.clock() - started) .. "s")
end)

T.test("LSP host check: without jit.util only the syntax is checked, with one note", function()
  local saved_check, saved_util, saved_vmdef = package.loaded["lyn.lsp.host_check"], package.loaded["jit.util"], package.loaded["jit.vmdef"]
  local saved_preload, saved_stderr = package.preload["jit.util"], io.stderr
  package.loaded["lyn.lsp.host_check"], package.loaded["jit.util"] = nil, nil
  package.preload["jit.util"] = function() error("no jit.util here") end
  local notes = {}
  io.stderr = { write = function(_, s) notes[#notes + 1] = s end }
  local ok, err = pcall(function()
    local Fresh = require("lyn.lsp.host_check")
    T.eq(#Fresh.diagnostics(BAD, "local x = nosuchvar\n", "/nowhere/p.lynl"), 0)
    T.eq(#Fresh.diagnostics(BAD, "local x = nosuchvar\n", "/nowhere/p.lynl"), 0)
    T.eq(#Fresh.diagnostics("x = (\n", "x = (\n", "/nowhere/p.lynl"), 1)
  end)
  io.stderr = saved_stderr
  package.loaded["lyn.lsp.host_check"], package.loaded["jit.util"], package.loaded["jit.vmdef"] = saved_check, saved_util, saved_vmdef
  package.preload["jit.util"] = saved_preload
  T.ok(ok, tostring(err))
  T.eq(#notes, 1)
  T.contains(notes[1] or "", "undefined names are not checked")
end)
