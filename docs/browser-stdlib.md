# Lua in the Browser (`browser-stdlib`)

When you write reactive derived values, JSX interpolations, or `onClick` handlers inside a `.lynl` component, you write **Lua** — not JavaScript. Lyn Lua's transpiler (`lua/lyn/compiler/lua_to_js.lua`) compiles your Lua expressions and statements to JavaScript while preserving Lua's semantics, and `lua/lyn/runtime/browser_functions.lua` **tree-shakes** the browser runtime so each page ships **only** the exact Lua helpers that page calls.

## What You Will Learn

- How Lua 1-based indexing, truthiness, string concatenation, and `#` length keep Lua behavior in the browser.
- Every single Lua stdlib function and Lyn helper that compiles to browser JavaScript.
- Which browser Web APIs (`window`, `document`, `localStorage`, `Intl`, `FormData`, etc.) are directly accessible inside handlers.
- What stays **server-only** and how to bridge to it cleanly via server RPCs.

## Mental Model: Tree-Shaken Lua Parity

Imagine you write this inside an interactive component:

```lua
local clean = string.lower(trim(query))
local matches = table_filter(items, function(item)
  return str_contains(string.lower(item.title), clean)
end)
```

When Lyn Lua compiles your page:
1. `lua_to_js.lua` compiles `string.lower(...)`, `trim(...)`, `table_filter(...)`, and `str_contains(...)` into calls on the tiny browser runtime (`__pe.php.*`).
2. `BrowserFunctions.for_js(js_code)` scans the generated JS for that page and bundles **only** those four helpers (plus their direct helper dependencies) from `runtime/dist/lua.json`.
3. Every unused helper costs **0 bytes** on the wire.

## Lua Semantics Preserved in the Browser

Students often worry about subtle bugs between Lua and JavaScript. Lyn Lua preserves these key Lua behaviors automatically:

| Lua Feature | How Lyn Lua Compiles It in the Browser |
| --- | --- |
| 1-based array indexing (`items[1]`) | Compiled via `lua_index` / `lua_put`: `items[1]` reads JS index `0`. `t[k] = nil` and `t.k = nil` remove the key (a list's last item goes; one in the middle leaves a hole, as in Lua). A list given any other key (`t.name = ...` on `{}`) becomes a map. |
| Length operator (`#items`, `#str`) | Compiled via `lua_len(v)`: a string's bytes, a table's sequence length (`#{ a = 1 }` is `0`). `len(t)` / `count(t)` count every key, as on the server. |
| Lua truthiness (`if x then`) | Compiled via `lua_bool(v)`: only `false` and `nil` are falsy! `0` and `""` are **truthy**, just like Lua. |
| String concatenation (`a .. b`) | Compiled via `lua_concat(a, b)`: numbers written as LuaJIT writes them (`%.14g`: `0.1 + 0.2 .. ""` is `"0.3"`, `1e15` is `"1e+15"`); `nil` becomes `""` in the browser (an error in Lua). |
| Equality (`==`, `~=`) | Compiled to `===` (tables and browser objects by identity, `1 ~= "1"`); `x == nil` is also true for a missing key. |
| Arithmetic (`+`, `%`) | `"10" + 1` is `11` (`lua_add` coerces numeric strings as Lua does); `-7 % 3` is `2` (`lua_mod`: the divisor's sign). |
| Tables (`{ ... }`, `pairs`, `ipairs`) | A list literal is a JS array; one with keys is a plain object, or built by `lua_table()` (in source order) when a key is computed, integer-like or mixed with list items. `pairs` gives a list's keys as `1..n` and a map's keys in their order; `ipairs` stops at the first `nil`. |
| Strings are bytes (`string.sub(s, 1, 3)`, `#s`) | As in LuaJIT: positions, lengths and `string.byte` count UTF-8 bytes, so `string.sub("héllo", 1, 2)` is `"h"` plus half of `é` on both sides. A cut character reads as U+FFFD (`�`) in the browser, and the server writes the same U+FFFD when it sends such a string (see [Strings and bytes](#strings-and-bytes)). Use `utf8_len(s)` to count characters. |
| Colon string methods (`s:lower()`, `s:sub(1, 4)`) | Supported for `lower`, `upper`, `sub`, `find`, `match`, `gmatch`, `gsub`, `rep`, `reverse`, `len`, `format`, and `byte`. |

## Tables: Key Order, Key Types and Numbers

A table in the browser is a JS array (a list) or a plain object (a map), and JS lists an object's integer-like keys
(`"2"`, `"10"`) first, in ascending order. Lyn Lua keeps Lua's view of them:

- **Key order.** Lua gives `pairs()` no order, so on the server it is whatever LuaJIT does. Where the server is
  deterministic, the browser agrees: `json_encode` sorts a map's keys as `lyn.util.json` does, and state the server
  sends (a component's state, RPC results, live events) keeps the key order of the server's JSON. Its JSON
  (`{"10":2,"2":3,"b":1}`) is read with `__pe.php.parseJson`, not `JSON.parse`, so `pairs(t)` gives `10, 2, b`, and
  what the browser sends back is the same text. A map built in the browser loops in the order its keys were added
  (a key removed and added again goes last). Don't rely on that order in code the server also runs.
- **`1` and `"1"` are one key in JSON and in the browser.** In Lua they are two different keys; a JSON object and a
  JS object have one key `"1"`. The server's JSON writes such a table with the number key's value only (`{ [1] =
  "a", ["1"] = "b" }` is `{"1":"a"}`), so state and RPC results never carry a duplicate key. The browser reads the key
  as the number `1`: built in the browser, `{ [1] = "a", ["1"] = "b" }` has the one key `1` (`"b"`, the last write), and
  `json_decode('{"1":"a"}')[1]` is `"a"` in the browser but `nil` on the server, where the key is the string `"1"`.
  A float key is its string (`t[1.5]` is the key `"1.5"`) and so is a boolean one (`t[true]` is `t["true"]`).
- **A list given another key becomes a map.** `local t = {}` is a JS array; `t.name = "x"` replaces it with a map
  (keys `1..n` for its items). The variable, state or prop you assigned through gets the new map; another reference
  to the old list (a function's parameter, say) still sees the list.
- **Holes.** `t[2] = nil` in `{ 1, 2, 3 }` leaves a hole, as in Lua: `ipairs` stops at it, and `json_encode` writes
  an object (`{"1":1,"3":3}`). `#t` of a table with holes is any of its borders in Lua; the browser gives the list's
  length without trailing `nil`s. A list `json_decode` read with a `null` in it stays a list in the browser.
- **Numbers.** LuaJIT and JS both have only doubles, so there is no int/float split. Numbers are written as LuaJIT
  writes them (`%.14g`) by `tostring`, `..`, `table.concat`, `string.format("%s")`, text bindings and attribute
  values. JSON keeps every number's value: `json_encode`, RPC results, state and live events write the shortest text
  that reads back as the same double (`1/3` is `0.3333333333333333`, `2^53 + 2` is `9007199254740994`), on the server
  and in the browser. Integers stay exact up to `2^53` (9007199254740992); beyond that a number is the nearest
  double, as in LuaJIT, and is never turned into a string. `NaN`, `inf` and `-inf` have no JSON form: they are
  written as `null`, so `json_encode({ 0/0 })` is `[null]` and an endpoint returning `1/0` answers `null`. `tostring(0/0)` is `"nan"` (LuaJIT prints `"-nan"` on some platforms). A number
  exactly halfway between two 14-digit ones (`123456789012345`) rounds to even, as in current LuaJIT; older builds,
  such as Ubuntu's 2.1.1761786044, round it up on the server. The same goes for `string.format` of an exact tie:
  `string.format("%.2f", 0.125)` is `"0.12"` in the browser and in current LuaJIT, and `"0.13"` on those older builds.
- **Errors Lua raises.** Comparing a number with a string (`1 < "2"`), arithmetic on a non-numeric string, or
  concatenating `nil` raise errors in Lua; in the browser the comparison is JS's, `..` treats `nil` as `""`, and
  `"abc" + 1` throws.
- **Attributes.** `class={ { "btn", active = flag } }`, `style={ { color = c } }` and boolean attributes
  (`disabled={0}` is disabled: `0` is true) render as `lyn.runtime.html` writes them: the list's items, then the
  string keys whose value is true, sorted.

`tests/test_parity.lua` runs the same fixtures through LuaJIT and, compiled, through Node on `runtime/dist`, and
compares the results with each key's type shown.

## Strings and Bytes

A Lua string is bytes; a JS string is UTF-16. The browser keeps Lua's view: `#s`, `string.len`, `string.sub`,
`string.find`, `string.byte`, patterns and `string.format` widths count UTF-8 bytes, as LuaJIT does, so the same code
gives the same answer in both places:

```lua
local s = "héllo"
local n = #s                            -- 6 (é is 2 bytes)
local chars = utf8_len(s)               -- 5
local first = string.sub(s, 1, 1)       -- "h"
local i, j = string.find(s, "l+")       -- 4, 5
local word = string.match("id=42", "%a+=(%d+)") -- "42"
```

A string cut inside a character (`string.sub("é", 1, 1)`) holds a byte that isn't UTF-8 on its own. The browser shows
it as U+FFFD (`�`), and so does everything the server writes: JSON (RPC results, state, endpoints) and HTML text
replace invalid UTF-8 with U+FFFD, and HTML text also replaces control characters other than tab, CR, LF and FF.
An RPC or endpoint whose JSON body isn't valid UTF-8 gets a `400 Invalid JSON payload`; a lone UTF-16 surrogate
written as an escape (`"\ud800"`) reads as U+FFFD.

## Statements in Handlers

Handlers, local functions and derived values (with the `if`s and loops of the component's body that they come from, see
[Conditions: `if`](components.md#conditions-if)) compile statement by statement. All of Lua's statements compile:
`if`/`elseif`, numeric and generic `for` (`pairs`, `ipairs`, `string.gmatch`), `while`, `repeat ... until`,
`do ... end`, `break`, `goto continue` with a `::continue::` label at the end of the loop body, `local a, b = f()`
with functions that return several values (`string.find`, `string.match`, `string.gsub`, `string.byte`, `pcall`),
and multiple assignment (`a, b = b, a`):

```lua
local function addAll()
  for _, raw in ipairs(drafts) do
    local text = trim(raw)
    if text == "" then goto continue end
    items[#items + 1] = text
    ::continue::
  end
  local tries = 0
  repeat tries = tries + 1 until tries >= 3
  first, last = last, first
end
```

A local named like a JS keyword or a runtime name (`new`, `default`, `this`, `s`, `p`, `e`) is renamed for you.
What has no browser form is a compile error with the `.lynl` file and line (`lynlua check`, `compile` and `serve`
report it), never JavaScript that fails later: a `goto` to anywhere but the end of its loop, `return a, b`,
`string.gmatch` outside a `for ... in`, `io`, `os.date`, `require`, `coroutine`, `setmetatable`, a `string.`/`table.`/
`math.` function this page doesn't list, and server-only names (`db`, `Auth`, `Session`, ...) outside a call to a
server function.

## Handling Errors: `pcall` and `error`

`pcall(f, ...)` and `error(v)` work in handlers as in Lua, including around server functions: a failed call gives
`false` and a table `{ message, status, errors, data }`, where `errors` holds a failed `validate()`'s messages by
field.

```lua
function save_note(text)
  validate({ text = text }, { text = "required|string|min:2|max:120" })
  return db("notes"):insert({ text = text })
end

function NoteForm()
  local draft = ""
  local problem = ""
  local function save()
    local ok, err = pcall(save_note, draft)
    if ok then
      draft = ""
      problem = ""
    else
      problem = err.errors and err.errors.text and err.errors.text[1] or err.message
    end
  end
  return (
    <form onSubmit={function(e) e.preventDefault() save() end}>
      <input value={draft} onInput={function(e) draft = e.target.value end} />
      <p class="error">{problem}</p>
      <button type="submit">Save</button>
    </form>
  )
end
```

Without `pcall`, a failed server call stops the handler and is reported in the console (`lyn:error`). For a
request with reactive loading and error slots, use `call(save_note, { lazy = true })` instead (see
[call()](components.md#rule-5-async-fetches--upload-progress-with-call)).

## Complete Reference: Browser-Supported Lua & Lyn Functions

All functions below are verified directly against `lua/lyn/compiler/lua_to_js.lua` and `runtime/lua.js`.

### 1. Core Lua Helpers

| Lua Call | Behavior in Browser |
| --- | --- |
| `len(v)` / `count(v)` | A string's bytes, or a table's number of keys (`0` for `nil`). |
| `#v` | A string's bytes, or a table's sequence length (`0` for a map). |
| `tostring(v)` | As LuaJIT: `nil` -> `"nil"`, numbers with `%.14g` (`1/3` -> `"0.33333333333333"`, `1/0` -> `"inf"`). |
| `tonumber(v, base)` | As LuaJIT: decimal, hex (`0x1p4`), binary (`0b101`), `inf`/`nan`; with `base`, digits of that base only; `nil` if invalid. |
| `type(v)` | Returns Lua type name: `"nil"`, `"boolean"`, `"number"`, `"string"`, `"function"`, or `"table"`. |

### 2. String Functions (`string.*` & Lyn String Helpers)

| Lua Call | Behavior in Browser |
| --- | --- |
| `string.len(s)` / `strlen(s)` | The string's length in bytes (`strlen("é")` is `2`), as on the server. |
| `utf8_len(s)` | The string's length in characters (code points): what `validate()`'s `min`/`max` count. |
| `string.lower(s)` / `strtolower(s)` | ASCII letters lowercased (LuaJIT's C locale): `"ÉA"` -> `"Éa"`. |
| `string.upper(s)` / `strtoupper(s)` | ASCII letters uppercased. |
| `string.sub(s, i, j)` | 1-based inclusive byte positions, negative from the end. |
| `string.find(s, pattern, init, plain)` | Lua patterns (`%d+`, `[%w_]`, `%b()`, `%f[%w]`, captures, anchors) on bytes; returns start, end and captures. `plain = true` searches for the text itself. |
| `string.match(s, pattern, init)` | The match, or its captures, as in Lua. |
| `string.gmatch(s, pattern)` | Only as the iterator of a `for ... in` loop: `for k, v in string.gmatch(s, "(%w+)=(%w+)") do ... end`. |
| `string.gsub(s, pattern, repl, n)` | Lua patterns; `repl` is a string (with `%1`), a table or a function; returns the string and the count. |
| `string.rep(s, n, sep)` | Repeats `s` `n` times with optional separator `sep`. |
| `string.reverse(s)` | Reverses the bytes. |
| `string.byte(s, i, j)` / `string.char(...)` | Byte values (0-255) / a string of bytes. |
| `string.format(fmt, ...)` / `sprintf(fmt, ...)` | As LuaJIT's: `%d %i %u %c %x %X %o %e %E %f %g %G %q %s %%` with flags, width and precision (widths count bytes); `%q` writes a Lua string literal as LuaJIT does (a newline becomes a backslash and a newline, a zero byte `\0`). |
| `trim(s)` / `ltrim(s)` / `rtrim(s)` | Trims ASCII whitespace (space, tab, CR, LF, VT, FF). |
| `str_contains(haystack, needle)` | Returns `true` if `haystack` contains `needle`. |
| `str_starts_with(s, prefix)` | Returns `true` if `s` starts with `prefix`. |
| `str_ends_with(s, suffix)` | Returns `true` if `s` ends with `suffix`. |
| `str_replace(search, repl, subject)` | Plain string replacement across `subject`. |
| `split(s, sep)` / `explode(sep, s)` | Splits string into a Lua list table. |
| `implode(sep, tbl)` | Joins the list's items (`t[1]`, `t[2]`, ...) with `sep`. |
| `substr(s, start, length)` | PHP's `substr` on bytes: `start` is 0-based; a negative `start` or `length` counts from the end. |
| `urlencode(s)` / `rawurlencode(s)` | URL query / RFC 3986 percent-encoding of the UTF-8 bytes. |
| `http_build_query(tbl)` | Encodes a key-value table as `a=1&b=2`, keys sorted. |
| `escape_html(s)` / `htmlspecialchars(s)` | Escapes `&`, `<`, `>`, `"`, `'`; invalid UTF-8 and control characters other than tab, CR, LF and FF become U+FFFD. |
| `nl2br(s)` | Puts `<br />` before each newline. |
| `slugify(s)` | ASCII letters and digits, lowercased, joined by `-` (`"Hello World!"` -> `"hello-world"`; other characters are dropped). |
| `humanize(s)` | Turns snake/camel identifiers into Title Case words, as the server's (`"due_date"` and `"dueDate"` -> `"Due Date"`). |
| `number_format(num, decimals, decPt, thouSep)` | Thousands separators and `decimals` places, rounding halves away from zero on the number's exact value (`number_format(1250.5, 2)` -> `"1,250.50"`, `number_format(-0.4)` -> `"0"`, `number_format(2.675, 2)` -> `"2.67"`: 2.675 is 2.67499... as a double). |

### 3. Table & List Functions (`table.*` & Functional Helpers)

| Lua Call | Behavior in Browser |
| --- | --- |
| `table_map(t, fn)` | Returns a new list with `fn(item, idx)` applied (1-based `idx`). |
| `table_filter(t, fn)` | Returns a new list containing elements where `fn(item, idx)` is Lua-truthy. |
| `table_reduce(t, fn, init)` | Folds table via `fn(acc, val, key)` starting from `init`. |
| `table_find(t, fn_or_val)` | Returns first matching element or `nil`. |
| `table_contains(t, needle)` / `in_array(needle, t)` | Returns `true` if `needle` is in `t`. |
| `table_slice(t, first, last)` | 1-based inclusive slice of list `t`. |
| `table_merge(a, b)` | Concatenates two lists, or shallow-merges two key-value tables. |
| `table_reverse(t)` | Returns a reversed shallow copy of list `t`. |
| `table_unique(t)` | Deduplicates values preserving first-seen order. |
| `table_sum(t)` / `array_sum(t)` | Numeric sum of all values in `t`. |
| `table_keys(t)` / `table_values(t)` / `table_count(t)` | Keys list, values list, or entry count. |
| `table.concat(t, sep, i, j)` | Joins elements from index `i` to `j` with `sep`. |
| `table.insert(t, [pos,] val)` | Inserts into array (1-based `pos`). |
| `table.remove(t, pos)` | Removes and returns element at 1-based `pos` (default last). |
| `table.sort(t, comp)` | Sorts list using optional `comp(a, b)` returning boolean. |

### 4. Math, Time, JSON, Z-Index & RBAC Helpers

| Lua Call | Behavior in Browser |
| --- | --- |
| `math.abs` / `math.floor` / `math.ceil` / `math.round(n, precision)` | `round` rounds halves away from zero after reading the number to 15 significant digits (`round(1.005, 2)` is `1.01`, `round(-2.5)` is `-3`); `abs`, `floor`, `ceil`, `round` are also available bare. |
| `math.min(...)` / `math.max(...)` | Minimum / maximum across numeric arguments. |
| `math.sqrt(n)` / `math.pow(a, b)` / `math.fmod(a, b)` | Square root, exponentiation, floating remainder. |
| `math.clamp(n, lo, hi)` | Clamps `n` into `[lo, hi]`. |
| `math.random([m [, n]])` | `0..1` float, `1..m` int, or `m..n` int (Lua-compatible). |
| `os.time()` / `time()` | Current Unix timestamp in seconds. |
| `json_encode(v, opts)` / `json_decode(s)` | As `lyn.util.json`: a table with keys `1..n` is a list, any other an object with its keys sorted; numbers in their shortest round-trip form, `NaN`/`inf` as `null`; `opts` is `{ pretty = true, sort_keys = false }` (or `true` for pretty). `json_decode` keeps the text's key order, drops `null` keys, and returns `nil` on invalid JSON or JSON nested deeper than 128 levels. |
| `z_index(layer, offset)` / `z_index_next` / `z_index_current` / `z_index_release` | Semantic stacking layer helpers matching `lyn.runtime.z_index`. |
| `is_allowed(key)` / `isAllowed(key)` | Checks RBAC permissions against `<meta name="lyn-permissions">` (supports `*`, `group.*`, and pipe-separated OR expressions). |

## Browser Web APIs Directly Available in Handlers

`lua_to_js.lua` recognizes standard browser globals so you can call Web APIs cleanly inside event handlers without wrappers:

- DOM & Window: `window`, `document`, `console`, `navigator`, `location`, `history`, `alert`, `confirm`, `prompt`
- Storage & Timers: `localStorage`, `sessionStorage`, `setTimeout`, `clearTimeout`, `setInterval`, `clearInterval`, `requestAnimationFrame`, `queueMicrotask`
- Data & Network: `fetch`, `FormData`, `File`, `Blob`, `URL`, `URLSearchParams`, `Intl`, `Date`, `JSON`, `Math`, `structuredClone`, `Event`, `CustomEvent`

Example — persisting a user preference in `localStorage`:

```lua
local function toggleCompact()
  compact = not compact
  localStorage.setItem("ui_compact", compact and "1" or "0")
end
```

## What Stays Server-Only?

Anything that touches files, sockets, databases, cryptography, OS processes, or LuaJIT `ffi` runs **only on the server**:

- `db(...)`, `Db`, `Model`, `Schema`, `Migrator`
- `require("lyn.*")`, `require("ffi")`, `io.*`, `os.execute`, `os.getenv`, `env(...)`, `config(...)`
- `Auth`, `Session`, `Storage`, `Mailer`, `Queue`, `Schedule`, `Outbound`
- `validate(...)` (runs on the server inside your RPC or endpoint)

Whenever an event handler needs one of those capabilities, simply put it in a lowercase server function in the same file (or in `ui/actions/`) and call that function from the handler!

## Common Mistakes & Troubleshooting

- **Counting characters with `#s`**: `#s` counts bytes, in the browser as on the server. Use `utf8_len(s)` for a "characters left" counter (that is what `validate()`'s `max:` counts).
- **Calling `db("tasks"):get()` inside `onClick`**: Database queries cannot execute in the browser! Move `db("tasks"):get()` into a lowercase function `function load_tasks()` and call `load_tasks()` from `onClick`.
- **Confusing `for i, v in ipairs(t)` with JSX rendering**: Inside `{...}` inside JSX, return an array of elements using `table_map(items, function(item, i) return <li key={item.id}>...</li> end)` instead of a `for` loop statement.

## Try It Yourself

Run `./bin/lynlua compile examples/app.lynl` and inspect the output size. Then add a `number_format(count * 1000, 2)` call to `Counter` and re-run `./bin/lynlua compile` to see how Lyn Lua tree-shakes only the helper you just used.

## Next Steps

- Build rich tables and virtual lists in seconds with [UI Kit & Scaffolding](ui-components.md).
- Create validated REST endpoints in [JSON Endpoints & Validation](endpoints.md).
