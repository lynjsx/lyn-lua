# Components, State & Server RPC

Components are the building blocks of every Lyn Lua user interface. In this guide you will learn the exact naming convention that separates UI components from server RPCs, how reactive `local` state and derived values work, how to call server functions without `async`/`await`, how to handle async HTTP calls and upload progress with `call()`, how to build HTML5 Drag-and-Drop, and how to control document `<head>` metadata and CSS stacking layers.

## What You Will Learn

- Capitalized component functions vs lowercase server functions.
- Reactive `local` state, `state()`, derived locals, and local handlers (`local function` and `=>`).
- Automatic Server RPC compilation (`POST /_lyn/rpc`) with CSRF and Same-Origin protection.
- Reactive `call()` destructuring (`data, status, err, loading, run, progress, error_data, code`) for HTTP fetches and file uploads.
- HTML5 Drag-and-Drop, `Page.*`, `z_index()`, and raw HTML (`<div html={...} />`).
- Exactly what code and data reach the browser — and how to keep secrets server-only.

## Mental Model: Static vs Interactive Islands

When a browser loads a Lyn Lua page, the server executes every component function in LuaJIT to generate the full HTML immediately. Then Lyn Lua inspects each component:

- **Static component** (no mutated local state, no `state()`, `context()`, `live()`, `call()`, and no `onClick`/`onInput`/etc. handlers): ships **0 bytes of JavaScript**. It is pure HTML.
- **Interactive island** (mutates a top-level `local`, uses `state()`/`context()`/`live()`/`call()`, or attaches a JSX event handler): wraps the rendered HTML in a lightweight island marker and ships only the minimal, tree-shaken JavaScript needed for that island's handlers and dynamic DOM updates.

## Rule 1: Capitalization Decides the Role

In `.lynl` files, the first letter of a top-level `function` name tells the compiler what it is:

| Function Name | Kind | Example | How It Is Called |
| --- | --- | --- | --- |
| Starts with **Uppercase** (`A-Z`) | **UI Component** | `function TaskCard(task)` | `<TaskCard task={item} />` or mapped to a page route |
| Starts with **lowercase** (`a-z` or `_`) | **Server Function** | `function create_task(title)` | Direct Lua call on server, or automatic RPC from browser handlers |

### Composing Components & Passing Props

Components can live in the same `.lynl` file or in separate files under `ui/components/` — `lyn.project` pre-scans declarations across the project so cross-file components and server functions resolve automatically:

```lua
-- ui/components/Pill.lynl
function Pill(text, tone)
  tone = tone or "neutral"
  return <span class={"pill pill-" .. tostring(tone)}>{text}</span>
end
```

```lua
-- ui/components/TaskCard.lynl
function TaskCard(task, onDone)
  return (
    <article class="card">
      <h3>{task.title}</h3>
      <Pill text={task.priority} tone={task.priority == "high" and "danger" or "info"} />
      {onDone and <button type="button" onClick={function() onDone(task.id) end}>Complete</button> or nil}
    </article>
  )
end
```

## Rule 2: JSX Syntax in `.lynl`

JSX in Lyn Lua feels familiar if you have seen HTML or React, with Lua expressions inside `{...}`:

- **Parentheses for multi-line JSX**: wrap multi-line JSX expressions in parentheses: `return (<section>...</section>)`.
- **HTML escaping by default**: `{userInput}` automatically escapes `<`, `>`, `&`, `"`, and `'` to prevent Cross-Site Scripting (XSS).
- **Comments**: `{/* … */}` in the markup, or a Lua comment (`-- …`, `--[[ … ]]`) in the braces. Nothing of it reaches the page.
- **No values inside `<script>` (or `<style>`)**: escaping is for HTML, and inside `<script>` the browser reads JavaScript. Text and `{...}` there are HTML-escaped like anywhere else, which doesn't make a value safe JavaScript: `<script>var a = {x}</script>` runs whatever `x` says, and a `\` in a quoted value can end the string early. It also breaks your own code (`"` becomes `&quot;`, `&&` becomes `&amp;&amp;`). This is the same in every Lyn port. Hand data to a script through an attribute, which is escaped correctly, and keep the script itself constant: `<div id="cfg" data-user={user.name}></div>` read with `document.getElementById("cfg").dataset.user`, and the script from a file in `public/` or as `<script html={CONSTANT_JS}></script>`.
- **Trusted raw HTML**: only when you explicitly have sanitized or trusted HTML (for example rendered Markdown), use `<div html={trustedHtml} />` or `RawHtml.new(str)`. Never pass untrusted user input into `html={...}`.
- **Conditional rendering**: write `cond and a or b`, not `cond ? a : b` (many Lua versions have no `?:`, and `a : f(x)` reads as the method call `a:f(x)`). Use Lua's `cond and <Tag /> or nil` (or `or ""`):

```lua
{isOpen and <p>Panel is open</p> or nil}
{#items == 0 and <p>No items yet.</p> or <p>{#items} items found.</p>}
```

  For more than a tag or two, use [`if` in the component's body](#conditions-if).

- **Lists and `key={...}`**: use `table_map(list, function(item, i) ... end)` and always pass a unique `key={item.id}` on each returned root element so the DOM updater diffs items cleanly:

```lua
<ul>
  {table_map(tasks, function(t)
    return <li key={t.id}>{t.title}</li>
  end)}
</ul>
```

- **`true`, `false` and `nil` render as nothing**: `{done}` writes no text for any of them, on the server and in the browser (a number or a string is written as it is). To show a boolean, say what it means: `{done and "yes" or "no"}`, or `{tostring(done)}` for `true`/`false`.
- **Boolean attributes**: `disabled={count <= 0}` omits the attribute when `false`/`nil` and sets it when `true`.
- **Event handlers**: always camelCase (`onClick`, `onInput`, `onChange`, `onSubmit`, `onKeyDown`, `onScroll`, `onDragStart`, `onDragOver`, `onDrop`, `onDragEnd`).

## Rule 3: Reactive State & Derived Values

Lyn Lua gives you two equivalent ways to declare reactive state at the top level of a component:

1. **Implicit reactive `local` (recommended)**: declare a normal `local x = initialValue` at the top level of your component. If any JSX event handler or local handler assigns to `x` (`x = ...`), the analyzer (`lyn.compiler.analyzer`) automatically promotes `x` into reactive island state!
2. **Explicit `state(init)` (or `use_state(init)`)**: useful when you want a variable to be reactive state even if it is only mutated indirectly or you prefer explicit state markers:

```lua
function TimerCard()
  local label = state("Ready")
  local seconds = 0

  return (
    <div>
      <p>{label}: {seconds}s</p>
      <button type="button" onClick={function() seconds = seconds + 1; label = "Running" end}>+1s</button>
    </div>
  )
end
```

### Derived Locals

Any top-level `local` whose right-hand side reads a reactive state variable (or another derived local) automatically becomes a **derived value**. Whenever the state changes in the browser, Lyn Lua recomputes derived values automatically before updating the DOM:

```lua
function CartSummary()
  local price = 25
  local qty = 1

  -- Derived values: automatically recomputed whenever price or qty changes!
  local subtotal = price * qty
  local tax = subtotal * 0.08
  local total = subtotal + tax

  return (
    <section>
      <p>Quantity: <strong>{qty}</strong></p>
      <button type="button" onClick={function() qty = math.max(1, qty - 1) end}>-</button>
      <button type="button" onClick={function() qty = qty + 1 end}>+</button>
      <p>Subtotal: ${number_format(subtotal, 2)} · Tax: ${number_format(tax, 2)} · Total: <strong>${number_format(total, 2)}</strong></p>
    </section>
  )
end
```

A local assigned in the branches of an `if` is a derived value too: see [Conditions: `if`](#conditions-if).

### Conditions: `if`

An `if` that reads state works the way it reads. Values assigned in its branches update in the browser, and so does
the markup the component returns from them:

```lua
function Inbox(user)
  local messages = load_messages(user)
  local open = nil

  local label = "No messages"
  if #messages > 9 then
    label = "Lots of messages"
  elseif #messages > 0 then
    label = #messages .. " messages"
  end

  if open then
    return <article><button onClick={function() open = nil end}>Back</button><p>{open.body}</p></article>
  end
  return (
    <section>
      <h2>{label}</h2>
      <ul>{table_map(messages, function(m)
        return <li key={m.id} onClick={function() open = m end}>{m.subject}</li>
      end)}</ul>
    </section>
  )
end
```

When `open` changes, the browser renders the markup of the return that now applies, with its handlers; `return nil`
(or a bare `return`) shows nothing. `elseif`, nested `if`s, `do ... end`, a `local label` without a value, loops that
build a value and markup assigned in a branch (`panel = <div>...</div>`) work too. `Page.title()`, `Page.head()` and
`Page.redirect()` follow the same paths: after `if open then return ... end`, a title applies only while that return
doesn't.

#### Branches for Some Visitors Only

The server decides a condition that reads no state. The browser gets the answer, and the page carries nothing that
only the other branch reads:

```lua
function Salaries(is_admin)
  local open = state(false)
  if not is_admin then
    return <p onClick={function() open = not open end}>{open and "Ask your manager for access." or "Not for you"}</p>
  end
  local rows = db("staff"):select("name", "salary"):get()
  if open then
    return <ul>{table_map(rows, function(r) return <li key={r.name}>{r.name}: {r.salary}</li> end)}</ul>
  end
  return <button onClick={function() open = true end}>Show salaries</button>
end
```

A visitor who isn't an admin gets no `rows`. The same goes for:

- values assigned in branches (`if is_admin then label = secret end`), also after a return in the same branch;
- the part of a condition that reads no state, in either order (`if open and is_admin then`), negated or not;
- a local that holds such a condition, also one set in steps
  (`local show = open; if not is_admin then show = false end; if show then ...`), or compared with `true`, `false` or
  `nil` (`if show ~= false then`);
- `and`/`or` in markup and in values (`{is_admin and secret or "hidden"}`, `"Cost: " .. (is_admin and cost or "?")`).

Such a condition can use anything Lua can, as it never runs in the browser. The server decides it once, when it
renders the page, also behind an `if` on state that the page doesn't show yet.

It doesn't cover these:

- The markup's own text and code, in every branch, is in the page's JavaScript. A secret doesn't belong in it as a
  literal: data belongs in variables.
- A function the browser runs (an event handler, a `local function`, the function given to `table_map`) gets every value
  it reads, whatever conditions are inside it. So `if can_see(open) then`, with a local function, is one condition that
  reads state, and `onClick={function() if is_admin then out = secret end end}` sends `secret` with the button. Put
  `if is_admin then` around the markup.
- A comparison with anything but `true`, `false` or `nil` is one condition (`if level == 2 then`, where `level` holds both
  state and what the server knows).
- A table is sent whole when browser code reads a part of it. Leave out columns that not everyone may see.
- The server knows that two conditions on state are the same when their code is and the values they read are: after
  `if open and not is_admin then return ... end`, a guest gets nothing that a second `if open then` reads. It takes
  `not (n > 0)` and `n ~= 3` for the opposite of `n > 0` and `n == 3`, but it doesn't compare different conditions:
  `n > 0` and `n >= 1` are two, and so are two calls of `math.random()` or of a server function.

#### What Can't Be Followed

The browser never shows an old value in silence: what it can't recompute is a compile error with the file, the line and
what to do, when browser code reads the value.

| Code | Do this |
| --- | --- |
| State assigned in the body from state, or in an `if` on state (`if n > 3 then n = 3 end`) | Change it in the event handler, or give the computed value a local of its own. (An `if` that reads no state may give state its first value.) |
| `state()` and the like, or a local that a handler changes, in a branch or after a return that depends on state | Declare it at the top of the component |
| A value computed after a return that depends on state, in steps (`table.insert(list, x)`) | Compute it above that `if` |
| A server function in a loop that depends on state, or called by a local function while markup renders | Let a server function return the finished value, or keep what it gives in state |
| A `return` or `Page.*` in a loop, or a `goto`, when what the component returns depends on state | Find the value in the loop and return after it; use `if`/`else` |
| A table from the server changed in place (`table.insert(rows, n)`) depending on state | `table_merge(rows, { n })`, or start from a new table |
| Several results of a call in a branch on state (`a, b = pick()`) | Return a table and read its fields |
| A component from another file with parts that change, in a return the browser renders | Keep it outside the choice: `local body ... return <Layout>{body}</Layout>` |
| A handler that came in as a prop, in markup the browser renders | Write the handler in this component |

### Components in Lists and with Props That Change

A component of the same file, without state of its own, is also rendered by the browser: in a list over state, in a
condition on state, and when a prop reads state. Handlers it is given change the state of the component that wrote them.

```lua
function TaskRow(title, done, onFinish)
  return (
    <li class={done and "done" or "open"}>{title} <button onClick={onFinish}>Finish</button></li>
  )
end

-- @route('/tasks')
function Tasks()
  local tasks = state({ { id = 1, title = "Write docs", done = false } })
  return (
    <ul>
      {table_map(tasks, function(t)
        return <TaskRow key={t.id} title={t.title} done={t.done} onFinish={function()
          tasks = table_map(tasks, function(x) return { id = x.id, title = x.title, done = x.done or x.id == t.id } end)
        end} />
      end)}
    </ul>
  )
end
```

| Component | In a list, with the row's values | With a prop that reads state |
|---|---|---|
| Of this file, without state | Works | Follows the state |
| Of this file, with state of its own | Compile error: write its markup in the list | Keeps the first value: share a value that changes with `context()` |
| In another file | Compile error: put the component in this file | Keeps the first value: put the component in this file, or share it with `context()` |

For example:

```text
ui/pages/stock.lynl:8:5: 'n' is state (an event handler changes it, or it is declared with state()), and this assignment
is in an `if` (or a loop) that depends on state. The body runs once, on the server, so the browser would not do this
again when the state changes. Change it in the event handler, or give the computed value a local of its own
```

### Local Handlers

You can organize complex event logic using top-level `local function name(...) ... end` declarations (or compact arrow syntax `local inc = () => count = count + 1`). Local handlers are compiled into the component's browser JS and can mutate reactive state and call server RPCs cleanly. A `local function` is also kept in the server code, so markup can call it while rendering (`{label(status)}`); an arrow function exists in the browser only.

### One-Line Components

A component may be written on one line (`function Badge(text) return <span class="badge">{text}</span> end`) when its markup is static, as here. A component with state or handlers needs its body on lines of its own, between `function Name(...)` and `end`; with markup on those lines, the compiler stops with `Component X has markup on the same line as ...: put the body on lines of its own` and the line.

### Important Rule: Top-Level Declarations Only

One `local` can declare several states, each name with a value of its own: `local a, b = state(0), state(1)`. `context()`, `live()` and `call()` need a line of their own.

`state()`, `context()`, `live()`, and `call()` **must** be declared at the top level of a component function — never inside `if`, `for`, or `while` blocks, nor after a `return` that depends on state. The compiler raises a `CompileError` otherwise. (Reading state in an `if` is fine: see [Conditions: `if`](#conditions-if).) Also, reactive variable names cannot collide with a component parameter name. A declaration may span several lines (an options table, say), in a page or in any other component.

## Rule 4: Direct Server RPCs (Zero `async`/`await`)

Any lowercase function defined in a `.lynl` file runs **only on the server**. When you call that function from inside a browser event handler (or local handler), Lyn Lua:

1. Registers the function in `ServerRegistry` as an exposed RPC (`POST /_lyn/rpc`).
2. Compiles your browser handler into an `async` JS function and rewrites the call into `await __lyn.callServer("module.fn_name", [...])`.
3. Automatically attaches CSRF / Same-Origin headers (`X-Lyn-Rpc: 1`, `Origin`, `Sec-Fetch-Site`) and enforces any `-- @auth`, `-- @permission`, `-- @rate_limit`, or `-- @middleware` annotations on the server function.

```lua
-- ui/pages/todos.lynl

-- Runs ONLY on the LuaJIT server. SQLite queries and secrets stay safe here.
-- @rate_limit(30, 60)
function add_todo(title)
  local v = validate({ title = trim(tostring(title or "")) }, { title = "required|string|min:2|max:120" })
  local id = db("todos"):insert_get_id({ title = v.title, done = 0 })
  return db("todos"):find(id)
end

function TodosPage()
  local todos = db("todos"):order_by("id", "desc"):get()
  local draft = ""
  local errorMsg = ""

  local function createTodo(e)
    e.preventDefault()
    if trim(draft) == "" then return end
    local created = add_todo(draft)
    todos = table_merge({ created }, todos)
    draft = ""
    errorMsg = ""
  end

  return (
    <main>
      <h1>Todos ({#todos})</h1>
      <form onSubmit={createTodo}>
        <input value={draft} placeholder="What needs doing?" onInput={function(e) draft = e.target.value end} />
        <button type="submit">Add</button>
      </form>
      <ul>
        {table_map(todos, function(item)
          return <li key={item.id}>{item.title}</li>
        end)}
      </ul>
    </main>
  )
end
```

### How RPC Arguments Are Checked

The browser runtime sends your arguments as JSON, but anyone can post to `/_lyn/rpc` by hand. So before your function runs, Lyn Lua checks the arguments against the function itself:

```lua
-- @param qty int
function set_quantity(qty)
  return { qty = qty }
end
```

| The call sends | Result |
| --- | --- |
| `{ 2 }` or `{ "2" }` | Runs with `qty = 2` (coerced to the `@param` type) |
| `{ "two" }`, `{ 1.5 }` | `422` `Argument 'qty' must be an integer` |
| `{ 1, 2 }` | `400` `Too many arguments: '...set_quantity' takes 1` |
| `{ qty = 1, admin = true }` | `400` `Unknown argument 'admin' for '...set_quantity'` |

`-- @param` types work as for [endpoints](endpoints.md#how-parameter-binding--coercion-work): `int`, `float`, `bool` (`true`/`false`/`1`/`0`), `string`, `table`. Numbers must be finite and decimal (`inf`, `nan` and `0x10` are refused). A parameter without `@param` is passed as it came; validate it yourself with `validate()`.

### Server RPC Limits & Error Masking

`lyn.runtime.server_registry` enforces:
- Maximum RPC request body size: `1 MiB` by default (`ServerRegistry.configure({ max_body_bytes = ... })`). RPC bodies are JSON, so the app's `max_json_bytes` (also 1 MiB, see [Body Size Limits](endpoints.md#body-size-limits-413)) must be raised too.
- Each `-- @rate_limit` server function has its own counter per client address.
- Batch RPC support up to `100` calls per request (the browser runtime uses it for server functions called from markup). The body is `{"batch":[{"fn":"ui.pages.todos.add_todo","args":["Milk"]},{"fn":"...","args":[]}]}`; the answer is `{"ok":true,"results":[...]}` with one entry per call in order: `{"ok":true,"result":...}`, or `{"ok":false,"error":"...","status":422,...}` for a call that failed (the others still run).
- Error masking in production: `RpcError.raise("Not found", 404)` and `ValidationError` messages are sent cleanly to the browser, while unexpected internal Lua errors return a generic `"Internal Server Error"` unless debug mode is explicitly enabled in non-production. A result that JSON can't hold (a cycle, a function, nesting deeper than 256 levels) is a JSON `500` too.
- A failed `validate()` answers `422` with `{ "ok": false, "error": "<first message>", "errors": { field = { messages } }, "data": { "errors": ... } }`: the same top-level `errors` as [endpoints](endpoints.md#exact-http-422-validation-error-response-shape), and in `data` for clients that read it there. A `@rate_limit` refusal is a `429` with a `Retry-After` header (seconds) and `data.retryAfter`.
- Concurrent calls of a first visit: a page view doesn't start a session, so the browser runtime sends a page's first RPC alone and the calls made meanwhile after it, with the session cookie its answer set. They all share one session.

### When a Server Call Fails

A server function called directly from a handler throws when it fails: the rest of the handler doesn't run and the error is reported in the console. To show it on the page, call it through `pcall`; the error is a table `{ message, status, errors, data }`:

```lua
function rename(name)
  validate({ name = name }, { name = "required|string|min:2" })
  return name
end

function RenameForm()
  local name = ""
  local problem = ""
  return (
    <div>
      <input value={name} onInput={function(e) name = e.target.value end} />
      <button onClick={function()
        local ok, err = pcall(rename, name)
        problem = ok and "" or (err.errors and err.errors.name[1] or err.message)
      end}>Save</button>
      <p class="error">{problem}</p>
    </div>
  )
end
```

Or give the function to `call()` (next section) and let its `err`, `error_data` and `code` slots show it.

## Rule 5: Async Fetches & Upload Progress with `call()`

When you want reactive loading spinners, error messages, automatic request cancellation (`AbortController` latest-wins race protection), or upload progress percentages (`0` to `100`) for HTTP endpoints or server functions, use `call(target, opts)`.

`call()` destructures between **1 and 8** local variables in a fixed slot order (use `_` to skip any slot you do not need):

| Slot # | Variable | Initial Value | Updates To |
| --- | --- | --- | --- |
| 1 | `data` | `nil` | Parsed JSON response or text |
| 2 | `status` | `"idle"` | `"loading"`, `"success"`, or `"error"` |
| 3 | `err` | `nil` | Error message when the request fails: the JSON body's `error` (or `message`), else `HTTP <status>` |
| 4 | `loading` | `false` | `true` while request is in flight |
| 5 | `run` | Runner function | Call `run(...)` from handlers to trigger or re-run |
| 6 | `progress` | `0` | `0` to `100` upload progress (switches to `XMLHttpRequest` automatically when slot 6 is bound!) |
| 7 | `error_data` | `nil` | What a failed response said beyond its message: a `422`'s per-field errors as `error_data.errors.<field>[1]` (a URL's `{ "errors": {...} }` body, or a server function's `validate()` errors); `nil` again when the next call starts |
| 8 | `code` | `0` | The HTTP status of the last response (`200`, `201`, `422`, ...); `0` while loading, before the first response, or after a network error. A function target that returns a value counts as `200` |

```lua
function FileUploadCard(taskId)
  local data, status, err, loading, upload, progress = call("/api/tasks/" .. tostring(taskId) .. "/attachments", {
    method = "POST",
    lazy = true,
  })

  local function handleFileChange(e)
    local file = e.target.files and e.target.files[1]
    if file then
      upload(file)
    end
  end

  return (
    <div class="upload-box">
      <input type="file" onChange={handleFileChange} />
      {loading and <p>Uploading: <strong>{progress}%</strong></p> or nil}
      {err and <p class="error">{err}</p> or nil}
      {status == "success" and data and <p>Saved: {data.attachment.filename}</p> or nil}
    </div>
  )
end
```

Supported `call()` options: `method` (default `"GET"`), `headers`, `body`, `credentials` (`"same-origin"` by default, as `fetch()`'s; `"include"` or `"omit"`), and `lazy` (`true`: wait for `run()`; the default runs `GET` and `HEAD` requests on mount and waits for `run()` for other methods). `run(body)` sends `body` (a table is sent as JSON), `run(url)` a string as the URL, and `run(url, body)` both. When a `Blob` or `File` is passed to `upload(file)`, `runtime/call.js` automatically wraps it in `FormData` under the field name `file`. In a handler, `e.target.files[1]` is the first file of the input.

The target may also be a server function, or a function that returns a value or a promise. `run(...)` then calls it with its arguments, and the slots follow it like a request; such a call is lazy unless `lazy = false`:

```lua
function check_name(name)
  validate({ name = name }, { name = "required|string|min:3" })
  return { ok = true, name = name }
end

function NameCheck()
  local name = ""
  local result, status, err, _, check = call(check_name)
  return (
    <div>
      <input value={name} onInput={function(e) name = e.target.value end} />
      <button onClick={function() check(name) end}>Check</button>
      <p>{status}: {err or (result and result.name) or ""}</p>
    </div>
  )
end
```

To show a validation error next to its field, bind slots 7 and 8. A `422` from a URL that answers
`{ "errors": { "name": ["..."] } }` and one from a server function's `validate()` fill `error_data` the same way:

```lua
function SignupForm()
  local email = ""
  local _, status, err, loading, signup, _, error_data, code = call(sign_up)
  return (
    <form>
      <input value={email} onInput={function(e) email = e.target.value end} />
      {error_data and error_data.errors.email and <p class="error">{error_data.errors.email[1]}</p>}
      <button type="button" disabled={loading} onClick={function() signup(email) end}>Sign up</button>
      {code == 429 and <p>Too many tries, wait a minute.</p>}
      {code >= 500 and <p class="error">{err}</p>}
    </form>
  )
end
```

A response that a newer `run()` replaced, or one cancelled because the island left the page, never changes
`code`.

## Islands in the Browser: Errors, Focus and Hydration

### When an Island Fails

Each island runs on its own. If one throws while it hydrates, updates or patches a block (a nil field, a browser API
that isn't there), the error goes to the console and to a `lyn:error` event on `window`
(`e.detail = { error, component, where }`); that island keeps what it showed, and every other island on the page
still hydrates and updates. A child component or block that throws leaves its siblings working too. Each component's
code in the page's script runs on its own as well: one that throws as the script loads is reported (`where` is
`registering`) and stays as the server rendered it, and the components after it still register. The component
code that SPA navigation or a hot reload brings in runs the same way: if it throws, that is reported once (`where` is
`navigating` or `hot reload`), the new page stays in place, and its other scripts still run.

```js
window.addEventListener('lyn:error', (e) => myErrorTracker.capture(e.detail.error, { component: e.detail.component }));
```

### Focus in Keyed Lists

When a keyed row (`key={item.id}`) moves because the list was sorted or an item was added before it, the element
that had focus inside it keeps focus, and a text field keeps its caret and selection.

### Numbers the Server Wrote

Hydration doesn't rewrite text the server rendered when the browser would write the same number another way (`3.0`
for `3`, say), in text bindings and in list rows alike. LuaJIT's `tostring()` and the browser's write numbers the same
way (`%.14g`: `2^53 + 1` is `9.007199254741e+15` on both sides), so a page doesn't change on load. Text that holds a
different value (a page cached before a change) is brought up to date.

### Text Typed Before the Page Has Started

What a visitor typed or chose in an `<input>` or a `<textarea>` before the page's JavaScript ran, or what the browser
filled in after a reload, stays, also in markup the browser re-renders, when the server wrote the field for the value the
state has. The state doesn't know it until an event reports it: the first handler that runs gets it from
`e.target.value`, and a re-render of that markup before then shows the state again. A `<select>` shows the state from the
start. A `<textarea value={text}>` keeps a line break at the start of its text.

## HTML5 Drag-and-Drop

Lyn Lua compiles `onDragStart`, `onDragOver`, `onDrop`, and `onDragEnd` directly to browser DOM listeners with full access to `e.preventDefault()` and `e.dataTransfer`:

```lua
-- As in examples/kanban/ui/pages/index.lynl
function Board(columns, tasks)
  local cards = tasks
  local dragId = nil
  local dropCol = nil

  return <section>
    {table_map(columns, function(col)
      return <div
        key={col.key}
        class={dropCol == col.key and "column over" or "column"}
        onDragOver={function(e)
          e.preventDefault()
          if dropCol ~= col.key then dropCol = col.key end
        end}
        onDrop={function(e)
          e.preventDefault()
          local id = dragId or tonumber(e.dataTransfer.getData("text/plain"))
          dragId = nil
          dropCol = nil
          cards = table_map(cards, function(t)
            if t.id ~= id then return t end
            return table_merge(t, { status = col.key })
          end)
          move_task_card(id, col.key)
        end}
      >
        {table_map(table_filter(cards, function(t) return t.status == col.key end), function(t)
          return <article
            key={t.id}
            draggable="true"
            onDragStart={function(e)
              dragId = t.id
              e.dataTransfer.effectAllowed = "move"
              e.dataTransfer.setData("text/plain", tostring(t.id))
            end}
            onDragEnd={function() dragId = nil; dropCol = nil end}
          >{t.title}</article>
        end)}
      </div>
    end)}
  </section>
end

-- @auth
function move_task_card(id, status)
  db("tasks"):where("id", id):update({ status = status })
  return { ok = true }
end
```

## Controlling Document Head & Responses (`Page.*`)

The global `Page` object (`lyn.runtime.page`) lets any component set page-level metadata during SSR — and when `Page.title(...)`, `Page.head(...)`, or `Page.redirect(...)` references reactive state, Lyn Lua also updates it reactively in the browser!

| Method | Purpose |
| --- | --- |
| `Page.title("My Page")` | Sets `<title>My Page</title>` (reactive if its argument, or an `if` or a return around it, depends on state) |
| `Page.meta("description", "...")` | Emits an escaped `<meta name="..." content="...">` tag in `<head>` |
| `Page.head('<link rel="stylesheet" href="/app.css">')` | Appends raw HTML into `<head>` |
| `Page.path()` | Returns the current request URL path |
| `Page.status(404)` | Sets the HTTP status code of the rendered page |
| `Page.redirect("/login", 302)` | Aborts rendering and sends an HTTP redirect to a path on this site (other URLs go to `/`) |
| `Page.redirect_external(url)` | The same, to another site |
| `Page.not_found()` | Aborts rendering and renders `NotFound.lynl` with HTTP `404` |

## Semantic Layer Stacking (`z_index`)

Stop guessing `z-index: 99999` across stylesheets. Lyn Lua ships a semantic stacking manager (`lyn.runtime.z_index`) with identical behavior on the server and in the browser:

| Layer Name | Default `z-index` | Use For |
| --- | --- | --- |
| `"base"` | `0` | Normal page content |
| `"sticky"` | `100` | Sticky navbars and table headers |
| `"dropdown"` | `200` | Select menus and action dropdowns |
| `"overlay"` | `300` | Modal backdrops |
| `"drawer"` | `400` | Slide-out side panels |
| `"modal"` | `500` | Dialog boxes |
| `"popover"` | `600` | Rich popovers and date pickers |
| `"toast"` | `700` | Notification banners |
| `"tooltip"` | `800` | Hover tooltips |

Available helpers in `.lynl` (both SSR and compiled browser JS):
- `z_index("modal")` -> `500`, or `z_index("modal", 10)` -> `510`.
- `z_index_next("modal")` -> allocates the next stacking value (`501`, `502`, ...) for nested dialogs.
- `z_index_current("modal")` -> returns the current top value in that layer's stack.
- `z_index_release("modal", val)` -> pops a closed dialog from the stack.
- Server config in `app/boot.lua`: `ZIndex.define("banner", 250)` or `ZIndex.css_vars(":root")` to emit `--z-modal:500;` CSS custom properties.

## Where Does Each Line Run? & What Reaches the Browser?

Always keep this security boundary in mind:

| Code / Data | Stays on Server | Sent to Browser |
| --- | --- | --- |
| Lowercase server functions (`function save_note(...)`) | Yes (100%) | Never — only its function name for RPC |
| Server-only locals used only to compute other server values | Yes | Never |
| Values only a branch [the server rules out](#branches-for-some-visitors-only) reads (`if is_admin then ... end`) | Yes | Never — but the text and code written in the branch is in the page's JavaScript |
| Reactive `local` variables, `state()`, `context()`, props read by JSX or handlers | Initialized on server | Serialized as JSON into the island's hydration data |
| `db("users"):get()` rows assigned to a reactive variable | Queried on server | Every column in those rows is sent to the browser! |

**Security rule**: Never load `password_hash`, API keys, or private tokens into a table that is passed to a reactive variable or rendered in JSX. Always use `:select("id", "name", "email", "role")` or a `Model` with `hidden = { "password_hash" }` before returning rows to a component!

## Common Mistakes & Troubleshooting

- **Writing `function counter()` (lowercase) instead of `function Counter()` (uppercase)**: Lowercase functions are treated as server functions, not JSX components. Capitalize every component name.
- **Using `!=` or `&&` or `||` inside `{...}`**: Inside `{...}` you are writing Lua, not JavaScript! Use `~=`, `and`, `or`, and `not`.
- **Concatenating strings with `+`**: In Lua, `+` is numeric addition and throws on strings. Concatenate strings with `..` (for example `class={"card " .. activeClass}`).
- **Mutating an array in place (`table.insert(items, x)`) without reassigning**: Prefer `items = table_merge(items, { x })` or `items = table_filter(items, ...)` so the reactive setter fires cleanly.
- **Recursion without an end**: a component (or function) that calls itself renders as deep as you need (more than 1,000 levels of nested components work). Past LuaJIT's stack limit, the request fails with a `stack overflow` error: a `500` for that request, logged with the `.lynl` line; other requests are not affected.
- **`... is computed after a return that depends on state`, `... is state, and this assignment ...`**: see [What Can't Be Followed](#what-cant-be-followed).
- **Putting `state()` inside an `if` branch**: Move all `state()`, `context()`, `live()`, and `call()` declarations to the top level of the component function.

## Try It Yourself

Build a `TodoCard` component in `ui/components/TodoCard.lynl` that accepts a `todo` table prop, displays a `<Pill>` badge for its status, has a reactive `expanded` toggle to show/hide notes, and uses `z_index("modal")` for a delete confirmation dialog.

## Next Steps

- Learn file-based routing, nested layouts, and SPA navigation in [Pages, Layouts & SPA Navigation](pages.md).
- Share reactive state between sibling islands in [Shared Context](context.md).
- See every Lua function that compiles to browser JS in [Lua in the Browser](browser-stdlib.md).
