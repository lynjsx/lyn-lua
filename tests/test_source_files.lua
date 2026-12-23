-- The two names of source files: Card.lynl and Card.llua, side by side in one project, and which one is written.
local T = require("harness")
local S = require("support")
local Sockets = require("sockets")
local Lyn = require("lyn")
local AppTester = require("lyn.testing.app_tester")
local Hmr = require("lyn.dev.hmr")
local LspAnalyzer = require("lyn.lsp.analyzer")
local RemoteRegistry = require("lyn.ui.remote_registry")
local Scaffold = require("lyn.ui.scaffold")
local SourceFile = require("lyn.compiler.source_file")
local UiKit = require("lyn.ui.ui_kit")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

local FILES = {
  ["ui/pages/Layout.llua"] = "function Layout(children)\n  return <main id=\"own\">{children}</main>\nend\n",
  ["ui/pages/index.lynl"] = "function HomePage()\n  return <div><Fresh text=\"from lynl\"/></div>\nend\n",
  ["ui/pages/blog/Post.llua"] = "function PostPage(slug)\n  return <div><Older text={shout(slug)}/></div>\nend\n",
  ["ui/pages/NotFound.llua"] = "function NotFoundPage()\n  return <p>nothing here</p>\nend\n",
  ["ui/pages/broken.llua"] = "function BrokenPage()\n  local x = nil\n  return <p>{x.name}</p>\nend\n",
  ["ui/components/Fresh.llua"] = "function Fresh(text)\n  return <b>Fresh: {text}</b>\nend\n",
  ["ui/components/Older.lynl"] = "function Older(text)\n  return <b>Older: {text}</b>\nend\n",
  ["ui/api/words.llua"] = "function shout(s)\n  return s:upper()\nend\n\n-- @route('GET', '/api/words')\nfunction api_words()\n  return { ok = true }\nend\n",
  -- No sources
  ["ui/components/Card.llua.txt"] = "not Lua (", ["ui/components/.llua"] = "not Lua (", ["ui/components/Card.llua~"] = "not Lua (", ["ui/components/llua"] = "not Lua (",
}

local function problems_of(project)
  local out = {}
  for _, p in ipairs(project:check()) do out[#out + 1] = tostring(p) end
  return table.concat(out, "\n")
end

T.test("names of source files", function()
  for path, name in pairs({ ["a/b/Card.lynl"] = "Card", ["Card.llua"] = "Card", ["a.b/x.y.llua"] = "x.y", ["ui\\Card.llua"] = "ui\\Card" }) do
    T.same({ SourceFile.is(path), path:find("\\") and name or SourceFile.name(path) }, { true, name }, path)
  end
  for _, path in ipairs({ "Card.lua", "Card.lyn", "Card.llua.txt", ".llua", "a/.lynl", "Card.llua~", "llua", "Card.xllua", "a.llua/b", "" }) do
    T.same({ SourceFile.is(path), SourceFile.without_extension(path) }, { false, path }, path)
  end
  T.same({ SourceFile.extension("x.LLUA"), SourceFile.extension("x.lua"), SourceFile.name("a/b.txt") }, { "llua", nil, "b.txt" })
end)

T.test("a project with files of both: pages, a layout, components, functions, errors", function()
  S.with_app(FILES, function(t, app, dir)
    T.eq(problems_of(app.project), "")
    T.eq(#app.project:files(), 8)
    T.contains(t:get("/"):assert_ok().body, '<b>Fresh: from lynl</b>')
    T.contains(t:get("/").body, '<main id="own">')
    T.contains(t:get("/blog/post/hi"):assert_ok().body, "Older: HI")
    t:get("/api/words"):assert_ok()
    local missing = t:get("/nowhere")
    T.same({ missing.status, missing.body:find("nothing here", 1, true) ~= nil }, { 404, true })
    local broken = t:get("/broken")
    T.eq(broken.status, 500)
    T.contains(broken.body, "ui/pages/broken.llua:3", "an error names the file as it is called")
    -- Compiled names: none is shared, and a rename leaves nothing of the old file
    local compiled = dir .. "/.lyn-cache/compiled"
    local before = #fs.list_dir(compiled)
    T.eq(before, 8)
    os.rename(dir .. "/ui/components/Older.lynl", dir .. "/ui/components/Older.llua")
    T.contains(t:get("/blog/post/hi"):assert_ok().body, "Older: HI", "nothing else changes")
    T.eq(#fs.list_dir(compiled), before)
    for _, name in ipairs(fs.list_dir(compiled)) do T.ok(not name:find("Older") or name:find("^ui_components_Older%.llua%."), name) end
  end)
end)

T.test("one thing in two files is an error that names both", function()
  S.with_project({ ["ui/pages/index.lynl"] = "function HomePage()\n  return <Card/>\nend\n",
    ["ui/components/Card.lynl"] = "function Card()\n  return <b>1</b>\nend\n", ["ui/components/Card.llua"] = "function Card()\n  return <b>2</b>\nend\n",
    -- (whatever the components in them are called)
    ["ui/pages/Layout.lynl"] = "function Layout(children)\n  return <main>{children}</main>\nend\n",
    ["ui/pages/Layout.llua"] = "function Frame(children)\n  return <main>{children}</main>\nend\n",
    ["ui/pages/shop/NotFound.lynl"] = "function NoSuchThing()\n  return <p>a</p>\nend\n", ["ui/pages/shop/not_found.llua"] = "function Nowhere()\n  return <p>b</p>\nend\n",
    ["ui/pages/about.lynl"] = "function AboutPage()\n  return <p>a</p>\nend\n", ["ui/pages/about.llua"] = "function AboutUsPage()\n  return <p>b</p>\nend\n",
  }, function(_, project)
    local said = problems_of(project)
    T.contains(said, "Two components are called Card: ui/components/Card.llua:1 and ui/components/Card.lynl:1")
    T.contains(said, "Two layouts are in ui/pages: ui/pages/Layout.llua and ui/pages/Layout.lynl. A folder has one")
    T.contains(said, "Two 404 pages are in ui/pages/shop: ui/pages/shop/NotFound.lynl and ui/pages/shop/not_found.llua")
    T.contains(said, "/about has two answers")
  end)
end)

T.test('"extension" in lyn.json: what the generators write, and Studio says', function()
  local page = { ["ui/pages/index.lynl"] = "function HomePage()\n  return <p>x</p>\nend\n" }
  local function with(setting, fn)
    local files = { ["lyn.json"] = '{ "name": "Ext"' .. setting .. " }" }
    for k, v in pairs(page) do files[k] = v end
    S.with_project(files, fn)
  end
  with("", function(_, project) T.same({ project.extension, problems_of(project) }, { "lynl", "" }) end)
  for _, wrong in ipairs({ '"lua"', '".llua"', '"LLUA"', '""', "5", '["llua"]' }) do
    with(', "extension": ' .. wrong, function(_, project)
      T.same({ project.extension, problems_of(project):find('"extension" is "lynl" or "llua"', 1, true) ~= nil }, { "lynl", true }, wrong)
    end)
  end
  with(', "extension": "llua"', function(dir, project)
    T.eq(project.extension, "llua")
    local ui = dir .. "/ui"
    T.eq(Scaffold.make_component(project, "Badge").path, ui .. "/components/Badge.llua")
    T.contains(Scaffold.make_component(project, "Badge").error, "Badge.llua")
    T.eq(UiKit.add(project, "DataTable").path, ui .. "/components/DataTable.llua")
    T.eq(UiKit.catalog(project)[1].installed, true)
    Lyn.Db.connect("sqlite::memory:")
    local made = Scaffold.generate_crud(project, { model = "Gadget", fields = "name:string" })
    T.same({ made.path, made.route }, { ui .. "/pages/Gadgets.llua", "/gadgets" })
    local bundle = UiKit.export_bundle(project, "ui/components/Badge.llua").bundle
    T.eq(bundle.name, "Badge")
    bundle.name, bundle.source = "Chip", bundle.source:gsub("Badge", "Chip")
    T.eq(UiKit.install_bundle(project, bundle).path, ui .. "/components/Chip.llua")
    T.eq(problems_of(project), "")
    -- What is there under the other name is refused, or replaced where it is: never a second file beside it
    os.rename(ui .. "/components/Chip.llua", ui .. "/components/Chip.lynl")
    os.rename(ui .. "/components/Badge.llua", ui .. "/components/Badge.lynl")
    os.rename(ui .. "/pages/Gadgets.llua", ui .. "/pages/Gadgets.lynl")
    for what, write in pairs({
      ["components/Chip.lynl"] = function(force) return UiKit.install_bundle(project, bundle, force) end,
      ["components/Badge.lynl"] = function(force) return Scaffold.make_component(project, "Badge", force) end,
      ["pages/Gadgets.lynl"] = function(force) return Scaffold.generate_crud(project, { model = "Gadget", fields = "name:string", force = force }) end,
    }) do
      T.contains(write(false).error, what)
      local done = write(true)
      T.same({ done.error, done.path }, { nil, ui .. "/" .. what })
    end
    local app = Lyn.App.new(project)
    app:hot()
    T.eq(S.studio(AppTester.new(app), "overview"):json().framework.fileExt, ".llua")
    T.eq(S.admin(AppTester.new(app), "schema"):json().framework.fileExt, ".llua")
    local export = S.studio(AppTester.new(app), "ui/export", { file = "ui/components/DataTable.llua" })
    T.eq(export:assert_ok():json().bundle.name, "DataTable")
    T.contains(S.studio(AppTester.new(app), "ui/export", { file = "app/x.lua" }):json().error, ".lynl or .llua")
  end)
end)

T.test("components from a repository: either extension there, the project's here, and a lock file that follows a rename", function()
  local sha = ("a1b2c3d4"):rep(5)
  local remote = { ["components/Chip.llua"] = "function Chip()\n  return <b>chip</b>\nend\n", ["demos/Chip.llua"] = "function Demo()\n  return <Chip/>\nend\n",
    ["components/Tag.lynl"] = "function Tag()\n  return <b>tag</b>\nend\n" }
  RemoteRegistry.use_fetcher(function(url)
    if url:find("/commits/", 1, true) then return { status = 200, body = json.encode({ sha = sha }) } end
    local path = url:match("^https://raw%.githubusercontent%.com/[^/]+/[^/]+/%x+/(.+)$")
    if path == "registry.json" then
      return { status = 200, body = json.encode({ components = { { name = "Chip", file = "components/Chip.llua", demo = "demos/Chip.llua" }, { name = "Tag", file = "components/Tag.lynl" } } }) }
    end
    return { status = remote[path] and 200 or 404, body = remote[path] or "" }
  end)
  local ok, err = pcall(S.with_project, { ["lyn.json"] = '{ "extension": "llua" }', ["ui/pages/index.lynl"] = "function HomePage()\n  return <p>x</p>\nend\n" }, function(dir, project)
    local items = RemoteRegistry.list(project, "someone/components", "main").items
    T.same({ #items, items[1].file, items[1].demo }, { 2, "components/Chip.llua", "demos/Chip.llua" })
    T.eq(RemoteRegistry.install(project, { repo = "someone/components", file = "components/Tag.lynl" }).path, dir .. "/ui/components/Tag.llua")
    T.eq(RemoteRegistry.install(project, { repo = "someone/components", file = "components/Chip.llua" }).path, dir .. "/ui/components/Chip.llua")
    T.err(function() RemoteRegistry.install(project, { repo = "someone/components", file = "components/Tag.llua.txt" }) end, "Only .lynl, .llua or .lyn-ui.json")
    T.same(RemoteRegistry.verify_lock(project), {})
    os.rename(dir .. "/ui/components/Tag.llua", dir .. "/ui/components/Tag.lynl")
    T.same(RemoteRegistry.verify_lock(project), {})
    RemoteRegistry.install(project, { repo = "someone/components", file = "components/Tag.lynl", force = true })
    local lock = json.decode(fs.read_file(dir .. "/lyn-ui.lock.json")).components
    T.same({ lock["ui/components/Tag.lynl"] ~= nil, lock["ui/components/Tag.llua"] }, { true, nil }, "one entry for the file")
    fs.write_file(dir .. "/ui/components/Tag.lynl", "changed")
    fs.remove(dir .. "/ui/components/Chip.llua")
    T.same(RemoteRegistry.verify_lock(project), { ["ui/components/Tag.lynl"] = "modified", ["ui/components/Chip.llua"] = "missing" })
  end)
  RemoteRegistry.use_fetcher(nil)
  if not ok then error(err, 0) end
end)

T.test("hot reloading and the editor know both", function()
  S.with_project({ ["ui/pages/index.lynl"] = "function HomePage()\n  return <Tag/>\nend\n", ["ui/components/Tag.llua"] = "function Tag()\n  return <b>{helper_here()}</b>\nend\n",
    ["ui/api/a.llua"] = "function helper_here()\n  return 1\nend\n" }, function(dir, project)
    local hmr = Hmr.new(project)
    local before = hmr:fingerprint().code
    fs.write_file(dir .. "/ui/components/Tag.llua~", "x")
    T.eq(hmr:fingerprint().code, before, "not a source")
    fs.write_file(dir .. "/ui/components/Tag.llua", "function Tag()\n  return <b>2 {helper_here()}</b>\nend\n")
    local saved = hmr:fingerprint().code
    T.ok(saved ~= before, "a save is seen")
    fs.write_file(dir .. "/ui/components/Extra.llua", "function Extra()\n  return <b>3</b>\nend\n")
    T.ok(hmr:fingerprint().code ~= saved, "a new file is seen")
    -- Names of the other files are known in either, and mistakes shown
    local page = "file://" .. dir .. "/ui/pages/other.llua"
    T.same(LspAnalyzer.diagnostics("function Other()\n  return <p>{helper_here()}</p>\nend\n", page), {})
    T.eq(#LspAnalyzer.diagnostics("function Other()\n  return <p>{helper_her()}</p>\nend\n", page), 1)
    T.ok(#LspAnalyzer.diagnostics("function Other()\n  return <p>\nend\n", page) > 0)
  end)
end)

T.test("lynlua new --ext=llua, and the commands in such an app", function()
  local root = fs.mkdtemp("lyn-ext")
  local function lynlua(dir, ...)
    local run = Sockets.lynlua(dir, { ... })
    local code = run.wait(60)
    local said = run.output()
    run.stop()
    return code, said
  end
  for _, wrong in ipairs({ "--ext=lua", "--ext", "--ext=" }) do
    local code, said = lynlua(root, "new", "wrong", wrong)
    T.eq(code, 1, wrong)
    T.contains(said, "Unknown extension '", wrong)
    T.eq(fs.exists(root .. "/wrong"), false, "nothing is written")
  end
  for _, preset in ipairs({ "default", "minimal", "api", "saas" }) do
    local app = root .. "/" .. preset
    T.eq(lynlua(root, "new", preset, "--preset=" .. preset, "--ext=llua"), 0)
    local own = 0
    for _, file in ipairs(fs.walk(app)) do
      T.ok(not file:find("%.lynl$"), file)
      own = own + (file:find("%.llua$") and 1 or 0)
    end
    T.ok(own > 0, preset)
    T.eq(json.decode(fs.read_file(app .. "/lyn.json")).extension, "llua")
    T.eq(lynlua(app, "check"), 0, preset)
    T.eq(lynlua(app, "test"), 0, preset)
  end
  T.contains(fs.read_file(root .. "/minimal/ui/pages/index.llua"), "ui/pages/index.llua", "the page says which file it is")
  local app = root .. "/default"
  T.contains(select(2, lynlua(app, "make", "Shop/Basket")), "ui/components/Shop/Basket.llua")
  T.contains(select(2, lynlua(app, "ui:add", "DataTable")), "DataTable.llua")
  T.eq(lynlua(app, "build", "--out=" .. root .. "/dist"), 0)
  T.ok(fs.is_file(root .. "/dist/app/ui/pages/index.llua"))
  fs.rm_rf(root)
end)
