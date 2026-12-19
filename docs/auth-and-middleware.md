# Auth, Sessions, OAuth 2.0 PKCE & Middleware

Security should be built in by default, not bolted on as an afterthought. Lyn Lua implements all cryptography in pure LuaJIT (`lyn.util.crypto`: SHA-256, SHA-1, HMAC-SHA256, PBKDF2-HMAC-SHA256, constant-time comparison, Base64URL, UUIDv4) with zero external packages. PBKDF2 uses OpenSSL's `libcrypto` through the FFI when it is installed (about 45 ms a hash) and pure Lua otherwise (seconds, with a warning).

## What You Will Learn

- How `Auth` hashes passwords with PBKDF2, prevents user-enumeration timing attacks, and authenticates session users and stateless Bearer tokens.
- How `Session` signs `HttpOnly; SameSite=Lax` cookies, rotates session IDs on login, handles flash messages, and provides CSRF tokens.
- How `OAuth` implements OAuth 2.0 + PKCE (`S256`) for GitHub, Google, Discord, Microsoft, and custom OIDC providers.
- How to enforce `-- @auth`, `-- @rate_limit`, `-- @middleware`, and `-- @permission` on pages, endpoints, and RPCs.
- How `RateLimiter`, `Cors`, `SecurityHeaders`, `Pipeline`, and SSRF-guarded `Outbound` protect your app.
- How `APP_KEY`, per-purpose signing keys and `trusted_proxies` work in production (and what changed when upgrading: see [Upgrading](upgrading.md)).

---

## 1. Password Hashing & Session Login (`lyn.auth.auth`, `lyn.auth.session`)

Configure `Auth` and `Session` in `bootstrap.lua`:

```lua
-- bootstrap.lua
local Auth = require("lyn.auth.auth")
local Session = require("lyn.auth.session")
local Permissions = require("lyn.permissions")
local fs = require("lyn.util.fs")

Session.configure({
  cookie_name = "lyn_session",
  ttl = 7200,                                       -- 2 hours
  same_site = "Lax",
  directory = fs.join(project.root, "storage", "sessions"), -- file-backed persistence across restarts
})

Auth.configure({
  table = "users",
  id_column = "id",
  identity_column = "email",
  password_column = "password_hash",
  login_redirect = "/login",
  pbkdf2_iterations = 600000,                       -- the default; leave it out to let LYN_PBKDF2_ITERATIONS decide
})

-- Define authorization gates (used by `-- @auth('admin')` and `Auth.can('admin')`)
Auth.define_gate("admin", function(user)
  return user and (user.role == "admin" or Permissions.allowed("admin.access", user))
end)
```

### Registering, Signing In & Signing Out

```lua
-- ui/pages/login.lynl
local Auth = require("lyn.auth.auth")

-- @rate_limit(10, 60)
function register_account(name, email, password)
  local v = validate(
    { name = trim(tostring(name or "")), email = string.lower(trim(tostring(email or ""))), password = password },
    { name = "required|min:2|max:80", email = "required|email|unique:users,email", password = "required|string|min:8" }
  )
  local id = db("users"):insert_get_id({
    name = v.name,
    email = v.email,
    password_hash = Auth.hash(v.password), -- PBKDF2-HMAC-SHA256 with random salt
    role = "member",
  })
  local user = db("users"):select("id", "name", "email", "role"):find(id)
  Auth.login(user) -- regenerates session ID automatically to prevent session fixation!
  return { ok = true, user = user }
end

-- @rate_limit(10, 60)
function login_account(email, password)
  local user = Auth.attempt(string.lower(trim(tostring(email or ""))), tostring(password or ""))
  if not user then
    RpcError.raise("Invalid email or password", 401)
  end
  return { ok = true, name = user.name, role = user.role }
end

function logout_account()
  Auth.logout() -- clears auth session and invalidates old session ID
  return { ok = true }
end

-- @route('/login')
function LoginPage()
  Page.title("Sign In")
  local email = ""
  local password = ""
  local err = ""

  local function submit(e)
    e.preventDefault()
    local res = login_account(email, password)
    if res and res.ok then
      navigate("/", { reload = true }) -- full reload refreshes persistent Layout header!
    end
  end

  return (
    <main>
      <h1>Sign In</h1>
      <form onSubmit={submit}>
        <input type="email" value={email} placeholder="Email" onInput={function(e) email = e.target.value end} />
        <input type="password" value={password} placeholder="Password" onInput={function(e) password = e.target.value end} />
        <button type="submit">Sign In</button>
      </form>
      {err ~= "" and <p class="error">{err}</p> or nil}
    </main>
  )
end
```

### Security Features Built Into `Auth` & `Session`

- **Constant-time dummy hash check**: When `Auth.attempt(email, pw)` does not find a matching email, it still verifies against a dummy PBKDF2 hash so attackers cannot tell valid emails from invalid ones by response time.
- **Automatic rehashing**: If you raise `pbkdf2_iterations`, `Auth.attempt` automatically rehashes older hashes on the user's next successful login.
- **A new password ends old sessions**: a session remembers a fingerprint of the account's password hash from sign-in. When the hash changes, every session signed in before is a guest again. To keep the person who changed it signed in, call `Auth.login(user)` after the update. `Auth.id()` and `Auth.user()` are `nil` for deleted accounts.
- **HMAC-signed session cookies**: Cookie value is `<sid>.<signature>`, signed with a key derived from `APP_KEY` for sessions only (API tokens, Live tokens, OAuth state and storage URLs each have their own, so one never passes for another), with `HttpOnly`, `SameSite=Lax`, and automatic `Secure` in production, with `APP_URL=https://...`, or on an HTTPS request (TLS, or `X-Forwarded-Proto` from a trusted proxy).
- **Session flash messages & CSRF**: `Session.flash("notice", "Saved!")`, `Session.get_flash("notice")`, `Session.csrf_token()`, and `Session.verify_csrf(tok)`.
- **Sessions hand out copies**: `Session.get("cart")` returns the stored value; after changing a table you read, store it again with `Session.put("cart", cart)`.

### Password Hashing Speed (`libcrypto`)

A password hash is meant to be slow, so that someone who steals your `users` table can't try billions of guesses. `Auth.hash` runs PBKDF2-HMAC-SHA256 **600,000 times** (the current OWASP advice) and stores the count in the hash (`$lyn$pbkdf2-sha256$600000$...`), so you can raise it later without breaking old hashes.

That much work is only fast in native code. When OpenSSL's `libcrypto` can be loaded through the FFI, one hash takes about 45 ms; without it, Lyn Lua falls back to pure Lua, which takes about 5 seconds, and prints once:

```text
[lyn] libcrypto not found: PBKDF2 runs in pure Lua (~5 s per password hash at 600k iterations). Install OpenSSL (libcrypto) or set LYN_LIBCRYPTO.
```

- **Linux**: `libcrypto.so.3` (package `libssl3` or `openssl-libs`) is almost always installed already.
- **macOS**: `brew install openssl@3`. The system's `/usr/lib/libcrypto.dylib` is never loaded (it aborts the process).
- **Elsewhere**: set `LYN_LIBCRYPTO=/path/to/libcrypto.so`. `LYN_LIBCRYPTO=none` forces pure Lua.

Check it from a script with `require("lyn.util.crypto").has_native_pbkdf2()`.

Hashes made with fewer iterations (older builds used 20,000) still verify, and `Auth.attempt` re-hashes them at the next successful sign-in. A stored hash that claims more than 5,000,000 iterations is refused, so a planted hash can't make sign-in hang. `LYN_PBKDF2_ITERATIONS` (or `pbkdf2_iterations`) overrides the count, for example to make tests fast.

### Token Purposes

`APP_KEY` is never used directly. Each kind of signed value gets its own key, `HMAC(APP_KEY, "lyn-key:" .. purpose)`, and signed tokens also carry the purpose in a `pur` claim:

| Purpose | What is signed |
| --- | --- |
| `session` | The session cookie |
| `api` | Bearer tokens from `Auth.issue_token` |
| `live` | Live hub tokens (`Live.sign_token`) |
| `oauth-state` | The OAuth state cookie |
| `storage-url` | `Storage.temporary_url` links |

So a value signed for one purpose never passes for another: a temporary download link can't be replayed as a session cookie, and a caller can't set `pur` in the claims to change it. Values signed by builds before v0.1.0 have no purpose and stop verifying once (users sign in again). Changing `APP_KEY` invalidates all of them too, so keep it the same on every server and across deploys.

---

## 2. Stateless Bearer Tokens & Revocation (`TokenRevocations`)

For mobile apps and REST APIs, issue signed HMAC Bearer tokens with per-token `jti` IDs and instant revocation (`lyn.auth.token_revocations`):

```lua
local Auth = require("lyn.auth.auth")
local TokenRevocations = require("lyn.auth.token_revocations")
local fs = require("lyn.util.fs")

-- In bootstrap.lua (file-backed so revocations survive restarts):
Auth.configure({
  revocations = TokenRevocations.new(fs.join(project.root, "storage", "revocations")),
})

-- Issue a 24-hour Bearer token on API login:
-- @route('POST', '/api/auth/token')
-- @rate_limit(10, 60)
function api_issue_token(email, password)
  local user = Auth.attempt(email, password)
  if not user then RpcError.raise("Invalid credentials", 401) end
  local token, claims = Auth.issue_token(user, { ttl = 86400, claims = { scope = "api" } })
  return { ok = true, token = token, expires_at = claims.exp }
end

-- Verify Bearer token inside middleware or endpoint:
local user, claims = Auth.use_stateless_token(req)

-- Revoke one token (logout) or revoke ALL tokens for a user (password change / compromise):
Auth.revoke_token(token)
Auth.revoke_user_tokens(user.id)
```

### Type, Audience and Leeway

```lua
-- A link that resets a password, good for one hour
local token = Auth.issue_token(user, { type = "password-reset", ttl = 3600 })
local claims, why = Auth.verify_token(token, { type = "password-reset" })

-- A sign-in for one API only
local api_token = Auth.issue_token(user, { audience = "billing" })
local signed_in = Auth.use_stateless_token(req, { audience = "billing" })
```

- **Type**: without `type`, a token is a sign-in (`"access"`), and only those pass `Auth.use_stateless_token`. A reset token can't sign anyone in, and a sign-in token can't reset a password.
- **Audience**: a token that names one is refused everywhere that doesn't ask for exactly that one, and a check that asks for one refuses tokens without it.
- **Leeway**: `verify_token` allows clocks to differ by 30 seconds, for `exp`, `iat` and `nbf` (`not_before` in `issue_token`). Pass `leeway = 0` to be strict; 300 is the most.

A verified token can be used again until it expires. Call `Auth.revoke_token(token)` after a one-time token did its work.

---

## 3. OAuth 2.0 + PKCE (`S256`) Social Sign-In (`lyn.auth.oauth`)

`lyn.auth.oauth` ships built-in presets for **GitHub**, **Google**, **Discord**, and **Microsoft**, plus custom OpenID Connect (`OAuth.register(...)`). It enforces PKCE `code_challenge_method=S256`, HMAC-signed state cookies (`_lyn_oauth_state`, 10-minute TTL), constant-time state verification, and verified-email checks (`require_verified_email = true` by default).

```lua
-- bootstrap.lua
local OAuth = require("lyn.auth.oauth")
local Env = require("lyn.config.env")

OAuth.github({
  client_id = Env.get("GITHUB_CLIENT_ID", ""),
  client_secret = Env.get("GITHUB_CLIENT_SECRET", ""),
  redirect_uri = Env.get("APP_URL", "http://127.0.0.1:8000") .. "/auth/github/callback",
})

OAuth.google({
  client_id = Env.get("GOOGLE_CLIENT_ID", ""),
  client_secret = Env.get("GOOGLE_CLIENT_SECRET", ""),
  redirect_uri = Env.get("APP_URL", "http://127.0.0.1:8000") .. "/auth/google/callback",
})
```

```lua
-- ui/api/oauth.lynl
local OAuth = require("lyn.auth.oauth")
local Auth = require("lyn.auth.auth")
local Response = require("lyn.http.response")

-- @route('GET', '/auth/{provider}')
-- @param provider string
-- @param req Request
function oauth_start(provider, req)
  return OAuth.redirect(provider, req)
end

-- @route('GET', '/auth/{provider}/callback')
-- @param provider string
-- @param req Request
function oauth_callback(provider, req)
  local profile, err = OAuth.callback(provider, req)
  if not profile then
    RpcError.raise(err or "OAuth login failed", 401)
  end
  -- Look up or create local user by verified email
  local user = db("users"):where("email", profile.email):first()
  if not user then
    local id = db("users"):insert_get_id({
      name = profile.name,
      email = profile.email,
      password_hash = Auth.hash(require("lyn.util.crypto").random_hex(24)),
      role = "member",
    })
    user = db("users"):find(id)
  end
  Auth.login(user)
  -- Expire the one-time state cookie on the way out
  return OAuth.forget_state(Response.redirect("/", 302))
end
```

### Finishing the OAuth Callback

- **The state works once, in one browser session.** `OAuth.redirect` stores the state in a signed cookie *and* in the session. `OAuth.callback` accepts it only in the session that started the flow, and only once, so a link that carries someone else's state is refused (`"OAuth state does not belong to this session (or was already used)"`). Call `OAuth.forget_state(res)` on the callback's response to expire the cookie.
- **Leaving for the provider is a deliberate external redirect**: `OAuth.redirect` uses `Response.redirect_external`, so it works without `redirect_hosts`.
- **The profile must have an account id** (`profile.id`, from the provider's `sub` or `id`); a provider answer without one is refused. Prefer storing `profile.provider` and `profile.id` on the user and looking them up by those, because an email address can change hands.

---

## 4. Annotations, Middleware Pipeline, CORS & Security Headers

### Function Annotations

Stack any combination of annotations directly above pages, endpoints, or RPCs:

```lua
-- @route('POST', '/api/billing/refund')
-- @auth('admin')
-- @permission('billing.refund', label='Refund Invoices', group='Billing')
-- @rate_limit(20, 60)
-- @middleware('cors', 'audit_log')
function api_refund_invoice(invoice_id)
  ...
end
```

`Attributes` (`lyn.http.attributes`) enforces them in order: rate limit (`429` with `Retry-After`) -> authentication & ability gate (`401`/`403` or page redirect) -> granular RBAC `-- @permission` (`401`/`403`) -> named middlewares.

### Middleware for Every Request (`project:use`)

```lua
-- bootstrap.lua
local Cors = require("lyn.http.cors")

return function(project)
  project:use(
    Cors.new({ allowed_origins = { "https://app.example.com" }, credentials = true }),
    function(req, next_fn)
      if req.path:sub(1, 5) == "/api/" then Auth.use_stateless_token(req) end -- bearer tokens on the API
      return next_fn(req)
    end
  )
end
```

A middleware is a function `function(req, next_fn) ... return next_fn(req) end`, or a table with `:handle(req, next_fn)`; the first one is the outermost. They run for pages, endpoints, server functions, live updates and files in `public/`, under `lynlua serve`, OpenResty and in tests; only Lyn's own browser files, Studio, hot reloading and the admin console stay outside. In your own start script, `app:use(...)` adds more after them.

### Middleware for One Route or One Folder (`@middleware`)

```lua
-- bootstrap.lua
local Attributes = require("lyn.http.attributes")

return function(project)
  Attributes.register_middleware("members", function(req, next_fn)
    if Auth.guest() then return Response.redirect("/login") end
    return next_fn(req)
  end)
end
```

```jsx
-- ui/pages/members/Layout.lynl: runs for every page in ui/pages/members/ and the folders in it
-- @middleware('members')
function MembersLayout(children)
  return (<main>{children}</main>)
end
```

Write `-- @middleware('members')` above a page, an endpoint or a server function to guard only that one. On a layout it guards the **pages** in the folder, outer layouts first and each name once; the server functions those pages call are routes of their own, so each needs its own guard.

Register named middleware in `bootstrap.lua`, before the first request. A route whose `-- @middleware('name')` was never registered answers `500` and logs `Unknown middleware 'name'`: the guard you wrote is missing, so the route fails closed instead of running unprotected.

`Cors.new` checks its options: a misspelled option, or `"*"` (any origin) together with `credentials = true`, raises when the app starts. Origins are compared exactly (scheme, host and port), `null` never matches, and responses carry `Vary: Origin`.

### Default Security Headers (`lyn.http.security_headers`)

`App` applies `SecurityHeaders` automatically to every response (opt out with `app:without_security_headers()` or customize by passing your own `SecurityHeaders.new(overrides)` to `project:use(...)`):

| Header | Default Value |
| --- | --- |
| `X-Content-Type-Options` | `nosniff` |
| `X-Frame-Options` | `SAMEORIGIN` |
| `Referrer-Policy` | `strict-origin-when-cross-origin` |
| `Permissions-Policy` | `geolocation=(), microphone=(), camera=()` |
| `Cross-Origin-Opener-Policy` | `same-origin` |
| `Strict-Transport-Security` | off; `Lyn.App.new(project, { hsts = true })` or `LYN_HSTS=1` sends `max-age=31536000; includeSubDomains` on HTTPS |

Responses to a request with a cookie or `Authorization` header, or that set a cookie, also get `Cache-Control: private, no-cache` unless the handler sets its own, so a shared cache never hands one visitor's page to another.

### Changing a Default Header

To change one default, add your own `SecurityHeaders` middleware: when the app sees one in `project:use(...)` or `app:use(...)`, it doesn't add its own. A value of `""` removes a header. For example, an OAuth or payment popup that talks back through `window.opener` needs a looser opener policy:

```lua
local SecurityHeaders = require("lyn.http.security_headers")

project:use(SecurityHeaders.new( -- in bootstrap.lua
  { ["Cross-Origin-Opener-Policy"] = "same-origin-allow-popups" },
  { hsts = true } -- your own middleware doesn't read App.new's hsts option, so pass it here
))
```

HSTS tells browsers to use HTTPS for your domain for a year, so turn it on only when every subdomain serves HTTPS. Even then it is sent only on HTTPS requests: a TLS connection, or `X-Forwarded-Proto: https` from a [trusted proxy](#running-behind-a-proxy-trusted_proxies).

### App Security Options

Options of `Lyn.App.new(project, opts)`, each with an environment variable:

| Option | Variable | Meaning |
| --- | --- | --- |
| `trusted_proxies` | `LYN_TRUSTED_PROXIES` | IPs or CIDR ranges whose `X-Forwarded-For` / `X-Forwarded-Proto` count. Ignored from anyone else. |
| `allowed_origins` | `LYN_ALLOWED_ORIGINS` | Other origins that may send state-changing requests to endpoints. |
| `redirect_hosts` | `LYN_REDIRECT_HOSTS` | Other hosts `Response.redirect` / `Page.redirect` may go to. |
| `max_body_bytes` | `LYN_MAX_BODY_BYTES` | Forms and uploads, 10 MiB by default (`413` above). |
| `max_json_bytes` | `LYN_MAX_JSON_BYTES` | JSON bodies, 1 MiB by default. |
| `hsts` | `LYN_HSTS` | See above. |

Environment variables take comma-separated lists (`LYN_TRUSTED_PROXIES=10.0.0.0/8,fd00::/8`); an option passed to `App.new` wins over its variable. `./bin/lynlua serve` creates the app without options, so there you use the variables. They can live in the project's `.env`: `App.new` loads it before it reads them (and checks `APP_KEY`). A variable already set in the real environment of the server process (`export`, systemd `Environment=`, `docker run -e`) wins over `.env`. In production `APP_KEY` (32 bytes or more, for example from `openssl rand -hex 32`) is required: the app refuses to start without it. Every variable Lyn reads is listed in [Getting Started](getting-started.md#environment-variables-lyn-reads).

### Running Behind a Proxy (`trusted_proxies`)

Behind nginx, Caddy or a cloud load balancer, every connection comes from the proxy. The proxy tells you who the visitor is in `X-Forwarded-For` and whether they used HTTPS in `X-Forwarded-Proto`. But any client can send those headers too, so Lyn Lua believes them only when the connection comes from an address you trust:

```lua
local app = Lyn.App.new(project, {
  trusted_proxies = { "127.0.0.1", "10.0.0.0/8" }, -- or LYN_TRUSTED_PROXIES=127.0.0.1,10.0.0.0/8
})
```

- **`req.ip`** is then read from `X-Forwarded-For` **right to left**: the first address that isn't a trusted proxy is the client. (The leftmost entry is whatever the client wrote, so it is never trusted.)
- **`X-Forwarded-Proto: https`** from a trusted proxy marks the request as HTTPS, which makes the session cookie `Secure` and allows HSTS.
- Without `trusted_proxies`, both headers are ignored: `req.ip` is the proxy, so all visitors share one `@rate_limit` budget. An entry that isn't an IP or CIDR range raises at startup, and `Security.trust_proxies(list)` called later with a bad entry raises without changing the list in force.
- A request that a proxy forwarded for someone else is never "local": Studio, HMR and the admin quick sign-in refuse it.

### Where the guard annotations work

| Target | `@auth`, `@permission` | `@middleware`, `@rate_limit` |
| --- | --- | --- |
| Page, endpoint, RPC (also in a batch), admin function called from the console | refused with a redirect, `401`, `403` | refused, `429` |
| Component inside a page | not rendered (a `@permission` fallback is shown) | compile error |
| `Layout` | `@permission` hides the layout and the page in it; `@auth` is a compile error: put it on the pages | `@middleware` runs for every page in the folder; `@rate_limit` is a compile error |
| `NotFound` | `@permission` hides it; `@auth` is a compile error | compile error |
| A server function your own Lua code calls, also `live(get_orders())` while a page renders | runs: guards check calls from outside, so guard the page too | runs |
| A server function only your own code can reach | compile error | compile error |

When a `@middleware` refuses an RPC (it returns a response with status `400` or more instead of calling `next`), the browser's call fails with that status and the middleware's message: the `error` of a JSON response (`Response.json({ error = "Upgrade to export" }, 402)`) or the text of a plain-text one. Other bodies (HTML) give the status's general text (`Forbidden`, `Too Many Requests`, ...).

An annotation that could not do anything is a **compile error**, so nothing is left open by accident: a misspelled one (`-- @atuh`), one separated from its function by a blank line or other code, one above a `local function`, `--- @auth`, unknown options, constants (`-- @auth(ADMIN)`), surplus arguments, text after it (`-- @auth('admin') -- staff`), or an `@auth` redirect that isn't a path on your site (`-- @auth(redirect='https://...')`, which would send guests to `/`).

A component with a guard can't be used inside markup that changes in the browser (`{open and <Salaries /> or ...}`): its content would be part of the page's JavaScript, for everyone. Render it outside that expression, or fetch the data from a guarded server function.

In middleware, `req.path` never ends in `/` (except `/` itself), the same as for the router; `req.uri` is what the browser sent.

---

## 5. Rate Limiting (`lyn.auth.rate_limiter`) & SSRF-Safe `Outbound` (`lyn.http.outbound`)

### RateLimiter

`-- @rate_limit` counts per route and client address: other spellings of a path (`/api/x/`) and other path values (`/api/users/2`) share one budget, and an IPv6 `/64` is one address.

Fixed-window rate limiting with atomic POSIX `flock` persistence under `<cacheDir>/ratelimit` (shared across concurrent processes!):

```lua
local RateLimiter = require("lyn.auth.rate_limiter")

local key = "reset:" .. email
if not RateLimiter.attempt(key, 5, 300) then
  local wait = RateLimiter.available_in(key)
  RpcError.raise("Too many password reset requests. Wait " .. tostring(wait) .. "s.", 429)
end
-- Also available: RateLimiter.hit(key, decay), RateLimiter.remaining(key, max),
-- RateLimiter.too_many_attempts(key, max), RateLimiter.clear(key)
```

### SSRF-Safe Outbound HTTP (`lyn.http.outbound`)

Whenever your server calls an external webhook or API URL (especially one supplied by a user), use `Outbound` instead of raw `io.popen("curl ...")`. `Outbound` blocks loopback and private RFC 1918 / link-local IP ranges (`localhost`, `127.0.0.0/8`, `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `169.254.0.0/16` cloud metadata, `100.64.0.0/10`, `::1`, `fe80::`, `fc00::/7`) by default, for every address the host resolves to, never follows redirects, and refuses answers over 32 MiB (`max_bytes`) to prevent **SSRF (Server-Side Request Forgery)**:

```lua
local Outbound = require("lyn.http.outbound")

local res, err = Outbound.post("https://hooks.example.com/notify", json_encode({ event = "paid" }), {
  headers = { ["Content-Type"] = "application/json" },
  timeout = 5,
})
if not res then
  -- err says why, e.g. "Outbound request to private/loopback address is blocked: hooks.example.com -> 10.0.0.5"
  RpcError.raise("Webhook failed", 502)
end
-- In tests, mock all outbound calls with `Outbound.use_sender(fn)` and `Outbound.reset()`.
```

What `Outbound` checks before it connects:

- **The URL**: `http` or `https` only; no credentials (`https://user:pw@host`), backslashes, spaces or control characters; no numeric host tricks (`http://2130706433/`, `http://127.1/`, hex or octal forms).
- **Every address the host resolves to**, IPv4 and IPv6 (including IPv4 hidden inside IPv6), against the private ranges above plus multicast, reserved and documentation ranges. The connection is then pinned to the checked address, so DNS can't change in between.
- **The answer**: redirects are never followed (call the final URL), timeouts always apply, and an answer over 32 MiB is refused (`max_bytes` changes it).

To call your own internal service on purpose, pass `allow_private = true` on that one call (the service mesh does). Never pass it for a URL a user typed. `Outbound` runs `curl`, which must be on `PATH`; headers and bodies reach it through a private temporary file, never the command line. If `HTTP_PROXY`/`HTTPS_PROXY` is set, curl connects to the proxy and the address pin doesn't apply, so the proxy must enforce its own rules.

## Common Mistakes & Troubleshooting

- **Sessions disappear every time you restart the server**: Call `Session.configure({ directory = fs.join(project.root, "storage", "sessions") })` in `bootstrap.lua` and set a stable `APP_KEY` (32+ bytes) in `.env` so HMAC signatures stay valid across restarts!
- **`Cors.new: credentials = true needs allowed_origins ...`**: any origin together with cookies would let every website read your visitors' data, so it is an error. List the exact origins. Misspelled options are errors too; `null` never matches.
- **`Auth.user()` returns `nil` on API requests with a Bearer header**: Remember to call `Auth.use_stateless_token(req)` in a global middleware (or inside the endpoint) for stateless API routes.
- **Every user was signed out after upgrading, or API tokens stopped working**: tokens from builds before v0.1.0 have no [purpose](#token-purposes). Users sign in again; issue new API tokens. See [Upgrading](upgrading.md).
- **Sign-in takes seconds**: `libcrypto` isn't loaded; see [Password Hashing Speed](#password-hashing-speed-libcrypto).
- **A user who changed their password is signed out**: sessions end when the password hash changes. Call `Auth.login(user)` after saving the new hash to keep the current session.
- **`Unknown middleware '...'` and a `500`**: register the middleware with `Attributes.register_middleware` in `bootstrap.lua`.
- **`Invalid cookie value for '...' (encode it first)`**: cookie values can't contain spaces, `;`, `,`, quotes or control characters. Encode them, for example with `require("lyn.util.crypto").base64url_encode(value)`.
- **`Outbound request to private/loopback ... is blocked`**: the host is internal. Pass `allow_private = true` for a service you trust.
- **All visitors share one rate limit behind a proxy**: set [`trusted_proxies`](#running-behind-a-proxy-trusted_proxies).

## Try It Yourself

Add `-- @rate_limit(3, 30)` to a login RPC in your app, send 4 rapid requests from Lyn Studio's **Routes & RPC** tab, and observe the automatic HTTP `429` response with `retryAfter` seconds.

## Next Steps

- Push live database changes to connected browsers with [Realtime `live()` Subscriptions](live.md).
- Manage Granular RBAC Roles, User Groups, and Permission Objects in [Admin Console & Granular RBAC](admin.md).
