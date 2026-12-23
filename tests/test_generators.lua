-- What `lynlua make...` and Studio's generators write: where, under which name, and what they refuse.
local T = require("harness")
local S = require("support")
local AppTester = require("lyn.testing.app_tester")
local Lyn = require("lyn")
local Scaffold = require("lyn.ui.scaffold")
local UiKit = require("lyn.ui.ui_kit")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local Db, Schema = Lyn.Db, Lyn.Schema

T.test("make: components go into the folders that are there, in either case, and never over a file", function()
  S.with_project({ ["ui/Components/Cart/Total.lynl"] = "function Total()\n  return <b>1</b>\nend\n", ["ui/Pages/index.lynl"] = "function HomePage()\n  return <p>x</p>\nend\n" },
    function(dir, project)
      for name, path in pairs({ ["cart/LineItem"] = "ui/Components/Cart/LineItem.lynl", ["Components/Badge"] = "ui/Components/Badge.lynl",
        ["pages/about us"] = "ui/Pages/AboutUs.lynl", ["new-folder/x_y"] = "ui/Components/new-folder/XY.lynl", ["\\cart\\Sum"] = "ui/Components/Cart/Sum.lynl" }) do
        local made = Scaffold.make_component(project, name)
        T.eq(made.path, dir .. "/" .. path, name .. ": " .. tostring(made.error))
        T.ok(fs.is_file(dir .. "/" .. path), path)
      end
      T.same(project:build().problems, {})
      T.contains(Scaffold.make_component(project, "Badge").error, "Component already exists")
      T.ok(Scaffold.make_component(project, "Badge", true).ok, "unless that is asked for")
      for name, why in pairs({ [""] = "Give the component a name", ["9"] = "Give the component a name", ["../x/Badge2"] = "'..' is not a valid name",
        ["a b/Badge2"] = "'a b' is not a valid name", ["\0/Badge2"] = "is not a valid name", ["/"] = "Give the component a name" }) do
        T.contains(Scaffold.make_component(project, name).error, why)
      end
      T.contains(Scaffold.make_component(project, nil).error, "Give the component a name")
      -- Not through a link, and what can't be written is said
      Lyn.ServerRegistry.reset()
      os.execute("ln -s '" .. dir .. "/elsewhere.lynl' '" .. dir .. "/ui/Components/Linked.lynl'")
      T.contains(Scaffold.make_component(project, "Linked", true).error, "is a symbolic link")
      T.eq(fs.exists(dir .. "/elsewhere.lynl"), false)
      fs.write_file(dir .. "/ui/Components/taken", "a file")
      T.contains(Scaffold.make_component(project, "taken/Inside").error, "Cannot create")
      fs.chmod(dir .. "/ui/Components/Cart", tonumber("555", 8))
      if not fs.write_file(dir .. "/ui/Components/Cart/probe", "") then -- (root writes anywhere)
        T.contains(Scaffold.make_component(project, "cart/New").error, "Cannot write")
      end
      fs.chmod(dir .. "/ui/Components/Cart", tonumber("755", 8))
    end)
end)

T.test("make:crud: a model of the app says what its table and fields are", function()
  S.with_project({ ["ui/pages/index.lynl"] = "function HomePage()\n  return <p>x</p>\nend\n",
    ["app/models/box.lua"] = [[
return Model.define("Box", {
  table = "storage_boxes",
  fillable = { "label", "weight", "sealed", "api_token", "note", "bad-name" },
  hidden = { "note" },
  casts = { weight = "float", sealed = "bool", label = "json" },
})
]], ["app/models/plain.lua"] = 'return Model.define("Plain")\n', ["app/models/broken.lua"] = "return (", ["app/models/none.lua"] = "return 5\n" },
    function(_, project)
      Db.connect("sqlite::memory:")
      Schema.create("storage_boxes", function(t) t:id(); t:string("label"); t:float("weight"):nullable(); t:boolean("sealed"):nullable(); t:string("api_token"):nullable() end)
      Schema.create("plains", function(t) t:id(); t:integer("n"); t:string("secret_word"):nullable() end)
      local made = Scaffold.generate_crud(project, { model = "Box" })
      T.same({ made.ok, made.error, made.table, made.route }, { true, nil, "storage_boxes", "/boxes" })
      T.same(made.fields, { { name = "label", type = "string", nullable = false }, { name = "weight", type = "float", nullable = false }, { name = "sealed", type = "bool", nullable = false } })
      local t = AppTester.new(Lyn.App.new(project))
      t:rpc("ui.pages.Boxes.save_box", { { label = "A", weight = "1.5", sealed = "yes", api_token = "x", id = 77 } }):assert_ok()
      T.same(Db.table("storage_boxes"):first(), { id = 1, label = "A", weight = 1.5, sealed = 1 }, "only the fields of the form")
      T.eq(t:rpc("ui.pages.Boxes.save_box", { { label = "" } }):json().errors.label ~= nil, true)
      T.eq(t:rpc("ui.pages.Boxes.save_box", { "junk" }).status, 422)
      -- Nothing fillable: the table's columns, without what looks like a secret
      T.same(Scaffold.generate_crud(project, { model = "Plain" }).fields, { { name = "n", type = "int", nullable = false } })
      -- Files that aren't models are none: a table of that name is meant, with a name and a status to begin with
      for _, name in ipairs({ "Broken", "None" }) do
        local new = Scaffold.generate_crud(project, { model = name })
        T.same({ new.ok, #new.fields, new.fields[2] and new.fields[2].name }, { true, 2, "status" }, tostring(new.error))
      end
      T.same(project:build().problems, {})
    end)
end)

T.test("make:crud: names of things", function()
  S.with_project({ ["ui/pages/index.lynl"] = "function HomePage()\n  return <p>x</p>\nend\n" }, function(_, project)
    Db.connect("sqlite::memory:")
    for given, route in pairs({ Company = "/companies", bus = "/buses", News = "/news", Dish = "/dishes", ["order item"] = "/order-items", Class = "/classes" }) do
      local made = Scaffold.generate_crud(project, { model = given })
      T.eq(made.route, route, given .. ": " .. tostring(made.error))
    end
    Db.statement('CREATE TABLE "order-lines" (id INTEGER PRIMARY KEY, n)')
    Db.statement("CREATE TABLE boxes (id INTEGER PRIMARY KEY, n INTEGER)")
    Db.statement("CREATE TABLE person (id INTEGER PRIMARY KEY, n INTEGER)")
    T.contains(Scaffold.generate_crud(project, { model = "order-lines" }).error, "its name may only have letters, digits and underscores")
    T.contains(project:display(Scaffold.generate_crud(project, { model = "boxes" }).path), "ui/pages/Boxes.lynl")
    T.eq(Scaffold.generate_crud(project, { model = "Person" }).table, "person", "a table that is there, not a second one")
    for _, bad in ipairs({ "9 lives", "!!", "\230\151\165", "</script>" }) do
      local refused = Scaffold.generate_crud(project, { model = bad })
      T.eq(refused.ok, bad == "</script>", bad .. ": " .. tostring(refused.error))
    end
    T.contains(Scaffold.generate_crud(project, { model = "X", fields = "a b:string" }).error, "Invalid field name")
    T.contains(Scaffold.generate_crud(project, { model = "X", fields = "a']:string" }).error, "Invalid field name")
    T.contains(Scaffold.generate_crud(project, {}).error, "Specify a model or table name")
  end)
  S.with_project({ ["lyn.json"] = '{ "pages": false }', ["ui/x.lynl"] = "function X()\n  return <p>x</p>\nend\n" }, function(_, project)
    T.contains(Scaffold.generate_crud(project, { model = "Thing" }).error, 'no pages folder ("pages": false in lyn.json)')
  end)
end)

T.test("make:crud: secrets and rights of a users table are neither sent nor saved", function()
  for _, virtual in ipairs({ false, true }) do S.with_project({ ["ui/pages/index.lynl"] = "function HomePage()\n  return <p>x</p>\nend\n" }, function(_, project)
    Db.connect("sqlite::memory:")
    Schema.create("users", function(t)
      t:id(); t:string("name"); t:string("email"):nullable(); t:string("password_hash"); t:string("role"); t:boolean("is_admin"):default(false)
      t:string("remember_token"):nullable(); t:text("permissions"):nullable(); t:string("otp_code"):nullable(); t:string("author"):nullable()
    end)
    Db.table("users"):insert({ name = "Ann", email = "ann@x.example", password_hash = "hash-of-ann", role = "boss", author = "Poe" })
    do
      local made = Scaffold.generate_crud(project, { model = "User", virtual = virtual, force = true })
      T.eq(made.error, nil)
      local names, prefix = {}, made.component:gsub("UsersPage$", "")
      for i, f in ipairs(made.fields) do names[i] = f.name end
      T.same(names, { "name", "email", "author" })
      T.contains(fs.read_file(made.path), "  -- The table wants these in a new row too, and the page leaves them out. Set them here: password_hash, role\n")
      local t = AppTester.new(Lyn.App.new(project))
      for _, body in ipairs({ t:get("/users"):assert_ok().body, t:rpc(prefix .. "list_users", { "", "id", "desc", 1, 15 }):assert_ok().body }) do
        T.contains(body, "ann@x.example")
        for _, kept in ipairs({ "hash-of-ann", "boss" }) do T.eq(body:find(kept, 1, true), nil, kept) end
      end
      t:rpc(prefix .. "save_user", { { name = "Ann L.", email = "ann@x.example", role = "admin", password_hash = "x", is_admin = 1 }, 1 }):assert_ok()
      local ann = Db.table("users"):where("id", 1):first()
      T.same({ ann.name, ann.role, ann.password_hash, tonumber(ann.is_admin) }, { "Ann L.", "boss", "hash-of-ann", 0 })
      T.contains(t:rpc(prefix .. "save_user", { { name = "Nobody" }, 99 }).body, "This row is gone")
    end
    -- Named, they are the developer's wish
    local asked = Scaffold.generate_crud(project, { model = "User", fields = "name,role", force = true })
    T.same({ asked.fields[2].name, (fs.read_file(asked.path):find("leaves them out", 1, true)) }, { "role" })
    -- Nothing else to show
    Schema.create("api_tokens", function(t) t:id(); t:string("token") end)
    T.contains(Scaffold.generate_crud(project, { model = "api_tokens" }).error, "hold secrets or rights by their names (token)")
  end) end
end)

T.test("a bundle is made only of the project's own source files", function()
  S.with_project({ ["ui/components/Badge.lynl"] = "function Badge()\n  return <b>x</b>\nend\n", ["app/boot.lua"] = "return function() end\n" }, function(dir, project)
    T.eq(UiKit.export_bundle(project, "ui/components/Badge.lynl").bundle.name, "Badge")
    for _, path in ipairs({ "app/boot.lua", "../x.lynl", "ui/components/None.lynl", dir .. "/lyn.json", "", "/etc/passwd" }) do
      T.contains(UiKit.export_bundle(project, path).error, "Only .lynl and .llua files inside configured project sources")
    end
    T.contains(UiKit.export_bundle(project, nil).error, "Only .lynl and .llua files")
  end)
end)

T.test("json: written for people to read, as the lock file and lyn.json are", function()
  T.eq(json.encode(json.row({ "b", "a" }, { a = 1, b = { x = true } }), { pretty = true }), '{\n  "b": {\n    "x": true\n  },\n  "a": 1\n}')
  T.eq(json.encode(json.row({}, {}), { pretty = true }), "{}")
  T.eq(json.encode({ json.object({}), json.array({}) }, { pretty = true }), "[\n  {},\n  []\n]")
end)
