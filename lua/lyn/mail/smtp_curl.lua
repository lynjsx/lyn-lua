-- SMTP over TLS through curl, as Outbound does for HTTPS: implicit TLS (smtps://) or STARTTLS that is required
-- (ssl-reqd), the certificate and its host name always verified. The password, the addresses and the mail reach curl
-- in 0600 files in a private temp directory, never on the command line, and are deleted afterwards.
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")
local ChildProcess = require("lyn.util.child_process")
local Outbound = require("lyn.http.outbound")

local M = {}

-- What curl's exit codes mean here (its own text follows)
local REASONS = {
  [5] = "could not resolve the proxy", [6] = "could not resolve the host", [7] = "could not connect",
  [28] = "timed out", [35] = "the TLS handshake failed", [51] = "the server's certificate is not valid for this host",
  [55] = "the server refused the mail", [56] = "the connection broke off",
  [60] = "the server's certificate could not be verified", [64] = "the server doesn't offer STARTTLS",
  [67] = "the server refused the user name or password", [77] = "the CA file could not be read",
}

local function q(v) return Outbound.cfg_quote(v) end

local function host_for_url(host)
  host = tostring(host or "")
  local bare = host:gsub("^%[", ""):gsub("%]$", "")
  if require("lyn.http.security").parse_ipv6(bare) then return "[" .. bare .. "]" end
  if not host:match("^[%w][%w%.%-_]*$") then error("SMTP: invalid host name: " .. host:gsub("%c", "?"), 0) end
  return host
end

-- opts: host, port, encryption ("ssl", "tls" or "none"), username, password, auth_mode, helo, ca_file, timeout,
-- from (an address), recipients (addresses), mime
function M.send(opts)
  local curl = Outbound.curl_path()
  if not curl then error("SMTP over TLS needs curl, which was not found on PATH", 0) end
  local timeout = math.max(1, math.floor(tonumber(opts.timeout) or 30))
  local helo = tostring(opts.helo or "localhost")
  if not helo:match("^[%w%.%-%[%]:]+$") then error("SMTP: invalid helo name: " .. helo:gsub("%c", "?"), 0) end
  local scheme = opts.encryption == "ssl" and "smtps" or "smtp"

  local dir = fs.mkdtemp("lyn-smtp")
  local lines = {
    "silent", "show-error", "globoff",
    'proto = "=smtp,smtps"',
    'noproxy = "*"',
    "max-time = " .. timeout,
    "connect-timeout = " .. math.min(timeout, 10),
    "url = " .. q(scheme .. "://" .. host_for_url(opts.host) .. ":" .. string.format("%d", opts.port) .. "/" .. helo),
    "mail-from = " .. q("<" .. opts.from .. ">"),
    "upload-file = " .. q(dir .. "/mail.eml"),
  }
  if opts.encryption == "tls" then lines[#lines + 1] = "ssl-reqd" end
  if opts.ca_file then lines[#lines + 1] = "cacert = " .. q(opts.ca_file) end
  if opts.username and opts.password then
    if tostring(opts.username):find(":", 1, true) then
      fs.rm_rf(dir)
      error("SMTP: curl can't send a user name with a colon in it", 0)
    end
    lines[#lines + 1] = "user = " .. q(opts.username .. ":" .. opts.password)
    if opts.auth_mode then lines[#lines + 1] = "login-options = " .. q("AUTH=" .. opts.auth_mode:upper()) end
  end
  for _, rcpt in ipairs(opts.recipients) do lines[#lines + 1] = "mail-rcpt = " .. q("<" .. rcpt .. ">") end

  local ok, res = pcall(function()
    local mime = tostring(opts.mime):gsub("\r\n", "\n"):gsub("\r", "\n"):gsub("\n", "\r\n")
    assert(fs.write_new_file(dir .. "/mail.eml", mime, fs.PRIVATE_FILE_MODE)) -- curl doubles leading dots itself
    assert(fs.write_new_file(dir .. "/curl.cfg", table.concat(lines, "\n") .. "\n", fs.PRIVATE_FILE_MODE))
    return ChildProcess.run({ curl, "-q", "-K", dir .. "/curl.cfg" }, { timeout = timeout + 5, max_output = 65536 })
  end)
  fs.rm_rf(dir)
  if not ok then error(res, 0) end
  if res.code ~= 0 then
    local reason = res.timed_out and "timed out" or REASONS[res.code] or ("curl exit " .. tostring(res.code))
    local said = str.trim(res.output):gsub("%c+", " "):sub(1, 300)
    if opts.password and #tostring(opts.password) > 0 then said = said:gsub(str.lua_pattern(tostring(opts.password)), "***") end
    error("SMTP: " .. reason .. " (" .. opts.host .. ":" .. opts.port .. ")" .. (said ~= "" and ": " .. said or ""), 0)
  end
  return { ok = true, transport = "smtp" }
end

return M
