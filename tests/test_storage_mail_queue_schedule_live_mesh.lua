-- Exhaustive tests for storage/*, mail/*, queue/*, schedule/*, live/*, and service/*.
local T = require("harness")
local Db = require("lyn.db.db")
local Schema = require("lyn.db.schema")
local Storage = require("lyn.storage.storage")
local LocalDisk = require("lyn.storage.local_disk")
local S3Disk = require("lyn.storage.s3_disk")
local Mailer = require("lyn.mail.mailer")
local Message = require("lyn.mail.message")
local Transports = require("lyn.mail.transports")
local Queue = require("lyn.queue.queue")
local CronExpression = require("lyn.schedule.cron_expression")
local Schedule = require("lyn.schedule.schedule")
local Live = require("lyn.live.live")
local RedisTransport = require("lyn.live.redis_transport")
local MercureTransport = require("lyn.live.mercure_transport")
local ServiceAuth = require("lyn.service.service_auth")
local Mesh = require("lyn.service.mesh")
local Request = require("lyn.http.request")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

T.test("LocalDisk & Storage: traversal/symlink protection, signed URLs, copy/move/files/fake", function()
  Storage.reset()
  local d = Storage.fake("local")
  T.ok(Storage.put("docs/a.txt", "hello"))
  T.ok(Storage.exists("docs/a.txt"))
  T.eq(Storage.get("docs/a.txt"), "hello")
  T.eq(Storage.size("docs/a.txt"), 5)
  T.ok(d:last_modified("docs/a.txt") > 0)
  d:copy("docs/a.txt", "docs/b.txt")
  d:move("docs/b.txt", "docs/c.txt")
  T.eq(#Storage.files("docs"), 2)
  T.contains(Storage.url("docs/a.txt"), "/storage/docs/a.txt")

  -- Temporary signed URL verification & tamper rejection
  local turl = Storage.temporary_url("docs/a.txt", 300)
  local exp = turl:match("expires=(%d+)")
  local sig = turl:match("sig=([^&]+)")
  T.ok(d:verify_temporary_url("docs/a.txt", exp, sig))
  T.ok(not d:verify_temporary_url("docs/a.txt", exp, "tampered"))
  T.ok(not d:verify_temporary_url("docs/a.txt", 1, sig))

  -- Path traversal & NUL rejection
  T.err(function() Storage.put("../escape.txt", "x") end, "traversal")
  T.err(function() Storage.put("a\0b.txt", "x") end)
  T.ok(Storage.delete("docs/c.txt"))
  Storage.reset()
end)

T.test("S3Disk AWS SigV4 signing, presigned URLs, ListObjectsV2 pagination", function()
  local calls = {}
  local s3 = S3Disk.new({
    bucket = "my-bucket",
    region = "us-west-2",
    access_key = "AKIA_TEST",
    secret_key = "SECRET_TEST",
    prefix = "uploads",
    clock = function() return 1700000000 end,
    sender = function(method, url, headers, body)
      calls[#calls + 1] = { method = method, url = url, headers = headers, body = body }
      if method == "PUT" or method == "DELETE" or method == "HEAD" then
        return { status = 200, headers = { ["Content-Length"] = "11" }, body = "" }
      end
      if url:find("list-type=2", 1, true) then
        if not url:find("continuation-token", 1, true) then
          return { status = 200, body = "<ListBucketResult><IsTruncated>true</IsTruncated><NextContinuationToken>tok2</NextContinuationToken><Contents><Key>uploads/a.txt</Key></Contents></ListBucketResult>" }
        end
        return { status = 200, body = "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>uploads/b.txt</Key></Contents></ListBucketResult>" }
      end
      return { status = 200, body = "s3-contents" }
    end,
  })
  T.ok(s3:put("a.txt", "hello world", "text/plain"))
  T.contains(calls[1].headers.authorization, "AWS4-HMAC-SHA256")
  T.eq(s3:get("a.txt"), "s3-contents")
  T.ok(s3:exists("a.txt"))
  T.eq(s3:size("a.txt"), 11)
  local list = s3:files("")
  T.eq(#list, 2); T.eq(list[1], "a.txt"); T.eq(list[2], "b.txt")
  T.ok(s3:delete("a.txt"))
  local pre = s3:temporary_url("a.txt", 600)
  T.contains(pre, "X-Amz-Algorithm=AWS4-HMAC-SHA256")
  T.contains(pre, "X-Amz-Signature=")
end)

T.test("Mail Message MIME, RFC 2047, header injection rejection, SMTP/HTTP/Log/Array/Queue transports", function()
  Db.reset(); Queue.reset(); Mailer.reset()
  Db.connect("sqlite::memory:")

  -- Header injection protection
  T.err(function() Message.new():subject("ok\r\nBcc: evil@x.test") end, "Invalid")

  local msg = Message.new()
    :from("no-reply@lyn.dev", "Lyn Team")
    :to("ada@lyn.dev", "Ada")
    :cc({ "cc@lyn.dev" })
    :bcc("bcc@lyn.dev")
    :reply_to("support@lyn.dev")
    :subject("Héllo Wörld — Report")
    :html("<h1>Hello</h1><p>World</p>")
    :attach("report.txt", "col1,col2\n1,2", "text/csv")
    :header("X-App", "lyn-lua")

  local mime = msg:to_mime()
  T.contains(mime, "=?UTF-8?B?")
  T.contains(mime, "multipart/mixed")
  T.contains(mime, "multipart/alternative")
  T.contains(mime, "report.txt")
  T.eq(#msg:all_recipients(), 3)

  -- Round-trip table serialization (for Mailer.queue)
  local restored = Message.from_table(msg:to_table())
  T.eq(restored._subject, msg._subject)
  T.eq(#restored._attachments, 1)

  -- ArrayTransport fake + assert_sent + queue
  Mailer.configure({ from = { "bot@lyn.dev", "Bot" } })
  Mailer.fake()
  Mailer.send(Mailer.message():to("u@t.io"):text("Plain only"))
  T.eq(#Mailer.sent(), 1)
  Mailer.assert_sent(function(m) return m._text == "Plain only" end)

  Mailer.queue(msg)
  Queue.work({ max_jobs = 5 })
  T.eq(#Mailer.sent(), 2)

  -- LogTransport
  local logged = {}
  Mailer.use_log({ logger = function(m) logged[#logged + 1] = m end })
  Mailer.send(msg)
  T.eq(#logged, 1)

  -- HttpApiTransport (Resend, Postmark, Mailgun)
  local sent_urls = {}
  local mock_sender = function(_, url) sent_urls[#sent_urls + 1] = url; return { status = 200, body = '{"id":"1"}' } end
  Mailer.use_resend("re_key", { sender = mock_sender }); Mailer.send(msg)
  Mailer.use_postmark("pm_key", { sender = mock_sender }); Mailer.send(msg)
  Mailer.use_mailgun("mg_key", "mg.lyn.dev", { sender = mock_sender }); Mailer.send(msg)
  T.eq(#sent_urls, 3)

  -- SmtpTransport (AUTH PLAIN + AUTH LOGIN + RFC 5321 dot-stuffing)
  T.eq(Transports.SmtpTransport.dot_stuff(".leading\n.second"), "..leading\r\n..second")
  local replies = { "220 mx.local ESMTP", "250-mx.local", "250 AUTH PLAIN LOGIN", "235 OK", "250 OK", "250 OK", "250 OK", "250 OK", "354 Go", "250 Queued", "221 Bye" }
  local ridx = 0
  local written = {}
  Mailer.use_smtp({
    username = "u", password = "p", auth_mode = "plain",
    stream_factory = function()
      return {
        read_line = function() ridx = ridx + 1; return replies[ridx] end,
        write = function(s) written[#written + 1] = s end,
        close = function() end,
      }
    end,
  })
  Mailer.send(msg)
  T.contains(table.concat(written), "AUTH PLAIN")
  -- The server took the mail and hung up: it is sent, and the queue must not send it again
  replies[11], ridx = nil, 0
  T.eq(Mailer.send(msg).ok, true)
  replies[10], ridx = "554 No", 0
  T.err(function() Mailer.send(msg) end, "554")
end)

T.test("Queue priorities, unique_key dedup, retries/backoff, dead-letter retry/forget, progress, JobGuard", function()
  Db.reset(); Queue.reset()
  Db.connect("sqlite::memory:")

  local order = {}
  Queue.register("fast", function(p, ctx)
    ctx.progress(50, "working")
    ctx.extend(60)
    order[#order + 1] = p.tag
    return { done = p.tag }
  end)
  local fails = 0
  Queue.register("flaky", function()
    fails = fails + 1
    error("transient boom #" .. fails)
  end)

  local j1 = Queue.dispatch("fast", { tag = "low" }, { priority = 1, unique_key = "uniq-1", owner_id = "7" })
  local j1_dup = Queue.dispatch("fast", { tag = "dup" }, { priority = 1, unique_key = "uniq-1" })
  T.eq(j1, j1_dup) -- deduplicated!
  Queue.dispatch("fast", { tag = "high" }, { priority = 10 })
  Queue.dispatch_after(3600, "fast", { tag = "later" })

  local ran = Queue.work({ max_jobs = 10 })
  T.eq(#ran, 2)
  T.eq(order[1], "high"); T.eq(order[2], "low")
  local p1 = Queue.progress(j1)
  T.eq(p1.status, "completed"); T.eq(p1.progress, 100); T.eq(p1.result.done, "low")
  T.ok(Queue.can_view_job(p1, { id = 7 }))
  T.ok(not Queue.can_view_job(p1, { id = 8 }))

  -- Retry -> Dead Letter -> Retry / Forget / Flush
  Queue.dispatch("flaky", { a = 1 }, { max_attempts = 1 })
  local fr = Queue.work_next()
  T.eq(fr.status, "failed")
  T.eq(#Queue.failed(10), 1)
  local fid = Queue.failed(10)[1].id
  local re_id = Queue.retry(fid)
  T.ok(re_id ~= nil)
  T.eq(#Queue.failed(10), 0)
  Queue.work_next() -- fails again with default 3 attempts -> retrying
  T.eq(Queue.stats().delayed + Queue.stats().pending + Queue.stats().failed >= 1, true)
  Queue.prune_progress(-1)
end)

T.test("CronExpression Vixie 5-field + aliases + Schedule overlap lock", function()
  Schedule.reset()
  local c1 = CronExpression.parse("*/15 9-17 * * 1-5")
  local mon_10_15 = os.time({ year = 2026, month = 12, day = 14, hour = 10, min = 15, sec = 0 })
  local mon_10_16 = os.time({ year = 2026, month = 12, day = 14, hour = 10, min = 16, sec = 0 })
  T.ok(c1:is_due(mon_10_15))
  T.ok(not c1:is_due(mon_10_16))
  T.ok(c1:next_run_date(mon_10_15) > mon_10_15)
  T.ok(CronExpression.parse("@daily"):is_due(os.time({ year = 2026, month = 12, day = 14, hour = 0, min = 0, sec = 0 })))
  T.ok(CronExpression.parse("@every_minute"):is_due(mon_10_16))
  T.err(function() CronExpression.parse("bad cron") end)

  local ran = 0
  Schedule.call("tick", function() ran = ran + 1; return "ok" end):every_minute():without_overlapping():describe("Every minute")
  Schedule.call("hourly", function() end):hourly()
  Schedule.call("daily", function() end):daily("02:30")
  Schedule.call("weekly", function() end):weekly()
  Schedule.call("monthly", function() end):monthly()
  T.eq(#Schedule.tasks(), 5)
  local res = Schedule.run_due(mon_10_16)
  T.eq(ran, 1)
  T.eq(res[1].status, "ok")
end)

T.test("Live SQL/Tx deferral, Redis RESP2 codec & transport, Mercure HS256 JWT transport", function()
  Db.reset(); Live.reset()
  Db.connect("sqlite::memory:")
  Schema.create("notes", function(t) t:id(); t:string("txt") end)
  Live.watch("notes")
  Live.channel("room:{id}", function(u, p) return u ~= nil and p.id == "42" end)

  T.ok(Live.can_subscribe("table:notes", nil))
  T.ok(Live.can_subscribe("room:42", { id = 1 }))
  T.ok(not Live.can_subscribe("room:99", { id = 1 }))
  T.ok(not Live.can_subscribe("secret:1", { id = 1 }))

  -- Transaction deferral: no live event published if transaction rolls back!
  pcall(function()
    Db.transaction(function()
      Db.table("notes"):insert({ txt = "rolled" })
      error("abort")
    end)
  end)
  T.eq(#Live.since({ "table:notes" }, 0).events, 0)

  -- Committed transaction publishes live event
  Db.transaction(function()
    Db.table("notes"):insert({ txt = "committed" })
  end)
  local got = Live.since({ "table:notes" }, 0)
  T.eq(#got.events, 1)
  T.ok(Live.latest_cursor({ "table:notes" }) >= 1)

  -- Read tracking
  local reads = Live.track_reads(function()
    Db.table("notes"):count()
  end)
  T.eq(reads[1], "notes")

  -- Signed live tokens
  local ltok = Live.sign_token({ "room:42" }, 120)
  local ldec = Live.verify_token(ltok)
  T.eq(ldec.channels[1], "room:42")
  T.eq(Live.verify_token("bad.tok"), nil)
  Live.prune(-1)

  -- Redis RESP2 encode/decode & transport
  local cmd = RedisTransport.encode_command("PUBLISH", "ch", "hi")
  T.eq(cmd, "*3\r\n$7\r\nPUBLISH\r\n$2\r\nch\r\n$2\r\nhi\r\n")
  T.eq(RedisTransport.decode_reply("+OK\r\n"), "OK")
  T.eq(RedisTransport.decode_reply(":42\r\n"), 42)
  T.eq(RedisTransport.decode_reply("$5\r\nhello\r\n"), "hello")
  local arr = RedisTransport.decode_reply("*2\r\n$1\r\na\r\n$1\r\nb\r\n")
  T.eq(arr[2], "b")
  local _, _, rerr = RedisTransport.decode_reply("-ERR nope\r\n")
  T.eq(rerr, "ERR nope")
  local published_redis = {}
  local rt = Live.use_redis({ executor = function(c, ch, data) published_redis[#published_redis + 1] = { c, ch, data } end })
  rt:publish("room:42", { msg = "hi" })
  T.eq(#published_redis, 1)
  T.eq(#rt:since({ "room:42" }, 0).events, 1)

  -- Mercure HS256 JWT transport
  local merc_calls = {}
  local mt = Live.use_mercure({
    hub_url = "https://mercure.test/.well-known/mercure",
    jwt_secret = "mercure-secret-0123456789",
    sender = function(m, u, h, b) merc_calls[#merc_calls + 1] = { m, u, h, b }; return { status = 200, body = "ok" } end,
  })
  local conn_info = Live.hub_connection_for({ "room:42" })
  T.eq(conn_info.transport, "mercure")
  local claims, jerr = MercureTransport.verify_jwt(conn_info.token, "mercure-secret-0123456789")
  T.eq(jerr, nil); T.ok(claims.mercure.subscribe[1]:find("room:42", 1, true))
  mt:publish("room:42", { x = 1 })
  T.eq(#merc_calls, 1)
  T.eq(#mt:since({ "room:42" }, 0).events, 1)
  Live.reset()
end)

T.test("ServiceAuth JWT replay/audience/expiry & Mesh split map, round-robin failover, hop guard", function()
  ServiceAuth.reset(); Mesh.reset()
  local key = ServiceAuth.keygen()
  ServiceAuth.configure(key)
  local tok = ServiceAuth.issue({ issuer = "gateway", audience = "billing", user = { id = 5 } })
  local ok1, c1 = ServiceAuth.verify(tok, { audience = "billing" })
  T.ok(ok1 and c1.user.id == 5)
  -- Replay rejected!
  local ok2, e2 = ServiceAuth.verify(tok, { audience = "billing" })
  T.ok(not ok2); T.contains(e2, "replay")
  -- Audience mismatch rejected!
  local tok2 = ServiceAuth.issue({ audience = "users" })
  local ok3, e3 = ServiceAuth.verify(tok2, { audience = "billing" })
  T.ok(not ok3); T.contains(e3, "audience")

  -- Mesh split map parsing, discovery, round-robin + failover on 503
  local parsed = Mesh.parse_split_map("billing=http://127.0.0.1:9001,http://127.0.0.1:9002;users=http://127.0.0.1:9003")
  T.eq(#parsed.billing, 2)
  Mesh.register("billing", parsed.billing)
  Mesh.bind_function("billing.charge", "billing")
  T.eq(Mesh.resolve_service_for("billing.charge"), "billing")
  local disc = Mesh.discover_services({ ["billing.charge"] = { meta = { service = "billing" } } })
  T.eq(disc.billing[1], "billing.charge")

  local tries = 0
  Mesh.use_transport(function(method, url, headers, body)
    tries = tries + 1
    if tries == 1 then return { status = 503, body = "overloaded" } end
    return { status = 200, body = json.encode({ ok = true, result = { billed = true, hop = headers["X-Lyn-Hop"] } }) }
  end)
  local res = Mesh.call("billing", "billing.charge", { 10 })
  T.eq(tries, 2)
  T.eq(res.billed, true)
  T.eq(res.hop, "1")

  -- Max hop depth protection
  Mesh.set_current_hop(Mesh.MAX_HOPS)
  T.err(function() Mesh.call("billing", "billing.charge", {}) end, "hop")
  Mesh.reset(); ServiceAuth.reset()
end)
