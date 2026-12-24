-- `lynlua new`: writes a new app in the layout every Lyn port has (docs/project-structure.md).
local SourceFile = require("lyn.compiler.source_file")
local crypto = require("lyn.util.crypto")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}

M.PRESETS = { "default", "minimal", "api", "saas" }

-- What a folder may hold already: `git init` (or a README) before `lynlua new` is fine, and stays as it is
local KEPT = { [".git"] = true, [".gitignore"] = true, ["README.md"] = true, LICENSE = true, [".DS_Store"] = true }

local DIRS = { "app", "ui/pages", "ui/components", "public", "database/migrations", "tests" }

-- The app's name from its folder: "my-shop" is My Shop
function M.app_name(dir, default)
  local words = str.trim((fs.basename(dir):gsub("[^%w\128-\255]+", " ")))
  if words == "" then return default or "Lyn App" end
  return (words:gsub("(%S)(%S*)", function(first, rest) return first:upper() .. rest end))
end

-- Every key written out, so it is easy to find and change
function M.lyn_json(name, extension)
  return string.format([[{
  "name": %s,
  "sources": ["ui"],
  "pages": "ui/pages",
  "components": "ui/components",
  "extension": %s,
  "public": "public",
  "cache": ".lyn-cache",
  "navigation": "spa",
  "bootstrap": "app/boot.lua",
  "database": "database/app.sqlite",
  "migrations": "database/migrations",
  "port": 8080
}
]], json.encode(name), json.encode(extension or SourceFile.EXTENSIONS[1]))
end

local GITIGNORE = [[
# Secrets
.env
.env.*
!.env.example
*.pem
*.key
*.p12
# Local databases, uploads and logs
database/*.sqlite
database/*.sqlite-*
*.db
*.db-*
/storage/
*.log
# Compiled files and caches
.lyn-cache/
# Tooling
node_modules/
coverage/
.DS_Store
]]

local function dotenv(name)
  return "APP_NAME=" .. json.encode(name) .. "\nAPP_ENV=local\nAPP_DEBUG=true\nAPP_KEY=" .. crypto.random_hex(32)
    .. "\n# Another SQLite file than lyn.json's \"database\" (app/boot.lua reads this):\n# DB_DSN=sqlite:/var/data/app.sqlite\n"
end

local CSS = [[
body { font-family: system-ui, sans-serif; max-width: 720px; margin: 48px auto; padding: 0 20px; color: #0f172a; background: #f8fafc; }
a { color: #2563eb; }
button { background: #2563eb; color: #fff; border: 0; padding: 8px 14px; border-radius: 6px; cursor: pointer; }
input { padding: 8px 10px; border: 1px solid #cbd5e1; border-radius: 6px; font: inherit; }
nav { display: flex; gap: 14px; margin-bottom: 28px; }
form { display: grid; gap: 10px; max-width: 360px; }
.error { color: #b91c1c; }
]]

local COUNTER = [[
-- @param start ?int
function Counter(start)
  local count = state(start or 0)
  return <button type="button" onClick={function() count = count + 1 end}>Clicked {count} times</button>
end
]]

local MINIMAL_BOOT = [[
-- Runs once when the app starts, for every way it is started. The project's .env is loaded by then.
--
-- "database" in lyn.json gives db("...") a SQLite file the first time a query runs: nothing to connect here.
return function(project)
end
]]

local DB_BOOT = [[
-- Runs once when the app starts, for every way it is started. The project's .env is loaded by then.
return function(project)
  Db.connect(env("DB_DSN", "sqlite:" .. project.database_file), { wal = true })
  require("lyn.db.migrator").migrate(project.migrations_dir)
]]

local function migration(name, columns)
  return string.format([[
local Schema = require("lyn.db.schema")

return {
  up = function()
    Schema.create("%s", function(t)
      t:id()
%s
      t:timestamps()
    end, { if_not_exists = true })
  end,
  down = function()
    Schema.drop_if_exists("%s")
  end,
}
]], name, columns, name)
end

local INDEX = [[
function HomePage()
  local name = env("APP_NAME", "Lyn App")
  Page.title(name)
  local user = Auth.user()
  return (
    <main>
      <h1>Welcome to {name}</h1>
      <p>{user and ("Signed in as " .. user.email) or "Full-stack Lua without the bloat."}</p>
      <p><Counter /></p>
      <nav>
        <a href="/login">Sign in</a>
        <a href="/dashboard">Dashboard</a>
        <a href="/_lyn/studio" target="_blank">Lyn Studio</a>
      </nav>
    </main>
  )
end
]]

local LAYOUT = [[
function Layout(children)
  Page.head('<link rel="stylesheet" href="/style.css" />')
  return <div class="app">{children}</div>
end
]]

local MINIMAL_INDEX = [[
function HomePage()
  local name = env("APP_NAME", "Lyn App")
  Page.title(name)
  return (
    <main>
      <h1>Welcome to {name}</h1>
      <p>Edit ui/pages/index.lynl: the page follows as you save.</p>
      <Counter />
    </main>
  )
end
]]

local LOGIN = [[
-- @rate_limit(10, 60)
function sign_in(email, password)
  local clean = validate({ email = email, password = password }, {
    email = "required|email",
    password = "required|string|min:6",
  })
  if not Auth.attempt(clean.email:lower(), clean.password) then
    RpcError.raise("Invalid email or password.", 401)
  end
  return "/dashboard"
end

-- @rate_limit(5, 60)
function register_user(name, email, password)
  local clean = validate({ name = name, email = type(email) == "string" and email:lower() or email, password = password }, {
    name = "required|string|min:2|max:80",
    email = "required|email|unique:users,email",
    password = "required|string|min:8|max:200",
  })
  Auth.login(db("users"):insert_get_id({
    name = clean.name,
    email = clean.email,
    password_hash = Auth.hash(clean.password),
    role = "member",
  }))
  return "/dashboard"
end

function LoginPage()
  Page.title("Sign in")
  local joining = state(false)
  local name = state("")
  local email = state("")
  local password = state("")
  local problem = state("")

  local function submit(e)
    e.preventDefault()
    local ok, to
    if joining then
      ok, to = pcall(register_user, name, email, password)
    else
      ok, to = pcall(sign_in, email, password)
    end
    if ok then
      navigate(to, { reload = true })
    else
      problem = to.message
    end
  end

  return (
    <main>
      <h1>{joining and "Create an account" or "Sign in"}</h1>
      {problem ~= "" and <p class="error">{problem}</p> or ""}
      <form onSubmit={submit}>
        {joining and <input placeholder="Name" value={name} onInput={function(e) name = e.target.value end} /> or ""}
        <input type="email" placeholder="Email" value={email} onInput={function(e) email = e.target.value end} />
        <input type="password" placeholder="Password" value={password} onInput={function(e) password = e.target.value end} />
        <button type="submit">{joining and "Create account" or "Sign in"}</button>
      </form>
      <p><button type="button" onClick={function() joining = not joining problem = "" end}>{joining and "I have an account" or "Create an account"}</button></p>
    </main>
  )
end
]]

local DASHBOARD = [[
-- @auth
function sign_out()
  Auth.logout()
  return "/"
end

-- @auth
function DashboardPage()
  Page.title("Dashboard")
  local user = Auth.user()
  return (
    <main>
      <h1>Dashboard</h1>
      <p>Hello, {user.name} ({user.email})!</p>
      <button type="button" onClick={function() navigate(sign_out(), { reload = true }) end}>Sign out</button>
    </main>
  )
end
]]

local HEALTH = [[
-- @route("GET", "/api/health")
function api_health()
  -- No Lua or framework version: it would tell anyone which published vulnerabilities to try
  return { ok = true, service = "lyn-api" }
end
]]

local ITEMS = [[
-- @route("GET", "/api/items")
-- @param page int = 1
function api_items(page)
  return db("items"):order_by("id", "desc"):paginate(50, page)
end

-- @route("POST", "/api/items")
-- @rate_limit(60, 60)
-- @param title string
-- @param status string = "open"
function api_create_item(title, status)
  local clean = validate({ title = trim(title), status = status }, {
    title = "required|string|min:2|max:120",
    status = "required|in:open,done",
  })
  local id = db("items"):insert_get_id(clean)
  return Response.json({ ok = true, item = db("items"):find(id) }, 201)
end

-- @route("DELETE", "/api/items/{id}")
-- @param id int
function api_delete_item(id)
  if db("items"):where("id", id):delete() == 0 then RpcError.raise("Item not found", 404) end
  return { ok = true, deleted = id }
end
]]

local PROJECT_MODEL = [[
local Model = require("lyn.db.model")

return Model.define({
  table = "projects",
  -- What create(), fill() and update() may set from a form: nothing else gets in
  fillable = { "name", "plan", "status" },
})
]]

local PROJECTS = [[
local Project = require("app.models.project")

function list_projects()
  return Project.query():order_by("id", "desc"):get()
end

-- @auth
-- @rate_limit(30, 60)
function add_project(name, plan)
  local clean = validate({ name = name, plan = plan }, {
    name = "required|string|min:2|max:80",
    plan = "required|in:free,pro,enterprise",
  })
  Project.create({ name = clean.name, plan = clean.plan, status = "active" })
  return list_projects()
end

-- @auth
function ProjectsPage()
  Page.title("Projects")
  local items = state(list_projects())
  local name = state("")
  local plan = state("pro")
  local problem = state("")

  local function create(e)
    e.preventDefault()
    local ok, res = pcall(add_project, name, plan)
    if ok then
      items = res
      name = ""
      problem = ""
    else
      problem = res.message
    end
  end

  return (
    <main>
      <h1>Projects</h1>
      {problem ~= "" and <p class="error">{problem}</p> or ""}
      <form onSubmit={create}>
        <input placeholder="New project name" value={name} onInput={function(e) name = e.target.value end} />
        <select value={plan} onChange={function(e) plan = e.target.value end}>
          <option value="free">Free</option>
          <option value="pro">Pro</option>
          <option value="enterprise">Enterprise</option>
        </select>
        <button type="submit">Create</button>
      </form>
      <ul>
        {table_map(items, function(p)
          return <li key={p.id}><strong>{p.name}</strong> {p.plan} · {p.status}</li>
        end)}
      </ul>
    </main>
  )
end
]]

local SETTINGS = [[
-- @auth
function SettingsPage()
  Page.title("Settings")
  local user = Auth.user()
  return (
    <main>
      <h1>Workspace settings</h1>
      <p>Signed in as <strong>{user.email}</strong>.</p>
      <p><a href="/projects">Manage projects</a></p>
    </main>
  )
end
]]

local HOME_TEST = [[
test("the home page opens", function(t)
  t:get("/"):assert_ok():assert_see("Welcome")
end)
]]

local ACCOUNT_TEST = HOME_TEST .. [[

test("the dashboard is for people who are signed in", function(t)
  assert_eq(t:get("/dashboard").status, 302)
  local id = db("users"):insert_get_id({ name = "Ada", email = "ada@example.com", password_hash = "", role = "member" })
  t:acting_as(id):get("/dashboard"):assert_ok():assert_see("Ada")
end)
]]

local API_TEST = [[
test("the API answers", function(t)
  t:get("/api/health"):assert_ok():assert_json({ ok = true })
end)

test("items are added, listed and removed", function(t)
  local item = t:post("/api/items", { title = "Write the docs" }):assert_status(201):json().item
  assert_eq(t:get("/api/items"):assert_ok():json().items[1].title, "Write the docs")
  t:delete("/api/items/" .. item.id):assert_ok()
  t:post("/api/items", { title = "x" }):assert_status(422)
end)
]]

local USERS = migration("users", [[
      t:string("name")
      t:string("email"):unique()
      t:string("password_hash")
      t:string("role"):default("member")]])

local function files_of(preset, name)
  local files = {
    [".env"] = dotenv(name),
    [".gitignore"] = GITIGNORE,
  }
  if preset == "api" then
    files["app/boot.lua"] = DB_BOOT
      .. "  -- Any website may call this API from its pages; name the ones that may once you know them\n"
      .. "  project:use(require(\"lyn.http.cors\").new({ origins = { \"*\" } }))\nend\n"
    files["ui/api/health.lynl"] = HEALTH
    files["ui/api/items.lynl"] = ITEMS
    files["database/migrations/20260101_000001_create_items_table.lua"] =
      migration("items", '      t:string("title")\n      t:string("status"):default("open")')
    files["tests/test_app.lua"] = API_TEST
    return files
  end
  files["public/style.css"] = CSS
  files["ui/pages/Layout.lynl"] = LAYOUT
  files["ui/components/Counter.lynl"] = COUNTER
  if preset == "minimal" then
    files["app/boot.lua"] = MINIMAL_BOOT
    files["ui/pages/index.lynl"] = MINIMAL_INDEX
    files["tests/test_app.lua"] = HOME_TEST
    return files
  end
  files["app/boot.lua"] = DB_BOOT .. [[
  Auth.configure({ login_redirect = "/login" })
  Auth.define_gate("admin", function(user) return user.role == "admin" end)
end
]]
  files["ui/pages/index.lynl"] = INDEX
  files["ui/pages/login.lynl"] = LOGIN
  files["ui/pages/dashboard.lynl"] = DASHBOARD
  files["database/migrations/20260101_000001_create_users_table.lua"] = USERS
  files["tests/test_app.lua"] = ACCOUNT_TEST
  if preset == "saas" then
    files["database/migrations/20260101_000002_create_projects_table.lua"] = migration("projects",
      '      t:string("name")\n      t:string("plan"):default("free")\n      t:string("status"):default("active")')
    files["app/models/project.lua"] = PROJECT_MODEL
    files["ui/pages/projects.lynl"] = PROJECTS
    files["ui/pages/settings.lynl"] = SETTINGS
  end
  return files
end

-- A .gitignore that was there keeps its lines and gets the missing ones: .env holds the app's key
local function add_ignores(path)
  local have, missing = {}, {}
  local current = fs.read_file(path) or ""
  for line in current:gmatch("[^\r\n]+") do have[str.trim(line)] = true end
  for line in GITIGNORE:gmatch("[^\n]+") do
    if not have[line] and line:sub(1, 1) ~= "#" then missing[#missing + 1] = line end
  end
  if #missing > 0 then
    fs.write_atomic(path, current .. (current:find("\n$") and "" or "\n") .. table.concat(missing, "\n") .. "\n")
  end
end

-- Creates the app in dir. Returns { ok = true, dir, preset, name, files } or { ok = false, error }.
function M.create(dir, opts)
  opts = opts or {}
  local preset = tostring(opts.preset or "default"):lower()
  if not str.contains_value(M.PRESETS, preset) then
    return { ok = false, error = "Unknown starter preset '" .. str.log_safe(preset, 50) .. "'. Valid presets: "
      .. table.concat(M.PRESETS, ", ") }
  end
  local extension = opts.extension or SourceFile.EXTENSIONS[1]
  if not str.contains_value(SourceFile.EXTENSIONS, extension) then
    return { ok = false, error = "Unknown extension '" .. str.log_safe(tostring(extension), 50) .. "': Lyn's source files end in ."
      .. table.concat(SourceFile.EXTENSIONS, " or .") }
  end
  dir = fs.normalize(dir)
  if fs.exists(dir) and not fs.is_dir(dir) then
    return { ok = false, error = "'" .. dir .. "' is a file" }
  end
  for _, entry in ipairs(fs.is_dir(dir) and fs.list_dir(dir) or {}) do
    if not KEPT[entry] then return { ok = false, error = "Directory '" .. dir .. "' already exists and is not empty." } end
  end
  local name = M.app_name(fs.realpath(dir) or dir, preset == "api" and "Lyn API" or "Lyn App")
  local files = { ["lyn.json"] = M.lyn_json(name, extension) }
  for path, text in pairs(files_of(preset, name)) do
    if SourceFile.is(path) then
      path = SourceFile.without_extension(path) .. "." .. extension
      text = text:gsub("index%.lynl", "index." .. extension) -- (the page tells which file it is)
    end
    files[path] = text
  end
  for _, folder in ipairs(DIRS) do
    local used = false
    for path in pairs(files) do used = used or str.starts_with(path, folder .. "/") end
    if not used then files[folder .. "/.gitkeep"] = "" end
  end
  local created = str.keys(files)
  table.sort(created)
  for i = #created, 1, -1 do
    local path = fs.join(dir, created[i])
    if created[i] == ".gitignore" and fs.exists(path) then
      add_ignores(path)
      table.remove(created, i)
    else
      if not fs.mkdir_p(fs.dirname(path)) then return { ok = false, error = "Cannot create " .. fs.dirname(path) } end
      -- (.env is for its owner alone)
      local ok, err = fs.write_atomic(path, files[created[i]], created[i] == ".env" and fs.PRIVATE_FILE_MODE or nil)
      if not ok then return { ok = false, error = tostring(err) } end
    end
  end
  return { ok = true, dir = dir, preset = preset, name = name, files = created }
end

return M
