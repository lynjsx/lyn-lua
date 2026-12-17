-- Shared HTTP security helpers (common hardening baseline H-01..H-35): same-origin / CSRF checks,
-- local redirects, header and cookie validation, trusted proxies (IPs and CIDR) and client IP resolution.
local bit = require("bit")
local str = require("lyn.util.str")

local M = {}

-- ---------------------------------------------------------------------------------------------------------------
-- Origins and hosts
-- ---------------------------------------------------------------------------------------------------------------

-- "https://Example.com" -> "example.com:443"; nil when the value is not an http(s) origin.
function M.host_of_origin(origin)
  if type(origin) ~= "string" then return nil end
  local scheme, rest = origin:match("^([A-Za-z][A-Za-z0-9+%.%-]*)://(.+)$")
  if not scheme then return nil end
  scheme = scheme:lower()
  if scheme ~= "http" and scheme ~= "https" then return nil end
  local authority = rest:match("^([^/?#]*)") or ""
  if authority == "" or authority:find("@", 1, true) then return nil end
  local host, port
  if authority:sub(1, 1) == "[" then
    host, port = authority:match("^(%[[^%]]+%]):?(%d*)$")
  else
    host, port = authority:match("^([^:]+):?(%d*)$")
  end
  if not host then return nil end
  port = (port ~= "" and port) or (scheme == "https" and "443" or "80")
  return host:lower() .. ":" .. port
end

-- Host header value -> "host:port", using the scheme of `origin` (or the request) for the default port.
function M.normalize_host(host, origin_or_scheme)
  host = str.trim(host or ""):lower()
  if host == "" then return nil end
  if host:match(":%d+$") and not host:match("^%[[^%]]*%]$") then return host end
  local scheme = tostring(origin_or_scheme or ""):match("^([A-Za-z]+)://") or origin_or_scheme
  return host .. ":" .. ((type(scheme) == "string" and scheme:lower() == "https") and "443" or "80")
end

local SAFE_METHODS = { GET = true, HEAD = true, OPTIONS = true, TRACE = true }

function M.is_safe_method(method)
  return SAFE_METHODS[tostring(method or "GET"):upper()] == true
end

local allowed_origins = {}

-- Origins (scheme://host[:port]) allowed to send state-changing requests to endpoints, besides the app's own.
function M.allow_origins(list)
  allowed_origins = {}
  for _, o in ipairs(list or {}) do
    local h = M.host_of_origin(str.trim(o))
    if h then allowed_origins[(o:match("^(%a+)://") or ""):lower() .. "://" .. h] = true end
  end
end

local function origin_allow_listed(origin)
  local h = M.host_of_origin(origin)
  if not h then return false end
  return allowed_origins[(origin:match("^(%a+)://") or ""):lower() .. "://" .. h] == true
end

-- CSRF check for a state-changing browser request (H-07). Returns nil when allowed, or a reason string.
-- Allowed: safe methods; Sec-Fetch-Site same-origin/none; an Origin (or, without Origin, a Referer) on the
-- request's own host or an allow-listed origin; and Bearer-only requests that carry no cookies (a browser can't
-- attach an Authorization header cross-site without a CORS preflight, and without cookies there is no ambient
-- authority to abuse).
function M.csrf_refusal(req)
  if M.is_safe_method(req.method) then return nil end
  local has_cookies = (req:header("cookie") or "") ~= ""
  if not has_cookies and req:bearer_token() then return nil end

  local site = (req:header("sec-fetch-site") or ""):lower()
  local origin = req:header("origin")
  if origin and origin ~= "null" and origin_allow_listed(origin) then return nil end
  if site ~= "" and site ~= "same-origin" and site ~= "none" then
    return "Cross-site request refused"
  end

  local source = origin
  if not source or source == "" then
    local ref = req:header("referer")
    if ref and ref ~= "" then source = ref end
  end
  if source == "null" then return "Null Origin refused" end
  if source then
    local ohost = M.host_of_origin(source)
    local hhost = M.normalize_host(req:header("host"), source)
    if not ohost or not hhost or ohost ~= hhost then
      if origin_allow_listed(source) then return nil end
      return "Cross-origin request refused"
    end
  end
  return nil
end

-- ---------------------------------------------------------------------------------------------------------------
-- Redirects and headers
-- ---------------------------------------------------------------------------------------------------------------

-- A redirect target on this origin (H-09): one leading "/", not "//host" or "/\host", and no backslash or control
-- character anywhere (browsers turn "\" into "/" and drop tabs/newlines).
function M.is_local_redirect(location)
  if type(location) ~= "string" or location:sub(1, 1) ~= "/" then return false end
  local second = location:sub(2, 2)
  if second == "/" or second == "\\" then return false end
  if location:find("[%z\1-\31\127\\]") then return false end
  return true
end

local redirect_hosts = {}

-- Extra hosts that redirect() may send users to without redirect_external() (e.g. a payment provider).
function M.allow_redirect_hosts(list)
  redirect_hosts = {}
  for _, h in ipairs(list or {}) do redirect_hosts[str.trim(h):lower()] = true end
end

-- An absolute http(s) URL whose host is in the redirect allow-list.
function M.is_allowed_external_redirect(location)
  if type(location) ~= "string" or location:find("[%z\1-\31\127\\]") then return false end
  local scheme, authority = location:match("^([A-Za-z][A-Za-z0-9+%.%-]*)://([^/?#]*)")
  if not scheme then return false end
  scheme = scheme:lower()
  if scheme ~= "http" and scheme ~= "https" then return false end
  if authority == "" or authority:find("@", 1, true) then return false end
  local host = authority:gsub(":%d+$", ""):lower()
  return redirect_hosts[host] == true
end

-- A header value the framework may write: no CR, LF or NUL (H-08).
function M.is_safe_header_value(v)
  return type(v) == "string" and not v:find("[\r\n%z]")
end

-- RFC 7230 token (header names, cookie names).
function M.is_token(name)
  return type(name) == "string" and name ~= "" and name:match("^[!#$%%&'*+%-.^_`|~0-9A-Za-z]+$") ~= nil
end

-- A cookie value: RFC 6265 cookie-octets (no CTLs, whitespace, DQUOTE, comma, semicolon or backslash).
function M.is_cookie_value(v)
  return type(v) == "string" and v:match("^[%w!#%$%%&'%(%)%*%+%-%./:<=>%?@%[%]%^_`{|}~]*$") ~= nil
end

-- ---------------------------------------------------------------------------------------------------------------
-- IP addresses, CIDR and trusted proxies
-- ---------------------------------------------------------------------------------------------------------------

-- Parses a dotted-quad IPv4 address (exactly four decimal parts 0-255, no leading zeros) -> {a,b,c,d}.
function M.parse_ipv4(s)
  if type(s) ~= "string" then return nil end
  local p = { s:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$") }
  if #p ~= 4 then return nil end
  for i = 1, 4 do
    if #p[i] > 1 and p[i]:sub(1, 1) == "0" then return nil end
    p[i] = tonumber(p[i])
    if not p[i] or p[i] > 255 then return nil end
  end
  return p
end

-- Parses an IPv6 address (optionally with an embedded IPv4 tail and a %zone) -> 16 bytes as a Lua array.
function M.parse_ipv6(s)
  if type(s) ~= "string" then return nil end
  s = s:gsub("^%[", ""):gsub("%]$", ""):gsub("%%.*$", "")
  if not s:find(":", 1, true) or not s:match("^[%x:%.]+$") then return nil end
  local tail4 = nil
  local v4 = s:match(":(%d+%.%d+%.%d+%.%d+)$")
  if v4 then
    tail4 = M.parse_ipv4(v4)
    if not tail4 then return nil end
    s = s:sub(1, #s - #v4) .. "0:0"
  end
  local head, rest = s:match("^(.-)::(.*)$")
  local groups_l, groups_r = {}, {}
  local function split(part, into)
    if part == "" then return true end
    for g in (part .. ":"):gmatch("([^:]*):") do
      if g == "" or #g > 4 then return false end
      into[#into + 1] = tonumber(g, 16)
    end
    return true
  end
  if head then
    if rest:find("::", 1, true) then return nil end
    if not split(head, groups_l) or not split(rest, groups_r) then return nil end
    if #groups_l + #groups_r > 7 then return nil end
  else
    if not split(s, groups_l) or #groups_l ~= 8 then return nil end
  end
  local groups = {}
  for _, g in ipairs(groups_l) do groups[#groups + 1] = g end
  for _ = 1, 8 - #groups_l - #groups_r do groups[#groups + 1] = 0 end
  for _, g in ipairs(groups_r) do groups[#groups + 1] = g end
  local bytes = {}
  for i = 1, 8 do
    bytes[#bytes + 1] = bit.rshift(groups[i], 8)
    bytes[#bytes + 1] = bit.band(groups[i], 0xff)
  end
  if tail4 then
    bytes[13], bytes[14], bytes[15], bytes[16] = tail4[1], tail4[2], tail4[3], tail4[4]
  end
  return bytes
end

-- Any address -> { v = 4|6, bytes = {...} }. IPv4-mapped IPv6 (::ffff:a.b.c.d) is returned as IPv4.
function M.parse_ip(s)
  local v4 = M.parse_ipv4(s)
  if v4 then return { v = 4, bytes = v4 } end
  local v6 = M.parse_ipv6(s)
  if not v6 then return nil end
  local mapped = true
  for i = 1, 10 do if v6[i] ~= 0 then mapped = false break end end
  if mapped and v6[11] == 0xff and v6[12] == 0xff then
    return { v = 4, bytes = { v6[13], v6[14], v6[15], v6[16] } }
  end
  return { v = 6, bytes = v6 }
end

local function prefix_match(a, b, bits)
  local full = math.floor(bits / 8)
  for i = 1, full do
    if a[i] ~= b[i] then return false end
  end
  local rem = bits % 8
  if rem > 0 then
    local mask = bit.band(bit.lshift(0xff, 8 - rem), 0xff)
    if bit.band(a[full + 1], mask) ~= bit.band(b[full + 1], mask) then return false end
  end
  return true
end

-- "10.0.0.0/8", "fd00::/8", "203.0.113.7" -> matcher entry; nil when invalid.
function M.parse_cidr(spec)
  spec = str.trim(tostring(spec or ""))
  local addr, len = spec:match("^(.-)/(%d+)$")
  addr = addr or spec
  local ip = M.parse_ip(addr)
  if not ip then return nil end
  local max = ip.v == 4 and 32 or 128
  local bits = len and tonumber(len) or max
  -- "::ffff:10.0.0.0/104" style mapped prefixes: drop the 96 mapped bits.
  if ip.v == 4 and len and M.parse_ipv6(addr) and bits >= 96 then bits = bits - 96 end
  if bits > max then return nil end
  return { v = ip.v, bytes = ip.bytes, bits = bits }
end

function M.ip_in_cidr(ip_str, cidr)
  local ip = type(ip_str) == "table" and ip_str or M.parse_ip(ip_str)
  if not ip or not cidr or ip.v ~= cidr.v then return false end
  return prefix_match(ip.bytes, cidr.bytes, cidr.bits)
end

local trusted = {}

-- Trusted reverse proxies: IPs or CIDR ranges ("10.0.0.0/8", "::1"). Invalid entries raise an error, and then the
-- list in force stays as it was: every entry is checked before the new list replaces it.
function M.trust_proxies(list)
  local next_list = {}
  for _, spec in ipairs(list or {}) do
    local c = M.parse_cidr(spec)
    if not c then error("Invalid trusted proxy (expected an IP or CIDR): " .. tostring(spec)) end
    next_list[#next_list + 1] = c
  end
  trusted = next_list
end

function M.trusted_proxy_list()
  return trusted
end

function M.is_trusted_proxy(ip_str)
  if #trusted == 0 then return false end
  local ip = M.parse_ip(str.trim(tostring(ip_str or "")))
  if not ip then return false end
  for _, c in ipairs(trusted) do
    if M.ip_in_cidr(ip, c) then return true end
  end
  return false
end

-- Client IP (H-12): the socket peer, unless the peer is a trusted proxy; then X-Forwarded-For is read right to left
-- and the first address that is not itself a trusted proxy wins (the leftmost values are client-controlled).
function M.client_ip(peer, xff)
  if not M.is_trusted_proxy(peer) or type(xff) ~= "string" or xff == "" then return peer end
  local parts = {}
  for p in xff:gmatch("[^,]+") do parts[#parts + 1] = str.trim(p) end
  for i = #parts, 1, -1 do
    local ip = parts[i]:gsub("^%[(.-)%]:?%d*$", "%1")
    if ip ~= "" and M.parse_ip(ip) and not M.is_trusted_proxy(ip) then return ip end
    if ip ~= "" and not M.parse_ip(ip) then return peer end
  end
  return peer
end

-- 127.0.0.0/8, ::1 and ::ffff:127.x.x.x.
function M.is_loopback(ip_str)
  ip_str = str.trim(tostring(ip_str or "")):lower()
  if ip_str == "localhost" then return true end
  local ip = M.parse_ip(ip_str)
  if not ip then return false end
  if ip.v == 4 then return ip.bytes[1] == 127 end
  for i = 1, 15 do if ip.bytes[i] ~= 0 then return false end end
  return ip.bytes[16] == 1
end

-- Headers in which a reverse proxy or a tunnel (nginx, ngrok, cloudflared) names the client it speaks for.
local FORWARDED_HEADERS = { "x-forwarded-for", "x-real-ip", "forwarded", "cf-connecting-ip", "true-client-ip" }

-- Whether a request really comes from this machine, for the dev tools (H-01): the socket peer is loopback and no
-- proxy on this machine says it forwards somebody else's request. These headers can only take access away here:
-- they are never believed when they claim loopback for a remote peer.
function M.is_local_request(req, raw_peer)
  if not M.is_loopback(raw_peer or req.raw_peer or req.ip) then return false end
  for _, name in ipairs(FORWARDED_HEADERS) do
    local v = req:header(name)
    if v and v ~= "" then
      for part in v:gmatch("[^,]+") do
        local addr = name == "forwarded" and (part:lower():match("for%s*=%s*([^;]+)") or "") or part
        addr = str.trim(addr):gsub('"', "")
        local bracketed = addr:match("^%[([^%]]+)%]")
        addr = bracketed or addr:match("^(%d+%.%d+%.%d+%.%d+):%d+$") or addr
        if not M.is_loopback(addr) then return false end
      end
    end
  end
  return true
end

-- What a per-address limit counts: an IPv4 address, or the /64 network of an IPv6 address (one customer owns at
-- least a whole /64, so a limit per IPv6 address would limit nothing).
function M.limit_key(ip_str)
  local ip = M.parse_ip(ip_str)
  if not ip or ip.v == 4 then return tostring(ip_str or "") end
  local parts = {}
  for i = 1, 8 do parts[i] = string.format("%02x", ip.bytes[i]) end
  return table.concat(parts) .. "/64"
end

function M.reset()
  allowed_origins = {}
  redirect_hosts = {}
  trusted = {}
end

return M
