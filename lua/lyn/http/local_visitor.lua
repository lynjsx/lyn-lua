-- Whether a request comes from this computer, for what only the developer may use: Lyn Studio, the hot reloader,
-- the Admin Console without a password and its quick sign-in, error pages with source code.
--
-- A connection from 127.0.0.1 isn't enough: a tunnel (ngrok, cloudflared) or a reverse proxy runs on this computer
-- too, and connects from 127.0.0.1 for a visitor anywhere. Most say who they connect for in a header, so every
-- address in such a header has to be this computer's as well. The headers can only make a visitor less local: one who
-- connects from elsewhere and sends `X-Forwarded-For: 127.0.0.1` stays remote.
--
-- What passes on no address can't be told from a local browser: raw TCP (`ssh -R`, `ngrok tcp`), and a proxy that
-- isn't set to send X-Forwarded-For, such as nginx with only `proxy_pass`.
local Security = require("lyn.http.security")
local str = require("lyn.util.str")

local M = {}

-- Without the spaces and tabs around it. Nothing else is left out of an address: a line break or a NUL isn't part of one
local function bare(s)
  s = tostring(s or "")
  local from, to = s:find("[^ \t]"), #s
  while from and s:find("^[ \t]", to) do to = to - 1 end
  return from and s:sub(from, to) or ""
end

-- Headers in which proxies name the visitor's address, in the order they are read
local ADDRESS_HEADERS = {
  "x-forwarded-for", "x-real-ip", "cf-connecting-ip", "true-client-ip", "x-client-ip", "x-cluster-client-ip", "fly-client-ip",
}
M.ADDRESS_HEADERS = ADDRESS_HEADERS
-- What they end in, as do others that say the same: X-Original-Forwarded-For, Fastly-Client-IP
local ADDRESS_ENDINGS = { "forwarded-for", "real-ip", "connecting-ip", "client-ip" }

-- 127.0.0.0/8 or ::1, also written ::ffff:127.0.0.1; "localhost" too. Nothing around the address: no brackets, no
-- zone, no port.
function M.is_loopback(address)
  address = bare(address):lower()
  if address ~= "localhost" and address:find("[^%x:%.]") then return false end
  return Security.is_loopback(address)
end

-- The name in a Host header, lowercased, without its port or IPv6 brackets. nil when it is no name with maybe a port:
-- what is left of "localhost:80@evil.test" or "[::1].evil.test" names nothing.
function M.host_name(host)
  host = bare(host):lower()
  local address = host:match("^%[([%x:%.]*)%]$") or host:match("^%[([%x:%.]*)%]:%d*$") or host:match("^[%x:%.]*:[%x:%.]*:[%x:%.]*$")
  if address then return Security.parse_ipv6(address) and address or nil end
  local name = host:match("^[^:]*$") or host:match("^([^:]*):%d*$")
  return name and name:find("^[%w_\128-\255-][%w_.\128-\255-]*$") and name or nil
end

-- Whether a request asks for this computer by name. Every browser and tunnel sends Host; a request without one is a
-- local program's.
function M.asks_for_this_computer(req)
  local host = bare(req:header("host"))
  return host == "" or M.is_local_host(host)
end

-- Whether a Host header names this computer: localhost, *.localhost, 127.0.0.1 or [::1], with any port
function M.is_local_host(host)
  local name = M.host_name(host)
  return name ~= nil and (name == "localhost" or str.ends_with(name, ".localhost") or M.is_loopback(name))
end

-- A header's name with every character that isn't a letter or a digit read as "-": servers that hand headers over as
-- variables (CGI) have one name for X-Forwarded-For, X_Forwarded_For and X.Forwarded.For
function M.header_name(name)
  return (tostring(name):lower():gsub("[^a-z0-9]", "-"))
end

-- (one quote alone stays, and makes the value unreadable)
local function unquote(s)
  s = bare(s)
  return bare(s:match('^"(.*)"$') or s)
end

-- hops: addresses, maybe with a port. Anything else ("unknown", "_hidden", more than an address) counts as remote: a
-- quote the visitor left open can swallow what the proxy added after it.
local function has_remote(hops)
  for _, hop in ipairs(hops) do
    hop = unquote(hop)
    if hop ~= "" then
      local name = hop:gsub(":%d+$", "")
      local address = name:match("^%[([^%[%]]+)%]$") or (not name:find("[:%[%]]") and name) or hop
      if not M.is_loopback(address) then return true end
    end
  end
  return false
end

local function has_other_host(names, host)
  for _, name in ipairs(names) do
    name = unquote(name)
    if name ~= "" and not M.is_local_host(name) and (host == nil or M.host_name(name) ~= host) then return true end
  end
  return false
end

-- The for= and host= values of a Forwarded header (RFC 7239), or nil when it doesn't read as name=value pairs from end
-- to end: text after a value, a quote that isn't closed, a value that isn't there or a line break can hide what a proxy
-- added. An address that was left empty counts as one, and names nobody at this computer.
local function forwarded(value)
  local out, i, n = { ["for"] = {}, host = {} }, 1, #value
  while true do
    i = value:match("^[ \t;,]*()", i)
    if i > n then return out end
    local name, at = value:match("^([%w!#$%%&'*+.^`|~_-]+)[ \t]*=[ \t]*()", i)
    if not name then return nil end
    local found = value:match('^"[^"\\]*"', at) or value:match('^[^;,%s"\\]+', at)
    if not found then return nil end
    i = value:match("^[ \t]*()[;,]", at + #found) or value:match("^[ \t]*$", at + #found) and n + 1
    if not i then return nil end
    name = name:lower()
    if name == "for" and not found:find('[^" \t]') then found = "unknown" end
    if out[name] then out[name][#out[name] + 1] = found end
  end
end

-- What a header says about the visitor: true when it names one who isn't at this computer
local function says_remote(name, key, value, host)
  -- No header has such a name: a server made one of a folded line and the header after it
  if name:find("%s") then return true end
  -- (some servers also join a line without a colon to the next header: X-A and X-Forwarded-For)
  for _, ending in ipairs(ADDRESS_ENDINGS) do
    if key:sub(-#ending) == ending then return has_remote(str.split(value, ",")) end
  end
  if key == "forwarded" then
    local told = forwarded(value)
    return told == nil or has_remote(told["for"]) or has_other_host(told.host, host)
  end
  -- A tunnel that asks for localhost here tells the name the visitor used
  if key:sub(-14) == "forwarded-host" then return has_other_host(str.split(value, ","), host) end
  return false
end

local ORDER = { forwarded = #ADDRESS_HEADERS + 1, ["x-forwarded-host"] = #ADDRESS_HEADERS + 2 }
for i, h in ipairs(ADDRESS_HEADERS) do ORDER[h] = i end

-- The first header that says the request was made for someone elsewhere, as "Name: value", or nil. The headers are
-- read in a fixed order, X-Forwarded-For first.
function M.remote_header(headers)
  local list, host = {}, nil
  for name, value in pairs(headers or {}) do
    name = tostring(name)
    local kind = type(value)
    value = (kind == "string" or kind == "number") and bare(value) or "unreadable"
    if name:lower() == "host" then host = M.host_name(value) end
    if value ~= "" then
      local key = M.header_name(name)
      list[#list + 1] = { name = name, key = key, value = value, order = ORDER[key] or 100 }
    end
  end
  table.sort(list, function(a, b)
    if a.order ~= b.order then return a.order < b.order end
    return a.name < b.name
  end)
  for _, h in ipairs(list) do
    if says_remote(h.name, h.key, h.value, host) then
      local shown = h.key:gsub("%f[%w]%l", string.upper)
      return shown .. ": " .. h.value:sub(1, 100)
    end
  end
  return nil
end

-- peer: the address that connected, never one from a header
function M.is_local(peer, headers)
  return M.is_loopback(tostring(peer or "")) and M.remote_header(headers) == nil
end

-- is_local() for a Request. Never req.ip: with trusted proxies that is an address from a header. (A web server in front
-- can do the same to raw_peer; connected_from is whoever connected to it.)
function M.is_local_request(req, raw_peer)
  raw_peer = raw_peer or req.raw_peer
  return M.is_local(raw_peer, req.headers) and M.is_loopback(tostring(req.connected_from or raw_peer))
end

-- For a refusal: which header told, when one did. Otherwise nothing.
function M.reason(headers)
  local header = M.remote_header(headers)
  if not header then return "" end
  return ". This request is from another computer, or came through a proxy or tunnel (" .. str.log_safe(header, 200)
    .. "): open it at localhost, on the port `lynlua serve` shows"
end

return M
