# Auth, Sessions, OAuth 2.0 PKCE & Middleware

Security should be built in by default, not bolted on as an afterthought. Lyn Lua implements all cryptography in pure LuaJIT (`lyn.util.crypto`: SHA-256, SHA-1, HMAC-SHA256, PBKDF2-HMAC-SHA256, constant-time comparison, Base64URL, UUIDv4) with zero external packages. PBKDF2 uses OpenSSL's `libcrypto` through the FFI when it is installed (about 45 ms a hash) and pure Lua otherwise (seconds, with a warning).

## What You Will Learn

- How `Auth` hashes passwords with PBKDF2, prevents user-enumeration timing attacks, and authenticates session users and stateless Bearer tokens.
- How `Session` signs `HttpOnly; SameSite=Lax` cookies, rotates session IDs on login, handles flash messages, and provides CSRF tokens.
- How `OAuth` implements OAuth 2.0 + PKCE (`S256`) for GitHub, Google, Discord, Microsoft, and custom OIDC providers.
- How to enforce `-- @auth`, `-- @rate_limit`, `-- @middleware`, and `-- @permission` on pages, endpoints, and RPCs.
- How `RateLimiter`, `Cors`, `SecurityHeaders`, `Pipeline`, and SSRF-guarded `Outbound` protect your app.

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
  pbkdf2_iterations = 600000,                       -- the default; override via LYN_PBKDF2_ITERATIONS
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
  return Response.redirect("/", 302)
end
```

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

### Global & Named Middleware (`app:use`, `Attributes.register_middleware`)

A middleware is either a function `function(req, next_fn) ... return next_fn(req) end` or a table with `:handle(req, next_fn)`:

```lua
local Cors = require("lyn.http.cors")
local SecurityHeaders = require("lyn.http.security_headers")
local Attributes = require("lyn.http.attributes")
local Auth = require("lyn.auth.auth")

-- Global middlewares applied to every HTTP request
app:use(
  Cors.new({
    allowed_origins = { "https://app.example.com" },
    allowed_methods = { "GET", "POST", "PUT", "DELETE", "OPTIONS" },
    credentials = true,
    max_age = 600,
  }),
  function(req, next_fn)
    -- Authenticate Bearer tokens automatically on /api/* requests
    if req.path:sub(1, 5) == "/api/" then
      Auth.use_stateless_token(req)
    end
    return next_fn(req)
  end
)

-- Named middleware referenced via `-- @middleware('audit_log')`
Attributes.register_middleware("audit_log", function(req, next_fn)
  local res = next_fn(req)
  -- record method, path, status, user id
  return res
end)
```

### Default Security Headers (`lyn.http.security_headers`)

`App` applies `SecurityHeaders` automatically to every response (opt out with `app:without_security_headers()` or customize by passing your own `SecurityHeaders.new(overrides)` into `app:use(...)`):

| Header | Default Value |
| --- | --- |
| `X-Content-Type-Options` | `nosniff` |
| `X-Frame-Options` | `SAMEORIGIN` |
| `Referrer-Policy` | `strict-origin-when-cross-origin` |
| `Permissions-Policy` | `geolocation=(), microphone=(), camera=()` |
| `Cross-Origin-Opener-Policy` | `same-origin` |
| `Strict-Transport-Security` | off; `Lyn.App.new(project, { hsts = true })` or `LYN_HSTS=1` sends `max-age=31536000; includeSubDomains` on HTTPS |

Responses to a request with a cookie or `Authorization` header, or that set a cookie, also get `Cache-Control: private, no-cache` unless the handler sets its own, so a shared cache never hands one visitor's page to another.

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

In production `APP_KEY` (32 bytes or more, for example from `openssl rand -hex 32`) is required: the app refuses to start without it.

### Where the guard annotations work

| Target | `@auth`, `@permission` | `@middleware`, `@rate_limit` |
| --- | --- | --- |
| Page, endpoint, RPC (also in a batch), admin function called from the console | refused with a redirect, `401`, `403` | refused, `429` |
| Component inside a page | not rendered (a `@permission` fallback is shown) | compile error |
| `Layout` | `@permission` hides the layout and the page in it; `@auth` is a compile error: put it on the pages | compile error |
| `NotFound` | `@permission` hides it; `@auth` is a compile error | compile error |
| A server function your own Lua code calls, also `live(get_orders())` while a page renders | runs: guards check calls from outside, so guard the page too | runs |
| A server function only your own code can reach | compile error | compile error |

An annotation that could not do anything is a **compile error**, so nothing is left open by accident: a misspelled one (`-- @atuh`), one separated from its function by a blank line or other code, one above a `local function`, `--- @auth`, unknown options, constants (`-- @auth(ADMIN)`), surplus arguments, or text after it (`-- @auth('admin') -- staff`).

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
-- To intentionally call a trusted local service, explicitly pass `allow_private = true`.
-- In tests, mock all outbound calls with `Outbound.use_sender(fn)` and `Outbound.reset()`.
```

## Common Mistakes & Troubleshooting

- **Sessions disappear every time you restart the server**: Call `Session.configure({ directory = fs.join(project.root, "storage", "sessions") })` in `bootstrap.lua` and set a stable `APP_KEY` (32+ bytes) in `.env` so HMAC signatures stay valid across restarts!
- **`Cors.new: credentials = true needs allowed_origins ...`**: any origin together with cookies would let every website read your visitors' data, so it is an error. List the exact origins. Misspelled options are errors too; `null` never matches.
- **`Auth.user()` returns `nil` on API requests with a Bearer header**: Remember to call `Auth.use_stateless_token(req)` in a global middleware (or inside the endpoint) for stateless API routes.

## Try It Yourself

Add `-- @rate_limit(3, 30)` to a login RPC in your app, send 4 rapid requests from Lyn Studio's **Routes & RPC** tab, and observe the automatic HTTP `429` response with `retryAfter` seconds.

## Next Steps

- Push live database changes to connected browsers with [Realtime `live()` Subscriptions](live.md).
- Manage Granular RBAC Roles, User Groups, and Permission Objects in [Admin Console & Granular RBAC](admin.md).
