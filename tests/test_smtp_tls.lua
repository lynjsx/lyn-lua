-- SMTP over TLS through curl, against a fake server with a throwaway certificate for "localhost".
local T = require("harness")
local Lyn = require("lyn")
local Mailer = require("lyn.mail.mailer")
local NodeServer = require("node_server")
local ChildProcess = require("lyn.util.child_process")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

local PASS = 'p:a"ss\\ 1'
local certs

local function certificate()
  if certs then return certs end
  local dir = fs.realpath(fs.mkdtemp("lyn-cert"))
  fs.write_file(dir .. "/req.cnf", "[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=localhost\n"
    .. "[ext]\nsubjectAltName=DNS:localhost\nbasicConstraints=critical,CA:TRUE\n")
  local res = ChildProcess.run({ "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
    "-config", dir .. "/req.cnf", "-keyout", dir .. "/key.pem", "-out", dir .. "/cert.pem" })
  T.eq(res.code, 0, res.output)
  certs = { key = dir .. "/key.pem", cert = dir .. "/cert.pem", dir = dir }
  return certs
end

local function server(mode)
  local c = certificate()
  local s = NodeServer.start("fake-smtp.cjs", { mode, c.key, c.cert })
  function s.mails()
    local out = {}
    for line in s.log():gmatch("[^\n]+") do out[#out + 1] = json.decode(line) end
    return out
  end
  return s
end

local function with_server(mode, fn)
  local s = server(mode)
  local ok, err = pcall(fn, s)
  s.stop()
  Mailer.reset()
  if not ok then error(err, 0) end
end

local function smtp(s, extra)
  local opts = { host = "localhost", port = s.port, username = "ann", password = PASS, ca_file = certificate().cert, timeout = 10 }
  for k, v in pairs(extra or {}) do opts[k] = v end
  return Mailer.use_smtp(opts)
end

local function letter()
  return Mailer.message():from("shop@x.test", "Shop"):to({ "bo@x.test", "cy@x.test" }):bcc("dee@x.test")
    :subject("Grüße"):text("one\n.\n..two\nend")
end

for _, case in ipairs({ { "ssl", "ssl" }, { "tls", "starttls" } }) do
  T.test("SMTP encryption = '" .. case[1] .. "' delivers over TLS with the login", function()
    with_server(case[2], function(s)
      smtp(s, { encryption = case[1], helo = "app.x.test" })
      T.ok(Mailer.send(letter()).ok)
      local got = s.mails()
      T.eq(#got, 1)
      T.eq(got[1].secure, true)
      T.ok(got[1].auth == "plain" or got[1].auth == "login", "signed in")
      T.eq(got[1].ehlo, "app.x.test")
      T.eq(got[1].from, "<shop@x.test>")
      T.eq(table.concat(got[1].to, " "), "<bo@x.test> <cy@x.test> <dee@x.test>")
      T.ok(not got[1].raw:find("dee@x.test", 1, true), "bcc stays secret")
      T.ok(not got[1].raw:find("[^\r]\n"), "CRLF line ends")
      smtp(s, { encryption = case[1], auth_mode = "login" })
      Mailer.send(letter())
      T.eq(s.mails()[2].auth, "login")
    end)
  end)
end

T.test("SMTP refuses a certificate it can't verify, and one for another host", function()
  with_server("ssl", function(s)
    smtp(s, { encryption = "ssl" }).ca_file = nil
    T.contains(T.err(function() Mailer.send(letter()) end), "certificate")
    smtp(s, { encryption = "ssl", host = "127.0.0.1" })
    T.err(function() Mailer.send(letter()) end, "SMTP: ")
    T.eq(#s.mails(), 0)
  end)
end)

T.test("SMTP never falls back to plain text", function()
  with_server("plain", function(s)
    smtp(s, { encryption = "tls" })
    T.err(function() Mailer.send(letter()) end, "STARTTLS")
    T.eq(#s.mails(), 0)
  end)
end)

T.test("SMTP failures say why, without the password", function()
  with_server("ssl", function(s)
    smtp(s, { encryption = "ssl", password = "wrong-Pa.ss%" })
    local err = T.err(function() Mailer.send(letter()) end, "refused the user name or password")
    T.ok(not tostring(err):find("wrong", 1, true), tostring(err))
    smtp(s, { encryption = "ssl" })
    T.contains(T.err(function() Mailer.send(Mailer.message():from("a@x.test"):to("gone@x.test"):text("x")) end), "550")
    T.eq(#s.mails(), 0)
  end)
end)

T.test("SMTP keeps the password out of the process list and leaves no files", function()
  with_server("ssl", function(s)
    local seen
    local real = ChildProcess.run
    smtp(s, { encryption = "ssl" })
    ChildProcess.run = function(argv, opts)
      local cfg = argv[#argv]
      T.eq(fs.stat(cfg).mode % 512, 384, "0600")
      seen = { argv = table.concat(argv, " "), dir = fs.dirname(cfg), cfg = fs.read_file(cfg) }
      return real(argv, opts)
    end
    local ok, err = pcall(Mailer.send, letter())
    ChildProcess.run = real
    T.ok(ok, tostring(err))
    T.contains(seen.cfg, "user = ")
    T.ok(not seen.argv:find(PASS, 1, true) and not seen.argv:find("ann", 1, true), "the login")
    T.ok(not seen.argv:find("x.test", 1, true), "addresses")
    T.ok(not fs.exists(seen.dir), "temp files are gone")
  end)
end)

T.test("SMTP encryption defaults: TLS to other hosts, plain to this one", function()
  local function enc(o) local t = Mailer.use_smtp(o); return t.encryption .. ":" .. t.port end
  T.eq(enc({ host = "smtp.x.test" }), "tls:587")
  T.eq(enc({ host = "smtp.x.test", port = 465 }), "ssl:465")
  T.eq(enc({ host = "smtp.x.test", port = "2525" }), "tls:2525")
  T.eq(enc({}), "none:25")
  T.eq(enc({ require_tls = true }), "tls:587")
  T.err(function() enc({ encryption = "yes" }) end, "encryption is")
  T.err(function() enc({ encryption = "none", require_tls = true }) end, "contradict")
  Mailer.use_smtp({ host = "smtp.x.test", encryption = "none", username = "a", password = "b" })
  T.err(function() Mailer.send(letter()) end, "refusing to send AUTH")
  Mailer.reset()
end)

T.test("SMTP over TLS works from the queue", function()
  with_server("starttls", function(s)
    Lyn.Db.connect("sqlite::memory:")
    Mailer.use_smtp({ host = "localhost", port = s.port, encryption = "tls", username = "ann", password = PASS, ca_file = certificate().cert })
    Mailer.ensure_queue_handler()
    Mailer.queue(letter())
    local ran = Lyn.Queue.work({ queue = "default" })
    if #ran == 0 then ran = Lyn.Queue.work({ queue = "mail" }) end
    T.eq(ran[1].status, "completed", tostring(ran[1].error))
    T.eq(#s.mails()[1].to, 3)
  end)
  fs.rm_rf(certificate().dir)
end)
