-- What the pages of Studio and the Admin Console show that differs between the Lyn ports: the framework's name,
-- language and file extension, the sections this port has, and the texts and code samples in its language. The pages
-- themselves (lua/lyn/dev/ui) are the same files in every port.
--
-- The texts are HTML written here, never user data: the pages put them in as they are.
local json = require("lyn.util.json")
local Version = require("lyn.version")

local M = {}

-- The Studio sections (tab.section) of this port; the page hides the others: there are no durable workflows and no traces
-- in lyn-lua
M.STUDIO_FEATURES = {
  "overview.summary", "overview.env", "overview.cache",
  "routes.pages", "routes.endpoints", "routes.rpc", "routes.services", "routes.playground",
  "graph",
  "auth.impersonation", "auth.matrix", "auth.global", "auth.builtin",
  "db.tables", "db.sql", "db.migrations", "db.queue", "db.connections",
  "activity.live", "activity.schedules", "activity.mail",
  "ui.catalog", "ui.remote", "ui.crud", "ui.export", "ui.install",
  "profiler",
  "diagnostics", "diagnostics.files",
}

M.ADMIN_FEATURES = { "groups", "login", "devLogin", "rbac", "rbac.inspect", "docs", "csv.import", "csv.export" }

function M.studio_features() return json.array({ unpack(M.STUDIO_FEATURES) }) end
function M.admin_features() return json.array({ unpack(M.ADMIN_FEATURES) }) end

-- fileExt: what the project's generators write
function M.framework(project)
  return {
    name = "Lyn Lua",
    id = Version.FRAMEWORK,
    lang = "lua",
    version = Version.VERSION,
    fileExt = project and "." .. project.extension or Version.EXTENSION,
    runtime = "LuaJIT",
    runtimeVersion = (Version.runtime_version():gsub("^LuaJIT%s+", "")),
    componentsRepo = require("lyn.ui.remote_registry").DEFAULT_REPO,
    keywords = json.array({ "local", "function", "end", "then", "elseif", "nil", "not", "and", "or", "repeat", "until", "require" }),
  }
end

function M.studio_text()
  return {
    envEmpty = "No .env variables loaded. Put a <code>.env</code> file next to lyn.json, or call <code>Env.load(path)</code>.",
    cacheEmpty = "Nothing is cached. Keep a slow result with <code>Cache.remember(key, seconds, fn)</code>.",
    servicesEmpty = "No remote microservices registered. Call <code>Mesh.register('billing', 'http://127.0.0.1:8081')</code> in app/boot.lua, or set <code>LYN_SERVICE_MAP</code>.",
    rpcPlaceholder = "Server function name (e.g. ui.pages.home.save)",
    middlewareEmpty = "No global middlewares registered via <code>project:use(...)</code> in app/boot.lua or <code>app:use(...)</code>.",
    accountsEmpty = "No accounts discovered. Connect a DB with a <code>users</code> table or configure <code>Auth.configure({ accounts_resolver = function(limit) ... end })</code>.",
    dbNotConnected = 'No database connected. Set <code>"database"</code> in lyn.json, or call <code>Db.connect(\'sqlite:database/app.sqlite\')</code> in app/boot.lua.',
    queueEmpty = "No active or delayed jobs in queue. Dispatch jobs with <code>dispatch('job_name', { ... })</code>.",
    queueProgressEmpty = "No tracked progress yet. Call <code>ctx.progress(pct, msg)</code> inside a job handler.",
    liveEmpty = "No channels. Pages may follow one after <code>Live.channel('orders', function(user) return user ~= nil end)</code> in app/boot.lua.",
    liveEventsEmpty = "No events yet. The app sends one with <code>Live.publish('orders', { id = 1 })</code>.",
    schedulesEmpty = "No scheduled tasks. Add one with <code>Schedule.call('clean-up', function() clean_up() end):daily('03:00')</code> in app/boot.lua.",
    schedulesNote = "Due tasks run while <code>lynlua schedule:work</code> runs, or when cron calls <code>lynlua schedule:run</code> every minute. The dev server doesn't start them.",
    mailEmpty = "No mail yet. Mail sent with <code>Mailer.send(message)</code> shows here; queued mail does once <code>lynlua queue:work</code> has sent it.",
    crudAuthLabel = "Protect with <code>-- @auth</code>",
    bundlePlaceholder = '{"schema":"lyn-ui/v1","name":"MyCard","source":"function MyCard(props) ... end"}',
  }
end

function M.admin_text()
  return {
    emptyTitle = "Quickstart — Annotate Endpoints &amp; RPCs with -- @admin",
    emptyIntro = "No admin endpoints or RPCs were discovered yet. Add <code>-- @admin(...)</code> above any <code>-- @route</code> endpoint, RPC server function, or plain <code>.lynl</code> function (or create routes under <code>/api/admin/*</code>):",
    emptyCode = [[
-- ui/api/admin.lynl
-- @admin(group="Users", type="table", title="All Users")
-- @route("GET", "/api/admin/users")
-- @param search string = ""
function list_admin_users(search)
  return { items = db("users"):get() }
end

-- @admin(group="Users", type="import", title="Import Users CSV", columns={"name", "email", "role"})
-- @route("POST", "/api/admin/users/import")
-- @param file UploadedFile
-- @param dry_run bool = false
function import_admin_users(file, dry_run)
  return { imported = 0, dryRun = dry_run }
end]],
    discoveryAttribute = "-- @admin",
    discoveryRegistered = "Admin.register()",
    -- {name} raw; {nameJson}, {iconJson}, {descriptionJson} as JSON strings; {order}, {nextOrder} numbers;
    -- {slug} the group's slug and {slugIdent} the slug with non-alphanumerics as _
    groupSnippet = [[
-- app/boot.lua: tab configuration for "{name}"
Admin.group({nameJson}, { icon = {iconJson}, order = {order}, description = {descriptionJson} })

-- ui/api/{slug}.lynl: add another endpoint or admin-only function to this tab
-- @admin(group={nameJson}, type="table", title="New Panel", order={nextOrder})
-- @route("GET", "/api/admin/{slug}/example")
function example_{slugIdent}()
  return { items = {} }
end]],
    permissionAttr = "-- @permission",
    rbacDbWarn = '<strong>Database not connected:</strong> Permission Objects found in <code>.lynl</code> files are shown read-only. Connect a database (<code>"database"</code> in lyn.json, or <code>Db.connect()</code>) to create Roles and User Groups.',
    rbacNoPermissions = 'No permission objects match. Add <code>&lt;div permission="key"&gt;</code> or <code>is_allowed(\'key\')</code> in a <code>.lynl</code> component, or define a custom permission object in the Permission Objects tab.',
  }
end

-- The Admin Console's Docs tab: { { id, label, icon, keywords, html }, ... }
function M.admin_docs() return require("lyn.admin.admin_docs").sections() end

return M
