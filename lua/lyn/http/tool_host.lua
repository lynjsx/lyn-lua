-- Which host names the developer tools (Studio, the Admin Console) answer to, and whether a call comes from their own
-- page: what stops another website's page from reaching a server on this computer (DNS rebinding, cross-site calls).
local Env = require("lyn.config.env")
local LocalVisitor = require("lyn.http.local_visitor")
local Security = require("lyn.http.security")
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}

-- The names an app allows, in its options and in an environment variable ("a.example, b.example"), as a set
function M.allowed(list, env_name)
  local names = {}
  local function add(host)
    local name = LocalVisitor.host_name(host)
    if name then names[name] = true end
  end
  for _, h in ipairs(list or {}) do add(h) end
  for h in tostring(Env.get(env_name) or fs.getenv(env_name) or ""):gmatch("[^,]+") do add(h) end
  return names
end

-- The names no other website can have: localhost, *.localhost and IP addresses
function M.is_own_name(name)
  return name == "localhost" or str.ends_with(name, ".localhost") or Security.parse_ip(name) ~= nil
end

-- The host a request asks for when it isn't one of `allowed` (nor, with own_names, one no other website can have), to
-- say in the refusal; nil when it is. A request without a Host is no browser's.
function M.unknown(req, allowed, own_names)
  local raw = str.trim(req:header("host"))
  if raw == "" then return nil end
  local name = LocalVisitor.host_name(raw)
  if name and (allowed[name] or (own_names and M.is_own_name(name))) then return nil end
  return str.log_safe(name or raw, 200)
end

local DEFAULT_PORT = { http = "80", https = "443" }

-- "example.com:443" of an Origin, or nil when it isn't one
local function origin_host(origin)
  local scheme, authority = origin:match("^(%a[%w+.-]*)://([^/?#@]+)$")
  if not scheme then return nil end
  authority, scheme = authority:lower(), scheme:lower()
  if authority:find(":%d+$") and (authority:find("^%[") or not authority:find(":.*:")) then return authority, scheme end
  return authority .. ":" .. (DEFAULT_PORT[scheme] or ""), scheme
end

-- Whether the Origin a request names is the server it was sent to; true without one
function M.same_origin(req)
  local origin = req:header("origin")
  if not origin then return true end
  local from, scheme = origin_host(origin)
  local host = str.trim(req:header("host")):lower()
  if from and not host:find(":%d+$") then host = host .. ":" .. (DEFAULT_PORT[scheme] or "") end
  return from ~= nil and from == host
end

-- Whether a call was made by a page of this server, or by no page at all. (Browsers that don't send Sec-Fetch-Site
-- send Origin.)
function M.same_site(req)
  local site = str.trim(req:header("sec-fetch-site")):lower()
  return site == "" or site == "same-origin" or site == "none"
end

return M
