-- Unified Lyn Lua framework entry point re-exporting all subsystems.
local Version = require("lyn.version")
local Project = require("lyn.project")
local App = require("lyn.http.app")
local FileCompiler = require("lyn.compiler.file_compiler")
local ComponentRegistry = require("lyn.runtime.component_registry")
local ServerRegistry = require("lyn.runtime.server_registry")
local BrowserRuntime = require("lyn.runtime.browser_runtime")
local Context = require("lyn.runtime.context")
local Page = require("lyn.runtime.page")
local ZIndex = require("lyn.runtime.z_index")
local RpcError = require("lyn.runtime.rpc_error")
local RawHtml = require("lyn.runtime.raw_html")
local Db = require("lyn.db.db")
local Schema = require("lyn.db.schema")
local Migrator = require("lyn.db.migrator")
local Model = require("lyn.db.model")
local Auth = require("lyn.auth.auth")
local Session = require("lyn.auth.session")
local OAuth = require("lyn.auth.oauth")
local RateLimiter = require("lyn.auth.rate_limiter")
local Permissions = require("lyn.permissions")
local Validator = require("lyn.validation.validator")
local ValidationError = require("lyn.validation.validation_error")
local Storage = require("lyn.storage.storage")
local Mailer = require("lyn.mail.mailer")
local Message = require("lyn.mail.message")
local Queue = require("lyn.queue.queue")
local Schedule = require("lyn.schedule.schedule")
local Live = require("lyn.live.live")
local Mesh = require("lyn.service.mesh")
local ServiceAuth = require("lyn.service.service_auth")
local Env = require("lyn.config.env")
local Config = require("lyn.config.config")
local Request = require("lyn.http.request")
local Response = require("lyn.http.response")
local Cors = require("lyn.http.cors")
local SecurityHeaders = require("lyn.http.security_headers")
local Attributes = require("lyn.http.attributes")
local Outbound = require("lyn.http.outbound")

local M = {
  VERSION = Version.VERSION,
  EXTENSION = Version.EXTENSION,
  Project = Project,
  App = App,
  FileCompiler = FileCompiler,
  ComponentRegistry = ComponentRegistry,
  ServerRegistry = ServerRegistry,
  BrowserRuntime = BrowserRuntime,
  Context = Context,
  Page = Page,
  ZIndex = ZIndex,
  RpcError = RpcError,
  RawHtml = RawHtml,
  Db = Db,
  Schema = Schema,
  Migrator = Migrator,
  Model = Model,
  Auth = Auth,
  Session = Session,
  OAuth = OAuth,
  RateLimiter = RateLimiter,
  Permissions = Permissions,
  Validator = Validator,
  ValidationError = ValidationError,
  Storage = Storage,
  Mailer = Mailer,
  Message = Message,
  Queue = Queue,
  Schedule = Schedule,
  Live = Live,
  Mesh = Mesh,
  ServiceAuth = ServiceAuth,
  Env = Env,
  Config = Config,
  Request = Request,
  Response = Response,
  Cors = Cors,
  SecurityHeaders = SecurityHeaders,
  Attributes = Attributes,
  Outbound = Outbound,
}

function M.compile_source(source, filename)
  return FileCompiler.compile(source, filename or "inline.lynlua")
end

function M.render_page(project_or_root, path, req_opts)
  local project = type(project_or_root) == "string" and Project.new(project_or_root) or project_or_root
  local app = App.new(project)
  local req = Request.new({
    method = (req_opts and req_opts.method) or "GET",
    uri = path or "/",
    headers = req_opts and req_opts.headers or {},
    body = req_opts and req_opts.body or "",
  })
  return app:handle(req)
end

function M.build(project_or_root)
  local project = type(project_or_root) == "string" and Project.new(project_or_root) or project_or_root
  return project:build()
end

return M
