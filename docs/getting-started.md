# Getting Started, Config & `.env`

Welcome to **Lyn Lua**. In this 15-minute tutorial you will install LuaJIT, generate a working project with `lynlua new`, explore every file created for you, configure `.env` and `lyn.json`, and build three real pages: a zero-JavaScript static page, a reactive interactive counter, and a page that calls Lua on the server without writing `fetch`, `async`, or `await`.

## What You Will Learn

- Why Lyn Lua requires **LuaJIT 2.1+** and zero external LuaRocks packages.
- How to scaffold and start a project using `lynlua new` and `lynlua serve`.
- What `lyn.json`, `app/boot.lua`, `ui/pages/`, and `public/` do.
- How `.env` parsing, secret masking, and `Config` dot-notation settings work.
- How to write your first static page, interactive page, server RPC, and URL-parameter page.

## Mental Model: LuaJIT + JSX

In many web stacks, you write a backend in one language, build a JSON API by hand, write a frontend in JavaScript, and glue them together with a bundler like Webpack or Vite.

Lyn Lua replaces that split with a single `.lynl` file format:

```lua
-- ui/pages/hello.lynl
function Hello()
  Page.title("Hello — Lyn Lua")
  return (
    <section class="card">
      <h1>Hello from LuaJIT!</h1>
      <p>Server time: {os.date("%Y-%m-%d %H:%M:%S")}</p>
    </section>
  )
end
```

When a browser requests `/hello`, Lyn Lua compiles `ui/pages/hello.lynl` into cached Lua code, runs `Hello()` on the server, and returns standard HTML. Because `Hello()` has no reactive state or click handlers, **zero bytes of JavaScript** are sent for that component.

## Prerequisites & Installing LuaJIT

Lyn Lua runs on **LuaJIT 2.1+** (macOS or Linux) and uses LuaJIT's built-in `ffi` (Foreign Function Interface) and `bit` modules to talk directly to your operating system's native `libsqlite3`, POSIX TCP sockets, and `flock` file locks. You do **not** need LuaRocks or Node.js to run a Lyn Lua application.

Check whether LuaJIT is already installed:

```bash
luajit -v
```

Expected output:

```text
LuaJIT 2.1.1741730670 -- Copyright (C) 2005-2025 Mike Pall. https://luajit.org/
```

If `luajit` is missing, install it with your system package manager:

```bash
# Ubuntu / Debian
sudo apt-get install -y git luajit libsqlite3-0 libssl3 curl

# macOS (Homebrew)
brew install luajit sqlite openssl@3

# Fedora / RHEL
sudo dnf install -y luajit sqlite-libs
```

(OpenSSL makes hashing passwords fast, `curl` sends mail and calls other sites: everything else works without them.)

Get Lyn Lua, and put its command on the `PATH` of this terminal:

```bash
git clone https://github.com/lynjsx/lyn-lua
export PATH="$PWD/lyn-lua/bin:$PATH"
lynlua version
```

Expected output:

```text
lyn-lua 0.10.0 (LuaJIT 2.1.1741730670)
```

To have it in every new terminal, put the `export` line with the whole path into `~/.profile` or `~/.zprofile`, or make a link: `sudo ln -s "$PWD/lyn-lua/bin/lynlua" /usr/local/bin/lynlua`. The other guides write `./bin/lynlua`, which is the same command from the folder of `lyn-lua`.

## Step 1: Scaffold Your First App

Create a new project using `lynlua new`. Lyn Lua offers four presets:

- default (no flag): a home page with a counter, `/register`, `/login`, a dashboard for people who are signed in, and the `users` table they need.
- `--minimal`: a layout, a home page and a counter, without a database.
- `--api`: JSON endpoints in `ui/api/` (`GET /api/health`, `/api/items`) instead of pages.
- `--saas`: the default plus `/projects`, where everybody has their own, and `/settings` for the name and the password.

Run the scaffold command:

```bash
lynlua new my-app
```

Expected output:

```text
Created My App (default) in /path/to/my-app

Next:
  cd my-app
  lynlua serve

The app: http://127.0.0.1:8080 (sign up at http://127.0.0.1:8080/register)
Studio:  http://127.0.0.1:8080/_lyn/studio
Tests:   lynlua test
```

Inspect the generated directory tree:

```text
my-app/
├── lyn.json              # Project settings: folders, database, port
├── .env                  # APP_NAME, APP_ENV, APP_KEY (a random secret); never committed
├── app/
│   └── boot.lua          # Runs once when the app starts: database, migrations, auth
├── database/
│   └── migrations/       # The users table
├── public/
│   └── style.css         # Static files, served at /style.css
├── tests/
│   └── test_app.lua      # Run with lynlua test
└── ui/
    ├── components/
    │   └── Counter.lynl  # <Counter />, used on the home page
    └── pages/
        ├── Layout.lynl   # Wraps every page
        ├── index.lynl    # GET /
        ├── login.lynl    # GET /login
        ├── register.lynl # GET /register
        └── dashboard.lynl
```

This layout and its `lyn.json` are the same in every Lyn port: see [Project structure and lyn.json](project-structure.md).

Let's examine each generated file so nothing feels magical.

### `lyn.json`

```json
{
  "name": "My App",
  "sources": ["ui"],
  "pages": "ui/pages",
  "components": "ui/components",
  "extension": "lynl",
  "public": "public",
  "cache": ".lyn-cache",
  "navigation": "spa",
  "bootstrap": "app/boot.lua",
  "database": "database/app.sqlite",
  "migrations": "database/migrations",
  "port": 8080
}
```

Every key may be left out, and paths are relative to this file. The most used ones:

| Key | Purpose | Default |
| --- | --- | --- |
| `name` | The app's name; the [Admin Console](admin.md) is titled `<name> Admin` | none |
| `sources` | The folders scanned recursively for `.lynl` files | `["ui"]` |
| `public` | Folder for static files (`/style.css`, `/favicon.svg`, images) | `"public"` |
| `navigation` | `"spa"` for partial in-place navigation swaps, or `"mpa"` for full page loads | `"spa"` |
| `bootstrap` | The Lua file that runs once on start to configure DB, Auth, Storage, Queue, and Admin | `"app/boot.lua"` when it exists |
| `database` | The SQLite file `db(...)` uses when the bootstrap connects none | none |
| `port` | The port of `lynlua serve` | `8080` |
| `env` | The `.env` file Lyn loads before `App.new`'s checks and before `app/boot.lua`; `false` loads none | `".env"` |

[Project structure and lyn.json](project-structure.md#lynjson) has them all, with what happens when a value is wrong and
the names older projects use (`sourceDir`, `publicDir`, `cacheDir`).

### What `public/` Serves

Every file under `public/` is served at the same path (`public/img/logo.svg` is `/img/logo.svg`), with three exceptions that answer `404`, because those files are almost never meant for visitors:

- **Dotfiles and dot-folders** (`/.env`, `/.git/config`, `/.htpasswd`), except `/.well-known/` (used by Let's Encrypt and `security.txt`).
- **Paths with `//` or a backslash.**
- **Symlinks that point outside `public/`.**

Keep secrets out of `public/` anyway, and remember `public/` is copied as-is: anything you put there is public.

With `lynlua serve --freeze` (or after `project:freeze()`), a page's own address (`/about`) is looked for in `public/` once and not again. Restart the app when you add a file at the address of a page.

### `app/boot.lua`

```lua
-- Runs once when the app starts, for every way it is started. The project's .env is loaded by then.
return function(project)
  Db.connect(env("DB_DSN", "sqlite:" .. project.database_file), { wal = true })
  require("lyn.db.migrator").migrate(project.migrations_dir)
  Auth.configure({ login_redirect = "/login" })
  Auth.define_gate("admin", function(user) return user.role == "admin" end)
end
```

Notice four helpful details here:
- Lyn loads `<root>/.env` itself, before `Lyn.App.new` checks `APP_KEY` and before `app/boot.lua` runs, so every setting can live there (see [Environment Variables Lyn Reads](#environment-variables-lyn-reads)). Apps made with an older `lynlua new` call `Lyn.Env.load(...)` here too: that is harmless, and you can delete the line.
- `app/boot.lua` sees the names `.lynl` files have (`Db`, `Auth`, `env`, `Queue`, ...). Other Lua files `require` what they use.
- `project:boot()` automatically adds `<root>/?.lua`, `<root>/?/init.lua`, and `<root>/app/?.lua` to Lua's `package.path`, so you can `require("app.models.product")` or `require("app.board_engine")` from any `.lynl` file.
- `Db.connect("sqlite:...", { wal = true })` creates parent folders automatically, enables `PRAGMA foreign_keys = ON`, sets `busy_timeout = 5000`, and enables SQLite **WAL (Write-Ahead Logging)** mode so readers and writers do not block each other. An app that needs no more than the database of `lyn.json` can leave this line out.

## Step 2: Start the Development Server

Start the built-in non-blocking HTTP + SSE Hot Module Replacement (HMR) server:

```bash
cd my-app
lynlua serve
```

Expected output:

```text
Lyn Lua listening on http://127.0.0.1:8080
  Lyn Studio: http://127.0.0.1:8080/_lyn/studio
  Lyn Admin:  http://127.0.0.1:8080/_lyn/admin
Press Ctrl+C to stop.
```

The port comes from `lyn.json`; `--port=9000` uses another one, for example when `lynlua` says that the port is already in use.

Open these three URLs in your browser:

- Your app: `http://127.0.0.1:8080/`
- **Lyn Studio** (dev dashboard): `http://127.0.0.1:8080/_lyn/studio`
- **Lyn Admin Console**: `http://127.0.0.1:8080/_lyn/admin`

Click the counter button on the home page, and make an account at `/register`: nobody has one in advance. Leave the server running while you edit files below — saving any `.lynl` or `public/*.css` file pushes an instant hot reload over Server-Sent Events (SSE) without restarting the server. Stop the server anytime with `Ctrl+C`.

## Step 3: Build a Zero-JS Static Page

Create `my-app/ui/pages/about.lynl`:

```lua
-- ui/pages/about.lynl
function AboutPage()
  Page.title("About — My App")
  Page.meta("description", "Learn how Lyn Lua renders static HTML with zero JavaScript.")

  local runtime = (jit and jit.version) or _VERSION
  local features = {
    "Zero LuaRocks runtime dependencies",
    "Native LuaJIT FFI SQLite database",
    "Zero bytes of JS on static pages",
  }

  return (
    <main>
      <h1>About This App</h1>
      <p>Running on <strong>{runtime}</strong>.</p>
      <ul>
        {table_map(features, function(item, i)
          return <li key={i}>{item}</li>
        end)}
      </ul>
      <p><a href="/">Back to Home</a></p>
    </main>
  )
end
```

Visit `http://127.0.0.1:8080/about`. Because `about.lynl` is inside `ui/pages/`, Lyn Lua automatically maps it to `GET /about`. Open your browser DevTools Network tab: `AboutPage` ships no component JavaScript at all because none of its variables mutate on the client and it attaches no `onClick` or `onInput` handlers.

## Step 4: Build an Interactive Page with Direct Server RPC

Now let's combine client reactivity with a server-side Lua function. Create `my-app/ui/pages/notes.lynl`:

```lua
-- ui/pages/notes.lynl

-- Lowercase function: runs ONLY on the LuaJIT server.
-- Because NotesPage calls it inside an event handler, Lyn exposes it as a CSRF-protected RPC.
function save_note(text)
  local clean = validate(
    { text = trim(tostring(text or "")) },
    { text = "required|string|min:2|max:120" }
  )
  return {
    saved = string.upper(clean.text),
    timestamp = os.date("%H:%M:%S"),
  }
end

-- Capitalized function: UI Component.
-- @route('/notes')
function NotesPage()
  Page.title("Quick Notes — My App")

  -- Mutated inside handlers below -> automatically becomes reactive browser state!
  local draft = ""
  local status = ""
  local history = {}

  -- Helper computed from reactive state -> automatically updates in the browser!
  -- utf8_len counts characters, as max:120 does (#draft would count bytes)
  local remaining = 120 - utf8_len(draft)

  local function submitNote()
    if trim(draft) == "" then return end
    -- Looks like a normal synchronous Lua call!
    -- The compiler rewrites this to `await __lyn.callServer(...)` in the browser.
    -- pcall catches a failed validate(): res is then { message, status, errors }.
    local ok, res = pcall(save_note, draft)
    if not ok then
      status = res.errors and res.errors.text and res.errors.text[1] or res.message
      return
    end
    history = table_merge({ res.saved .. " (" .. res.timestamp .. ")" }, history)
    status = "Saved at " .. res.timestamp
    draft = ""
  end

  return (
    <main>
      <h1>Quick Notes</h1>
      <p>Characters remaining: <strong>{remaining}</strong></p>
      <div>
        <input
          value={draft}
          placeholder="Type a note..."
          onInput={function(e) draft = e.target.value end}
        />
        <button type="button" onClick={submitNote}>Save on Server</button>
      </div>
      {status ~= "" and <p>{status}</p> or nil}
      <ul>
        {table_map(history, function(item, i)
          return <li key={i}>{item}</li>
        end)}
      </ul>
    </main>
  )
end
```

### Where Does Each Line Run?

Understanding the server/browser boundary is the single most important concept in Lyn Lua:

| Line in `notes.lynl` | Runs on Server (SSR / RPC) | Runs in Browser (Compiled JS) |
| --- | --- | --- |
| `function save_note(text)` | Yes (only when called via `POST /_lyn/rpc`) | Never sent to browser |
| `Page.title("Quick Notes — My App")` | Yes (sets `<title>`) | Only if the title, or an `if` around it, depends on reactive state |
| `local draft = ""` | Yes (initial SSR value) | Yes (reactive island state) |
| `local remaining = 120 - utf8_len(draft)` | Yes (initial render) | Yes (recomputed when `draft` changes) |
| `local ok, res = pcall(save_note, draft)` | Server executes `save_note` | Browser sends JSON to `POST /_lyn/rpc` |

## Step 5: Add a Page with a URL Parameter

Create `my-app/ui/pages/greet.lynl`:

```lua
-- ui/pages/greet.lynl
-- @route('/greet/{name}')
-- @param name string
function GreetPage(name)
  Page.title("Hello, " .. name)
  return (
    <main>
      <h1>Welcome, {name}!</h1>
      <p>Your name came straight from the URL path parameter.</p>
      <p><a href="/">Back to Home</a></p>
    </main>
  )
end
```

Visit `http://127.0.0.1:8080/greet/Ada`. Lyn Lua extracts `name = "Ada"` and passes it as the first argument to `GreetPage(name)`.

Verify all routes your app has discovered using the CLI:

```bash
lynlua check
lynlua list
```

Expected output:

```text
OK — 0 problems across 9 file(s)
Pages (7):
  GET  /  -> ui.pages.index.HomePage
  GET  /greet/{name}  -> ui.pages.greet.GreetPage
  GET  /about  -> ui.pages.about.AboutPage
  GET  /dashboard  -> ui.pages.dashboard.DashboardPage
  GET  /login  -> ui.pages.login.LoginPage
  GET  /notes  -> ui.pages.notes.NotesPage
  GET  /register  -> ui.pages.register.RegisterPage
Endpoints (0):
RPC Functions (4):
  RPC  ui.pages.dashboard.sign_out
  RPC  ui.pages.login.sign_in
  RPC  ui.pages.notes.save_note
  RPC  ui.pages.register.register_user
```

## Configuring `.env` and `Config`

### Environment Variables (`lyn.config.env`)

`lynlua new` writes a `.env` file with a random `APP_KEY` and keeps it out of git. An older project can add one (with `.env` in its `.gitignore`):

```dotenv
APP_NAME="My Lyn Lua App"
APP_ENV=development
APP_URL=http://127.0.0.1:8080
# Signs sessions, tokens and links. Required in production: generate with `openssl rand -hex 32`
APP_KEY=

# Interpolation with fallback default:
UPLOADS_DIR=${APP_DATA_DIR:-storage}/uploads
FEATURE_BETA=true
```

Lyn Lua's built-in `.env` loader (`lyn.config.env`) supports:
- Single quotes `'...'` (literal), double quotes `"..."` (escapes `\n`, `\r`, `\t`, `\"`, `\\`, `\$`), multiline quoted strings, `export KEY=VALUE` prefixes, and inline `# comments`.
- Variable interpolation: `${VAR}` and `${VAR:-fallback}`.
- Automatic type coercion in `Env.get(key, default)`: `"true"` -> `true`, `"false"` -> `false`, `"null"` -> `nil`, `"empty"` -> `""`.
- Non-overriding by default: real OS environment variables win unless you call `Env.load(path, true)`.
- Loaded for you: `Lyn.App.new` (so `./bin/lynlua serve`, OpenResty, `--service` nodes and `AppTester`) and `project:boot()` (so `migrate`, `queue:work`, `schedule:run` and the other CLI commands) load `<root>/.env` first. To read another file, set `"env": "config/app.env"` in `lyn.json` (a path from the project root); `"env": false` turns it off. Loading the same file again changes nothing.

Inside any `.lynl` file, `env(key, default)` is automatically in scope (no `require` needed):

```lua
local app_name = env("APP_NAME", "Lyn App")
local beta_on = env("FEATURE_BETA", false)
```

In `.lua` files, use `local Env = require("lyn.config.env")`:

```lua
local Env = require("lyn.config.env")
Env.load(".env")
local key = Env.require("APP_KEY")          -- raises an error if missing or empty
Env.check_secret(key, "APP_KEY")            -- enforces >= 32 bytes when APP_ENV/LYN_ENV=production
```

### Environment Variables Lyn Reads

Every setting below can come from the project's `.env` or from the real environment of the server process (`export`, systemd `Environment=`, `docker run -e`, `env` lines in `nginx.conf` for OpenResty). When a variable is in both, **the real environment wins**: `.env` never overrides it. `Lyn.App.new` loads `.env` before it reads anything, so the **When** column only tells you when a change takes effect: the first group is read once, when the app is created (restart to change it); the second group each time it is used. Settings that `app/boot.lua` changes itself (`Env.set`, `Env.load` of another file) come too late for the first group, except `APP_ENV`/`LYN_ENV`: `APP_KEY` is checked again after `app/boot.lua`.

| Variable | Default | Meaning | When |
| --- | --- | --- | --- |
| `LYN_ENV` / `APP_ENV` | (development) | `production` (or `prod`), and every name other than `development`, `dev`, `local`, `test` and `testing`, turns on the production rules: `APP_KEY` required, Studio/HMR refused, general error messages, `Secure` cookies | at start |
| `APP_KEY` / `LYN_APP_KEY` | random per process (dev) | Base secret for sessions, API tokens, Live tokens, OAuth state and storage URLs. Production: at least 32 bytes, or the app won't start | at start |
| `LYN_TRUSTED_PROXIES` | none | Comma-separated IPs/CIDR ranges of your reverse proxies ([details](auth-and-middleware.md#running-behind-a-proxy-trusted_proxies)) | at start |
| `LYN_ALLOWED_ORIGINS` | none | Other origins that may send `POST`/`PUT`/`PATCH`/`DELETE` to endpoints ([details](endpoints.md#cross-site-requests)) | at start |
| `LYN_REDIRECT_HOSTS` | none | Hosts `redirect()` may send visitors to ([details](endpoints.md#redirects)) | at start |
| `LYN_MAX_BODY_BYTES` | `10485760` (10 MiB) | Largest form or upload body ([details](endpoints.md#body-size-limits-413)) | at start |
| `LYN_MAX_JSON_BYTES` | `1048576` (1 MiB) | Largest JSON / RPC body | at start |
| `LYN_PBKDF2_ITERATIONS` | `600000` | Password hashing work factor, unless `Auth.configure({ pbkdf2_iterations = ... })` sets it ([details](auth-and-middleware.md#password-hashing-speed-libcrypto)) | when used |
| `APP_URL` | none | Your site's URL; `https://...` makes the session cookie `Secure` | when used |
| `LYN_HSTS` | off | `1` sends `Strict-Transport-Security` on HTTPS requests | when used |
| `LYN_LIBCRYPTO` | search | Path to OpenSSL's libcrypto, or `none` for pure Lua | when used |
| `LYN_SQLITE_LIB` | search | Path to `libsqlite3` | when used |
| `LYN_SCHEDULE_TZ` | process zone | Time zone for [scheduled tasks](schedule.md#time-zone-daylight-saving-and-the-day-rule) | when used |
| `LYN_SERVICE_SECRET`, `LYN_SERVICE_MAP`, `LYN_SERVICE_NAME` | none | [Service mesh](microservices.md) secret (32 bytes in production) and topology | when used |
| `LYN_ADMIN_PASSWORD_HASH`, `LYN_ADMIN_PASSWORD`, `LYN_ADMIN_EMAIL`, `LYN_ADMIN_USER`, `LYN_ADMIN_HOSTS` | none | [Admin console](admin.md) sign-in and host allow-list | when used |
| `LYN_STUDIO_HOSTS` | none | Extra host names [Studio](studio.md) answers (dev only) | when used |

### Security & Secret Masking

`Env.is_secret_key(key)` automatically treats any variable name containing `SECRET`, `KEY`, `PASSWORD`, `PASS`, `TOKEN`, `AUTH`, `PRIVATE`, `CREDENTIAL`, `DSN`, or `WEBHOOK` as sensitive. Lyn Studio shows only the ends of those values until you ask for one ([Studio](studio.md#5-reviewing-masked-env-values-safely)), and `Env.masked()` replaces them with `••••••••`. Never pass secrets read via `env(...)` into JSX text or reactive client variables, because anything rendered into HTML or reactive island state is visible to the browser.

### Hierarchical Configuration (`lyn.config.config`)

For structured app settings, store Lua tables in a `config/` folder (for example `config/app.lua` returning `{ name = "My App", pagination = { per_page = 20 } }`) and load them in `app/boot.lua`:

```lua
local Config = require("lyn.config.config")
Config.load(fs.join(project.root, "config"))
```

Read nested values anywhere in `.lynl` files with the global `config(key, default)` helper:

```lua
local per_page = config("app.pagination.per_page", 15)
```

## Common Mistakes & Troubleshooting

- **`luajit: command not found`**: Install LuaJIT with the line for your system [above](#prerequisites--installing-luajit). Do not alias `lua` to `luajit` — PUC-Rio Lua lacks `ffi` and `bit`.
- **HTML does not render or throws a syntax error near `<`**: Wrap multi-line JSX inside parentheses: `return (<main>...</main>)`. Also check that every opened tag is closed (self-closing tags need `/>`, such as `<input ... />`).
- **Clicking a button does nothing**: Event handler props in JSX are camelCase (`onClick`, `onInput`, `onChange`, `onSubmit`), not lowercase (`onclick`). Also check that `<button type="button">` is used when the button is not meant to submit an HTML `<form>`.
- **Variable does not update the page when changed**: Reactive state must be declared at the top level of the component function with `local`, not inside an `if` block or `for` loop, and not as a Lua global. (Values computed from it in an `if` do update: see [Conditions: `if`](components.md#conditions-if).)
- **`APP_KEY must be at least 32 bytes in production`** or **`APP_KEY is not set: production needs APP_KEY`**: When `APP_ENV=production` or `LYN_ENV=production`, generate a strong key with `openssl rand -hex 32` (or `./bin/lynlua service:keygen`; both print 64 random hex characters) and put it in the project's `.env` or the environment of the server process. If it is in both, the environment's value is used: check that an empty or old `APP_KEY` there isn't hiding the one in `.env` (see [Environment Variables Lyn Reads](#environment-variables-lyn-reads)).
- **Upgrading an app built on an older Lyn Lua**: read [Upgrading an Existing App](upgrading.md) first.

## Try It Yourself

1. Add a shared header to `my-app` by giving `my-app/ui/pages/Layout.lynl` links to `/`, `/about`, and `/notes` around `{children}`.
2. Run `lynlua list` in `my-app` to confirm your layout and pages are detected.
3. Open `http://127.0.0.1:8080/_lyn/studio` and test `save_note` interactively in the **Routes & RPC** tab.

## Next Steps

- Browse ready-to-use recipes in [Common Snippets & Cookbook](snippets.md).
- Master reactive state, derived locals, and server RPCs in [Components, State & RPC](components.md).
- Explore all 30 CLI commands in [CLI Reference](cli.md).
