-- Zero-dependency outbound HTTP client with SSRF private-IP protection,
-- injectable test sender, and safe curl transport for HTTP/HTTPS.
local str = require("lyn.util.str")

local M = {}

local custom_sender = nil

function M.use_sender(fn)
  custom_sender = fn
end

function M.reset()
  custom_sender = nil
end

function M.is_private_ip(host)
  local h = tostring(host or ""):lower():gsub("^%[", ""):gsub("%]$", "")
  if h == "localhost" or h == "::1" or h == "::" or h == "0.0.0.0" then return true end
  if h:sub(1, 5) == "fe80:" or h:sub(1, 2) == "fc" or h:sub(1, 2) == "fd" then return true end
  local a, b, c, d = h:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if a then
    a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
    if a == 10 or a == 127 or a == 0 then return true end
    if a == 169 and b == 254 then return true end
    if a == 192 and b == 168 then return true end
    if a == 172 and b >= 16 and b <= 31 then return true end
    if a == 100 and b >= 64 and b <= 127 then return true end
  end
  return false
end

function M.parse_url(url)
  local scheme, rest = tostring(url or ""):match("^([A-Za-z][A-Za-z0-9+%.%-]*)://(.+)$")
  if not scheme then return nil, "Invalid URL: " .. tostring(url) end
  scheme = scheme:lower()
  if scheme ~= "http" and scheme ~= "https" then
    return nil, "Unsupported URL scheme: " .. scheme
  end
  local authority, path = rest:match("^([^/]+)(/.*)$")
  if not authority then
    authority = rest
    path = "/"
  end
  local host, port_s = authority:match("^([^:]+):(%d+)$")
  if not host then
    host = authority
    port_s = scheme == "https" and "443" or "80"
  end
  return {
    scheme = scheme,
    host = host,
    port = tonumber(port_s),
    path = path,
  }, nil
end

function M.validate_url(url, opts)
  opts = opts or {}
  local parsed, err = M.parse_url(url)
  if not parsed then error(err, 0) end
  if not opts.allow_private and M.is_private_ip(parsed.host) then
    error("Outbound request to private/loopback host is blocked: " .. parsed.host, 0)
  end
  return parsed
end

local function shell_quote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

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
  local headers = cfg.headers or {}
  local body = tostring(cfg.body or "")
  local timeout = tonumber(cfg.timeout) or 10

  local parsed, perr = M.parse_url(url)
  if not parsed then return nil, perr end
  if not cfg.allow_private and M.is_private_ip(parsed.host) then
    return nil, "Outbound request to private/loopback host is blocked: " .. parsed.host
  end

  if custom_sender then
    return custom_sender(method, url, headers, body, parsed)
  end

  local args = {
    "curl", "-sS", "-i",
    "--max-time", tostring(math.max(1, math.floor(timeout))),
    "-X", shell_quote(method),
  }
  for k, v in pairs(headers) do
    args[#args + 1] = "-H"
    args[#args + 1] = shell_quote(tostring(k):gsub("[\r\n]", "") .. ": " .. tostring(v):gsub("[\r\n]", ""))
  end
  local tmp_in = nil
  if body ~= "" then
    local fs = require("lyn.util.fs")
    tmp_in = fs.temp_dir() .. "/lyn-http-" .. fs.getpid() .. "-" .. tostring(math.floor(fs.hrtime_ms() * 1000)) .. ".bin"
    fs.write_file(tmp_in, body)
    args[#args + 1] = "--data-binary"
    args[#args + 1] = shell_quote("@" .. tmp_in)
  end
  args[#args + 1] = shell_quote(url)

  local fh = io.popen(table.concat(args, " ") .. " 2>&1", "r")
  local raw = fh and (fh:read("*a") or "") or ""
  if fh then fh:close() end
  if tmp_in then require("lyn.util.fs").remove(tmp_in) end
  return M.parse_http_response(raw)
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
