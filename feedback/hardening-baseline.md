# Common hardening baseline (H-01 to H-35) and CI port brief (B1 to B5)

Date: 2026-12-17 · Branch: `common-hardening` (from `main` at `e5138db`) · Checklists: the cross-port hardening baseline
(the union of the fixes that landed in at least one Lyn port) and the CI port brief (bug classes B1-B5 found while
putting Lyn PHP on CI).

Every item was checked against the code, and every gap was confirmed with a probe before the fix (the audit of
2026-12-17).

**Result:** H-01..H-35 before: 6 Met, 26 Partial, 3 Missing. After: all 35 met, with the notes under "Left open".
B1-B5 were all gaps (B1 and B3 partly) and are fixed.

**Tests:** new suite `tests/test_common_hardening.lua` (33 tests, one or more per item, named after it), wired into
`tests/suites.lua`. Suite before: 46 tests in 9 suites. After: 79 tests in 10 suites, all passing, plus the 5 browser
runtime tests in Node (LuaJIT 2.1 rolling from Homebrew, macOS arm64, Node 22).

Run: `luajit tests/run.lua` and `node tests/test_browser_js_runtime.mjs`. CI: `.github/workflows/tests.yml`.

## Status

| ID | Before | What changed | Files |
|----|--------|--------------|-------|
| H-01 Dev tooling | Met (note) | `/_lyn/hmr` now uses Studio's peer rule too: the raw socket peer must be loopback unless a Studio guard allows the request (it only checked Host/Origin, so `serve --host=0.0.0.0` exposed file fingerprints to the LAN). | `dev/studio.lua` (`refuse_peer`), `http/app.lua` |
| H-02 Production errors | Partial | Without an `error_reporter`, `ServerRegistry.report` logs to stderr (errors were not logged at all). The Admin API catch-all and invoke errors return "Internal Server Error" outside dev, and are reported. | `runtime/server_registry.lua`, `admin/admin_panel.lua` |
| H-03 Signing secret | Partial | New `lyn.auth.signing`: one base secret (`APP_KEY`/`LYN_APP_KEY`, or a module's configured secret). In production it must exist and be at least 32 bytes (`Env.check_secret`), or signing raises; `App.new` refuses to boot. Dev keeps one random key per process (was one per module). | `auth/signing.lua`, `http/app.lua`, `config/env.lua` (`Env.raw`, `Env.unset`) |
| H-04 Version disclosure | Met | Unchanged. | - |
| H-05 Security headers | Partial | `Cross-Origin-Opener-Policy: same-origin` added to the defaults. HSTS is opt-in (`App.new(p, { hsts = true })`, `SecurityHeaders.new(nil, { hsts = ... })` or `LYN_HSTS`) and sent only on HTTPS requests (TLS, or `X-Forwarded-Proto` from a trusted proxy); before, any client's `X-Forwarded-Proto: https` turned it on. Studio responses get the default headers. | `http/security_headers.lua`, `http/app.lua` |
| H-06 Request limits | Partial | Body limits: 10 MiB for forms/multipart, 1 MiB for JSON (`max_body_bytes`/`max_json_bytes`, `LYN_MAX_BODY_BYTES`/`LYN_MAX_JSON_BYTES`); an over-limit body isn't parsed and gets 413. Multipart is capped at 1,000 parts (413). The dev server reads headers once, answers 413 from `Content-Length` before reading the body, rejects a bad `Content-Length` (400) and headers over 64 KiB (431), and joins chunks only once the request is complete (it re-joined and re-parsed the buffer on every 16 KB read). | `http/request.lua`, `http/uploaded_file.lua`, `http/dev_server.lua`, `http/app.lua` |
| H-07 CSRF | **Missing** (High) | HTTP endpoints now refuse unsafe methods when `Sec-Fetch-Site` is cross-site/same-site, or `Origin` (or, without it, `Referer`) is another origin or `null`: 403 before the handler runs, whatever the Content-Type. Allowed: same-origin, `Sec-Fetch-Site: none`, requests without browser headers, Bearer-only requests without cookies, origins in `allowed_origins`/`LYN_ALLOWED_ORIGINS`, and a valid `X-CSRF-Token` (`Session.verify_csrf`). `@csrf(false)` on an endpoint turns the check off. RPC keeps its existing check. | `http/security.lua` (`csrf_refusal`), `routing/endpoints.lua`, `compiler/analyzer.lua` |
| H-08 Header splitting | Partial | NUL is stripped along with CR/LF from every header value and Set-Cookie; header names that aren't RFC 7230 tokens are dropped; `with_cookie` raises on an invalid cookie name or a value with `;`, `,`, spaces, quotes or controls. | `http/response.lua`, `http/security.lua` |
| H-09 Open redirects | Partial | `Response.redirect` and `Page.redirect` accept local paths only: `//host`, `/\host`, backslashes, control characters and absolute URLs go to `/` (logged), unless the host is in `redirect_hosts`/`LYN_REDIRECT_HOSTS`. New `Response.redirect_external(url)` / `Page.redirect_external(url)` leave the site on purpose (absolute http(s), no credentials). OAuth uses it. | `http/response.lua`, `runtime/page.lua`, `routing/pages.lua`, `auth/oauth.lua` |
| H-10 Static files | Partial | Any path segment starting with `.` is refused (`/.env`, `/.git/config`), except `/.well-known/`; a backslash is refused. Traversal and symlink escapes were already blocked. | `http/app.lua` (`serve_static`) |
| H-11 Session cookies | Partial | `Secure` in production, when `APP_URL` is https, or when the request is HTTPS (TLS or a trusted proxy). Pages no longer create a session per cookieless view (the CSRF meta tag is emitted only when a session exists). The in-memory store sweeps expired sessions once a minute and is capped (10,000 by default, `max_memory_sessions`). Session files are 0600. | `auth/session.lua`, `routing/pages.lua` |
| H-12 Client IP | Partial | `X-Forwarded-For` is read right to left past trusted proxies; the first untrusted address wins (it took the client-controlled leftmost one). Trusted proxies take IPs and CIDR ranges, IPv4 and IPv6 (`trusted_proxies`, `LYN_TRUSTED_PROXIES`); invalid entries raise. `X-Forwarded-Proto` counts only from a trusted proxy. | `http/security.lua`, `http/request.lua`, `http/app.lua` |
| H-13 Guards fail closed | Partial | An unknown `@middleware('name')` raises (500) instead of being skipped. Rate-limited RPCs get one bucket per function (`rpc:<ip>:<fqn>`); all of them shared one before. | `http/attributes.lua`, `runtime/server_registry.lua`, `admin/admin_panel.lua` |
| H-14 Rate limiting | Partial | Expired buckets are evicted: in memory once a minute or past 10,000 keys; on disk, the bucket file and its lock once a minute (`RateLimiter.sweep`). Bucket files are 0600 in a 0700 directory. | `auth/rate_limiter.lua` |
| H-15 Passwords | Partial | PBKDF2-HMAC-SHA256 at 600,000 iterations (was 20,000), computed by OpenSSL's `libcrypto` through the FFI when it loads (about 45 ms), else pure Lua with a one-time warning. Verify refuses stored iteration counts above 5,000,000 and key/salt lengths out of range. Existing hashes keep verifying and are re-hashed on the next successful `Auth.attempt` (the dummy hash and rehash-on-login were already there). | `util/crypto.lua`, `auth/auth.lua` |
| H-16 Constant time, CSPRNG | Met | Unchanged. | - |
| H-17 Token purpose | Partial | Each purpose has its own key, HMAC(base, "lyn-key:" .. purpose), and signed tokens carry a `pur` claim checked on verify: `api` (Auth bearer tokens), `live` (Live hub tokens), `oauth-state`, `session` (session id signatures), `storage-url` (temporary URLs). A token for one purpose never verifies for another; a caller can't override `pur`. | `auth/signing.lua`, `auth/auth.lua`, `live/live.lua`, `auth/oauth.lua`, `auth/session.lua`, `storage/local_disk.lua` |
| H-18 Service mesh | Partial | Service tokens carry `bh` = sha256(METHOD, path, body), checked by `ServiceAuth.verify_request`; the mesh issues a fresh token per attempt. In production the service secret must be 32 bytes. | `service/service_auth.lua`, `service/mesh.lua` |
| H-19 Live channels | Partial | `job:{id}` channels of jobs without an owner are denied unless `Queue.job_guard` allows them (ids are sequential). Table events carry the filtered column names (`columns`), not the filter values (`where`). | `queue/queue.lua`, `live/live.lua` |
| H-20 OAuth | Partial | The state is also stored in the session and checked there: a state cookie works only in the session that started the flow, and only once. `OAuth.forget_state(res)` expires the cookie. | `auth/oauth.lua` |
| H-21 Mass assignment | Partial | `fillable`/`guarded` entries and input keys are compared trimmed, unquoted and case-folded, and keys that aren't identifiers are never filled (`IS_ADMIN` got past `guarded = { "is_admin" }`). | `db/model.lua` |
| H-22 SQL | Partial | A NUL byte in a bound string raises. The `boolean` argument of `where*` accepts only AND/OR. | `db/db.lua`, `db/query.lua` |
| H-23 Validation | Partial | An unknown rule raises `Unknown validation rule '...'`; a `min`/`max`/`between` argument that isn't a number raises. (Numeric `min`/`max` already compared values.) | `validation/validator.lua` |
| H-24 RPC arguments | Partial | RPC arguments are coerced to their `@param` types (`int`, `float`, `bool`, `string`, `table`); a value that doesn't fit is a 422. Unknown named arguments and extra positional arguments are a 400 (variadic functions excepted). | `runtime/server_registry.lua`, `compiler/analyzer.lua` |
| H-25 URL attributes | Met (notes) | Unchanged; see "Left open". | - |
| H-26 Prototype pollution | Met (note) | `runtime/lua.js`: `array_merge` copies own keys as data properties (`Object.assign` turned an own `__proto__` into the prototype); z-index layer lookups use `hasOwnProperty`. `runtime/dist` rebuilt. | `runtime/lua.js`, `runtime/dist/lua.json` |
| H-27 State JSON | Partial | U+2028/U+2029 are escaped in script-embedded JSON with `<`, `>`, `&`, `'`. | `util/json.lua` |
| H-28 SMTP | Partial | STARTTLS is used when the server offers it and the stream has `starttls()` (which must verify the certificate); a stream with `tls = true` counts as encrypted. AUTH over an unencrypted connection to a non-loopback host is refused (`allow_insecure_auth` to override); `require_tls` refuses any unencrypted send. `MAIL FROM`/`RCPT TO` addresses with `<`, `>`, spaces or controls are refused. | `mail/transports.lua` |
| H-29 Uploads | Partial | `store()` names files `<random>.<ext>` with the extension from the content (`safe_extension()`: png/jpg/gif/webp/pdf sniffed, zip-based documents, plain-text names only when the bytes aren't markup, else `bin`). Client names lose control characters and leading dots (`sanitize_name`), and `custom_name` is sanitized too. | `http/uploaded_file.lua` |
| H-30 Storage | Partial | `fs.write_private`/`fs.mkdir_private` (0600 files, 0700 dirs; the mode is set at `open`, with `O_EXCL|O_NOFOLLOW`): sessions, rate limits, token revocations, local storage (overridable `file_mode`/`dir_mode`), outbound temp files. `fs.mkdtemp` makes unpredictable 0700 dirs and never reuses one. S3 keys with empty, `.` or `..` segments, backslashes or controls are refused (`S3Disk.check_key`). The schedule lock dir moved from `/tmp/lyn_schedule_locks` to the project cache (CLI) or a private temp dir. | `util/fs.lua`, `storage/*.lua`, `auth/*.lua`, `schedule/schedule.lua`, `cli/application.lua` |
| H-31 Outbound HTTP | Partial (High) | Strict URL parsing (no userinfo, backslashes, spaces, controls; http/https only); non-canonical numeric hosts (`2130706433`, `127.1`, `0x7f000001`, `0177.0.0.1`) refused; every address the host resolves to (`getaddrinfo` via FFI) is checked against loopback, private, link-local, CGNAT, multicast, reserved and documentation ranges, IPv4-mapped/compatible IPv6 and NAT64/6to4-embedded IPv4; the connection is pinned to the checked address (`resolve`). curl gets everything through a 0600 config file in a private temp dir (`-q -K`), so headers, URL and body never reach argv; `max-redirs 0`, `proto =http,https`, connect and total timeouts. `fcc.gov`-style names are no longer mistaken for IPv6 ranges. | `http/outbound.lua`, `util/child_process.lua` |
| H-32 SECURITY.md | **Missing** | Added (GitHub private vulnerability reporting, supported versions, scope). | `SECURITY.md` |
| H-33 Dependabot | **Missing** | `.github/dependabot.yml`: npm and github-actions, weekly (no LuaRocks dependencies). | `.github/dependabot.yml` |
| H-34 .gitignore | Partial | Added `.env`, `.env.*` (`!.env.example`), `*.pem`, `*.key`, `*.p12`, `*.db`, `*.db-*`, `/storage/`, `examples/*/storage/`, `coverage/`. `lynlua new` writes an app `.gitignore` (secrets, `storage/`, SQLite files, `.lyn/` caches). | `.gitignore`, `ui/scaffold.lua` |
| H-35 Dependency audit | Met | `npm audit --package-lock-only`: 0 vulnerabilities. No Lua dependencies. | - |
| B1 Notify after COMMIT | Has bug (partial) | `Db.in_transaction` also asks SQLite (`sqlite3_get_autocommit`), so a transaction begun with raw `BEGIN` counts. `after_commit` hooks queued in a raw transaction run after its `COMMIT`/`END` and are dropped after `ROLLBACK` or an error that ends it. A framework transaction inside a raw one becomes a savepoint. `Live.publish` inside any transaction waits for the commit. | `db/db.lua`, `db/sqlite_ffi.lua`, `live/live.lua` |
| B2 Cron and DST | Has bug | `CronExpression:is_due(ts, tz)` follows Vixie cron (Lyn PHP's rules): a fixed-time entry doesn't run again in a repeated hour, and runs in the first minute after a skipped one; `*`-minute/hour entries follow the real clock. Transitions are found by comparing UTC offsets (no transition list). The zone: `Schedule.timezone(tz)`, `Task:timezone(tz)` or `LYN_SCHEDULE_TZ`, else the process zone. Day-of-month and day-of-week are ORed when both are restricted (Vixie). | `schedule/cron_expression.lua`, `schedule/schedule.lua` |
| B3 Child processes | Partial | New `lyn.util.child_process`: a missing or non-executable binary raises an error naming it; the exit status is captured (LuaJIT's `popen():close()` is always true); every run has a deadline (coreutils `timeout`, else perl `alarm`). Used by `Outbound` (curl) and `BrowserSession` (node; it reported failures as success). The HMR test runs the current interpreter and shows the child's stderr when it fails. | `util/child_process.lua`, `http/outbound.lua`, `testing/browser_session.lua`, `tests/test_studio_admin_hmr_dev.lua` |
| B4 Process-wide caches | Has bug | `Db.on_change` listeners: `Db.connect`, `register`, `disconnect` and `reset` clear the "tables ready" flags of Queue, Live and Permissions (and Permissions' user cache). New `Lyn.reset_all()` resets every module (DB, session, auth, signing keys, permissions, queue, live, schedule, storage, mail, mesh, service auth, OAuth, rate limiter, outbound, security settings, request limits, runtime caches, config, env). | `db/db.lua`, `queue/queue.lua`, `live/live.lua`, `permissions.lua`, `init.lua` |
| B5 Versions and CI | Has bug | Tests no longer hard-code `/Volumes/...` (root from the harness's own path) and the demo apps run from a temp copy of `examples/` (they wrote into the checkout's example databases). `tests/run.lua` is the plain runner. `ffi.load` falls back to `libsqlite3.so.0` (or `LYN_SQLITE_LIB`). `fs` falls back to `__xstat`/`__lxstat` on glibc < 2.33. CI added. Only Homebrew LuaJIT 2.1 (rolling) is installed here, so that is the only version run locally; CI adds Ubuntu's packaged LuaJIT and the v2.1 branch built from source. | `tests/harness.lua`, `tests/run.lua`, `tests/suites.lua`, `db/sqlite_ffi.lua`, `util/fs.lua`, `.github/workflows/tests.yml` |

### CI and the coverage gate

`.github/workflows/tests.yml` runs on push to main, pull requests and manual dispatch:

- `test`: `luajit tests/run.lua` and `node tests/test_browser_js_runtime.mjs` on Ubuntu's LuaJIT, LuaJIT v2.1 built from
  source (ubuntu-latest), and Homebrew LuaJIT (macos-latest); then checks that the tests left the working tree
  untouched (ignored files included). There is no PUC Lua 5.x job: Lyn Lua needs LuaJIT's FFI, `bit` and `jit.util`.
- `runtime-dist`: `npm ci`, `node runtime/build.mjs`, `git diff --exit-code runtime/dist`.
- `coverage`: `luajit tests/coverage.lua --min=0`, report only, uploaded as an artifact.

**The 98% coverage gate is not what CI gates on.** `tests/coverage.lua` still defaults to 98%, but line coverage is
about 84% (83.64% at the audit, before this change), so a gated job could never pass. CI's pass/fail is the test
suite; coverage is reported. README's command list now says so. Raising coverage to the gate (lowest: `routing/endpoints.lua`,
`project.lua`, `testing/test_response.lua`, `server_registry.lua`, `html.lua`) is left open.

## Upgrade notes (behaviour changes)

- **APP_KEY in production.** `App.new` and every signer raise in production (`LYN_ENV`/`APP_ENV` = production) without
  `APP_KEY` (or `LYN_APP_KEY`) of at least 32 bytes. Generate one with `openssl rand -hex 32`. In dev, a missing key
  still works (one random key per process).
- **Everything signed before is invalid once.** Keys are now derived per purpose and tokens carry a purpose: existing
  session cookies (users sign in again), API bearer tokens (re-issue), Live hub tokens, OAuth state cookies (a flow in
  progress during the deploy restarts) and temporary storage URLs (re-generate) stop verifying.
- **CSRF on endpoints.** `@route('POST'|'PUT'|'PATCH'|'DELETE', ...)` endpoints refuse cross-site browser requests
  with 403. Same-origin pages, the browser runtime, server-to-server calls without browser headers and Bearer-only
  API clients are unaffected. A real cross-origin API: add `-- @csrf(false)` or list the caller in
  `App.new(p, { allowed_origins = { "https://..." } })` / `LYN_ALLOWED_ORIGINS`. Pages may also send the
  `X-CSRF-Token` header from `<meta name="csrf-token">`.
- **Redirects.** `Response.redirect(url)` and `Page.redirect(url)` send anything that isn't a local path to `/` (and log
  it). Use `Response.redirect_external(url)` / `Page.redirect_external(url)`, or allow the host with
  `redirect_hosts` / `LYN_REDIRECT_HOSTS`.
- **Passwords.** New hashes use 600,000 iterations. Old hashes still verify and are upgraded on the next login.
  Install OpenSSL's libcrypto (it is on almost every system) or hashing takes ~5 s in pure Lua (a warning is printed);
  `LYN_PBKDF2_ITERATIONS` still overrides. Stored hashes claiming more than 5,000,000 iterations are refused.
- **Body limits.** Request bodies over 10 MiB (forms, uploads) or 1 MiB (JSON) get 413, and multipart bodies over
  1,000 parts get 413. Raise them with `max_body_bytes` / `max_json_bytes` (or the `LYN_MAX_*` variables). An RPC
  `max_body_bytes` above 1 MiB also needs `max_json_bytes` raised.
- **Behind a proxy.** Set `trusted_proxies` / `LYN_TRUSTED_PROXIES` (IPs or CIDR). The client IP is now the rightmost
  untrusted `X-Forwarded-For` entry, and `X-Forwarded-Proto` is ignored from anyone else (it affects `Secure` cookies
  and HSTS). `Request.trust_proxies` raises on an entry that isn't an IP or CIDR.
- **HSTS** is opt-in: `App.new(p, { hsts = true })` or `LYN_HSTS=1` (it was sent whenever any client said
  `X-Forwarded-Proto: https`). `Cross-Origin-Opener-Policy: same-origin` is a new default header (pass `""` in
  `SecurityHeaders.new` overrides to drop it, e.g. for OAuth popups that need `window.opener`).
- **Cookies.** The session cookie is `Secure` in production. `Response:with_cookie` raises on a value with `;`, `,`,
  spaces or quotes: encode such values first.
- **Static files.** Dotfiles and dot-directories in `public/` return 404, except `/.well-known/`.
- **Middleware.** An `@middleware('name')` that was never registered is a 500 instead of being ignored.
- **RPC.** Arguments are coerced to their `@param` types (422 when they don't fit); extra positional or unknown named
  arguments are a 400. Each `@rate_limit` RPC now has its own counter.
- **Validation.** A misspelt rule or a non-numeric `min`/`max`/`between` argument raises.
- **Models.** `fillable`/`guarded` match case-insensitively (`guarded = { "is_admin" }` also guards `IS_ADMIN`).
- **SQL.** A string parameter containing a NUL byte raises. `where(..., boolean)` accepts only AND/OR.
- **Live / queue.** Progress channels of jobs without an owner are private: open them with `Queue.job_guard(fn)`.
  Table events carry `ctx.columns` instead of `ctx.where`. `Live.publish` inside a transaction (including raw
  `BEGIN`) is delivered after `COMMIT` and returns `{ pending = true, ... }`.
- **Uploads.** `UploadedFile:store()` picks the extension from the content (an HTML file named `.png` is stored as
  `.bin`); `custom_name` is reduced to a safe base name.
- **File permissions.** Sessions, rate-limit buckets, revocations and local storage files are created 0600 in 0700
  directories (existing directories keep their mode). If a web server reads a `LocalDisk` directory directly, pass
  `file_mode`/`dir_mode`.
- **S3.** Keys with `.`/`..`/empty segments, backslashes or control characters raise.
- **SMTP.** AUTH over an unencrypted connection to a non-loopback host raises: give the transport a TLS stream
  (`stream.tls = true`) or a stream with `starttls()` that verifies the certificate, or set `allow_insecure_auth`
  for a trusted relay. Addresses with `<`, `>`, spaces or control characters are refused.
- **Outbound.** URLs with credentials, numeric host forms, and hosts resolving to any private address are refused;
  redirects are never followed. Internal services need `allow_private = true` (the mesh already sets it).
- **Service mesh.** Tokens must carry the request hash (`bh`): upgrade all nodes together. The service secret must be
  32 bytes in production.
- **OAuth.** The state lives in the session too: the callback must run in the browser session that started the flow.
  Call `OAuth.forget_state(res)` on the callback response to expire the cookie.
- **Scheduler.** Due times follow DST rules in `Schedule.timezone()` / `LYN_SCHEDULE_TZ` (default: the process zone).
  A schedule restricting both day-of-month and day-of-week now runs when either matches (Vixie cron).
  `without_overlapping()` locks live in the project cache (`schedule-locks/`) under the CLI.
- **Errors.** Unexpected errors are written to stderr when no `error_reporter` is configured.
- **Tests and workers.** `Lyn.reset_all()` resets every module. `Db.connect`/`reset` now clear the "tables ready"
  flags, so a fresh database gets its framework tables again.

## Left open

- **Docs** (`docs/` was being rewritten in parallel and was not edited here). Pages that now describe old behaviour or
  miss new API: redirects (`redirect_external`, `redirect_hosts`), endpoints (`@csrf(false)`, `allowed_origins`),
  configuration (`APP_KEY` rule, `trusted_proxies`, `hsts`, body limits, `LYN_*` variables), auth (600k PBKDF2 and
  libcrypto, token purposes), live/queue (owner-less job channels, `ctx.columns`), scheduler (`timezone`, DST, Vixie
  day rule), mail (SMTP TLS options), storage (`file_mode`, S3 key rules), uploads (`safe_extension`), testing
  (`tests/run.lua`, `Lyn.reset_all()`, the 98% figure).
- **Coverage gate.** About 84% against the 98% default; CI reports it but doesn't gate on it (see above).
- **SMTP TLS itself.** Lyn Lua has no TLS socket of its own (zero dependencies). The transport now refuses to leak
  credentials and uses STARTTLS when the app's stream supports it; shipping a TLS stream (OpenResty `ngx.socket` with
  `sslhandshake(verify)`, or a libssl FFI binding) is left to a follow-up.
- **H-25 notes** (same as Lyn PHP): `data:image/svg+xml` is allowed on any tag's `src` (it runs in an opaque origin);
  `imagesrcset` and `<object data>` are not treated as URL attributes.
- **H-24 note.** All component props are still serialized into the page's state JSON, including ones a handler only
  reads on the server.
- **H-18 replay cache** is per process; split nodes behind a load balancer each keep their own.
- **Older runtimes.** Only Homebrew's LuaJIT 2.1 (rolling) is installed here; Ubuntu's packaged LuaJIT and the v2.1
  branch run on CI only. The FFI `stat` struct offsets cover macOS, Linux x86_64 and Linux arm64 (as before).
- **Outbound through an HTTP proxy.** If `HTTP(S)_PROXY` is set, curl connects to the proxy and the address pin
  doesn't apply; the proxy must enforce its own egress rules.
