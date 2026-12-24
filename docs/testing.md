# Testing, Headless DOM E2E & Line Coverage

Good tests let junior developers refactor confidently without breaking login flows, database queries, or interactive buttons. Lyn Lua ships a complete, fast testing stack with zero third-party Lua test frameworks:

1. **`AppTester` & `TestResponse`** (`lyn.testing.app_tester`, `lyn.testing.test_response`): Stateful in-process HTTP + RPC + cookie-jar + `acting_as()` testing that runs hundreds of requests per second without opening TCP sockets.
2. **`BrowserSession`** (`lyn.testing.browser_session`): Headless Node.js Fake-DOM E2E runner (`tests/js/fake-browser.js` + `tests/js/fake-dom.js`) that hydrates real compiled `.lynl` HTML + JS islands and clicks buttons, fills inputs, and verifies live DOM updates.
3. **Exact LuaJIT Bytecode Line Coverage** (`tests/coverage.lua`): Measures every executable line across `lua/lyn/**/*.lua` (97.6% today; CI fails below the minimum in that file).
4. **Browser Runtime JS Test Suite** (`tests/test_browser_js_runtime.mjs`): Verifies the JavaScript browser runtime (`lyn.js`, `nav.js`, `hmr.js`, `live.js`, `call.js`, `context.js`, `lua.js`).

## What You Will Learn

- How to run Lyn Lua's full Lua coverage suite and browser JS runtime suite.
- How to test your own app with `lynlua test`.
- How to write fast HTTP, JSON API, RPC, auth, and RBAC tests with `AppTester` and `TestResponse`.
- How to fake storage, mail, outbound HTTP, and microservice mesh calls in tests.
- How to run headless DOM hydration tests with `BrowserSession:visit_and_run()`.

## Running the Built-In Test Suites

From the `lyn-lua` repository root:

```bash
# Run all Lua test suites (what CI gates on)
luajit tests/run.lua

# The same with line coverage (CI fails when it drops)
luajit tests/coverage.lua

# Run a single test suite by name
luajit tests/run.lua test_db_and_orm

# Run browser JS runtime tests (Node.js)
node tests/test_browser_js_runtime.mjs
```

The built-in Lua suites (`tests/suites.lua`) are:
- `test_utils_and_config`
- `test_compiler_and_jsx`
- `test_runtime_http_routing`
- `test_db_and_orm`
- `test_auth_oauth_rbac_validation`
- `test_storage_mail_queue_schedule_live_mesh`
- `test_studio_admin_hmr_dev`
- `test_uikit_lsp_cli_testing`
- `test_demo_apps`
- `test_parity`
- `test_common_hardening`, `test_hardening_round2`, `test_hardening_round3` (security regressions)
- `test_doc_challenge`, `test_reactive_if`, `test_align_bugs`
- `test_cache`, `test_tokens`, `test_schedule_work`, `test_middleware`, `test_smtp_tls`, `test_split`, `test_app_testing`, `test_build_out`
- `test_project_format` (the project folder and lyn.json), `test_studio_contract`, `test_studio_graph`, `test_studio_activity`, `test_studio_connections`, `test_studio_pages` (its pages, in Node; `npm ci --ignore-scripts` adds jsdom), `test_studio_remote`, `test_demo_sandbox`, `test_profiler`, `test_local_visitor`, `test_at_once` (Studio)
- `test_admin_contract`, `test_admin_access`, `test_admin_rbac` (the Admin Console)
- `test_language`, `test_calls`, `test_models`, `test_generators`, `test_commands`, `test_dev_server`, `test_app_http`, `test_db_retry`, `test_edges`, `test_lsp_host_checks`
- `test_docs` (the guides' code compiles and their links lead somewhere)

---

## Testing Your App: `lynlua test`

```lua
-- my-app/tests/test_notes.lua
test("a member can add a note", function(t)
  db("users"):insert({ id = 1, name = "Ann", role = "member" })
  t:acting_as({ id = 1 })
  t:post("/api/notes", { title = "Milk" }):assert_status(201)
  assert_eq(db("notes"):count(), 1)
end)
```

```bash
./bin/lynlua test --dir=my-app                 # every tests/test_*.lua and tests/*_test.lua
./bin/lynlua test test_notes --dir=my-app      # one file
./bin/lynlua test --filter="add a note" --dir=my-app
```

Every `test` gets a fresh app and `t`, an [`AppTester`](#testing-pages-json-endpoints-rpcs--auth-apptester) for it. The command exits with `1` when a test fails.

A test can't touch your data or the outside world:

- Each SQLite file `app/boot.lua` connects to is an empty database in memory, with your `database/migrations` run on it.
- Mail, storage disks, the cache and rate limits are fakes of that test; `APP_ENV` and `LYN_ENV` are `testing`.
- `Outbound` calls fail until the test answers them with `Outbound.use_sender(fn)`.

Test files know the names `app/boot.lua` knows (`db`, `Auth`, `Mailer`, `Storage`, `Queue`, ...), plus `assert_eq(got, want)`, which compares tables by content, and `assert_error(fn, "text in the message")`.

---

## Testing Pages, JSON Endpoints, RPCs & Auth (`AppTester`)

`AppTester` wraps any `Lyn.App` instance, automatically captures and replays `Set-Cookie` headers across requests (just like a real browser cookie jar!), and attaches the required CSRF/Same-Origin headers for `POST /_lyn/rpc` calls.

```lua
-- tests/test_my_app.lua
local Lyn = require("lyn")
local AppTester = require("lyn.testing.app_tester")
local Db = require("lyn.db.db")
local Auth = require("lyn.auth.auth")
local Permissions = require("lyn.permissions")
local Mailer = require("lyn.mail.mailer")
local Storage = require("lyn.storage.storage")

-- 1. Boot your project cleanly with isolated fakes
local project = Lyn.Project.from_config("my-app/lyn.json")
local app = Lyn.App.new(project)
Db.connect("sqlite::memory:")
-- run migrations / seed test user...
Mailer.fake()
Storage.fake("local")

local t = AppTester.new(app)

-- 2. Test SSR HTML pages
t:get("/")
  :assert_ok()
  :assert_see("Welcome")
  :assert_dont_see("password_hash")

-- 3. Test unauthenticated access is blocked on protected routes
t:get("/settings")
  :assert_redirect("/login")

t:post("/api/tasks", { title = "Blocked" })
  :assert_status(401)

-- 4. Sign in as a real user via acting_as() (establishes a signed HttpOnly session cookie!)
local ada = { id = 1, name = "Ada Lovelace", email = "ada@example.com", role = "admin" }
t:acting_as(ada)

-- 5. Test JSON API validation error (HTTP 422)
local bad = t:post("/api/tasks", { title = "" })
  :assert_status(422)
local err_body = bad:json()
assert(err_body.errors and err_body.errors.title)

-- 6. Test valid JSON API creation (HTTP 201)
local created = t:post("/api/tasks", { title = "Ship tests", priority = "high" })
  :assert_status(201)
  :assert_json({ ok = true })

-- 7. Test Server RPC call directly (`POST /_lyn/rpc` with X-Lyn-Rpc, Origin, Sec-Fetch-Site)
local rpc_res = t:rpc("ui.pages.notes.save_note", { "hello luajit" })
  :assert_ok()
local data = rpc_res:json()
assert(data.ok == true and data.result.saved == "HELLO LUAJIT")

-- 8. Clean up cookies & fakes between tests
t:clear_cookies()
Mailer.reset()
Storage.reset()
Permissions.reset()
```

### Complete `AppTester` & `TestResponse` API

| Method | Description |
| --- | --- |
| `AppTester.new(app)` | Creates a stateful tester with an empty cookie jar and `Host: localhost:8000`. |
| `t:get(uri, headers)` | Sends `GET` request and returns `TestResponse`. |
| `t:post(uri, body, headers)` | Sends `POST` (auto-encodes Lua tables as `application/json`). |
| `t:put(...)`, `t:patch(...)`, `t:delete(uri, body, headers)` | The same for the other methods. |
| `t:upload(uri, files, fields, headers)` | Sends a form with files: `t:upload("/api/avatar", { file = UploadedFile.fake("a.png", bytes, "image/png") }, { note = "new" })`. A list of files goes as `name[]`. |
| `t:live(channels, since)` | What a page that watches those channels is answered (`403` when this user may not). |
| `t:live_events(channels, since)` | The events as a list, and the number to pass as `since` next time. |
| `t:browser(uri, js)` | Opens the page in the [test browser](#headless-browser-dom-hydration-tests-browsersession), signed in as `t` is. |
| `t:request(method, uri, opts)` | Sends any HTTP method with `{ headers, body, ip, raw_peer }`. |
| `t:rpc(fn_name, args, headers)` | Sends `POST /_lyn/rpc` with `X-Lyn-Rpc: 1`, `Origin`, and `Sec-Fetch-Site: same-origin`. |
| `t:acting_as(user)` | Logs in `user` via `Auth.login(user)` and stores the real signed session cookie in the jar. |
| `t:clear_cookies()` | Clears stored cookies (returns to guest state). |
| `res:assert_ok()` / `assert_status(code)` | Verifies exact HTTP status code (chainable). |
| `res:assert_redirect(location)` | Verifies `3xx` status and optional exact `Location` header. |
| `res:assert_header(name, expected)` | Verifies response header presence and optional value. |
| `res:assert_see(needle)` / `assert_dont_see(needle)` | Asserts plain substring presence/absence in response body. |
| `res:json()` / `res:assert_json(subset)` | Decodes JSON body and verifies key/value subset matches. |

---

## Faking External Services in Tests

Every I/O subsystem in Lyn Lua includes a built-in test double so your tests stay 100% deterministic and offline:

| Subsystem | Test Fake / Hook | Reset Call |
| --- | --- | --- |
| **Database** | `Db.connect("sqlite::memory:")` | `Db.reset()` |
| **Storage** | `Storage.fake("local")` + `UploadedFile.fake(name, bytes, mime)` | `Storage.reset()` |
| **Mailer** | `Mailer.fake()` + `Mailer.assert_sent(fn)` | `Mailer.reset()` |
| **Outbound HTTP** | `Outbound.use_sender(function(method, url, headers, body) ... end)` | `Outbound.reset()` |
| **OAuth 2.0** | `OAuth.use_http_sender(fn)` | `OAuth.reset()` |
| **RateLimiter** | `RateLimiter.use_clock(function() return fake_now end)` | `RateLimiter.reset()` |
| **Microservice Mesh** | `Mesh.use_transport(fn)` | `Mesh.reset()` |
| **Remote UI Registry** | `RemoteRegistry.use_fetcher(fn)` | `RemoteRegistry.clear_cache()` |

---

## Headless Browser DOM Hydration Tests (`BrowserSession`)

```lua
test("adding a note shows it at once", function(t)
  t:browser("/notes", [[
    $('#title').value = 'Milk';
    $('#title').dispatchEvent({ type: 'input' });
    $('#add').click();                                   // calls the server function
    await until(() => $$('li').length === 1);            // live() brings the new row
    assert.equal($('li').textContent, 'Milk');
  ]])
  assert_eq(db("notes"):count(), 1)                      -- the same database as the browser's
end)
```

The page's own JavaScript runs in Node.js on a small stand-in for a browser, and its calls reach your app in the test's process. Server functions, `live()`, navigation, cookies and redirects work; `$`, `$$`, `document`, `assert`, `settle(ms)` and `until(condition, ms)` are there.

It isn't a real browser: there is no layout or CSS, `$` knows simple selectors only (`#id`, `.class`, `tag`, `[attr="v"]`), upload progress isn't reported, and only your app can be fetched. Outside `lynlua test`, `BrowserSession.new(app):visit_and_run(uri, js)` returns `true` and `{ text, url, status }`, or `false` and the error.

## Resetting Lyn Between Tests

Lyn's modules keep process-wide state: the database connection, the session, the signed-in user, signing keys, permissions, queue and live handlers, scheduled tasks, storage disks, mail transport, mesh, OAuth providers, security settings (trusted proxies, allowed origins, redirect hosts), body limits, config and `.env` values. A test that changes one of them leaks into the next test. `Lyn.reset_all()` puts all of them back to their defaults in one call:

```lua
local Lyn = require("lyn")

local function fresh_app()
  Lyn.reset_all()                -- forget everything the previous test set up
  local project = Lyn.Project.from_config("my-app/lyn.json")
  return Lyn.App.new(project)    -- boots app/boot.lua again
end
```

After `reset_all()`, whatever `app/boot.lua` registered is gone too, so build the app again (as above) rather than reusing the old one. Long-running workers that switch databases or tenants can use it the same way. `Db.connect`, `Db.reset` and friends also clear the "tables ready" flags of Queue, Live and Permissions, so a fresh database gets its framework tables again.

The test suites copy `examples/` to a temporary folder before running the demo apps, so running them never changes your checkout.

## How `tests/coverage.lua` Measures Exact Line Coverage

CI runs `luajit tests/coverage.lua`, uploads the report and fails when a test fails or when coverage is below `MINIMUM`, at the top of the file. `--min=PCT` asks for another minimum (`--min=0` only reports). Programs that the tests start (`lynlua serve`, workers, a component's demo) are counted too. Suites can run side by side: give each `luajit tests/coverage.lua <suite> --hits=<folder>` the same folder, then `luajit tests/coverage.lua --report --hits=<folder>`.

Unlike rough regex tools, `tests/coverage.lua` disables JIT (`jit.off()`), attaches `debug.sethook(line_hook, "l")` **before** loading any `lyn.*` module, and walks LuaJIT's compiled bytecode prototypes via `jit.util.funcinfo()` to enumerate every executable line in `lua/lyn/**/*.lua`. That means comments, blank lines, and dead syntax are excluded automatically, giving you an exact, honest line-coverage percentage!

## Common Mistakes & Troubleshooting

- **State leaks between two test cases**: Because Lua modules (`Auth`, `Session`, `Db`, `Permissions`, `Live`, `Queue`, `Context`, `Admin`) hold module-level state, call `Lyn.reset_all()` (or each module's `.reset()`) in your test teardown or setup block.
- **Forgetting `Auth.clear_cache()` after changing a user row in SQLite during a test**: `App:handle` calls `Auth.clear_cache()` automatically on every HTTP request, but if you call `Auth.user()` directly in a unit test after mutating the DB, call `Auth.clear_cache()` first.
- **`BrowserSession` fails with `node: command not found`**: `BrowserSession` and `tests/test_browser_js_runtime.mjs` are the only parts of Lyn Lua that require Node.js (pure Lua tests via `AppTester` and `luajit tests/run.lua` require only LuaJIT).
- **`luajit tests/coverage.lua` exits with an error although every test passed**: line coverage is below the minimum in that file. The report lists the lines of each file that no test runs. Pass `--min=0` for a report only.

## Try It Yourself

Run `luajit tests/run.lua test_demo_apps` to watch `AppTester` boot and verify all 7 showcase applications (`kanban`, `roster`, `coop`, `forum`, `site`, `board`, `app.lynl`), then write a small test file verifying your own starter app's `/notes` RPC!

## Next Steps

- Build a production-ready Application Admin Console with Granular RBAC Permission Objects in [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md).
