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
| `int` / `integer` | `tonumber` + `math.floor`; raises HTTP `422` if not numeric |
| `float` / `number` | `tonumber`; raises HTTP `422` if not numeric |
| `bool` / `boolean` | `"1"`, `"true"`, `"yes"`, `"on"` -> `true`; `"0"`, `"false"`, `"no"`, `"off"`, `""` -> `false` |
| `string` | `tostring(raw)` |
| `table` / `array` | Passes Lua tables through or decodes JSON string |
| `?type` | Marks parameter nullable & optional (`nil` allowed without error) |
| `= default` | Uses literal default when omitted (e.g. `-- @param page int = 1`) |

If a client hits a valid path with the wrong HTTP verb (for example `DELETE /api/tasks` when only `GET` and `POST` exist), Lyn Lua automatically responds with HTTP `405 Method Not Allowed` and an `Allow:` header!

### Cross-Site Requests

State-changing requests a browser sends from another site get `403` before the function runs (`Sec-Fetch-Site`, `Origin` or `Referer` says so). Same-origin pages, clients without browser headers, and Bearer-only requests without cookies aren't affected. For an API that other sites call, list them in `Lyn.App.new(project, { allowed_origins = { "https://partner.example" } })` / `LYN_ALLOWED_ORIGINS`, or turn the check off for one function that has its own (Bearer tokens, a webhook signature):

```lua
-- @csrf(false)
-- @route('POST', '/api/webhooks/stripe')
function stripe_webhook(req) ... end
```

### Redirects

`Response.redirect(url)` goes to paths on this site only; anything else goes to `/` and is logged. Use `Response.redirect_external(url)` to leave the site on purpose, or allow a host with `redirect_hosts`.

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
| 18 | `min:N` | Minimum numeric value (with numeric rule), string length, or table entry count. |
| 19 | `max:N` | Maximum numeric value (with numeric rule), string length, or table entry count. |
| 20 | `between:LO,HI` | Numeric value, string length, or table size in `[LO, HI]`. |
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

When `validate(...)` fails inside an endpoint or RPC, Lyn Lua responds with HTTP `422` and this predictable JSON payload:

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

## Try It Yourself

Add `ui/api/books.lynl` with `GET /api/books`, `POST /api/books` (validating `title`, `isbn`, and `year` with `between:1450,2100`), and `DELETE /api/books/{id}`, then test both valid and invalid payloads with `curl` or Lyn Studio's **Routes & RPC** tab.

## Next Steps

- Master SQLite FFI, transactions, migrations, and the ORM in [Database, Migrations & ORM](database.md).
- Accept file uploads on endpoints in [File Uploads & Cloud Storage](uploads-and-storage.md).
