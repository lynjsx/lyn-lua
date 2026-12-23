-- Zero-dependency outbound HTTP client (curl) with SSRF protection (H-31):
--  * strict URL parsing: http/https only, no userinfo ("user@host"), no backslashes, spaces or control characters,
--    and only canonical dotted-quad IPv4 (decimal "2130706433", short "127.1", hex and octal forms are refused);
--  * every address the host resolves to is checked against loopback, private, link-local, CGNAT, multicast,
--    reserved and documentation ranges (IPv4, IPv6, IPv4-mapped/compatible and NAT64/6to4-embedded IPv4);
--  * the connection is pinned to the checked address (curl --resolve), so DNS can't change in between;
--  * redirects are never followed; timeouts are always set; only http/https protocols are allowed;
--  * headers, URL and body reach curl through a 0600 config file in a private temp directory (curl -K), never
--    the command line, so secrets don't show up in `ps`.
-- `allow_private = true` (service mesh, local dev hubs) skips the address checks.
local ffi = require("ffi")
local str = require("lyn.util.str")
local Security = require("lyn.http.security")

local M = {}

M.MAX_RESPONSE_BYTES = 32 * 1048576 -- default for opts.max_bytes: a larger answer is refused, not read into memory

local custom_sender = nil
local custom_resolver = nil

-- Test hook: fn(method, url, headers, body, parsed) -> response. Address resolution is skipped while a sender is
-- installed unless a resolver is installed too (use_resolver).
function M.use_sender(fn)
  custom_sender = fn
end

-- Test hook: fn(host) -> { "1.2.3.4", ... } replaces getaddrinfo().
function M.use_resolver(fn)
  custom_resolver = fn
end

local curl_checked = nil

function M.reset()
  custom_sender = nil
  custom_resolver = nil
  curl_checked = nil
end

-- ---------------------------------------------------------------------------------------------------------------
-- Address classification
-- ---------------------------------------------------------------------------------------------------------------

local BLOCKED_V4 = {
  "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.0.0.0/24",
  "192.0.2.0/24", "192.88.99.0/24", "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24",
  "224.0.0.0/4", "240.0.0.0/4", "255.255.255.255/32",
}
local BLOCKED_V6 = {
  "::/128", "::1/128", "::/96", "100::/64", "2001::/32", "2001:db8::/32", "fc00::/7", "fe80::/10", "fec0::/10",
  "ff00::/8", "64:ff9b:1::/48",
}
local blocked_v4, blocked_v6 = {}, {}
for _, c in ipairs(BLOCKED_V4) do blocked_v4[#blocked_v4 + 1] = Security.parse_cidr(c) end
for _, c in ipairs(BLOCKED_V6) do blocked_v6[#blocked_v6 + 1] = Security.parse_cidr(c) end
local NAT64 = Security.parse_cidr("64:ff9b::/96")
local SIX_TO_FOUR = Security.parse_cidr("2002::/16")

local function v4_blocked(bytes)
  local ip = { v = 4, bytes = bytes }
  for _, c in ipairs(blocked_v4) do
    if Security.ip_in_cidr(ip, c) then return true end
  end
  return false
end

-- True when `ip` (an IP literal string) must not be reached by outbound requests.
function M.is_blocked_address(ip_str)
  local ip = Security.parse_ip(tostring(ip_str or ""):gsub("^%[", ""):gsub("%]$", ""))
  if not ip then return true end
  if ip.v == 4 then return v4_blocked(ip.bytes) end
  local b = ip.bytes
  if Security.ip_in_cidr(ip, NAT64) then return v4_blocked({ b[13], b[14], b[15], b[16] }) end
  if Security.ip_in_cidr(ip, SIX_TO_FOUR) then return v4_blocked({ b[3], b[4], b[5], b[6] }) end
  for _, c in ipairs(blocked_v6) do
    if Security.ip_in_cidr(ip, c) then return true end
  end
  return false
end

-- Host names that always mean this machine or the local network.
local function is_local_name(host)
  return host == "localhost" or host:match("%.localhost$") ~= nil or host:match("%.local$") ~= nil
    or host:match("%.internal$") ~= nil or host == "metadata" or host:match("^metadata%.") ~= nil
end

-- A host whose dot-separated parts are all decimal or 0x-hex numbers but which is not a canonical dotted quad:
-- "2130706433", "127.1", "0x7f000001", "0177.0.0.1". Resolvers turn these into IPv4 addresses, so they are refused.
local function is_noncanonical_numeric(host)
  if Security.parse_ipv4(host) then return false end
  local any = false
  for seg in (host .. "."):gmatch("([^.]*)%.") do
    if seg ~= "" then
      if seg:match("^%d+$") or seg:lower():match("^0x%x*$") then any = true else return false end
    end
  end
  return any
end

-- Literal check of a URL host (no DNS): blocked names, blocked IP literals and non-canonical numeric hosts.
-- Kept for compatibility; request() also resolves names and checks every address.
function M.is_private_ip(host)
  -- (a name may end with a dot: "localhost." is localhost)
  local h = tostring(host or ""):lower():gsub("^%[", ""):gsub("%]$", ""):gsub("%.+$", "")
  if h == "" then return true end
  if is_local_name(h) then return true end
  if Security.parse_ip(h) then return M.is_blocked_address(h) end
  if is_noncanonical_numeric(h) then return true end
  return false
end

-- ---------------------------------------------------------------------------------------------------------------
-- URL parsing
-- ---------------------------------------------------------------------------------------------------------------

function M.parse_url(url)
  url = tostring(url or "")
  if url:find("[%z\1-\32\127\\]") then return nil, "Invalid URL (control character, space or backslash)" end
  local scheme, rest = url:match("^([A-Za-z][A-Za-z0-9+%.%-]*)://(.*)$")
  if not scheme then return nil, "Invalid URL: " .. url end
  scheme = scheme:lower()
  if scheme ~= "http" and scheme ~= "https" then
    return nil, "Unsupported URL scheme: " .. scheme
  end
  local authority = rest:match("^([^/?#]*)") or ""
  local path = rest:sub(#authority + 1):gsub("#.*$", "")
  if path == "" then path = "/" elseif path:sub(1, 1) == "?" then path = "/" .. path end
  if authority:find("@", 1, true) then return nil, "URLs with credentials (user@host) are not allowed" end
  local host, port_s
  if authority:sub(1, 1) == "[" then
    host, port_s = authority:match("^%[([^%]]+)%]:?(%d*)$")
    if not host or not Security.parse_ipv6(host) then return nil, "Invalid IPv6 host in URL" end
  else
    host, port_s = authority:match("^([^:]+):?(%d*)$")
    if authority:match(":$") then port_s = "" end
  end
  if not host or host == "" then return nil, "URL has no host" end
  host = host:lower():gsub("%.$", "") -- "example.com." is example.com, and curl's fixed addresses go by the name
  if not host:find(":", 1, true) and not host:match("^[%w%.%-_]+$") then
    return nil, "Invalid host in URL: " .. host
  end
  local port = tonumber(port_s ~= "" and port_s or (scheme == "https" and "443" or "80"))
  if not port or port < 1 or port > 65535 then return nil, "Invalid port in URL" end
  return { scheme = scheme, host = host, port = port, path = path }, nil
end

-- ---------------------------------------------------------------------------------------------------------------
-- DNS resolution (getaddrinfo via FFI)
-- ---------------------------------------------------------------------------------------------------------------

local is_osx = jit and jit.os == "OSX"
pcall(ffi.cdef, [[
  struct lyn_addrinfo_linux {
    int ai_flags; int ai_family; int ai_socktype; int ai_protocol; uint32_t ai_addrlen;
    void *ai_addr; char *ai_canonname; struct lyn_addrinfo_linux *ai_next;
  };
  struct lyn_addrinfo_bsd {
    int ai_flags; int ai_family; int ai_socktype; int ai_protocol; uint32_t ai_addrlen;
    char *ai_canonname; void *ai_addr; struct lyn_addrinfo_bsd *ai_next;
  };
  int getaddrinfo(const char *node, const char *service, const void *hints, void **res);
  void freeaddrinfo(void *res);
  const char *inet_ntop(int af, const void *src, char *dst, uint32_t size);
]])
local AF_INET, AF_INET6 = 2, is_osx and 30 or 10
local AI_T = is_osx and "struct lyn_addrinfo_bsd" or "struct lyn_addrinfo_linux"

-- All addresses `host` resolves to (strings). Raises on failure.
function M.resolve(host)
  local literal = Security.parse_ip(host)
  if literal then return { host } end
  if custom_resolver then return custom_resolver(host) end
  local hints = ffi.new(AI_T)
  hints.ai_socktype = 1 -- SOCK_STREAM
  local res = ffi.new("void*[1]")
  local rc = ffi.C.getaddrinfo(host, nil, hints, res)
  if rc ~= 0 or res[0] == nil then error("Could not resolve host: " .. host, 0) end
  local out, seen = {}, {}
  local buf = ffi.new("char[64]")
  local ai = ffi.cast(AI_T .. "*", res[0])
  while ai ~= nil do
    local addr = nil
    if ai.ai_family == AF_INET then
      addr = ffi.C.inet_ntop(AF_INET, ffi.cast("uint8_t*", ai.ai_addr) + 4, buf, 64)
    elseif ai.ai_family == AF_INET6 then
      addr = ffi.C.inet_ntop(AF_INET6, ffi.cast("uint8_t*", ai.ai_addr) + 8, buf, 64)
    end
    if addr ~= nil then
      local s = ffi.string(addr)
      if not seen[s] then seen[s] = true; out[#out + 1] = s end
    end
    ai = ai.ai_next
  end
  ffi.C.freeaddrinfo(res[0])
  if #out == 0 then error("Could not resolve host: " .. host, 0) end
  return out
end

-- Parses and checks a URL without DNS (names are checked again, with DNS, by request()). Raises on refusal.
function M.validate_url(url, opts)
  opts = opts or {}
  local parsed, err = M.parse_url(url)
  if not parsed then error(err, 0) end
  if not opts.allow_private and M.is_private_ip(parsed.host) then
    error("Outbound request to private/loopback host is blocked: " .. parsed.host, 0)
  end
  return parsed
end

-- Full destination check: parse, literal check, resolve, check every address. Returns parsed (with
-- parsed.addresses) or nil and a reason.
function M.check_destination(url, opts)
  opts = opts or {}
  local parsed, err = M.parse_url(url)
  if not parsed then return nil, err end
  if opts.allow_private then return parsed, nil end
  if M.is_private_ip(parsed.host) then
    return nil, "Outbound request to private/loopback host is blocked: " .. parsed.host
  end
  local ok, addrs = pcall(M.resolve, parsed.host)
  if not ok then return nil, tostring(addrs) end
  for _, a in ipairs(addrs) do
    if M.is_blocked_address(a) then
      return nil, "Outbound request to private/loopback address is blocked: " .. parsed.host .. " -> " .. a
    end
  end
  parsed.addresses = addrs
  return parsed, nil
end

-- ---------------------------------------------------------------------------------------------------------------
-- Transport
-- ---------------------------------------------------------------------------------------------------------------

function M.parse_http_response(raw)
  local hdr_end = raw:find("\r\n\r\n", 1, true)
  local sep_len = 4
  if not hdr_end then
    hdr_end = raw:find("\n\n", 1, true)
    sep_len = 2
  end
  if not hdr_end then
    return nil, "Malformed HTTP response: " .. tostring(raw):sub(1, 200)
  end
  local hdr_block = raw:sub(1, hdr_end - 1)
  local resp_body = raw:sub(hdr_end + sep_len)
  local status = tonumber(hdr_block:match("^HTTP/[%d%.]+%s+(%d+)")) or 0
  local resp_headers = {}
  for line in hdr_block:gmatch("[^\r\n]+") do
    local k, v = line:match("^([^:]+):%s*(.*)$")
    if k then resp_headers[k:lower()] = str.trim(v) end
  end
  return { status = status, headers = resp_headers, body = resp_body }, nil
end

-- A value in a curl config file: double-quoted with \ and " escaped (CR/LF were already removed).
local function cfg_quote(s)
  return '"' .. tostring(s):gsub("[\r\n%z]", ""):gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end

M.cfg_quote = cfg_quote

local function curl_path()
  if curl_checked == nil then
    local ChildProcess = require("lyn.util.child_process")
    curl_checked = ChildProcess.which("curl") or false
  end
  return curl_checked or nil
end
M.curl_path = curl_path

-- Execute an HTTP request: accepts either request(opts) or request(method, url, opts)
function M.request(method_or_opts, url_opt, opts)
  local method, url, cfg
  if type(method_or_opts) == "table" then
    cfg = method_or_opts
    method = (cfg.method or "GET"):upper()
    url = tostring(cfg.url or "")
  else
    cfg = opts or {}
    method = tostring(method_or_opts or "GET"):upper()
    url = tostring(url_opt or "")
  end
  if not method:match("^[A-Z]+$") then return nil, "Invalid HTTP method" end
  local headers = cfg.headers or {}
  local body = tostring(cfg.body or "")
  local timeout = math.max(1, math.floor(tonumber(cfg.timeout) or 10))
  local max_bytes = math.max(1, math.floor(tonumber(cfg.max_bytes) or M.MAX_RESPONSE_BYTES))
  local connect_timeout = math.max(1, math.min(timeout, math.floor(tonumber(cfg.connect_timeout) or 5)))

  local parsed, perr
  if custom_sender and not custom_resolver then
    parsed, perr = M.parse_url(url)
    if parsed and not cfg.allow_private and M.is_private_ip(parsed.host) then
      parsed, perr = nil, "Outbound request to private/loopback host is blocked: " .. parsed.host
    end
  else
    parsed, perr = M.check_destination(url, { allow_private = cfg.allow_private })
  end
  if not parsed then return nil, perr end

  if custom_sender then
    return custom_sender(method, url, headers, body, parsed)
  end

  local curl = curl_path()
  if not curl then return nil, "Outbound HTTP needs curl, which was not found on PATH" end

  local fs = require("lyn.util.fs")
  local ChildProcess = require("lyn.util.child_process")
  local dir = fs.mkdtemp("lyn-http")
  local lines = {
    "silent", "show-error", "include", "globoff",
    "proto = " .. cfg_quote("=http,https"),
    "max-redirs = 0",
    "max-filesize = " .. string.format("%.0f", max_bytes),
    "max-time = " .. timeout,
    "connect-timeout = " .. connect_timeout,
    "request = " .. cfg_quote(method),
    "url = " .. cfg_quote(url),
  }
  if parsed.addresses and parsed.addresses[1] then
    local a = parsed.addresses[1]
    if a:find(":", 1, true) then a = "[" .. a .. "]" end
    lines[#lines + 1] = "resolve = " .. cfg_quote(parsed.host .. ":" .. parsed.port .. ":" .. a)
  end
  for k, v in pairs(headers) do
    local name = tostring(k)
    if Security.is_token(name) then
      lines[#lines + 1] = "header = " .. cfg_quote(name .. ": " .. tostring(v):gsub("[\r\n%z]", ""))
    end
  end
  local cleanup = { dir .. "/curl.cfg" }
  if body ~= "" then
    local body_path = dir .. "/body.bin"
    local ok, werr = fs.write_new_file(body_path, body, fs.PRIVATE_FILE_MODE)
    if not ok then fs.rm_rf(dir); return nil, werr end
    cleanup[#cleanup + 1] = body_path
    lines[#lines + 1] = "data-binary = " .. cfg_quote("@" .. body_path)
  end
  local ok, werr = fs.write_new_file(dir .. "/curl.cfg", table.concat(lines, "\n") .. "\n", fs.PRIVATE_FILE_MODE)
  if not ok then fs.rm_rf(dir); return nil, werr end

  local res = ChildProcess.run({ curl, "-q", "-K", dir .. "/curl.cfg" }, {
    timeout = timeout + 5,
    max_output = max_bytes + 262144, -- status line and headers
  })
  fs.rm_rf(dir)
  if res.truncated or res.code == 63 then
    return nil, "Outbound response is larger than " .. string.format("%.0f", max_bytes) .. " bytes: " .. parsed.host
  end
  if res.timed_out then return nil, "Outbound request timed out: " .. parsed.host end
  if res.code ~= 0 then
    return nil, "Outbound request failed (curl exit " .. tostring(res.code) .. "): " .. str.trim(res.output):sub(1, 300)
  end
  return M.parse_http_response(res.output)
end

function M.get(url, opts)
  return M.request("GET", url, opts)
end

function M.post(url, body, opts)
  opts = opts or {}
  opts.body = body
  return M.request("POST", url, opts)
end

return M
