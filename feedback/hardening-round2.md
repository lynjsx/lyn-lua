# Hardening round 2 (H-36 to H-53)

Branch `hardening-round-2`, from `08a54ab`. Tests are in `tests/test_hardening_round2.lua`; the names below are shortened.
Every fix marked with a test has one that fails on the code before it, unless it says "check only".

## Findings

| Item | Finding | Fix | Test |
| --- | --- | --- | --- |
| **H-41/H-48 High** | JSON such as `{"is_raw_html":true,"html":"<script>"}` was taken for trusted HTML (stored XSS), and likewise for responses, handlers, errors and uploads. | These values are recognised by metatable. Attribute and tag names are validated. | JSON can't forge; attribute and tag names |
| **H-49 High** | `where("token", input)` with the input `!=` became an operator and matched every row with a token. | Two arguments always compare for equality. | where(column, value) |
| **H-37 High** | One request to a live channel whose guard raised an error ended the server; a client that hung up killed it with SIGPIPE; one that didn't read blocked everybody. Ambiguous framing was accepted. | `dev_server.lua` I/O rewritten: strict request heads, non-blocking writes, limits for connections, streams (per address too) and backlog, timeouts. | H-37, four tests |
| **H-45 High** | Anyone let into the admin console could give themselves `*`. | Access Control needs an administrator or `admin.rbac`, which can't grant more than it holds. | a limited admin |
| **H-48 High** | A component with `@permission`, `@auth`, ... in reactive markup was inlined into the page's JavaScript: guard skipped, content readable by everyone. | Compile error. | a guarded component |
| **H-48 High** | Guard annotations that were misspelled, detached, incomplete or followed by text did nothing or lost their ability (`-- @auth('admin') -- staff` and `-- @auth(ADMIN)` meant any signed-in user). | Compile errors that name the line. | annotations that would do nothing |
| **H-45 High** | Guards accepted but never run: `@auth` on a component that isn't a page, every guard on a layout, any guard on a function only the app itself can call, the app-wide server function guard in the console. | Run, or an error where they can't work. | every guard on every target; layout or the 404 page; isn't a page; nothing outside can reach; all server functions |
| **H-47 High** | `Permissions.grant` or `resolve_using` called while handling a request gave the permission to every later visitor. | Such rules end with the request; those from startup stay. | a permission rule added (and, check only, rules in bootstrap.lua) |
| **H-53 High** | OpenResty: after a yield, a request went on as another visitor. | One request at a time per worker. | OpenResty |
| **H-45** | A proxied visitor counted as the developer; a website could use the dev quick sign-in by DNS rebinding; admin sign-in had no limit per account. | Forwarded requests aren't local, local host names only, 30 per account in 5 minutes, IPv6 per /64. | local means local; quick sign-in; admin logins |
| **H-46** | Misspelled CORS options were ignored; origins were reflected with credentials; `null` could match; no `Vary`. | Errors, exact matching, `Vary: Origin`. | CORS |
| **H-45** | `/admin/` reached `/admin` past a middleware that compares `req.path`; `//reports/x` did the same for files. | One spelling per path. | a path has one spelling |
| **H-49** | A call for another service was signed and sent before the function's own guards ran. | They run first when this node knows the function. | a call another service runs |
| **H-53** | Sessions went on after a password change or with a deleted account; impersonation worked in production; open streams outlived both. | Sessions are tied to the credentials; impersonation refused in production; streams checked again every 15 seconds. | password change; impersonation; open live stream; login at startup (check only) |
| **H-47** | A worker that had lost its lease could end another worker's job; a crashing job ran for ever; an unstorable result ran it again; a transaction left open swallowed the next visitor's writes; `/api/x/` had a rate limit of its own. | Outcomes belong to the reservation, `max_attempts` counts crashes, leftover transactions are rolled back, limits are per route. | H-47, the other five tests |
| **H-36** | Quadratic cost: spaces in mail HTML, cookies and CSV (40 KB took 7 s), the email rule (80 KB, 18 s), the regex rule (80 KB, 16 s). | Linear helpers; length limits. | text helpers; regex rule; parser fuzz |
| **H-39** | No `Cache-Control` on personal responses; static files set session cookies. | `private, no-cache` by default; none on static files. | responses for a signed-in visitor |
| **H-40** | Error text and paths in production; job errors shown to owners; form passwords in the profiler file; password hash in service tokens. | General messages, masking, mode 0600, rows without secret columns. | H-40, five tests |
| **H-41** | `load`/`loadfile` accepted bytecode. | Text only. | never as bytecode |
| **H-43** | The default component repository was the one of the organisation's old name. Generated CRUD pages showed `password_hash`. | The project's own repository, checked fields, size limits; secret columns left out. | component registry; outbound; CRUD |
| **H-44** | Exported CSV cells could be formulas. | Neutralised, numbers untouched. | CSV export |
| **H-38** | Cookie attributes, mail names and multipart `filename` could inject; the stored content type was the client's. | Validated; the type comes from the content. | cookie attributes; multipart; mail |
| **H-49** | `inf`, `nan` and hex counted as numbers; a missing or inexact OAuth id could match another account; Mercure updates were public. | Refused; `private=on`. | numbers; X-Lyn-Hop; OAuth; Mercure |
| H-52 | Actions pinned to tags; checkout kept its token. | Commits; `persist-credentials: false`. | none |
| **H-48 High** | With `"navigation": "spa"`, a link to an uploaded HTML file was swapped in as a page and its scripts ran, although the server sent it as a download (`Content-Disposition: attachment`) or sandboxed. Scripts that the new page's own CSP nonces would block ran too. | Only pages are swapped in; scripts need the new page's nonce (`runtime/nav.js`, ported from lyn-php). | browser runtime tests, 7 |
| **H-48** | A form in `html={...}` content with a control named like a DOM property stopped every island of the page; `<object data="javascript:...">` kept its URL; an element with the id `__lynZ` became the store of `z_index`. | Ported from lyn-php (`runtime/*.js`, `html.lua`). | browser runtime tests, 7 (the first one only) |

## Upgrade notes

1. **Guard annotations.** `lynlua check` names each one that had no effect. Look at what it reports: it was not protected.
   Guarded components can't be used in reactive markup. `@auth`, `@middleware` and `@rate_limit` on a layout or the 404 page
   are errors: put them on the pages. So are guards on a function that neither a route, the browser, the console nor another
   service can call. `Permissions.grant` and `resolve_using` belong in `bootstrap.lua`.
2. **`where(column, value)`** never reads `value` as an operator; use three arguments.
3. **Paths.** `req.path` has no trailing slash; `req.uri` is unchanged. Files aren't served for paths with `//`.
4. **Admin console.** Access Control needs an admin role, the `admin` ability, `*` or `admin.rbac`. Sign-in is limited per
   account. Quick sign-in and dev tools need a local host name and no proxy in between. The guard set with
   `ServerRegistry.configure({ guard = ... })` also decides about console calls.
5. **Sessions** end when the password changes; call `Auth.login` again to keep the current one. `Auth.impersonate` raises in
   production. `Auth.id()` is nil for a deleted account. Changed tables from a memory session must be `put` back.
6. **CORS.** Unknown options and `*` with credentials are errors.
7. **HTTP server.** Bare LF, duplicate single headers and `Transfer-Encoding` are refused; connections and streams are capped.
   `Cache-Control: private, no-cache` is the default.
8. **OpenResty.** One request at a time per worker. Don't call `ngx.exit` in handlers.
9. **Services.** A forwarded call runs the function's guards on the calling node too, so middleware runs twice. Services get
   the user without secret columns.
10. **Validation and JSON.** Numbers must be finite and decimal; dates, URLs and emails are checked more strictly; the regex rule
    doesn't match values over 4096 bytes.
11. **Queue.** Owners see "Job failed" in production. New status `superseded`. Jobs that kill their worker end after `max_attempts`.
12. **Mail.** One mailbox per address. **Uploads:** the stored type comes from the content; `a` and `a[]` form a list.
13. **Mercure** updates are private and need a secret of 32 bytes in production. **OAuth** needs an account id.
14. **Other.** Outbound responses up to 32 MiB; CSV text that looks like a formula starts with `'`, imports have row and column
    limits; annotation arguments are plain values; bytecode files are refused; the default component repository is
    `lynjsx/lua-component`; transactions a request leaves open are rolled back.

## Left open

See [hardening-round3.md](hardening-round3.md) for which of these were fixed afterwards and why the others stay open.

- The shared browser runtime was audited in Lyn PHP, and its fixes are ported here; it wasn't audited a second time.
- A guarded server function still runs when a page calls it itself while rendering, `live(fn())` included. This is the rule in
  every Lyn port, and documented: guard the page too.
- A service counts `@rate_limit` by the calling node's address, so its visitors share one budget there.
- A middleware's refusal of an RPC keeps its status, not its text.
- The component registry's branch isn't tied to a commit, and there is no lock file.
- `where(c, input, nil, "OR")` is ambiguous: use `or_where`. `where("token", nil)` matches NULL, as documented.
- `allowed_mimes` trusts the type the client sent. HTTP mail providers ignore cc, bcc and attachments.
- The limit per account lets somebody lock an admin's sign-in for five minutes.
- Expressions inside `<script>` are escaped for HTML, not for JavaScript.
- `_lyn_live_events` shrinks only through `Live.prune`. A retried failed job loses its owner and unique key.
- In development, an admin console without `ability` lets in any account from this machine.
- An app's own regex rule can still be slow within 4096 bytes.
- The OpenResty adapter was tested with a stand-in for `ngx` only. CI builds LuaJIT from an unpinned branch.
