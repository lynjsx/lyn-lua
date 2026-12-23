# Mail & Notifications (`lyn.mail`)

Every real application eventually needs to send emails — welcome messages, password resets, weekly digests, or order receipts. Lyn Lua includes a zero-dependency **RFC 5322 MIME Mailer** (`lyn.mail.mailer`, `lyn.mail.message`, `lyn.mail.transports`) that prevents email header injection, encodes UTF-8 names and subjects per RFC 2047, renders your own `.lynl` UI components directly into HTML emails (with automatic plain-text fallback), delivers over SMTP or modern HTTP APIs (Resend, Postmark, Mailgun), supports durable background sending via `Mailer.queue()`, and ships an in-memory `Mailer.fake()` driver for tests.

## What You Will Learn

- How to configure mail transports (`log`, `resend`, `postmark`, `mailgun`, `smtp`, `array`).
- How to compose MIME messages with `from`, `to`, `cc`, `bcc`, `reply_to`, `subject`, `text`, `html`, `attach`, and custom headers.
- How to render `.lynl` components directly into HTML emails with `msg:component(name, props)`.
- How to offload email delivery to the background queue with `Mailer.queue(msg)` so web requests stay fast.
- How to test email sending cleanly with `Mailer.fake()` and `Mailer.assert_sent()`.

## Step 1: Configure a Transport in `app/boot.lua`

By default, `Mailer` uses `LogTransport` so development never accidentally emails real users! In `app/boot.lua`, choose the transport based on environment variables:

```lua
-- app/boot.lua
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
      host = Env.require("SMTP_HOST"),
      encryption = "tls", -- STARTTLS on port 587; "ssl" for port 465
      username = Env.get("SMTP_USER"),
      password = Env.get("SMTP_PASS"),
    })
  else
    Mailer.use_log({ path = fs.join(project.root, "storage", "logs", "mail.log") })
  end
end
```

### Encrypting SMTP (TLS and STARTTLS)

```lua
Mailer.use_smtp({ host = "smtp.example.com", encryption = "tls", username = user, password = pass }) -- STARTTLS, port 587
Mailer.use_smtp({ host = "smtp.example.com", encryption = "ssl", username = user, password = pass }) -- TLS at once, port 465
Mailer.use_smtp({ host = "127.0.0.1" })                                                              -- a relay on this machine, port 25
```

Mail goes out through `curl`, as Lyn's other outside calls do. The server's certificate and host name are always checked, a server that offers no encryption is refused, and the password never shows up in the process list.

| Option | Default | Meaning |
| --- | --- | --- |
| `host`, `port` | `127.0.0.1`, by encryption | 587 for `"tls"`, 465 for `"ssl"`, 25 for `"none"` |
| `encryption` | `"tls"`; `"ssl"` on port 465; `"none"` to this machine | `"tls"` is STARTTLS and required: there is no silent fallback to plain text |
| `username`, `password` | none | Sent only encrypted, or to this machine |
| `auth_mode` | what the server offers | `"plain"` or `"login"` |
| `ca_file` | the system's | A PEM file with your own certificate authority |
| `helo` | `localhost` | The name this server gives itself |
| `timeout` | `30` | Seconds for one mail |
| `require_tls` | `false` | Also encrypt to this machine |
| `allow_insecure_auth` | `false` | Allow `encryption = "none"` with a password to another host (a network you trust) |

`:header("Cc", "ann@example.com, Bob <bob@example.com>")` is the same as `:cc()`: `To`, `Cc`, `Bcc`, `Reply-To`, `From` and `Subject` given as headers go to their methods, so a `Bcc` is delivered and never shown.

The HTTP providers (`use_resend`, `use_postmark`, `use_mailgun`) send `to`, `subject` and the bodies; they ignore `cc`, `bcc` and attachments. SMTP sends all of them.

**Your own connection.** Under OpenResty, where waiting for `curl` blocks the worker, queue the mail (`Mailer.queue`) or pass `stream_factory = function(host, port) ... end`. It returns a table with `read_line()`, `write(data)`, optionally `close()`, `tls = true` when it is already encrypted, and `starttls()`, which must do the handshake **and verify the certificate** and return `true`.

### Transport Reference

| Helper | Underlying Transport | Best For |
| --- | --- | --- |
| `Mailer.use_log({ path = ... })` | `LogTransport` | Local development (writes full RFC 5322 MIME to a log file or callback `logger = fn`) |
| `Mailer.use_resend(api_key, opts)` | `HttpApiTransport("resend")` | Production transactional email via `https://api.resend.com/emails` |
| `Mailer.use_postmark(api_key, opts)` | `HttpApiTransport("postmark")` | Production transactional email via `https://api.postmarkapp.com/email` |
| `Mailer.use_mailgun(api_key, domain, opts)` | `HttpApiTransport("mailgun")` | Production email via `https://api.mailgun.net/v3/<domain>/messages` |
| `Mailer.use_smtp(opts)` | `SmtpTransport` | Standard SMTP servers with TLS (port 465) or STARTTLS (port 587) |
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
    :component("ui.emails.WelcomeEmail.WelcomeEmail", {
      name = user.name,
      workspaceName = "SprintFlow",
      loginUrl = env("APP_URL", "http://127.0.0.1:8080") .. "/login",
    })
  return Mailer.queue(msg)
end
```

## Step 4: Queue Emails for Fast Web Responses (`Mailer.queue`)

Sending email synchronously over HTTP/SMTP during a signup request adds 300-800ms of latency and fails the user's signup if the email provider has a temporary hiccup. Instead, call `Mailer.queue(msg, opts)`:

- `Mailer.queue(msg)` automatically registers the `"lyn.mail.send"` handler on `lyn.queue.queue`, serializes the message (including Base64 attachments) via `msg:to_table()`, and dispatches a durable SQLite job.
- Your HTTP response returns in ~2ms, while `./bin/lynlua queue:work` delivers the email reliably with automatic exponential-backoff retries!

`lynlua queue:work` has the `"lyn.mail.send"` handler by itself. A worker of your own that calls `Queue.work()` needs `Mailer.ensure_queue_handler()` first.

## Security: Email Header Injection Protection

`lyn.mail.message` runs `assert_safe_header()` on every `from`, `to`, `cc`, `bcc`, `reply_to`, `subject`, `filename`, `content_type`, and custom `:header(k, v)` value. If an attacker tries to inject `\r`, `\n`, or NUL (`\0`) characters (for example sneaking `\r\nBcc: victim@evil.com` into a contact-form subject), `Message` immediately throws an error before anything touches the wire.

Each address is one mailbox (`a@b.c`, or `Name <a@b.c>`): one with a comma, spaces, quotes or a second `@` is refused, so a form field can't add recipients. Display names are quoted where needed. The log transport creates its file readable by your user only, since mails hold reset links.

## Seeing the Mails in Development

[Lyn Studio](studio.md#sent-mail) → **Activity → Sent Mail** shows the last 50 mails that the app sent, or failed to send, with the text and the HTML as it looks, also those of `queue:work`. Nothing is kept in production or in tests.

A transport of your own (`Mailer.use_transport(t)`) is called `custom` there, or what its metatable has as `__name`. It counts as failed when `send` raises, or returns `false`, `nil` and a reason, or `{ ok = false, error = ... }`.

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

- **`No job handler registered for 'lyn.mail.send'`** from a worker of your own: call `Mailer.ensure_queue_handler()` before `Queue.work()`. (`lynlua queue:work` does.)
- **No emails showing up in local dev**: the default transport is `LogTransport`, which sends nothing. See them in Studio under **Activity → Sent Mail**, or configure `Mailer.use_log({ path = "storage/logs/mail.log" })` so you can inspect the full MIME output in your editor.
- **`SMTP: refusing to send AUTH credentials over an unencrypted connection to ...`**: you chose `encryption = "none"`, or your own `stream_factory` gave a plain connection. Use `"tls"` or `"ssl"` ([Encrypting SMTP](#encrypting-smtp-tls-and-starttls)).
- **`SMTP: the server doesn't offer STARTTLS`**: the port speaks TLS from the start (use `encryption = "ssl"`, port 465), or it has no encryption at all.
- **`SMTP: the server's certificate could not be verified`**: a private certificate authority needs `ca_file`; a certificate for another name means `host` isn't the name in it.
- **`Invalid email address ...`**: each address must be one mailbox. Pass several recipients as a list (`:to({ "a@x.com", "b@x.com" })`), not one string with commas.
- **External CSS `<link>` tags disappearing in Gmail**: Email clients strip external stylesheets. Use inline `style="..."` attributes inside `.lynl` email components as shown in `WelcomeEmail` above.

## Try It Yourself

Create `ui/emails/ReceiptEmail.lynl`, send a message using `Mailer.use_log({ path = "storage/logs/mail.log" })`, and open `storage/logs/mail.log` to inspect the generated `multipart/alternative` RFC 5322 MIME output.

## Next Steps

- Lock down login, sessions, OAuth 2.0 PKCE, rate limits, and CORS in [Auth, Sessions, OAuth & Middleware](auth-and-middleware.md).
- Learn how queued emails retry automatically in [Background Job Queue](queue.md).
