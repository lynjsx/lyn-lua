-- Lyn Studio (/_lyn/studio): complete developer dashboard matching Lyn\Dev\Studio.
-- Exact HTML/CSS/JS UI + all 28 API endpoints + DNS rebinding / CSRF / Same-Origin security.
local StudioHtml = require("lyn.dev.studio_html")
local Response = require("lyn.http.response")
local Attributes = require("lyn.http.attributes")
local Security = require("lyn.http.security")
local LocalVisitor = require("lyn.http.local_visitor")
local ServerRegistry = require("lyn.runtime.server_registry")
local Db = require("lyn.db.db")
local Schema = require("lyn.db.schema")
local Migrator = require("lyn.db.migrator")
local Queue = require("lyn.queue.queue")
local Auth = require("lyn.auth.auth")
local Mesh = require("lyn.service.mesh")
local Env = require("lyn.config.env")
local UiKit = require("lyn.ui.ui_kit")
local Scaffold = require("lyn.ui.scaffold")
local RemoteRegistry = require("lyn.ui.remote_registry")
local json = require("lyn.util.json")
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}
M.__index = M

M.PREFIX = "/_lyn/studio"
M.HEADER = "X-Lyn-Studio"
M.HOSTS_ENV = "LYN_STUDIO_HOSTS"

local function is_ip(s)
  if not s or s == "" then return false end
  local a, b, c, d = s:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if a then
    return tonumber(a) <= 255 and tonumber(b) <= 255 and tonumber(c) <= 255 and tonumber(d) <= 255
  end
  return s:find(":", 1, true) ~= nil and s:match("^[0-9a-fA-F:]+$") ~= nil
end

local function host_name(raw)
  local h = str.trim(raw or ""):lower()
  if h == "" then return nil end
  if h:sub(1, 1) == "[" then
    local close = h:find("]", 2, true)
    if not close or close == 2 then return nil end
    return h:sub(2, close - 1)
  end
  local _, colons = h:gsub(":", "")
  if colons > 1 then return h end
  local colon = h:find(":", 1, true)
  if colon then h = h:sub(1, colon - 1) end
  return h ~= "" and h or nil
end

local function host_of(origin)
  local scheme, host, port = tostring(origin or ""):match("^([A-Za-z][A-Za-z0-9+%.%-]*)://([^/:]+):?(%d*)")
  if not host then return nil end
  scheme = scheme:lower()
  port = (port ~= "" and port) or (scheme == "https" and "443" or "80")
  return host:lower() .. ":" .. port
end

local function normalize_host(host, origin)
  host = str.trim(host or ""):lower()
  if host:match(":%d+$") then return host end
  local scheme = tostring(origin or ""):match("^([A-Za-z]+)://")
  return host .. ":" .. ((scheme and scheme:lower() == "https") and "443" or "80")
end

-- The Studio page, with the component graph view (studio-graph.js, the same file in every Lyn port) inlined
local page
function M.page()
  if not page then
    local info = debug.getinfo(1, "S")
    local here = info and info.source or ""
    here = here:sub(1, 1) == "@" and here:sub(2) or here
    local graph_js = assert(fs.read_file(fs.join(fs.dirname(here), "studio-graph.js")), "Missing lyn/dev/studio-graph.js")
    local at = StudioHtml:find("</body>", 1, true)
    page = StudioHtml:sub(1, at - 1) .. "<script>\n" .. graph_js .. "</script>\n" .. StudioHtml:sub(at)
  end
  return page
end

function M.new(project, profiler, opts)
  opts = opts or {}
  return setmetatable({
    project = project,
    profiler = profiler,
    migrations_dir = opts.migrations_dir or fs.join(project.root, "database", "migrations"),
    guard = opts.guard,
    allowed_hosts = opts.allowed_hosts or {},
    global_middlewares = opts.global_middlewares,
  }, M)
end

function M:handles(path)
  return path == M.PREFIX or str.starts_with(path, M.PREFIX .. "/")
end

function M:_allowed_host_names()
  local all = {}
  for _, h in ipairs(self.allowed_hosts) do all[#all + 1] = h end
  local env_list = Env.get(M.HOSTS_ENV) or fs.getenv(M.HOSTS_ENV)
  if type(env_list) == "string" and env_list ~= "" then
    for part in env_list:gmatch("[^,]+") do all[#all + 1] = part end
  end
  local set = {}
  for _, h in ipairs(all) do
    local n = host_name(h)
    if n then set[n] = true end
  end
  return set
end

function M:_cross_origin_error(req)
  local origin = req:header("origin")
  if not origin or origin == "null" then return nil end
  local ohost = host_of(origin)
  local hhost = req:header("host") or ""
  if not ohost or hhost == "" or ohost ~= normalize_host(hhost, origin) then
    return Response.json({ error = "Cross-origin requests to Lyn Studio are not allowed" }, 403)
  end
  return nil
end

function M:_host_error(req)
  local allowed = self:_allowed_host_names()
  if self.guard ~= nil and next(allowed) == nil then return nil end
  local raw = req:header("host")
  if not raw or str.trim(raw) == "" then return nil end
  local name = host_name(raw)
  if name and allowed[name] then return nil end
  if name and self.guard == nil and (name == "localhost" or str.ends_with(name, ".localhost") or is_ip(name)) then
    return nil
  end
  return Response.json({
    error = "Lyn Studio doesn't answer to the host name '" .. tostring(name or raw)
      .. "': only to localhost, *.localhost, IP addresses, and LYN_STUDIO_HOSTS.",
  }, 403)
end

function M:refuse_request(req)
  local herr = self:_host_error(req)
  if herr then return herr end
  local site = str.trim(req:header("sec-fetch-site") or ""):lower()
  if site == "cross-site" then
    return Response.json({ error = "Lyn dev tools do not answer requests from other sites." }, 403)
  end
  return self:_cross_origin_error(req)
end

function M:_require_studio_call(req, fn)
  if req:header(M.HEADER) ~= "1" then
    return Response.json({ error = "Missing " .. M.HEADER .. " header" }, 403)
  end
  local site = req:header("sec-fetch-site")
  if site and site ~= "" then
    local low = site:lower()
    if low ~= "same-origin" and low ~= "none" then
      return Response.json({ error = "Cross-site requests to Lyn Studio are not allowed" }, 403)
    end
  end
  if req:header("origin") == "null" then
    return Response.json({ error = "Null Origin is not allowed" }, 403)
  end
  local cerr = self:_cross_origin_error(req)
  if cerr then return cerr end
  return fn()
end

function M:_require_mutation(req, fn)
  if req.method ~= "POST" then
    return Response.json({ error = "Method Not Allowed" }, 405, { Allow = "POST" })
  end
  return self:_require_studio_call(req, fn)
end

function M:_require_same_origin_frame(req, fn)
  local site = (req:header("sec-fetch-site") or ""):lower()
  if site ~= "same-origin" then
    return Response.text("Lyn Studio only shows this page inside Studio itself (requires Sec-Fetch-Site: same-origin).", 403)
  end
  local cerr = self:_cross_origin_error(req)
  if cerr then return cerr end
  return fn()
end

-- The dev-only HMR endpoint uses the same peer rule as Studio (H-01): the raw socket peer must be loopback
-- (X-Forwarded-For is never consulted) unless a Studio guard is configured and allows the request.
function M:refuse_peer(req)
  if self.guard ~= nil then
    if self.guard(req) == true then return nil end
    return Response.json({ error = "Forbidden" }, 403)
  end
  if not LocalVisitor.is_local_request(req) then
    return Response.json({ error = "Lyn dev tools only answer requests from this machine" }, 403)
  end
  return nil
end

function M:handle(req)
  local refused = self:refuse_request(req)
  if refused then return refused end
  if self.guard ~= nil then
    if self.guard(req) ~= true then
      return Response.json({ error = "Forbidden" }, 403)
    end
  elseif not LocalVisitor.is_local_request(req) then
    return Response.json({ error = "Lyn Studio is restricted to localhost unless an explicit guard is configured" }, 403)
  end

  local sub = req.path:sub(#M.PREFIX + 1)
  if sub == "" or sub == "/" then
    return Response.new(200, {
      ["Content-Type"] = "text/html; charset=utf-8",
      ["Cache-Control"] = "no-store",
      ["X-Content-Type-Options"] = "nosniff",
      ["X-Frame-Options"] = "DENY",
      ["Referrer-Policy"] = "no-referrer",
    }, M.page())
  end

  if str.starts_with(sub, "/api/") then
    return self:_handle_api(sub:sub(6), req)
  end

  return Response.text("Not Found", 404)
end

function M:_handle_api(action, req)
  local ok, res = pcall(function()
    if action == "overview" then return self:_api_overview()
    elseif action == "routes" then return self:_api_routes()
    elseif action == "graph" then return self:_api_graph()
    elseif action == "services" then return self:_api_services()
    elseif action == "middlewares" then return self:_api_middlewares()
    elseif action == "impersonation" then return self:_api_impersonation()
    elseif action == "impersonation/start" then return self:_require_mutation(req, function() return self:_api_impersonate_start(req) end)
    elseif action == "impersonation/stop" then return self:_require_mutation(req, function() return self:_api_impersonate_stop() end)
    elseif action == "db/tables" then return self:_api_db_tables()
    elseif action == "db/rows" then return self:_api_db_rows(req)
    -- A secret's full value: a POST from Studio's own page only, so no other site can read it
    elseif action == "env/reveal" then return self:_require_mutation(req, function() return self:_api_env_reveal(req) end)
    elseif action == "db/query" then return self:_require_mutation(req, function() return self:_api_db_query(req) end)
    elseif action == "migrations" then return self:_api_migrations()
    elseif action == "migrations/run" then return self:_require_mutation(req, function() return self:_api_migrations_run() end)
    elseif action == "migrations/rollback" then return self:_require_mutation(req, function() return self:_api_migrations_rollback() end)
    elseif action == "queue" then return self:_api_queue()
    elseif action == "queue/work" then return self:_require_mutation(req, function() return self:_api_queue_work(req) end)
    elseif action == "queue/retry" then return self:_require_mutation(req, function() return self:_api_queue_retry(req) end)
    elseif action == "queue/forget" then return self:_require_mutation(req, function() return self:_api_queue_forget(req) end)
    elseif action == "profiler" then return Response.json({ entries = json.array(self.profiler:entries()) })
    elseif action == "profiler/clear" then return self:_require_mutation(req, function() self.profiler:clear(); return Response.json({ ok = true }) end)
    elseif action == "ui/catalog" then return self:_api_ui_catalog()
    elseif action == "ui/remote" then return self:_require_studio_call(req, function() return self:_api_ui_remote(req) end)
    elseif action == "ui/remote/preview" then return self:_require_studio_call(req, function() return self:_api_ui_remote_preview(req) end)
    elseif action == "ui/remote/demo" then return self:_require_same_origin_frame(req, function() return self:_api_ui_remote_demo(req) end)
    elseif action == "ui/remote/install" then return self:_require_mutation(req, function() return self:_api_ui_remote_install(req) end)
    elseif action == "ui/add" then return self:_require_mutation(req, function() return self:_api_ui_add(req) end)
    elseif action == "ui/crud" then return self:_require_mutation(req, function() return self:_api_ui_crud(req) end)
    elseif action == "ui/export" then return self:_require_mutation(req, function() return self:_api_ui_export(req) end)
    elseif action == "ui/install" then return self:_require_mutation(req, function() return self:_api_ui_install(req) end)
    elseif action == "diagnostics" then return self:_api_diagnostics()
    end
    return Response.json({ error = "Unknown studio endpoint" }, 404)
  end)
  if not ok then
    return Response.json({ error = tostring(res) }, 500)
  end
  return res
end

function M:_api_overview()
  local t0 = fs.hrtime_ms()
  self.project:refresh()
  local refresh_ms = math.floor((fs.hrtime_ms() - t0) * 100) / 100
  local rt = self.project:routes()
  local comps = self.project:components()
  local total_c, inter_c, stat_c = 0, 0, 0
  for _, c in pairs(comps) do
    total_c = total_c + 1
    if c.interactive then inter_c = inter_c + 1 else stat_c = stat_c + 1 end
  end
  local rpcs = ServerRegistry.rpc_functions()
  local rpc_count = 0
  for _ in pairs(rpcs) do rpc_count = rpc_count + 1 end

  local db_conn = Db.has_connection()
  local tables_count = db_conn and #Schema.tables() or 0
  local entries = self.profiler:entries()
  local err_count = 0
  for _, e in ipairs(entries) do
    if (e.status or 200) >= 400 or e.error then err_count = err_count + 1 end
  end
  local lua_ver = (jit and jit.version) or _VERSION

  return Response.json({
    root = self.project.root,
    navigation = self.project.navigation or "spa",
    filesCount = #(self.project:source_files() or {}),
    componentsCount = total_c,
    interactiveComponentsCount = inter_c,
    staticComponentsCount = stat_c,
    pagesCount = #rt.pages,
    endpointsCount = #rt.endpoints,
    serverFunctionsCount = rpc_count,
    dbConnected = db_conn,
    dbDriver = db_conn and Db.driver() or "",
    tablesCount = tables_count,
    luaVersion = lua_ver,
    phpVersion = lua_ver,
    recentRequests = #entries,
    recentErrors = err_count,
    refreshMs = refresh_ms,
    lastCompile = self.project.last_compile_info,
    env = json.array(Env.partly_masked()),
  })
end

function M:_api_routes()
  self.project:refresh()
  local rt = self.project:routes()
  local pages = json.array({})
  for _, p in ipairs(rt.pages) do
    pages[#pages + 1] = { path = p.path, component = p.component, attributes = json.array(Attributes.describe_page(p)) }
  end
  local endpoints = json.array({})
  for _, e in ipairs(rt.endpoints) do
    endpoints[#endpoints + 1] = { method = e.method, path = e.path, ["function"] = e.fn, attributes = json.array(Attributes.describe(e.meta)) }
  end
  local fns = json.array({})
  for fqn, sym in pairs(ServerRegistry.rpc_functions()) do
    local ps = json.array({})
    for _, p in ipairs(sym.params or {}) do
      ps[#ps + 1] = { name = p.name, type = p.type or "mixed" }
    end
    fns[#fns + 1] = { ["function"] = fqn, params = ps, attributes = json.array(Attributes.describe(sym.meta)) }
  end
  table.sort(fns, function(a, b) return a["function"] < b["function"] end)
  return Response.json({ pages = pages, endpoints = endpoints, serverFunctions = fns })
end

-- Components, props, what renders what, and the contexts each component reads or writes
function M:_api_graph()
  self.project:refresh()
  return Response.json(self.project:graph())
end

function M:_api_services()
  local list = json.array({})
  for name, entry in pairs(Mesh.services()) do
    list[#list + 1] = {
      name = name,
      url = table.concat(entry.urls or {}, ", "),
      prefixes = json.array({}),
      timeoutSeconds = 10,
      retries = #(entry.urls or {}),
      signed = require("lyn.service.service_auth").secret() ~= nil,
    }
  end
  table.sort(list, function(a, b) return a.name < b.name end)
  return Response.json({ self = Mesh.self_name() or "app", services = list })
end

function M:_api_middlewares()
  self.project:refresh()
  local rt = self.project:routes()
  local routes = json.array({})
  for _, p in ipairs(rt.pages) do
    local mws = Attributes.describe_page(p)
    routes[#routes + 1] = {
      kind = "page",
      method = "GET",
      target = p.path,
      symbol = p.component,
      middlewares = json.array(mws),
      protected = (p.meta and (p.meta.auth ~= nil or #(p.meta.permissions or {}) > 0)) == true,
    }
  end
  for _, e in ipairs(rt.endpoints) do
    local mws = Attributes.describe(e.meta)
    routes[#routes + 1] = {
      kind = "endpoint",
      method = e.method,
      target = e.path,
      symbol = e.fn,
      middlewares = json.array(mws),
      protected = (e.meta and (e.meta.auth ~= nil or #(e.meta.permissions or {}) > 0)) == true,
    }
  end
  for fqn, sym in pairs(ServerRegistry.rpc_functions()) do
    local mws = Attributes.describe(sym.meta)
    routes[#routes + 1] = {
      kind = "rpc",
      method = "RPC",
      target = fqn,
      symbol = fqn,
      middlewares = json.array(mws),
      protected = (sym.meta and (sym.meta.auth ~= nil or #(sym.meta.permissions or {}) > 0)) == true,
    }
  end
  local global_list = type(self.global_middlewares) == "function" and self.global_middlewares() or {}
  local builtin = json.array({
    { name = "SecurityHeaders", usage = "app:use(SecurityHeaders.new())", description = "CSP, X-Frame-Options, X-Content-Type-Options, Referrer-Policy, HSTS." },
    { name = "Cors", usage = "app:use(Cors.new({ origins = {...} }))", description = "Cross-Origin Resource Sharing preflight & response headers." },
    { name = "@auth", usage = "-- @auth('ability')", description = "Requires authenticated user and optional Auth.can() ability." },
    { name = "@permission", usage = "-- @permission('tasks.delete')", description = "Granular RBAC permission enforcement." },
    { name = "@rate_limit", usage = "-- @rate_limit(60, 60)", description = "Per-IP fixed-window rate limiting." },
  })
  return Response.json({ global = json.array(global_list), routes = routes, builtin = builtin })
end

function M:_api_impersonation()
  return Response.json({
    currentUser = Auth.public_row(Auth.user()),
    isImpersonating = Auth.is_impersonating(),
    impersonatorId = Auth.impersonator_id(),
    accounts = json.array(Auth.impersonatable_accounts(50)),
  })
end

function M:_api_impersonate_start(req)
  local body = req:json() or {}
  local id = body.id
  if (id == nil or id == "") and body.email and body.email ~= "" and Db.has_connection() then
    local cfg = Auth.config()
    local row = Db.table(cfg.table, cfg.connection):where(cfg.identity_column, body.email):first()
    if row then id = row[cfg.id_column] end
  end
  if id == nil or id == "" then
    return Response.json({ ok = false, error = "Specify user id or email" }, 400)
  end
  local u = Auth.impersonate(tonumber(id) or id)
  return Response.json({ ok = true, currentUser = Auth.public_row(u), isImpersonating = Auth.is_impersonating() })
end

function M:_api_impersonate_stop()
  local was = Auth.stop_impersonating()
  if not was then Auth.logout() end
  return Response.json({ ok = true, currentUser = Auth.public_row(Auth.user()), isImpersonating = false })
end

function M:_api_db_tables()
  if not Db.has_connection() then
    return Response.json({ connected = false, driver = "", tables = json.array({}) })
  end
  local out = json.array({})
  for _, name in ipairs(Schema.tables()) do
    local cnt = Db.select_one("SELECT COUNT(*) AS c FROM " .. Db.quote_identifier(name))
    out[#out + 1] = {
      name = name,
      rows = cnt and tonumber(cnt.c) or 0,
      columns = json.array(Schema.columns(name)),
    }
  end
  return Response.json({ connected = true, driver = Db.driver(), tables = out })
end

function M:_api_db_rows(req)
  if not Db.has_connection() then
    return Response.json({ error = "Database not connected" }, 400)
  end
  local tbl = req.query.table or ""
  if tbl == "" or not Schema.has_table(tbl) then
    return Response.json({ error = "Unknown table: " .. tbl }, 404)
  end
  local limit = math.max(1, math.min(200, math.floor(str.decimal(req.query.limit) or 50)))
  local offset = math.max(0, math.min(1e15, math.floor(str.decimal(req.query.offset) or 0)))
  local cnt = Db.select_one("SELECT COUNT(*) AS c FROM " .. Db.quote_identifier(tbl))
  local items = Db.select("SELECT * FROM " .. Db.quote_identifier(tbl) .. " LIMIT ? OFFSET ?", { limit, offset })
  return Response.json({
    table = tbl,
    total = cnt and tonumber(cnt.c) or 0,
    columns = json.array(Schema.columns(tbl)),
    items = json.array(items),
  })
end

function M:_api_env_reveal(req)
  local body = req:json()
  local key = type(body) == "table" and type(body.key) == "string" and body.key or ""
  local value = key ~= "" and Env.loaded(key) or nil
  if value == nil then
    return Response.json({ error = "Unknown .env variable" }, 404)
  end
  return Response.json({ key = key, value = value })
end

function M:_api_db_query(req)
  if not Db.has_connection() then
    return Response.json({ error = "Database not connected" }, 400)
  end
  local body = req:json() or {}
  local sql = str.trim(body.sql or "")
  if sql == "" then return Response.json({ error = "SQL query is empty" }, 400) end
  local first_word = sql:match("^%s*(%a+)")
  local is_read = first_word and ({ SELECT = true, PRAGMA = true, EXPLAIN = true, WITH = true })[first_word:upper()] == true
  -- WITH ... DELETE / UPDATE / INSERT writes too
  if is_read and first_word:upper() == "WITH" then
    for word in sql:gmatch("%a+") do
      if ({ INSERT = true, UPDATE = true, DELETE = true, REPLACE = true })[word:upper()] then is_read = false; break end
    end
  end
  if not is_read and not body.allowWrite then
    return Response.json({ error = "Write queries require allowWrite=true" }, 403)
  end
  local t0 = fs.hrtime_ms()
  if is_read then
    local rows = Db.select(sql)
    return Response.json({ ok = true, rows = json.array(rows), count = #rows, durationMs = math.floor((fs.hrtime_ms() - t0) * 100) / 100 })
  end
  local affected = Db.statement(sql)
  return Response.json({ ok = true, affected = affected, durationMs = math.floor((fs.hrtime_ms() - t0) * 100) / 100 })
end

function M:_api_migrations()
  if not Db.has_connection() then
    return Response.json({ directory = self.migrations_dir, migrations = json.array({}) })
  end
  local status = Migrator.status(self.migrations_dir)
  return Response.json({ directory = self.migrations_dir, migrations = json.array(status) })
end

function M:_api_migrations_run()
  local ran = Migrator.migrate(self.migrations_dir)
  return Response.json({ ok = true, ran = json.array(ran) })
end

function M:_api_migrations_rollback()
  local rolled = Migrator.rollback(self.migrations_dir)
  return Response.json({ ok = true, rolledBack = json.array(rolled) })
end

function M:_api_queue()
  if not Db.has_connection() then
    return Response.json({ stats = { pending = 0, delayed = 0, reserved = 0, failed = 0 }, jobs = json.array({}), failed = json.array({}), progress = json.array({}) })
  end
  local jobs = json.array({})
  for _, j in ipairs(Queue.list(50)) do
    jobs[#jobs + 1] = {
      id = j.id, queue = j.queue, name = j.name, priority = j.priority,
      attempts = j.attempts, maxAttempts = j.max_attempts,
      availableAt = j.available_at, reservedAt = j.reserved_at,
      payload = json.decode(j.payload or "{}") or {},
    }
  end
  local failed = json.array({})
  for _, f in ipairs(Queue.failed(50)) do
    failed[#failed + 1] = {
      id = f.id, queue = f.queue, name = f.name,
      exception_class = "JobError", error_message = f.error, payload = f.payload,
    }
  end
  local progress = json.array({})
  for _, p in ipairs(Queue.recent_progress(30)) do
    progress[#progress + 1] = {
      jobId = p.job_id, queue = p.queue, name = p.name, status = p.status,
      progress = p.progress, message = p.message, error = p.error, updatedAt = p.updated_at,
    }
  end
  return Response.json({ stats = Queue.stats(), jobs = jobs, failed = failed, progress = progress })
end

function M:_api_queue_work(req)
  local body = req:json() or {}
  local ran = Queue.work({ queue = body.queue or "default", max_jobs = tonumber(body.max) or 25 })
  return Response.json({ ok = true, processed = #ran, results = json.array(ran) })
end

function M:_api_queue_retry(req)
  local body = req:json() or {}
  if body.all then
    return Response.json({ ok = true, retried = Queue.retry_all() })
  end
  local new_id = Queue.retry(tonumber(body.id) or 0)
  return Response.json({ ok = new_id ~= nil, retried = new_id and 1 or 0, jobId = new_id })
end

function M:_api_queue_forget(req)
  local body = req:json() or {}
  if body.all then
    return Response.json({ ok = true, removed = Queue.flush_failed() })
  end
  local ok = Queue.forget(tonumber(body.id) or 0)
  return Response.json({ ok = ok, removed = ok and 1 or 0 })
end

function M:_api_ui_catalog()
  local files = json.array({})
  local root_len = #self.project.root + 2
  for _, f in ipairs(self.project:source_files() or {}) do
    files[#files + 1] = f:sub(root_len)
  end
  local tables = Db.has_connection() and Schema.tables() or {}
  return Response.json({
    catalog = json.array(UiKit.catalog(self.project)),
    componentsDir = fs.join(self.project:source_dir(), "components"),
    componentsNamespace = "ui.components",
    tables = json.array(tables),
    files = files,
  })
end

function M:_api_ui_remote(req)
  return Response.json(RemoteRegistry.list(self.project, req.query.repo, req.query.branch, req.query.refresh == "1"))
end

function M:_api_ui_remote_preview(req)
  return Response.json(RemoteRegistry.preview(req.query.repo, req.query.branch, req.query.file))
end

function M:_api_ui_remote_demo(req)
  local html, err = RemoteRegistry.render_demo(req.query.repo, req.query.branch, req.query.file, req.query.demo)
  if err then return Response.text(err, 400) end
  return Response.html(html, 200)
end

function M:_api_ui_remote_install(req)
  return Response.json(RemoteRegistry.install(self.project, req:json() or {}))
end

function M:_api_ui_add(req)
  local body = req:json() or {}
  return Response.json(UiKit.add(self.project, body.name, body.force == true))
end

function M:_api_ui_crud(req)
  return Response.json(Scaffold.generate_crud(self.project, req:json() or {}))
end

function M:_api_ui_export(req)
  local body = req:json() or {}
  return Response.json(UiKit.export_bundle(self.project, body.file, body))
end

function M:_api_ui_install(req)
  local body = req:json() or {}
  return Response.json(UiKit.install_bundle(self.project, body.bundle, body.force == true))
end

function M:_api_diagnostics()
  self.project:refresh()
  local problems = json.array({})
  for _, p in ipairs(self.project:problems() or {}) do
    if type(p) == "table" then
      problems[#problems + 1] = { file = p.file or "", line = p.line or 1, column = p.col or 1, message = p.message or tostring(p) }
    else
      problems[#problems + 1] = { file = "", line = 1, column = 1, message = tostring(p) }
    end
  end
  return Response.json({ files = #(self.project:source_files() or {}), problems = problems })
end

return M
