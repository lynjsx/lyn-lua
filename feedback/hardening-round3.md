# Hardening round 3 (.env load order and the round 2 follow-ups)

Branch `env-load-order-and-round2-followups`, from `030cacf`. Tests are in `tests/test_hardening_round3.lua`; the names
below are shortened. Every fix has a test that fails on the code before it, unless it says "check only".

## Findings

| Item | Finding | Fix | Test |
| --- | --- | --- | --- |
| **R3-1 High** | `App.new` checked `APP_KEY` and read `LYN_TRUSTED_PROXIES`, `LYN_ALLOWED_ORIGINS`, `LYN_REDIRECT_HOSTS` and `LYN_MAX_*_BYTES` before `bootstrap.lua`, which is where every app (and the scaffold) loaded `.env`. In production with the key only in `.env` the app refused to start; the `LYN_*` options in `.env` were silently ignored (a proxy not trusted, so one rate-limit budget for everybody). A `LYN_ENV=production` only in `.env` skipped the start-up key check. `LYN_PBKDF2_ITERATIONS` was read when `auth.lua` loaded. | `Project:load_env()` loads `<root>/.env` (or lyn.json `"env"`; `false` for none) without overriding variables already set, once per project. `App.new` calls it before anything else, `Project:boot()` before `bootstrap.lua`: `lynlua serve`, the CLI commands, OpenResty, `--service` nodes and `AppTester` all get it. `APP_KEY` is checked again after `bootstrap.lua`. PBKDF2 iterations are read at each hash; `libsqlite3` is loaded at the first query (`LYN_SQLITE_LIB`). | production with the key in .env; options from .env; real environment wins (check only); missing or short key; PBKDF2 from .env; loaded once |
| R3-2 | `Security.trust_proxies` emptied the list before validating, so a bad entry left no trusted proxy. | Validate, then replace. | a bad trusted proxy entry |
| R3-3 | `-- @auth(redirect='https://...')` compiled, but the redirect goes through `Response.redirect`, which sends anything non-local to `/`. | Compile error (like the other annotation mistakes), so `lynlua check` reports it. | @auth(redirect=) to another site |
| R3-4 (round 2: retried job) | `Queue.retry` dispatched the job again without its owner (it took the owner from whoever was signed in, for example an admin pressing Retry), unique key, priority or `max_attempts`. | `_lyn_failed_jobs` keeps them (four columns, added to older tables on first use); the retry passes them on, and an owner-less job stays owner-less. | retried job; older table (check only) |
| R3-5 (round 2: live events) | `_lyn_live_events` only shrank through `Live.prune`. | `Live.publish` prunes on a process's first event and every 1000th: older than a day, and all but the newest 100,000. `Live.retention({ max_age, max_events, every })` changes or turns it off; `Live.prune_to(n)` added. | pruned automatically |
| R3-6 (round 2: uploads) | `validate({ allowed_mimes })` compared the type the client sent. | It compares `safe_content_type()`; the client type stays in `file.mime_type` as a label. Office/ODF/EPUB zips get their own types so they can still be listed. | allowed_mimes |
| R3-7 (round 2: admin lockout) | The per-account limit (30 in 5 minutes, from any address) let anyone lock an administrator's sign-in for five minutes. | A successful sign-in leaves a signed `lyn_admin_device` cookie (30 days, bound to the account, `HttpOnly`, `SameSite=Strict`, path of the console). With it, the account has a limit of its own on that device (10 in 5 minutes) instead of the shared one. Without it, nothing changed: 30 per account, 10 per address per minute. | guessing doesn't lock the administrator's device |
| R3-8 (round 2: RPC refusals) | A middleware's refusal of an RPC kept its status but always said `Forbidden`/`Unauthenticated` (a `429` said "Forbidden"). lyn-php passes the middleware's message. | The JSON `error` or plain-text body is the message; other bodies give the status's general text. | a middleware that refuses an RPC |
| R3-9 (round 2: CI) | The LuaJIT v2.1 job built whatever the branch pointed at. | Pinned to `b82d612fe6d4d9901e63cb9fb9d7ddd201b03180` (2026-11-28, "Reset buf->L after __tostring metamethod call."), checked after checkout. To bump: `git ls-remote https://github.com/LuaJIT/LuaJIT.git refs/heads/v2.1`, put the hash in `LUAJIT_V21_COMMIT` in `.github/workflows/tests.yml`, and let the job pass before merging. | none |

### Why the admin lockout is softened this way

The shared per-account limit is what stops guessing spread over many addresses, so it stays for every device the
account hasn't used. What changes is that it can no longer be turned against the owner: the administrator's browser
proves, with a cookie only a successful sign-in gives out, that it is a device the account already uses, and is then
counted on its own. Someone without that cookie gets no more guesses than before; someone who stole it gets 10 per 5
minutes, from that device, for that one account. The per-address limit still applies to everyone. Keying by account and
address instead would have let an attacker with many addresses guess 30 times per address; trusting a "known IP"
breaks behind NAT and shared proxies. This is the device-cookie approach of OWASP's guidance on account lockout.

## Upgrade notes

1. **`.env` is loaded by Lyn**, before `App.new`'s checks and before `bootstrap.lua`. Variables already in the
   environment win. A `LYN_ENV=production` that only lived in `.env` now counts from the start, so the `APP_KEY`
   check applies (it used to be skipped). `lyn.json` `"env"` names another file, or `false` for none. The
   `Env.load(...)` line in older `bootstrap.lua` files is harmless; the scaffold no longer writes it.
2. **`APP_KEY` is checked again after `bootstrap.lua`**: a `bootstrap.lua` that turns production on itself needs a key.
3. **`-- @auth(redirect=...)` must be a local path**; an absolute URL, `//host` or `/\host` is a compile error.
4. **`allowed_mimes` checks the content's type.** List what Lyn detects (`image/jpeg`, not `image/jpg`); unknown
   formats are `application/octet-stream`.
5. **Admin sign-in** sets a `lyn_admin_device` cookie. **RPC refusals** by middleware carry the middleware's message.
6. **Live** prunes `_lyn_live_events` (one day, 100,000 events) unless `Live.retention` says otherwise.
7. **Queue**: `_lyn_failed_jobs` gets `owner_id`, `unique_key`, `priority`, `max_attempts` (added automatically).
   Retried jobs keep them.
8. **`libsqlite3`** is loaded at the first query, so a missing library is reported there, not at `require("lyn")`.
9. **`LYN_PBKDF2_ITERATIONS`** is read at each hash; `Auth.configure({ pbkdf2_iterations })` still wins.

## Still open

- **Expressions inside `<script>` are HTML-escaped, not made safe JavaScript.** lyn-php (phpeir) does the same and has
  no answer to port, and static text in `<script>` is HTML-escaped too, so changing it would change every port's JSX.
  Documented in `docs/components.md` (pass data in `data-*` attributes, keep scripts constant).
- **A guarded server function still runs when its own page calls it while rendering** (`live(fn())` too). The rule in
  every Lyn port, documented: guard the page too.
- **A service counts `@rate_limit` by the calling node's address**, so its visitors share one budget there. Same in
  every port; fixing it needs the caller's address in the signed mesh token.
- **`where(c, input, nil, "OR")` is ambiguous** (use `or_where`); `where("token", nil)` matches NULL. Documented API.
- **In development, an admin console without `ability` lets in any account from this machine.** Deliberate for local
  development; refused in production.
- **The component registry's branch isn't tied to a commit, and there is no lock file.** A feature shared by all ports.
- **An app's own `regex` rule can still be slow within 4096 bytes.** Documented: the rule is the app's.
- **HTTP mail providers ignore cc, bcc and attachments.** A missing feature, not a hole.
- **The OpenResty adapter was tested with a stand-in for `ngx` only.** A real OpenResty job in CI is still to do.
- **The shared browser runtime** was audited in lyn-php; its fixes are ported here, not audited a second time.
