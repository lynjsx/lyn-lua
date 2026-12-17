# Lyn Lua: fixes for the docs-only challenge of 2026-12-17

Fixes for every finding in [doc-challenge-2026-12-17.md](doc-challenge-2026-12-17.md). Each finding was reproduced
first (DC-01 on a hot dev server, the rest with the challenge app or a small project). Every fix has a regression
test that fails on the code before it; the tests are named after the finding.

- Lua regression suite: `tests/test_doc_challenge.lua` (in `tests/suites.lua`).
- Server/browser parity fixtures: `tests/test_parity.lua` (fixtures named `DC-0x ...`; each runs through LuaJIT and,
  compiled, through Node on `runtime/dist`).
- Browser runtime: `tests/test_browser_js_runtime.mjs` tests 8 and 9 (compiled pages run on `runtime/dist` in the
  fake DOM).

## Findings

| ID | Status | Reason | Files changed | Test |
| --- | --- | --- | --- | --- |
| DC-01 | Fixed | The dev profiler stored the request body as parsed, and saving it failed for every later request. It now stores a depth- and size-limited preview, drops an entry it can't write, and never fails the request; JSON deeper than 128 levels is a `400` on every path (endpoint, RPC, `req:json()`), and a result deeper than 256 levels a JSON `500`. | `lua/lyn/dev/profiler.lua`, `lua/lyn/util/json.lua`, `lua/lyn/http/app.lua`, `lua/lyn/http/request.lua`, `lua/lyn/runtime/server_registry.lua` | `DC-01 deep JSON gets a 400 on every path, and the dev server keeps serving everyone`; `DC-01 the profiler keeps working after an entry it can't write` |
| DC-02 | Fixed | JSON wrote numbers with `%.14g`. Both sides now write the shortest text that reads back as the same double; integers are exact to 2^53, larger ones stay numbers. | `lua/lyn/util/json.lua`, `runtime/lua.js` | parity `DC-02 json numbers keep their value`; `DC-13 NaN and infinities are null; ...` (checks `2^53`, `1/3`) |
| DC-03 | Fixed | The documented browser helpers are now server helpers too (`strlen`, `ltrim`, `substr`, `slugify`, `humanize`, `nl2br`, `round`, `math.clamp`, `in_array`, `table_unique`, `array_*`, `http_build_query`, ...), declared in every compiled file; the two sides were aligned where they differed. | `lua/lyn/runtime/helpers.lua`, `lua/lyn/compiler/file_compiler.lua`, `runtime/lua.js` | parity `DC-03 round and math.round, math.clamp`, `DC-03 string helpers on bytes`, `DC-03 slugify, humanize, nl2br, htmlspecialchars`, `DC-03 table helpers`, `DC-03 http_build_query` |
| DC-04 | Fixed | The browser string library worked on UTF-16 units and plain text. It now works on UTF-8 bytes as LuaJIT does, with a full Lua pattern engine (`find`, `match`, `gmatch`, `gsub`, classes, sets, `%b`, `%f`, captures), ASCII-only `upper`/`lower`, and LuaJIT's `string.format`. | `runtime/lua.js`, `lua/lyn/compiler/lua_to_js.lua` | parity `DC-04 string.sub on bytes` ... `DC-04 string.format numbers` (10 fixtures) |
| DC-05 | Fixed | A lone surrogate escape (`"\ud800"`) now reads as U+FFFD on the server; the browser's byte-based `string.sub` gives U+FFFD for a cut character instead of a lone surrogate. Truly invalid UTF-8 in a JSON body is a documented `400`. | `lua/lyn/util/json.lua`, `runtime/lua.js` | `test_utils_and_config` (JSON edge cases: lone surrogates); `DC-27 invalid UTF-8 ...` |
| DC-06 | Fixed | `number_format` rounds halves away from zero on the exact value, never prints `-0`, on both sides; `%q` is LuaJIT's in the browser. | `lua/lyn/runtime/helpers.lua`, `runtime/lua.js` | parity `DC-06 number_format`, `DC-06 string.format %q and %s` |
| DC-07 | Fixed | The compiler emitted `vars` as an array (call.js reads `vars.data`, ...) and `credentials` as `''` when not given. It now emits the slot object, defaults `credentials` to `"same-origin"`, runs a function target with `run`'s arguments, and accepts a server function as the target. The `Unexpected end at 3` in the report was the expression endpoint's own 422 message: it now lands in `err`. | `lua/lyn/compiler/file_compiler.lua` | browser test `8. call(): slots update, credentials default, 422 errors, server functions, pcall and files[1] (DC-07..DC-10)` |
| DC-08 | Fixed | The analyzer only read a `call()` (or `state()`, `context()`, `live()`) written on one line; the docs' examples span lines, so `call` stayed a global. Multi-line declarations are read whole, keeping line numbers. Found on the way: a `local function` in a component was removed from the server code, so markup calling it failed; it is kept now. | `lua/lyn/compiler/analyzer.lua` | `DC-08 call() spanning lines in a component (the docs' example) renders on the server`; `DC-08 local functions inside a component can be called while rendering` |
| DC-09 | Fixed | `lua_index` treated a `FileList` as a map. Host lists (`length` + `item()`) are indexed 1-based like lists. | `runtime/lua.js` | browser test 8 (`e.target.files[1].name`) |
| DC-10 | Fixed | `pcall` and `error` compile in handlers (`pcall(server_fn, ...)` gives `false, { message, status, errors, data }`), a server function can be passed as a value, and `call(server_fn)` works. Documented with examples in components.md, browser-stdlib.md and getting-started.md. | `lua/lyn/compiler/lua_to_js.lua`, `runtime/lua.js`, docs | browser test 8; `DC docs: the new examples compile and render as documented` |
| DC-11 | Fixed | The file compiler dropped JSX on a component's first/last line. Static markup there now renders; markup with handlers on those lines is a compile error with the line. | `lua/lyn/compiler/file_compiler.lua`, `docs/components.md` | `DC-11 a component written on one line renders` |
| DC-12 | Fixed | The statement compiler now handles `goto continue` (labelled block), `repeat ... until`, `do ... end`, multi-value `local`, multiple assignment, generic `for` over `string.gmatch`, and renames JS-reserved locals; everything else is a compile error at the right `.lynl` line (the base line is passed to every transpile site). Documented in "Statements in Handlers". | `lua/lyn/compiler/lua_to_js.lua`, `lua/lyn/compiler/file_compiler.lua`, `docs/browser-stdlib.md` | `DC-12 goto/labels, repeat and multiple assignment compile in handlers; errors name the right line` |
| DC-13 | Fixed | Limits documented (endpoints.md "JSON Limits"), and made uniform: deep or invalid JSON is a `400 { ok = false, error = "Invalid JSON payload: ..." }`; `NaN`/`inf` are `null`; endpoint and RPC failures answer JSON (also on `--no-hot`, and in dev mode whatever the `Accept` header). | `lua/lyn/http/app.lua`, `lua/lyn/dev/error_page.lua`, `lua/lyn/util/json.lua`, `docs/endpoints.md` | `DC-13 NaN and infinities are null; JSON clients get JSON errors also without hot reload`; `DC-13 dev mode answers endpoint and RPC errors with JSON whatever the Accept header`; parity `DC-13 json NaN and infinities are null` |
| DC-14 | Fixed | `min`/`max`/`between` count characters (code points, as PHP's `mb_strlen`); new `utf8_len()` on both sides; the getting-started counter uses it. | `lua/lyn/validation/validator.lua`, `lua/lyn/runtime/helpers.lua`, `runtime/lua.js`, `lua/lyn/compiler/lua_to_js.lua`, `docs/endpoints.md`, `docs/getting-started.md` | `DC-14 validate() min/max count characters, not bytes` |
| DC-15 | Fixed | The RPC `422` body now also has top-level `errors` (kept in `data.errors` for existing clients). | `lua/lyn/runtime/server_registry.lua`, `docs/endpoints.md`, `docs/components.md` | `DC-15 an RPC's failed validate() has the documented top-level errors` |
| DC-16 | Doc fixed | `{name*}` catch-all parameters already existed but weren't documented. The storage guide uses `/storage/{path*}`; endpoints.md and pages.md document it. | `docs/uploads-and-storage.md`, `docs/endpoints.md`, `docs/pages.md` | `DC-16 {name*} catches the rest of the path (signed storage downloads)`; `DC docs: ...` |
| DC-17 | Fixed | `[]` keys group into lists in query strings and urlencoded bodies as in multipart; a repeated plain key keeps its last value (documented); `req.query`/`req.form` encode as `{}` when empty. | `lua/lyn/util/str.lua`, `lua/lyn/http/request.lua`, `docs/endpoints.md`, `docs/uploads-and-storage.md` | `DC-17 [] keys collect lists in query strings and urlencoded bodies; empty query is an object` |
| DC-18 | Doc fixed | Batch format documented (`{"batch":[{"fn":...,"args":[...]}]}` and its `results`). | `docs/components.md`, `lua/lyn/runtime/server_registry.lua` (comment) | `DC docs: ...` (n/a for the format itself; it is the existing batch handler) |
| DC-19 | Doc fixed | The three messages are deliberate (they say which header refused); the docs now list them, and the RPC ones. | `docs/endpoints.md`, `docs/upgrading.md` | none needed (doc only) |
| DC-20 | Fixed | RPC `429` sends `Retry-After` from the limiter's `retryAfter`. | `lua/lyn/runtime/server_registry.lua` | `DC-20 a rate-limited RPC sends Retry-After` |
| DC-21 | Fixed | Page views don't start a session (to keep them cacheable), so the browser runtime now sends a page's first RPC alone and the ones made meanwhile after it, carrying the cookie it set. | `runtime/server.js` (port-specific), `runtime/dist/server.js`, `docs/components.md` | browser test `9. A first visit's RPCs wait for the first one, so they share the session it starts (DC-21)` |
| DC-22 | Fixed | The dev server answers `Expect: 100-continue` with `100 Continue` once the head is read. | `lua/lyn/http/dev_server.lua` | `DC-22 the dev server answers Expect: 100-continue at once` |
| DC-23 | Fixed | In dev mode each request reread and hashed every `.lynl` file and wrote the whole profiler file. Files whose mtime and size are unchanged (and were read 2 s after their mtime) aren't reread, an unchanged project skips the route rebuild, and the profiler writes at most once a second (the dev server flushes the rest). Measured in-process on this (heavily loaded) machine: about 3.5x faster per RPC. | `lua/lyn/project.lua`, `lua/lyn/dev/profiler.lua`, `lua/lyn/http/dev_server.lua` | `DC-23 the profiler writes its file at most once a second, and the rest when flushed`; `DC-23 an unchanged project isn't reread on every request` |
| DC-24 | Fixed | Compiled code is loaded with the `.lynl` path as its chunk name and compiled lines line up with the source, so a syntax error is reported as `ui/pages/bad.lynl:<line>:1: unexpected symbol near 'return'` at the source line (exit 1, no traceback). | `lua/lyn/project.lua`, `lua/lyn/compiler/file_compiler.lua` | `DC-24 check reports a Lua syntax error at the .lynl line, without a traceback` |
| DC-25 | Fixed | Typed page params: a path value that doesn't fit is a `404`, a query value that doesn't fit gives the default (an `int` gave `0`), `int` takes whole numbers only (`1.5` was floored); endpoints: an empty optional typed value is `nil`, `1.5` for `int` is a `422`. Documented in pages.md and endpoints.md. | `lua/lyn/routing/pages.lua`, `lua/lyn/routing/endpoints.lua`, `lua/lyn/util/str.lua` | `DC-25 typed page params: a bad path value is a 404, a bad query value falls back to the default` |
| DC-26 | Fixed | The JSON encoder writes one key for `1` and `"1"`, the number's value. | `lua/lyn/util/json.lua`, `docs/browser-stdlib.md` | `DC-26 a table with both 1 and "1" keys encodes one key, the number's value` |
| DC-27 | Fixed | JSON and HTML output replace invalid UTF-8 with U+FFFD; HTML text also replaces control characters other than tab, CR, LF, FF; a JSON request body with invalid UTF-8 is a `400`. | `lua/lyn/util/str.lua`, `lua/lyn/util/json.lua`, `runtime/lua.js` | `DC-27 invalid UTF-8 and control characters never reach JSON or HTML` |
| DC-28 | Doc fixed | Consistent behaviour (`true`/`false`/`nil` render as nothing, as in the other ports); documented with what to write instead. | `docs/components.md` | none needed (doc only) |
| DC-29 | Fixed | The error page got the compiled file's traceback after the stack had unwound and couldn't resolve relative paths. The app now captures the traceback where the error is raised, compiled chunks are named after the `.lynl` file, and relative paths resolve against the project. | `lua/lyn/http/app.lua`, `lua/lyn/dev/error_page.lua`, `lua/lyn/project.lua` | `DC-29 the dev error page shows the .lynl source line` |

Counts: Fixed 25, Doc fixed 4 (DC-16, DC-18, DC-19, DC-28), Not a bug 0, Left open 0.

Cross-port decisions checked as well:

- 1 (compile errors): see DC-12; reserved names (`new`, `default`, `this`, `s`, `p`, `e`, ...) are renamed.
- 3, 6 (numbers): DC-02, DC-06, DC-13.
- 4 (strings): DC-04, DC-05, DC-27.
- 5 (JSON): DC-01, DC-13.
- 7 (deep recursion): it already failed one request only (`stack overflow`, then the next request is fine);
  more than 1,000 levels of nested components render. Pinned by `Decision 7: recursion too deep fails that request
  only`, and documented in components.md (Common Mistakes).
- 8 (`serve` runs app setup): `serve` already runs `bootstrap.lua` (via `Project` boot); no change.

## Upgrade Notes

Listed in `docs/upgrading.md`, "Behaviour Changes After the Documentation Review". In short:

- JSON deeper than 128 levels is a `400` (was `nil` from `req:json()`); `NaN`/`inf` are `null` (was a `500`); numbers
  keep full precision in JSON.
- `validate()` `min`/`max`/`between` count characters, not bytes.
- `tags[]=a&tags[]=b` in a query string or urlencoded body is now `req.query.tags = { "a", "b" }` (was
  `req.query["tags[]"] = "b"`).
- `@param int` takes whole numbers only: `1.5` is a `422` on endpoints and a `404` in a page path; a bad page query
  value gives the default (an `int` gave `0`).
- RPC `422` bodies gain top-level `errors`; RPC `429` sends `Retry-After`; endpoint/RPC errors are JSON in dev mode.
- Browser strings follow LuaJIT: byte positions, Lua patterns, ASCII-only `upper`/`lower`. Count characters with
  `utf8_len`.
- Code the browser can't run is a compile error (`lynlua check` lists it) instead of broken JavaScript.

## Needs a Shared Runtime Change

- **Island error isolation (cross-port decision 2), `runtime/lyn.js`**: in `hydrateAll()`, wrap each
  `hydrateIsland(root, registry.get(compName), compName)` call in `try { ... } catch (err) { report(err, compName,
  'hydrating'); }`, so an island whose first render throws (a text, attribute or block function) doesn't stop the
  islands after it in `document.querySelectorAll('[data-pe-id]')` from hydrating. The Lua compiler no longer emits
  JavaScript that fails to parse, so the remaining risk is a runtime error in one island's own expressions. (Skip if
  the PHP fix already does this.)

## Left Open

None.

## Notes

- The dev-server HMR test (`Live TCP DevServer serves HTTP and pushes HMR SSE on ephemeral port`) failed now and then
  during this work: its server lives 1.8 s, and this machine ran at a load average of 550 to 980. It failed the same
  way (3 runs out of 3) on the code before these fixes at the same time, and passed when the load was lower.
