# Hot Reloading (HMR) & Dev Error Overlay

Waiting seconds for a bundler or manually hitting Refresh and losing all your open modal state and form inputs breaks your coding flow. Lyn Lua's built-in **Hot Module Replacement (HMR)** (`lyn.dev.hmr` + `lyn.http.dev_server` + `runtime/hmr.js`) uses **push-first Server-Sent Events (SSE)** right inside LuaJIT's native non-blocking dev server — with zero external watcher binaries, state-preserving component swaps, instant CSS hot swaps, and an Ignition-style error overlay (`lyn.dev.error_page`).

## What You Will Learn

- How push-first SSE HMR (`GET /_lyn/hmr`) and automatic JSON polling fallback work under the hood.
- Exactly what is preserved vs reset when you save a `.lynl` file, a `.lua` module, or a `public/*.css` stylesheet.
- How `Hmr:fingerprint()` hashes source trees cleanly while skipping cache and VCS folders.
- How the Ignition-style Dev Error Page (`lyn.dev.error_page`) maps compiled Lua errors back to exact `.lynl` lines and automatically clears when saved clean.
- Why HMR is strictly disabled in production (`APP_ENV=production`) and guarded against cross-site/DNS-rebinding access.

## Mental Model: Push-First SSE with Zero External Binaries

When you run `./bin/lynlua serve my-app --port=8000`, `App:hot()` initializes `Hmr.new(project, public_dir)` and `DevServer` runs a single non-blocking `poll()` event loop over LuaJIT FFI POSIX sockets:

```text
Your Editor saves ui/pages/index.lynl
  -> DevServer SSE loop detects fingerprint change in Hmr:fingerprint()
  -> Pushes `data: {"code":"...","css":"...","changed":["ui/pages/index.lynl"]}\n\n` over GET /_lyn/hmr
  -> Browser runtime/hmr.js snapshots active island state + scroll position
  -> Fetches fresh SSR HTML + compiled component JS
  -> Swaps DOM in place, restores matching state shapes & context(), clears any error overlay!
```

### Push Mode vs Automatic Polling Fallback

1. **SSE Push Mode (default in `./bin/lynlua serve`)**: `runtime/hmr.js` opens `new EventSource("/_lyn/hmr")`. When a browser tab goes into the background (`document.hidden`), `hmr.js` closes the SSE connection automatically and reconnects as soon as you switch back to the tab.
2. **JSON Polling Fallback (automatic)**: If you run `app:hot()` behind a server that returns plain JSON from `GET /_lyn/hmr` instead of `text/event-stream`, `EventSource` closes immediately (`readyState === 2`), and `hmr.js` falls back seamlessly to polling `GET /_lyn/hmr` every `500ms` (`lyn.hmrInterval`).

## What Happens When You Save Different Files

| File You Save | What `Hmr` Detects | Browser Behavior | Client State Preserved? |
| --- | --- | --- | --- |
| `ui/pages/*.lynl` or `ui/components/*.lynl` | `code` hash changes | Re-fetches current page, swaps body & component scripts, re-hydrates islands | Yes (for matching variable names and value shapes, plus `context()` and scroll position) |
| `public/*.css` | Only `css` hash changes | Appends `?lyn-hmr=<timestamp>` to same-origin `<link rel="stylesheet">` tags | Yes (100% — zero page fetch, DOM untouched) |
| `ui/pages/foo.lynl` with syntax/JSX error | Server returns HTTP `500` `ErrorPage` | Displays Ignition-style dark error overlay with exact `.lynl` line | Restored cleanly on next valid save |
| `runtime/dist/*.js` (framework dev) | `code` hash changes | Swaps updated page cleanly | Yes |

### How State Shape Matching Works

Before swapping an island's DOM, `runtime/hmr.js` takes a JSON snapshot of each island's reactive state (`plain(value)`), keyed by component name and slot index. After re-hydrating the updated component, it restores every state variable whose type/shape still matches (`sameShape(before, after)` — array stays array, number stays number, string stays string, boolean stays boolean). If you intentionally change a state variable from a string `""` to a table `{}` during refactoring, HMR adopts your new initial value instead of crashing with a stale type!

## Ignition-Style Dev Error Page (`lyn.dev.error_page`)

If you save a `.lynl` file with an unclosed JSX tag, Lua syntax mistake, or runtime exception, `ErrorPage.render` produces a high-contrast developer error view (and HMR injects it as a live overlay that dismisses itself the moment you save a fix):

- **Mapped `.lynl` source snippet**: Maps compiled `.lyn-cache/compiled/*.lua` file paths back to your original `.lynl` source file via `project:source_of_compiled()` and highlights the exact offending line with ±8 lines of surrounding context.
- **Stack trace & SQL queries**: Displays every Lua stack frame alongside the SQL queries executed during the failing request (with milliseconds and row counts).
- **Redacted request headers**: Automatically masks `Cookie`, `Authorization`, `X-CSRF-TOKEN`, `X-API-KEY`, and `Proxy-Authorization` as `••••••••` so you can safely share screenshots in class or team chats.
- **JSON-aware errors**: If the failing request expects JSON (`Accept: application/json`), `ErrorPage.render` returns structured HTTP `500` JSON (`{ error, exception, file, line }`) instead of HTML.

## Programmatic Setup & CLI Inspection

Enable HMR programmatically when constructing an `App` in Lua:

```lua
local Lyn = require("lyn")

local project = Lyn.Project.from_config("my-app/lyn.json")
local app = Lyn.App.new(project)

-- Activates HMR (/_lyn/hmr), Lyn Studio (/_lyn/studio), and dev Admin Console (/_lyn/admin)
app:hot()
app:serve({ host = "127.0.0.1", port = 8000 })
```

Inspect the current HMR source and CSS fingerprint JSON directly from the CLI:

```bash
./bin/lynlua hmr examples/kanban
```

```json
{
  "code": "a3f91b20c4e87d11",
  "css": "7e1204bc90ab5512"
}
```

### Ignored Directories (`Hmr.SKIP_DIRS`)

`lyn.dev.hmr` automatically skips heavy or generated folders when scanning for changes so scans stay under a couple of milliseconds:
`node_modules`, `vendor`, `.git`, `storage`, and `.lyn-cache`.

## Debug in VS Code

`lynlua new` writes a `.vscode/` folder, so you can click in the margin of a `.lynl` file and stop there. Open the
project's folder in VS Code and pick **Lyn: browser only** in the **Run and Debug** view. It starts `lynlua serve`, or uses
the one that runs already, and opens Chrome on `http://127.0.0.1:8000`.

- Breakpoints stop in event handlers, and in a `local function` that a handler calls. Each statement has a line to stop on.
- They don't stop in code that runs on the server: the component's body, server functions and endpoints. There are no
  server options, because no Lua debugger for VS Code has been checked with `.lynl` files. Use `print()` there, which writes to the
  terminal of `lynlua serve`, and the [error page](#ignition-style-dev-error-page-lyndeverror_page).
- If Chrome's DevTools are open as well, both stop at the same breakpoint. Close DevTools, or continue in both.
- The task runs `lynlua`, so `lyn-lua/bin` has to be on the `PATH` that VS Code has. Otherwise write the full path in `tasks.json`.
- If another program has port 8000, the task says so and stops. Choose another port in both files.
- Pages of the dev server carry the source maps for this. They name the `.lynl` file by its path and hold none of its text, so
  DevTools alone can't show it: the editor can. Pages without hot reloading (`--no-hot`, `--freeze`, production) have no source maps.

`"debug.allowBreakpointsEverywhere"` lets you set breakpoints in `.lynl` files. For a project that has no `.vscode` folder yet, add
these three files. `.vscode/launch.json`:

```json
{
  "version": "0.2.0",
  "configurations": [
    {
      "name": "Lyn: browser only",
      "type": "chrome",
      "request": "launch",
      "url": "http://127.0.0.1:8000",
      "webRoot": "${workspaceFolder}",
      "skipFiles": ["**/_lyn/**"],
      "preLaunchTask": "lynlua serve"
    }
  ]
}
```

`.vscode/tasks.json`:

```json
{
  "version": "2.0.0",
  "tasks": [
    {
      "label": "lynlua serve",
      "type": "shell",
      "command": "lynlua serve --reuse",
      "options": { "cwd": "${workspaceFolder}" },
      "isBackground": true,
      "problemMatcher": {
        "owner": "lyn",
        "pattern": { "regexp": "^(__lyn_none__)(\\d+)(.*)$", "file": 1, "line": 2, "message": 3 },
        "background": {
          "activeOnStart": true,
          "beginsPattern": "^__lyn_none__$",
          "endsPattern": "Lyn Lua dev server (listening|already running) on"
        }
      }
    }
  ]
}
```

`.vscode/settings.json`:

```json
{
  "debug.allowBreakpointsEverywhere": true
}
```

## Production Safety & Localhost Protection

- **Refused in production**: Calling `app:hot()` when `APP_ENV=production` or `LYN_ENV=production` immediately throws `"Hot reloading (app:hot()) cannot be enabled when APP_ENV/LYN_ENV is production"`.
- **Disabled with `--no-hot`**: Run `./bin/lynlua serve my-app --no-hot` to serve without HMR, Studio, or the dev error overlay (`GET /_lyn/hmr` returns `404`).
- **DNS-rebinding & cross-site protection**: `/_lyn/hmr` enforces the Studio host allow-list (`localhost`, `*.localhost`, literal IP addresses, or `LYN_STUDIO_HOSTS`) and rejects `Sec-Fetch-Site: cross-site` or cross-origin requests with HTTP `403`.
- **This machine only**: like Studio, `/_lyn/hmr` answers only connections from loopback with nothing forwarded behind them, so `serve --host=0.0.0.0` doesn't expose your file fingerprints to the network. To use HMR on a remote dev box, tunnel the port (`ssh -L 8000:127.0.0.1:8000 devbox`) and open `http://localhost:8000`.

## Common Mistakes & Troubleshooting

- **Editing a `.lynl` file does not hot-reload**: Confirm you did not pass `--no-hot` to `./bin/lynlua serve`, and check in browser DevTools Network tab that `GET /_lyn/hmr` is open (`200 text/event-stream`).
- **State resets after a refactor**: Remember HMR only restores state variables whose name and shape still match. Renaming `local count = 0` to `local total = 0` starts `total` from its new default value.
- **Stylesheet edits do not reload**: Confirm your CSS file lives inside `publicDir` (configured in `lyn.json`, default `public/`) and is loaded via a same-origin `<link rel="stylesheet" href="/style.css">`.
- **Changes to `bootstrap.lua` do not re-run automatically**: `bootstrap.lua` executes once on process boot (`project:boot()`). After editing `bootstrap.lua` (for example adding a new `Queue.register` or `Admin.group`), restart `./bin/lynlua serve` with `Ctrl+C` and re-run.

## Try It Yourself

1. Start `./bin/lynlua serve examples/kanban --port=8000` and open `http://127.0.0.1:8000/`.
2. Type half a task title into the quick-add input without clicking Add.
3. Edit the page heading in `examples/kanban/ui/pages/index.lynl` and save — watch the heading update live while your typed input stays untouched.
4. Intentionally delete a closing `</section>` tag and save to see the Ignition error overlay, then put it back and save to watch the overlay clear automatically!

## Next Steps

- Take a complete tour of all 7 tabs in [Lyn Studio (`/_lyn/studio`)](studio.md).
- Wire up live compiler errors inside your editor with [Editor Support & LSP Server](editors.md).
