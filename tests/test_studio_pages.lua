-- Studio's and the Admin Console's pages (lua/lyn/dev/ui), used as a person does. The cases are in tests/js/pages: they
-- run the pages with what this port really answers about an app that has something in every section, and about ones that
-- have nothing. All of them run in the small DOM of dom.js; those of activity.js once more in jsdom
-- (`npm ci --ignore-scripts`), which reads and writes HTML as browsers do. Without Node only the answers are looked at.
local T = require("harness")
local S = require("support")
local Admin = require("lyn.admin.admin")
local ActivityStore = require("lyn.dev.activity_store")
local Lyn = require("lyn")
local Process = require("lyn.util.process")
local RemoteRegistry = require("lyn.ui.remote_registry")
local Transports = require("lyn.mail.transports")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local Cache, Db, Live, Mailer, Mesh, Permissions, Queue, Schedule =
  Lyn.Cache, Lyn.Db, Lyn.Live, Lyn.Mailer, Lyn.Mesh, Lyn.Permissions, Lyn.Queue, Lyn.Schedule

local COMMIT = ("a1b2c3d4"):rep(5)
local LIBRARY = "components/Feedback/StatusBadge/"
local REMOTE = "repo=" .. RemoteRegistry.DEFAULT_REPO
local PAGES = T.root .. "/tests/js/pages"
local UI = T.root .. "/lua/lyn/dev/ui"

local FILES = {
  ["lyn.json"] = '{ "name": "Shop", "migrations": "database/migrations" }',
  [".env"] = "APP_NAME=Shop\nAPP_KEY=0123456789abcdef0123456789abcdef\n",
  ["ui/pages/Layout.lynl"] = [[
function Layout(children)
  local cart = context("cart", {})
  return <main><span>{#cart}</span>{children}</main>
end
]],
  ["ui/pages/index.lynl"] = [[
-- @auth("admin")
-- @admin(group="Cards", type="action", title="Save a card", confirm="Sure?", danger=true)
-- @param title string
-- @param copies int = 1
function save_card(title, copies)
  return title:rep(copies)
end

function HomePage()
  local cart = context("cart", {})
  local left = state(1)
  return (
    <section>
      <Card title="Cart" count={#cart}>
        <button type="button" onClick={function() save_card("x", 1) left = left - 1 end}>Add {left}</button>
      </Card>
    </section>
  )
end
]],
  ["ui/components/Card.lynl"] = [[
-- @param title string
-- @param count int = 0
function Card(title, count, children)
  return <div permission="cards.view"><h2>{title}</h2>{children}</div>
end
]],
  ["ui/api/cards.lynl"] = [[
-- @admin(group="Cards", type="table", title="All cards", columns={"title", "n"}, fields={status={label="Status", type="select", options={open="Open", done="Done"}, help="Which ones", placeholder="any"}})
-- @route("GET", "/api/cards")
-- @auth
-- @param status string = "open"
-- @param page int = 1
function cards(status, page)
  return { items = { { id = 1, title = "One", n = 5 }, { id = 2, title = "Two", n = 7 } } }
end

-- @admin(group="Cards", type="import", title="Import cards", columns={"title", "n"})
-- @route("POST", "/api/cards/import")
-- @param file UploadedFile
-- @param dry_run bool = false
function import_cards(file, dry_run)
  return { imported = 0 }
end

-- @admin(group="Reports", type="stats", title="Numbers", icon="chart", group_order=3)
function card_numbers()
  return { cards = 2, open = true }
end
]],
  ["database/migrations/2026_01_01_000001_create_notes.sql"] = "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT);\n-- down\nDROP TABLE notes;\n",
}

-- What GitHub has: a library with one component, its demo, docs and picture
local LIBRARY_FILES = {
  ["/registry.json"] = json.encode({ components = { { name = "StatusBadge", version = "1.1.0", category = "Feedback", author = "Jane Dev",
    website = "https://janedev.example", contributedAt = "2026-12-10", description = "A small pill", tags = { "badge", "status" },
    file = LIBRARY .. "component/StatusBadge.lynl", demo = LIBRARY .. "demo/Demo.lynl", docs = LIBRARY .. "docs/README.md",
    faq = LIBRARY .. "faq/FAQ.md", image = LIBRARY .. "preview.png" } } }),
  ["/component/StatusBadge.lynl"] = "-- @param label string\nfunction StatusBadge(label)\n  return <span>{label}</span>\nend\n",
  ["/demo/Demo.lynl"] = 'function Demo()\n  return <StatusBadge label="Online" />\nend\n',
  ["/docs/README.md"] = "# StatusBadge\n\nA **pill**.\n",
  ["/faq/FAQ.md"] = "## Why?\n\nBecause.\n",
}

local function github(url)
  if str.starts_with(url, "https://api.github.com/repos/") then return { status = 200, body = json.encode({ sha = COMMIT }) } end
  for ending, body in pairs(LIBRARY_FILES) do
    if str.ends_with(url, ending) then return { status = 200, body = body } end
  end
  return { status = 404, body = "Not Found" }
end

local function data(answer, action)
  T.same(answer.status, 200, action .. ": " .. answer.body:sub(1, 300))
  return json.raw(answer.body) -- (as it was sent: {} and [] are different answers, and keys have an order)
end

-- Every answer the pages read, by the address they ask (without the API's prefix), as JSON
local function answers()
  local text
  S.with_app(FILES, function(t, app, dir)
    Lyn.Env.load(dir .. "/.env")
    RemoteRegistry.use_fetcher(github)
    Db.connect("sqlite::memory:")
    Db.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role TEXT, password_hash TEXT)")
    for i, user in ipairs({ { "Ada", "admin" }, { "Bob", "editor" }, { "Cy", "viewer" } }) do
      Db.execute("INSERT INTO users VALUES (?, ?, ?, ?, 'x')", { i, user[1], user[1]:lower() .. "@example.com", user[2] })
    end
    Mesh.register("billing", "http://127.0.0.1:9/rpc")
    Lyn.Context.define("locale", function() return "en" end)
    Admin.group("Cards", { icon = "tasks", order = 1, description = "Every card" })
    Admin.register("rebuild", function() return { ok = true } end, { group = "Maintenance", title = "Rebuild the index" })
    Cache.put("cards.all", { 1, 2 }, 60)
    Cache.put("cards.kept", { 1 })
    app:use(function(_, next) return next() end)

    -- A job that waits, one that failed, one that says how far it is
    Queue.register("fails", function() error("No paper") end)
    Queue.register("counts", function(_, job) job.progress(50, "Half") end)
    Queue.dispatch("fails", { n = 1 }, { max_attempts = 1 })
    Queue.dispatch("counts", { n = 2 })
    for _ = 1, 2 do Queue.work_next() end
    Queue.dispatch("waits", { n = 3 }, { delay = 3600 })

    Permissions.save_custom("cards.print", { label = "Print cards", category = "Cards", description = "On paper" })
    local role = Permissions.save_role({ name = "Editors", description = "Who edit", permissions = { "cards.view", "cards.print" } })
    Permissions.save_group({ name = "Desk", description = "The desk", role_ids = { role }, member_ids = { "2" } })

    -- Events, tasks that ran, failed and can't run, and mail of every kind
    Db.execute("DELETE FROM _lyn_live_events") -- (the jobs told theirs)
    Live.channel("orders", true)
    Live.channel("orders:{id}", true)
    Live.publish("orders", { id = 1, note = "</script>" })
    Live.publish("job:17", "finished")
    local store = ActivityStore.new(app.project:cache_path())
    ActivityStore.keep_in(app.project:cache_path())
    Mailer.watch(ActivityStore.note_mail)
    Schedule.watch(ActivityStore.note_run)
    store:renew()
    Schedule.call("clean-up", function() end):daily("03:00"):describe("Old <files> go"):timezone("Asia/Tokyo")
    Schedule.call("report", function() error("No space left") end):cron("0 0 31 2 *")
    Schedule.call("odd", function() end).expression = "not a cron" -- (cron() refuses it)
    for i = 1, 2 do Schedule.run_task(i) end
    Mailer.use_transport(Transports.ArrayTransport.new())
    Mailer.send(Mailer.message():from("shop@example.com", "Shop"):to("ann@example.com", "Ann"):to("bob@example.com"):cc("cy@example.com")
      :bcc("di@example.com"):reply_to("desk@example.com", "Desk"):subject("Your order"):text("It is on its way")
      :html('<h1>Hello</h1><p><a href="https://shop.example/reset?token=abc">Choose a new password</a></p>'):header("X-Order", "7")
      :attach("invoice.pdf", "%PDF-1.7 secret content", "application/pdf"))
    Mailer.use_transport({ send = function() error("smtp://app:S3cr/et@1@mail.example.com doesn't answer") end })
    T.err(function() Mailer.send(Mailer.message():from("shop@example.com"):to("eve@example.com"):subject(""):text("Hi")) end, "doesn't answer")

    t:get("/?q=1")
    t:post("/_lyn/rpc", { fn = "ui.pages.index.save_card", args = { "x", 1 } }, { ["X-Lyn-Rpc"] = "1" })
    t:get("/api/cards")

    local studio, console = {}, {}
    local function ask(action) studio[action] = data(S.studio(t, action), action) end
    for _, action in ipairs({ "overview", "routes", "services", "middlewares", "impersonation", "db/connections", "db/tables", "db/rows?table=users&page=1",
      "migrations", "queue", "live", "schedules", "mail", "cache", "ui/catalog", "ui/remote?" .. REMOTE .. "&branch=main" }) do ask(action) end
    for _, mail in ipairs(S.studio(t, "mail"):json().messages) do ask("mail/message?id=" .. mail.id) end
    -- With a file that doesn't compile and one that uses a component there isn't
    fs.write_file(dir .. "/ui/components/Broken.lynl", "function Broken()\n  return <div>\nend\n")
    fs.write_file(dir .. "/ui/components/Lost.lynl", 'function Lost()\n  return <Missing title="x" />\nend\n')
    ask("graph")
    ask("diagnostics")
    fs.remove(dir .. "/ui/components/Broken.lynl")
    fs.remove(dir .. "/ui/components/Lost.lynl")
    for _, file in ipairs({ "component/StatusBadge.lynl", "demo/Demo.lynl", "docs/README.md", "faq/FAQ.md" }) do
      ask("ui/remote/preview?file=" .. LIBRARY .. file .. "&" .. REMOTE .. "&branch=" .. COMMIT)
    end
    ask("profiler") -- (after the others: they are requests too)

    local signed_in = S.admin(t, "dev-login", { id = 1 })
    console["dev-login"] = data(signed_in, "dev-login")
    for _, action in ipairs({ "schema", "docs", "rbac", "rbac/inspect?userId=2&check=cards.view" }) do console[action] = data(S.admin(t, action), action) end
    text = json.encode({ studio = json.object(studio), admin = json.object(console) })
    for _, secret in ipairs({ "S3cr", "0123456789abcdef0123456789abcdef", "secret content" }) do T.ok(not text:find(secret, 1, true), secret) end
  end)
  return text
end

-- What an app with nothing in it answers: no pages, .env, jobs, mail or panels, and no database, or an empty one
local function answers_of_nothing(database)
  local text
  S.with_app({ ["lyn.json"] = '{ "name": "Empty" }' }, function(t)
    RemoteRegistry.use_fetcher(function(url)
      return str.ends_with(url, "/registry.json") and { status = 200, body = '{"components":[]}' } or github(url)
    end)
    if database then Db.connect("sqlite::memory:") end
    local studio, console = {}, {}
    for _, action in ipairs({ "overview", "routes", "graph", "services", "middlewares", "impersonation", "db/connections", "db/tables", "migrations", "queue",
      "live", "schedules", "mail", "cache", "profiler", "ui/catalog", "ui/remote?" .. REMOTE .. "&branch=main", "diagnostics" }) do
      studio[action] = data(S.studio(t, action), action)
    end
    for _, action in ipairs({ "schema", "docs", "rbac" }) do console[action] = data(S.admin(t, action), action) end
    T.same(S.studio(t, "routes"):json().pages, {})
    T.same(S.studio(t, "db/rows?table=users").status, database and 404 or 400)
    T.same(S.studio(t, "mail/message?id=1").status, 404)
    T.same(S.admin(t, "rbac/inspect?userId=1&check=a.b").status, 404)
    for _, page in ipairs({ "admin/login", "admin", "studio" }) do T.same(t:get("/_lyn/" .. page).status, 200, page) end
    if database then T.same(Lyn.Schema.tables(), {}, "looking makes no tables") end
    text = json.encode({ studio = json.object(studio), admin = json.object(console) })
  end)
  return text
end

-- ---------------------------------------------------------------------------------------------------------------

local function has(command)
  local found = os.execute("command -v " .. command .. " >/dev/null 2>&1")
  return found == true or found == 0
end
local NODE = has("node")
local IN_CI = (os.getenv("CI") or "") ~= ""

-- Runs a script of tests/js/pages with these answers in a file: what it printed, its errors and its code
local function node(script, text, args, env)
  local dir = fs.mkdtemp("lyn-pages")
  local file = dir .. "/answers.json"
  fs.write_file(file, text)
  local vars = { PATH = os.getenv("PATH"), HOME = os.getenv("HOME") }
  for k, v in pairs(env or {}) do vars[k] = v end
  local pid, pipes = Process.spawn_apart({ "node", fs.join(fs.realpath(PAGES), script), unpack(args(file)) }, { pipes = true, env = vars })
  local said, over = Process.listen(pid, pipes, { seconds = 600, bytes = 50000000 })
  fs.rm_rf(dir)
  if not said then error(script .. " took too much " .. over, 0) end
  return said.output, said.errors, said.code
end

-- The names of the cases in these files, so that none is left out without anybody noticing
local function cases_of(...)
  local out = {}
  for _, name in ipairs({ ... }) do
    for spaces, case in ("\n" .. fs.read_file(PAGES .. "/" .. name)):gmatch("\n( +)async ([%w_]+)%(%) {") do
      if #spaces <= 4 then out[#out + 1] = case end
    end
  end
  table.sort(out)
  return out
end

local function run_cases(text, expected, dom, only)
  local output, errors = node("pages.js", text, function(file) return { fs.realpath(UI), file, only } end, { LYN_TEST_DOM = dom })
  local seen, failed = {}, {}
  for line in output:gmatch("[^\n]+") do
    local case = json.decode(line)
    seen[#seen + 1] = case.name
    if not case.ok then failed[#failed + 1] = case.name .. ": " .. case.message:sub(1, 1500) end
  end
  table.sort(seen)
  T.same(table.concat(failed, "\n"), "")
  T.same({ seen, errors }, { expected, "" })
end

local full

T.test("the pages: every view opens, for an app with something everywhere and for one with nothing", function()
  full = answers()
  local all = { full = full, ["an empty database"] = answers_of_nothing(true), ["no database"] = answers_of_nothing(false) }
  RemoteRegistry.use_fetcher(nil)
  if not NODE then return T.ok(not IN_CI, "CI has Node") end
  for name, text in pairs(all) do
    local output, errors, code = node("smoke.js", text, function(file) return { file, fs.realpath(UI) } end)
    T.same({ code, errors }, { 0, "" }, name .. ": " .. output:sub(1, 4000))
  end
end)

T.test("the pages, used as a person does", function()
  if not (NODE and full) then return end
  run_cases(full, cases_of("pages.js", "access.js", "activity.js"), "./dom.js")
  if fs.is_dir(T.root .. "/node_modules/jsdom") then
    run_cases(full, cases_of("activity.js"), "./jsdom.js", "activity")
  else
    T.ok(not IN_CI, "CI has jsdom: npm ci --ignore-scripts")
  end
end)
