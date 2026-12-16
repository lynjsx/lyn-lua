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
| 1-based array indexing (`items[1]`) | Compiled via `lua_index` / `lua_set_index`: `items[1]` reads JS index `0`, and `items[1] = nil` removes index `0`. |
| Length operator (`#items`, `#str`) | Compiled via `len(v)`: works on strings, arrays, and key-value tables (returns `0` for `nil`). |
| Lua truthiness (`if x then`) | Compiled via `lua_bool(v)`: only `false` and `nil` are falsy! `0` and `""` are **truthy**, just like Lua. |
| String concatenation (`a .. b`) | Compiled via `lua_concat(a, b)`: converts numbers safely and treats `nil` as `""` in browser expressions. |
| Equality (`==`, `~=`) | Compiled to JavaScript equality checks matching Lua's behavior. |
| 1-based `string.sub(s, 1, 3)` | Supports negative indices (`string.sub(s, -3)`) and inclusive 1-based bounds, matching LuaJIT! |
| Colon string methods (`s:lower()`, `s:sub(1, 4)`) | Supported for `lower`, `upper`, `sub`, `find`, `gsub`, `rep`, `reverse`, `len`, `format`, and `byte`. |

## Complete Reference: Browser-Supported Lua & Lyn Functions

All functions below are verified directly against `lua/lyn/compiler/lua_to_js.lua` and `runtime/lua.js`.

### 1. Core Lua Helpers

| Lua Call | Behavior in Browser |
| --- | --- |
| `len(v)` / `#v` / `count(v)` | Length of string, array, or object key count (`0` for `nil`). |
| `tostring(v)` | Converts value to string (`nil` -> `"nil"`, `true` -> `"true"`). |
| `tonumber(v, base)` | Parses number (optional radix `base`); returns `nil` if invalid. |
| `type(v)` | Returns Lua type name: `"nil"`, `"boolean"`, `"number"`, `"string"`, `"function"`, or `"table"`. |

### 2. String Functions (`string.*` & Lyn String Helpers)

| Lua Call | Behavior in Browser |
| --- | --- |
| `string.len(s)` / `strlen(s)` | UTF-8 string length. |
| `string.lower(s)` / `strtolower(s)` | Lowercase string. |
| `string.upper(s)` / `strtoupper(s)` | Uppercase string. |
| `string.sub(s, i, j)` | 1-based inclusive substring (supports negative `i` and `j`). |
| `string.find(s, needle, init)` | Plain substring search returning 1-based index or `nil`. |
| `string.gsub(s, needle, repl)` | Replaces all literal occurrences of `needle` with `repl`. |
| `string.rep(s, n, sep)` | Repeats `s` `n` times with optional separator `sep`. |
| `string.reverse(s)` | Reverses string characters. |
| `string.byte(s, i)` | Character code at 1-based index `i` (supports negative index). |
| `string.char(...)` | Builds string from numeric character codes. |
| `string.format(fmt, ...)` / `sprintf(fmt, ...)` | Supports `%s`, `%d`, `%f`, `%x`, `%X`, `%o`, `%q`, width, precision, `0`-padding, and `-` left-align. |
| `trim(s)` / `ltrim(s)` / `rtrim(s)` | Trims leading/trailing whitespace. |
| `str_contains(haystack, needle)` | Returns `true` if `haystack` contains `needle`. |
| `str_starts_with(s, prefix)` | Returns `true` if `s` starts with `prefix`. |
| `str_ends_with(s, suffix)` | Returns `true` if `s` ends with `suffix`. |
| `str_replace(search, repl, subject)` | Plain string replacement across `subject`. |
| `split(s, sep)` / `explode(sep, s)` | Splits string into a Lua list table. |
| `implode(sep, tbl)` | Joins list elements with `sep`. |
| `substr(s, start, length)` | 0-based slice helper (supports negative `start`). |
| `urlencode(s)` / `rawurlencode(s)` | URL query / RFC 3986 percent-encoding. |
| `http_build_query(tbl)` | Encodes key-value table into `a=1&b=2` query string. |
| `escape_html(s)` / `htmlspecialchars(s)` | Escapes `&`, `<`, `>`, `"`, `'`. |
| `nl2br(s)` | Converts newlines to HTML line-break tags. |
| `slugify(s)` | Converts text to lowercase URL slug (`"Hello World!"` -> `"hello-world"`). |
| `humanize(s)` | Turns snake/camel identifiers into Title Case (`"due_date"` -> `"Due Date"`). |
| `number_format(num, decimals, decPt, thouSep)` | Formats numbers with thousands separators (`number_format(1250.5, 2)` -> `"1,250.50"`). |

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
| `math.abs` / `math.floor` / `math.ceil` / `math.round` | Standard numeric rounding (`abs`, `floor`, `ceil`, `round` also available bare). |
| `math.min(...)` / `math.max(...)` | Minimum / maximum across numeric arguments. |
| `math.sqrt(n)` / `math.pow(a, b)` / `math.fmod(a, b)` | Square root, exponentiation, floating remainder. |
| `math.clamp(n, lo, hi)` | Clamps `n` into `[lo, hi]`. |
| `math.random([m [, n]])` | `0..1` float, `1..m` int, or `m..n` int (Lua-compatible). |
| `os.time()` / `time()` | Current Unix timestamp in seconds. |
| `json_encode(v, pretty)` / `json_decode(s)` | JSON serialization and safe parsing (`nil` on invalid JSON). |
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
- Full Lua pattern matching features like `%b()`, frontier patterns `%f[...]`, or captures in `string.gsub` (remember: browser `string.find` and `string.gsub` perform **plain literal** matching!)

Whenever an event handler needs one of those capabilities, simply put it in a lowercase server function in the same file (or in `ui/actions/`) and call that function from the handler!

## Common Mistakes & Troubleshooting

- **Using Lua regex patterns like `string.gsub(s, "%s+", " ")` inside a browser handler**: On the server, LuaJIT's `string.gsub` supports Lua patterns (`%s+`), whereas browser `string_gsub` performs plain literal replacement to stay tiny and predictable. Either do pattern matching inside a server RPC, or use `trim()` / `str_replace()` / `split()` in browser code.
- **Calling `db("tasks"):get()` inside `onClick`**: Database queries cannot execute in the browser! Move `db("tasks"):get()` into a lowercase function `function load_tasks()` and call `load_tasks()` from `onClick`.
- **Confusing `for i, v in ipairs(t)` with JSX rendering**: Inside `{...}` inside JSX, return an array of elements using `table_map(items, function(item, i) return <li key={item.id}>...</li> end)` instead of a `for` loop statement.

## Try It Yourself

Run `./bin/lynlua compile examples/app.lynl` and inspect the output size. Then add a `number_format(count * 1000, 2)` call to `Counter` and re-run `./bin/lynlua compile` to see how Lyn Lua tree-shakes only the helper you just used.

## Next Steps

- Build rich tables and virtual lists in seconds with [UI Kit & Scaffolding](ui-components.md).
- Create validated REST endpoints in [JSON Endpoints & Validation](endpoints.md).
