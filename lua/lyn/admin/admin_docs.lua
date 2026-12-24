-- The Docs tab of the Admin Console: nine sections, the same in every Lyn port, with the samples in Lua. The page puts
-- in the tokens ({{icon:...}}, {{copy}}, {{prefix}}, {{count:...}}, {{widget:...}}); {{sample:name}} is a code block of
-- SAMPLES below, which the tests compile.
--
-- The texts are HTML written here, never user data: the page puts them in as they are.
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}

-- { kind, code }: "lynl" a whole .lynl file, "lua" a whole Lua file, "markup" parts of a component
M.SAMPLES = {
  boot = { "lua", [==[
-- app/boot.lua
local Admin = require("lyn.admin.admin")

return function(project)
  -- Optional: define tab order, SVG icons, and subtitles once
  Admin.group("Dashboard", { icon = "dashboard", order = 1, description = "Live health, KPIs, and charts" })
  Admin.group("Users", { icon = "users", order = 2, description = "Accounts, roles, and bulk CSV import" })
  Admin.group("Operations", { icon = "settings", order = 3, description = "Diagnostics and maintenance jobs" })

  -- In development, `lynlua serve` (app:hot()) mounts /_lyn/admin automatically.
  -- In production, the file that makes the app says who may come in: app:admin({ ability = "admin" })
end]==] },
  endpoints = { "lynl", [==[
-- ui/api/admin.lynl
-- @admin(group="Dashboard", type="stats", title="Workspace KPIs", order=1)
-- @route("GET", "/api/admin/kpis")
function admin_kpis()
  return {
    healthy = true,
    users = db("users"):count(),
    openOrders = db("orders"):where("status", "open"):count(),
  }
end

-- @admin(group="Users", type="table", title="All Users", order=1, columns={"id", "name", "email", "role"}, fields={role={type="select", options={"admin", "lead", "member"}}})
-- @route("GET", "/api/admin/users")
-- @param role string = ""
-- @param search string = ""
function list_admin_users(role, search)
  local q = db("users")
  if role ~= "" then q = q:where("role", role) end
  if search ~= "" then q = q:where("name", "LIKE", "%" .. search .. "%") end
  return { items = q:get() }
end

-- Admin-only RPC: no @route, no UI callers -> NEVER exposed on public /_lyn/rpc!
-- @admin(group="Users", type="form", title="Create User", order=2, submit_label="Create Account", fields={role={type="select", options={"member", "lead", "admin"}}})
-- @auth('admin')
-- @param name string
-- @param email string
-- @param role string = "member"
function create_admin_user(name, email, role)
  local user = validate(
    { name = trim(name), email = trim(email):lower() },
    { name = "required|min:2", email = "required|email" }
  )
  user.role = role
  user.id = db("users"):insert_get_id({ name = user.name, email = user.email, role = role })
  return user
end]==] },
  hidden = { "lynl", [==[
-- 1. Exclude a specific /api/admin/* route from /_lyn/admin
-- @admin(hidden=true)
-- @route("POST", "/api/admin/internal-webhook")
function internal_webhook()
  return { ok = true }
end]==] },
  scope = { "lua", [==[
-- server.lua: the file that makes the app
local Lyn = require("lyn")
local app = Lyn.App.new(Lyn.Project.from_config("lyn.json"))

-- 2. Require explicit -- @admin annotations only (disable convention guessing)
app:admin({ ability = "admin", auto_discover = false })

-- 3. Or surface EVERY endpoint and RPC in the entire application
app:admin({ ability = "admin", include_all = true })

app:serve({ host = "127.0.0.1", port = 8080 })]==] },
  register = { "lua", [==[
-- app/boot.lua
local Admin = require("lyn.admin.admin")

return function(project)
  -- Configure tab order, SVG icon, and subtitle
  Admin.group("Operations", {
    icon = "settings",
    order = 40,
    description = "Cache flushing, queue maintenance, and diagnostics",
  })

  -- Register any Lua function directly (accepts all -- @admin options except hidden)
  Admin.register("flush_app_cache", function(tag, dry_run)
    return { tag = tag, dryRun = dry_run, flushedKeys = dry_run and 0 or 142 }
  end, {
    params = {
      { name = "tag", type = "string", default = "all" },
      { name = "dry_run", type = "bool", default = false },
    },
    group = "Operations",
    type = Admin.ACTION,
    title = "Flush Application Cache",
    description = "Clear compiled cache entries by tag",
    icon = "terminal",
    order = 10,
    ability = "admin",
    fields = {
      tag = { type = "select", options = { "all", "routes", "views", "queries" } },
      dry_run = { type = "checkbox", label = "Preview without clearing" },
    },
    confirm = "Flush selected cache entries now?",
    danger = true,
    submit_label = "Flush Cache",
  })
end]==] },
  groups = { "lua", [==[
-- app/boot.lua: define tabs cleanly once
local Admin = require("lyn.admin.admin")

return function(project)
  Admin.group("Dashboard", { icon = "dashboard", order = 1, description = "Real-time KPIs and breakdowns" })
  Admin.group("Users & Team", { icon = "users", order = 2, description = "Manage accounts, roles, and CSV import" })
  Admin.group("Tasks & Audit", { icon = "tasks", order = 3, description = "Directory search and audit stream" })
  Admin.group("Operations", { icon = "settings", order = 4, description = "Diagnostics and maintenance commands" })
end]==] },
  stats = { "lua", [==[
return {
  ok = true,
  totalUsers = 48,
  completionPct = 84,
  -- Optional nested list -> automatic sub-table!
  columns = {
    { name = "In Progress", count = 4, exceeded = true },
    { name = "Done", count = 19, exceeded = false },
  },
}]==] },
  table = { "lua", [==[
return {
  total = 2,
  items = {
    { id = 1, name = "Maya Lin", role = "admin", status = "active" },
    { id = 2, name = "Lucas Roy", role = "member", status = "pending" },
  },
}]==] },
  chart = { "lua", [==[
return {
  { label = "Ready", value = 12, color = "#0ea5e9" },
  { label = "In Progress", value = 8, color = "#f59e0b" },
  { label = "Done", value = 28, color = "#10b981" },
}]==] },
  action = { "lynl", [==[
-- @admin(group="Operations", type="action", title="Prune Live Events", confirm="Delete expired live() cursor records now?", danger=true, submit_label="Prune Events")
-- @param older_than_seconds int = 3600
function admin_prune_live_events(older_than_seconds)
  return { ok = true, pruned = 42 }
end]==] },
  validation = { "lynl", [==[
-- @admin(group="Users", type="form", title="Update Member Role", fields={user_id={label="User ID", min=1, help="Pick an ID from the table above"}, role={options={admin="Administrator", lead="Team Lead", member="Member"}}})
-- @auth('admin')
-- @route("PATCH", "/api/admin/users/{user_id}/role")
-- @param user_id int
-- @param role string
function update_user_role(user_id, role)
  local clean = validate(
    { user_id = user_id, role = role },
    { user_id = "required|int|min:1", role = "required|in:admin,lead,member" }
  )
  db("users"):where("id", clean.user_id):update({ role = clean.role })
  return { ok = true, role = clean.role } -- sibling tables auto-refresh!
end]==] },
  import = { "lynl", [==[
-- ui/api/members.lynl
local crypto = require("lyn.util.crypto")
local csv_parse = require("lyn.util.str").csv_parse

-- @admin(group="Users & Team", type="import", title="Import Members CSV", description="Bulk import accounts from a .csv file or pasted rows (supports Dry Run)", icon="upload", order=4, columns={"name", "email", "role", "title"}, submit_label="Import CSV", fields={dry_run={type="checkbox", label="Dry run (validate without saving)", default=false}})
-- @auth('admin')
-- @route("POST", "/api/admin/users/import")
-- @param file UploadedFile
-- @param dry_run bool = false
function import_admin_users(file, dry_run)
  file:validate({ max_bytes = 2097152, allowed_extensions = { "csv", "txt" }, field = "file" })

  -- Reads quoted cells and any line endings, and skips a UTF-8 BOM; rows are tables by header
  local rows = csv_parse(file:contents(), { max_rows = 5000 })
  if #rows == 0 then
    RpcError.raise("CSV must include a header row and at least one data row.", 422)
  end

  local created, errors = {}, {}
  for i, row in ipairs(rows) do
    local name, email = row.name or "", (row.email or ""):lower()
    local role = (row.role or "") ~= "" and row.role or "member"
    local reason
    if name == "" or not email:find("^[^@%s]+@[^@%s]+%.[^@%s]+$") then
      reason = "Invalid name or email"
    elseif db("users"):where("email", email):first() then
      reason = "Email already exists"
    end

    if reason then
      errors[#errors + 1] = { row = i + 1, email = email, reason = reason }
    else
      local id = nil
      if not dry_run then
        id = db("users"):insert_get_id({
          name = name,
          email = email,
          role = role,
          title = (row.title or "") ~= "" and row.title or "Member",
          -- A password nobody knows: each member sets one with your "forgot password" page
          password_hash = Auth.hash(crypto.random_hex(16)),
        })
      end
      created[#created + 1] = { row = i + 1, id = id, name = name, email = email, role = role }
    end
  end

  -- Numbers and flags render as KPI cards; created/errors render as nested tables!
  return {
    dryRun = dry_run,
    totalRows = #created + #errors,
    imported = #created,
    skipped = #errors,
    created = created,
    errors = errors,
  }
end]==] },
  jsx = { "markup", [==[
-- Guard any HTML tag or nested block
<div permission="tasks.delete" class="danger-zone">
  <button onClick={function() delete_task(task.id) end}>Delete Task</button>
</div>

-- Guard a component tag directly
<SprintAnalyticsCard permission="analytics.view" projectId={project_id} />

-- Supports OR permissions ('a|b')
<div permission="tasks.edit|tasks.manage">...</div>]==] },
  annotation = { "lynl", [==[
-- @permission('analytics.view', label='View Sprint Analytics', group='Analytics', description='Access burndown & velocity charts')
-- @param project_id int
function SprintAnalyticsCard(project_id)
  return <section class="card">Project {project_id}</section>
end]==] },
  flow = { "lynl", [==[
-- @param task table
function TaskHeader(task)
  -- 3. Top component body
  local can_manage = is_allowed("board.manage_columns")
  local creating = state(false)
  local configuring = state(false)

  return (
    <header>
      <h2>{task.title}</h2>
      {is_allowed("tasks.create") and <button onClick={function() creating = true end}>New Task</button>}
      {isAllowed("tasks.export") and <a href="/api/export">Export CSV</a> or <span class="muted">Read-only</span>}
      {can_manage and <button onClick={function() configuring = true end}>Configure Columns</button>}
    </header>
  )
end]==] },
  production = { "lua", [==[
-- server.lua: the file that makes the app
local Lyn = require("lyn")
local Auth = require("lyn.auth.auth")
local Db = require("lyn.db.db")
local app = Lyn.App.new(Lyn.Project.from_config("lyn.json"))

-- Option 1: Gate with an ability + built-in login screen (recommended)
app:admin({
  ability = "admin",
  title = "Acme Admin",
  allowed_hosts = { "admin.acme.com" }, -- or set LYN_ADMIN_HOSTS=admin.acme.com in .env
})

-- Option 2: Redirect guests to your app's own /login route instead of built-in login
app:admin({ ability = "admin", built_in_login = false })

-- Option 3: Custom credential verifier + custom URL prefix
app:admin({
  authenticate = function(email, password)
    local user = Db.table("staff"):where("email", email):first()
    return Auth.verify(password, user and user.password_hash) and user or nil
  end,
  prefix = "/internal/admin",
})

-- Option 4: Environment-only admin login (no DB users table needed)
-- In .env:
--   LYN_ADMIN_EMAIL=ops@acme.com
--   LYN_ADMIN_PASSWORD_HASH='$lyn$pbkdf2-sha256$...'   # what Auth.hash("secret") returns
app:admin({ title = "Ops Console" })

app:serve({ host = "127.0.0.1", port = 8080 })]==] },
}

local SECTIONS = {
  { id = "quickstart", label = "Quickstart & Architecture", icon = "book",
    keywords = "start overview architecture flow pipeline hash url setup hello",
    html = [[
      <div class="grid">
        <div class="stat"><div class="label">Discovered Items</div><div class="val">{{count:total}}</div></div>
        <div class="stat"><div class="label">HTTP Endpoints</div><div class="val">{{count:endpoints}}</div></div>
        <div class="stat"><div class="label">RPC + Admin RPC</div><div class="val">{{count:rpcsAll}}</div></div>
        <div class="stat"><div class="label">Active Group Tabs</div><div class="val">{{count:groups}}</div></div>
        <div class="stat"><div class="label">Security Mode</div><div class="val" style="font-size:16px">{{mode}}</div></div>
      </div>

      <div class="card">
        <div class="card-head"><span>How Lyn Admin Works End-to-End</span><span>Zero boilerplate UI</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Lyn Admin inspects your compiled <code>.lynl</code> functions, <code>-- @route</code> endpoints, RPCs, and <code>Admin.register()</code> functions from their annotations and parameters, builds a typed JSON schema at <code>GET {{prefix}}/api/schema</code>, organizes items into top-level group tabs, and renders native interactive controls for each declared type.</p>
          <div class="doc-flow">
            <div class="doc-step">
              <div class="doc-step-title">{{icon:terminal:13}}<span>1. Declare</span></div>
              <div class="doc-step-body">Add <code>-- @admin(...)</code> to any <code>.lynl</code> endpoint/RPC, follow <code>/api/admin/*</code> conventions, or call <code>Admin.register()</code>.</div>
            </div>
            <div class="doc-arrow">{{icon:arrow-right:15}}</div>
            <div class="doc-step">
              <div class="doc-step-title">{{icon:layers:13}}<span>2. Read &amp; Group</span></div>
              <div class="doc-step-body">Parameters, their <code>-- @param</code> types, the comment above the function, <code>-- @auth</code> gates, and <code>Admin.group()</code> metadata are extracted automatically.</div>
            </div>
            <div class="doc-arrow">{{icon:arrow-right:15}}</div>
            <div class="doc-step">
              <div class="doc-step-title">{{icon:table:13}}<span>3. Render by Type</span></div>
              <div class="doc-step-body">Each tab renders live KPI cards, searchable tables, charts, forms, CSV importers, logs, detail views, and confirmed actions.</div>
            </div>
            <div class="doc-arrow">{{icon:arrow-right:15}}</div>
            <div class="doc-step">
              <div class="doc-step-title">{{icon:shield:13}}<span>4. Invoke Safely</span></div>
              <div class="doc-step-body">Every call enforces session auth, <code>X-Lyn-Admin</code> CSRF, per-item abilities, plus the function's own <code>-- @auth</code> &amp; <code>-- @rate_limit</code>.</div>
            </div>
          </div>
          <div class="doc-callout ok">
            <strong>Available on every tab:</strong> Open any group tab and click <strong>Tab Docs</strong> in its header (or <strong>Documentation</strong> in the left sidebar) to inspect why each item in that tab appeared, copy its <code>Admin.group(...)</code> config, or jump straight to the matching guide.
          </div>
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>60-Second Complete Starter Example</span><span>app/boot.lua + ui/api/admin.lynl</span></div>
        <div class="pad">
          <div class="doc-sub">{{icon:folder:14}}<span>Step 1 — Configure group tabs in app/boot.lua</span></div>
          {{sample:boot}}
          <div class="doc-sub">{{icon:terminal:14}}<span>Step 2 — Annotate endpoints or admin-only functions in any .lynl file, such as ui/api/admin.lynl</span></div>
          {{sample:endpoints}}
          <div class="doc-sub">{{icon:layers:14}}<span>Deep-Linkable Hash URLs</span></div>
          <p class="muted" style="margin:4px 0 0">Every screen updates the URL hash so views can be bookmarked or shared: <code>{{prefix}}#overview</code>, <code>{{prefix}}#&lt;group-slug&gt;</code>, <code>{{prefix}}#&lt;group-slug&gt;/item:&lt;id&gt;</code> (focused card), and <code>{{prefix}}#docs/&lt;section&gt;</code>.</p>
        </div>
      </div>]] },

  { id = "discovery", label = "Discovery & Live Inspector", icon = "layers",
    keywords = "discover route rpc admin_rpc register convention infer regex hidden auto_discover include_all inspector",
    html = [[
      <div class="card">
        <div class="card-head"><span>Live Discovery Inspector — Why Each Item Appears in This App</span><span>{{count:total}} discovered</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Item</th><th>Discovered Via</th><th>Group Tab</th><th>Type</th><th>Auto-Load</th><th>Transport</th><th>Gate</th><th>Source</th></tr></thead>
          <tbody>{{widget:discoveryRows}}</tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>4 Ways Endpoints &amp; RPCs Enter {{prefix}}</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Source</th><th>Item ID Prefix</th><th>Invocation Transport</th><th>How to Declare</th><th>Publicly Exposed?</th></tr></thead>
          <tbody>
            <tr>
              <td><strong>1. HTTP Endpoints</strong></td>
              <td><code>endpoint:METHOD:/path</code></td>
              <td>Direct HTTP <code>GET</code> / <code>POST</code> / <code>PUT</code> / <code>PATCH</code> / <code>DELETE</code> (or <code>multipart/form-data</code> for uploads)</td>
              <td>Add <code>-- @admin(...)</code> alongside <code>-- @route("GET", "/api/...")</code> on any plain function in a <code>.lynl</code> file.</td>
              <td>At its <code>-- @route</code> URL</td>
            </tr>
            <tr>
              <td><strong>2. Public RPC Functions</strong></td>
              <td><code>rpc:ui.pages.users.save</code></td>
              <td><code>POST {{rpcPath}}</code></td>
              <td>Add <code>-- @admin(...)</code> to any server function called by a browser event handler.</td>
              <td>Via <code>{{rpcPath}}</code></td>
            </tr>
            <tr>
              <td><strong>3. Admin-Only .lynl Functions</strong></td>
              <td><code>admin_rpc:ui.api.admin.create_user</code></td>
              <td><code>POST {{prefix}}/api/invoke</code></td>
              <td>Add <code>-- @admin(...)</code> to a plain <code>.lynl</code> function with <em>no</em> <code>-- @route</code> and <em>no</em> UI callers.</td>
              <td><span class="badge b-get">Admin Only</span> (never on <code>/_lyn/rpc</code>)</td>
            </tr>
            <tr>
              <td><strong>4. Registered Functions</strong></td>
              <td><code>registered:id</code></td>
              <td><code>POST {{prefix}}/api/invoke</code></td>
              <td>Call <code>Admin.register("id", function(...) ... end, { ... })</code> in <code>app/boot.lua</code> or any Lua module it loads.</td>
              <td><span class="badge b-get">Admin Only</span></td>
            </tr>
          </tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>Automatic Convention Discovery &amp; Smart Inference</span><span>auto_discover = true</span></div>
        <div class="pad">
          <div class="doc-sub">{{icon:layers:14}}<span>Zero-Config Convention Matching</span></div>
          <p class="muted" style="margin:0 0 8px">Even without an explicit <code>-- @admin</code> annotation, any <code>-- @route</code> endpoint or public RPC is auto-discovered when <strong>any</strong> of these match:</p>
          <ul style="margin:0 0 14px;padding-left:20px;line-height:1.8">
            <li>Route path equals or starts with <code>/admin</code> or <code>/api/admin</code>, or contains <code>/admin/</code></li>
            <li>Function short name starts with <code>admin_</code>, or its module path contains <code>.admin.</code></li>
            <li>Function carries <code>-- @auth('...admin...')</code> (any ability name containing <code>admin</code>)</li>
          </ul>
          <div class="doc-callout">
            <strong>Plain helper safety:</strong> Plain <code>.lynl</code> functions with neither <code>-- @route</code> nor JSX callers are <strong>never</strong> guessed by convention — they only appear when explicitly annotated with <code>-- @admin(...)</code>.
          </div>

          <div class="doc-sub">{{icon:terminal:14}}<span>How Unspecified Metadata Is Inferred</span></div>
          <div class="tbl-wrap" style="border:1px solid var(--border);border-radius:3px;margin:8px 0 14px"><table>
            <thead><tr><th>Property</th><th>Inference Rule When Omitted</th></tr></thead>
            <tbody>
              <tr><td><code>group</code></td><td>First non-placeholder URL segment after skipping leading <code>api</code> / <code>admin</code> (e.g. <code>/api/admin/reports/summary</code> → <strong>Reports</strong>); for RPCs, the name of their file (skipping <code>ui</code>, <code>api</code>, <code>actions</code>, <code>admin</code>, <code>pages</code>, <code>components</code>, <code>index</code>); fallback <strong>General</strong>.</td></tr>
              <tr><td><code>type</code></td><td>
                1) <code>UploadedFile</code> + <code>import|csv|bulk</code> (or <code>import_*</code>) → <code>import</code><br>
                2) Name matches <code>stats|metrics|kpi|summary|overview|counts</code> → <code>stats</code><br>
                3) Name matches <code>audit|log|logs|activity|activities|events|feed|history</code> → <code>log</code><br>
                4) Name matches <code>chart|breakdown|series|trend|distribution</code> → <code>chart</code><br>
                5) Name matches <code>health|status|info|config|detail|inspect|get_|show_</code> → <code>detail</code><br>
                6) HTTP <code>GET</code> or <code>list_|all_|search_|find_|browse_|fetch_</code> → <code>table</code><br>
                7) HTTP <code>DELETE</code> or <code>delete_|remove_|purge_|prune_|clear_|reset_|flush_|run_|trigger_|dispatch_|revoke_|suspend_|ban_</code> → <code>action</code><br>
                8) Otherwise: <code>form</code> if it accepts parameters, else <code>action</code>.
              </td></tr>
              <tr><td><code>danger</code> &amp; <code>confirm</code></td><td>Auto-enabled for HTTP <code>DELETE</code> or names matching <code>delete|remove|purge|prune|flush|revoke|reset|drop|destroy|ban|suspend</code>, with default prompt <code>"Are you sure you want to run &lt;Title&gt;?"</code>.</td></tr>
              <tr><td><code>title</code></td><td>Humanized short function name (e.g. <code>list_admin_users</code> → <strong>List Admin Users</strong>).</td></tr>
              <tr><td><code>description</code></td><td>First line of the comment above the function that isn't an annotation.</td></tr>
              <tr><td><code>auto_load</code></td><td><code>true</code> by default for <code>table</code>, <code>stats</code>, <code>log</code>, <code>detail</code>, and <code>chart</code> <strong>only when the function has no required parameters without defaults</strong>; <code>false</code> for <code>form</code>, <code>action</code>, <code>import</code>, <code>custom</code>.</td></tr>
              <tr><td><code>ability</code></td><td>Falls back to the function's <code>-- @auth('ability')</code> automatically if <code>-- @admin(ability=...)</code> is omitted.</td></tr>
            </tbody>
          </table></div>

          <div class="doc-sub">{{icon:shield:14}}<span>Controlling Discovery Scope</span></div>
          {{sample:hidden}}
          {{sample:scope}}
        </div>
      </div>]] },

  { id = "attributes", label = "-- @admin & Lua API", icon = "terminal",
    keywords = "annotation group register app admin options parameters lua api reference",
    html = [[
      <div class="card">
        <div class="card-head"><span>-- @admin(...) Annotation Reference</span><span>all 15 options, on one line</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Option</th><th>Type</th><th>Default</th><th>Behavior</th></tr></thead>
          <tbody>
            <tr><td><code>group</code></td><td><code>string</code></td><td><code>"General"</code></td><td>Top-level tab name. Every distinct group becomes a tab in the topbar.</td></tr>
            <tr><td><code>type</code></td><td><code>string</code></td><td><code>"action"</code></td><td>Renderer: <code>table</code>, <code>stats</code>, <code>chart</code>, <code>log</code>, <code>detail</code>, <code>form</code>, <code>import</code>, <code>action</code>, or <code>custom</code>.</td></tr>
            <tr><td><code>title</code></td><td><code>?string</code></td><td><code>nil</code></td><td>Card &amp; sidebar display title. Defaults to humanized function name.</td></tr>
            <tr><td><code>description</code></td><td><code>string</code></td><td><code>""</code></td><td>Subtitle under the card header. Falls back to the first line of the comment above the function.</td></tr>
            <tr><td><code>icon</code></td><td><code>string</code></td><td><code>""</code></td><td>Built-in SVG icon key (e.g. <code>"upload"</code>, <code>"users"</code>, <code>"shield"</code>). Defaults to the panel type's icon.</td></tr>
            <tr><td><code>order</code></td><td><code>int</code></td><td><code>100</code></td><td>Sort priority within its group tab (lower numbers appear first; ties sort by title).</td></tr>
            <tr><td><code>group_order</code></td><td><code>?int</code></td><td><code>nil</code></td><td>Optional tab-level sort priority when not explicitly configured via <code>Admin.group()</code>.</td></tr>
            <tr><td><code>ability</code></td><td><code>?string</code></td><td><code>nil</code></td><td>Per-item <code>Auth.can(ability)</code> gate. Hides item from schema &amp; blocks direct invoke with HTTP 403. Falls back to <code>-- @auth</code>.</td></tr>
            <tr><td><code>fields</code></td><td><code>table</code></td><td><code>{}</code></td><td>Per-parameter UI overrides keyed by parameter name (<code>type</code>, <code>label</code>, <code>options</code>, <code>placeholder</code>, <code>help</code>, <code>default</code>, <code>required</code>, <code>min</code>, <code>max</code>, <code>step</code>, <code>rows</code>).</td></tr>
            <tr><td><code>columns</code></td><td><code>list</code></td><td><code>{}</code></td><td>Preferred column order for <code>"table"</code> (remaining columns append after), and CSV header columns for <code>"import"</code>'s <strong>Download Template CSV</strong> button.</td></tr>
            <tr><td><code>confirm</code></td><td><code>?string</code></td><td><code>nil</code></td><td>Displays an inline amber confirmation bar with this message before invoking.</td></tr>
            <tr><td><code>danger</code></td><td><code>bool</code></td><td><code>false</code></td><td>Styles the submit button red (<code>.btn.danger</code>) for destructive operations.</td></tr>
            <tr><td><code>auto_load</code></td><td><code>?bool</code></td><td><code>nil</code></td><td><code>nil</code> auto-loads read-only types without required args. Set <code>true</code> or <code>false</code> to override explicitly.</td></tr>
            <tr><td><code>submit_label</code></td><td><code>?string</code></td><td><code>nil</code></td><td>Custom button label (defaults: <code>Load</code>, <code>Fetch</code>, <code>Submit</code>, <code>Run Action</code>, <code>Import CSV</code>, <code>Execute</code>).</td></tr>
            <tr><td><code>hidden</code></td><td><code>bool</code></td><td><code>false</code></td><td>Excludes the endpoint/RPC from <code>/_lyn/admin</code> even when convention discovery or <code>include_all</code> matches.</td></tr>
          </tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>Programmatic APIs — Admin.group() &amp; Admin.register()</span><span>For app/boot.lua &amp; plain Lua modules</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Use <code>Admin.group()</code> to configure tab metadata in one place, and <code>Admin.register()</code> to expose Lua functions that live outside <code>.lynl</code> files. <code>params</code> gives their parameters types; without it the console knows only their names:</p>
          {{sample:register}}
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>Mounting &amp; Configuring app:admin({ ... })</span><span>All 10 options</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Option</th><th>Type</th><th>Default</th><th>Description</th></tr></thead>
          <tbody>
            <tr><td><code>guard</code></td><td><code>function(req)</code></td><td><code>nil</code></td><td>Custom request predicate. Must return strictly <code>true</code>; otherwise returns 403.</td></tr>
            <tr><td><code>ability</code></td><td><code>?string</code></td><td><code>nil</code></td><td>Requires <code>Auth.can(ability)</code>. Unauthenticated users see the login screen (or redirect if <code>built_in_login = false</code>).</td></tr>
            <tr><td><code>authenticate</code></td><td><code>function(name, password, req)</code></td><td><code>nil</code></td><td>Custom login verifier returning a user table, <code>true</code>, or <code>nil</code>/<code>false</code>.</td></tr>
            <tr><td><code>title</code></td><td><code>?string</code></td><td><code>nil</code></td><td>Console title displayed in the topbar, page <code>&lt;title&gt;</code>, and login card. By default the <code>name</code> in lyn.json followed by “Admin” (<code>Acme Admin</code>), or <code>Lyn Admin</code> without a name.</td></tr>
            <tr><td><code>built_in_login</code></td><td><code>bool</code></td><td><code>true</code></td><td>Render the built-in Studio-styled login page vs. HTTP 302 redirecting guests to <code>Auth.login_redirect()</code>.</td></tr>
            <tr><td><code>require_login</code></td><td><code>?bool</code></td><td><code>nil</code></td><td>Force login even in dev loopback mode (<code>true</code>) or let loopback dev browse directly (<code>false</code>). Default <code>nil</code> auto-enables login when an auth backend is configured.</td></tr>
            <tr><td><code>auto_discover</code></td><td><code>bool</code></td><td><code>true</code></td><td>Enable zero-config discovery for <code>/api/admin*</code>, <code>admin_*</code>, <code>.admin.</code> modules, and <code>-- @auth('...admin...')</code>.</td></tr>
            <tr><td><code>include_all</code></td><td><code>bool</code></td><td><code>false</code></td><td>Discover every endpoint and public RPC in the project (except those with <code>hidden=true</code>).</td></tr>
            <tr><td><code>allowed_hosts</code></td><td><code>list</code></td><td><code>{}</code></td><td>Explicit Host header allow-list (merged with comma-separated <code>LYN_ADMIN_HOSTS</code> env var).</td></tr>
            <tr><td><code>prefix</code></td><td><code>string</code></td><td><code>"/_lyn/admin"</code></td><td>Custom mount URL prefix (e.g. <code>"/internal/admin"</code>).</td></tr>
          </tbody>
        </table></div>
      </div>]] },

  { id = "groups", label = "Groups, Tabs & SVG Icons", icon = "folder",
    keywords = "tabs group order group_order slug icon svg gallery focus raw json refresh",
    html = [[
      <div class="card">
        <div class="card-head"><span>Grouping Items into Tabs &amp; Sort Precedence</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Every distinct <code>group</code> value becomes a top-level tab in the topbar and a clickable card on the Overview screen. Group names are matched case-insensitively when merging <code>Admin.group(...)</code> metadata with item annotations.</p>
          <div class="doc-sub">{{icon:layers:14}}<span>Sorting Rules</span></div>
          <ul style="margin:4px 0 14px;padding-left:20px;line-height:1.8">
            <li><strong>Tab order:</strong> <code>Admin.group(..., { order = N })</code> wins first; otherwise the lowest <code>group_order</code> among items in that group; otherwise the lowest item <code>order</code>; ties break alphabetically by group name.</li>
            <li><strong>Item order inside a tab:</strong> Ascending <code>order</code> (default <code>100</code>), then alphabetical by <code>title</code>.</li>
            <li><strong>Auto-icon fallback:</strong> When <code>icon</code> is omitted, group tabs infer an SVG icon from their name: <code>dash</code>/<code>over</code> → <code>dashboard</code>, <code>user</code>/<code>team</code>/<code>member</code> → <code>users</code>, <code>task</code>/<code>audit</code>/<code>order</code> → <code>tasks</code>, <code>op</code>/<code>maint</code>/<code>sys</code>/<code>set</code> → <code>settings</code>, <code>mail</code>/<code>notif</code> → <code>mail</code>, <code>db</code>/<code>data</code> → <code>database</code>, else <code>folder</code>.</li>
          </ul>
          {{sample:groups}}
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>Interactive Built-in SVG Icon Gallery</span><span>23 icons · click any icon to copy key</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Lyn Admin uses crisp inline SVG icons only (zero emojis). Click any tile below to copy its icon name for <code>Admin.group(..., { icon = "..." })</code> or <code>-- @admin(icon="...")</code>:</p>
          <div class="icon-grid"><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;dashboard&quot;)" title="Click to copy 'dashboard'">{{icon:dashboard:16}}<span>dashboard</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;users&quot;)" title="Click to copy 'users'">{{icon:users:16}}<span>users</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;tasks&quot;)" title="Click to copy 'tasks'">{{icon:tasks:16}}<span>tasks</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;settings&quot;)" title="Click to copy 'settings'">{{icon:settings:16}}<span>settings</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;table&quot;)" title="Click to copy 'table'">{{icon:table:16}}<span>table</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;stats&quot;)" title="Click to copy 'stats'">{{icon:stats:16}}<span>stats</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;chart&quot;)" title="Click to copy 'chart'">{{icon:chart:16}}<span>chart</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;form&quot;)" title="Click to copy 'form'">{{icon:form:16}}<span>form</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;action&quot;)" title="Click to copy 'action'">{{icon:action:16}}<span>action</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;log&quot;)" title="Click to copy 'log'">{{icon:log:16}}<span>log</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;detail&quot;)" title="Click to copy 'detail'">{{icon:detail:16}}<span>detail</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;import&quot;)" title="Click to copy 'import'">{{icon:import:16}}<span>import</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;upload&quot;)" title="Click to copy 'upload'">{{icon:upload:16}}<span>upload</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;download&quot;)" title="Click to copy 'download'">{{icon:download:16}}<span>download</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;shield&quot;)" title="Click to copy 'shield'">{{icon:shield:16}}<span>shield</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;database&quot;)" title="Click to copy 'database'">{{icon:database:16}}<span>database</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;mail&quot;)" title="Click to copy 'mail'">{{icon:mail:16}}<span>mail</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;key&quot;)" title="Click to copy 'key'">{{icon:key:16}}<span>key</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;layers&quot;)" title="Click to copy 'layers'">{{icon:layers:16}}<span>layers</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;folder&quot;)" title="Click to copy 'folder'">{{icon:folder:16}}<span>folder</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;terminal&quot;)" title="Click to copy 'terminal'">{{icon:terminal:16}}<span>terminal</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;spreadsheet&quot;)" title="Click to copy 'spreadsheet'">{{icon:spreadsheet:16}}<span>spreadsheet</span></button><button type="button" class="icon-tile" onclick="copyIconName(this, &quot;book&quot;)" title="Click to copy 'book'">{{icon:book:16}}<span>book</span></button></div>
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>Tab Ergonomics &amp; Automatic Sibling Refresh</span></div>
        <div class="pad">
          <ul style="margin:0;padding-left:20px;line-height:1.85">
            <li><strong>Automatic sibling refresh:</strong> Whenever a <code>form</code>, <code>action</code>, or <code>import</code> succeeds inside a group tab, every auto-loaded read panel (<code>table</code>, <code>stats</code>, <code>chart</code>, <code>log</code>, <code>detail</code>) in that same group automatically re-fetches so your UI stays immediately in sync.</li>
            <li><strong>Focus mode:</strong> Click <strong>Focus</strong> on any card (or select an item in the left sidebar) to isolate that single endpoint/RPC with a bookmarkable URL hash (<code>#group/item:...</code>).</li>
            <li><strong>Raw JSON inspection:</strong> Every executed panel includes a <strong>Raw JSON</strong> / <strong>View Rendered</strong> toggle plus HTTP status code and latency timing (<code>HTTP 200 · 14.2 ms</code>).</li>
            <li><strong>Contextual Tab Docs:</strong> Click <strong>Tab Docs</strong> in any group tab header to inspect the exact items, configuration, and copyable boilerplate for that tab.</li>
          </ul>
        </div>
      </div>]] },

  { id = "types", label = "Panel Types & Return Shapes", icon = "table",
    keywords = "stats table chart log detail form action import custom json rows badge color status",
    html = [[
      <div class="card">
        <div class="card-head"><span>All 9 Admin Panel Types</span><span>lyn.admin.admin constants</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Constant</th><th>Value</th><th>Default Auto-Load</th><th>Rendered UI</th><th>Expected Return Shape</th></tr></thead>
          <tbody>
            <tr><td><code>Admin.STATS</code></td><td><code>"stats"</code></td><td><span class="badge b-get">Yes</span></td><td>KPI stat grid + boolean colors + nested sub-tables</td><td>Flat scalar object + optional nested arrays of row objects</td></tr>
            <tr><td><code>Admin.TABLE</code></td><td><code>"table"</code></td><td><span class="badge b-get">Yes</span></td><td>Searchable, sortable, paginated (25/pg) table + Export/Import CSV</td><td>Array of row objects, or wrapper with <code>items</code>/<code>data</code>/<code>rows</code>/etc.</td></tr>
            <tr><td><code>Admin.CHART</code></td><td><code>"chart"</code></td><td><span class="badge b-get">Yes</span></td><td>Proportional horizontal bars with share % &amp; optional custom colors</td><td>List of <code>{label, value, color?}</code> or flat <code>{key: number}</code> map</td></tr>
            <tr><td><code>Admin.LOG</code></td><td><code>"log"</code></td><td><span class="badge b-get">Yes</span></td><td>Chronological audit stream with live log filter &amp; status badges</td><td>Array of event/log objects (same unwrapping as <code>TABLE</code>)</td></tr>
            <tr><td><code>Admin.DETAIL</code></td><td><code>"detail"</code></td><td><span class="badge b-get">Yes</span></td><td>Two-column key/value property inspector + nested JSON blocks</td><td>JSON object</td></tr>
            <tr><td><code>Admin.FORM</code></td><td><code>"form"</code></td><td><span class="badge b-warn">No</span></td><td>Auto-generated typed form + HTTP 422 inline field errors</td><td>Any JSON object/array (refreshes sibling auto-load panels)</td></tr>
            <tr><td><code>Admin.IMPORT</code></td><td><code>"import"</code></td><td><span class="badge b-warn">No</span></td><td>.csv dropzone, Paste CSV, live preview, Download Template, Dry Run</td><td>Summary object (rendered as KPI stats + nested error/created tables)</td></tr>
            <tr><td><code>Admin.ACTION</code></td><td><code>"action"</code></td><td><span class="badge b-warn">No</span></td><td>Operational trigger + optional <code>danger</code> button &amp; inline <code>confirm</code></td><td>Any JSON summary (refreshes sibling auto-load panels)</td></tr>
            <tr><td><code>Admin.CUSTOM</code></td><td><code>"custom"</code></td><td><span class="badge b-warn">No</span></td><td>Smart fallback (table if rows, detail if object, else JSON)</td><td>Any JSON value</td></tr>
          </tbody>
        </table></div>
      </div>

      <div class="doc-grid2">
        <div class="card" style="margin-bottom:0">
          <div class="card-head"><span>Admin.STATS Return Shape</span><span class="badge b-get">stats</span></div>
          <div class="pad">
            <p class="muted" style="margin-top:0">Top-level scalar properties render as KPI <code>.stat</code> cards (booleans color green <strong>Yes</strong> / red <strong>No</strong>). Any top-level array of objects automatically renders below as a labeled breakdown table:</p>
            {{sample:stats}}
          </div>
        </div>
        <div class="card" style="margin-bottom:0">
          <div class="card-head"><span>Admin.TABLE &amp; Admin.LOG Return Shape</span><span class="badge b-post">table / log</span></div>
          <div class="pad">
            <p class="muted" style="margin-top:0">Return either a plain list of row objects OR an object wrapping rows under any of these auto-detected keys: <code>items</code>, <code>data</code>, <code>rows</code>, <code>records</code>, <code>entries</code>, <code>logs</code>, <code>events</code>, <code>users</code>, <code>tasks</code>, <code>results</code> (or any first array property):</p>
            {{sample:table}}
          </div>
        </div>
        <div class="card" style="margin-bottom:0">
          <div class="card-head"><span>Admin.CHART Return Shape</span><span class="badge b-get">chart</span></div>
          <div class="pad">
            <p class="muted" style="margin-top:0">Auto-detects label key (<code>label</code>, <code>name</code>, <code>title</code>, <code>category</code>, <code>status</code>, <code>column</code>, <code>role</code>, <code>key</code>), value key (<code>value</code>, <code>count</code>, <code>total</code>, <code>amount</code>, <code>points</code>, <code>score</code>, <code>pct</code>), and optional CSS <code>color</code>. Also accepts a flat <code>{label: number}</code> object:</p>
            {{sample:chart}}
          </div>
        </div>
        <div class="card" style="margin-bottom:0">
          <div class="card-head"><span>Admin.DETAIL &amp; Admin.ACTION</span><span class="badge b-warn">detail / action</span></div>
          <div class="pad">
            <p class="muted" style="margin-top:0"><code>DETAIL</code> renders a two-column key/value table with nested objects formatted as scrollable JSON. <code>ACTION</code> supports <code>danger=true</code> and an inline amber <code>confirm</code> prompt before firing:</p>
            {{sample:action}}
          </div>
        </div>
      </div>

      <div class="card" style="margin-top:14px">
        <div class="card-head"><span>Live Semantic Badge Auto-Coloring</span><span>In Tables, Logs, Stats &amp; Detail cells</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Cell values matching common status or severity keywords are automatically highlighted with semantic badges (booleans render green <code>true</code> / red <code>false</code>):</p>
          <div class="doc-sub" style="font-size:12px">Positive / Healthy (green)</div>
          <div class="badge-list"><span class="badge b-get">active</span><span class="badge b-get">completed</span><span class="badge b-get">ok</span><span class="badge b-get">done</span><span class="badge b-get">open</span><span class="badge b-get">enabled</span><span class="badge b-get">pass</span><span class="badge b-get">admin</span><span class="badge b-get">approved</span><span class="badge b-get">true</span></div>
          <div class="doc-sub" style="font-size:12px">In-Flight / Caution (amber)</div>
          <div class="badge-list"><span class="badge b-warn">pending</span><span class="badge b-warn">warning</span><span class="badge b-warn">warn</span><span class="badge b-warn">medium</span><span class="badge b-warn">lead</span><span class="badge b-warn">delayed</span><span class="badge b-warn">in progress</span><span class="badge b-warn">draft</span></div>
          <div class="doc-sub" style="font-size:12px">Error / Destructive / High Priority (red)</div>
          <div class="badge-list"><span class="badge b-err">failed</span><span class="badge b-err">error</span><span class="badge b-err">deleted</span><span class="badge b-err">blocked</span><span class="badge b-err">suspended</span><span class="badge b-err">rejected</span><span class="badge b-err">critical</span><span class="badge b-err">high</span><span class="badge b-err">false</span></div>
        </div>
      </div>]] },

  { id = "fields", label = "Forms, Fields & Validation", icon = "form",
    keywords = "form input param select checkbox number date email password textarea json validate 422 errors path query body",
    html = [[
      <div class="card">
        <div class="card-head"><span>How Parameters Bind Across Transports</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Parameter Role</th><th>Transport Source</th><th>Example</th></tr></thead>
          <tbody>
            <tr><td>Route placeholder <code>{user_id}</code></td><td>URL Path substitution</td><td><code>-- @route("PATCH", "/api/admin/users/{user_id}/role")</code> → URL-encoded into path</td></tr>
            <tr><td><code>GET</code> / <code>DELETE</code> endpoint params</td><td>URL Query string</td><td><code>?role=admin&amp;search=maya</code> (empty optional fields omitted)</td></tr>
            <tr><td><code>POST</code> / <code>PUT</code> / <code>PATCH</code> params</td><td>JSON request body</td><td><code>{"name":"Ada","email":"ada@example.com"}</code></td></tr>
            <tr><td><code>-- @param file UploadedFile</code> + sibling args</td><td><code>multipart/form-data</code></td><td>The function gets the uploaded file; sibling <code>int</code>/<code>float</code>/<code>bool</code> params are converted from text by their type</td></tr>
            <tr><td>Public RPC &amp; Admin-Only RPC params</td><td>Named <code>args</code> object</td><td>Sent as JSON <code>{fn/id, args: {...}}</code> to <code>/_lyn/rpc</code> or <code>{{prefix}}/api/invoke</code></td></tr>
            <tr><td><code>-- @param req Request</code></td><td><em>Server-injected (hidden)</em></td><td>Automatically supplied by Lyn — never rendered as a form input</td></tr>
          </tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>Automatic Type &amp; Parameter-Name Input Inference</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Type or Parameter Name Pattern</th><th>Inferred Control</th><th>Notes</th></tr></thead>
          <tbody>
            <tr><td><code>bool</code></td><td><code>checkbox</code></td><td>Always submitted as boolean (coerced on multipart forms too)</td></tr>
            <tr><td><code>int</code> / <code>float</code></td><td><code>number</code></td><td>Auto-sets <code>step="1"</code> for <code>int</code>, <code>step="any"</code> for <code>float</code></td></tr>
            <tr><td><code>table</code></td><td><code>json</code> (<code>&lt;textarea&gt;</code>)</td><td>Validated and parsed with <code>JSON.parse()</code> before sending</td></tr>
            <tr><td><code>UploadedFile</code></td><td><code>file</code> / CSV Dropzone</td><td>Uses interactive CSV Dropzone on <code>"import"</code> panels, standard file input elsewhere</td></tr>
            <tr><td>Name contains <code>password</code>, <code>passwd</code>, <code>secret</code>, <code>token</code></td><td><code>password</code></td><td>Masked input</td></tr>
            <tr><td>Name contains <code>email</code></td><td><code>email</code></td><td>Email input</td></tr>
            <tr><td>Name matches <code>date</code>, <code>*_date</code>, <code>due_date</code>, <code>start_date</code>, <code>end_date</code></td><td><code>date</code></td><td>Native date picker</td></tr>
            <tr><td>Name matches <code>url</code>, <code>*_url</code>, <code>website</code>, <code>endpoint</code>, <code>webhook</code></td><td><code>url</code></td><td>URL input</td></tr>
            <tr><td>Name contains <code>body</code>, <code>content</code>, <code>description</code>, <code>notes</code>, <code>bio</code>, <code>message</code>, <code>reason</code>, <code>sql</code>, <code>json</code>, <code>payload</code>, <code>markdown</code>, <code>html</code></td><td><code>textarea</code></td><td>Full-width multi-line text area</td></tr>
            <tr><td>Anything else</td><td><code>text</code></td><td>Standard single-line text input</td></tr>
          </tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>Field Override Schema (fields={...}) &amp; HTTP 422 Validation</span></div>
        <div class="pad">
          <div class="tbl-wrap" style="border:1px solid var(--border);border-radius:3px;margin-bottom:14px"><table>
            <thead><tr><th>Key</th><th>Type</th><th>Effect</th></tr></thead>
            <tbody>
              <tr><td><code>type</code></td><td><code>string</code></td><td>Force input type: <code>text</code>, <code>email</code>, <code>password</code>, <code>number</code>, <code>date</code>, <code>url</code>, <code>textarea</code>, <code>select</code>, <code>checkbox</code>, <code>json</code>, <code>file</code>.</td></tr>
              <tr><td><code>label</code></td><td><code>string</code></td><td>Custom field label (defaults to humanized parameter name).</td></tr>
              <tr><td><code>options</code></td><td><code>table</code></td><td>Turns the field into a <code>&lt;select&gt;</code> automatically. Accepts 3 formats: <code>{"admin", "member"}</code>, <code>{SFL="SprintFlow"}</code> (sorted by key), or <code>{ {value="1", label="One"} }</code>.</td></tr>
              <tr><td><code>placeholder</code> / <code>help</code></td><td><code>string</code></td><td>Input placeholder text and muted caption rendered below the control.</td></tr>
              <tr><td><code>default</code> / <code>required</code></td><td><code>mixed</code> / <code>bool</code></td><td>Override the default value or required asterisk flag.</td></tr>
              <tr><td><code>min</code> / <code>max</code> / <code>step</code> / <code>rows</code></td><td><code>number|string</code></td><td>HTML numeric bounds/step or <code>&lt;textarea rows&gt;</code> height.</td></tr>
            </tbody>
          </table></div>
          <div class="doc-sub">{{icon:check:14}}<span>Inline HTTP 422 Field Validation</span></div>
          <p class="muted" style="margin:0 0 8px">Admin forms render with <code>novalidate</code> so server-side <code>validate(...)</code> errors (HTTP <code>422</code> with <code>{errors: {field: [...]}}</code>) highlight the exact invalid fields inline without wiping user input:</p>
          {{sample:validation}}
        </div>
      </div>]] },

  { id = "csv", label = "CSV Import & Export", icon = "upload",
    keywords = "csv import export upload dropzone paste preview template dry_run UploadedFile multipart bom",
    html = [[
      <div class="card">
        <div class="card-head"><span>Built-in CSV Import &amp; Export Workflow</span><span class="badge b-warn">Admin.IMPORT</span></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Declare an endpoint with <code>type="import"</code> and a <code>-- @param file UploadedFile</code> to unlock the complete CSV import studio inside any group tab:</p>
          <div class="doc-flow">
            <div class="doc-step">
              <div class="doc-step-title">{{icon:download:13}}<span>Download Template</span></div>
              <div class="doc-step-body">Declaring <code>columns={"name", "email", ...}</code> automatically enables a <strong>Download Template CSV</strong> button with pre-filled headers.</div>
            </div>
            <div class="doc-arrow">{{icon:arrow-right:15}}</div>
            <div class="doc-step">
              <div class="doc-step-title">{{icon:upload:13}}<span>Upload or Paste CSV</span></div>
              <div class="doc-step-body">Users can drag-and-drop a <code>.csv</code> file, browse disk, or switch to <strong>Paste CSV</strong> (converted to a <code>multipart/form-data</code> file upload automatically).</div>
            </div>
            <div class="doc-arrow">{{icon:arrow-right:15}}</div>
            <div class="doc-step">
              <div class="doc-step-title">{{icon:spreadsheet:13}}<span>Live Preview</span></div>
              <div class="doc-step-body">An RFC-4180 client-side parser previews the first 5 rows + row/column counts before anything touches the database.</div>
            </div>
            <div class="doc-arrow">{{icon:arrow-right:15}}</div>
            <div class="doc-step">
              <div class="doc-step-title">{{icon:check:13}}<span>Dry Run &amp; Sync</span></div>
              <div class="doc-step-body">Supports <code>-- @param dry_run bool</code> validation passes, renders summary KPI cards + error tables, and auto-refreshes sibling tables.</div>
            </div>
          </div>
          <div class="doc-callout ok">
            <strong>Automatic Table Pairing:</strong> Whenever a <code>"table"</code> and an <code>"import"</code> share the same <code>group</code>, the table toolbar automatically shows an <strong>Import CSV</strong> jump button right beside <strong>Export CSV</strong>.
          </div>
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>Production-Ready CSV Import Endpoint Recipe</span><span>POST /api/admin/users/import</span></div>
        <div class="pad">
          {{sample:import}}
        </div>
      </div>]] },

  { id = "rbac", label = "Permissions & RBAC", icon = "shield",
    keywords = "permission object role group user group granular access control isAllowed is_allowed jsx div component matrix wildcard",
    html = [[
      <div class="card">
        <div class="card-head"><span>Granular Access Control — Permission Objects, Roles &amp; User Groups</span><button class="btn sec sm" onclick="switchTab('rbac', 'roles')">{{icon:shield:12}}<span>Open Access Control Tab</span></button></div>
        <div class="pad">
          <p class="muted" style="margin-top:0">Lyn supports fine-grained, zero-boilerplate RBAC where developers declare named <strong>Permission Objects</strong> directly in components and JSX, while administrators create <strong>Roles</strong>, check granular permissions on each role, and assign Roles to <strong>User Groups</strong> in the <strong>Access Control</strong> tab.</p>
          <div class="doc-flow">
            <div class="doc-step">
              <div class="doc-step-title">{{icon:key:13}}<span>1. Permission Objects</span></div>
              <div class="doc-step-body">Auto-discovered from <code>&lt;div permission="key"&gt;</code>, <code>-- @permission('key')</code>, <code>is_allowed('key')</code>, or <code>Permissions.define()</code>.</div>
            </div>
            <div class="doc-arrow">{{icon:arrow-right:15}}</div>
            <div class="doc-step">
              <div class="doc-step-title">{{icon:shield:13}}<span>2. Admin Roles</span></div>
              <div class="doc-step-body">Admins create Roles (e.g. <em>Sprint Lead</em>, <em>Billing Ops</em>) and check individual Permission Objects or wildcards (<code>tasks.*</code>, <code>*</code>).</div>
            </div>
            <div class="doc-arrow">{{icon:arrow-right:15}}</div>
            <div class="doc-step">
              <div class="doc-step-title">{{icon:users:13}}<span>3. User Groups</span></div>
              <div class="doc-step-body">Admins create User Groups (e.g. <em>Engineering</em>), assign one or more Roles to the group, and add Users to the group.</div>
            </div>
            <div class="doc-arrow">{{icon:arrow-right:15}}</div>
            <div class="doc-step">
              <div class="doc-step-title">{{icon:check:13}}<span>4. SSR + Browser Eval</span></div>
              <div class="doc-step-body">Enforced server-side during SSR/endpoints AND hydrated via <code>&lt;meta name="lyn-permissions"&gt;</code> for reactive browser updates.</div>
            </div>
          </div>
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>4 Ways Developers Define &amp; Enforce Permission Objects</span><span>Auto-discovered into Access Control</span></div>
        <div class="pad">
          <div class="doc-sub">{{icon:terminal:14}}<span>1. JSX Element Tag &amp; Component Tag: &lt;div permission="key"&gt;</span></div>
          <p class="muted" style="margin:0 0 8px">Attach <code>permission="permission_key"</code> to any HTML element or component tag. Unauthorized elements are omitted cleanly from both SSR HTML and reactive browser renders (no <code>permission</code> attribute leaks to the DOM):</p>
          {{sample:jsx}}

          <div class="doc-sub">{{icon:layers:14}}<span>2. Component / Endpoint Annotation: -- @permission('key')</span></div>
          <p class="muted" style="margin:0 0 8px">Write <code>-- @permission(...)</code> above a component (skips render or shows <code>fallback</code> when denied), page component, <code>-- @route</code> endpoint, or RPC server function (returns HTTP 401/403):</p>
          {{sample:annotation}}

          <div class="doc-sub">{{icon:form:14}}<span>3. Top Component Body &amp; 4. JSX Flow: is_allowed()</span></div>
          <p class="muted" style="margin:0 0 8px">Call <code>is_allowed('key')</code> (or <code>isAllowed('key')</code>) anywhere in the top body of a component, inside JSX <code>{...}</code> expressions (both SSR and reactive JS!), or inside server functions:</p>
          {{sample:flow}}

          <div class="doc-callout ok">
            <strong>Wildcards &amp; Programmatic API:</strong> Granting <code>*</code> allows every permission; granting <code>tasks.*</code> allows every key under <code>tasks.</code>. You can also register permissions or seed roles programmatically in <code>app/boot.lua</code> via <code>Permissions.define()</code>, <code>Permissions.save_role()</code>, and <code>Permissions.save_group()</code>.
          </div>
        </div>
      </div>]] },

  { id = "security", label = "Login, Auth & Troubleshooting", icon = "key",
    keywords = "login logout password auth ability guard production env localhost dev-login csrf headers rate limit troubleshoot faq",
    html = [[
      <div class="card">
        <div class="card-head"><span>Built-in Admin Routes &amp; Security Endpoints</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Endpoint</th><th>Purpose</th><th>Protection</th></tr></thead>
          <tbody>
            <tr><td><code>GET {{prefix}}</code></td><td>Admin Console SPA (or Login page when unauthenticated)</td><td>Host allow-list + Auth/Guard + <code>no-store</code> + <code>X-Frame-Options: DENY</code></td></tr>
            <tr><td><code>GET {{prefix}}/login</code></td><td>Standalone Studio-styled Sign-In screen (+ Localhost Admin Picker in dev)</td><td>Host allow-list + Loopback check</td></tr>
            <tr><td><code>POST {{prefix}}/api/login</code></td><td>Email/username + password authentication</td><td><code>X-Lyn-Admin: 1</code> + Same-Origin + Rate Limit (<code>10 / 60s</code> per address, <code>20 / 5 min</code> per account) + Session regeneration</td></tr>
            <tr><td><code>POST {{prefix}}/api/dev-login</code></td><td>One-click localhost sign-in for <code>admin</code>-role accounts</td><td><strong>Only in development on this machine</strong>: no access rule configured, loopback address and Host, not through a proxy or tunnel; admin role only</td></tr>
            <tr><td><code>POST {{prefix}}/api/logout</code></td><td>Clears the Admin &amp; <code>Auth</code> session</td><td><code>X-Lyn-Admin: 1</code> + Same-Origin</td></tr>
            <tr><td><code>GET {{prefix}}/api/schema</code></td><td>Returns groups, items, params, and session metadata</td><td><code>X-Lyn-Admin: 1</code> + Same-Origin + Auth/Guard + Per-item ability filter</td></tr>
            <tr><td><code>POST {{prefix}}/api/invoke</code></td><td>Invokes admin-only <code>.lynl</code> functions &amp; <code>Admin.register()</code> callables</td><td><code>X-Lyn-Admin: 1</code> + Same-Origin + Auth/Guard + Per-item ability + target <code>-- @auth</code>/<code>-- @rate_limit</code>/<code>-- @middleware</code></td></tr>
          </tbody>
        </table></div>
      </div>

      <div class="card">
        <div class="card-head"><span>Credential Priority, Localhost Picker &amp; Production Recipes</span><span>Fail-closed in production</span></div>
        <div class="pad">
          <div class="doc-sub">{{icon:key:14}}<span>Login Verification Order</span></div>
          <ol style="margin:4px 0 14px;padding-left:20px;line-height:1.8">
            <li><strong>Custom <code>authenticate</code> callback</strong> passed to <code>app:admin({ authenticate = function(name, password, req) ... end })</code></li>
            <li><strong>Environment credentials</strong>: <code>LYN_ADMIN_PASSWORD_HASH</code> (preferred: what <code>Auth.hash()</code> makes, PBKDF2-SHA256) or <code>LYN_ADMIN_PASSWORD</code> + optional <code>LYN_ADMIN_EMAIL</code> / <code>LYN_ADMIN_USER</code> (defaults to <code>admin</code>)</li>
            <li><strong>Database <code>users</code> table via <code>lyn.auth.auth</code></strong>: looks in the table and password column of <code>Auth.configure()</code> (<code>users</code>, <code>password_hash</code>) with constant-time dummy-hash protection</li>
          </ol>

          <div class="doc-callout warn">
            <strong>Localhost Dev Quick Admin Sign-In:</strong> While you develop on this machine, the login screen lists the database accounts whose <code>role</code> is <code>admin</code>, <code>super</code>, <code>superadmin</code>, <code>super_admin</code> or <code>owner</code> for one-click sign-in. It is there only while all of this holds: <code>APP_ENV</code> isn't <code>production</code>; no <code>guard</code>, <code>ability</code>, <code>authenticate</code> or <code>LYN_ADMIN_PASSWORD*</code> says who may come in; the request comes from this machine and asks for <code>localhost</code>, <code>*.localhost</code> or a loopback address; and nothing says that a proxy or a tunnel passed it on. Otherwise the endpoint answers 403.
          </div>

          <div class="doc-sub">{{icon:shield:14}}<span>Production Configuration (4 Supported Patterns)</span></div>
          <p class="muted" style="margin:0 0 8px">When <code>APP_ENV=production</code>, calling <code>app:admin()</code> without <code>ability</code>, <code>guard</code>, <code>authenticate</code>, or <code>LYN_ADMIN_PASSWORD*</code> raises an error (fail-closed):</p>
          {{sample:production}}
        </div>
      </div>

      <div class="card">
        <div class="card-head"><span>Troubleshooting &amp; Common Gotchas</span><span>Quick Diagnostics</span></div>
        <div class="tbl-wrap"><table>
          <thead><tr><th>Symptom</th><th>Cause</th><th>Fix</th></tr></thead>
          <tbody>
            <tr><td><strong>Endpoint did not appear in Admin</strong></td><td>Path isn't under <code>/api/admin*</code>, name doesn't start with <code>admin_</code>, or it has no <code>-- @admin</code> annotation (plain <code>.lynl</code> helpers without <code>-- @route</code> require explicit <code>-- @admin</code>).</td><td>Add <code>-- @admin(group="...", type="table")</code> above the function, or check <code>auto_discover</code> / <code>hidden=true</code>.</td></tr>
            <tr><td><strong>Table or Stats card did not auto-load</strong></td><td>One or more parameters are required with no default value, so Lyn waits for user input first.</td><td>Provide a default (e.g. <code>-- @param project string = "SFL"</code>) or set <code>auto_load=true</code> on <code>-- @admin</code>.</td></tr>
            <tr><td><strong>Item visible in dev but missing in production</strong></td><td>Current signed-in user does not satisfy the item's <code>ability</code> or <code>-- @auth('...')</code> gate.</td><td>Ensure the user passes <code>Auth.can(ability)</code>; per-item gates hide restricted items from <code>/api/schema</code> and block <code>/api/invoke</code> with 403.</td></tr>
            <tr><td><strong>CSV Import button missing on Table toolbar</strong></td><td>No <code>"import"</code> item exists in the same <code>group</code> as the <code>"table"</code>.</td><td>Add a <code>POST</code> endpoint with <code>type="import"</code> in the exact same <code>group</code> name.</td></tr>
            <tr><td><strong>CSV Import takes <code>dry_run</code> for text</strong></td><td>The parameter has no type, so the text of the form field arrives as it is.</td><td>Write <code>-- @param file UploadedFile</code> and <code>-- @param dry_run bool = false</code> above the function: multipart text becomes a <code>bool</code>/<code>int</code>/<code>float</code> by its type.</td></tr>
            <tr><td><strong><code>app:admin()</code> raises an error in production</strong></td><td>Fail-closed guard prevents unauthenticated admin consoles when <code>APP_ENV=production</code>.</td><td>Pass <code>ability</code>, <code>authenticate</code>, or <code>guard</code>, or set <code>LYN_ADMIN_PASSWORD_HASH</code> in <code>.env</code>.</td></tr>
            <tr><td><strong>403 "Lyn Admin does not answer to Host '...'"</strong></td><td>In development only <code>localhost</code>, <code>*.localhost</code> and IP addresses are answered, with a password too (this keeps other sites from reaching the console through a name of theirs). Elsewhere: <code>allowed_hosts</code> or <code>LYN_ADMIN_HOSTS</code> lists other names.</td><td>Pass <code>allowed_hosts = { "staging.example.com" }</code> or set <code>LYN_ADMIN_HOSTS=staging.example.com</code> in <code>.env</code>.</td></tr>
          </tbody>
        </table></div>
      </div>]] },

}

local function code_block(name)
  return '<div class="code-wrap">{{copy}}<pre>' .. str.escape_html(M.SAMPLES[name][2]) .. "</pre></div>"
end

local sections

-- { { id, label, icon, keywords, html }, ... }
function M.sections()
  if not sections then
    sections = json.array({})
    for i, s in ipairs(SECTIONS) do
      sections[i] = { id = s.id, label = s.label, icon = s.icon, keywords = s.keywords,
        html = (s.html:gsub("{{sample:([%w_]+)}}", code_block)) }
    end
  end
  return sections
end

return M
