# JSON Endpoints, Typed Parameters & 27-Rule Validation

Alongside HTML pages and internal UI RPCs, Lyn Lua lets you expose clean REST JSON and `multipart/form-data` HTTP APIs for mobile apps, webhooks, third-party integrations, and CLI scripts simply by adding `-- @route(...)` above any lowercase Lua function in a `.lynl` file.

## What You Will Learn

- How to define REST endpoints with `-- @route('METHOD', '/path/{param}')`.
- How `-- @param` coerces path params, query strings, JSON bodies, `Request`, and `UploadedFile` automatically.
- How to return custom HTTP status codes, headers, or `RpcError` responses.
- Every single one of Lyn Lua's **27 built-in `validate()` rules**, dot/wildcard paths, custom closures, and the exact HTTP `422` error payload.

## Mental Model: Endpoints vs RPCs

- **RPCs (`POST /_lyn/rpc`)**: Lowercase functions called from inside your own `.lynl` components. They are same-origin CSRF-protected and meant for your web UI.
- **HTTP Endpoints (`-- @route(...)`)**: Lowercase functions explicitly mounted at public REST URLs like `GET /api/tasks` or `POST /api/tasks/{id}/attachments`. Any HTTP client (`curl`, mobile app, webhook) can call them (a browser on another site can't send `POST`, `PUT`, `PATCH` or `DELETE`: see below), and returning any Lua table automatically serializes to JSON with `Content-Type: application/json`.

## Defining JSON Endpoints (`-- @route` & `-- @param`)

Put endpoint files anywhere under `ui/` (by convention `ui/api/*.lynl`):

```lua
-- ui/api/tasks.lynl
local Response = require("lyn.http.response")

-- 1. GET with query parameter and default value
-- @route('GET', '/api/tasks')
-- @param status ?string
-- @param limit int = 25
function api_list_tasks(status, limit)
  local q = db("tasks"):order_by("id", "desc"):limit(math.min(limit, 100))
  if status and status ~= "" then
    q = q:where("status", status)
  end
  return { ok = true, items = q:get() }
end

-- 2. GET with typed path parameter
-- @route('GET', '/api/tasks/{id}')
-- @param id int
function api_get_task(id)
  local task = db("tasks"):find(id)
  if not task then
    RpcError.raise("Task #" .. tostring(id) .. " not found", 404)
  end
  return { ok = true, task = task }
end

-- 3. POST with JSON body, validation, auth, rate limit, and HTTP 201 status
-- @route('POST', '/api/tasks')
-- @auth
-- @rate_limit(30, 60)
-- @param title string
-- @param priority string = "medium"
-- @param points int = 3
function api_create_task(title, priority, points)
  local clean = validate(
    { title = trim(tostring(title or "")), priority = priority, points = points },
    {
      title = "required|string|min:2|max:140",
      priority = "in:low,medium,high,critical",
      points = "integer|between:1,21",
    }
  )
  local id = db("tasks"):insert_get_id({
    title = clean.title,
    priority = clean.priority,
    points = tonumber(clean.points),
    status = "todo",
  })
  return Response.json({ ok = true, task = db("tasks"):find(id) }, 201)
end

-- 4. DELETE with permission enforcement and raw Request access
-- @route('DELETE', '/api/tasks/{id}')
-- @permission('tasks.delete')
-- @param id int
-- @param req Request
function api_delete_task(id, req)
  local deleted = db("tasks"):where("id", id):delete()
  if deleted == 0 then
    RpcError.raise("Task not found", 404)
  end
  return { ok = true, deleted = id, ip = req.ip }
end
```

### How Parameter Binding & Coercion Work

`lyn.routing.endpoints` resolves each function parameter in this exact order:

1. `Request` (`-- @param req Request`): receives the full `lyn.http.request` object (`req.method`, `req.path`, `req.query`, `req.headers`, `req.form`, `req.files`, `req:json()`, `req:bearer_token()`, `req:header(name)`, `req.ip`).
2. `UploadedFile` (`-- @param file UploadedFile` or `file`): binds the uploaded file from `req.files` (or raises HTTP `422` if required and missing; returns `nil` if annotated `?UploadedFile`).
3. `{placeholder}` path parameter: extracted from the URL path and coerced according to `-- @param`.
4. Body-taking methods (`POST`, `PUT`, `PATCH`, `DELETE`): checks JSON body first, then form fields (`req.form`), then query string (`req.query`).
5. `GET` / `HEAD`: checks query string (`req.query`) first, then JSON body.

Supported `-- @param` types:

| Type Hint | Coercion Behavior |
| --- | --- |
| `int` / `integer` | A whole number (`"42"`, `"-7"`, `"1e3"`) up to ±2^53; HTTP `422` otherwise (`"1.5"`, `inf`, `nan` and hex like `0x10` are refused) |
| `float` / `number` | Finite decimal number; HTTP `422` otherwise |
| `bool` / `boolean` | `"1"`, `"true"`, `"yes"`, `"on"` -> `true`; `"0"`, `"false"`, `"no"`, `"off"`, `""` -> `false` |
| `string` | `tostring(raw)` |
| `table` / `array` | Passes Lua tables through or decodes JSON string |
| `?type` | Marks parameter nullable & optional: `nil` when it is missing or empty (`?n=` gives `nil` for `?int`) |
| `= default` | Uses literal default when omitted (e.g. `-- @param page int = 1`) |

A value that doesn't fit its type is a `422` (`Parameter 'n' must be an integer`). An empty value of a typed parameter with `?` or a default counts as missing.

Repeated keys in a query string or a form body (`application/x-www-form-urlencoded` or `multipart/form-data`) keep the last value (`?a=1&a=2` gives `"2"`); keys ending in `[]` collect their values, in order, in a list under the name without `[]`:

```lua
-- GET /api/search?tag[]=lua&tag[]=web&page=2
-- @route('GET', '/api/search')
-- @param req Request
function api_search(req)
  return { tags = req.query.tag, page = req.query.page } -- { tags = { "lua", "web" }, page = "2" }
end
```

`req.query` and `req.form` are always tables (`{}` in JSON when empty).

### Catch-All Path Parameters

`{name}` matches one path segment. `{name*}` matches the rest of the path, slashes included, so one route can serve nested paths:

```lua
-- GET /files/reports/2026/q4.csv -> path = "reports/2026/q4.csv"
-- @route('GET', '/files/{path*}')
-- @param path string
function api_file(path)
  return { path = path }
end
```

A route with fixed segments wins over one with placeholders, and both win over a catch-all.

### JSON Limits

| Limit | What happens |
| --- | --- |
| Request JSON nested deeper than 128 levels | `400 { "ok": false, "error": "Invalid JSON payload: at byte N: nested deeper than 128 levels" }`, for endpoints and RPCs alike; the handler doesn't run |
| Request JSON that doesn't parse, or isn't valid UTF-8 | `400 { "ok": false, "error": "Invalid JSON payload: ..." }` (when the body says `Content-Type: application/json`) |
| A lone UTF-16 surrogate escape (`"\ud800"`) | Read as U+FFFD (`�`) |
| Response nested deeper than 256 levels, or holding a function or a cycle | A JSON `500` (`{ "ok": false, "error": "Internal Server Error" }`); the error is logged |
| `NaN`, `inf`, `-inf` in a response | Written as `null` |
| Numbers in a response | The shortest text that reads back as the same double: integers are exact up to 2^53 (9007199254740992); beyond that a number is the nearest double |
| Invalid UTF-8 in a response string | Each bad byte sequence becomes U+FFFD, so the response is always valid UTF-8 |

Size limits are in [Body Size Limits](#body-size-limits-413). A request that fails without a response of its own (a Lua error) gets a JSON `500` when it was a JSON request, an RPC, or an endpoint; HTML pages get the HTML error page.

If a client hits a valid path with the wrong HTTP verb (for example `DELETE /api/tasks` when only `GET` and `POST` exist), Lyn Lua automatically responds with HTTP `405 Method Not Allowed` and an `Allow:` header!

### Cross-Site Requests

**The danger (CSRF):** your visitor is signed in to your app, then opens a page on another site. That page can submit a hidden form to `POST /api/tasks/5/delete`, and the browser attaches your visitor's session cookie. Without a check, your endpoint can't tell the difference.

**What Lyn Lua does:** `POST`, `PUT`, `PATCH` and `DELETE` endpoints refuse a browser request that comes from another site with `403` **before your function runs**, whatever the `Content-Type`. Browsers say where a request comes from in `Sec-Fetch-Site`, `Origin` or (without `Origin`) `Referer`; an `Origin: null` is refused too.

```json
{ "ok": false, "error": "Cross-site request refused" }
```

The `error` says which header refused it: `Cross-site request refused` (`Sec-Fetch-Site: cross-site` or `same-site`), `Cross-origin request refused` (an `Origin` or `Referer` of another site), or `Null Origin refused` (`Origin: null`, as sandboxed frames and some redirects send). RPCs (`/_lyn/rpc`) answer `Cross-site RPC requests are not allowed`, `Cross-origin RPC requests are not allowed` or `Null Origin is not allowed`. All are `403`.

These requests pass:

| Request | Why it passes |
| --- | --- |
| From your own pages and the browser runtime | Same origin (`Sec-Fetch-Site: same-origin`, or `Origin` matches `Host`) |
| `curl`, server-to-server calls, mobile apps | No browser headers |
| `Authorization: Bearer ...` without cookies | No cookie for another site to abuse |
| From an origin in `allowed_origins` / `LYN_ALLOWED_ORIGINS` | You listed it |
| With a valid `X-CSRF-Token` header | Only your pages can read the token |
| Endpoints marked `-- @csrf(false)` | You turned the check off |

For a frontend on another origin that you own, list it (scheme, host and port must match exactly). With `./bin/lynlua serve`, set the variable in the environment that starts the server (`LYN_ALLOWED_ORIGINS=https://app.example.com`); in your own server script, pass the option:

```lua
local app = Lyn.App.new(project, { allowed_origins = { "https://app.example.com" } })
```

For a public webhook or a token-only API, turn the check off on that function and check its own credentials (a signature, a Bearer token) inside:

```lua
-- @csrf(false)
-- @route('POST', '/api/webhooks/stripe')
-- @param req Request
function stripe_webhook(req)
  -- verify req:header("stripe-signature") against the raw req.body here
  return { ok = true }
end
```

Hand-written JavaScript on your own pages can send the session's token from the `<meta name="csrf-token">` tag (it is there once the visitor has a session):

```js
fetch("/api/tasks", {
  method: "POST",
  headers: {
    "Content-Type": "application/json",
    "X-CSRF-Token": document.querySelector('meta[name="csrf-token"]').content,
  },
  body: JSON.stringify({ title: "Write docs" }),
});
```

RPCs (`POST /_lyn/rpc`) have their own same-origin check and need none of this.

### Redirects

`Response.redirect(url)` goes to paths on this site only. Anything else (`https://other.site`, `//other.site`, `/\other.site`, a backslash or control character) is replaced by `/` and logged, so a `?next=` parameter can't turn your site into a link to a phishing page:

```lua
local Response = require("lyn.http.response")

-- @route('GET', '/go/docs')
function go_docs()
  return Response.redirect("https://docs.example.com/start") -- not local: sends the visitor to "/"
end

-- @route('GET', '/pay/{id}')
-- @param id int
function pay(id)
  -- Leaving the site on purpose: absolute http(s) URLs without credentials
  return Response.redirect_external("https://pay.example.com/checkout/" .. id)
end
```

`Response.redirect_external(url)` raises an error for anything that isn't an absolute `http`/`https` URL (or a local path): `javascript:`, `user:pw@host` and control characters never reach the `Location` header. To let `redirect()` go to a few fixed hosts, list them: `Lyn.App.new(project, { redirect_hosts = { "docs.example.com" } })` or `LYN_REDIRECT_HOSTS=docs.example.com`. Pages have the same pair: see [Redirecting from a Page](pages.md#redirecting-from-a-page).

### Body Size Limits (`413`)

Lyn Lua refuses request bodies over **10 MiB** (forms and uploads) or **1 MiB** (JSON, including RPC calls), and multipart bodies with more than **1,000** parts. Such a body is never parsed; the answer is:

```json
{ "ok": false, "error": "Payload Too Large" }
```

with status `413`. Raise the limits when you accept larger uploads:

```lua
local app = Lyn.App.new(project, {
  max_body_bytes = 50 * 1024 * 1024, -- or LYN_MAX_BODY_BYTES=52428800
  max_json_bytes = 2 * 1024 * 1024,  -- or LYN_MAX_JSON_BYTES=2097152
})
```

A JSON body must fit under both limits. The development server also answers `413` from `Content-Length` before it reads the body, `431` for request headers over 64 KiB or more than 100 headers, and `400` for an invalid `Content-Length`.

## Raising Structured Errors (`RpcError`)

`RpcError` (`lyn.runtime.rpc_error`) is automatically available inside `.lynl` files. Raising it sets the exact HTTP status code and JSON body:

```lua
RpcError.raise("Insufficient balance", 402, { required = 50, available = 12 })
```

HTTP response (`402`):

```json
{
  "ok": false,
  "error": "Insufficient balance",
  "data": { "required": 50, "available": 12 }
}
```

---

## Complete 27-Rule Validator (`validate` & `lyn.validation.validator`)

Never trust raw input from browsers or HTTP clients! Lyn Lua's zero-dependency `validate(data, rules, messages)` helper validates input, raises an HTTP `422` `ValidationError` on failure, and — critically — **returns a new table containing ONLY the keys listed in `rules`**. That prevents mass-assignment attacks (such as an attacker sneaking `role = "admin"` into a profile update payload).

You can also call `local ok, result_or_errors = Validator.check(data, rules, messages)` when you prefer non-throwing validation.

### All 27 Rules & Modifiers

| # | Rule | Meaning & Example |
| --- | --- | --- |
| 1 | `required` | Rejects `nil`, blank whitespace strings, and empty tables `{}`. |
| 2 | `nullable` | Allows `nil` or `""` to bypass remaining format rules. |
| 3 | `sometimes` | Validates the field only when the key is present in `data`. |
| 4 | `string` | Must be a Lua string (`type(v) == "string"`). |
| 5 | `int` / `integer` | Whole number (numeric or integer string like `"42"`). |
| 6 | `float` / `numeric` | Finite number or numeric string (`"19.99"`). |
| 7 | `bool` / `boolean` | Boolean, `0`/`1`, or `"true"`/`"false"`/`"yes"`/`"no"`/`"on"`/`"off"`. |
| 8 | `array` | Must be a Lua table. |
| 9 | `email` | Valid email address without consecutive dots or spaces. |
| 10 | `url` | Valid `http://` or `https://` URL with non-empty host. |
| 11 | `uuid` | Standard 36-character UUID (`8-4-4-4-12` hex). |
| 12 | `ip` | Valid IPv4 (`0-255` octets) or IPv6 address. |
| 13 | `alpha` | ASCII letters only (`A-Z`, `a-z`). |
| 14 | `alpha_num` | ASCII letters and digits only (`A-Z`, `a-z`, `0-9`). |
| 15 | `slug` | Lowercase alphanumeric kebab slug (`"my-post-1"`, no `--` or trailing `-`). |
| 16 | `date` | Valid calendar `YYYY-MM-DD` date (checks leap years and month lengths!). |
| 17 | `regex:/pat/i` | Regex/pattern match on values up to 4096 bytes; longer ones don't match (pipe-safe splitter so alternation inside `regex:` works cleanly). |
| 18 | `min:N` | Minimum numeric value (with numeric rule), string length in characters, or table entry count. |
| 19 | `max:N` | Maximum numeric value (with numeric rule), string length in characters, or table entry count. |
| 20 | `between:LO,HI` | Numeric value, string length in characters, or table size in `[LO, HI]`. |

String lengths count characters (Unicode code points, as PHP's `mb_strlen`), not bytes: `max:120` takes 120 `é` (240 bytes) and refuses 121. An emoji built from several code points (👩‍👩‍👧 is 5) counts each of them. In the browser, `utf8_len(s)` counts the same way (`#s` counts bytes):

```lua
-- "Characters remaining" that agrees with max:120
local remaining = 120 - utf8_len(draft)
```
| 21 | `in:a,b,c` | Value matches one of the comma-separated allowed literals. |
| 22 | `not_in:a,b,c` | Value must NOT match any of the comma-separated banned literals. |
| 23 | `confirmed` | Must equal `data[field .. "_confirmation"]` (great for passwords). |
| 24 | `same:other` | Must equal `data[other]`. |
| 25 | `different:other` | Must NOT equal `data[other]`. |
| 26 | `unique:tbl,col,except_id,id_col` | Verifies value does not exist in SQLite table `tbl` (optional `except_id` for updates!). |
| 27 | `exists:tbl,col` | Verifies foreign key value exists in SQLite table `tbl`. |

### Dot-Notation, Wildcards, Custom Closures & Custom Messages

Rules can be written as pipe-delimited strings (`"required|email"`) OR as Lua arrays mixing rule strings and custom validator functions `function(val, fail, data, field)`:

```lua
local clean = validate(payload, {
  email = "required|email|unique:users,email," .. tostring(current_user_id),
  password = "required|string|min:10|confirmed",
  ["profile.website"] = "nullable|url",
  ["items.*.sku"] = "required|alpha_num|min:3",
  ["items.*.qty"] = "required|integer|between:1,99",
  coupon = {
    "sometimes",
    "string",
    function(val, fail)
      if not str_starts_with(val, "LYN-") then
        fail("Coupon codes must start with LYN-.")
      end
    end,
  },
}, {
  ["email.unique"] = "An account with this email already exists.",
  ["password.confirmed"] = "Passwords do not match.",
})
```

### Exact HTTP `422` Validation Error Response Shape

When `validate(...)` fails inside an endpoint or RPC, Lyn Lua responds with HTTP `422` and this predictable JSON payload (an RPC's also has the same `errors` under `data`, which is what `pcall` in a handler gives as `err.errors`):

```json
{
  "ok": false,
  "error": "An account with this email already exists.",
  "errors": {
    "email": ["An account with this email already exists."],
    "items.1.qty": ["The items.1.qty field must be between 1 and 99."]
  }
}
```

On the server, you can also inspect `ValidationError.is_validation_error(err)` and call `err:first_by_field()` to get a flat `{ field = first_message }` map.

### When `validate()` Raises Instead of Returning 422

A `422` means "the **user** sent something wrong". A mistake in **your** rules is different: it would make the check pass silently, so Lyn Lua raises an ordinary error (a `500`, logged) the first time the rule runs:

```lua
validate({ email = "a@b.c" }, { email = "requird|email" })
-- error: Unknown validation rule 'requird' for field 'email'

validate({ name = "Ada" }, { name = "min:abc" })
-- error: Validation rule 'min' for field 'name' needs a number, got 'abc'
```

`between` needs two numbers (`between:1,99`). A test that calls each endpoint once catches these before your users do.

Numbers follow one rule everywhere: `numeric`, `int`, `min`/`max` on numbers and `-- @param` coercion accept finite decimal numbers only (`"19.99"`, `"-3"`), never `inf`, `nan` or hex. `date`, `url` and `email` are strict too, and `regex:` doesn't match values longer than 4,096 bytes (Lua patterns can take seconds on long input), so pair it with `max:`.

## Testing Endpoints with `curl`

```bash
curl -s http://127.0.0.1:8000/api/tasks?status=todo | python3 -m json.tool

curl -s -X POST http://127.0.0.1:8000/api/tasks \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer <token>" \
  -d '{"title":"Write unit tests","priority":"high","points":5}'
```

## Common Mistakes & Troubleshooting

- **Returning `db("users"):find(id)` directly without stripping `password_hash`**: Always use `:select("id", "name", "email", "role")` or a `Model` with `hidden = { "password_hash" }` so password hashes are never returned in JSON!
- **Forgetting `-- @param id int` on `/api/tasks/{id}`**: Path parameters arrive as strings by default unless you add `-- @param id int`. Adding the type hint both coerces the value and automatically rejects non-integer URLs with `422`.
- **Expecting extra non-validated fields in the return value of `validate()`**: By design (mass-assignment protection), `validate()` strips keys not listed in `rules`. Add a rule such as `notes = "nullable|string|max:500"` for every optional field you want preserved.
- **`403 Cross-site request refused` from a frontend on another port or domain**: that is another origin. Add it to `allowed_origins`, or use Bearer tokens without cookies. See [Cross-Site Requests](#cross-site-requests).
- **`413 Payload Too Large`**: raise `max_body_bytes` / `max_json_bytes` (see [Body Size Limits](#body-size-limits-413)).
- **A redirect to another site lands on `/`**: use `Response.redirect_external(url)` (see [Redirects](#redirects)).

## Try It Yourself

Add `ui/api/books.lynl` with `GET /api/books`, `POST /api/books` (validating `title`, `isbn`, and `year` with `between:1450,2100`), and `DELETE /api/books/{id}`, then test both valid and invalid payloads with `curl` or Lyn Studio's **Routes & RPC** tab.

## Next Steps

- Master SQLite FFI, transactions, migrations, and the ORM in [Database, Migrations & ORM](database.md).
- Accept file uploads on endpoints in [File Uploads & Cloud Storage](uploads-and-storage.md).
