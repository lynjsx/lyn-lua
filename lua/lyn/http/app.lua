-- Full-stack Lyn Lua HTTP Application: pages, JSON/multipart endpoints, RPCs, Live SSE/ETag,
-- browser runtime assets, static files, Middleware pipeline, HMR, Lyn Studio, Admin Console, Profiler & Dev ErrorPage.
local Project = require("lyn.project")
local Request = require("lyn.http.request")
local Response = require("lyn.http.response")
local Pipeline = require("lyn.http.pipeline")
local SecurityHeaders = require("lyn.http.security_headers")
local Pages = require("lyn.routing.pages")
local Endpoints = require("lyn.routing.endpoints")
local BrowserRuntime = require("lyn.runtime.browser_runtime")
local ServerRegistry = require("lyn.runtime.server_registry")
local Context = require("lyn.runtime.context")
local Env = require("lyn.config.env")
local Security = require("lyn.http.security")
local LocalVisitor = require("lyn.http.local_visitor")
local Signing = require("lyn.auth.signing")
local SourceMap = require("lyn.compiler.source_map")
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}
M.__index = M

local MIME_TYPES = {
  [".css"] = "text/css; charset=utf-8",
  [".js"] = "application/javascript; charset=utf-8",
  [".mjs"] = "application/javascript; charset=utf-8",
  [".json"] = "application/json; charset=utf-8",
  [".svg"] = "image/svg+xml",
  [".png"] = "image/png",
  [".jpg"] = "image/jpeg",
  [".jpeg"] = "image/jpeg",
  [".gif"] = "image/gif",
  [".webp"] = "image/webp",
  [".ico"] = "image/x-icon",
  [".txt"] = "text/plain; charset=utf-8",
  [".xml"] = "application/xml; charset=utf-8",
  [".html"] = "text/html; charset=utf-8",
  [".woff2"] = "font/woff2",
  [".csv"] = "text/csv; charset=utf-8",
}

local function refuse_in_production(what)
  if Env.is_production() then
    error(what .. " cannot be enabled when APP_ENV/LYN_ENV is production")
  end
end

local function csv_list(v)
  local out = {}
  for item in tostring(v or ""):gmatch("[^,%s]+") do out[#out + 1] = item end
  return out
end

-- opts (all optional):
--   trusted_proxies = { "10.0.0.0/8", ... }   (else LYN_TRUSTED_PROXIES, comma-separated)
--   redirect_hosts  = { "pay.example.com" }   (else LYN_REDIRECT_HOSTS) hosts Response.redirect may send users to
--   allowed_origins = { "https://app.example" } (else LYN_ALLOWED_ORIGINS) cross-origin callers allowed on endpoints
--   max_body_bytes / max_json_bytes           (else LYN_MAX_BODY_BYTES / LYN_MAX_JSON_BYTES; 10 MiB / 1 MiB)
-- The project's .env is loaded first (real environment variables win), so every setting below can live there.
function M.new(project, opts)
  opts = opts or {}
  if type(project.load_env) == "function" then project:load_env() end
  -- H-03: production refuses to boot without an APP_KEY of at least 32 bytes.
  Signing.require_app_key()
  local proxies = opts.trusted_proxies or csv_list(Env.get("LYN_TRUSTED_PROXIES"))
  if #proxies > 0 then Request.trust_proxies(proxies) end
  local rhosts = opts.redirect_hosts or csv_list(Env.get("LYN_REDIRECT_HOSTS"))
  if #rhosts > 0 then Security.allow_redirect_hosts(rhosts) end
  local origins = opts.allowed_origins or csv_list(Env.get("LYN_ALLOWED_ORIGINS"))
  if #origins > 0 then Security.allow_origins(origins) end
  Request.configure_limits({
    max_body_bytes = opts.max_body_bytes or tonumber(Env.get("LYN_MAX_BODY_BYTES") or ""),
    max_json_bytes = opts.max_json_bytes or tonumber(Env.get("LYN_MAX_JSON_BYTES") or ""),
  })
  local RateLimiter = require("lyn.auth.rate_limiter")
  RateLimiter.use_default_directory(fs.join(project:cache_path(), "ratelimit"))
  require("lyn.service.mesh").boot_from_env() -- LYN_SERVICE_NAME and LYN_SERVICE_MAP; app/boot.lua can add to it
  project:boot()
  -- app/boot.lua may have set LYN_ENV/APP_ENV itself (Env.load of another file, Env.set): check the key again.
  Signing.require_app_key()
  local middlewares = {}
  for i, mw in ipairs(project.middlewares or {}) do middlewares[i] = mw end
  return setmetatable({
    project = project,
    rpc_path = opts.rpc_path or "/_lyn/rpc",
    runtime_path = opts.runtime_path or "/_lyn/lyn.js",
    live_path = opts.live_path or "/_lyn/live",
    lang = opts.lang or "en",
    middlewares = middlewares, -- those of project:use() in app/boot.lua, then those of app:use()
    security_headers = true,
    hsts = opts.hsts,
    _hmr = nil,
    _studio = nil,
    _admin = nil,
    _profiler = nil,
    _live_sse_push = false,
    _not_static = {}, -- addresses of pages and endpoints, for which public/ has no file (_answered_by)
  }, M)
end

function M.from_config(lyn_json_path, opts)
  return M.new(Project.from_config(lyn_json_path), opts)
end

function M:use(...)
  for i = 1, select("#", ...) do
    local mw = select(i, ...)
    if mw then self.middlewares[#self.middlewares + 1] = mw end
  end
  return self
end

function M:without_security_headers()
  self.security_headers = false
  return self
end

function M:hot(public_dir)
  refuse_in_production("Hot reloading (app:hot())")
  local Hmr = require("lyn.dev.hmr")
  local AdminPanel = require("lyn.admin.admin_panel")
  self._hmr = Hmr.new(self.project, public_dir or self.project:public_path())
  self:studio()
  if not self._admin then
    self._admin = AdminPanel.new(self.project, {
      allow_loopback_dev = true,
      rpc_path = self.rpc_path,
      studio_url = function() return self._studio and "/_lyn/studio" or nil end,
    })
  end
  return self
end

function M:studio(opts)
  refuse_in_production("Lyn Studio (app:studio())")
  opts = opts or {}
  local Profiler = require("lyn.dev.profiler")
  local Studio = require("lyn.dev.studio")
  local Db = require("lyn.db.db")
  self._profiler = self._profiler or Profiler.new(self.project:cache_path(), {
    params_of = function(path) return select(2, self.project:routes():match_page(path)) end,
  })
  self._studio = Studio.new(self.project, self._profiler, {
    migrations_dir = opts.migrations_dir,
    guard = opts.guard,
    allowed_hosts = opts.allowed_hosts,
    global_middlewares = function() return self:describe_middlewares() end,
  })
  Db.enable_query_log(true)
  return self
end

function M:admin(opts)
  opts = opts or {}
  local AdminPanel = require("lyn.admin.admin_panel")
  local has_auth = opts.guard ~= nil or opts.ability ~= nil or opts.authenticate ~= nil or AdminPanel.has_env_credentials()
  if not has_auth then
    refuse_in_production("Unguarded Lyn Admin (app:admin() without guard, ability, authenticate, or LYN_ADMIN_PASSWORD)")
  end
  self._admin = AdminPanel.new(self.project, {
    title = opts.title,
    guard = opts.guard,
    ability = opts.ability,
    authenticate = opts.authenticate,
    built_in_login = opts.built_in_login ~= false,
    require_login = opts.require_login,
    auto_discover = opts.auto_discover ~= false,
    include_all = opts.include_all == true,
    allow_loopback_dev = not has_auth,
    development = function() return self._hmr ~= nil end,
    allowed_hosts = opts.allowed_hosts or {},
    prefix = opts.prefix or AdminPanel.PREFIX,
    rpc_path = self.rpc_path,
    studio_url = function() return self._studio and "/_lyn/studio" or nil end,
  })
  return self
end

function M:describe_middlewares()
  local out = {}
  for _, mw in ipairs(self.middlewares) do
    if type(mw) == "table" and mw.__name then
      out[#out + 1] = mw.__name
    elseif type(mw) == "table" and getmetatable(mw) and getmetatable(mw).__name then
      out[#out + 1] = getmetatable(mw).__name
    else
      out[#out + 1] = "function"
    end
  end
  return out
end

function M:hmr() return self._hmr end
function M:studio_panel() return self._studio end
function M:admin_panel() return self._admin end
function M:profiler() return self._profiler end

function M:serve_runtime_asset(req)
  local part = req.query.part or "lyn"
  if part ~= "lyn" and part ~= "nav" and part ~= "hmr" then
    return Response.text("Not Found", 404)
  end
  local code = BrowserRuntime.part(part)
  if not code then return Response.text("Not Found", 404) end
  local cc = req.query.v and "public, max-age=31536000, immutable" or "no-cache"
  return Response.new(200, {
    ["Content-Type"] = "application/javascript; charset=utf-8",
    ["Cache-Control"] = cc,
    ["X-Content-Type-Options"] = "nosniff",
  }, code)
end

function M:serve_static(path)
  local pub = self.project:public_path()
  if not pub then return nil end
  if path:find("..", 1, true) or path:find("[%z\\]") then return nil end
  -- "//reports/x.pdf" is not "/reports/x.pdf" to a middleware that checks the prefix
  if path:find("//", 1, true) then return nil end
  local rel = path:gsub("^/+", "")
  if rel == "" then return nil end
  -- H-10: no dotfiles or dot-directories (.env, .git/...), except /.well-known/.
  for seg in rel:gmatch("[^/]+") do
    if seg:sub(1, 1) == "." and not (seg == ".well-known" and rel:sub(1, 12) == ".well-known/") then return nil end
  end
  local candidate = fs.join(pub, rel)
  local real_pub = fs.realpath(pub)
  local real_file = fs.realpath(candidate)
  if not real_pub or not real_file or not str.starts_with(real_file, real_pub .. "/") or not fs.is_file(real_file) then
    return nil
  end
  local data = fs.read_file(real_file)
  if not data then return nil end
  local ext = fs.extname(real_file):lower()
  return Response.new(200, {
    ["Content-Type"] = MIME_TYPES[ext] or "application/octet-stream",
    ["Cache-Control"] = self._hmr and "no-cache" or "public, max-age=3600",
  }, data)
end

-- public/ was asked first and has no file at this address. Once the project is frozen (`serve --freeze`), that is asked
-- once for each address a route names in full (/about, not /posts/7): such a file comes with a deploy, not in between.
function M:_answered_by(route, req)
  if self.project:is_frozen() and route.path == req.path and (req.method == "GET" or req.method == "HEAD") then
    self._not_static[req.path] = true
  end
end

function M:handle_live(req)
  local Live = require("lyn.live.live")
  local Auth = require("lyn.auth.auth")
  local raw_ch = req.query.channels or ""
  local channels = {}
  for ch in raw_ch:gmatch("[^,]+") do
    local t = str.trim(ch)
    if t ~= "" then channels[#channels + 1] = t end
  end
  if #channels == 0 or #channels > 32 then
    return Response.json({ ok = false, error = "Specify between 1 and 32 channels" }, 400)
  end
  local user = Auth.user()
  for _, ch in ipairs(channels) do
    if not Live.can_subscribe(ch, user) then
      return Response.json({ ok = false, error = "Forbidden channel: " .. ch }, 403)
    end
  end
  local since = str.decimal(req.query.since) or str.decimal(req:header("last-event-id")) or 0
  local res_data = Live.since(channels, since, 50)
  local cursor = res_data.cursor or since
  local etag = 'W/"live-' .. tostring(cursor) .. '"'

  if req:is_sse() then
    local chunks = { "retry: 1500\n" }
    local json = require("lyn.util.json")
    if #res_data.events == 0 then
      chunks[#chunks + 1] = ": cursor " .. tostring(cursor) .. "\n\n"
    else
      for _, ev in ipairs(res_data.events) do
        chunks[#chunks + 1] = "id: " .. tostring(ev.id) .. "\ndata: " .. json.encode(ev) .. "\n\n"
      end
    end
    return Response.sse(table.concat(chunks), { ETag = etag })
  end

  local hub_conn = Live.hub_connection_for(channels)
  if not hub_conn and #res_data.events == 0 and req:header("if-none-match") == etag then
    return Response.new(304, { ETag = etag, ["Cache-Control"] = "no-store" }, "")
  end

  local payload = { cursor = cursor, events = res_data.events }
  if hub_conn then
    for k, v in pairs(hub_conn) do payload[k] = v end
  end
  return Response.json(payload, 200, { ETag = etag, ["Cache-Control"] = "no-store" })
end

function M:apply_security_headers(res, req)
  if not self.security_headers then return res end
  for _, mw in ipairs(self.middlewares) do
    if type(mw) == "table" and mw.is_security_headers then return res end
  end
  return SecurityHeaders.new(nil, { hsts = self.hsts }):handle(req, function() return res end)
end

-- What caches may do with a response (H-39). A response that sets a cookie, or that answers a request with a cookie
-- or an Authorization header, can be personal: without a Cache-Control of its own it gets "private, no-cache", and
-- a "public" one that would hand a cookie to a shared cache is made private.
local function guard_caching(res, req)
  local cc = res:header("Cache-Control")
  local sets_cookie = #(res.cookies or {}) > 0
  if not cc then
    if sets_cookie or (req:header("cookie") or "") ~= "" or (req:header("authorization") or "") ~= "" then
      return res:with_header("Cache-Control", "private, no-cache")
    end
  elseif sets_cookie and (cc:lower():find("public", 1, true) or cc:lower():find("s-maxage", 1, true)) then
    return res:with_header("Cache-Control", "private, no-cache")
  end
  return res
end

-- A page with source maps is for the developer who asked for it: no cache may keep it and no ETag names it. When a
-- middleware that keeps pages has given one to somebody else, the maps go.
local function guard_maps(res, req)
  local Registry = require("lyn.runtime.component_registry")
  if not Registry.is_debug() or type(res.body) ~= "string" or not SourceMap.has_map(res.body) then return res end
  if Registry.may_have_maps(req) then return res:with_header("Cache-Control", "no-store"):with_header("ETag", nil) end
  res = res:with_header("ETag", nil):with_header("Content-Length", nil)
  res.body = SourceMap.without_maps(res.body)
  return res
end

-- The 500 a visitor gets for an unexpected error: JSON for an endpoint, an RPC or a client that asked for JSON
-- (DC-13), a page for the rest
local function plain_500(req, kind)
  if kind == "endpoint" or kind == "rpc" or (req and type(req.expects_json) == "function" and req:expects_json()) then
    return Response.json({ ok = false, error = "Internal Server Error" }, 500, { ["Cache-Control"] = "no-store" })
  end
  return Response.html("<!doctype html><html><head><meta charset=\"utf-8\"><title>Server Error</title></head><body><h1>500 — Something went wrong</h1></body></html>", 500, { ["Cache-Control"] = "no-store" })
end

-- The answer to an unexpected error, which the terminal (or the app's error_reporter) has too: the error page for the
-- developer at this computer, a page that says nothing for everybody else
function M:_answer_error(err, req, kind, where, traceback)
  ServerRegistry.report(err, where)
  local ErrorPage = require("lyn.dev.error_page")
  local json_answer = kind == "endpoint" or kind == "rpc"
  if ErrorPage.is_allowed(req, self._hmr ~= nil) then
    return ErrorPage.render(err, self.project, req, require("lyn.db.db").query_log(), traceback, json_answer)
  end
  if self._hmr or ServerRegistry.is_debug() then return ErrorPage.plain(json_answer or (req and req:expects_json())) end
  return plain_500(req, kind)
end

-- Core request dispatcher: accepts Request object OR (method, uri, headers, body). Always returns a Response: an
-- error outside the app's own pipeline (session store, Studio, Admin) is reported and answered with a 500.
function M:handle(...)
  return require("lyn.permissions").for_request(self.handle_request, self, ...)
end

function M:handle_request(req_or_method, uri, headers, body)
  local Db = require("lyn.db.db")
  Db.look_for_replaced_files()
  local open = Db.open_transactions()
  local traceback
  local ok, res, req = xpcall(self._handle, function(e)
    traceback = debug.traceback(tostring(e), 2)
    return e
  end, self, req_or_method, uri, headers, body)
  local left = Db.rollback_leftover(open)
  if #left > 0 then
    ServerRegistry.report("a transaction was left open and has been rolled back (" .. table.concat(left, ", ") .. ")",
      "request handling")
  end
  if ok then return guard_maps(guard_caching(res, req), req) end
  local r = type(req_or_method) == "table" and req_or_method.is_lyn_request and req_or_method or nil
  return self:_answer_error(res, r, nil, "request handling", traceback)
end

function M:_handle(req_or_method, uri, headers, body)
  local req = (type(req_or_method) == "table" and req_or_method.is_lyn_request)
    and req_or_method
    or Request.new({ method = req_or_method, uri = uri, headers = headers, body = body })

  req.dev_server = self._hmr ~= nil -- (for the answers of server functions, see lyn.dev.error_page)

  -- Session request lifecycle
  local Session = require("lyn.auth.session")
  local Auth = require("lyn.auth.auth")
  local Permissions = require("lyn.permissions")
  Session.start_from_request(req)
  Auth.clear_cache()
  Permissions.clear_cache()
  Context.reset()
  require("lyn.live.live").begin_request()
  require("lyn.runtime.z_index").begin_request()

  local path = req.path

  -- 0. The node of one service answers its own server functions (and whether it is up), nothing else: no pages,
  -- endpoints, files, live updates, Studio or admin console. ServerRegistry.handle asks for the service token.
  local Mesh = require("lyn.service.mesh")
  if Mesh.is_isolated_service() and path ~= self.rpc_path then
    local up = path == "/_lyn/health" and (req.method == "GET" or req.method == "HEAD")
    return self:apply_security_headers(
      Response.json(up and { ok = true } or { ok = false, error = "Not Found" }, up and 200 or 404,
        { ["Cache-Control"] = "no-store" }), req), req
  end

  -- 1. Studio (bypass app middlewares; uses raw_peer for localhost check)
  if self._studio and self._studio:handles(path) then
    local res = self._studio:handle(req)
    return self:apply_security_headers(Session.attach_cookie(res, req), req), req
  end

  -- 2. HMR endpoint (dev only, bypasses app CORS; loopback peer only, like Studio)
  if self._hmr and path == "/_lyn/hmr" then
    local refused = self._studio and (self._studio:refuse_request(req) or self._studio:refuse_peer(req))
    if refused then return refused, req end
    return self._hmr:response(), req
  end

  -- 3. Admin Console (dev & prod)
  if self._admin and self._admin:handles(path) then
    local res = self._admin:handle(req, req.raw_peer)
    return Session.attach_cookie(res, req), req
  end

  -- 4. Browser Runtime JS assets
  if path == self.runtime_path or path == "/_lyn/assets/lyn.js" or path == "/_lyn/assets/nav.js" or path == "/_lyn/assets/hmr.js" then
    if path:match("/nav%.js$") then req.query.part = "nav"
    elseif path:match("/hmr%.js$") then req.query.part = "hmr" end
    return self:apply_security_headers(self:serve_runtime_asset(req), req), req
  end

  -- H-06: over-limit bodies were not parsed (Request.new); refuse them before any handler sees the request.
  if req.body_too_large then
    return self:apply_security_headers(Response.json({ ok = false, error = "Payload Too Large" }, 413,
      { Connection = "close" }), req), req
  end
  if req.body_error then
    local status = req.body_error:find("Too many multipart parts", 1, true) and 413 or 400
    return self:apply_security_headers(Response.json({ ok = false, error = req.body_error }, status), req), req
  end
  -- A JSON body that isn't valid JSON (or nests deeper than lyn.util.json's MAX_DEPTH) is refused here, for every
  -- endpoint, RPC and page alike, rather than read as no body at all (DC-13)
  local json_err = req:json_error()
  if json_err then
    return self:apply_security_headers(Response.json({ ok = false, error = "Invalid JSON payload: " .. json_err }, 400), req), req
  end

  -- Main pipeline with optional Profiler & Dev ErrorPage
  local Db = require("lyn.db.db")
  local t0 = fs.hrtime_ms()
  if self._profiler then Db.flush_query_log() end
  local route_info = { kind = "none", pattern = path, handler = "" }

  local err_traceback
  local ok, res = xpcall(function()
    return Pipeline.run(req, self.middlewares, function(r)
      -- 5. RPC endpoint
      if r.path == self.rpc_path then
        route_info = { kind = "rpc", pattern = self.rpc_path, handler = (r:json() or {}).fn or "batch" }
        self.project:refresh()
        return ServerRegistry.handle(r)
      end

      -- 6. Live realtime endpoint
      if r.path == self.live_path then
        route_info = { kind = "live", pattern = self.live_path, handler = "Live" }
        return self:handle_live(r)
      end

      -- 7. Static files from public/
      if r.method == "GET" or r.method == "HEAD" then
        local st_res = not self._not_static[r.path] and self:serve_static(r.path)
        if st_res then
          route_info = { kind = "static", pattern = r.path, handler = "public" }
          return st_res
        end
      end

      -- Refresh project sources (O(1) fast path when unchanged, instant recompile in dev!)
      local c0 = fs.hrtime_ms()
      self.project:refresh()
      local compile_ms = fs.hrtime_ms() - c0
      if #self.project:problems() > 0 then
        error(self.project:problems()[1], 0)
      end

      local rt = self.project:routes()

      -- 8. JSON / Multipart Endpoints
      local ep, ep_params, allowed_methods = rt:match_endpoint(r.method, r.path)
      if ep then
        r.route_params = ep_params
        self:_answered_by(ep, r)
        route_info = { kind = "endpoint", pattern = ep.path, handler = ep.fn }
        return Endpoints.dispatch(ep, ep_params, r)
      elseif allowed_methods then
        return Response.json({ ok = false, error = "Method Not Allowed" }, 405, { Allow = table.concat(allowed_methods, ", ") })
      end

      -- 9. File-based & @route Pages
      if r.method == "GET" or r.method == "HEAD" then
        local page_route, page_params = rt:match_page(r.path)
        if page_route then
          r.route_params = page_params
          self:_answered_by(page_route, r)
          route_info = { kind = "page", pattern = page_route.path, handler = page_route.component }
          return Pages.render(self.project, page_route, page_params, r, {
            hot = self._hmr ~= nil,
            rpc_path = self.rpc_path,
            runtime_path = self.runtime_path,
            lang = self.lang,
            compile_ms = compile_ms,
          })
        end
      end

      -- 10. 404 NotFound
      route_info = { kind = "not_found", pattern = r.path, handler = "NotFound" }
      return Pages.render_not_found(self.project, r, {
        hot = self._hmr ~= nil,
        rpc_path = self.rpc_path,
        runtime_path = self.runtime_path,
        lang = self.lang,
      })
    end)
  end, function(e)
    err_traceback = debug.traceback(type(e) == "string" and e or tostring(e), 2)
    return e
  end)

  local err_msg = nil
  if not ok then
    err_msg = tostring(res)
    res = self:_answer_error(res, req, route_info.kind, req.method .. " " .. req.path, err_traceback)
  end

  -- A file from public/ is the same for everyone and cacheable: it never carries a session cookie.
  if route_info.kind ~= "static" then res = Session.attach_cookie(res, req) end
  res = self:apply_security_headers(res, req)

  if self._profiler then
    local dur = math.floor((fs.hrtime_ms() - t0) * 100) / 100
    local rec_ok, rec_err = pcall(self._profiler.record, self._profiler, req, res, route_info, Db.query_log(), dur, err_msg)
    if not rec_ok then ServerRegistry.report(rec_err, "profiler") end
  end

  return res, req
end

function M:serve(opts)
  local DevServer = require("lyn.http.dev_server")
  return DevServer.new(self, opts):start()
end

return M
