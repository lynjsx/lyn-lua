# Pages, Layouts & SPA Navigation

Lyn Lua maps files inside `ui/pages/` directly to HTTP URLs, wraps them in nested `Layout.lynl` shells, and upgrades normal `<a href="...">` links into smooth Single-Page App (SPA) transitions with zero JavaScript router configuration.

## What You Will Learn

- How file-based routing converts filenames in `ui/pages/` into URLs.
- How to override or define explicit URLs with `-- @route(...)` and typed path parameters.
- How nested `Layout.lynl` files and `NotFound.lynl` work.
- How Lyn Lua's zero-config SPA navigation swaps only the changed `<lyn-slot>`, preserves layout state, prefetches links on hover, and handles accessibility.
- How to use `navigate(url, opts)` for programmatic redirects and shallow URL filter syncing.

## File-Based Routing (`ui/pages/`)

By default, `lyn.project` looks for pages in `ui/pages/` (configurable via `"pages"` in `lyn.json`, or disabled with `"pages": false`). Every `.lynl` file inside `ui/pages/` (except `Layout.lynl` and `NotFound.lynl`) automatically becomes a `GET` page route:

| File Path | Component Name | Automatic URL |
| --- | --- | --- |
| `ui/pages/index.lynl` | `HomePage` (or `Index`) | `/` |
| `ui/pages/about.lynl` | `AboutPage` | `/about` |
| `ui/pages/UserProfile.lynl` | `UserProfile` | `/user-profile` |
| `ui/pages/blog/index.lynl` | `BlogIndex` | `/blog` |
| `ui/pages/blog/show.lynl` | `Show(slug)` (required param) | `/blog/show/{slug}` |

Notice that PascalCase or snake_case file names are automatically converted to kebab-case URLs (`UserProfile.lynl` -> `/user-profile`), and required component parameters are appended as `{param}` placeholders if you don't specify an explicit `-- @route`.

## Explicit Routes & Typed Path Parameters (`-- @route`)

Place `-- @route('/custom/path')` directly above any capitalized component function — inside or outside `ui/pages/` — to control its exact URL pattern:

```lua
-- ui/pages/products/detail.lynl
-- @route('/products/{id}')
-- @param id int
function ProductDetailPage(id)
  local product = db("products"):find(id)
  if not product then
    Page.not_found()
  end

  Page.title(product.name .. " — Store")
  return (
    <article>
      <h1>{product.name}</h1>
      <p>${number_format(product.price, 2)}</p>
      <p><a href="/products">All Products</a></p>
    </article>
  )
end
```

### Typed Parameters: Path and Query

A component parameter named in the route (`{id}`) comes from the path; any other parameter comes from the query
string. `-- @param name type [= default]` converts the text (`int`, `float`, `bool`, `string`):

```lua
-- /orders/42?page=3&archived=1 -> OrdersPage(42, 3, true)
-- @route('/orders/{customer}')
-- @param customer int
-- @param page int = 1
-- @param archived bool = false
function OrdersPage(customer, page, archived)
  return <main>{customer} {page} {archived and "archived" or "current"}</main>
end
```

| Value | Path parameter | Query parameter |
| --- | --- | --- |
| Fits the type (`42`, `-7`, `1e3` for `int`) | Used | Used |
| Doesn't fit (`abc`, `1.5` or `1e400` for `int`; `maybe` for `bool`) | `404` (renders `NotFound.lynl`): there is no such page | Ignored: the default (or `nil`) |
| Missing or empty (`?page=`) | (no match) | The default, or `nil` |

`int` takes whole numbers up to ±2^53; `bool` takes `1`/`0`, `true`/`false`, `yes`/`no`, `on`/`off`. `{name*}`
matches the rest of the path, slashes included (`-- @route('/docs/{slug*}')` gets `guides/install` from
`/docs/guides/install`).

You can also attach multiple `-- @route(...)` annotations above the same component if two URLs should render the same page, or add `-- @auth` and `-- @permission(...)` to protect the page:

```lua
-- @route('/settings')
-- @auth
-- @permission('workspace.settings')
function SettingsPage()
  Page.title("Workspace Settings")
  return <section><h1>Settings</h1></section>
end
```

When an unauthenticated user visits an `-- @auth`-protected page, Lyn Lua redirects them (`302`) to `Auth.login_redirect()` (default `/login`, or custom via `-- @auth(redirect='/signin')`). The target must be a path on your site: `-- @auth(redirect='https://sso.example.com')` (or `//host`) is a compile error that `./bin/lynlua check` reports, because the redirect, like every redirect (below), would send guests to `/` instead. To sign in on another site, point `@auth` at a local page that calls `Page.redirect_external(...)`.

## Redirecting from a Page

`Page.redirect(url, status)` stops rendering and answers with a redirect (`302` unless you pass another status). It only goes to **paths on your own site**. Anything else, such as `https://other.site`, `//other.site` or a path with a backslash, is replaced by `/` and logged. That protects you from *open redirects*: a login page that does `Page.redirect(next_url)` can't be turned into a link that ends on a phishing site.

When you do mean to send the visitor to another site (a payment provider, a docs site), say so with `Page.redirect_external(url)`. It accepts absolute `http`/`https` URLs without credentials, and raises an error for anything else (`javascript:...`):

```lua
-- ui/pages/upgrade.lynl
local Auth = require("lyn.auth.auth")

-- @route('/upgrade')
function UpgradePage()
  if not Auth.user() then
    Page.redirect("/login")                                  -- local path: fine
  end
  Page.redirect_external("https://billing.example.com/plans") -- leaving the site on purpose
end
```

To let `Page.redirect` reach a few fixed hosts without `redirect_external`, list them in `LYN_REDIRECT_HOSTS` (or `redirect_hosts` in `Lyn.App.new`). JSON endpoints have the same pair, `Response.redirect` and `Response.redirect_external` (see [Endpoints](endpoints.md#redirects)).

## Persistent Layouts (`Layout.lynl`)

A `Layout.lynl` (or `layout.lynl`) file inside `ui/pages/` wraps every page in that folder and its subfolders. It receives a single `children` parameter and renders `{children}` where the page content should appear:

```lua
-- ui/pages/Layout.lynl
local Auth = require("lyn.auth.auth")

function Layout(children)
  local user = Auth.user()
  local theme = context("theme", "dark")
  Page.head('<link rel="stylesheet" href="/style.css">')

  return (
    <div class={"app-shell theme-" .. tostring(theme)}>
      <header class="topbar">
        <a href="/" class="brand">SprintFlow</a>
        <nav>
          <a href="/">Board</a>
          <a href="/sprints">Sprints</a>
          <a href="/team">Team</a>
        </nav>
        <div>
          <button type="button" onClick={function() theme = theme == "dark" and "light" or "dark" end}>
            Theme: {theme}
          </button>
          {user and <span>{user.name}</span> or <a href="/login">Sign In</a>}
        </div>
      </header>
      <main>{children}</main>
    </div>
  )
end
```

### Nested Subfolder Layouts

If you add `ui/pages/docs/Layout.lynl`, pages under `ui/pages/docs/` are automatically wrapped by **both** the root `ui/pages/Layout.lynl` and `ui/pages/docs/Layout.lynl` (outermost to innermost). When navigating between two pages inside `/docs/*`, Lyn Lua swaps only the innermost `<lyn-slot>` — keeping both the top header and the docs sidebar alive with their client state untouched!

## Custom 404 Page (`NotFound.lynl`)

Create `ui/pages/NotFound.lynl` (or `not_found.lynl`) to customize HTTP `404` responses whenever a URL does not match any route or a component calls `Page.not_found()`:

```lua
-- ui/pages/NotFound.lynl
function NotFound()
  Page.title("Page Not Found")
  return (
    <section class="empty-state">
      <h1>404 — Page Not Found</h1>
      <p>The page you requested does not exist or was moved.</p>
      <p><a href="/">Return Home</a></p>
    </section>
  )
end
```

`NotFound.lynl` is automatically wrapped in your root `Layout.lynl` if one exists, and served with HTTP status `404`.

## Zero-Config SPA Navigation

In `lyn.json`, `"navigation": "spa"` is enabled by default. Here is what `runtime/nav.js` does automatically for every same-origin `<a href="...">` link:

1. **Hover & touch prefetching**: Hovering over an internal link for `65ms` (or touching it on mobile) prefetches the target page in the background and caches it for `10` seconds. Links pointing to logout paths (`/logout`, `/sign-out`, etc.) or carrying `data-no-prefetch` are never prefetched.
2. **In-place layout slot swapping**: On click, Lyn Lua sends `GET /target` with header `X-Lyn-Navigate: 1`, finds the deepest shared layout between the current page and the next page, unmounts old islands cleanly, swaps `<lyn-slot>` contents, merges new `<head>` stylesheets/meta tags, updates `document.title` and `<meta name="lyn-permissions">`, and hydrates only the new islands.
3. **Active link marking**: Automatically sets `aria-current="page"` on links matching the current pathname and query string so you can style active nav links with `nav a[aria-current="page"]`.
4. **Accessibility & scroll restoration**: Announces the new page title in a visually hidden `aria-live="assertive"` region, moves focus to the new `<h1>`, scrolls to `#hash` targets or top, and restores saved scroll coordinates on browser Back/Forward (`popstate`).
5. **Safe fallbacks**: External links, `target="_blank"`, `download`, `rel="external"`, `data-reload`, modifier clicks (`Cmd`/`Ctrl`/Shift-click), non-HTML responses, and version-mismatched deploys fall back smoothly to a normal full browser page load.

If you prefer traditional full-page reloads everywhere, set `"navigation": "mpa"` in `lyn.json`.

## Programmatic & Shallow Navigation (`navigate`)

Inside any event handler (or local handler), call `navigate(url, opts)`:

```lua
-- Normal SPA navigation (pushes history entry, swaps page slot)
navigate("/sprints/14")

-- Replace current history entry instead of pushing
navigate("/login", { replace = true })

-- Force a full browser reload (recommended right after login or logout so layouts re-render fresh!)
navigate("/", { reload = true })

-- Shallow URL update: changes address bar & history WITHOUT fetching HTML from the server!
navigate("/products?sort=price&q=" .. urlencode(query), {
  shallow = true,
  replace = true,
  title = "Search: " .. query,
})
```

On the server side, calling `navigate(url)` falls back to `Page.redirect(url)`, so it follows the same local-paths-only rule.

In SPA mode, the browser runtime swaps in only real pages of your app. A link to a download, an uploaded file or any response that isn't a Lyn page loads normally, and scripts in a swapped-in page run only when they carry that page's CSP nonce.

A `<script src>` in the new page's `<body>` that the current page doesn't have (a library a page includes) is loaded once, in order and with the page's CSP nonce, before the new page's islands hydrate; a later visit doesn't load it again. Island state the server wrote outside the page slot (at the end of the `<body>`) comes in with the page too, so a new island never starts from the state of the island it replaced.

### Browser Lifecycle Custom Events

You can listen to SPA navigation events from browser scripts if needed:
- `lyn:navigate` (cancelable via `e.preventDefault()`, detail: `{ url, shallow }`)
- `lyn:navigated` (detail: `{ url, status, shallow }`)
- `lyn:popstate` (cancelable for custom shallow history restoration)
- While a page fetch is in flight, Lyn Lua sets `<html data-lyn-loading="">` so you can render a CSS loading progress bar with `html[data-lyn-loading] .progress-bar { opacity: 1; }`.

## Common Mistakes & Troubleshooting

- **Layout still shows "Sign In" after logging in via RPC**: When you log a user in or out, call `navigate("/", { reload = true })` so the persistent `Layout.lynl` re-renders on the server with the new authenticated session.
- **Link accidentally prefetches a side-effect URL**: Never use a `GET` link (`<a href="/delete/5">`) for destructive actions! Use a `<button onClick={...}>` RPC instead. For any GET link that should never prefetch, add `data-no-prefetch`.
- **Two files in `ui/pages/` map to the same route**: Run `./bin/lynlua list` to inspect every discovered route and verify there are no unintended collisions.
- **Page component is not discovered**: Make sure the main component function in `ui/pages/foo.lynl` starts with a capital letter (`function FooPage()`).

## Try It Yourself

1. Create `ui/pages/docs/Layout.lynl` with a sidebar of links, and two pages `ui/pages/docs/index.lynl` and `ui/pages/docs/api.lynl`.
2. Add a reactive counter inside `ui/pages/docs/Layout.lynl`, increment it, and click between `/docs` and `/docs/api` — watch the sidebar counter keep its exact value while the page body swaps instantaneously!

## Next Steps

- Share reactive state between your `Layout.lynl` and your pages using [Shared Context](context.md).
- Explore the exact Lua standard library available in the browser in [Lua in the Browser](browser-stdlib.md).
