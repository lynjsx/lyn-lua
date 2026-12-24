-- Studio's component graph (GET /_lyn/studio/api/graph): props with their @param types and defaults, what renders
-- what (tags inside {...} too), pages and layouts, client context() and server Context.* readers and writers, and a
-- file that doesn't parse reported in problems while the rest is still drawn.
local T = require("harness")
local Lyn = require("lyn")
local AppTester = require("lyn.testing.app_tester")
local Studio = require("lyn.dev.studio")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

local SH = { ["X-Lyn-Studio"] = "1", Origin = "http://localhost:8000", ["Sec-Fetch-Site"] = "same-origin" }

local function write(dir, files)
  for rel, content in pairs(files) do
    local path = fs.join(dir, rel)
    fs.mkdir_p(fs.dirname(path))
    fs.write_file(path, content)
  end
end

local function same(actual, expected, msg)
  T.eq(json.encode(actual), json.encode(expected), msg)
end

local function by_id(list)
  local out = {}
  for _, item in ipairs(list) do out[item.id] = item end
  return out
end

local CARD = [[
-- A card with a title
-- @param title string
-- @param count ?number = 0
-- @param tone string = "plain"
function Card(title, count, tone, children)
  local locale = Context.get("locale")
  return (
    <div class={"card " .. tone}>
      <h2>{title} ({count})</h2>
      {children}
    </div>
  )
end

function Unused()
  return <p>unused</p>
end
]]

local LAYOUT = [[
function Layout(children)
  local cart = context("cart", {})
  return (
    <main>
      <span>{#cart}</span>
      {children}
    </main>
  )
end
]]

local INDEX = [[
function Index()
  local cart = context("cart", {})
  local items = { "a", "b" }
  return (
    <section>
      <Card title="Cart" count={#cart}>
        <button onClick={function() cart = table_merge(cart, { 1 }) end}>Add</button>
      </Card>
      {table_map(items, function(i)
        return <Card key={i} title={i} />
      end)}
      <Missing />
    </section>
  )
end
]]

local BOOT = [[
local Context = require("lyn.runtime.context")
Context.define("locale", function() return "en" end)
]]

local function project_dir()
  local dir = fs.mkdtemp("lyn-graph-test")
  write(dir, {
    ["lyn.json"] = json.encode({ sources = { "ui" }, cache = ".lyn-cache", bootstrap = "bootstrap.lua" }),
    ["ui/components/card.lynl"] = CARD,
    ["ui/pages/Layout.lynl"] = LAYOUT,
    ["ui/pages/index.lynl"] = INDEX,
    ["bootstrap.lua"] = BOOT,
  })
  return dir
end

local function reset()
  Lyn.ComponentRegistry.reset(); Lyn.ServerRegistry.reset()
end

T.test("Component graph: props, renders, pages, layouts, client and server contexts", function()
  reset()
  local dir = project_dir()
  local proj = Lyn.Project.from_config(fs.join(dir, "lyn.json"))
  proj:refresh()
  local graph = proj:graph()
  same(graph.problems, json.array({}), "no problems")
  local comps = by_id(graph.components)
  local ids = {}
  for _, c in ipairs(graph.components) do ids[#ids + 1] = c.id end
  same(ids, { "ui.components.card.Card", "ui.components.card.Unused", "ui.pages.Layout.Layout", "ui.pages.index.Index" },
    "sorted by file, then line")

  local card = comps["ui.components.card.Card"]
  T.eq(card.kind, "component")
  T.eq(card.file, "ui/components/card.lynl")
  T.eq(card.line, 5)
  T.eq(card.route, json.null)
  same(card.props, {
    { name = "title", type = "string", required = true, default = json.null },
    { name = "count", type = "?number", required = false, default = "0" },
    { name = "tone", type = "string", required = false, default = '"plain"' },
    { name = "children", type = "", required = false, default = json.null },
  }, "props in declaration order, types and defaults as written")
  same(card.contexts, { { id = "server:locale", key = "locale", kind = "server", access = "read" } })
  same(card.renders, json.array({}))

  local index = comps["ui.pages.index.Index"]
  T.eq(index.kind, "page")
  T.eq(index.route, "/")
  same(index.layouts, { "ui.pages.Layout.Layout" })
  same(index.renders, {
    { component = "ui.components.card.Card", tag = "Card", props = { "title", "count", "children" }, line = 6 },
    { component = "ui.components.card.Card", tag = "Card", props = { "title" }, line = 10 },
    { component = json.null, tag = "Missing", props = json.array({}), line = 12 },
  }, "nested tags inside {...} count, unknown tags have no component")
  same(index.contexts, { { id = "client:cart", key = "cart", kind = "client", access = "write", variable = "cart" } },
    "a handler assigns to it")

  local layout = comps["ui.pages.Layout.Layout"]
  T.eq(layout.kind, "layout")
  T.eq(layout.contexts[1].access, "read")
  T.eq(comps["ui.components.card.Unused"].kind, "component")

  local ctx = by_id(graph.contexts)
  same({ graph.contexts[1].id, graph.contexts[2].id }, { "client:cart", "server:locale" })
  T.eq(#graph.contexts, 2)
  T.eq(ctx["client:cart"].default, "{}")
  same(ctx["client:cart"].writers, { "ui.pages.index.Index" })
  same(ctx["client:cart"].readers, { "ui.pages.Layout.Layout", "ui.pages.index.Index" })
  same(ctx["server:locale"].writers, { "bootstrap.lua" }, "bootstrap.lua defines it")
  same(ctx["server:locale"].readers, { "ui.components.card.Card" })

  -- A broken file is reported and the rest is still drawn
  write(dir, { ["ui/components/broken.lynl"] = "function Broken()\n  return <div>\nend\n" })
  proj:refresh()
  graph = proj:graph()
  T.eq(#graph.problems, 1, "one problem")
  T.eq(graph.problems[1].file, "ui/components/broken.lynl")
  T.ok(graph.problems[1].line >= 1, "with its line")
  T.eq(#graph.components, 4, "the other components are still drawn")
  fs.rm_rf(dir)
end)

T.test("Studio: Components tab, the shared graph view, and the graph endpoint", function()
  reset()
  local dir = project_dir()
  local app = Lyn.App.new(Lyn.Project.from_config(fs.join(dir, "lyn.json"))):hot()
  local t = AppTester.new(app)
  local page = t:get("/_lyn/studio"):assert_ok()
  page:assert_see('data-tab="graph"')
  page:assert_see("window.LynGraph = { mount, layout };")
  page:assert_see("async function renderGraph()")
  local res = t:get("/_lyn/studio/api/graph", SH):assert_ok()
  local data = json.decode(res.body)
  T.eq(#data.components, 4)
  T.eq(#data.contexts, 2)
  T.eq(#data.problems, 0)
  -- The same guards as every Studio action
  t:get("/_lyn/studio/api/graph", { Host = "evil.example" }):assert_status(403)

  -- The view is the file every Lyn port carries, inlined as it is
  local js = assert(fs.read_file(T.root .. "/lua/lyn/dev/ui/studio-graph.js"))
  T.ok(page.body:find(js, 1, true) ~= nil, "studio-graph.js inlined unchanged")
  fs.rm_rf(dir)
end)
