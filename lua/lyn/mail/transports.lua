-- Email transports: ArrayTransport (test), LogTransport, HttpApiTransport (Resend/Postmark/Mailgun),
-- and SmtpTransport (AUTH PLAIN/LOGIN + RFC 5321 dot-stuffing + injectable stream).
local crypto = require("lyn.util.crypto")
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local fs = require("lyn.util.fs")
local Outbound = require("lyn.http.outbound")

local M = {}

-- 1. ArrayTransport (in-memory capture for tests)
local ArrayTransport = {}
ArrayTransport.__index = ArrayTransport
function ArrayTransport.new()
  return setmetatable({ sent = {} }, ArrayTransport)
end
function ArrayTransport:send(message)
  self.sent[#self.sent + 1] = message
  return { ok = true, transport = "array", count = #self.sent }
end
M.ArrayTransport = ArrayTransport

-- 2. LogTransport (file or callback logger)
local LogTransport = {}
LogTransport.__index = LogTransport
function LogTransport.new(opts)
  opts = opts or {}
  return setmetatable({ path = opts.path, logger = opts.logger, entries = {} }, LogTransport)
end
function LogTransport:send(message)
  local mime = message:to_mime()
  self.entries[#self.entries + 1] = mime
  if #self.entries > 100 then table.remove(self.entries, 1) end -- this is also the default transport: don't grow for ever
  if self.logger then
    self.logger(mime)
  elseif self.path then
    fs.mkdir_p(fs.dirname(self.path))
    -- Mails carry reset links and personal data: the file is created 0600 (H-30)
    if not fs.exists(self.path) then fs.write_new_file(self.path, "", fs.PRIVATE_FILE_MODE) end
    local f = io.open(self.path, "ab")
    if f then
      f:write("=== LYN MAIL ===\n" .. mime .. "\n\n")
      f:close()
    end
  end
  return { ok = true, transport = "log" }
end
M.LogTransport = LogTransport

-- 3. HttpApiTransport (Resend, Postmark, Mailgun)
local HttpApiTransport = {}
HttpApiTransport.__index = HttpApiTransport
function HttpApiTransport.new(provider, opts)
  opts = opts or {}
  return setmetatable({
    provider = provider,
    api_key = opts.api_key or "",
    domain = opts.domain or "",
    endpoint = opts.endpoint,
    sender = opts.sender,
  }, HttpApiTransport)
end

function HttpApiTransport:_post(url, headers, body)
  if self.sender then return self.sender("POST", url, headers, body) end
  return Outbound.request("POST", url, { headers = headers, body = body })
end

function HttpApiTransport:send(message)
  local to_emails = {}
  for _, a in ipairs(message._to) do to_emails[#to_emails + 1] = a.email end
  local from_str = message._from and require("lyn.mail.message").api_address(message._from) or ""

  if self.provider == "resend" then
    local url = self.endpoint or "https://api.resend.com/emails"
    local payload = {
      from = from_str,
      to = to_emails,
      subject = message._subject,
      html = message._html,
      text = message._text,
    }
    local res = self:_post(url, {
      ["Authorization"] = "Bearer " .. self.api_key,
      ["Content-Type"] = "application/json",
    }, json.encode(payload))
    if not res or res.status >= 300 then error("Resend API error: HTTP " .. tostring(res and res.status)) end
    return { ok = true, transport = "resend", body = res.body }
  elseif self.provider == "postmark" then
    local url = self.endpoint or "https://api.postmarkapp.com/email"
    local payload = {
      From = from_str,
      To = table.concat(to_emails, ", "),
      Subject = message._subject,
      HtmlBody = message._html,
      TextBody = message._text,
    }
    local res = self:_post(url, {
      ["X-Postmark-Server-Token"] = self.api_key,
      ["Content-Type"] = "application/json",
      ["Accept"] = "application/json",
    }, json.encode(payload))
    if not res or res.status >= 300 then error("Postmark API error: HTTP " .. tostring(res and res.status)) end
    return { ok = true, transport = "postmark", body = res.body }
  elseif self.provider == "mailgun" then
    local url = self.endpoint or ("https://api.mailgun.net/v3/" .. self.domain .. "/messages")
    local body = str.build_query({
      from = from_str,
      to = table.concat(to_emails, ","),
      subject = message._subject,
      text = message._text or "",
      html = message._html or "",
    })
    local res = self:_post(url, {
      ["Authorization"] = "Basic " .. crypto.base64_encode("api:" .. self.api_key),
      ["Content-Type"] = "application/x-www-form-urlencoded",
    }, body)
    if not res or res.status >= 300 then error("Mailgun API error: HTTP " .. tostring(res and res.status)) end
    return { ok = true, transport = "mailgun", body = res.body }
  end
  error("Unknown HTTP mail provider: " .. tostring(self.provider))
end
M.HttpApiTransport = HttpApiTransport

-- 4. SmtpTransport (RFC 5321 dot-stuffing, EHLO, AUTH PLAIN/LOGIN, MAIL/RCPT/DATA/QUIT)
local SmtpTransport = {}
SmtpTransport.__index = SmtpTransport

local function is_loopback_host(h)
  h = tostring(h or ""):lower()
  return h == "localhost" or h == "127.0.0.1" or h == "::1" or h == "[::1]"
end

local ENCRYPTION = { tls = "tls", starttls = "tls", ssl = "ssl", smtps = "ssl", none = "none" }
local DEFAULT_PORTS = { tls = 587, ssl = 465, none = 25 }

-- "tls": STARTTLS, required; "ssl": TLS from the start (port 465); "none": plain text. Without a choice: "ssl" on
-- port 465, plain text to this machine, "tls" to every other host.
local function pick_encryption(opts)
  local want = opts.encryption
  if want == nil or want == "" then
    if tonumber(opts.port) == 465 then return "ssl" end
    if opts.require_tls ~= true and is_loopback_host(opts.host or "127.0.0.1") then return "none" end
    return "tls"
  end
  local got = type(want) == "string" and ENCRYPTION[want:lower()]
  if not got then error("SMTP: encryption is \"tls\" (STARTTLS), \"ssl\" (port 465) or \"none\", not " .. tostring(want), 3) end
  if got == "none" and opts.require_tls then error("SMTP: require_tls and encryption = \"none\" contradict each other", 3) end
  return got
end

-- With a stream_factory the mail goes over your own connection (see below); without one, through curl.
function SmtpTransport.new(opts)
  opts = opts or {}
  if not opts.stream_factory then
    local mode = opts.auth_mode
    if mode ~= nil and mode ~= "plain" and mode ~= "login" then
      error("SMTP: auth_mode is \"plain\" or \"login\", not " .. tostring(mode), 2)
    end
    local encryption = pick_encryption(opts)
    return setmetatable({
      host = opts.host or "127.0.0.1",
      port = tonumber(opts.port) or DEFAULT_PORTS[encryption],
      encryption = encryption,
      username = opts.username ~= "" and opts.username or nil,
      password = opts.password,
      helo = opts.helo,
      auth_mode = mode,
      ca_file = opts.ca_file,
      timeout = opts.timeout,
      allow_insecure_auth = opts.allow_insecure_auth == true,
    }, SmtpTransport)
  end
  return setmetatable({
    host = opts.host or "127.0.0.1",
    port = tonumber(opts.port) or 25,
    username = opts.username,
    password = opts.password,
    helo = opts.helo or "localhost",
    auth_mode = opts.auth_mode or "plain",
    stream_factory = opts.stream_factory,
    require_tls = opts.require_tls == true,
    allow_insecure_auth = opts.allow_insecure_auth == true,
  }, SmtpTransport)
end

-- H-28: credentials only travel encrypted. The stream from stream_factory is encrypted when it says so
-- (stream.tls = true, e.g. an SMTPS / OpenResty sslhandshake(verify) socket), or after STARTTLS: when the server
-- offers it and the stream has starttls() (which must do the TLS handshake AND verify the certificate), it is used
-- automatically. AUTH over plain text is refused unless the host is loopback or allow_insecure_auth is set.
-- require_tls refuses to send anything over an unencrypted connection.
local function check_address(addr)
  addr = tostring(addr or "")
  if addr == "" or addr:find("[%z\1-\32<>\127]") then
    error("Invalid SMTP address: " .. addr:gsub("%c", "?"), 0)
  end
  return addr
end

function SmtpTransport.dot_stuff(mime)
  local normalized = tostring(mime):gsub("\r\n", "\n"):gsub("\r", "\n"):gsub("\n", "\r\n")
  if normalized:sub(1, 1) == "." then normalized = "." .. normalized end
  return (normalized:gsub("\r\n%.", "\r\n.."))
end

function SmtpTransport:_expect(stream, expected_code)
  local line = stream.read_line()
  if not line then error("SMTP connection closed unexpectedly") end
  local code = tonumber(line:sub(1, 3))
  local all = { line }
  while line:sub(4, 4) == "-" do
    line = stream.read_line()
    if not line then break end
    all[#all + 1] = line
    if #all > 200 then error("SMTP reply is too long", 0) end
    code = tonumber(line:sub(1, 3)) or code
  end
  if code ~= expected_code then
    error("SMTP expected " .. tostring(expected_code) .. ", got: " .. tostring(line))
  end
  return line, all
end

function SmtpTransport:_cmd(stream, cmd, expected_code)
  stream.write(cmd .. "\r\n")
  return self:_expect(stream, expected_code)
end

function SmtpTransport:_send_with_curl(message)
  if self.username and self.encryption == "none" and not self.allow_insecure_auth and not is_loopback_host(self.host) then
    error("SMTP: refusing to send AUTH credentials over an unencrypted connection to " .. tostring(self.host)
      .. " (use encryption = \"tls\" or \"ssl\", or allow_insecure_auth for a trusted relay)", 0)
  end
  local recipients = {}
  for _, rcpt in ipairs(message:all_recipients()) do recipients[#recipients + 1] = check_address(rcpt) end
  if #recipients == 0 then error("SMTP: the message has no recipients", 0) end
  return require("lyn.mail.smtp_curl").send({
    host = self.host, port = self.port, encryption = self.encryption, helo = self.helo,
    username = self.username, password = self.password, auth_mode = self.auth_mode,
    ca_file = self.ca_file, timeout = self.timeout,
    from = check_address(message._from and message._from.email or "noreply@localhost"),
    recipients = recipients, mime = message:to_mime(),
  })
end

function SmtpTransport:send(message)
  if not self.stream_factory then return self:_send_with_curl(message) end
  local stream = self.stream_factory(self.host, self.port)
  local ok, err = pcall(function()
    self:_expect(stream, 220)
    local _, ehlo = self:_cmd(stream, "EHLO " .. self.helo, 250)
    local encrypted = stream.tls == true
    local offers_starttls = false
    for _, l in ipairs(ehlo or {}) do
      if l:sub(5):upper():match("^STARTTLS") then offers_starttls = true end
    end
    if not encrypted and offers_starttls and type(stream.starttls) == "function" then
      self:_cmd(stream, "STARTTLS", 220)
      if stream.starttls() ~= true then error("SMTP STARTTLS handshake or certificate verification failed", 0) end
      encrypted = true
      self:_cmd(stream, "EHLO " .. self.helo, 250)
    end
    if not encrypted and self.require_tls then
      error("SMTP: the connection to " .. tostring(self.host) .. " is not encrypted (require_tls)", 0)
    end
    if self.username and self.password and not encrypted and not self.allow_insecure_auth
      and not is_loopback_host(self.host) then
      error("SMTP: refusing to send AUTH credentials over an unencrypted connection to " .. tostring(self.host)
        .. " (use an SMTPS/STARTTLS stream, or allow_insecure_auth for a trusted relay)", 0)
    end
    if self.username and self.password then
      if self.auth_mode == "login" then
        self:_cmd(stream, "AUTH LOGIN", 334)
        self:_cmd(stream, crypto.base64_encode(self.username), 334)
        self:_cmd(stream, crypto.base64_encode(self.password), 235)
      else
        local tok = crypto.base64_encode("\0" .. self.username .. "\0" .. self.password)
        self:_cmd(stream, "AUTH PLAIN " .. tok, 235)
      end
    end
    local from_email = message._from and message._from.email or "noreply@localhost"
    self:_cmd(stream, "MAIL FROM:<" .. check_address(from_email) .. ">", 250)
    for _, rcpt in ipairs(message:all_recipients()) do
      self:_cmd(stream, "RCPT TO:<" .. check_address(rcpt) .. ">", 250)
    end
    self:_cmd(stream, "DATA", 354)
    stream.write(SmtpTransport.dot_stuff(message:to_mime()) .. "\r\n.\r\n")
    self:_expect(stream, 250)
    -- The mail is on its way: a server that hangs up now is no failure, or the queue would send it again
    pcall(self._cmd, self, stream, "QUIT", 221)
  end)
  if stream.close then pcall(stream.close) end
  if not ok then error(err, 0) end
  return { ok = true, transport = "smtp" }
end
M.SmtpTransport = SmtpTransport

-- What Lyn Studio calls a transport, never a host, a user or a key; and whether it hands mails to somebody rather than
-- only writing them down. One of the app's own is "custom", or what its metatable says in __name.
function M.name_of(transport)
  local class = getmetatable(transport)
  if class == ArrayTransport then return "memory", false end
  if class == LogTransport then return (transport.path or transport.logger) and "log" or "memory", false end
  if class == SmtpTransport then return "smtp", true end
  if class == HttpApiTransport then return tostring(transport.provider), true end
  local name = type(class) == "table" and rawget(class, "__name")
  return type(name) == "string" and name ~= "" and name or "custom", true
end

return M
