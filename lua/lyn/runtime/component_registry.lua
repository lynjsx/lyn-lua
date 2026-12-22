-- Component registry: registers compiled .lynl components, renders them, tracks page JS, enforces @permission.
local RawHtml = require("lyn.runtime.raw_html")
local Env = require("lyn.config.env")

local M = {}

local components = {}   -- fqn -> { fn, params, interactive, js, debug_js, meta, source, line }
local used_js = {}      -- ordered unique FQNs used during current page render
local used_set = {}
local debug_mode = false

-- With debug(true), the browser code of a page the developer opens on this computer comes with source maps. They hold
-- the whole .lynl files, server functions included, so nobody else gets them (see may_have_maps).
function M.debug(enabled)
  if enabled and Env.is_production() then
    error("ComponentRegistry.debug(true) cannot be enabled in production")
  end
  debug_mode = enabled == true
end

function M.is_debug()
  return debug_mode and not Env.is_production()
end

function M.register(fqn, fn, info)
  info = info or {}
  components[fqn] = {
    fqn = fqn,
    fn = fn,
    params = info.params or {},
    interactive = info.interactive == true,
    js = info.js or "",
    debug_js = info.debug_js or info.js or "",
    meta = info.meta or {},
    source = info.source or "",
    line = info.line or 0,
  }
end

function M.get(fqn)
  if components[fqn] then return components[fqn] end
  -- Fallback short-name match
  local suffix = "." .. fqn
  for k, v in pairs(components) do
    if k == fqn or k:sub(-#suffix) == suffix then
      return v
    end
  end
  return nil
end

function M.all()
  return components
end

function M.reset_used()
  used_js = {}
  used_set = {}
end

-- Whether this request is the developer's: from this computer, at one of its own names
function M.may_have_maps(req)
  local LocalVisitor = require("lyn.http.local_visitor")
  return M.is_debug() and LocalVisitor.is_local_request(req) and LocalVisitor.asks_for_this_computer(req)
end

-- The browser code of the components on the page, with their source maps or without
function M.used_js(with_maps)
  local chunks = {}
  for _, fqn in ipairs(used_js) do
    local c = components[fqn]
    if c and c.interactive then
      local code = with_maps and c.debug_js or c.js
      if code ~= "" then chunks[#chunks + 1] = code end
    end
  end
  return table.concat(chunks, "\n")
end

-- What a visitor who may not see the component gets instead (@auth, @permission), or nil when they may see it.
function M.refusal(fqn)
  local entry = M.get(fqn)
  -- @auth on a component that isn't a page: guests, and users without the ability, get nothing. (A page's own @auth
  -- has answered with a redirect or 403 before this.)
  local auth = entry and entry.meta and entry.meta.auth
  if auth then
    local Auth = require("lyn.auth.auth")
    if Auth.guest() or (auth.ability and not Auth.can(auth.ability)) then return RawHtml.new("") end
  end
  local perms = entry and entry.meta and entry.meta.permissions
  if perms and #perms > 0 then
    local Permissions = require("lyn.permissions")
    for _, perm in ipairs(perms) do
      if perm.enforce ~= false and not Permissions.allowed(perm.key) then
        return RawHtml.new(perm.fallback or "")
      end
    end
  end
  return nil
end

function M.render(fqn, props)
  local entry = M.get(fqn)
  if not entry then
    error("Unknown Lyn component: '" .. tostring(fqn) .. "'")
  end

  local refused = M.refusal(fqn)
  if refused then return refused end

  if entry.interactive and not used_set[entry.fqn] then
    used_set[entry.fqn] = true
    used_js[#used_js + 1] = entry.fqn
  end

  props = props or {}
  local args = {}
  if #entry.params == 1 and entry.params[1] == "props" then
    args[1] = props
  else
    for i, pname in ipairs(entry.params) do
      args[i] = props[pname]
    end
  end

  local res = entry.fn(unpack(args, 1, #entry.params))
  if RawHtml.is_raw(res) then return res end
  return RawHtml.new(res == nil and "" or tostring(res))
end

function M.reset()
  components = {}
  used_js = {}
  used_set = {}
  debug_mode = false
end

return M
