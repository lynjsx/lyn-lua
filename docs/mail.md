# Mail & Notifications (`lyn.mail`)

Every real application eventually needs to send emails — welcome messages, password resets, weekly digests, or order receipts. Lyn Lua includes a zero-dependency **RFC 5322 MIME Mailer** (`lyn.mail.mailer`, `lyn.mail.message`, `lyn.mail.transports`) that prevents email header injection, encodes UTF-8 names and subjects per RFC 2047, renders your own `.lynl` UI components directly into HTML emails (with automatic plain-text fallback), delivers over SMTP or modern HTTP APIs (Resend, Postmark, Mailgun), supports durable background sending via `Mailer.queue()`, and ships an in-memory `Mailer.fake()` driver for tests.

## What You Will Learn

- How to configure mail transports (`log`, `resend`, `postmark`, `mailgun`, `smtp`, `array`).
- How to compose MIME messages with `from`, `to`, `cc`, `bcc`, `reply_to`, `subject`, `text`, `html`, `attach`, and custom headers.
- How to render `.lynl` components directly into HTML emails with `msg:component(name, props)`.
- How to offload email delivery to the background queue with `Mailer.queue(msg)` so web requests stay fast.
- How to test email sending cleanly with `Mailer.fake()` and `Mailer.assert_sent()`.

## Step 1: Configure a Transport in `bootstrap.lua`

By default, `Mailer` uses `LogTransport` so development never accidentally emails real users! In `bootstrap.lua`, choose the transport based on environment variables:

```lua
-- bootstrap.lua
local Mailer = require("lyn.mail.mailer")
local Env = require("lyn.config.env")
local fs = require("lyn.util.fs")

return function(project)
  -- .env is already loaded: Lyn reads it before App.new's checks and before this file runs
  Mailer.configure({
    from = { email = Env.get("MAIL_FROM", "noreply@example.com"), name = "SprintFlow" },
  })

  local driver = Env.get("MAIL_DRIVER", "log")
  if driver == "resend" then
    Mailer.use_resend(Env.require("RESEND_API_KEY"))
  elseif driver == "postmark" then
    Mailer.use_postmark(Env.require("POSTMARK_TOKEN"))
  elseif driver == "mailgun" then
    Mailer.use_mailgun(Env.require("MAILGUN_API_KEY"), Env.require("MAILGUN_DOMAIN"))
  elseif driver == "smtp" then
    Mailer.use_smtp({
      host = Env.get("SMTP_HOST", "127.0.0.1"),
      port = tonumber(Env.get("SMTP_PORT", 587)),
      username = Env.get("SMTP_USER"),
      password = Env.get("SMTP_PASS"),
      auth_mode = "plain", -- "plain" or "login"
      stream_factory = my_tcp_stream_factory, -- with tls = true, or starttls() that verifies the certificate
      require_tls = true,                     -- refuse to send over an unencrypted connection
    })
  else
    Mailer.use_log({ path = fs.join(project.root, "storage", "logs", "mail.log") })
  end
end
```

### Encrypting SMTP (TLS and STARTTLS)

**Why it matters:** SMTP `AUTH PLAIN` sends your username and password as base64, which anyone on the network path can read. So Lyn Lua refuses to send credentials over an unencrypted connection to any host other than `localhost` / `127.0.0.1` / `::1`.

Lyn Lua has no TLS library of its own (zero dependencies), so **your `stream_factory` provides the connection**. It returns a table with these fields:

| Field | Required | Meaning |
| --- | --- | --- |
| `read_line()` | yes | The next reply line from the server (`nil` when the connection closed) |
| `write(data)` | yes | Send bytes |
| `close()` | no | Close the connection |
| `tls = true` | no | The connection is already encrypted (SMTPS on port 465, or an OpenResty cosocket after `sslhandshake` with `verify = true`) |
| `starttls()` | no | Upgrade a plain connection in place: do the TLS handshake **and verify the certificate**, return `true` on success |

What `SmtpTransport` does with it:

1. If the stream isn't encrypted, the server offers `STARTTLS` and the stream has `starttls()`, it upgrades automatically (and fails if `starttls()` doesn't return `true`).
2. If the connection is still unencrypted and `require_tls = true`, it stops: `SMTP: the connection to ... is not encrypted (require_tls)`.
3. If it would send `AUTH` unencrypted to a non-loopback host, it stops: `SMTP: refusing to send AUTH credentials over an unencrypted connection to ...`, unless you set `allow_insecure_auth = true` (only for a relay on a network you trust).

| Option | Default | Meaning |
| --- | --- | --- |
| `require_tls` | `false` | Refuse to send anything over an unencrypted connection |
| `allow_insecure_auth` | `false` | Allow `AUTH` without encryption to a non-loopback host |

If you have no TLS stream, the simplest secure choices are an HTTP provider (`Mailer.use_resend`, `use_postmark`, `use_mailgun` talk HTTPS through `curl`) or a local relay (Postfix on `127.0.0.1`) that does TLS for you. The HTTP providers send `to`, `subject` and the bodies; they ignore `cc`, `bcc` and attachments.

### Transport Reference

| Helper | Underlying Transport | Best For |
| --- | --- | --- |
| `Mailer.use_log({ path = ... })` | `LogTransport` | Local development (writes full RFC 5322 MIME to a log file or callback `logger = fn`) |
| `Mailer.use_resend(api_key, opts)` | `HttpApiTransport("resend")` | Production transactional email via `https://api.resend.com/emails` |
| `Mailer.use_postmark(api_key, opts)` | `HttpApiTransport("postmark")` | Production transactional email via `https://api.postmarkapp.com/email` |
| `Mailer.use_mailgun(api_key, domain, opts)` | `HttpApiTransport("mailgun")` | Production email via `https://api.mailgun.net/v3/<domain>/messages` |
| `Mailer.use_smtp(opts)` | `SmtpTransport` | Standard SMTP servers (supports `EHLO`, `AUTH PLAIN`, `AUTH LOGIN`, RFC 5321 dot-stuffing, injectable `stream_factory`) |
| `Mailer.fake()` | `ArrayTransport` | Automated unit & integration tests (captures messages in memory) |

## Step 2: Compose & Send Messages

`Mailer.message()` returns a fluent `Message` pre-filled with your default `from` address:

```lua
local Mailer = require("lyn.mail.mailer")

local msg = Mailer.message()
  :to("ada@example.com", "Ada Lovelace")
  :cc({ "grace@example.com", { email = "linus@example.com", name = "Linus" } })
  :reply_to("support@example.com", "Support Team")
  :subject("Welcome to SprintFlow!")
  :html("<h1>Welcome, Ada!</h1><p>Your workspace is ready.</p>")
  :attach("getting-started.txt", "Step 1: Create your first sprint.\n", "text/plain")
  :header("X-Workspace-ID", "ws_14")

Mailer.send(msg)
```

Notice two helpful details built into `lyn.mail.message`:
1. **Automatic plain-text fallback**: Calling `:html(...)` without `:text(...)` automatically strips HTML tags and decodes entities to generate a clean `text/plain` alternative inside a `multipart/alternative` MIME body!
2. **Automatic Base64 chunking & UTF-8 headers**: Bodies are base64-encoded in 76-character RFC 5322 lines, and non-ASCII display names or subjects are automatically encoded as `=?UTF-8?B?...?=` (RFC 2047).

## Step 3: Render `.lynl` Components as HTML Emails

Instead of concatenating ugly HTML strings in Lua, design your email templates as normal capitalized `.lynl` components!

```lua
-- ui/emails/WelcomeEmail.lynl
function WelcomeEmail(name, workspaceName, loginUrl)
  return (
    <div style="font-family:system-ui,sans-serif;max-width:560px;margin:0 auto;padding:24px;color:#1e293b">
      <h1 style="color:#4f5b93">Welcome to {workspaceName}, {name}!</h1>
      <p>Your account is ready. Click below to open your workspace:</p>
      <p>
        <a href={loginUrl} style="display:inline-block;background:#4f5b93;color:#ffffff;padding:10px 18px;border-radius:6px;text-decoration:none">
          Open Workspace
        </a>
      </p>
      <p style="font-size:12px;color:#64748b">If you did not request this email, you can safely ignore it.</p>
    </div>
  )
end
```

Render it directly into a `Message` with `:component(component_name, props)`:

```lua
local Mailer = require("lyn.mail.mailer")

function send_welcome_email(user)
  local msg = Mailer.message()
    :to(user.email, user.name)
    :subject("Welcome to SprintFlow")
    :component("ui.emails.WelcomeEmail", {
      name = user.name,
      workspaceName = "SprintFlow",
      loginUrl = env("APP_URL", "http://127.0.0.1:8000") .. "/login",
    })
  return Mailer.queue(msg)
end
```

## Step 4: Queue Emails for Fast Web Responses (`Mailer.queue`)

Sending email synchronously over HTTP/SMTP during a signup request adds 300-800ms of latency and fails the user's signup if the email provider has a temporary hiccup. Instead, call `Mailer.queue(msg, opts)`:

- `Mailer.queue(msg)` automatically registers the `"lyn.mail.send"` handler on `lyn.queue.queue`, serializes the message (including Base64 attachments) via `msg:to_table()`, and dispatches a durable SQLite job.
- Your HTTP response returns in ~2ms, while `./bin/lynlua queue:work` delivers the email reliably with automatic exponential-backoff retries!

Remember to call `Mailer.ensure_queue_handler()` in `bootstrap.lua` so standalone `queue:work` worker processes always have the `"lyn.mail.send"` handler registered before processing jobs.

## Security: Email Header Injection Protection

`lyn.mail.message` runs `assert_safe_header()` on every `from`, `to`, `cc`, `bcc`, `reply_to`, `subject`, `filename`, `content_type`, and custom `:header(k, v)` value. If an attacker tries to inject `\r`, `\n`, or NUL (`\0`) characters (for example sneaking `\r\nBcc: victim@evil.com` into a contact-form subject), `Message` immediately throws an error before anything touches the wire.

Each address is one mailbox (`a@b.c`, or `Name <a@b.c>`): one with a comma, spaces, quotes or a second `@` is refused, so a form field can't add recipients. Display names are quoted where needed. The log transport creates its file readable by your user only, since mails hold reset links.

## Testing Email Sending (`Mailer.fake()`)

In tests, call `Mailer.fake()` to swap in `ArrayTransport` and verify sent emails with `Mailer.sent()` or `Mailer.assert_sent(predicate)`:

```lua
local Mailer = require("lyn.mail.mailer")

Mailer.fake()
-- ... trigger signup endpoint or RPC ...

local sent = Mailer.assert_sent(function(m)
  return m._subject == "Welcome to SprintFlow"
    and m._to[1] and m._to[1].email == "ada@example.com"
end)
assert(sent._html:find("Ada", 1, true))

Mailer.reset()
```

## Common Mistakes & Troubleshooting

- **`No job handler registered for 'lyn.mail.send'` in `queue:work`**: Call `Mailer.ensure_queue_handler()` inside `bootstrap.lua` so worker CLI processes register the mail job handler even if they did not call `Mailer.queue()` themselves.
- **No emails showing up in local dev**: Remember the default transport is `LogTransport`! Configure `Mailer.use_log({ path = "storage/logs/mail.log" })` so you can inspect the full MIME output in your editor.
- **`SMTP: refusing to send AUTH credentials over an unencrypted connection to ...`**: your stream is plain TCP and the server didn't offer STARTTLS, or your stream has no `starttls()`. See [Encrypting SMTP](#encrypting-smtp-tls-and-starttls): use a TLS stream, an HTTP provider, or a local relay.
- **`Invalid email address ...`**: each address must be one mailbox. Pass several recipients as a list (`:to({ "a@x.com", "b@x.com" })`), not one string with commas.
- **External CSS `<link>` tags disappearing in Gmail**: Email clients strip external stylesheets. Use inline `style="..."` attributes inside `.lynl` email components as shown in `WelcomeEmail` above.

## Try It Yourself

Create `ui/emails/ReceiptEmail.lynl`, send a message using `Mailer.use_log({ path = "storage/logs/mail.log" })`, and open `storage/logs/mail.log` to inspect the generated `multipart/alternative` RFC 5322 MIME output.

## Next Steps

- Lock down login, sessions, OAuth 2.0 PKCE, rate limits, and CORS in [Auth, Sessions, OAuth & Middleware](auth-and-middleware.md).
- Learn how queued emails retry automatically in [Background Job Queue](queue.md).
