# Shared Context (`context()` & `lyn.runtime.context`)

Most state belongs inside a single component. But sometimes two completely separate parts of your page — like a shopping cart badge in `Layout.lynl` and an **Add to Cart** button on `ui/pages/products.lynl`, or a global toast notification bar and a form island — need to read and update the **same** live value without prop-drilling through every parent.

Lyn Lua solves this with `context(key, default)` on the frontend and `Context.define(...)` access policies on the server.

## What You Will Learn

- How `context("key", default)` shares reactive state across sibling islands and persists across SPA page transitions.
- How to build a working Shopping Cart and Global Toast Notification system using `context()`.
- How to define server-side shared context values with access policies (`guard`, `allow`, `readonly`, `server_only`, and `strict` mode) using `lyn.runtime.context`.
- How to keep sensitive context keys from ever leaking to the browser.

## Mental Model: One Shared Reactive Slot Per Document

In `runtime/context.js`, every named context key (for example `"cart"`, `"theme"`, or `"toasts"`) lives in a single document-wide reactive store:

1. The first island that mounts with `local cart = context("cart", {})` initializes the page's `"cart"` slot from its server-rendered value.
2. Every other island on the page (including `Layout.lynl` and future pages loaded via SPA navigation) binds its local variable to that same `"cart"` slot.
3. When **any** island assigns `cart = ...`, Lyn Lua notifies every mounted island subscribed to `"cart"` and re-renders only those islands — instantly, with zero server round-trips.
4. Because `context()` lives at the document level, its value survives SPA navigation (`<a href="...">`) between pages!

## Example 1: Persistent Shopping Cart Across Pages

This is the exact pattern used in `examples/site` (**Leaf & Lua Tea House**):

```lua
-- ui/pages/Layout.lynl
function Layout(children)
  local cart = context("cart", {})
  local theme = context("theme", "light")

  local itemCount = #cart
  local totalPrice = table_reduce(cart, function(sum, item)
    return sum + (tonumber(item.price) or 0)
  end, 0)

  return (
    <div class={"shell theme-" .. tostring(theme)}>
      <header class="topbar">
        <a href="/">Tea House</a>
        <nav>
          <a href="/">Home</a>
          <a href="/products">Teas</a>
          <a href="/cart">Cart ({itemCount} · ${number_format(totalPrice, 2)})</a>
        </nav>
        <button type="button" onClick={function() theme = theme == "dark" and "light" or "dark" end}>
          {theme == "dark" and "Light Mode" or "Dark Mode"}
        </button>
      </header>
      <main>{children}</main>
    </div>
  )
end
```

```lua
-- ui/pages/products.lynl
function ProductsPage()
  Page.title("Teas — Leaf & Lua")
  local cart = context("cart", {})

  local teas = {
    { id = 1, name = "Uji Matcha", price = 24 },
    { id = 2, name = "Jasmine Pearl", price = 18 },
    { id = 3, name = "Roasted Hojicha", price = 15 },
  }

  local function addTea(tea)
    cart = table_merge(cart, { tea })
  end

  return (
    <section>
      <h1>Our Teas</h1>
      <div class="grid">
        {table_map(teas, function(t)
          return (
            <article key={t.id} class="card">
              <h3>{t.name}</h3>
              <p>${number_format(t.price, 2)}</p>
              <button type="button" onClick={function() addTea(t) end}>Add to Cart</button>
            </article>
          )
        end)}
      </div>
    </section>
  )
end
```

```lua
-- ui/pages/cart.lynl
function CartPage()
  Page.title("Your Cart")
  local cart = context("cart", {})

  local function removeAt(idx)
    cart = table_filter(cart, function(_, i) return i ~= idx end)
  end

  return (
    <section>
      <h1>Shopping Cart ({#cart})</h1>
      {#cart == 0 and <p>Your cart is empty. <a href="/products">Browse teas</a>.</p> or (
        <div>
          <ul>
            {table_map(cart, function(item, i)
              return (
                <li key={i}>
                  {item.name} — ${number_format(item.price, 2)}
                  <button type="button" onClick={function() removeAt(i) end}>Remove</button>
                </li>
              )
            end)}
          </ul>
          <button type="button" onClick={function() cart = {} end}>Clear Cart</button>
        </div>
      )}
    </section>
  )
end
```

When a shopper adds a tea on `/products`, the header badge in `Layout.lynl` updates immediately, and when they click **Cart**, `/cart` already shows every item they added!

## Example 2: Cross-Island Toast Notifications

Define a `<ToastHost />` island inside `Layout.lynl` and push toasts from any page or child component:

```lua
-- ui/components/ToastHost.lynl
function ToastHost()
  local toasts = context("toasts", {})

  local function dismiss(id)
    toasts = table_filter(toasts, function(t) return t.id ~= id end)
  end

  return (
    <div class="toast-stack" style={"position:fixed;bottom:16px;right:16px;z-index:" .. z_index("toast")}>
      {table_map(toasts, function(t)
        return (
          <div key={t.id} class={"toast toast-" .. tostring(t.kind or "info")}>
            <span>{t.text}</span>
            <button type="button" onClick={function() dismiss(t.id) end}>x</button>
          </div>
        )
      end)}
    </div>
  )
end
```

Any other component on the page can trigger a toast with:

```lua
local toasts = context("toasts", {})
toasts = table_merge(toasts, { { id = os.time(), kind = "success", text = "Profile saved!" } })
```

## Server-Side Context & Access Policies (`lyn.runtime.context`)

On the server, `lyn.runtime.context` lets you declare lazy per-request shared values (like the current tenant, feature flags, or database settings) and attach strict security policies in `bootstrap.lua`. Values are automatically cleared between HTTP requests (`Context.reset()` inside `App:handle`).

```lua
-- bootstrap.lua
local Context = require("lyn.runtime.context")
local Auth = require("lyn.auth.auth")

-- 1. Public browser-readable context (lazily resolved once per request)
Context.define("workspace", function()
  local u = Auth.user()
  if not u then return { name = "Guest", plan = "free" } end
  return db("workspaces"):find(u.workspace_id)
end, {
  readonly = true,
})

-- 2. Restricted to matching component FQNs (supports '*' wildcards)
Context.define("billing_summary", function()
  return db("invoices"):where("status", "open"):get()
end, {
  allow = { "ui.pages.billing.*", "ui.components.Billing*" },
  guard = function(component_fqn)
    return Auth.can("billing.view")
  end,
})

-- 3. Server-only secret context (blocked from ever binding to browser islands!)
Context.define("stripe_secret", function()
  return env("STRIPE_SECRET_KEY")
end, {
  server_only = true,
})
```

### All `Context` Policy Options

| Option | Type | What It Enforces |
| --- | --- | --- |
| `guard` | `function(component_fqn)` | Must return `true`; otherwise raises HTTP `403` (`RpcError`). |
| `allow` | `table` of wildcard strings | Only components whose FQN matches one of the patterns may read this key; others get HTTP `403`. |
| `readonly` | `boolean` | Marks the context definition as read-only metadata. |
| `server_only` | `boolean` | Raises HTTP `403` if a browser-hydrated component tries to bind this key, and omits it from `Context.all_values()`. |

### Strict Mode & Typo Suggestions

Enable `Context.strict(true)` in `bootstrap.lua` if you want Lyn Lua to reject undeclared context keys with HTTP `400` — complete with Levenshtein "Did you mean ...?" typo suggestions!

```lua
Context.strict(true)
-- Reading context("them") when "theme" is defined raises:
-- "Undeclared context key 'them'. Did you mean 'theme'?"
```

### Runtime Methods on `lyn.runtime.context`

| Method | Purpose |
| --- | --- |
| `Context.define(key, resolver, opts)` | Register a persistent definition and access policy (resolved lazily once per request). |
| `Context.set(key, value, opts)` | Set a per-request value immediately (useful inside middleware). |
| `Context.get(key, default, component_fqn, for_browser)` | Read value while enforcing `guard`, `allow`, `server_only`, and `strict`. |
| `Context.has(key)` | Returns `true` if `key` has a value or definition. |
| `Context.strict(enabled)` | Enable or disable strict declaration checking. |
| `Context.reset()` | Clears per-request values (called automatically per HTTP request). |
| `Context.reset_all()` | Clears definitions, values, and strict mode (for tests). |

## Security & Privacy Rules

- Context keys bound via `local x = context("key", init)` inside interactive `.lynl` components are serialized to the browser. Never put API secrets, session tokens, or private user fields in a browser-bound context key.
- Use `{ server_only = true }` on `Context.define(...)` for internal server-only values so a teammate can never accidentally expose them in an interactive component.

## Common Mistakes & Troubleshooting

- **Invalid context key error at compile time**: Keys passed to `context("...", default)` must be static string literals containing only letters, digits, `_`, `.`, and `-` (`^[A-Za-z_][A-Za-z0-9_%.%-]*$`).
- **Calling `context()` inside an `if` block**: Like `state()`, `context()` must be declared at the top level of a component function.
- **Expecting `context()` to survive a full browser refresh (`F5`)**: `context()` lives in memory for the lifetime of the browser document (surviving SPA navigation). To persist values like a shopping cart or theme across full reloads, sync them to a server RPC/session or `localStorage` inside a handler.
- **Debugging live context values in Chrome DevTools**: Open the browser console and call `window.__lyn.context("cart")` to inspect the current value of any client context key.

## Try It Yourself

Add a `<ToastHost />` component to your `Layout.lynl` and make your `NotesPage` (from [Getting Started](getting-started.md)) push a toast notification into `context("toasts", {})` every time a note is saved on the server.

## Next Steps

- See every Lua helper you can run inside browser event handlers in [Lua in the Browser](browser-stdlib.md).
- Drop in pre-built tables, pagination, and virtual lists with [UI Kit & Scaffolding](ui-components.md).
