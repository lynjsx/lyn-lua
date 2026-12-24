-- Lyn Studio (/_lyn/studio): the developer's view of a running app, in development only. The page is the same file in
-- every Lyn port (lua/lyn/dev/ui/studio.html); this answers its API, as lyn-php's docs/studio-api.md describes it.
--
-- Who may use it: a request made on this computer (lyn.http.local_visitor), or one the app's own guard lets in. Never
-- a page of another website: Host, Origin and Sec-Fetch-Site are checked first, and everything that changes something
-- is a POST with a header no other site can send.
local ActivityStore = require("lyn.dev.activity_store")
local Attributes = require("lyn.http.attributes")
local Auth = require("lyn.auth.auth")
local Cache = require("lyn.cache")
local Db = require("lyn.db.db")
local Env = require("lyn.config.env")
local JsonBody = require("lyn.http.json_body")
local Live = require("lyn.live.live")
local LocalVisitor = require("lyn.http.local_visitor")
local Mask = require("lyn.dev.mask")
local Mesh = require("lyn.service.mesh")
local Migrator = require("lyn.db.migrator")
local PortInfo = require("lyn.dev.port_info")
local Queue = require("lyn.queue.queue")
local RemoteDemo = require("lyn.dev.remote_demo")
local RemoteRegistry = require("lyn.ui.remote_registry")
local Response = require("lyn.http.response")
local RpcError = require("lyn.runtime.rpc_error")
local Scaffold = require("lyn.ui.scaffold")
local Schema = require("lyn.db.schema")
local ServiceAuth = require("lyn.service.service_auth")
local SharedUi = require("lyn.dev.shared_ui")
local SourceFile = require("lyn.compiler.source_file")
local SqlGuard = require("lyn.dev.sql_guard")
local TaskRuns = require("lyn.dev.task_runs")
local Text = require("lyn.dev.text")
local ToolHost = require("lyn.http.tool_host")
local UiKit = require("lyn.ui.ui_kit")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}
M.__index = M

M.PREFIX = "/_lyn/studio"
M.HEADER = "X-Lyn-Studio"
M.HOSTS_ENV = "LYN_STUDIO_HOSTS"
M.QUERY_SECONDS = 30 -- how long a statement of the SQL Runner may take: the dev server answers nobody else meanwhile

local PAGE_HEADERS = {
  ["Content-Type"] = "text/html; charset=utf-8",
  ["Cache-Control"] = "no-store",
  ["X-Content-Type-Options"] = "nosniff",
  ["X-Frame-Options"] = "DENY",
  ["Referrer-Policy"] = "no-referrer",
}

-- Every error and every refusal goes through here: without what is secret in it, and never kept by the browser
local function failed(message, status, headers)
  return Response.json({ error = Mask.message(message) }, status, str.merge({ ["Cache-Control"] = "no-store" }, headers or {}))
end

-- opts: migrations_dir, guard (fn(req) -> true lets the request in, instead of the local-visitor rule), allowed_hosts,
-- global_middlewares (fn() -> names)
function M.new(project, profiler, opts)
  opts = opts or {}
  return setmetatable({
    project = project,
    profiler = profiler,
    migrations_dir = opts.migrations_dir or project.migrations_dir,
    guard = opts.guard,
    allowed_hosts = opts.allowed_hosts or {},
    global_middlewares = opts.global_middlewares,
    activity = ActivityStore.new(project:cache_path()),
  }, M)
end

function M:handles(path)
  return path == M.PREFIX or str.starts_with(path, M.PREFIX .. "/")
end

-- ---------------------------------------------------------------------------------------------------------------
-- Who may ask
-- ---------------------------------------------------------------------------------------------------------------

-- An Origin that isn't this server's own. ("null" is a page without one, such as a sandboxed frame: studio_call
-- refuses it.)
local function origin_problem(req)
  if req:header("origin") == "null" or ToolHost.same_origin(req) then return nil end
  return failed("Cross-origin requests to Lyn Studio are not allowed", 403)
end

function M:_host_problem(req)
  local allowed = ToolHost.allowed(self.allowed_hosts, M.HOSTS_ENV)
  if self.guard ~= nil and next(allowed) == nil then return nil end
  local unknown = ToolHost.unknown(req, allowed, self.guard == nil)
  if not unknown then return nil end
  return failed("Lyn Studio doesn't answer to the host name '" .. unknown
    .. "': only to localhost, *.localhost, IP addresses, and the names in " .. M.HOSTS_ENV .. ".", 403)
end

-- The checks every request to a developer tool gets first (the hot-reload endpoint too): the host name it was sent to
-- and the website it came from. nil when it may go on.
function M:refuse_request(req)
  local refused = self:_host_problem(req)
  if refused then return refused end
  -- (what a browser says about its own pages; "cross-site", or anything no browser sends, is refused)
  if str.trim(req:header("sec-fetch-site")):lower() ~= "same-site" and not ToolHost.same_site(req) then
    return failed("Lyn dev tools do not answer requests from other sites.", 403)
  end
  return origin_problem(req)
end

-- Then who sent it: someone at this computer, or whoever the guard lets in
function M:refuse_peer(req)
  if self.guard ~= nil then
    if self.guard(req) == true then return nil end
    return failed("Forbidden", 403)
  end
  if LocalVisitor.is_local_request(req) then return nil end
  return failed("Lyn Studio is restricted to localhost unless an explicit guard is configured"
    .. LocalVisitor.reason(req.headers), 403)
end

-- A call by Studio's own page: the header can't be sent from another website
local function studio_call(req)
  if req:header(M.HEADER) ~= "1" then return failed("Missing " .. M.HEADER .. " header", 403) end
  if not ToolHost.same_site(req) then
    return failed("Cross-site requests to Lyn Studio are not allowed", 403)
  end
  if req:header("origin") == "null" then return failed("Null Origin is not allowed", 403) end
  return origin_problem(req)
end

local function mutation(req)
  if req.method ~= "POST" then return failed("Method Not Allowed", 405, { Allow = "POST" }) end
  return studio_call(req)
end

-- A page in one of Studio's own frames
local function frame(req)
  if str.trim(req:header("sec-fetch-site")):lower() ~= "same-origin" then
    return Response.text("Lyn Studio only shows this page inside Studio itself (Sec-Fetch-Site: same-origin).", 403,
      RemoteDemo.HEADERS)
  end
  return origin_problem(req)
end

local function read() return nil end

-- ---------------------------------------------------------------------------------------------------------------
-- Answers
-- ---------------------------------------------------------------------------------------------------------------

local actions = {} -- name -> { its check, function(self, req) -> a table for JSON, or a Response }

local function or_null(v) if v == nil then return json.null end return v end

local function rounded_ms(since) return math.floor((fs.hrtime_ms() - since) * 100 + 0.5) / 100 end

-- Like db(), a query parameter is text: a list (?table[]=...) is none
local function query(req, name)
  local v = req.query[name]
  return type(v) == "string" and str.trim(v) or ""
end

-- The connection an action is for: nil, the default one, when none is named; else one of the app's, spelled the same.
-- given: what was sent, a parameter of the address or a field of the body
local function connection(given)
  if given == nil or given == "" then return nil end
  if type(given) ~= "string" then RpcError.raise('"connection" must be text', 422) end
  if given == "default" and not Db.has_connection() then return nil end -- (not connected, which is another answer)
  for _, known in ipairs(Db.list()) do
    if known.name == given then return given end
  end
  RpcError.raise('No connection is called "' .. Text.cut(str.utf8_sanitize(given), 100) .. '"', 404)
end

local function number_query(req, name, default, min, max)
  local n = str.integer(query(req, name))
  return math.max(min, math.min(max, n or default))
end

local function params_of(params)
  local out = json.array({})
  for i, p in ipairs(params or {}) do
    out[i] = { name = p.name, type = p.type or "mixed", optional = (p.optional or p.has_default or p.nullable) == true }
  end
  return out
end

local function signature(name, params)
  local list = {}
  for i, p in ipairs(params or {}) do list[i] = (p.type and p.type ~= "mixed" and p.type .. " " or "") .. p.name end
  return name .. "(" .. table.concat(list, ", ") .. ")"
end

local function sorted_functions(project)
  local list = {}
  for _, f in pairs(project:server_functions()) do list[#list + 1] = f end
  table.sort(list, function(a, b) return a.fqn < b.fqn end)
  return list
end

actions["overview"] = { read, function(self)
  local started = fs.hrtime_ms()
  self.project:refresh()
  local refresh_ms = rounded_ms(started)
  local total, interactive = 0, 0
  for _, c in pairs(self.project:components()) do
    total = total + 1
    if c.interactive then interactive = interactive + 1 end
  end
  local errors = 0
  local entries = self.profiler:entries()
  for _, e in ipairs(entries) do
    local status = e.response and e.response.status or e.status or 200
    if status >= 500 or (e.error ~= nil and not json.is_null(e.error)) then errors = errors + 1 end
  end
  -- (a database file that can't be opened is what the Database tab says, not a reason to show nothing here)
  local connected, tables, driver = false, {}, json.null
  if Db.has_connection() then
    connected, tables = pcall(Schema.tables)
    for _, known in ipairs(Db.list()) do if known.name == "default" then driver = or_null(known.driver) end end
  end
  local routes = self.project:routes()
  return {
    root = self.project.root,
    navigation = self.project.navigation,
    filesCount = #self.project:files(),
    componentsCount = total,
    interactiveComponentsCount = interactive,
    staticComponentsCount = total - interactive,
    pagesCount = #routes.pages,
    endpointsCount = #routes.endpoints,
    serverFunctionsCount = #sorted_functions(self.project),
    dbConnected = connected,
    dbDriver = driver,
    tablesCount = connected and #tables or 0,
    recentRequests = #entries,
    recentErrors = errors,
    lastCompile = or_null(self.project.last_compile_info),
    refreshMs = refresh_ms,
    env = json.array(Env.partly_masked()),
    framework = PortInfo.framework(self.project),
    features = PortInfo.studio_features(),
    text = PortInfo.studio_text(),
  }
end }

actions["routes"] = { read, function(self)
  self.project:refresh()
  local routes = self.project:routes()
  local pages, endpoints, functions = json.array({}), json.array({}), json.array({})
  for i, p in ipairs(routes.pages) do
    pages[i] = { method = "GET", path = p.path, component = p.component, layouts = json.array({ unpack(p.layouts or {}) }),
      attributes = json.array(Attributes.describe_page(p)) }
  end
  for i, e in ipairs(routes.endpoints) do
    endpoints[i] = { method = e.method, path = e.path, ["function"] = e.fn, params = params_of(e.params),
      attributes = json.array(Attributes.describe(e.meta)) }
  end
  for i, f in ipairs(sorted_functions(self.project)) do
    functions[i] = { ["function"] = f.fqn, path = f.path, line = f.line, callers = json.array(f.callers),
      params = params_of(f.params), signature = signature(f.fqn, f.params),
      attributes = json.array(Attributes.describe(f.meta)) }
  end
  return { pages = pages, endpoints = endpoints, serverFunctions = functions }
end }

actions["graph"] = { read, function(self)
  self.project:refresh()
  return self.project:graph()
end }

actions["services"] = { read, function(self)
  self.project:refresh()
  local list = json.array({})
  local mine = Mesh.discover_services(require("lyn.runtime.server_registry").symbols())
  for name, entry in pairs(Mesh.services()) do
    local urls = entry.urls or {}
    local prefixes = json.array(mine[name] or {})
    table.sort(prefixes)
    list[#list + 1] = {
      name = name, url = urls[1] or "", urls = json.array({ unpack(urls) }), replicas = #urls,
      prefixes = prefixes, -- the server functions that run there (-- @service("name"))
      timeoutSeconds = Mesh.TIMEOUT_SECONDS, retries = math.max(0, #urls - 1), signed = ServiceAuth.secret() ~= nil,
    }
  end
  table.sort(list, function(a, b) return a.name < b.name end)
  return { self = Mesh.self_name() or "app", services = list }
end }

local BUILTIN = {
  { name = "SecurityHeaders", usage = "app:use(SecurityHeaders.new())",
    description = "X-Content-Type-Options, X-Frame-Options, Referrer-Policy, a baseline CSP, and HSTS over HTTPS (already on: see app:without_security_headers())" },
  { name = "Cors", usage = 'app:use(Cors.new({ origins = { "https://example.com" } }))',
    description = "Configurable CORS headers and OPTIONS preflight" },
  { name = "@auth", usage = "-- @auth or -- @auth('admin')",
    description = "Requires a signed-in user and, with a name, that authorization gate (302 on pages, 401/403 on API and RPC)" },
  { name = "@permission", usage = "-- @permission('tasks.delete')",
    description = "Requires a signed-in user with that permission (roles are managed in the Admin Console)" },
  { name = "@rate_limit", usage = "-- @rate_limit(60, 60)",
    description = "Requests per address in so many seconds, then HTTP 429 with Retry-After" },
  { name = "@middleware", usage = "-- @middleware('name')",
    description = "Runs a middleware registered with Attributes.register_middleware() around a page, endpoint or server function" },
}

local function is_protected(meta)
  return meta ~= nil and (meta.auth ~= nil or #(meta.permissions or {}) > 0)
end

actions["middlewares"] = { read, function(self)
  self.project:refresh()
  local routes = self.project:routes()
  local matrix = json.array({})
  local function add(kind, method, target, symbol, attributes, meta)
    matrix[#matrix + 1] = { kind = kind, method = method, target = target, symbol = symbol,
      middlewares = json.array(attributes), protected = is_protected(meta) }
  end
  for _, p in ipairs(routes.pages) do add("page", "GET", p.path, p.component, Attributes.describe_page(p), p.meta) end
  for _, e in ipairs(routes.endpoints) do add("endpoint", e.method, e.path, e.fn, Attributes.describe(e.meta), e.meta) end
  for _, f in ipairs(sorted_functions(self.project)) do
    add("rpc", "RPC", f.fqn .. "()", f.fqn, Attributes.describe(f.meta), f.meta)
  end
  return { global = json.array(self.global_middlewares and self.global_middlewares() or {}), builtin = json.array(BUILTIN),
    routes = matrix }
end }

-- Who the session is signed in as
local function identity(extra)
  extra.currentUser = or_null(Auth.account(Auth.user()))
  extra.isImpersonating = Auth.is_impersonating()
  extra.impersonatorId = or_null(Auth.impersonator_id())
  return extra
end

actions["impersonation"] = { read, function()
  return identity({ accounts = json.array(Auth.impersonatable_accounts(50)) })
end }

actions["impersonation/start"] = { mutation, function(_, req)
  local body = JsonBody.of(req)
  local id, email = body:id(), str.trim(body:text("email"))
  if id == nil and email == "" then RpcError.raise("Specify an account id or email to impersonate", 400) end
  -- (nothing in the session changes before there is an account to switch to)
  local account = Auth.find_account(id, email)
  if not account then
    RpcError.raise("No account with the " .. (id ~= nil and "id '" .. str.log_safe(body:text("id"), 100)
      or "email '" .. str.log_safe(email, 200)) .. "'", 404)
  end
  Auth.impersonate(account[Auth.config().id_column])
  return identity({ ok = true })
end }

actions["impersonation/stop"] = { mutation, function()
  Auth.stop_impersonating()
  return identity({ ok = true })
end }

actions["env/reveal"] = { mutation, function(_, req)
  local key = JsonBody.of(req):text("key")
  local value = key ~= "" and Env.loaded(key) or nil
  if value == nil then return failed("Unknown .env variable", 404) end
  return { key = key, value = value }
end }

-- ---------------------------------------------------------------------------------------------------------------
-- Database
-- ---------------------------------------------------------------------------------------------------------------

local function need_database(name)
  if not Db.has_connection(name) then RpcError.raise("Database is not connected", 400) end
end

local function binary(value)
  return "binary, " .. (tostring(#value):reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", "")) .. " bytes: 0x"
    .. (value:sub(1, 32):gsub(".", function(c) return ("%02x"):format(c:byte()) end)) .. (#value > 32 and "..." or "")
end

-- The rows of a Db.read() as the page can show them: the columns in their order (no value: null), and what JSON has no
-- way to say as text: bytes and infinite numbers. Db.read made numbers past 2^53 text already.
local function shown(found)
  local out = json.array({})
  for i, row in ipairs(found.rows) do
    for column, value in pairs(row) do
      if type(value) == "string" and not str.utf8_valid(value) then
        row[column] = binary(value)
      elseif value == math.huge or value == -math.huge then
        row[column] = value > 0 and "Infinity" or "-Infinity"
      end
    end
    out[i] = json.row(found.columns, row)
  end
  return out
end

local function columns_of(name, conn)
  local out = json.array({})
  for i, c in ipairs(Schema.columns(name, conn)) do
    out[i] = { name = c.name, type = c.type, nullable = c.nullable, default = or_null(c.default), pk = c.pk }
  end
  return out
end

local function count_of(name, conn)
  return tonumber(Db.select_one("SELECT COUNT(*) AS c FROM " .. Db.quote_name(name, conn), nil, conn).c)
end

actions["db/connections"] = { read, function()
  return { default = Db.has_connection() and "default" or json.null, connections = json.array(Db.list()) }
end }

actions["db/tables"] = { read, function(_, req)
  local conn = connection(req.query.connection)
  if not Db.has_connection(conn) then return { connected = false, tables = json.array({}) } end
  local is_default = conn == nil or conn == "default"
  local out = json.array({})
  for i, name in ipairs(Schema.tables(conn)) do
    -- (a broken view or virtual table says so in its own row; the others are still there)
    local ok, table_or_error = pcall(function()
      -- (another connection's rows aren't counted: a reporting database can have tables of billions)
      return { name = name, rows = is_default and count_of(name) or json.null, columns = columns_of(name, conn) }
    end)
    out[i] = ok and table_or_error
      or { name = name, rows = json.null, columns = json.array({}), error = Mask.message(table_or_error) }
  end
  return { connected = true, driver = Db.driver(conn), tables = out }
end }

actions["db/rows"] = { read, function(_, req)
  local conn = connection(req.query.connection)
  need_database(conn)
  local name = req.query.table
  if type(name) ~= "string" or not str.contains_value(Schema.tables(conn), name) then return failed("Unknown table", 404) end
  local per_page = number_query(req, "perPage", 25, 1, 100)
  local total = count_of(name, conn)
  local last = math.max(1, math.ceil(total / per_page))
  local page = number_query(req, "page", 1, 1, 1e12)
  local found = Db.read("SELECT * FROM " .. Db.quote_name(name, conn) .. " LIMIT ? OFFSET ?", { per_page, (page - 1) * per_page },
    { connection = conn })
  return { items = shown(found), total = total, page = page, perPage = per_page, lastPage = last,
    hasMore = page < last, columns = columns_of(name, conn) }
end }

local WRITES = '. To run it anyway, enable "Allow write queries"'

actions["db/query"] = { mutation, function(_, req)
  local body = JsonBody.of(req)
  local conn = connection(body:value("connection"))
  local sql = str.trim(body:text("sql"))
  local allow_write = body:flag("allowWrite") and body:value("allowWrite") == true -- (not 1 or "1" either)
  need_database(conn)
  if sql == "" then return failed("SQL query is required", 400) end
  local problem = SqlGuard.problem(sql, Db.driver(conn))
  if problem and not allow_write then return failed("Not run, because " .. problem .. WRITES, 403) end
  local started = fs.hrtime_ms()
  if not problem then
    local found = SqlGuard.read(sql, 200, M.QUERY_SECONDS, conn)
    if found then return { type = "select", rows = shown(found), count = found.count, durationMs = rounded_ms(started) } end
    if not allow_write then return failed("Not run, because this database has no read-only mode" .. WRITES, 403) end
  end
  local on = Db.connection(conn)
  local function write() return Db.statement(sql, nil, conn) end
  local affected
  local before = Db.open_transactions()
  if on.limited then affected = on:limited(M.QUERY_SECONDS, write) else affected = write() end -- (or a driver of the app's own)
  if #Db.rollback_leftover(before) > 0 then
    return failed("This began a transaction and didn't end it, so what it did since then was rolled back", 422)
  end
  return { type = "statement", affected = tonumber(affected) or 0, durationMs = rounded_ms(started) }
end }

function M:_migrations(conn)
  local out = json.array({})
  for i, m in ipairs(Migrator.new(self.migrations_dir, conn):status()) do
    out[i] = { migration = m.migration, status = m.status, batch = or_null(m.batch), ran_at = or_null(m.ran_at) }
  end
  return out
end

actions["migrations"] = { read, function(self, req)
  local conn = connection(req.query.connection)
  if not Db.has_connection(conn) then return { connected = false, migrations = json.array({}) } end
  return { connected = true, directory = self.migrations_dir, runnable = true, migrations = self:_migrations(conn) }
end }

-- Runs the app's migrations, "migrate" or "rollback", on the connection the call names. Another one than the default
-- stands in for it meanwhile: a migration that names no connection must not touch the default database.
function M:_run_migrations(req, what)
  local conn = connection(JsonBody.of(req):value("connection"))
  need_database(conn)
  local function run() return Migrator[what](Migrator.new(self.migrations_dir, conn)) end
  local names = (conn == nil or conn == "default") and run() or Db.stand_in(conn, run)
  return json.array(names), self:_migrations(conn)
end

actions["migrations/run"] = { mutation, function(self, req)
  local applied, migrations = self:_run_migrations(req, "migrate")
  return { ok = true, applied = applied, migrations = migrations }
end }

actions["migrations/rollback"] = { mutation, function(self, req)
  local undone, migrations = self:_run_migrations(req, "rollback")
  return { ok = true, rolledBack = undone, migrations = migrations }
end }

-- ---------------------------------------------------------------------------------------------------------------
-- Activity
-- ---------------------------------------------------------------------------------------------------------------

local CHANNELS, EVENTS, PAYLOAD_SHOWN, PAYLOAD_SENT = 200, 50, 8 * 1024, 64 * 1024

actions["live"] = { studio_call, function()
  local found = Live.recent(EVENTS)
  local events, channels = json.array({}), json.array({})
  for i, e in ipairs(found.events or {}) do
    events[i] = { id = e.id, channel = e.channel, event = json.null, createdAt = or_null(tonumber(e.ts)),
      payload = Text.cut_bytes(str.utf8_sanitize(tostring(e.payload or "null")), PAYLOAD_SHOWN) }
  end
  for i, c in ipairs(Live.channels(found.channels, CHANNELS)) do
    channels[i] = { name = c.name, pattern = c.pattern, subscribers = or_null(c.subscribers) }
  end
  return { transport = Live.transport_name(), scope = found.shared and "shared" or "process", history = "all", payloads = true,
    error = or_null(found.why), channels = channels, events = found.why and json.null or events }
end }

actions["live/send"] = { mutation, function(_, req)
  local body = JsonBody.of(req)
  local channel, payload = str.trim(body:text("channel")), body:text("payload")
  if channel == "" then return failed("A channel is required", 400) end
  if channel:find("%z") then return failed("A channel's name can't have a NUL byte in it", 422) end
  if Live.is_pattern(channel) then
    return failed('"' .. Text.cut(channel, 100) .. '" stands for many channels: write the name of one', 422)
  end
  if #payload > PAYLOAD_SENT then return failed('"payload" is longer than 64 KiB', 422) end
  if str.trim(payload) == "" then payload = "null" end
  local _, wrong = json.decode(payload)
  if wrong then return failed([["payload" isn't valid JSON]], 422) end
  Live.publish_or_fail(channel, json.raw(payload)) -- (as it was written: a Lua number would round what is past 2^53)
  return { ok = true, registered = Live.is_registered(channel) }
end }

actions["schedules"] = { read, function(self)
  return { scope = "shared", tasks = TaskRuns.list(self.project, self.activity) }
end }

actions["schedules/run"] = { mutation, function(self, req)
  local id = JsonBody.of(req):id()
  if id == nil then return failed("An id is required", 400) end
  if not TaskRuns.find(tostring(id)) then return failed("No task has this id", 404) end
  return TaskRuns.run(self.project, tostring(id), req.in_copy and TaskRuns.WAIT_MS or TaskRuns.WAIT_ALONE_MS)
end }

local MAIL_ROW = { "id", "sentAt", "to", "recipients", "subject", "transport", "status", "error" }
local MAIL = { "from", "replyTo", "cc", "bcc", "text", "html", "cut", "headers", "attachments", unpack(MAIL_ROW) }

local function mail_with(mail, fields)
  local out = {}
  for _, name in ipairs(fields) do out[name] = or_null(mail[name]) end
  return out
end

actions["mail"] = { studio_call, function(self)
  local messages = json.array({})
  for i, mail in ipairs(self.activity:mails()) do messages[i] = mail_with(mail, MAIL_ROW) end
  return { scope = "shared", messages = messages }
end }

actions["mail/message"] = { studio_call, function(self, req)
  local id = req.query.id
  if id ~= nil and type(id) ~= "string" then return failed('"id" must be text', 422) end
  if id == nil or id == "" then return failed("An id is required", 400) end
  for _, mail in ipairs(self.activity:mails()) do -- (never a file's name: only an id of the list is one)
    if mail.id == id then return mail_with(mail, MAIL) end
  end
  return failed("This mail is no longer kept", 404)
end }

actions["mail/clear"] = { mutation, function(self)
  self.activity:clear_mails()
  return { ok = true }
end }

-- ---------------------------------------------------------------------------------------------------------------
-- Queue, cache, requests
-- ---------------------------------------------------------------------------------------------------------------

local function queue_stats()
  local stats = Queue.stats()
  local queues = json.object({})
  for _, q in ipairs(stats.queues) do queues[tostring(q.queue)] = tonumber(q.count) end
  return { pending = stats.pending, delayed = stats.delayed, reserved = stats.reserved, failed = stats.failed, queues = queues }
end

local function payload_of(row)
  local value = json.decode(row.payload or "{}", { null_value = json.null })
  if value == nil then return row.payload end -- (not JSON: shown as it is)
  return value
end

actions["queue"] = { read, function()
  local none = { connected = Db.has_connection(), initialized = false, stats = json.null, jobs = json.array({}),
    failed = json.array({}), progress = json.array({}) }
  if not none.connected then return none end
  -- (looking at Studio doesn't create tables: the first job does)
  if not Schema.has_table("_lyn_jobs") then
    none.stats = { pending = 0, delayed = 0, reserved = 0, failed = 0, queues = json.object({}) }
    return none
  end
  local jobs, failures, progress = json.array({}), json.array({}), json.array({})
  for i, p in ipairs(Queue.recent_progress(25)) do
    progress[i] = { jobId = p.job_id, queue = p.queue, name = p.name, status = p.status, progress = tonumber(p.progress) or 0,
      message = Mask.secrets(p.message or ""), result = or_null(p.result), error = p.error and Mask.secrets(p.error) or json.null, updatedAt = tonumber(p.updated_at) or 0 }
  end
  for i, j in ipairs(Queue.list(50)) do
    jobs[i] = { id = j.id, queue = j.queue, name = j.name, payload = payload_of(j), attempts = tonumber(j.attempts) or 0,
      maxAttempts = tonumber(j.max_attempts) or 0, priority = tonumber(j.priority) or 0,
      availableAt = tonumber(j.available_at) or 0, reservedAt = or_null(tonumber(j.reserved_at)),
      reservedBy = json.null, uniqueKey = or_null(j.unique_key), lastError = j.last_error and Mask.secrets(j.last_error) or json.null,
      createdAt = tonumber(j.created_at) or 0 }
  end
  for i, f in ipairs(Queue.failed(50)) do
    failures[i] = { id = f.id, queue = f.queue, name = f.name, payload = f.payload or "{}", attempts = tonumber(f.attempts) or 0,
      exception_class = f.error_type or "error", error_message = Mask.secrets(f.error or ""), trace = json.null,
      failed_at = tonumber(f.failed_at) or 0 }
  end
  return { connected = true, initialized = true, stats = queue_stats(), jobs = jobs, failed = failures, progress = progress }
end }

actions["queue/work"] = { mutation, function(_, req)
  need_database()
  local body = JsonBody.of(req)
  local name, max = str.trim(body:text("queue")), body:number("maxJobs", 25, 1, 100)
  local ran = name ~= "" and Queue.work({ queue = name, max_jobs = max }) or Queue.work_all({ max_jobs = max })
  return { ok = true, processed = #ran, stats = queue_stats() }
end }

-- The id of a failed job a call names; nil when it means all of them
local function failed_job(body)
  if body:flag("all") then return nil end
  local id = body:id() or RpcError.raise("Specify a failed job id or all=true", 400)
  local digits = body:text("id"):match("^%s*(%d+)%s*$")
  local known = digits and #digits < 19 and tonumber(digits)
  return known or -1, str.log_safe(id, 50)
end

local function gone(id)
  return failed("There is no failed job " .. id .. ": it was retried or removed already", 404)
end

actions["queue/retry"] = { mutation, function(_, req)
  need_database()
  local id, given = failed_job(JsonBody.of(req))
  if not id then
    local retried = Queue.retry_all()
    return { ok = true, retried = retried, stats = queue_stats() }
  end
  local job = Queue.retry(id)
  if not job then return gone(given) end
  return { ok = true, retried = 1, jobId = job, stats = queue_stats() }
end }

actions["queue/forget"] = { mutation, function(_, req)
  need_database()
  local id, given = failed_job(JsonBody.of(req))
  if not id then
    local removed = Queue.flush_failed()
    return { ok = true, removed = tonumber(removed) or 0, stats = queue_stats() }
  end
  if not Queue.forget(id) then return gone(given) end
  return { ok = true, removed = 1, stats = queue_stats() }
end }

-- Keys, never values: a cache holds whatever the app put there
actions["cache"] = { read, function()
  local found = Cache.inspect(200)
  local entries = json.array({})
  for i, e in ipairs(found.entries) do entries[i] = { key = e.key, bytes = e.bytes, expiresAt = or_null(e.expiresAt) } end
  return { store = found.store, listed = found.listed, entries = entries, now = os.time(),
    error = found.error and Mask.message(found.error) or json.null }
end }

actions["cache/forget"] = { mutation, function(_, req)
  local key = JsonBody.of(req):text("key")
  if key == "" then return failed("Missing key", 422) end
  Cache.forget(key)
  return { ok = true }
end }

actions["cache/flush"] = { mutation, function()
  Cache.flush()
  return { ok = true }
end }

actions["profiler"] = { read, function(self) return { entries = json.array(self.profiler:entries()) } end }

actions["profiler/clear"] = { mutation, function(self)
  self.profiler:clear()
  return { ok = true }
end }

-- ---------------------------------------------------------------------------------------------------------------
-- UI kit and generators
-- ---------------------------------------------------------------------------------------------------------------

local SOURCES = "." .. table.concat(SourceFile.EXTENSIONS, " or .")

-- What lyn.ui.* answers: { ok = false, error } is an error here
local function done(result)
  if not result.ok then error(result.error, 0) end
  return result
end

function M:_components()
  local dir, namespace = UiKit.target(self.project)
  return self.project:display(dir), namespace, dir
end

actions["ui/catalog"] = { read, function(self)
  self.project:refresh()
  local files, tables = json.array({}), json.array({})
  for i, path in ipairs(self.project:files()) do files[i] = self.project:display(path) end
  table.sort(files)
  if Db.has_connection() then
    for _, name in ipairs(Schema.tables()) do
      if not str.starts_with(name, "_lyn_") then tables[#tables + 1] = name end
    end
  end
  local dir, namespace = self:_components()
  return { catalog = UiKit.catalog(self.project), componentsDir = dir, componentsNamespace = namespace, tables = tables,
    files = files }
end }

actions["ui/remote"] = { studio_call, function(self, req)
  local found = RemoteRegistry.list(self.project, query(req, "repo"), query(req, "branch"), query(req, "refresh") == "1")
  local shown_dir, namespace, dir = self:_components()
  for _, item in ipairs(found.items) do
    local name = RemoteRegistry.installed_name(item)
    item.installed = name ~= nil and UiKit.is_there(dir, name)
  end
  found.componentsDir, found.componentsNamespace = shown_dir, namespace
  return found
end }

actions["ui/remote/preview"] = { studio_call, function(_, req)
  local file = query(req, "file")
  if file == "" then return failed("File parameter is required", 400) end
  return RemoteRegistry.preview(query(req, "repo"), query(req, "branch"), file)
end }

-- A component from GitHub running with its demo, for the sandboxed frame in Studio's page. Their code runs in a process
-- of its own, with nothing of this app in it (lyn.dev.remote_demo).
actions["ui/remote/demo"] = { frame, function(_, req)
  local file, demo, repo = query(req, "file"), query(req, "demo"), query(req, "repo")
  if file == "" or demo == "" then
    return Response.text("Both file and demo parameters are required", 400, RemoteDemo.HEADERS)
  end
  local ok, html = pcall(function()
    local component = RemoteRegistry.preview(repo, query(req, "branch"), file)
    local shows = RemoteRegistry.preview(repo, component.commit, demo)
    return RemoteDemo.render(component.source, shows.source, SourceFile.name(file) .. " Demo")
  end)
  if not ok then return Response.text(Mask.message(html), 500, RemoteDemo.HEADERS) end
  return Response.html(html, 200, RemoteDemo.HEADERS)
end }

actions["ui/remote/install"] = { mutation, function(self, req)
  local body = JsonBody.of(req)
  local file, commit = str.trim(body:text("file")), body:text("commit")
  if file == "" then return failed("Component file is required", 400) end
  -- The commit the developer looked at, not wherever the branch is by now
  if commit ~= "" and (not RemoteRegistry.is_commit(commit) or commit:find("%u")) then
    return failed('"commit" must be a full commit id (40 or 64 hexadecimal digits)', 422)
  end
  local installed = RemoteRegistry.install(self.project, { file = file, repo = body:text("repo"),
    branch = body:text("branch"), commit = commit, force = body:flag("force") })
  return { ok = true, path = self.project:display(installed.path), namespace = installed.namespace,
    commit = installed.commit, sha256 = installed.sha256 }
end }

actions["ui/add"] = { mutation, function(self, req)
  local body = JsonBody.of(req)
  local name = str.trim(body:text("name"))
  if name == "" then return failed("Component name is required", 400) end
  local added = done(UiKit.add(self.project, name, body:flag("force")))
  return { ok = true, path = self.project:display(added.path), namespace = added.namespace }
end }

actions["ui/crud"] = { mutation, function(self, req)
  local body = JsonBody.of(req)
  local opts = { model = str.trim(body:text("model")), fields = str.trim(body:text("fields")), virtual = body:flag("virtual"),
    auth = body:flag("auth"), force = body:flag("force") }
  if opts.model == "" then return failed("Model or table name is required", 400) end
  local made = done(Scaffold.generate_crud(self.project, opts))
  return { ok = true, path = self.project:display(made.path), component = made.component, table = made.table,
    route = or_null(made.route), mode = made.mode }
end }

actions["ui/export"] = { mutation, function(self, req)
  local body = JsonBody.of(req)
  local file = str.trim(body:text("file")):gsub("^[/\\]+", "")
  local opts = {}
  for _, key in ipairs({ "name", "version", "author", "description" }) do opts[key] = str.trim(body:text(key)) end
  if file == "" or file:find("..", 1, true) then
    return failed("Valid project " .. SOURCES .. " file is required", 400)
  end
  self.project:refresh()
  if not UiKit.source_file(self.project, file) then
    return failed("Only " .. SOURCES .. " files inside configured project sources can be exported", 404)
  end
  return { ok = true, bundle = done(UiKit.export_bundle(self.project, file, opts)).bundle }
end }

actions["ui/install"] = { mutation, function(self, req)
  local body = JsonBody.of(req)
  local bundle = str.trim(body:text("bundle"))
  if bundle == "" then return failed("Paste a .lyn-ui.json bundle to install", 400) end
  local added = done(UiKit.install_bundle(self.project, bundle, body:flag("force")))
  return { ok = true, path = self.project:display(added.path), namespace = added.namespace }
end }

actions["diagnostics"] = { read, function(self)
  local problems, checked, errors = json.array({}), json.array({}), {}
  local found = self.project:check()
  for _, path in ipairs(self.project:files()) do errors[self.project:display(path)] = 0 end
  for i, p in ipairs(found) do
    problems[i] = { message = p.message, file = p.source_path, line = p.source_line, column = p.source_column }
    if p.source_path ~= "" then errors[p.source_path] = (errors[p.source_path] or 0) + 1 end -- (also a file that isn't a component: lyn.json)
  end
  for file, n in pairs(errors) do checked[#checked + 1] = { file = file, errors = n, warnings = 0 } end
  table.sort(checked, function(a, b)
    if a.errors ~= b.errors then return a.errors > b.errors end
    return a.file < b.file
  end)
  return { files = #self.project:files(), checked = checked, problems = problems }
end }

-- ---------------------------------------------------------------------------------------------------------------

M.ACTIONS = actions

-- These wait for GitHub, a demo or a task: the dev server has them answered apart, so that the app goes on meanwhile
local SLOW = { ["ui/remote"] = true, ["ui/remote/preview"] = true, ["ui/remote/demo"] = true, ["ui/remote/install"] = true,
  ["schedules/run"] = true }

function M:_api(action, req)
  local entry = actions[action]
  if not entry then return failed("Unknown studio endpoint", 404) end
  local refused = entry[1](req)
  if refused then return refused end
  pcall(self.activity.renew, self.activity) -- Studio is in use: mails and runs are kept for another day
  if SLOW[action] and req.apart and req.apart() then return Response.new(202, {}, "") end -- (nobody gets this one)
  local ok, res = pcall(entry[2], self, req)
  if not ok then
    if RpcError.is_error(res) then return failed(res.message, res.status) end
    return failed(res, 500)
  end
  if Response.is_response(res) then return res end
  return Response.json(res, 200, { ["Cache-Control"] = "no-store" })
end

function M:handle(req)
  local refused = self:refuse_request(req) or self:refuse_peer(req)
  if refused then return refused end
  local sub = req.path:sub(#M.PREFIX + 1)
  if sub == "" or sub == "/" then return Response.new(200, str.merge(PAGE_HEADERS, {}), SharedUi.studio()) end
  if str.starts_with(sub, "/api/") then return self:_api(sub:sub(6), req) end
  return Response.text("Not Found", 404)
end

return M
