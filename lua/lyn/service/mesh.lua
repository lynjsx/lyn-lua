-- Microservice Mesh for --split deployments: service discovery, round-robin replica routing,
-- retries/failover, ServiceAuth JWT propagation, and X-Lyn-Hop loop protection (MAX_HOPS=4).
local ServiceAuth = require("lyn.service.service_auth")
local Outbound = require("lyn.http.outbound")
local RpcError = require("lyn.runtime.rpc_error")
local Env = require("lyn.config.env")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}

M.MAX_HOPS = 4
M.TIMEOUT_SECONDS = 10 -- for one replica's answer; then the next one is asked

local self_service = nil      -- nil = monolith/gateway, string = isolated service node
local registry = {}           -- service_name -> { urls = { ... }, rr = 0 }
local fn_service_map = {}     -- fqn -> service_name
local current_hop = 0
local transport_fn = nil

function M.identify(name)
  self_service = name
end

function M.self_name()
  return self_service
end

function M.is_isolated_service()
  return self_service ~= nil and self_service ~= "" and self_service ~= "gateway"
end

function M.set_current_hop(h)
  current_hop = tonumber(h) or 0
end

function M.current_hop()
  return current_hop
end

function M.use_transport(fn)
  transport_fn = fn
end

function M.register(service_name, urls)
  if type(urls) == "string" then urls = { urls } end
  local clean = {}
  for _, u in ipairs(urls or {}) do
    local t = str.trim(u):gsub("/+$", "")
    if t ~= "" then clean[#clean + 1] = t end
  end
  registry[service_name] = { urls = clean, rr = 0 }
end

function M.services()
  return registry
end

function M.bind_function(fqn, service_name)
  fn_service_map[fqn] = service_name
end

-- Parse "billing=http://127.0.0.1:8081,http://127.0.0.1:8082;users=http://127.0.0.1:8083"
function M.parse_split_map(spec)
  local map = {}
  for entry in tostring(spec or ""):gmatch("[^;]+") do
    local name, rhs = entry:match("^%s*([A-Za-z0-9_%-]+)%s*=%s*(.+)%s*$")
    if name and rhs then
      local urls = {}
      for u in rhs:gmatch("[^,]+") do
        local t = str.trim(u):gsub("/+$", "")
        if t ~= "" then urls[#urls + 1] = t end
      end
      if #urls > 0 then map[name] = urls end
    end
  end
  return map
end

function M.boot_from_env()
  local self_env = Env.get("LYN_SERVICE_NAME")
  if self_env and self_env ~= "" then self_service = self_env end
  local map_str = Env.get("LYN_SERVICE_MAP")
  if map_str and map_str ~= "" then
    local parsed = M.parse_split_map(map_str)
    for name, urls in pairs(parsed) do
      M.register(name, urls)
    end
  end
end

function M.discover_services(symbols)
  local groups = {}
  for fqn, sym in pairs(symbols or {}) do
    local svc = (sym.meta and sym.meta.service) or fn_service_map[fqn]
    if svc and svc ~= "" then
      groups[svc] = groups[svc] or {}
      groups[svc][#groups[svc] + 1] = fqn
    end
  end
  for _, list in pairs(groups) do table.sort(list) end
  return groups
end

function M.resolve_service_for(fqn, sym)
  local svc = (sym and sym.meta and sym.meta.service) or fn_service_map[fqn]
  if not svc then return nil end
  if registry[svc] and #registry[svc].urls > 0 then
    return svc
  end
  return nil
end

function M.call(service_name, fqn, args)
  if current_hop >= M.MAX_HOPS then
    RpcError.raise("Max microservice hop depth (" .. M.MAX_HOPS .. ") exceeded", 508)
  end
  local entry = registry[service_name]
  if not entry or #entry.urls == 0 then
    RpcError.raise("Microservice '" .. tostring(service_name) .. "' has no registered endpoints", 503)
  end

  local Auth = require("lyn.auth.auth")
  -- The other service gets who the user is, not the row's secrets: the token is signed, not encrypted.
  local user = Auth.public_row(Auth.user())
  local body = json.encode({ fn = fqn, args = args or {} })
  local headers = {
    ["Content-Type"] = "application/json",
    ["X-Lyn-Service-Token"] = "1",
    ["X-Lyn-Rpc"] = "1",
    ["X-Lyn-Hop"] = tostring(current_hop + 1),
  }

  local n = #entry.urls
  local last_err = "Service unavailable"
  for attempt = 1, n do
    entry.rr = (entry.rr % n) + 1
    local base_url = entry.urls[entry.rr]
    local target = base_url .. "/_lyn/rpc"
    -- H-18: a fresh token per attempt, bound to this method, path and body
    headers["Authorization"] = "Bearer " .. ServiceAuth.issue({
      issuer = self_service or "gateway",
      audience = service_name,
      user = user,
      method = "POST",
      path = target:match("^%a+://[^/]+(/[^?#]*)") or "/_lyn/rpc",
      body = body,
    })
    local ok, res
    if transport_fn then
      ok, res = pcall(transport_fn, "POST", target, headers, body)
    else
      ok, res = pcall(Outbound.request, "POST", target,
        { headers = headers, body = body, allow_private = true, timeout = M.TIMEOUT_SECONDS })
    end
    if ok and res and res.status and res.status < 500 then
      local dec, derr = json.decode(res.body or "{}")
      if not derr and type(dec) == "table" then
        if dec.ok then return dec.result end
        RpcError.raise(dec.error or "Remote service error", res.status, dec.data)
      end
    end
    last_err = (not ok and tostring(res)) or ("HTTP " .. tostring(res and res.status))
  end

  -- The reason can name internal hosts: it goes to the log, not to the browser.
  require("lyn.runtime.server_registry").report(last_err, "service '" .. tostring(service_name) .. "' (" .. n .. " attempts)")
  RpcError.raise("Microservice '" .. service_name .. "' failed after " .. n .. " attempt(s)", 502)
end

function M.reset()
  self_service = nil
  registry = {}
  fn_service_map = {}
  current_hop = 0
  transport_fn = nil
end

return M
