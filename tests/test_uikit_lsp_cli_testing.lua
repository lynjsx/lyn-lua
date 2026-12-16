-- Exhaustive tests for ui/*, lsp/*, cli/application, and testing/{app_tester,test_response,browser_session}.
local T = require("harness")
local Lyn = require("lyn")
local UiKit = require("lyn.ui.ui_kit")
local Scaffold = require("lyn.ui.scaffold")
local LspAnalyzer = require("lyn.lsp.analyzer")
local LspServer = require("lyn.lsp.server")
local Cli = require("lyn.cli.application")
local BrowserSession = require("lyn.testing.browser_session")
local fs = require("lyn.util.fs")

T.test("UiKit catalog, add, export/install bundle, and Scaffold presets", function()
  local dir = fs.mkdtemp("lyn-ui-test")
  Scaffold.scaffold_app(dir, { preset = "api" })
  local proj = Lyn.Project.from_config(fs.join(dir, "lyn.json"))
  T.eq(#UiKit.catalog(proj), 4)
  T.ok(UiKit.add(proj, "DataTable").ok)
  T.ok(not UiKit.add(proj, "DataTable", false).ok) -- already exists
  T.ok(UiKit.add(proj, "VirtualList", true).ok)
  T.ok(UiKit.add(proj, "CrudPanel", true).ok)
  T.ok(not UiKit.add(proj, "UnknownComp").ok)
  T.ok(Scaffold.make_component(proj, "AlertBox").ok)
  T.ok(Scaffold.make_model(proj, "Invoice").ok)
  T.ok(Scaffold.make_migration(proj, "create_invoices").ok)
  T.ok(Scaffold.generate_crud(proj, { model = "Invoice", fields = "title:string,amount:float", auth = true }).ok)

  -- Compile all added UI kit components & generated CRUD page to ensure zero syntax/JSX bugs!
  proj:refresh()
  T.eq(#proj:problems(), 0)
  fs.rm_rf(dir)
end)

T.test("LSP 3.17 Analyzer & JSON-RPC Server (initialize, diagnostics, completion, hover, definition, symbols, shutdown)", function()
  local valid_src = "-- @route('/')\nfunction HelloPage()\n  local c = context('x', 1)\n  return <div>{trim('hi')}</div>\nend\n"
  local bad_src = "function Bad() return <div onclick={x}></div> end"

  T.eq(#LspAnalyzer.diagnostics(valid_src, "a.lynlua"), 0)
  T.eq(#LspAnalyzer.diagnostics(bad_src, "b.lynlua"), 1)
  T.eq(LspAnalyzer.document_symbols(valid_src, "a.lynlua")[1].name, "HelloPage")
  T.ok(LspAnalyzer.hover(valid_src, 2, 13) ~= nil) -- hover on `context`
  T.ok(LspAnalyzer.hover(valid_src, 3, 16) ~= nil) -- hover on `trim`
  T.ok(#LspAnalyzer.completions("<d", 0, 2, { ["a.lynlua"] = valid_src }) > 5)
  T.ok(#LspAnalyzer.completions("-- @r", 0, 5, {}) >= 1)
  T.ok(#LspAnalyzer.completions("con", 0, 3, {}) >= 1)
  local def = LspAnalyzer.definition("HelloPage()", "b.lynlua", 0, 2, { ["a.lynlua"] = valid_src })
  T.ok(def ~= nil and def.uri == "a.lynlua")

  local frames = {}
  local srv = LspServer.new({ write_fn = function(s) frames[#frames + 1] = s end })
  local stream = table.concat({
    LspServer.encode_frame({ jsonrpc = "2.0", id = 1, method = "initialize", params = {} }),
    LspServer.encode_frame({ jsonrpc = "2.0", method = "initialized", params = {} }),
    LspServer.encode_frame({ jsonrpc = "2.0", method = "textDocument/didOpen", params = { textDocument = { uri = "file:///a.lynlua", text = valid_src } } }),
    LspServer.encode_frame({ jsonrpc = "2.0", method = "textDocument/didChange", params = { textDocument = { uri = "file:///a.lynlua" }, contentChanges = { { text = bad_src } } } }),
    LspServer.encode_frame({ jsonrpc = "2.0", method = "textDocument/didSave", params = { textDocument = { uri = "file:///a.lynlua" }, text = valid_src } }),
    LspServer.encode_frame({ jsonrpc = "2.0", id = 2, method = "textDocument/completion", params = { textDocument = { uri = "file:///a.lynlua" }, position = { line = 0, character = 1 } } }),
    LspServer.encode_frame({ jsonrpc = "2.0", id = 3, method = "textDocument/hover", params = { textDocument = { uri = "file:///a.lynlua" }, position = { line = 2, character = 13 } } }),
    LspServer.encode_frame({ jsonrpc = "2.0", id = 4, method = "textDocument/definition", params = { textDocument = { uri = "file:///a.lynlua" }, position = { line = 1, character = 10 } } }),
    LspServer.encode_frame({ jsonrpc = "2.0", id = 5, method = "textDocument/documentSymbol", params = { textDocument = { uri = "file:///a.lynlua" } } }),
    LspServer.encode_frame({ jsonrpc = "2.0", id = 6, method = "unknown/method", params = {} }),
    LspServer.encode_frame({ jsonrpc = "2.0", method = "textDocument/didClose", params = { textDocument = { uri = "file:///a.lynlua" } } }),
    LspServer.encode_frame({ jsonrpc = "2.0", id = 7, method = "shutdown", params = {} }),
    LspServer.encode_frame({ jsonrpc = "2.0", method = "exit", params = {} }),
  })
  srv:feed(stream)
  T.ok(srv.shutdown_requested and srv.exited)
  T.ok(#frames >= 10)
end)

T.test("CLI Application all commands (new, compile, build, check, list, clear, make*, ui*, migrate*, queue*, schedule*, split, keygen, hmr)", function()
  Lyn.Db.reset(); Lyn.Queue.reset(); Lyn.Schedule.reset()
  local dir = fs.mkdtemp("lyn-cli-test")
  local logs = {}
  local cli = Cli.new({ cwd = dir, out = function(s) logs[#logs + 1] = tostring(s) end, err = function(s) logs[#logs + 1] = "ERR:" .. tostring(s) end })

  T.eq(cli:run({ "help" }), 0)
  T.eq(cli:run({ "version" }), 0)
  T.eq(cli:run({ "service:keygen" }), 0)
  T.eq(cli:run({ "new", "demo", "--saas" }), 0)

  local app_dir = fs.join(dir, "demo")
  local cli2 = Cli.new({ cwd = app_dir, out = function(s) logs[#logs + 1] = tostring(s) end, err = function(s) logs[#logs + 1] = "ERR:" .. tostring(s) end })
  T.eq(cli2:run({ "compile", "ui/pages/index.lynlua" }), 0)
  T.eq(cli2:run({ "build" }), 0)
  T.eq(cli2:run({ "check" }), 0)
  T.eq(cli2:run({ "list" }), 0)
  T.eq(cli2:run({ "make", "HeroBanner" }), 0)
  T.eq(cli2:run({ "make:model", "Product" }), 0)
  T.eq(cli2:run({ "make:migration", "add_products" }), 0)
  T.eq(cli2:run({ "make:crud", "Product", "--fields=name:string" }), 0)
  T.eq(cli2:run({ "ui:list" }), 0)
  T.eq(cli2:run({ "ui:add", "Pagination" }), 0)
  T.eq(cli2:run({ "ui:export", "ui/components/Pagination.lynlua" }), 0)
  T.eq(cli2:run({ "migrate" }), 0)
  T.eq(cli2:run({ "migrate:status" }), 0)
  T.eq(cli2:run({ "migrate:rollback" }), 0)
  T.eq(cli2:run({ "migrate" }), 0)
  T.eq(cli2:run({ "queue:status" }), 0)
  T.eq(cli2:run({ "queue:work" }), 0)
  T.eq(cli2:run({ "queue:failed" }), 0)
  T.eq(cli2:run({ "queue:retry", "--all" }), 0)
  T.eq(cli2:run({ "schedule:list" }), 0)
  T.eq(cli2:run({ "schedule:run" }), 0)
  T.eq(cli2:run({ "split:plan" }), 0)
  T.eq(cli2:run({ "hmr" }), 0)
  T.eq(cli2:run({ "clear" }), 0)
  T.eq(cli2:run({ "no-such-cmd" }), 1)

  -- BrowserSession E2E via Node fake-DOM
  local proj = Lyn.Project.from_config(fs.join(app_dir, "lyn.json"))
  local app = Lyn.App.new(proj)
  local bs = BrowserSession.new(app)
  local ok, info = bs:visit_and_run("/", [[
    const btn = $('button');
    assert.ok(btn, 'Button must exist');
    assert.match(btn.textContent, /Clicked 0 times/);
    btn.dispatchEvent({ type: 'click' });
    await settle();
    assert.match(btn.textContent, /Clicked 1 times/);
  ]])
  T.ok(ok, "BrowserSession E2E failed: " .. tostring(info))

  Lyn.Db.reset()
  fs.rm_rf(dir)
end)
