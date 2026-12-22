-- Attribute enforcement (@auth, @rate_limit, @middleware, @permission) and Studio/Admin introspection.
local RpcError = require("lyn.runtime.rpc_error")
local Response = require("lyn.http.response")
local Pipeline = require("lyn.http.pipeline")
local Security = require("lyn.http.security")
local str = require("lyn.util.str")

local M = {}

local named_middlewares = {}

function M.register_middleware(name, mw)
  named_middlewares[name] = mw
end

function M.reset()
  named_middlewares = {}
end

function M.describe(meta)
  local out = {}
  if not meta then return out end
  if meta.auth then
    out[#out + 1] = meta.auth.ability and ("@auth('" .. meta.auth.ability .. "')") or "@auth"
  end
  if meta.rate_limit then
    out[#out + 1] = string.format("@rate_limit(%d, %d)", meta.rate_limit.max or 60, meta.rate_limit.decay or 60)
  end
  for _, perm in ipairs(meta.permissions or {}) do
    out[#out + 1] = "@permission('" .. perm.key .. "')"
  end
  for _, mw in ipairs(meta.middlewares or {}) do
    out[#out + 1] = "@middleware('" .. tostring(mw) .. "')"
  end
  if meta.service then
    out[#out + 1] = "@service('" .. meta.service .. "')"
  end
  return out
end

-- A page's guards, with the middlewares its layouts bring
function M.describe_page(route)
  local out = {}
  for _, name in ipairs(route.layout_middlewares or {}) do out[#out + 1] = "@middleware('" .. name .. "') on the layout" end
  for _, text in ipairs(M.describe(route.meta)) do out[#out + 1] = text end
  return out
end

function M.has_middleware(name)
  return named_middlewares[name] ~= nil
end

local function refusal_message(res)
  local default = res.status == 401 and "Unauthenticated" or (res.status == 403 and "Forbidden")
    or Response.STATUS_TEXT[res.status] or "Forbidden"
  local body = type(res.body) == "string" and res.body or ""
  local ctype = ""
  for k, v in pairs(res.headers or {}) do
    if tostring(k):lower() == "content-type" then ctype = tostring(v):lower() end
  end
  if body == "" or #body > 2000 then return default end
  if ctype:find("json", 1, true) then
    local decoded = require("lyn.util.json").decode(body)
    if type(decoded) == "table" and type(decoded.error) == "string" and decoded.error ~= "" then return decoded.error end
    return default
  end
  if ctype == "" or ctype:find("^text/plain") then return str.trim(body) ~= "" and str.trim(body) or default end
  return default
end

-- Unknown @middleware names fail closed (H-13): the request is refused with an error naming the middleware,
-- rather than running the handler without it.
local function resolve_middlewares(meta)
  local list = {}
  for _, name in ipairs((meta and meta.middlewares) or {}) do
    local mw = named_middlewares[name]
    if not mw then
      error("Unknown middleware '" .. tostring(name) .. "': register it with Attributes.register_middleware() "
        .. "before serving requests", 0)
    end
    list[#list + 1] = mw
  end
  return list
end

-- Runs the named middlewares around fn (those of a page's layouts).
function M.run_named(names, req, fn)
  return Pipeline.run(req, resolve_middlewares({ middlewares = names }), fn)
end

-- Enforce attributes for an RPC / Admin invoke call (raises RpcError on 401/403/429).
-- `fqn` names the function: each rate-limited function gets its own bucket per client (H-13/H-14).
function M.call_for_rpc(meta, req, fn, fqn)
  meta = meta or {}
  local RateLimiter = require("lyn.auth.rate_limiter")
  local Auth = require("lyn.auth.auth")
  local Permissions = require("lyn.permissions")

  if meta.rate_limit then
    local bucket = "rpc:" .. Security.limit_key(req and req.ip or "127.0.0.1") .. ":" .. tostring(meta.rate_limit.bucket or fqn or "fn")
    local ok = RateLimiter.attempt(bucket, meta.rate_limit.max or 60, meta.rate_limit.decay or 60)
    if not ok then
      local retry = RateLimiter.available_in(bucket)
      RpcError.raise("Too many requests. Try again in " .. tostring(retry) .. "s.", 429, { retryAfter = retry })
    end
  end

  if meta.auth then
    Auth.authorize(meta.auth.ability)
  end

  for _, perm in ipairs(meta.permissions or {}) do
    if perm.enforce ~= false then
      if Auth.guest() then
        RpcError.raise("Unauthenticated", 401)
      end
      if not Permissions.allowed(perm.key) then
        RpcError.raise("Forbidden: missing permission '" .. perm.key .. "'", 403)
      end
    end
  end

  local mws = resolve_middlewares(meta)
  if #mws == 0 then
    return fn()
  end
  local result, reached = nil, false
  local res = Pipeline.run(req, mws, function()
    reached = true
    result = fn()
    return Response.new(200, {}, "")
  end)
  -- A middleware that answered with a refusal: the caller gets an error, not an empty success, with the
  -- middleware's own message (its JSON "error", or a plain-text body), as in the other Lyn ports.
  if not reached and Response.is_response(res) and res.status >= 400 then
    RpcError.raise(refusal_message(res), res.status <= 599 and res.status or 403)
  end
  return result
end

-- Enforce attributes for HTTP Page or JSON Endpoint. `route` is the matched route's pattern: the rate limit counts
-- per client and route, so "/login", "/login/" and "/login//" (all the same route) share one budget, as do the
-- values of a {param}. `already_run`: middleware names that run around this one (a layout's), not run again.
function M.wrap_http(meta, is_page, req, fn, route, already_run)
  meta = meta or {}
  local RateLimiter = require("lyn.auth.rate_limiter")
  local Auth = require("lyn.auth.auth")
  local Permissions = require("lyn.permissions")

  if meta.rate_limit then
    local bucket = "http:" .. Security.limit_key(req and req.ip or "127.0.0.1") .. ":" .. tostring(route or (req and req.path) or "/")
    local ok = RateLimiter.attempt(bucket, meta.rate_limit.max or 60, meta.rate_limit.decay or 60)
    if not ok then
      local retry = RateLimiter.available_in(bucket)
      return Response.json({ ok = false, error = "Too Many Requests" }, 429, { ["Retry-After"] = tostring(retry) })
    end
  end

  if meta.auth then
    if Auth.guest() then
      if is_page and not req:expects_json() then
        return Response.redirect(meta.auth.redirect or Auth.login_redirect(), 302)
      end
      return Response.json({ ok = false, error = "Unauthenticated" }, 401)
    end
    if meta.auth.ability and not Auth.can(meta.auth.ability) then
      if is_page and not req:expects_json() then
        return Response.text("Forbidden", 403)
      end
      return Response.json({ ok = false, error = "Forbidden" }, 403)
    end
  end

  for _, perm in ipairs(meta.permissions or {}) do
    if perm.enforce ~= false then
      if Auth.guest() then
        if is_page and not req:expects_json() then
          return Response.redirect(Auth.login_redirect(), 302)
        end
        return Response.json({ ok = false, error = "Unauthenticated" }, 401)
      end
      if not Permissions.allowed(perm.key) then
        if is_page and not req:expects_json() then
          return Response.html(perm.fallback ~= "" and perm.fallback or "<h1>403 Forbidden</h1>", 403)
        end
        return Response.json({ ok = false, error = "Forbidden: missing permission '" .. perm.key .. "'" }, 403)
      end
    end
  end

  local names = {}
  for _, name in ipairs(meta.middlewares or {}) do
    if not str.contains_value(already_run, name) then names[#names + 1] = name end
  end
  return Pipeline.run(req, resolve_middlewares({ middlewares = names }), fn)
end

return M
