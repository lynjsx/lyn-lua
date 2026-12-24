-- Server symbol & RPC registry handling POST /_lyn/rpc (single + batch, CSRF, Same-Origin,
-- attributes enforcement, microservice mesh forwarding, and error masking).
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local RpcError = require("lyn.runtime.rpc_error")
local Response = require("lyn.http.response")
local Env = require("lyn.config.env")

local M = {}

M.MAX_BATCH = 100
M.DEFAULT_MAX_BODY = 1048576 -- 1 MiB

local symbols = {}          -- fqn -> { fqn, fn, params, meta, source, line, is_rpc }
local exposed_rpcs = {}     -- fqn -> true
local config = {
  max_body_bytes = M.DEFAULT_MAX_BODY,
  guard = nil,
  debug = false,
  error_reporter = nil,
  exception_mapper = nil,
}

function M.configure(opts)
  opts = opts or {}
  if opts.max_body_bytes ~= nil then config.max_body_bytes = tonumber(opts.max_body_bytes) or M.DEFAULT_MAX_BODY end
  if opts.guard ~= nil then config.guard = opts.guard end
  if opts.debug ~= nil then config.debug = opts.debug == true end
  if opts.error_reporter ~= nil then config.error_reporter = opts.error_reporter end
  if opts.exception_mapper ~= nil then config.exception_mapper = opts.exception_mapper end
end

function M.max_body_bytes()
  return config.max_body_bytes
end

function M.is_debug()
  return config.debug and not Env.is_production()
end

-- Reports an unexpected error. Without a configured error_reporter the error is logged to stderr (H-02), so a
-- production 500 (whose body says nothing) still leaves a trace server-side.
function M.report(err, where)
  if type(config.error_reporter) == "function" then
    pcall(config.error_reporter, err, where)
    return
  end
  if M.quiet_reports then return end
  pcall(function()
    io.stderr:write(string.format("[lyn] %s error in %s: %s\n", os.date("!%Y-%m-%dT%H:%M:%SZ"),
      str.log_safe(where or "?", 500), str.log_safe(err, 8000)))
  end)
end

function M.map_exception(err)
  if type(config.exception_mapper) == "function" then
    return config.exception_mapper(err)
  end
  return nil
end

function M.register_symbol(fqn, fn, info)
  info = info or {}
  symbols[fqn] = {
    fqn = fqn,
    fn = fn,
    params = info.params or {},
    meta = info.meta or {},
    source = info.source or "",
    line = info.line or 0,
    is_rpc = info.is_rpc == true or exposed_rpcs[fqn] == true,
  }
end

function M.is_exposed(fqn)
  local sym = M.get_symbol(fqn)
  return exposed_rpcs[fqn] == true or (sym ~= nil and sym.is_rpc == true)
end

function M.expose_rpc(fqn)
  exposed_rpcs[fqn] = true
  if symbols[fqn] then symbols[fqn].is_rpc = true end
end

function M.register(fqn, fn, info)
  M.register_symbol(fqn, fn, info)
  M.expose_rpc(fqn)
end

local BUILT_IN = {} -- name -> symbol of Lyn's own RPCs

function M.get_symbol(fqn)
  if symbols[fqn] then return symbols[fqn] end
  if BUILT_IN[fqn] and exposed_rpcs[fqn] then return BUILT_IN[fqn] end
  local suffix = "." .. fqn
  for k, v in pairs(symbols) do
    if k == fqn or k:sub(-#suffix) == suffix then
      return v
    end
  end
  return nil
end

-- live("job:" .. id, job_progress(id)) re-reads the job through this RPC. The compiler exposes it only in an app that
-- writes that; who may call it is who may subscribe to the job's channel (its owner, or Queue.job_guard).
BUILT_IN.job_progress = {
  fqn = "job_progress",
  fn = function(job_id)
    local Auth = require("lyn.auth.auth")
    if not require("lyn.live.live").can_subscribe("job:" .. string.format("%.0f", job_id or 0), Auth.user()) then
      RpcError.raise("Forbidden", 403)
    end
    return require("lyn.queue.queue").progress(job_id)
  end,
  params = { { name = "job_id", type = "int" } },
  meta = {},
  source = "",
  line = 0,
}

function M.symbols()
  return symbols
end

function M.rpc_functions()
  local out = {}
  for fqn, sym in pairs(symbols) do
    if sym.is_rpc or exposed_rpcs[fqn] then
      out[fqn] = sym
    end
  end
  return out
end

-- H-24: RPC arguments are coerced to their declared @param types (a value that doesn't fit is a 422), and arguments
-- the function doesn't declare are refused (400) instead of being dropped or forwarded silently.
local function coerce_rpc(v, p)
  local t = tostring(p.type or "mixed"):lower()
  if t == "int" or t == "integer" then
    local n = str.decimal(v)
    if not n or n ~= math.floor(n) then
      RpcError.raise("Argument '" .. p.name .. "' must be an integer", 422)
    end
    return n
  elseif t == "float" or t == "number" then
    local n = str.decimal(v)
    if not n then
      RpcError.raise("Argument '" .. p.name .. "' must be a number", 422)
    end
    return n
  elseif t == "bool" or t == "boolean" then
    if type(v) == "boolean" then return v end
    if v == 1 or v == "1" or v == "true" then return true end
    if v == 0 or v == "0" or v == "false" then return false end
    RpcError.raise("Argument '" .. p.name .. "' must be a boolean", 422)
  elseif t == "string" then
    if type(v) == "string" then return v end
    if type(v) == "number" then return tostring(v) end
    RpcError.raise("Argument '" .. p.name .. "' must be a string", 422)
  elseif t == "table" or t == "array" then
    if type(v) == "table" then return v end
    RpcError.raise("Argument '" .. p.name .. "' must be an array or object", 422)
  end
  return v
end

-- Bind positional array OR named object args against symbol params
function M.bind_args(sym, raw_args, req)
  local params = sym.params or {}
  if type(raw_args) ~= "table" then raw_args = {} end

  -- Check if positional list
  local is_list = str.is_list(raw_args) and (#raw_args > 0 or next(raw_args) == nil)
  local variadic = sym.meta and sym.meta.variadic == true
  if #params > 0 and not variadic then
    if is_list then
      local takes = 0
      for _, p in ipairs(params) do if not p.is_request then takes = takes + 1 end end
      if #raw_args > takes then
        RpcError.raise("Too many arguments: '" .. tostring(sym.fqn) .. "' takes " .. takes, 400)
      end
    else
      local known = {}
      for _, p in ipairs(params) do known[p.name] = true end
      for k in pairs(raw_args) do
        if not known[k] then
          RpcError.raise("Unknown argument '" .. tostring(k) .. "' for '" .. tostring(sym.fqn) .. "'", 400)
        end
      end
    end
  end
  local out = {}
  local pos_idx = 1
  for i, p in ipairs(params) do
    if p.is_request then
      out[i] = req
    else
      local v
      if is_list then
        v = raw_args[pos_idx]
        pos_idx = pos_idx + 1
      else
        v = raw_args[p.name]
      end
      if v == nil or json.is_null(v) then
        if p.has_default then v = p.default else v = nil end
      else
        v = coerce_rpc(v, p)
      end
      out[i] = v
    end
  end
  -- If symbol had no declared params metadata, forward positional args as-is
  if #params == 0 and is_list then
    return raw_args, #raw_args
  end
  return out, #params
end

local function host_of_origin(origin)
  local scheme, host, port = origin:match("^([A-Za-z][A-Za-z0-9+%.%-]*)://([^/:]+):?(%d*)")
  if not host then return nil end
  scheme = scheme:lower()
  port = (port ~= "" and port) or (scheme == "https" and "443" or "80")
  return host:lower() .. ":" .. port
end

local function normalize_host(host, origin)
  host = str.trim(host or ""):lower()
  if host:match(":%d+$") then return host end
  local scheme = (origin or ""):match("^([A-Za-z]+)://")
  return host .. ":" .. ((scheme and scheme:lower() == "https") and "443" or "80")
end

-- The app-wide guard for server functions: anything but true refuses.
function M.check_guard(fqn, raw_args, req)
  if type(config.guard) == "function" and config.guard(fqn, raw_args, req) ~= true then
    RpcError.raise("Forbidden", 403)
  end
end

-- Invoke a single registered RPC function with full security, attributes, and Mesh checks.
function M.invoke(fqn, raw_args, req)
  local Mesh = require("lyn.service.mesh")
  local Attributes = require("lyn.http.attributes")
  local sym = M.get_symbol(fqn)

  -- Check remote microservice mesh routing first
  local target_svc = Mesh.resolve_service_for(fqn, sym)
  local is_remote = target_svc ~= nil and target_svc ~= Mesh.self_name()

  -- A function this node knows must be an RPC also when another service runs it.
  if (sym and not (sym.is_rpc or exposed_rpcs[sym.fqn])) or (not sym and not is_remote) then
    RpcError.raise("Unknown server function '" .. tostring(fqn):sub(1, 200) .. "'", 404)
  end

  if is_remote then
    -- The guard decides here too: the call leaves with this node's service token.
    M.check_guard(sym and sym.fqn or fqn, raw_args, req)
    -- So do the function's own annotations, when this node knows it: nothing is signed for a visitor they refuse, and
    -- only here is the visitor's address known.
    return Attributes.call_for_rpc(sym and sym.meta, req, function()
      return Mesh.call(target_svc, fqn, raw_args)
    end, sym and sym.fqn or fqn)
  end

  -- Isolated split node refuses functions belonging to other services
  if Mesh.is_isolated_service() then
    local fn_svc = sym.meta and sym.meta.service
    if fn_svc ~= Mesh.self_name() then
      RpcError.raise("Function '" .. sym.fqn .. "' is not hosted by service '" .. Mesh.self_name() .. "'", 403)
    end
  end

  M.check_guard(sym.fqn, raw_args, req)

  local bound, n_args = M.bind_args(sym, raw_args, req)
  return Attributes.call_for_rpc(sym.meta, req, function()
    return sym.fn(unpack(bound, 1, n_args))
  end, sym.fqn)
end

-- Handle POST /_lyn/rpc HTTP request
function M.handle(req)
  if req.method ~= "POST" then
    return Response.json({ ok = false, error = "Method Not Allowed" }, 405, { Allow = "POST" })
  end
  local ct = (req:header("content-type") or ""):lower()
  if not ct:find("application/json", 1, true) then
    return Response.json({ ok = false, error = "Unsupported Media Type: expected application/json" }, 415)
  end
  if #req.body > config.max_body_bytes then
    return Response.json({ ok = false, error = "Payload Too Large" }, 413)
  end

  -- Check isolated microservice bearer token or browser CSRF/same-origin headers
  local Mesh = require("lyn.service.mesh")
  local ServiceAuth = require("lyn.service.service_auth")
  local Auth = require("lyn.auth.auth")
  local auth_hdr = req:header("authorization") or ""
  local is_service_call = false

  if Mesh.is_isolated_service() then
    local ok, claims_or_err = ServiceAuth.verify_request(req)
    if not ok then
      return Response.json({ ok = false, error = tostring(claims_or_err or "Unauthorized service call") }, 401)
    end
    is_service_call = true
    if claims_or_err.user then Auth.set_propagated_user(claims_or_err.user) end
  else
    if req:header("x-lyn-rpc") ~= "1" then
      return Response.json({ ok = false, error = "Missing X-Lyn-Rpc header" }, 403)
    end
    local site = req:header("sec-fetch-site")
    if site and site ~= "" then
      local low = site:lower()
      if low ~= "same-origin" and low ~= "none" then
        return Response.json({ ok = false, error = "Cross-site RPC requests are not allowed" }, 403)
      end
    end
    local origin = req:header("origin")
    if origin then
      if origin == "null" then
        return Response.json({ ok = false, error = "Null Origin is not allowed" }, 403)
      end
      local ohost = host_of_origin(origin)
      local hhost = req:header("host")
      if not ohost or not hhost or hhost == "" or ohost ~= normalize_host(hhost, origin) then
        return Response.json({ ok = false, error = "Cross-origin RPC requests are not allowed" }, 403)
      end
    end
    -- Optional mesh hop header from another internal service
    if auth_hdr:sub(1, 7):lower() == "bearer " and req:header("x-lyn-service-token") == "1" then
      local ok, claims = ServiceAuth.verify_request(req)
      if ok and claims and claims.user then
        Auth.set_propagated_user(claims.user)
        is_service_call = true
      end
    end
  end

  -- A whole number, or the request is refused: "nan" and "-1e9" would get past the limit and keep it off for good.
  local hop_raw = str.trim(req:header("x-lyn-hop") or "0")
  local hop = #hop_raw <= 4 and hop_raw:match("^%d+$") and tonumber(hop_raw) or nil
  if not hop then
    return Response.json({ ok = false, error = "Invalid X-Lyn-Hop header" }, 400)
  end
  if hop > Mesh.MAX_HOPS then
    return Response.json({ ok = false, error = "Max microservice hop depth exceeded" }, 508)
  end
  Mesh.set_current_hop(hop)

  local payload, decode_err = json.decode(req.body)
  if decode_err or type(payload) ~= "table" then
    if is_service_call then Auth.clear_propagated_user() end
    local why = decode_err and tostring(decode_err):gsub("^.-:%d+: ", "") or "expected a JSON object"
    return Response.json({ ok = false, error = "Invalid JSON payload: " .. why }, 400)
  end

  -- An RpcError's body: { ok = false, error, data } and, for a failed validate(), its fields' messages as a
  -- top-level `errors` too (the shape endpoints answer with); a 429 sends Retry-After like pages and endpoints do
  local function error_body(err)
    local body = { ok = false, error = err.message }
    local headers
    if err.data ~= nil then
      body.data = err.data
      if type(err.data) == "table" and not json.is_null(err.data) then
        if err.data.errors ~= nil then body.errors = err.data.errors end
        local retry = tonumber(err.data.retryAfter)
        if err.status == 429 and retry then
          headers = { ["Retry-After"] = tostring(math.max(1, math.ceil(retry))) }
        end
      end
    end
    return err.status, body, headers
  end

  -- (what an unexpected error says is for the developer at this computer)
  local shows_errors = require("lyn.dev.error_page").is_allowed(req, req.dev_server)
  local Mask = require("lyn.dev.mask")

  local function run_one(fn_name, fn_args)
    local ok, res = pcall(M.invoke, fn_name, fn_args, req)
    if ok then
      return 200, { ok = true, result = res }
    end
    if RpcError.is_error(res) then
      return error_body(res)
    end
    local mapped = M.map_exception(res)
    if mapped and RpcError.is_error(mapped) then
      return error_body(mapped)
    end
    M.report(res, fn_name)
    local msg = shows_errors and Mask.secrets(res) or "Internal Server Error"
    return 500, { ok = false, error = msg }
  end

  -- A result JSON can't hold (nested deeper than json.MAX_ENCODE_DEPTH, a cycle, a function) is a JSON 500,
  -- reported like any other failure
  local function respond(body, status, headers, fn_name)
    local ok, encoded = pcall(json.encode, body)
    if not ok then
      M.report(encoded, fn_name)
      local msg = shows_errors and Mask.secrets("Could not encode the result as JSON: " .. tostring(encoded)) or "Internal Server Error"
      return Response.json({ ok = false, error = msg }, 500)
    end
    local h = { ["Content-Type"] = "application/json; charset=utf-8" }
    for k, v in pairs(headers or {}) do h[k] = v end
    return Response.new(status, h, encoded)
  end

  -- Batched RPC calls: { "batch": [ { "fn": "...", "args": [...] }, ... ] } answers
  -- { "ok": true, "results": [ { "ok": true, "result": ... } | { "ok": false, "error": "...", "status": 422, ... } ] }
  if type(payload.batch) == "table" then
    if #payload.batch > M.MAX_BATCH then
      if is_service_call then Auth.clear_propagated_user() end
      return Response.json({ ok = false, error = "Batch size exceeds maximum of " .. M.MAX_BATCH }, 400)
    end
    local results = json.array({})
    for i, item in ipairs(payload.batch) do
      if type(item) ~= "table" or type(item.fn) ~= "string" then
        results[i] = { ok = false, error = "Invalid batch entry", status = 400 }
      else
        local status, body = run_one(item.fn, item.args)
        if not body.ok then body.status = status end
        -- one result JSON can't hold fails that call only
        if body.ok and not pcall(json.encode, body) then
          M.report("Could not encode the result of " .. item.fn .. " as JSON", item.fn)
          body = { ok = false, error = "Internal Server Error", status = 500 }
        end
        results[i] = body
      end
    end
    if is_service_call then Auth.clear_propagated_user() end
    Mesh.set_current_hop(0)
    return respond({ ok = true, results = results }, 200, nil, "batch")
  end

  if type(payload.fn) ~= "string" or str.trim(payload.fn) == "" then
    if is_service_call then Auth.clear_propagated_user() end
    return Response.json({ ok = false, error = "Missing 'fn' field" }, 400)
  end

  local status, body, headers = run_one(payload.fn, payload.args)
  if is_service_call then Auth.clear_propagated_user() end
  Mesh.set_current_hop(0)
  return respond(body, status, headers, payload.fn)
end

function M.reset()
  symbols = {}
  exposed_rpcs = {}
  config = {
    max_body_bytes = M.DEFAULT_MAX_BODY,
    guard = nil,
    debug = false,
    error_reporter = nil,
    exception_mapper = nil,
  }
end

return M
