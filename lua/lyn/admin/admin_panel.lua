-- The Admin Console (/_lyn/admin): the app's endpoints and functions for its administrators, with forms, tables and
-- charts, in development and in production. Its pages are the same files in every Lyn port (lyn.dev.shared_ui); this
-- module serves them, decides who gets in, and answers their API (docs/studio-api.md of lyn-php is the contract).
--
-- What it lists is in lyn.admin.discovery, signing in in lyn.admin.sign_in, roles and permissions in
-- lyn.admin.access_control.
local AccessControl = require("lyn.admin.access_control")
local Attributes = require("lyn.http.attributes")
local Auth = require("lyn.auth.auth")
local Discovery = require("lyn.admin.discovery")
local Env = require("lyn.config.env")
local JsonBody = require("lyn.http.json_body")
local LocalVisitor = require("lyn.http.local_visitor")
local ErrorPage = require("lyn.dev.error_page")
local Mask = require("lyn.dev.mask")
local PortInfo = require("lyn.dev.port_info")
local Response = require("lyn.http.response")
local RpcError = require("lyn.runtime.rpc_error")
local Security = require("lyn.http.security")
local ServerRegistry = require("lyn.runtime.server_registry")
local SharedUi = require("lyn.dev.shared_ui")
local SignIn = require("lyn.admin.sign_in")
local ToolHost = require("lyn.http.tool_host")
local ValidationError = require("lyn.validation.validation_error")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}
M.__index = M

M.PREFIX = "/_lyn/admin"
M.HEADER = "X-Lyn-Admin"
M.HOSTS_ENV = "LYN_ADMIN_HOSTS"

M.has_env_credentials = SignIn.has_env_credentials

local HEADERS = {
  ["Cache-Control"] = "no-store",
  ["X-Content-Type-Options"] = "nosniff",
  ["X-Frame-Options"] = "DENY",
  ["Content-Security-Policy"] = "frame-ancestors 'none'",
  ["Cross-Origin-Resource-Policy"] = "same-origin",
  ["Referrer-Policy"] = "no-referrer",
}

-- opts: title; guard (fn(req): true lets it in), ability (what an account needs), authenticate (fn(identity, password,
-- req): true, or the user); built_in_login (false: the app's own sign-in page), require_login; auto_discover (false:
-- only what has -- @admin), include_all; allowed_hosts; prefix, rpc_path, studio_url; and from the app:
-- allow_loopback_dev (without any of these rules, let the developer in on their own computer) and development (a
-- function: whether the app is being developed).
function M.new(project, opts)
  opts = opts or {}
  local prefix = "/" .. tostring(opts.prefix or M.PREFIX):gsub("^/+", ""):gsub("/+$", "")
  if not Security.is_local_redirect(prefix) then
    error("app:admin(): the prefix must be a path such as /_lyn/admin, without control characters or backslashes", 0)
  end
  local self = setmetatable({
    project = project,
    own_title = opts.title,
    guard = opts.guard,
    ability = opts.ability,
    authenticate = opts.authenticate,
    built_in_login = opts.built_in_login ~= false,
    require_login = opts.require_login,
    auto_discover = opts.auto_discover ~= false,
    include_all = opts.include_all == true,
    allow_loopback_dev = opts.allow_loopback_dev == true,
    development = opts.development,
    allowed_hosts = opts.allowed_hosts or {},
    prefix = prefix == "/" and M.PREFIX or prefix,
    rpc_path = opts.rpc_path or "/_lyn/rpc",
    studio_url = opts.studio_url,
  }, M)
  self.sign_in = SignIn.new(self)
  return self
end

function M:handles(path)
  return path == self.prefix or str.starts_with(path, self.prefix .. "/")
end

-- The app's: "Board Admin" with lyn.json's name
function M:title()
  if type(self.own_title) == "string" and str.trim(self.own_title) ~= "" then return self.own_title end
  local name = str.trim(self.project.name or "")
  return (name ~= "" and name or "Lyn") .. " Admin"
end

function M:_studio_url()
  local url = self.studio_url
  if type(url) == "function" then url = url() end
  return Security.is_page_address(url) and url or nil
end

-- A guard, an ability or an authenticator: the app says who may come in, from wherever they are
function M:has_access_rule()
  return self.guard ~= nil or self.ability ~= nil or self.authenticate ~= nil
end

function M:_in_development()
  if Env.is_production() then return false end
  if self.allow_loopback_dev then return true end
  return self.development ~= nil and self.development() == true
end

-- ---------------------------------------------------------------------------------------------------------------
-- Who gets in
-- ---------------------------------------------------------------------------------------------------------------

local function refuse(status, message, headers)
  return Response.json({ ok = false, error = message }, status, headers)
end

local function not_allowed(...)
  return refuse(405, "Method Not Allowed", { Allow = table.concat({ ... }, ", ") })
end

-- With an access rule of its own, or a password on a server, the app may be reached by any name. While it is being
-- developed a password doesn't change what this is for: another site's page reaching this computer by its own name.
function M:_host_refusal(req)
  local allowed = ToolHost.allowed(self.allowed_hosts, M.HOSTS_ENV)
  local own_names = not self:has_access_rule() and (not SignIn.has_env_credentials() or self:_in_development())
  if not own_names and next(allowed) == nil then return nil end
  local host = ToolHost.unknown(req, allowed, own_names)
  if not host then return nil end
  return refuse(403, "Lyn Admin does not answer to Host '" .. host .. "'. Add " .. M.HOSTS_ENV .. "=" .. host
    .. " to .env or pass allowed_hosts to app:admin().")
end

local function not_local(req)
  return refuse(403, "Lyn Admin is restricted to localhost in dev mode unless an ability, authenticator, or guard is configured"
    .. LocalVisitor.reason(req.headers))
end

-- Whether a call was made by the console's own page
local function call_refusal(req)
  if req:header(M.HEADER) ~= "1" then return refuse(403, "Missing " .. M.HEADER .. " header") end
  if not ToolHost.same_site(req) then return refuse(403, "Cross-site requests to Lyn Admin are not allowed") end
  if not ToolHost.same_origin(req) then return refuse(403, "Cross-origin requests to Lyn Admin are not allowed") end
  return nil
end

function M:_login_page(req, raw_peer)
  local accounts = {}
  for i, account in ipairs(self.sign_in:quick_accounts(req, raw_peer)) do
    accounts[i] = SignIn.to_json(SignIn.summary(account))
    accounts[i].id = type(accounts[i].id) == "number" and json.encode_number(accounts[i].id) or accounts[i].id
  end
  return Response.html(SharedUi.admin_login(self:title(), self.prefix, {
    studioUrl = self:_studio_url(), devAccounts = accounts, openAtLocalhost = self.sign_in:open_at_localhost(req, raw_peer) or nil,
  }))
end

function M:_forbidden(is_api, reason)
  if is_api then return refuse(403, "Forbidden") end
  return Response.html(SharedUi.admin_forbidden(self:title(), self.prefix, reason), 403)
end

function M:_ask_to_sign_in(req, raw_peer, is_api)
  if is_api or req:expects_json() then return refuse(401, "Unauthenticated") end
  if self.built_in_login then return self:_login_page(req, raw_peer) end
  return Response.redirect(Auth.login_redirect(), 302)
end

-- Whether the app has accounts can't be told, so nobody gets in until its database answers
local function accounts_unreachable(self, err, is_api)
  ServerRegistry.report(err, "admin sign-in")
  if is_api then return refuse(503, SignIn.UNREACHABLE) end
  return Response.html(SharedUi.admin_forbidden(self:title(), self.prefix, SignIn.UNREACHABLE), 403)
end

function M:_access_refusal(req, raw_peer, is_api)
  if self.guard ~= nil then
    if self.guard(req) == true then return nil end
    return self:_forbidden(is_api, "Your request was rejected by the configured admin guard.")
  end
  self.project:boot()
  Auth.clear_cache()
  -- (an app that asks for no sign-in needs no accounts)
  local signed_in = (self.ability ~= nil or self.require_login ~= false) and self.sign_in:user(req, raw_peer) ~= nil
  if self.ability ~= nil then
    if not signed_in and not Auth.check() then
      if not self.sign_in:has_own_accounts() then SignIn.has_users_table() end -- (raises while they can't be read)
      return self:_ask_to_sign_in(req, raw_peer, is_api)
    end
    if Auth.can(self.ability) then return nil end
    return self:_forbidden(is_api, "Signed-in account lacks the required '" .. self.ability .. "' permission.")
  end
  if self.sign_in:is_required() then
    if signed_in then return nil end
    return self:_ask_to_sign_in(req, raw_peer, is_api)
  end
  if not self.allow_loopback_dev then return refuse(403, "Forbidden") end
  return not LocalVisitor.is_local_request(req, raw_peer) and not_local(req) or nil
end

-- ---------------------------------------------------------------------------------------------------------------
-- What it lists, and running it
-- ---------------------------------------------------------------------------------------------------------------

function M:_may_use(ability)
  if not ability then return true end
  if self.ability ~= nil or self.guard ~= nil or Auth.check() then return Auth.can(ability) end
  -- (the developer, with nobody signed in: it is listed, and its own -- @auth still answers)
  return self.allow_loopback_dev
end

-- mine: only what the current user may use
function M:discover(mine)
  return Discovery.of(self.project, { auto = self.auto_discover, all = self.include_all,
    may = mine and function(ability) return self:_may_use(ability) end or nil })
end

function M:_schema(req, raw_peer)
  local found = self:discover(self.ability ~= nil or self.guard ~= nil)
  local counts = { total = #found.items, groups = #found.groups, endpoints = 0, rpcs = 0, adminRpcs = 0, byType = json.object({}) }
  local count_of = { endpoint = "endpoints", rpc = "rpcs", admin_rpc = "adminRpcs" }
  for _, item in ipairs(found.items) do
    counts[count_of[item.kind]] = counts[count_of[item.kind]] + 1
    counts.byType[item.type] = (counts.byType[item.type] or 0) + 1
  end
  local readable, user = pcall(self.sign_in.user, self.sign_in, req, raw_peer)
  user = readable and user or SignIn.summary(Auth.user())
  return Response.json({
    ok = true,
    title = self:title(),
    prefix = self.prefix,
    framework = PortInfo.framework(self.project),
    features = PortInfo.admin_features(),
    text = PortInfo.admin_text(),
    rpcPath = self.rpc_path,
    studioUrl = self:_studio_url() or json.null,
    mode = self.sign_in:is_configured() and "guarded" or "dev-loopback",
    loggedIn = user ~= nil,
    loginAvailable = self.sign_in:is_available(),
    user = SignIn.to_json(user),
    rbacSummary = AccessControl.counts(self.project),
    counts = counts,
    groups = found.groups,
    items = found.items,
  })
end

-- What an unexpected error says is for the developer at this computer, not for each administrator
function M:_error_text(err, req)
  return ErrorPage.is_allowed(req, self.allow_loopback_dev) and Mask.message(err) or "Internal Server Error"
end

-- What a handler answered: { status, body }
local function answered(result)
  if not Response.is_response(result) then
    if result == nil then result = json.null end
    return 200, { ok = true, status = 200, result = result }
  end
  local value, err = json.decode(result.body or "", { null_value = json.null })
  if err or value == nil then value = result.body or "" end
  return result.status >= 400 and result.status or 200, { ok = result.status < 400, status = result.status, result = value }
end

-- What it failed with
function M:_failed(err, id, req)
  if ValidationError.is_validation_error(err) then
    return 422, { ok = false, status = 422, error = Mask.message(err.message), errors = err.errors }
  end
  if not RpcError.is_error(err) then
    local mapped = ServerRegistry.map_exception(err)
    if not RpcError.is_error(mapped) then
      ServerRegistry.report(err, "admin invoke " .. id)
      return 500, { ok = false, status = 500, error = self:_error_text(err, req) }
    end
    err = mapped
  end
  return err.status, { ok = false, status = err.status, error = Mask.message(err.message), data = err.data }
end

function M:_invoke(req)
  local body = JsonBody.of(req)
  local id = str.trim(body:text("id"))
  if id == "" then RpcError.raise("Specify an admin item id", 400) end
  local args = body:value("args")
  if args ~= nil and (type(args) ~= "table" or (json.is_array(args) and #args > 0)) then
    RpcError.raise('"args" must be an object', 422)
  end
  local target = self:discover(false).handlers[id]
  if not target then RpcError.raise("Unknown admin action '" .. str.log_safe(id, 200) .. "'", 404) end
  if not self:_may_use(target.ability) then RpcError.raise("Forbidden", 403) end

  args = (json.decode(req.body) or {}).args -- (as a call from a page has them: without marks for null)
  if type(args) ~= "table" then args = {} end
  local sym, started = target.sym, fs.hrtime_ms()
  local ok, result = pcall(function()
    -- The app's own rule for its server functions (ServerRegistry.configure({ guard = ... })) holds here too
    if target.kind ~= "endpoint" and not target.registered then ServerRegistry.check_guard(sym.fqn, args, req) end
    local bound, n = ServerRegistry.bind_args(sym, args, req)
    return Attributes.call_for_rpc(sym.meta, req, function() return target.fn(unpack(bound, 1, n)) end, sym.fqn)
  end)
  local status, answer
  if ok then status, answer = answered(result) else status, answer = self:_failed(result, id, req) end
  answer.durationMs = math.floor((fs.hrtime_ms() - started) * 100) / 100
  return Response.json(answer, status)
end

-- ---------------------------------------------------------------------------------------------------------------

local ACTIONS = {
  schema = function(self, req, raw_peer) return self:_schema(req, raw_peer) end,
  invoke = function(self, req)
    if req.method ~= "POST" then return not_allowed("POST") end
    return self:_invoke(req)
  end,
  docs = function(_, req)
    if req.method ~= "GET" then return not_allowed("GET") end
    return Response.json({ ok = true, sections = PortInfo.admin_docs() })
  end,
}

local SIGN_IN = {
  login = function(self, req) return self.sign_in:login(req) end,
  logout = function(self, req) return self.sign_in:logout(req) end,
  ["dev-login"] = function(self, req, raw_peer) return self.sign_in:quick_login(req, raw_peer) end,
}

-- An action's answer, or its failure as one
function M:_answer(fn, req, raw_peer, action)
  local ok, res = pcall(fn, self, req, raw_peer)
  if ok then return res end
  if SignIn.is_unreachable(res) then return accounts_unreachable(self, res, true) end
  if RpcError.is_error(res) then return refuse(res.status, Mask.message(res.message)) end
  if ValidationError.is_validation_error(res) then return refuse(422, Mask.message(res.message)) end
  ServerRegistry.report(res, "admin api " .. action)
  return refuse(500, self:_error_text(res, req))
end

local function page(req, render)
  if req.method ~= "GET" and req.method ~= "HEAD" then return not_allowed("GET", "HEAD") end
  local res = render()
  if req.method == "HEAD" then res.body = "" end
  return res
end

function M:_handle(req, raw_peer)
  local sub = req.path:sub(#self.prefix + 1)
  local action = sub:match("^/api/(.*)$")

  local refused = self:_host_refusal(req)
  if refused then return refused end
  if self.allow_loopback_dev and not self.sign_in:is_configured() and not LocalVisitor.is_local_request(req, raw_peer) then
    return not_local(req)
  end
  if sub == "/login" then
    return page(req, function()
      self.project:boot()
      return self:_login_page(req, raw_peer)
    end)
  end
  if action and SIGN_IN[action] then
    return call_refusal(req) or self:_answer(SIGN_IN[action], req, raw_peer, action)
  end

  local ok, res = pcall(self._access_refusal, self, req, raw_peer, action ~= nil)
  if not ok then
    if not SignIn.is_unreachable(res) then error(res, 0) end
    return accounts_unreachable(self, res, action ~= nil)
  end
  if res then return res end
  if sub == "" or sub == "/" then
    return page(req, function() return Response.html(SharedUi.admin(self:title(), self.prefix)) end)
  end
  if not action then return Response.text("Not Found", 404) end

  refused = call_refusal(req)
  if refused then return refused end
  return self:_answer(ACTIONS[action] or function()
    return (action == "rbac" or str.starts_with(action, "rbac/")) and AccessControl.answer(self, action, req, raw_peer)
      or refuse(404, "Unknown admin API endpoint")
  end, req, raw_peer, action)
end

function M:handle(req, raw_peer)
  return self:_handle(req, raw_peer):with_headers(HEADERS)
end

return M
