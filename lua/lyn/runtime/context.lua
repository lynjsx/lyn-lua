-- Request-wide shared context store with access policies (guard, allow, readonly, server_only, strict).
local RpcError = require("lyn.runtime.rpc_error")
local str = require("lyn.util.str")

local M = {}

local defs = {}     -- persistent across requests: key -> { resolver, guard, allow, readonly, server_only }
local values = {}   -- per-request values: key -> { val = any, set = true }
local strict_mode = false

local function wildcard_match(pattern, value)
  local pat = "^" .. pattern:lower():gsub("([%^%$%(%)%%%.%[%]%+%-%?])", "%%%1"):gsub("%*", ".*") .. "$"
  return value:lower():match(pat) ~= nil
end

function M.strict(enabled)
  strict_mode = enabled ~= false
end

function M.is_strict()
  return strict_mode
end

function M.define(key, resolver, opts)
  opts = opts or {}
  defs[key] = {
    resolver = resolver,
    guard = opts.guard,
    allow = opts.allow,
    readonly = opts.readonly == true,
    server_only = opts.server_only == true,
  }
end

function M.set(key, value, opts)
  values[key] = { val = value, set = true }
  if opts then
    defs[key] = {
      resolver = defs[key] and defs[key].resolver or nil,
      guard = opts.guard,
      allow = opts.allow,
      readonly = opts.readonly == true,
      server_only = opts.server_only == true,
    }
  end
end

function M.has(key)
  return values[key] ~= nil or defs[key] ~= nil
end

function M.policy(key)
  return defs[key]
end

function M.check_access(key, component_fqn, for_browser)
  local pol = defs[key]
  if not pol then
    if strict_mode and values[key] == nil then
      local suggestion = ""
      local best, best_d = nil, 3
      for k in pairs(defs) do
        local d = str.levenshtein(key, k)
        if d < best_d then best_d = d; best = k end
      end
      if best then suggestion = " Did you mean '" .. best .. "'?" end
      RpcError.raise("Undeclared context key '" .. tostring(key) .. "'." .. suggestion, 400)
    end
    return true
  end
  if for_browser and pol.server_only then
    RpcError.raise("Context key '" .. key .. "' is server-only and cannot be bound to browser components", 403)
  end
  if pol.allow and #pol.allow > 0 and component_fqn then
    local ok = false
    for _, pat in ipairs(pol.allow) do
      if wildcard_match(pat, component_fqn) then ok = true; break end
    end
    if not ok then
      RpcError.raise("Component '" .. component_fqn .. "' is not allowed to read context '" .. key .. "'", 403)
    end
  end
  if pol.guard then
    local allowed = pol.guard(component_fqn)
    if allowed ~= true then
      RpcError.raise("Access denied to context '" .. key .. "'", 403)
    end
  end
  return true
end

function M.get(key, default, component_fqn, for_browser)
  M.check_access(key, component_fqn, for_browser)
  if values[key] ~= nil then
    return values[key].val
  end
  local pol = defs[key]
  if pol and type(pol.resolver) == "function" then
    local v = pol.resolver()
    values[key] = { val = v, set = true }
    return v
  end
  return default
end

function M.all_values()
  local out = {}
  for k, entry in pairs(values) do
    local pol = defs[k]
    if not (pol and pol.server_only) then
      out[k] = entry.val
    end
  end
  return out
end

function M.reset()
  values = {}
end

function M.reset_all()
  values = {}
  defs = {}
  strict_mode = false
end

return M
