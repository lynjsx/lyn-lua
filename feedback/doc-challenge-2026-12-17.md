# Lyn Lua: docs-only challenge (2026-12-17)

## 1. Summary

I built one app (`feedback/doc-challenge-2026-12-17/app/`, scaffolded with `lynlua new --saas`) using only the
documentation, and drove it with curl and headless Chrome 159 over the DevTools protocol. It has:

- a heavy SSR page: 9 nested components, a recursive tree 60 levels deep with 1,981 nodes, if/elseif chains, loops nested three deep with `goto`/`break`, and edge values;
- a 10,000-row table with server-side filter, sort and pagination;
- CSV, expression, markdown, JSON and query-string parsers, exposed as endpoints and RPCs;
- a parity page that runs about 50 identical Lua computations during SSR and in the browser;
- a nested-list editor with a command parser, client validation and keyed reorder;
- a 3-step session wizard with chained RPCs, login and register flows, and `@auth` / `@auth('admin')` pages;
- `live()` chat tested with two isolated browser sessions, uploads, a hostile-input page, and the getting-started notes example copied verbatim;
- performance runs: 10k rows, 200-RPC bursts, and multi-MB parses.

### Finding counts

| Category | High | Medium | Low | Total |
| --- | --- | --- | --- | --- |
| Crash | 1 | 0 | 0 | 1 |
| Parity | 3 | 1 | 0 | 4 |
| Bug | 3 | 2 | 4 | 9 |
| Doc gap | 1 | 4 | 4 | 9 |
| Doc wrong | 0 | 2 | 1 | 3 |
| Security | 0 | 0 | 1 | 1 |
| Perf | 0 | 0 | 2 | 2 |
| **Total** | **8** | **9** | **12** | **29** |

### Top 5

1. **DC-01 (Crash, High):** one request carrying JSON nested about 60 deep (RPC) or 100 deep (endpoint body) makes the **dev server answer 500 to every later request** until it is restarted.
2. **DC-02 (Parity, High):** every number the server sends to the browser is rounded to 14 significant digits (RPC results, hydrated state, JSON responses). So `2^53` arrives as `2^53 + 8`, and the same derived expression gives `true` in SSR and `false` after hydration.
3. **DC-07 / DC-08 / DC-09 (Bug, High):** `call()` does not work as documented. It throws unless you pass `credentials`, its reactive slots never update, and it crashes SSR inside a non-page component. `e.target.files[1]` is `nil`. The documented upload example therefore never uploads.
4. **DC-03 (Parity, High):** 24 helpers documented in "Lua in the Browser" (`strlen`, `slugify`, `round`, `math.clamp`, ...) do not exist on the server. Using one in a derived local or in markup gives an SSR 500, and `lynlua check` still says OK.
5. **DC-04 (Parity, High):** the browser's `string.sub`/`find`/`byte`/`upper`/`reverse` work on UTF-16 code units, while the server and `#` work on bytes. Any non-ASCII text gives different results, and a cut emoji makes the next RPC fail with 400 (DC-05).

## 2. Findings

### DC-01: One deeply nested JSON request breaks the dev server for every later request
- **Category / severity:** Crash, High
- **Docs:** not documented. Nothing documents a nesting limit. `getting-started.md:166` describes `lynlua serve` as the dev server everyone uses.
- **Repro (hot mode, the default `lynlua serve`):**
  ```bash
  python3 -c "print('{\"fn\":\"ui.pages.parity.server_echo\",\"args\":['+'['*60+'1'+']'*60+']}')" > deep.json
  curl -X POST -H 'X-Lyn-Rpc: 1' -H 'Content-Type: application/json' --data-binary @deep.json :9280/_lyn/rpc
  curl :9280/table
  ```
  The same happens with an endpoint body that the handler never reads. `{"src":"1+1","x":[[[...100 deep...]]]}` sent to `POST /api/expr` breaks the server as well.
- **Expected:** a 4xx (or at worst a 500) for that one request; other requests unaffected.
- **Actual:**
  ```
  rpc depth 55: rpc=200 then GET /table=200
  rpc depth 60: rpc=500 then GET /table=500
  rpc depth 99: rpc=500 then GET /table=500
  table after d100: 500   (x3, still 500 after 5 s, every page)
  [lyn] ... error in request handling: ./lyn-lua-wt/lua/lyn/util/json.lua:67: JSON encoding exceeded maximum nesting depth
  ```
  With `--no-hot` the same requests either succeed or fail alone (depth-120 echo gives a 500), and later requests are fine.
- **Reproduced:** 8 times (3 endpoint bodies plus 5 RPC depths, with a restart before each).

### DC-02: Numbers lose precision from server to browser (RPC, hydration, JSON)
- **Category / severity:** Parity, High
- **Docs:** `browser-stdlib.md:65`: "LuaJIT and JS both have only doubles, so there is no int/float split". `:66` says `json_encode` writes `%.14g`, but nowhere does it say that RPC results and state are *changed* in transit.
- **Repro:** `parity.lynl` (`server_samples`, `server_check`) and `editor.lynl` (`third = 1/3`, `big = 2^53` made reactive, plus a derived `hydr`).
- **Expected:** the same value on both sides, as the browser to server direction already does (`args:[9007199254740992,0.3333333333333333,0.30000000000000004]` arrives exactly: `S1=true,true,true,0`).
- **Actual:**
  ```
  server -> browser RPC:  P1=8,false,false,false   (r.big - 2^53, r.third == 1/3, r.float == 0.1+0.2, e.big == 2^53)
  hydrated state JSON:    "big":9.007199254741e+15, ... "third":0.33333333333333
  derived 'hydr' SSR:     0:true,0.33333333333333,0,...
  same derived, browser:  1:false,0.33333333333333,8,...
  endpoint:               {"n":9007199254740993} in -> "big":9.007199254741e+15 out; 1234567890123456 -> 1.2345678901235e+15
  ```
  Integer IDs above 14 digits (snowflake IDs, ms timestamps times 1000) come back wrong from every JSON endpoint.
- **Reproduced:** 3 times in the browser, 3 times with curl.

### DC-03: 24 documented "browser" helpers are undefined during SSR
- **Category / severity:** Parity, High
- **Docs:** `browser-stdlib.md:80-124`, under "Complete Reference: Browser-Supported Lua & Lyn Functions". Derived locals run on the server first (`components.md:104-106`).
- **Repro:** `ui/pages/probe.lynl` references each name: `{ "strlen", type(strlen) }`, ...
- **Expected:** a documented helper used in a derived local renders on the server too, or `check` warns.
- **Actual:**
  ```
  missing on server: strlen,strtolower,strtoupper,ltrim,rtrim,explode,implode,substr,http_build_query,htmlspecialchars,
  nl2br,slugify,humanize,in_array,table_unique,array_sum,table_count,round,abs,floor,ceil,time,math.round,math.clamp
  GET /parity -> 500  LuaError ... ui_pages_parity.d55f2f5152.lua:110: attempt to call global 'strlen' (a nil value)
  ```
  `lynlua check` reported `OK — 0 problems`. The same helpers work inside a click handler (block `D1`-`D9` in `parity.lynl`).
- **Reproduced:** 2 times.

### DC-04: Browser string functions use UTF-16 indices, the server uses bytes
- **Category / severity:** Parity, High
- **Docs:** `browser-stdlib.md:41`: "1-based `string.sub` ... inclusive 1-based bounds, matching LuaJIT!". `:102` documents `string.find` returning a 1-based index, and `:106` documents `string.byte`. `#s` is documented as bytes (`:35`), and it is bytes in both places.
- **Repro:** `parity.lynl` with `s = "Héllo, Wörld! 👩‍👩‍👧 a,b,,c  "`. Click bump then reset so the browser recomputes with the same `s`.
- **Actual (SSR vs browser):**
  ```
  B2 string.upper     HéLLO, WöRLD!         | HÉLLO, WÖRLD!
  B3 string.sub(s,2,5)  éll  / sub(s,8,8) " "  | éllo / "W"
  B4 string.find        9,nil,37              | 8,nil,25
  B6 string.reverse("é") \xa9\xc3 (bytes)     | é
  B7 string.byte(s,2)   195                   | 233
  B15 s:sub(1,3)        Hé                    | Hél
  B1 #s / string.len    43,43,43              | 43,43,43 (bytes in both)
  ```
  Code that mixes `#s` with `string.sub` therefore cuts differently in the browser. `type(print)` is also `nil` in the browser, which is minor.
- **Reproduced:** 3 runs, the same 10 differing lines each time (one of them, `C4`, is the documented `"1"` key collision and is not counted).

### DC-05: An RPC carrying a lone surrogate is rejected, and the browser's own `string.sub` produces one
- **Category / severity:** Bug, Medium
- **Docs:** not documented.
- **Repro:** `local cut = string.sub("😀x", 1, 1); local r = server_echo(cut)` in a click handler (`#cutemoji`).
- **Actual:**
  ```
  REQ {"fn":"ui.pages.parity.server_echo","args":["\ud83d"]}  -> 400
  click handler failed: LynServerError: Invalid JSON payload
  ```
  curl with `"a\ud800z"` or `"a\udc00z"` gives the same 400. On the server, `string.sub` of the same text gives one byte `\xF0` instead.
- **Reproduced:** 3 times.

### DC-06: `number_format` and `string.format("%q")` differ between server and browser
- **Category / severity:** Parity, Medium
- **Docs:** `browser-stdlib.md:108` (`%q` supported) and `:123` (`number_format`). `components.md:123` uses `number_format` in a derived local.
- **Actual (SSR | browser):**
  ```
  number_format(-0.5, 0)   -0      | -1
  number_format(0.125, 2)  0.12    | 0.13
  number_format(1e21, 0)   1,000,000,000,000,000,000,000 | 1e+21
  string.format("%q", "a\"b\n0")   "a\"b\<newline>0"   | "a\"b\n0"
  ```
- **Reproduced:** 3 times.

### DC-07: `call()` throws without `credentials`, and its slots never update
- **Category / severity:** Bug, High
- **Docs:** `components.md:217-255`: "Supported `call()` options: `method` (default `"GET"`), `headers`, `body`, `credentials`, and `lazy`". Slot 2 is documented to update to "loading", "success" or "error". `:228` says slot 6 "switches to `XMLHttpRequest` automatically". The same example appears at `uploads-and-storage.md:158-196` and `snippets.md:219-244`.
- **Repro:** `ui/pages/callfn.lynl` and `upload2.lynl`:
  ```lua
  local gdata, gstatus, gerr = call("/api/query?a=1&n=5")                       -- auto GET
  local d, status, err, loading, run = call("/api/expr", { method = "POST", lazy = true })
  ```
- **Actual:**
  ```
  call() failed: TypeError: Failed to execute 'fetch' on 'Window': Failed to read the 'credentials' property from
  'RequestInit': The provided value '' is not a valid enum value of type RequestCredentials.
  ```
  This happens for the auto GET, for lazy POST, and for 6-slot uploads (no XHR is used). With `credentials = "same-origin"` the request is sent and answered `200` or `422`, but the UI still shows `idle||-` and `progress` stays `0`. A 422 only appears in the console (`call() failed: Error: Unexpected end at 3`); `err` stays empty.
- **Reproduced:** 3 pages, 2 runs each.

### DC-08: `call()` inside a component (not a page) crashes SSR, which is how the docs' examples use it
- **Category / severity:** Bug, High
- **Docs:** `components.md:231` (`function FileUploadCard(taskId)`), `uploads-and-storage.md:164` (`AttachmentUploader`), `snippets.md:224` (`AvatarUploader`).
- **Repro:** the docs example copied verbatim to `ui/components/FileUploadCard.lynl`, rendered from `/upload` as `<FileUploadCard taskId={7} />`.
- **Actual:** `GET /upload` -> 500 `...ui_components_FileUploadCard.d3f9d0e231.lua:62: attempt to call global 'call' (a nil value)`. The same `call()` in a routed page component renders. `check`: OK.
- **Reproduced:** 2 times (component in the page file, then in `ui/components/`).

### DC-09: `e.target.files[1]` is `nil` in the browser
- **Category / severity:** Bug, High
- **Docs:** `uploads-and-storage.md:276`: "`e.target.files[1]` compiles to JS index `0` cleanly". Also `snippets.md:452`, `components.md:238`.
- **Repro:** `upload2.lynl`: `picked = "picked:" .. tostring(file and file.name) .. ":" .. type(e.target.files)`.
- **Actual:** `picked:nil:table`. With `e.target.files.item(0)`: `picked:a.png:table`. So the documented handler never calls `upload(file)`.
- **Reproduced:** 2 times.

### DC-10: No documented way to handle a failed RPC in a handler
- **Category / severity:** Doc gap, High
- **Docs:** `components.md:137-213` and `getting-started.md:229-283` show `validate()` inside RPCs called directly from handlers, but not what the page can do when it fails.
- **Repro (`editor.lynl`, `notes.lynl`):**
  - Direct call with a `422`. Console: `click handler failed: LynServerError: The text field must be at least 2.` Nothing shows on the page, and the handler stops.
  - `local ok, r = pcall(function() return save_board(groups) end)` gives `TypeError: p.pcall is not a function`.
  - `pcall(save_board, groups)` gives `ReferenceError: save_board is not defined`.
  - `call(check_name, { lazy = true })` gives `ReferenceError: check_name is not defined`, although `components.md:217` says `call()` is for "HTTP endpoints or server functions".
- **Expected:** a documented way to show a validation error from an RPC.
- **Reproduced:** 3 times.

### DC-11: A component written on one line silently renders nothing
- **Category / severity:** Bug, Medium
- **Docs:** not documented. It is valid Lua, and `check` accepts it.
- **Repro (`ui/pages/kids3.lynl`):**
  ```lua
  function OneLine(title) return <div class="oneline">{title}</div> end
  function MultiLine(title)
    return <div class="multiline">{title}</div>
  end
  ```
- **Actual:** `<main><div class="multiline">multi</div><div class="wrap" ...>` gives no output for `<OneLine>`, no error, and `check` OK. This first showed up as my 9-level stack stopping at level 1.
- **Reproduced:** 3 times (3 files).

### DC-12: `goto`/labels and `repeat ... until` are rejected in browser handlers, with wrong line numbers
- **Category / severity:** Doc gap, Medium
- **Docs:** `browser-stdlib.md` lists what compiles, and does not say that some Lua statements do not.
- **Repro:** `app/repro/editor_goto.lynl.txt`. A `goto continue` / `::continue::` loop inside `local function addFromDraft()`.
- **Actual:**
  ```
  ui/pages/editor.lynl:47:7: Unexpected token ':' in expression       (first goto is on line 43)
  ui/pages/editor.lynl:6:7: Unexpected token 'repeat' in expression    (repeat is on line 42)
  ```
  The same `goto`/`break` loop works in SSR-only code (`render.lynl` grid).
- **Reproduced:** 2 times each.

### DC-13: JSON limits are undocumented and fail in different ways
- **Category / severity:** Doc gap, Medium
- **Docs:** `endpoints.md:91` (`req:json()`), `:187-204` (only byte limits are documented).
- **Actual:**
  - When parsing, depth 128 works and depth 129 makes `req:json()` return `nil` with no error. (I bisected 101, 120, 128 → parsed; 129, 150 … 1000 → `nil`.)
  - When encoding, an RPC echoing depth 120 on `--no-hot` returns an **HTML** 500 page instead of JSON.
  - Returning `inf`/`nan` from an endpoint gives a 500: `{"error":"./lyn-lua-wt/lua/lyn/util/json.lua:76: Cannot encode non-finite number (NaN/Inf) to JSON",...}`. `eval_expr("1/0")` is a natural way to hit it.
  - Any endpoint error on `--no-hot` returns an HTML page (`<h1>500 — Something went wrong</h1>`) to JSON clients.
- **Reproduced:** 2 times each.

### DC-14: Validator `min`/`max` count bytes, not characters
- **Category / severity:** Doc gap, Medium
- **Docs:** `endpoints.md:253-255`: "string length".
- **Repro:** `save_note` from `getting-started.md` (`max:120`) via RPC.
- **Actual:**
  ```
  70 x "é" (70 characters, 140 bytes)  -> 422 "The text field may not exceed 120."
  5 x 👩‍👩‍👧 (5 characters, 90 bytes)   -> 200
  ```
  The browser's "Characters remaining" counter in the same example also counts bytes: typing `héllo wörld` (11 characters) shows 107. Names in Greek, Thai or CJK hit limits at a half or a third of the expected length.
- **Reproduced:** 2 times.

### DC-15: The RPC 422 body does not match the documented shape
- **Category / severity:** Doc wrong, Medium
- **Docs:** `endpoints.md:292`: "When `validate(...)` fails inside an endpoint **or RPC**, ... this predictable JSON payload", with top-level `errors`.
- **Actual:**
  ```
  RPC:      {"data":{"errors":{"text":["The text field may not exceed 120."]}},"error":"...","ok":false}
  endpoint: {"error":"File must be at least 1 bytes","errors":{"file":[...]},"ok":false}
  ```
- **Reproduced:** 3 times.

### DC-16: The documented signed-download route cannot match the documented storage paths
- **Category / severity:** Doc wrong, Medium
- **Docs:** `uploads-and-storage.md:231` uses `-- @route('GET', '/storage/{path}')` for files stored with `file:store("attachments/task_" .. id)` (`:103`).
- **Actual:**
  ```
  /storage/attachments/task_7/23ff...d1.csv?expires=...&sig=...   -> 404 (NotFound page)
  /storage/onlyone?expires=1&sig=x                                -> 403 (route matched)
  ```
  No catch-all parameter is documented, so the docs give no way to serve the files.
- **Reproduced:** 2 times.

### DC-17: Repeated query and form keys keep only the last value; `[]` grouping only works for multipart
- **Category / severity:** Doc gap, Medium
- **Docs:** `uploads-and-storage.md:156`: "In a multipart form, repeated `tags[]` fields arrive as one list". Nothing is said about query strings or urlencoded bodies.
- **Actual:**
  ```
  GET ?a=1&a=2&a=3            query {"a":"3"}
  GET ?tag[]=x&tag[]=y         query {"tag[]":"y"}
  POST urlencoded tags[]=a&tags[]=b&x=1&x=2   form {"tags[]":"b","x":"2","tags":"c"}
  POST multipart  tags[]=a,b  x=1,2           form {"tags":["a","b"],"x":"2"}
  ```
  Empty `req.query` is also serialized as `[]` rather than `{}`.
- **Reproduced:** 2 times.

### DC-18: Batch RPC format undocumented
- **Category / severity:** Doc gap, Low
- **Docs:** `components.md:212`: "Batch RPC support up to `100` calls per request."
- **Actual:** both obvious guesses, a JSON array of calls and `{"calls":[...]}`, give `{"error":"Missing 'fn' field","ok":false} 400`.
- **Reproduced:** 1 time per guess.

### DC-19: CSRF refusal messages differ from the documented text
- **Category / severity:** Doc wrong, Low
- **Docs:** `endpoints.md:118`, `:339`, `upgrading.md:226`: `{ "ok": false, "error": "Cross-site request refused" }`.
- **Actual:**
  - `Origin: https://evil.example` gives `Cross-origin request refused`.
  - `Referer: https://evil...` gives `Cross-origin request refused`.
  - `Origin: null` gives `Null Origin refused`.
  - Only `Sec-Fetch-Site: cross-site` gives the documented text. The status (403) is right in all cases.
- **Reproduced:** 1 time per header.

### DC-20: A rate-limited RPC has no `Retry-After` header
- **Category / severity:** Bug, Low
- **Docs:** `auth-and-middleware.md:277`: "rate limit (`429` with `Retry-After`)", for pages, endpoints and RPCs.
- **Actual:**
  - An endpoint `@rate_limit(2,60)` sends `Retry-After: 59`.
  - An RPC `@rate_limit(30,60)` on the 31st call sends `HTTP/1.1 429` with no `Retry-After`. Its body is `{"data":{"retryAfter":59},...}`.
- **Reproduced:** 2 times.

### DC-21: A new visitor's first rapid RPCs each get their own session, so updates are lost
- **Category / severity:** Bug, Low
- **Docs:** not documented. `GET /chat` for a guest sets no session cookie; the first RPC response does.
- **Repro:** `clicks.mjs`, 30 clicks on a button that calls `bump_counter()` (`Session.put("clicks", n+1)`).
- **Actual:**
  ```
  {"mode":"burst","after30":"30/1","afterOneMore":"31/2","rpcRequests":31}
  {"mode":"paced","after30":"30/30","afterOneMore":"31/31","rpcRequests":31}
  ```
  With a cookie already set, 20 concurrent curl calls count correctly (4 to 23).
- **Reproduced:** 2 times.

### DC-22: The dev server ignores `Expect: 100-continue`, so large bodies stall for 1 s
- **Category / severity:** Perf, Low
- **Actual:** curl sends `Expect: 100-continue` for bodies over about 1 MiB:
  ```
  sink 0.5MB 0.0097s | 1MB 0.0096s | 2MB 1.036s | 4MB 1.016s | 8MB 1.069s
  sink 8MB with -H 'Expect:' 0.0179s
  ```
  This made my 50k-row CSV parse look superlinear (1.9 s against 0.72 s without the header).
- **Reproduced:** 2 times per size.

### DC-23: Each RPC round trip takes about 30 ms in dev (hot) mode, against about 5.5 ms with `--no-hot`
- **Category / severity:** Perf, Low
- **Repro:** a handler that awaits `server_echo(i)` 200 times (`#burst`).
- **Actual:** `BURST sum=20100 ms=6109` on `serve` (hot), against `BURST sum=20100 ms=1100` on `serve --no-hot`.
- **Reproduced:** 1 time each.

### DC-24: `lynlua check` crashes with a traceback on a Lua syntax error and points at the cache file
- **Category / severity:** Bug, Low
- **Docs:** `cli.md:90`: "reports any JSX, annotation, or Lua compilation problems. Exits with code `0` on success and `1` on errors".
- **Repro:** `app/repro/check_syntax_error.lynl.txt` (`local x = 1 +` on line 2).
- **Actual:**
  ```
  luajit: ../lyn-lua-wt/lua/lyn/project.lua:484: Compiled Lua load error in ui/pages/bad.lynl:
  ...d/badapp/.lyn/cache/compiled/ui_pages_bad.24abef987e.lua:62: unexpected symbol near 'return'
  stack traceback: ...
  ```
  The exit code is 1, but there is no `file:line` for the source. The same happened with a stray Markdown fence pasted from the docs.
- **Reproduced:** 2 times.

### DC-25: Typed `@param` on pages: query works but is undocumented; bad values are silently defaulted or give 404
- **Category / severity:** Doc gap, Low
- **Docs:** `pages.md:27-50` (path params only). `endpoints.md:337`: a typed path parameter "rejects non-integer URLs with `422`".
- **Actual:**
  - `-- @param page int = 1` on a page reads `?page=`. `/table?page=abc` and `?page=1e400` give 200 with page 1.
  - `/wizard/done/abc` (`@param id int`) gives 404, and `/wizard/done/1.5` gives 200 (id 1).
  - On endpoints, `?n=` with `@param n ?int` gives `422 Parameter 'n' must be an integer`, although `?type` is documented as "nil allowed".
- **Reproduced:** 1 to 2 times each.

### DC-26: Server JSON for a table with both `1` and `"1"` keys writes a duplicate key and drops a value
- **Category / severity:** Bug, Low
- **Docs:** `browser-stdlib.md:55-57` documents the collision *in the browser* only.
- **Repro:** reactive `mixed = { [1] = "one", ["1"] = "string-one", [3] = "three" }`.
- **Actual:** the hydration JSON is `"mixed":{"1":"string-one","1":"string-one","3":"three"}`. The key is emitted twice and `"one"` is lost even in the server's own output. After hydration, `mixed[1]` is `string-one` where SSR showed `one`.
- **Reproduced:** 2 times.

### DC-27: Invalid UTF-8 and control characters pass through to JSON and HTML unchanged
- **Category / severity:** Security, Low
- **Actual:**
  - The RPC arg `"a\xff\xfeb"` (raw bytes) is accepted and echoed as raw `\377\376` inside the JSON response, which is not valid UTF-8 JSON.
  - `?q=a%00b%01c%1bd%7fe%0d%0af` is written into HTML text as raw `a\x00b\x01c\x1bd\x7fe\r\nf`.

  It does not lead to script execution, since HTML escaping is intact.
- **Reproduced:** 1 time each.

### DC-28: Booleans render as empty text
- **Category / severity:** Doc gap, Low
- **Docs:** `components.md:57-80` does not say how `true`/`false`/`nil` interpolate.
- **Actual:** `true:[{true}] false:[{false}]` renders `true:[] false:[]`, and `{maybe}` (nil) renders empty. This is consistent, but a Lua user expects `tostring` behaviour.
- **Reproduced:** 1 time.

### DC-29: Dev error page cannot show the source
- **Category / severity:** Doc gap, Low
- **Docs:** `README.md:11` "Ignition-style Dev ErrorPage".
- **Actual:** for the `strlen` SSR error the page shows `Source — Source file unavailable`, and every frame points into `.lyn/cache/compiled/*.lua`, not the `.lynl` line.
- **Reproduced:** 2 times.

## 3. What held up

- **SSR at depth:**
  - 9 nested components passing props and children.
  - A recursive `TreeNode` 60 levels deep, 1,981 nodes, rendered in about 28 ms.
  - if/elseif chains including `-0`, `inf`, `nan` and `2^53`.
  - SSR-only loops nested three deep with `goto continue` and `break`, and short-circuit `and`/`or` in markup.
  - Empty lists and `nil` render cleanly.
- **10k table:** full 10,000-row render (961 KB) in 113-129 ms; filtered/sorted/paged views in 5-55 ms; unicode search (`東`, `Zürich`) correct.
- **Server parsing:** RFC 4180 CSV (quoted commas, `""`, embedded newlines, CRLF), a precedence-climbing expression parser, nested-list markdown, JSON with RTL, combining marks, ZWJ, flags and escaped surrogate pairs (round-trip exact), and `RpcError.raise(..., 422)` messages delivered as documented.
- **RPC hardening** works as documented:
  - Too many arguments → 400.
  - Unknown argument → 400.
  - Unknown function (including `os.execute` and page components) → 404.
  - Missing `X-Lyn-Rpc` → 403.
  - Cross-site → 403.
  - A 1,048,576-byte body → 413 exactly, while 1,048,000 is accepted.
  - Unexpected errors are masked as `Internal Server Error`.
- **Redirect safety:** `https://`, `//`, `/\`, `javascript:`, CRLF, encoded `//` and tab tricks all went to `/` and were logged.
- **Escaping:**
  - Text, every attribute type, class maps, style, `<title>`, `Page.meta`, `<textarea>`, the state JSON (`<`) and client-side re-renders are all escaped.
  - `javascript:` in `href`/`src` becomes `about:blank`.
  - No injected `<img>`/`<svg>` ever reached the DOM.
- **Uploads:** magic-byte sniffing (HTML posing as PNG refused with 422), filename sanitizing, random stored names, `min_bytes`, missing-file 422, and the CSRF check on multipart bodies.
- **Auth and session:**
  - `@auth` redirects to `/login` (also through SPA navigation).
  - `@auth('admin')` gives 403.
  - Register, login and logout work through RPC.
  - The rate limit hits on call 31.
  - The 3-step wizard keeps state in the session, guards redirect back, and `Page.not_found()` works.
- **Client logic:**
  - Nested-list add, remove, reorder, sort and rename.
  - A keyed move keeps the same DOM node (`sameNode=true`), and input focus survives re-renders.
  - Derived totals are correct.
  - A 1 MB string goes through state and an RPC in 159 ms.
- **SPA:** layout state survives navigation (`theme dark (3)`); 404 and auth redirects work through SPA navigation, as do back and `aria-current`. Static pages ship only the Layout's island JS.
- **Live:** a second isolated session saw a new message in about 1.8 s, and 200 concurrent curl RPCs all got 200 on both servers. One early hot-mode run had 23 connection failures that I could not reproduce afterwards.
- **Docs example:** the getting-started notes example, run verbatim, works for the happy path.

## 4. Not tested

- OAuth, Mail, Queue workers, Schedule, Mesh/`--split`, OpenResty, Redis/Mercure: they need external services or more setup than the time allowed.
- Studio and the Admin console UI, and HMR edit-and-reload behaviour in the browser: out of the brief's focus.
- Production mode (`LYN_ENV=production`): `--no-hot` was used as a stand-in for error masking.
- `BrowserSession` (it runs the framework's `tests/js` harness): I used real Chrome instead.
- `Context.define` policies and `strict` mode.

## 5. Environment

- **OS:** macOS (Darwin 25.6.0, arm64)
- **Runtime:** LuaJIT 2.1.1792588164 (`/opt/homebrew/bin/luajit`)
- **Framework:** `lynlua version` prints `lyn-lua 0.3.0 (LuaJIT 2.1.1792588164)`; worktree commit `e54a90f` (Merge PR #10, Release v0.3.0)
- **Browser:** Google Chrome 159.0.8154.60, headless (`--headless=new`), driven through CDP on port 9289
- **Tools:** Node v24.11.0 (the CDP driver), curl, Python 3.15 (fixtures)
- **Servers:** `lynlua serve lyn-lua-app --port=9280` (hot) and `--port=9281 --no-hot`

## 6. Reading log (framework files, in order)

1. `README.md`
2. `llms.txt`
3. `docs/README.md`
4. `docs/getting-started.md`
5. `docs/components.md`
6. `docs/browser-stdlib.md`
7. `docs/endpoints.md`
8. `docs/pages.md`
9. `docs/cli.md`
10. `docs/testing.md`
11. `docs/context.md`
12. `docs/snippets.md`
13. `docs/auth-and-middleware.md`
14. `docs/uploads-and-storage.md`
15. `docs/live.md`
16. `SECURITY.md`
17. `docs/upgrading.md`: read to line ~162, later grepped for "Cross-site request refused" (line 226)
18. `docs/getting-started.md` lines 225-284 again, copied verbatim into `ui/pages/notes.lynl`
19. Later, `grep -n` over `docs/*.md` to collect the line numbers cited above

**Other things seen:**
- CLI output: `lynlua version/new/check/list/migrate/migrate:status/serve`.
- `lynlua compile` (documented as "Great for learning how the compiler works"), used twice. I looked only at its byte-size line and the first ~30 lines of generated Lua (the module prologue) for one file.
- Stack traces and dev error pages the server returned.
- No file under `lua/`, `runtime/`, `bin/` (bodies), `tests/`, `examples/` or `.lyn/cache` was opened.

**Rule slip:** when I checked my own output folder I ran `ls <worktree>/feedback | head`, which listed the names of the
files in `feedback/`: `hardening-baseline.md`, `hardening-round2.md`, `hardening-round3.md`. `SECURITY.md` names the same
files. I did not open any of them.
