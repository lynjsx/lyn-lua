# Upgrading an Existing App (Security Hardening)

Lyn Lua went through two rounds of security hardening, and a third set of follow-ups. All of them tightened defaults: things that used to be allowed quietly
are now refused, raise an error, or need one line of configuration. Most apps need only the four steps in Step 1;
everything else applies only if you use that feature. This page lists every change, grouped by who it affects, and
links each one to the guide that explains it.

## What You Will Learn

- Which changes affect every app, and the four things to do before you deploy.
- Which changes affect apps behind a proxy, JSON APIs, mail, storage, the mesh, tests and so on.
- What each new error means and how to fix it (see [Troubleshooting](#common-mistakes--troubleshooting) at the end).

## Mental Model: Secure by Default, Open on Purpose

Before the hardening, many protections were opt-in: a redirect could go anywhere, any site could post to your
endpoints, a misspelled guard was skipped. Now the safe choice is the default, and the unsafe one needs a word from you
that says "I mean it": `redirect_external(...)` instead of `redirect(...)`, `-- @csrf(false)` on a public webhook,
`allow_private = true` for an internal service, `allow_insecure_auth = true` for a trusted mail relay. When something
stops working after the upgrade, the fix is usually one of those words, not a workaround.

The **Since** column says when a change arrived:

- **v0.1.0**: the first hardening round (`H-01` to `H-35`), released in v0.1.0.
- **v0.3.0**: the second round (`H-36` to `H-53`) and its follow-ups (round 3), released in v0.3.0.
- **v0.4.0**: the documentation review's changes.
- **v0.5.0**: reactive `if`s, and conditions the server decides.
- **v0.5.1**: the server relates conditions on state to each other.
- **v0.6.0**: adds the cache, `lynlua test`, `serve --split` and `build --out` (below).
- **v0.9.0**: the Studio, Admin Console and project layout every Lyn port shares (below).
- **v0.10.0**: new apps have a sign-in, pages of `make:crud` ask for one, and commands say what is wrong (below).

---

## Step 1: Before You Deploy (Every App)

1. **Set `APP_KEY`** to at least 32 random bytes in production, or the app refuses to start. Generate it once, store
   it with your other secrets, and give the same value to every server:

   ```bash
   openssl rand -hex 32          # or: ./bin/lynlua service:keygen
   # then, in the project's .env (keep it out of git) ...
   APP_KEY=<the 64 hex characters>
   # ... or in the environment that starts the server (systemd, Docker, your shell):
   export APP_KEY=<the 64 hex characters>
   ```

   `App.new` loads the project's `.env` before it checks the key, so either place works, and so does every other
   setting (`LYN_TRUSTED_PROXIES`, `LYN_ALLOWED_ORIGINS`, `LYN_REDIRECT_HOSTS`, the `LYN_MAX_*` limits, ...). When a
   variable is in both, the real environment wins (see
   [Environment variables](getting-started.md#environment-variables-lyn-reads)).

2. **Run `./bin/lynlua check`** on your app. A guard annotation that could not do anything (misspelled, detached from
   its function, on a layout, ...) is now a compile error that names the line. Each one it reports was **not**
   protecting anything before: fix it before you deploy.
3. **Tell your users they will sign in again** once. Session cookies, API tokens, Live tokens, OAuth state cookies and
   temporary storage URLs signed by older builds no longer verify.
4. **If a reverse proxy or load balancer sits in front of the app**, set `LYN_TRUSTED_PROXIES` (see below). Without it
   every visitor has the proxy's address, so they share one rate-limit budget, and HTTPS isn't detected.

Also install OpenSSL's `libcrypto` on the server if it isn't there (it almost always is on Linux; on macOS:
`brew install openssl@3`), or every password check takes about 5 seconds.

---

## Step 2: Find the Changes That Affect Your App

### Everyone

| Change | Since | What you do |
| --- | --- | --- |
| **`APP_KEY` is required in production** (`LYN_ENV`/`APP_ENV` = `production` or `prod`): `App.new` and every signer raise without an `APP_KEY` (or `LYN_APP_KEY`) of at least 32 bytes. In development a missing key (or one under 16 bytes) still works: Lyn uses one random key per process, so sessions don't survive a restart. | v0.1.0 | Set it as in Step 1. ([Environment variables](getting-started.md#environment-variables-lyn-reads)) |
| **Everything signed before is invalid once.** Each purpose (`session`, `api`, `live`, `oauth-state`, `storage-url`) has its own key derived from `APP_KEY`, and tokens carry their purpose. | v0.1.0 | Users sign in again; re-issue API tokens; regenerate temporary URLs. An OAuth flow in progress during the deploy restarts. ([Token purposes](auth-and-middleware.md#token-purposes)) |
| **Guard annotations that had no effect are compile errors**: misspelled (`-- @atuh`), separated from the function by a blank line or code, above a `local function`, with unknown options, constants (`@auth(ADMIN)`) or text after them. | v0.3.0 | Run `./bin/lynlua check` and fix what it names. ([Where the guard annotations work](auth-and-middleware.md#where-the-guard-annotations-work)) |
| **Lyn loads the project's `.env` itself**, before `App.new` checks `APP_KEY` and reads its options, and before `bootstrap.lua` runs (`lynlua serve`, CLI commands, OpenResty, `--service` nodes, `AppTester`). Variables already set in the environment win; `lyn.json` `"env"` names another file or (`false`) none. So a `LYN_ENV=production` that only lived in `.env` now applies from the start, and with it the `APP_KEY` check. | v0.3.0 | If `.env` sets `LYN_ENV=production`, it must also hold an `APP_KEY` (or the environment must). An `Env.load(...)` line in `bootstrap.lua` can stay or go. ([Environment variables](getting-started.md#environment-variables-lyn-reads)) |
| **Unexpected errors are logged** to stderr when no `error_reporter` is configured (they were dropped). In production, error responses, job errors and the admin console show a general message instead of the error text and file paths. | v0.1.0, v0.4.0 | Watch stderr, or configure an `error_reporter`. |
| **Personal responses aren't cached by others.** A response to a request with a cookie or `Authorization` header, or one that sets a cookie, gets `Cache-Control: private, no-cache` unless the handler sets its own. Static files never set cookies. | v0.3.0 | Nothing, unless you relied on a CDN caching pages for signed-in users. ([Security headers](auth-and-middleware.md#default-security-headers-lynhttpsecurity_headers)) |

### Production Deployment and Apps Behind a Proxy

| Change | Since | What you do |
| --- | --- | --- |
| **Proxy headers count only from trusted proxies.** The client IP is the rightmost `X-Forwarded-For` address that isn't a trusted proxy (it was the leftmost, which the client controls). `X-Forwarded-Proto` is ignored from anyone else, which affects `Secure` cookies and HSTS. | v0.1.0 | Set `trusted_proxies` / `LYN_TRUSTED_PROXIES` to your proxy's IPs or CIDR ranges. An entry that isn't an IP or CIDR raises, and (since v0.4.0) leaves the list in force as it was. ([Running behind a proxy](auth-and-middleware.md#running-behind-a-proxy-trusted_proxies)) |
| **HSTS is opt-in** and is sent only on HTTPS requests (it was sent whenever any client said `X-Forwarded-Proto: https`). | v0.1.0 | `Lyn.App.new(project, { hsts = true })` or `LYN_HSTS=1` once your whole domain is on HTTPS. |
| **New default header `Cross-Origin-Opener-Policy: same-origin`.** | v0.1.0 | If an OAuth or payment popup needs `window.opener`, change it (see [Changing a default header](auth-and-middleware.md#changing-a-default-header)). |
| **The session cookie is `Secure`** in production, with an `https` `APP_URL`, or on an HTTPS request. | v0.1.0 | Serve production over HTTPS. |
| **Request bodies are limited**: 10 MiB for forms and uploads, 1 MiB for JSON (and RPC calls), 1,000 multipart parts. Above that: `413`, and the body isn't parsed. | v0.1.0 | Raise `max_body_bytes` / `max_json_bytes` (or `LYN_MAX_BODY_BYTES` / `LYN_MAX_JSON_BYTES`). Raising the RPC limit (`ServerRegistry.configure({ max_body_bytes = ... })`) above 1 MiB needs `max_json_bytes` raised too. ([Body size limits](endpoints.md#body-size-limits-413)) |
| **The development HTTP server is stricter**: bare LF line endings, duplicate single headers (`Host`, `Content-Length`, ...) and `Transfer-Encoding` are refused; connections (200), live/HMR streams (100, 50 per address) and unsent stream data are capped; slow clients time out. | v0.3.0 | Put a real proxy (nginx, Caddy) or [OpenResty](openresty.md) in front for production traffic. |
| **OpenResty runs one request at a time per worker**, and others wait (`503` after 10 s). | v0.3.0 | Set `worker_processes` for the parallelism you need; don't call `ngx.exit()` in handlers. ([OpenResty](openresty.md#one-request-at-a-time-per-worker)) |
| **Dev tools only answer this machine.** `/_lyn/hmr`, Studio and the admin quick sign-in need a loopback connection with nothing forwarded behind it, and a local host name. | v0.1.0, v0.4.0 | Use an SSH tunnel (`ssh -L 8000:127.0.0.1:8000 devbox`) instead of a LAN IP or public tunnel. ([Studio](studio.md#security-architecture-strictly-development-only)) |

### Pages, Redirects and Static Files

| Change | Since | What you do |
| --- | --- | --- |
| **Redirects stay on your site.** `Response.redirect(url)` and `Page.redirect(url)` send anything that isn't a local path (`https://...`, `//host`, `/\host`, backslashes, control characters) to `/` and log it. | v0.1.0 | Use `Response.redirect_external(url)` / `Page.redirect_external(url)` to leave on purpose, or list the host in `redirect_hosts` / `LYN_REDIRECT_HOSTS`. ([Redirecting from a page](pages.md#redirecting-from-a-page), [endpoints](endpoints.md#redirects)) |
| **`-- @auth(redirect='https://...')` (or `//host`) is a compile error**: it went through `Response.redirect`, so guests were sent to `/`. | v0.3.0 | Point it at a local page (`-- @auth(redirect='/login')`) that calls `Page.redirect_external(url)` if sign-in lives on another site. ([Pages](pages.md)) |
| **Dotfiles in `public/` return `404`** (`/.env`, `/.git/config`), except `/.well-known/`. So do paths with `//` and files reached through a symlink that points outside `public/`. | v0.1.0, v0.4.0 | Move files that must be public out of dot-directories. ([What `public/` serves](getting-started.md#what-public-serves)) |
| **`req.path` has no trailing slash** (`/admin/` is `/admin`), the same as for the router; `req.uri` is unchanged. | v0.3.0 | Middleware that compares `req.path` with a trailing slash must drop it. |
| **With `"navigation": "spa"`, only pages are swapped in**: a link to a download or an uploaded HTML file loads normally, and scripts in the new page need its CSP nonce. | v0.3.0 | Nothing. |

### Endpoints, JSON APIs, CORS and RPC

| Change | Since | What you do |
| --- | --- | --- |
| **CSRF on endpoints.** `POST`, `PUT`, `PATCH` and `DELETE` endpoints refuse a browser request from another site with `403` (`Sec-Fetch-Site`, `Origin` or `Referer` says so), before the function runs. Same-origin pages, the browser runtime, clients without browser headers and Bearer-only requests without cookies aren't affected. | v0.1.0 | For a cross-origin API: list callers in `allowed_origins` / `LYN_ALLOWED_ORIGINS`, send `X-CSRF-Token`, or put `-- @csrf(false)` on a function that checks its own credentials (a webhook signature). ([Cross-site requests](endpoints.md#cross-site-requests)) |
| **CORS mistakes are errors**: unknown options, and `*` (any origin) together with `credentials = true`. `null` never matches, and responses carry `Vary: Origin`. | v0.3.0 | List the exact origins. ([Auth & Middleware](auth-and-middleware.md#middleware-for-every-request-projectuse)) |
| **RPC arguments are checked.** They are coerced to their `-- @param` types (`422` when they don't fit); extra positional or unknown named arguments are a `400` (variadic functions excepted). | v0.1.0 | Send what the function declares. ([How RPC arguments are checked](components.md#how-rpc-arguments-are-checked)) |
| **A `@middleware` that refuses an RPC is heard**: the call fails with its status and its message (the `error` of a JSON response, or plain text), not always `Forbidden`. | v0.3.0 | Nothing, unless a client matched the text `Forbidden`. ([Where the guard annotations work](auth-and-middleware.md#where-the-guard-annotations-work)) |
| **Each `@rate_limit` RPC has its own counter** (they shared one), and `@rate_limit` on routes counts per route and address: `/api/x/` and `/api/x` share one budget, an IPv6 `/64` is one address. | v0.1.0, v0.4.0 | Nothing. ([Rate limiting](auth-and-middleware.md#ratelimiter)) |
| **Cookies are checked.** `Response:with_cookie` raises on a name that isn't a token, a value with `;`, `,`, spaces, quotes or control characters, or an invalid `path`, `same_site` or `max_age`. | v0.1.0, v0.4.0 | Encode values first (for example `crypto.base64url_encode`). |

### Guards, Middleware and Permissions

| Change | Since | What you do |
| --- | --- | --- |
| **An unregistered `-- @middleware('name')` is a `500`** (it was skipped, so the route ran unprotected). | v0.1.0 | Register it with `Attributes.register_middleware` in `bootstrap.lua`. |
| **Guarded components can't be used in reactive markup** (`{open and <Salaries /> or nil}`): their content would be part of the page's JavaScript. | v0.3.0 | Render them outside that expression, or load the data from a guarded server function. |
| **`@auth` and `@rate_limit` on a layout, and guards on the 404 page, are compile errors** (`@middleware` on a layout works again since v0.6.0: it runs for the pages in the folder), and so are guards on a function nobody outside can call. | v0.3.0 | Put them on the pages. ([Where the guard annotations work](auth-and-middleware.md#where-the-guard-annotations-work)) |
| **`Permissions.grant` and `resolve_using` called while handling a request last only for that request** (they gave the permission to every later visitor). | v0.3.0 | Call them in `bootstrap.lua`. ([Admin & RBAC](admin.md#programmatic-rbac-api-appbootlua-seeding)) |
| **Annotation arguments are plain values** (strings, numbers, booleans), finite numbers only. | v0.3.0 | Replace expressions with literal values. |

### Sign-In, Sessions, Passwords and OAuth

| Change | Since | What you do |
| --- | --- | --- |
| **Passwords use PBKDF2 with 600,000 iterations** (was 20,000), through OpenSSL's `libcrypto` when it loads (about 45 ms), else pure Lua (about 5 s, with a warning). Old hashes still verify and are re-hashed at the next successful `Auth.attempt`. Stored hashes claiming more than 5,000,000 iterations are refused. | v0.1.0 | Install `libcrypto` (or point `LYN_LIBCRYPTO` at it). `LYN_PBKDF2_ITERATIONS` still overrides; since v0.4.0 it is read when a password is hashed, so `.env` works for it. ([Password hashing speed](auth-and-middleware.md#password-hashing-speed-libcrypto)) |
| **A password change ends the account's other sessions**; a deleted account's session is a guest (`Auth.id()` is `nil`). Open live streams are re-checked every 15 seconds. | v0.3.0 | Call `Auth.login(user)` after changing the password to keep the current session. |
| **A memory session hands each request a copy**: a table you changed must be stored again. | v0.3.0 | `Session.put("cart", cart)` after changing it. |
| **`Auth.impersonate` raises in production**, and an impersonated session is a guest there. | v0.3.0 | Impersonate in development only. ([Studio](studio.md)) |
| **OAuth state is also kept in the session**: the callback must run in the browser session that started the flow, once. The provider must return an account id. | v0.1.0, v0.4.0 | Call `OAuth.forget_state(res)` on the callback's response. ([Finishing the OAuth callback](auth-and-middleware.md#finishing-the-oauth-callback)) |

### Admin Console

| Change | Since | What you do |
| --- | --- | --- |
| **Access Control needs an administrator**: an admin role, the `admin` ability, `*`, or `admin.rbac` (which can grant only what it holds). | v0.3.0 | Give console operators who manage roles an admin role or `admin.rbac`. ([Admin](admin.md#additional-security-controls-built-into-adminpanel)) |
| **Sign-in is limited per account** (30 in 5 minutes) as well as per address. Quick sign-in needs a local host name and no proxy. | v0.3.0 | Nothing. |
| **A device the account signed in from before has its own limit** (10 in 5 minutes), kept in a signed `lyn_admin_device` cookie for 30 days, so guessing from many addresses can't lock the administrator out of it. | v0.3.0 | Nothing. ([Admin](admin.md)) |
| **The guard set with `ServerRegistry.configure({ guard = ... })` also decides about console calls.** | v0.3.0 | Check that your guard allows the console's functions. |

### Database and Models

| Change | Since | What you do |
| --- | --- | --- |
| **`where(column, value)` always compares for equality**, whatever `value` is (the input `"!="` became an operator). | v0.3.0 | Use three arguments for comparisons (`where("points", ">=", 5)`) and `or_where` for OR. ([Database](database.md#reading-filtering-joining--paginating)) |
| **`fillable` / `guarded` match case-insensitively**: `guarded = { "is_admin" }` also guards `IS_ADMIN`; keys that aren't identifiers are never filled. | v0.1.0 | Nothing. ([How mass assignment is checked](database.md#how-mass-assignment-is-checked)) |
| **A string parameter containing a NUL byte raises**; `where(..., boolean)` accepts only `AND` / `OR`. | v0.1.0 | Strip NUL bytes from input you store. |
| **Transactions started with raw `BEGIN` count**: `after_commit` hooks and `Live.publish` wait for their `COMMIT`. | v0.1.0 | Nothing. ([Transactions started with raw BEGIN](database.md#transactions-started-with-raw-begin)) |
| **A transaction a request leaves open is rolled back** at the end of the request, and reported. | v0.3.0 | Commit what you mean to keep. |
| **`Db.connect` / `Db.reset` clear the "tables ready" flags** of Queue, Live and Permissions, so a fresh database gets its framework tables again. | v0.1.0 | Nothing. |

### Validation and JSON

| Change | Since | What you do |
| --- | --- | --- |
| **A misspelt rule raises** (`Unknown validation rule 'requird' ...`), and so does a `min` / `max` / `between` argument that isn't a number. These are programming errors (`500`), not `422`s. | v0.1.0 | Fix the rule string; a test that runs the rule once catches it. ([When validate() raises](endpoints.md#when-validate-raises-instead-of-returning-422)) |
| **Numbers must be finite and decimal**: `inf`, `nan` and hex (`0x10`) are not numbers for validation rules (`numeric`, `int`, `min`, `max`, ...) or `@param` coercion. Dates, URLs and emails are checked more strictly. | v0.3.0 | Nothing, unless clients sent those forms. |
| **The `regex` rule doesn't match values over 4,096 bytes.** | v0.3.0 | Add a `max` rule that says so to the user. |
| **JSON can't pose as trusted HTML.** A value like `{"is_raw_html": true, "html": "<script>"}` is plain data; only `RawHtml.new(...)` / `html={...}` in your code produce raw HTML. | v0.3.0 | Nothing, unless you built "raw" values by hand: use `RawHtml.new`. |

### Live and Queue

| Change | Since | What you do |
| --- | --- | --- |
| **`job:{id}` channels of jobs without an owner are private** (job ids are easy to guess). | v0.1.0 | Open them with `Queue.job_guard(fn)`. ([Queue](queue.md#security-owner_id--queuejob_guard)) |
| **Table events carry `ctx.columns`** (the filtered column names) instead of `ctx.where` (their values). | v0.1.0 | Read `ctx.columns`. ([What table events contain](live.md#what-table-events-contain)) |
| **`Live.publish` inside a transaction is delivered after `COMMIT`** (dropped on rollback) and returns `{ pending = true, ... }`. | v0.1.0 | Don't read an event id from that return value. ([Publishing inside a transaction](live.md#publishing-inside-a-transaction)) |
| **A channel guard that raises denies**, and open streams are checked again every 15 seconds. | v0.3.0 | Nothing. |
| **Job owners see "Job failed" in production** (unless the handler raised an `RpcError`); the full error is in `_lyn_failed_jobs`. New status `superseded`; a job that kills its worker ends after `max_attempts`. | v0.3.0 | Raise `RpcError` for messages owners should see. ([Queue retries](queue.md#retries-backoff--dead-letter-behavior)) |
| **`_lyn_live_events` is pruned automatically** by `Live.publish`: rows older than a day, and all but the newest 100,000. | v0.3.0 | To keep more (or less), call `Live.retention({ max_age = ..., max_events = ... })` in `bootstrap.lua`; `every = 0` turns it off. ([Live](live.md)) |
| **A retried failed job keeps its owner**, `unique_key`, `priority` and `max_attempts` (it had no owner, or the one who pressed Retry, and default settings). `_lyn_failed_jobs` gets four columns, added on first use. | v0.3.0 | Nothing. ([Queue](queue.md#retries-backoff--dead-letter-behavior)) |
| **Mercure updates are private** and both Mercure secrets must be 32 bytes in production. | v0.3.0 | Pass `private = false` for a public topic. ([Live](live.md)) |

### Scheduler

| Change | Since | What you do |
| --- | --- | --- |
| **Due times follow daylight-saving rules** in `Schedule.timezone()` / `:timezone()` / `LYN_SCHEDULE_TZ` (default: the process zone): a fixed-time task doesn't run twice in a repeated hour and runs right after a skipped one. | v0.1.0 | Set the zone your times are written in. ([Time zone, daylight saving and the day rule](schedule.md#time-zone-daylight-saving-and-the-day-rule)) |
| **When day-of-month and day-of-week are both restricted, a task runs when either matches** (Vixie cron), not when both do. | v0.1.0 | Check expressions like `0 9 1 * 1`. |
| **`without_overlapping()` locks** live in the project cache (`schedule-locks/`) under the CLI, else in a private temp directory (not `/tmp/lyn_schedule_locks`). | v0.1.0 | Nothing. |

### Mail

| Change | Since | What you do |
| --- | --- | --- |
| **SMTP AUTH over an unencrypted connection to another host is refused.** STARTTLS is used when the server offers it and your stream has `starttls()`; `require_tls` refuses any unencrypted send. | v0.1.0 | Give the transport a TLS stream (`tls = true`) or one with a verifying `starttls()`, use an HTTP provider, or set `allow_insecure_auth` for a trusted relay. ([Encrypting SMTP](mail.md#encrypting-smtp-tls-and-starttls)) |
| **Each address is one mailbox** (`a@b.c` or `Name <a@b.c>`): an address with a comma, spaces, quotes or a second `@` is refused, and SMTP refuses `MAIL FROM` / `RCPT TO` addresses with `<`, `>`, spaces or control characters. | v0.1.0, v0.4.0 | Pass several recipients as a list. |

### Uploads and Storage

| Change | Since | What you do |
| --- | --- | --- |
| **`store()` picks the extension and type from the content**: an HTML file named `photo.png` is stored as `.bin` (`application/octet-stream`); `custom_name` is reduced to a safe base name. | v0.1.0, v0.4.0 | Use `file:safe_extension()` when you build a name yourself. ([How store() names files](uploads-and-storage.md#how-store-names-files)) |
| **`allowed_mimes` compares the type found in the content** (`file:safe_content_type()`), not the client's label: an HTML file sent as `image/png` is refused, a PNG sent as `application/octet-stream` passes. | v0.3.0 | List the types Lyn detects (`image/jpeg`, not `image/jpg`); formats it doesn't recognise are `application/octet-stream`. ([Uploads](uploads-and-storage.md)) |
| **Multipart `a[]` fields form a list**, and a plain `a` sent before them is its first value. | v0.3.0 | Nothing. |
| **Private files**: sessions, rate-limit buckets, token revocations and `LocalDisk` files are created `0600` in `0700` directories (existing directories keep their mode). | v0.1.0 | If a web server reads a `LocalDisk` folder directly, pass `file_mode` / `dir_mode`. ([File permissions](uploads-and-storage.md#file-permissions-on-localdisk)) |
| **S3 keys with empty, `.` or `..` segments, backslashes or control characters raise.** | v0.1.0 | Build keys from clean parts. |
| **CSV**: exported cells that look like formulas start with `'`; imports have row (100,000) and column (1,000) limits. | v0.3.0 | Nothing. |

### Outbound HTTP and the Service Mesh

| Change | Since | What you do |
| --- | --- | --- |
| **`Outbound` refuses** URLs with credentials, numeric host forms (`2130706433`, `127.1`), and hosts resolving to any private, loopback or link-local address; it never follows redirects and refuses answers over 32 MiB. It needs `curl` on `PATH`. | v0.1.0, v0.4.0 | Pass `allow_private = true` for an internal service you trust; call the final URL instead of one that redirects. ([Outbound](auth-and-middleware.md#ssrf-safe-outbound-http-lynhttpoutbound)) |
| **Service tokens carry a hash of the request** (`bh`) and the service secret must be 32 bytes in production. | v0.1.0 | Upgrade every node together. ([Upgrading a mesh](microservices.md#upgrading-a-mesh)) |
| **A forwarded call runs the function's guards on the calling node too**, so `@middleware` and `@rate_limit` run twice; services receive the user without password hash and other secret columns. | v0.3.0 | Make middleware safe to run twice. |

### Tests, CI and Tooling

| Change | Since | What you do |
| --- | --- | --- |
| **`Lyn.reset_all()` resets every module** (database, session, auth, signing keys, permissions, queue, live, schedule, storage, mail, mesh, OAuth, outbound, security settings, limits, config, env). | v0.1.0 | Call it between tests that set Lyn up differently. ([Resetting Lyn between tests](testing.md#resetting-lyn-between-tests)) |
| **`luajit tests/run.lua` is the test command**; `tests/coverage.lua` runs the same tests and measures the lines they reach. | v0.1.0 | Use `tests/run.lua` in your CI. ([Testing](testing.md)) |
| **`libsqlite3` is loaded at the first query**, not when Lyn is required, so `LYN_SQLITE_LIB` can come from `.env`, and an app that never touches the database runs without it. | v0.3.0 | Nothing. |
| **`load` / `loadfile` accept text only**: bytecode files are refused. | v0.3.0 | Ship `.lua` sources. |
| **The default component repository is `lynjsx/lua-component`**; `make:crud` leaves out password and token columns. | v0.3.0 | Nothing. ([UI Kit](ui-components.md)) |

### Behaviour Changes After the Documentation Review

These came out of checking every guide against the code (December 2026). Each one makes the code do what the docs
say, or makes the server and the browser agree.

| Change | Since | What you do |
| --- | --- | --- |
| **JSON nested deeper than 128 levels is a `400 Invalid JSON payload: ...`** for endpoints and RPCs (it was `nil` from `req:json()` with no error). A response nested deeper than 256 levels, or holding a function or a cycle, is a JSON `500`. | v0.4.0 | Nothing, unless you accept deeper JSON: flatten it. ([JSON Limits](endpoints.md#json-limits)) |
| **`NaN` and infinities are written as `null`** in JSON (they raised an error and a `500`). Numbers keep their full value in JSON (shortest round-trip text, not `%.14g`). | v0.4.0 | Nothing. ([Lua in the Browser](browser-stdlib.md#tables-key-order-key-types-and-numbers)) |
| **Invalid UTF-8 becomes U+FFFD** in JSON and HTML output, and so do control characters in HTML text; a request whose JSON isn't valid UTF-8 is a `400`. | v0.4.0 | Nothing. |
| **A table with both `1` and `"1"` keys encodes one key** (the number's value). | v0.4.0 | Nothing. |
| **`validate()`'s `min`/`max`/`between` count characters**, not bytes. | v0.4.0 | Check limits you set with bytes in mind (Greek, CJK and emoji now fit more). ([Validator](endpoints.md#all-27-rules--modifiers)) |
| **`tags[]` keys make lists in query strings and urlencoded bodies** too (`req.query.tags`), as they did in multipart forms; `req.query`/`req.form` encode as `{}` when empty. | v0.4.0 | Read `req.query.tags`, not `req.query["tags[]"]`. |
| **Typed `@param int` takes whole numbers only**: `"1.5"` is a `422` on endpoints and a `404` in a page path (it was floored). On pages, a query value that doesn't fit its type gives the default (an `int` gave `0`); an empty value of an optional endpoint parameter is `nil`. | v0.4.0 | Nothing, unless you relied on flooring. ([Typed Parameters](pages.md#typed-parameters-path-and-query)) |
| **RPC errors: a failed `validate()` also has top-level `errors`; a `429` sends `Retry-After`; unexpected errors are JSON for endpoints and RPCs** in dev mode too. | v0.4.0 | Nothing. |
| **Browser strings are bytes, as in LuaJIT**: `#s`, `string.sub`, `string.find`, `string.byte` and `string.format` widths count UTF-8 bytes (they counted UTF-16 units), `string.find`/`match`/`gmatch`/`gsub` take Lua patterns (they matched plain text), `string.lower`/`upper` change ASCII letters only, and `number_format`, `round` and `string.format("%q")` give the server's text. | v0.4.0 | Use `utf8_len(s)` to count characters. ([Strings and Bytes](browser-stdlib.md#strings-and-bytes)) |
| **The browser compiler refuses what it can't translate** (`io`, `os.date`, `require`, a server-only name such as `db` in a handler, `return a, b`, a `goto` that isn't a loop `continue`) with a compile error at the `.lynl` line, where it used to emit JavaScript that failed in the browser. `goto continue`, `repeat`, multiple assignment, `pcall` and `error` now compile. | v0.4.0 | Fix what `lynlua check` reports. ([Statements in Handlers](browser-stdlib.md#statements-in-handlers)) |
| **`call()` works as documented**: its slots update, `credentials` defaults to `"same-origin"`, the target can be a server function, and a declaration may span lines in any component. | v0.4.0 | Nothing. ([call()](components.md#rule-5-async-fetches--upload-progress-with-call)) |
| **`call()` has two more slots: `error_data` (7th) and `code` (8th)**: a `422`'s per-field errors (`error_data.errors.name[1]`) and the HTTP status of the last response (`0` while loading or after a network error). A local given a new table on a line of its own in a multi-line handler (`rows = { 5 }`) is now reactive state, as it was when the handler was on one line. | v0.4.0 | Nothing; bind the new slots to show errors per field. ([call()](components.md#rule-5-async-fetches--upload-progress-with-call)) |
| **Browser runtime from Lyn PHP**: each island hydrates, updates and patches its blocks on its own (one that throws is reported with a `lyn:error` event and the others go on); a focused element in a keyed row keeps focus and caret when the row moves; hydration keeps the server's text for a number written another way; SPA navigation loads the new page's body `<script src>` files once, before its islands run; component code that throws after a navigation or hot reload is reported and the scripts after it still run; the browser never makes a `<script>` or `<base>` element from a tag name. | v0.4.0 | Nothing. ([Islands in the Browser](components.md#islands-in-the-browser-errors-focus-and-hydration), [SPA Navigation](pages.md#zero-config-spa-navigation)) |
| **A `local function` in a component is kept in the server code**, so markup can call it while rendering; a component on one line renders. | v0.4.0 | Nothing. |
| **`lynlua check` reports a Lua syntax error at the `.lynl` line**, and the dev error page shows that source. | v0.4.0 | Nothing. |
| **The dev profiler writes its file at most once a second**, and an unchanged project isn't reread on every request (a dev-mode request was several times slower than with `--no-hot`). | v0.4.0 | Nothing. |

### Release v0.6.0

Run `./bin/lynlua check` first: the first three rows can stop pages that worked by luck.

| Change | Since | What you do |
| --- | --- | --- |
| **A name used twice is an error**: two server functions or two components with one name in different files. Calls from other files silently got the file loaded last. The message names both places, and pages don't open until it is fixed. | v0.6.0 | Rename one. Layouts and the 404 page may share names. |
| **Two routes with the same method and path are an error**, also a page and a `GET` endpoint. One of them never answered. | v0.6.0 | Change one path. A page made by an older `make:crud` has this mistake: move its endpoint to `/api/...`. |
| **`live(channel, value)` with state in the channel is a compile error.** The page stayed on the first channel. | v0.6.0 | Put the id in the page's path, as in [Live](live.md). |
| **Guard problems stay until they are fixed**: they were reported on the first request only, and later requests ran. | v0.6.0 | Fix what `check` names. |
| **`Cache` is a name in every `.lynl` file**, like `Page`. | v0.6.0 | Nothing; a `Cache` of your own in a file still wins there. |
| **API tokens have a type and an audience.** `Auth.verify_token` refuses a token with an `aud` claim unless you ask for that audience, and one whose `typ` claim isn't `access` unless you ask for that type. Clocks may differ by 30 seconds, so a token lives up to 30 seconds longer. Older tokens without these claims still work. | v0.6.0 | Pass `{ audience = ..., type = ... }`, or `leeway = 0`. ([Tokens](auth-and-middleware.md#type-audience-and-leeway)) |
| **`schedule:run` exits with 1 when a task failed**, and `schedule:work` keeps running (it was one pass). | v0.6.0 | In a crontab use `schedule:run`, not `schedule:work`. |
| **Jobs publish `failed` and `retrying`** on their `job:` channel too. | v0.6.0 | Handle them if you read these events yourself. |
| **A `--service` node answers only its own server functions** and `/_lyn/health`; pages, endpoints and files are `404`. It doesn't start without `LYN_SERVICE_SECRET`. | v0.6.0 | Point health checks at `/_lyn/health`, and serve pages from the gateway. ([Microservices](microservices.md)) |
| **`LYN_SERVICE_NAME` and `LYN_SERVICE_MAP` count without `Mesh.boot_from_env()`.** | v0.6.0 | Unset them where they shouldn't apply. The call may stay. |
| **`Mailer.use_smtp` without a `stream_factory` sends** through `curl`, encrypted to every host but this one (it raised an error). | v0.6.0 | Nothing. ([Mail](mail.md#encrypting-smtp-tls-and-starttls)) |
| **Live streams go through the app's middleware** (`app:use`, `project:use`). | v0.6.0 | Let `/_lyn/live` pass where it should. |

### v0.9.0

Studio, the Admin Console, the project layout and `lyn.json` are now the same in every Lyn port. Existing projects run unchanged.

| Change | Since | What you do |
| --- | --- | --- |
| `lynlua new` writes the shared layout: `app/boot.lua`, `database/app.sqlite`, `database/migrations/`, `ui/components/`, `.env`, `tests/` | v0.9.0 | Nothing: a `bootstrap.lua` next to lyn.json still runs, and so do `sourceDir`, `publicDir` and `cacheDir`. Each prints one line that names the new one. [Moving a project](project-structure.md#upgrading-an-existing-project) takes a minute |
| `lynlua serve` listens on lyn.json's `port`, else **8080** (it was 8000) | v0.9.0 | Pass `--port=8000`, or set `"port": 8000`. OAuth callback addresses registered for port 8000 need the same |
| `lyn.json` with a wrong value: the key is named in the terminal and its default used; `check` and `build` fail. A file that isn't a JSON object, or a wrong `sources` or `bootstrap`, stops every command | v0.9.0 | Fix the key it names |
| Studio, `/_lyn/hmr` and the Admin Console's sign-in without a password refuse visitors behind a tunnel or proxy, whatever their `Host` | v0.9.0 | Open them at `http://localhost:8080`, or give Studio a `guard`. See [Tunnels, Proxies and Remote Machines](studio.md#tunnels-proxies-and-remote-machines) |
| A `guard` of `app:studio()` or `app:admin()` must return exactly `true` | v0.9.0 | Return a comparison, not a user or a number |
| The one-click admin sign-in is gone as soon as a `guard`, `ability`, `authenticate` or `LYN_ADMIN_PASSWORD` is set, and at any host name but `localhost` and loopback addresses | v0.9.0 | Sign in with the password, or open the console at `localhost` |
| In development, a `LYN_ADMIN_PASSWORD` no longer turns the console's host check off | v0.9.0 | Add the name to `LYN_ADMIN_HOSTS` |
| 20 sign-ins per account in 5 minutes from unknown devices (it was 30) | v0.9.0 | Nothing |
| `-- @admin` without `order` has `order` 100, and an unknown `type` is `custom` | v0.9.0 | Set `order` where it matters; correct the type |
| `make:crud` writes server functions, no `/api/<table>` endpoint, and works on the table that is there: it makes no migration | v0.9.0 | Pages made before keep their code. Write an endpoint where a program needs one |
| Role and group slugs the console makes have `_` (`tech_lead`); those you have keep theirs | v0.9.0 | Nothing |
| `RemoteRegistry` and `UiKit.install_bundle` raise when something is wrong, and components larger than 200,000 bytes are refused | v0.9.0 | Wrap calls of your own in `pcall` |
| Component bundles have no `file` and `language` any more; older bundles install as before | v0.9.0 | Nothing |
| Markup in a plain function (`local function badge(t) return <b>{t}</b> end`) escapes text once. It was escaped twice: `&` showed as `&amp;` | v0.9.0 | Remove workarounds such as `RawHtml.new` around such text |
| A model's attribute set to `nil` is saved as `NULL`. It was left as it was | v0.9.0 | Check code that sets attributes to `nil` and saves |
| `-x ^ 2` in the browser is `-(x ^ 2)`, as on the server | v0.9.0 | Nothing |
| `Message:component()` sends mail; it raised an error | v0.9.0 | Nothing |
| A `-- comment` after the code in `{...}` compiles, and a tag left open at the end of a file is a compile error that names it | v0.9.0 | Nothing |
| `Request.new` without `raw_peer` or `ip` makes a request from nobody knows where, which Studio, hot reloading and the console's sign-in without a password refuse. It counted as one from this computer | v0.9.0 | An adapter of your own passes the address that connected as `raw_peer` |
| `Permissions.save_group`, `save_role`, `assign_role_to_user` and `add_user_to_group` raise for a role or group that isn't there, and change nothing. They kept the unknown id | v0.9.0 | Create roles before the groups that have them |
| In development, `lynlua serve`, `queue:work`, `schedule:work` and `schedule:run` keep the last 50 mails and each task's last run for Studio, in `.lyn-cache/studio`, for 24 hours after Studio was last used | v0.9.0 | Nothing. Never in production or tests. [What is kept](studio.md#what-is-kept-for-these-pages) |
| `queue:work` sends queued mail without `Mailer.ensure_queue_handler()` in `app/boot.lua` | v0.9.0 | The call may stay |
| Opening Access Control, `migrate:status` and Studio's pages make no tables. The first role, group or permission object saved makes the `lyn_*` tables | v0.9.0 | Call `Permissions.ensure_tables()` before reading them with SQL of your own |
| Only roles and groups that are there give permissions. What was left in the other `lyn_*` tables after you deleted a role with SQL of your own still gave them | v0.9.0 | Nothing |
| `auto_load = true` on an `action`, `form`, `import` or `custom` panel is ignored | v0.9.0 | Give what reads one of the types that read |
| `app:admin({ prefix = ... })` raises unless it is a path on this site | v0.9.0 | Correct it |
| `CronExpression:next_run_date` looks four years ahead (it was one), so the 29th of February is found | v0.9.0 | Nothing |
| A task with a mistake in its cron expression, its time or its time zone doesn't run, and nothing else stops: `schedule:list`, the scheduler and Studio say what is wrong with it. `Schedule.call(...):cron("...")` raised for some of them, and some ran at a time nobody meant. A transaction that a task leaves open is rolled back before the next one | v0.9.0 | Run `lynlua schedule:list` once, on the server too, and look for `Never runs`. In a container without the `tzdata` package a task with a time zone ran by UTC, and doesn't run now: install the package |
| Weekday `7` in a cron expression is Sunday, as `0` is | v0.9.0 | Nothing |
| SMTP: a server that hangs up after it took a mail is no failure any more. The queue sent such a mail again | v0.9.0 | Nothing |
| `Auth.impersonatable_accounts` gives what the configured `id_column` holds as `id`, also when the table has another column named `id`, and leaves out rows without one | v0.9.0 | Nothing |
| The id of a live event is a time in milliseconds, or one more than the id before it (it was 1, 2, 3 in a database). Ids still only grow | v0.9.0 | Don't count events by their ids |
| `Live.publish` inside a transaction sends the event after the `COMMIT`, and not at all after a `ROLLBACK`, also when the event is stored in another database than the one you write to | v0.9.0 | Nothing |
| Commands work on the folder they are given (`lynlua schedule:run ../shop`). Some ignored it and worked on the current folder. An argument too many, a path as a model's name and a folder that isn't there are errors | v0.9.0 | Correct the calls in scripts and cron entries that relied on it |
| An app that doesn't start, and a migration that fails, end the command with one line that names the file and exit code 1, without a stack | v0.9.0 | Nothing |
| `queue:retry` without a number or `--all` is an error; `queue:failed` prints `[]` when there are none (it was `{}`) | v0.9.0 | Nothing |
| `Message:header("Cc", ...)`, `Bcc`, `To`, `Reply-To`, `From` and `Subject` do what `:cc()`, `:bcc()` and the others do. A `Bcc` was shown to everyone and not delivered. A header name with a space or a colon raises | v0.9.0 | Nothing |
| `Outbound.validate_url` refuses `http://localhost./` as it refuses `http://localhost/` (the call itself was refused before, after the name was looked up) | v0.9.0 | Nothing |
| **`APP_ENV` or `LYN_ENV` with a name that isn't `development`, `dev`, `local`, `test` or `testing` is production** (`staging`, a misspelled `prodution`), and the terminal says so once. It was development, with Studio and hot reloading | v0.9.0 | Where you develop with a name of your own, write `local`. Check that a staging server has an `APP_KEY` |
| A `.env` in UTF-16 stops the app. None of its lines were read | v0.9.0 | Save it as UTF-8 |
| `Queue.progress()` and the `job:` channel say `The job failed` in development too (`Job failed`, in production, before) | v0.9.0 | Raise `RpcError` for a text the job's owner should read. Studio and the terminal have the reason |
| `<meta name="lyn-permissions">` is only in pages whose browser code calls `is_allowed`; other pages don't ask the database for it | v0.9.0 | A script of your own that reads it needs a component on that page that asks |
| With `--freeze` (or `project:freeze()`), `public/` is asked once for the address of a page or endpoint, not at every request | v0.9.0 | Restart the app when you add a file at such an address |
| Pages of `make:crud` keep ids and whole numbers beyond 2^53, and say when no row was saved or deleted. Delete on 9007199254740993 deleted the row 9007199254740992 | v0.9.0 | Pages made before keep their code: make them again (`--force`) where ids are that long |
| `make:crud` leaves out `role`, `roles`, `is_admin`, `is_staff`, `is_superuser`, `admin` and `permissions` too, and saving a row that is gone says so | v0.9.0 | Name them in `--fields` if the page should change them. Look at pages made before: they let everybody who may use them change `role` |
| The rules `integer` and `numeric` refuse text with a line break or a tab in it | v0.9.0 | Nothing |
| A page takes the number of the last live event before it reads its values. An event between the two was lost | v0.9.0 | Nothing |
| What an error tells (its message, file, source, stack, SQL and headers) goes only to a browser on this computer, by the rule of Lyn Studio, whatever `debug` says; passwords in it are hidden. Others get a plain `500` | v0.9.0 | Read the terminal, or open the page on the computer that runs the server. [The error page](hot-reloading.md#ignition-style-dev-error-page-lyndeverror_page) |
| An error in markup names the line it is on, also in an attribute, a loop or a tag over several lines. It named the first line of the `return` | v0.9.0 | Nothing |
| Markup in a `local function` outside a component, or in a table, is compiled. Some of it rendered nothing | v0.9.0 | Look at pages that have such markup |
| What a visitor typed before the page's JavaScript ran stays in fields the browser re-renders, and `<textarea value={...}>` keeps a line break at the start of its text; `value={true}` is `1` there | v0.9.0 | Nothing |
| A redirect's `Location` goes out in ASCII: `Response.redirect("/č")` sends `/%C4%8D` | v0.9.0 | A test that compares the header sent over a connection expects the encoded address |
| Files named `.llua` under a source folder are source files, as `.lynl` files are ([File extensions](project-structure.md#file-extensions)) | v0.9.0 | Move or rename a `.llua` file that isn't one |
| Two layouts or two 404 pages in one folder are an error that names both files. One of them was used | v0.9.0 | Remove the other |
| While the database with the accounts can't be read, the Admin Console stays closed: its pages answer `403` and its API `503`. In development it could take the app for one without accounts and let anyone at this computer in | v0.9.0 | Nothing |
| Roles, groups, `can_view_job` and the console take a user's id from the configured `id_column` everywhere | v0.9.0 | Nothing, unless your accounts have both an `id` and another `id_column`: check their roles in Access Control |
| A SQLite file that is replaced or repaired while the app runs is opened again by the next request, job or scheduled task. The app went on with the file that was deleted, or with its error | v0.9.0 | Nothing. A connection's `PRAGMA`s of your own are gone then: set them in the place that needs them |
| With `ComponentRegistry.debug(true)`, only pages you open on this computer, at `localhost` or a loopback address, come with source maps, and no cache may keep them. Everybody got them, and they hold your `.lynl` files whole | v0.9.0 | Nothing |

### v0.10.0

| Change | Since | What you do |
| --- | --- | --- |
| **New pages of `make:crud` are for people who are signed in**, and one of the `users` table for those whom the gate `admin` lets in. They were open to everyone without `--auth` | v0.10.0 | Add `--public` for a page that everyone may use. Pages that are there stay as they are |
| `make:crud` writes the migration of a table that isn't there, and refuses a field type or an ending it doesn't know (it made a text field) | v0.10.0 | Run `lynlua migrate` after it, as it says |
| An option that a command doesn't have is an error (`--feilds`). It was ignored | v0.10.0 | Look at the options in your scripts: `lynlua help` |
| Commands in a folder without an app say so and end with 1. `check` said "0 problems", `serve` served nothing | v0.10.0 | Nothing: a folder with `ui/` or `app/boot.lua` counts as an app without a `lyn.json` too |
| `migrate:rollback`, `migrate:status`, `migrate` and `make:crud` start the app without running the migrations that `app/boot.lua` asks for with `Migrator.migrate(...)`. A rollback was undone the next moment | v0.10.0 | Nothing |
| New migrations are named `2026_12_24_101500_...` instead of `20261224_101500_...`, in UTC, and always after the newest one there | v0.10.0 | Nothing: files keep their names, and the new ones run after them |
| A page without `Page.title(...)` has the app's name (lyn.json's `name`, `APP_NAME`, or the folder's) as its title. It was "Lyn App" | v0.10.0 | Nothing |
| `--freeze` refuses to start when the cache folder holds a `manifest.json` that isn't Lyn's (`"cache": "."`). It wrote over it | v0.10.0 | Give `"cache"` a folder of its own |
| `make:migration add_year_to_books` writes a migration that changes `books`. It made and dropped the table | v0.10.0 | Nothing |

### Reactive `if`s

| Change | Since | What you do |
| --- | --- | --- |
| **An `if`/`elseif`/`else` in a component's body is reactive**: locals assigned in its branches, the return it picks and `Page.title/head/redirect` in it follow the state in the browser (they kept the value of the first render). | v0.5.0 | Remove workarounds. ([Conditions: `if`](components.md#conditions-if)) |
| **What the browser can't recompute is a compile error** with its line, where the page used to show an old value: state assigned in the body from state or under an `if` on state, state declared after a return that depends on state, a server table changed in place, a handler prop or another file's component in a return the browser renders. | v0.5.0 | Run `lynlua check`, and see [What Can't Be Followed](components.md#what-cant-be-followed). |
| **The server decides conditions that read no state**, also in `and`/`or`: values that only a branch it rules out reads are no longer in the page. A handler's code still gets all it reads. | v0.5.0 | Nothing. |
| **The server knows when two conditions on state are the same**: after `if open and not is_admin then return ... end`, what a second `if open then` reads is no longer sent to a guest. | v0.5.1 | Nothing. |
| **A handler waits for a server function in a value that a loop reads**: the first click used `nil` for it. | v0.5.1 | Nothing. A server function called in the loop itself is a compile error when a handler reads the result. |
| **A loop that depends on state runs in the browser** and gets the tables it reads. | v0.5.0 | Select only the columns a visitor may see. |
| **The rows of a list whose handlers read them are sent to the browser**: such handlers did nothing before when the rows came from the server. | v0.5.0 | Select only the columns you need. |
| **`DataTable` sends only the cells it shows**, and its search works in the browser. | v0.5.0 | Nothing; `ui:add DataTable --force` if you copied it into your app. |
| **A server function in an `and`/`or` in a handler works** (`ok and save(x)`): it broke the component's JavaScript. | v0.5.0 | Nothing. |

---

## Common Mistakes & Troubleshooting

- **Everyone was signed out after upgrading**: expected, once. Keys are now derived per purpose and tokens carry
  their purpose, so cookies and tokens signed by older builds don't verify. Users sign in again; re-issue API tokens
  with `Auth.issue_token(...)`; regenerate temporary storage URLs. It happens again only if `APP_KEY` changes, so keep
  it stable across deploys and servers.
- **The app won't start: `APP_KEY is not set: production needs APP_KEY (at least 32 random bytes)`** or
  **`APP_KEY must be at least 32 bytes in production`**: you are in production mode (`LYN_ENV` or `APP_ENV` is
  `production`, in the environment or the project's `.env`). Set `APP_KEY` to the output of `openssl rand -hex 32` (64
  characters) in `.env` or the environment of the server process. A value in the environment wins over `.env`, so an
  empty or old `APP_KEY` there hides the one in the file.
- **`403 {"error":"Cross-site request refused"}` (or `Cross-origin request refused`, `Null Origin refused`) on a POST**: a browser on another site (or another port) sent it. If
  that caller is yours, add its origin to `allowed_origins` / `LYN_ALLOWED_ORIGINS` (scheme, host and port must match
  exactly). If it is a webhook or a token-only API, use `-- @csrf(false)` and check its signature or token yourself.
  A same-site page can send `X-CSRF-Token` with the value of `<meta name="csrf-token">`.
- **`413 {"error":"Payload Too Large"}`**: the body is over 10 MiB (forms, uploads) or 1 MiB (JSON, RPC), or has more
  than 1,000 multipart parts. Raise `max_body_bytes` / `max_json_bytes`, and under OpenResty keep
  `client_max_body_size` close to them.
- **Signing in takes seconds and stderr says `libcrypto not found: PBKDF2 runs in pure Lua`**: install OpenSSL
  (`apt install libssl3`, `dnf install openssl-libs`, `brew install openssl@3`) or set `LYN_LIBCRYPTO` to the library's
  path. On macOS the system `/usr/lib/libcrypto.dylib` is never loaded (it aborts the process), so Homebrew or MacPorts
  OpenSSL is needed.
- **`SMTP: refusing to send AUTH credentials over an unencrypted connection to ...`**: use `encryption = "tls"` or
  `"ssl"` in `Mailer.use_smtp` (Lyn then connects through `curl`), an HTTP provider (Resend, Postmark, Mailgun), or a
  local relay on `127.0.0.1`. `allow_insecure_auth = true` is only for a relay on a network you trust.
- **`Outbound request to private/loopback address is blocked: ...`**: the host resolves to an internal address. For
  your own internal service, pass `allow_private = true` on that call; never for URLs a user typed.
- **Users are sent to `/` instead of the payment page**: `redirect()` only goes to local paths. Use
  `redirect_external(url)` or add the host to `redirect_hosts`.
- **`Unknown middleware 'audit_log'` in the log and a `500`**: register the middleware before serving requests.
- **`Unknown validation rule '...'`**: a typo in a rule string; fix it (it used to pass silently).
- **Every visitor shares one rate limit, or cookies aren't `Secure` behind HTTPS**: the app sees the proxy's address and
  plain HTTP. Set `LYN_TRUSTED_PROXIES` (in `.env` or the server's environment).
- **`@auth: redirect must be a path on this site`**: an `-- @auth` annotation names another site. Guests were sent to `/`
  before; point it at a local sign-in page instead.
- **`File type 'application/octet-stream' is not allowed`** for a file that looks fine: `allowed_mimes` checks the
  content, and Lyn didn't recognise the format. Compare with `file:safe_content_type()` and list that type, or check the
  file another way.
- **A popup login (`window.opener`) stopped working**: `Cross-Origin-Opener-Policy: same-origin` cuts the link. Set the
  header to `same-origin-allow-popups` (see [Changing a default header](auth-and-middleware.md#changing-a-default-header)).

## Try It Yourself

1. Run `LYN_ENV=production ./bin/lynlua serve examples/board --no-hot --port=8090` without `APP_KEY` and read the error.
   Run it again with `APP_KEY="$(openssl rand -hex 32)"` and stop it with `Ctrl+C`.
2. Start it in development (`./bin/lynlua serve examples/board`, port 8080), send a cross-site POST to one of your endpoints and watch the `403`:

   ```bash
   curl -i -X POST http://127.0.0.1:8080/api/tasks -H 'Origin: https://evil.example' \
     -H 'Sec-Fetch-Site: cross-site' -H 'Cookie: x=1' -H 'Content-Type: application/json' -d '{}'
   ```

## Next Steps

- Every setting in one place: [Environment variables Lyn reads](getting-started.md#environment-variables-lyn-reads)
  and [App security options](auth-and-middleware.md#app-security-options).
- Deploy behind nginx in [OpenResty & Nginx-Lua](openresty.md).
- Back to the [Documentation Index](README.md).
