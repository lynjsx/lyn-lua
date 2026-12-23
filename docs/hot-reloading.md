# Hot Reloading (HMR) & Dev Error Overlay

Waiting seconds for a bundler or manually hitting Refresh and losing all your open modal state and form inputs breaks your coding flow. Lyn Lua's built-in **Hot Module Replacement (HMR)** (`lyn.dev.hmr` + `lyn.http.dev_server` + `runtime/hmr.js`) uses **push-first Server-Sent Events (SSE)** right inside LuaJIT's native non-blocking dev server — with zero external watcher binaries, state-preserving component swaps, instant CSS hot swaps, and an Ignition-style error overlay (`lyn.dev.error_page`).

## What You Will Learn

- How push-first SSE HMR (`GET /_lyn/hmr`) and automatic JSON polling fallback work under the hood.
- Exactly what is preserved vs reset when you save a `.lynl` file, a `.lua` module, or a `public/*.css` stylesheet.
- How `Hmr:fingerprint()` hashes source trees cleanly while skipping cache and VCS folders.
- How the Ignition-style Dev Error Page (`lyn.dev.error_page`) maps compiled Lua errors back to exact `.lynl` lines and automatically clears when saved clean.
- Why HMR is strictly disabled in production (`APP_ENV=production`) and guarded against cross-site/DNS-rebinding access.

## Mental Model: Push-First SSE with Zero External Binaries

When you run `./bin/lynlua serve my-app`, `App:hot()` initializes `Hmr.new(project, public_dir)` and `DevServer` runs a single non-blocking `poll()` event loop over LuaJIT FFI POSIX sockets:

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
| `ui/pages/*.lynl` or `ui/components/*.lynl` (`.llua` files too) | `code` hash changes | Re-fetches current page, swaps body & component scripts, re-hydrates islands | Yes (for matching variable names and value shapes, plus `context()` and scroll position) |
| `public/*.css` | Only `css` hash changes | Appends `?lyn-hmr=<timestamp>` to same-origin `<link rel="stylesheet">` tags | Yes (100% — zero page fetch, DOM untouched) |
| `ui/pages/foo.lynl` with syntax/JSX error | Server returns HTTP `500` `ErrorPage` | Displays Ignition-style dark error overlay with exact `.lynl` line | Restored cleanly on next valid save |
| `runtime/dist/*.js` (framework dev) | `code` hash changes | Swaps updated page cleanly | Yes |

### How State Shape Matching Works

Before swapping an island's DOM, `runtime/hmr.js` takes a JSON snapshot of each island's reactive state (`plain(value)`), keyed by component name and slot index. After re-hydrating the updated component, it restores every state variable whose type/shape still matches (`sameShape(before, after)` — array stays array, number stays number, string stays string, boolean stays boolean). If you intentionally change a state variable from a string `""` to a table `{}` during refactoring, HMR adopts your new initial value instead of crashing with a stale type!

## Ignition-Style Dev Error Page (`lyn.dev.error_page`)

If you save a `.lynl` file with an unclosed JSX tag, Lua syntax mistake, or runtime exception, `ErrorPage.render` produces a high-contrast developer error view (and HMR injects it as a live overlay that dismisses itself the moment you save a fix):

- **Mapped `.lynl` source snippet**: Maps compiled `.lyn-cache/compiled/*.lua` file paths back to your original `.lynl` source file via `project:source_of_compiled()` and highlights the exact offending line with ±8 lines of surrounding context.
- **Stack trace & SQL queries**: Displays every Lua stack frame alongside the SQL queries executed during the failing request (with milliseconds and row counts).
- **Without secrets**: `Cookie`, `Authorization` and every other header with a secret's name, the values of `?token=` and the like in addresses, passwords in database addresses and the values of secret settings in `.env` show as `••••••••`, in the message, the source, the stack and the SQL too. Read a screenshot once before you share it all the same: your own data can be in it.
- **JSON-aware errors**: If the failing request expects JSON (`Accept: application/json`), `ErrorPage.render` returns structured HTTP `500` JSON (`{ error, exception, file, line }`) instead of HTML.
- **For you only**: the details are for a browser on this computer, by the same rule as Lyn Studio. With `lynlua serve --host=0.0.0.0` or a tunnel, everybody else gets a `500` page that says "Something went wrong" (JSON for server functions and endpoints), also with `ServerRegistry.configure({ debug = true })`. The terminal has every error.

## Programmatic Setup & CLI Inspection

Enable HMR programmatically when constructing an `App` in Lua:

```lua
local Lyn = require("lyn")

local project = Lyn.Project.from_config("my-app/lyn.json")
local app = Lyn.App.new(project)

-- Activates HMR (/_lyn/hmr), Lyn Studio (/_lyn/studio), and dev Admin Console (/_lyn/admin)
app:hot()
app:serve({ host = "127.0.0.1", port = 8080 })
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

## Production Safety & Localhost Protection

- **Refused in production**: Calling `app:hot()` when `APP_ENV=production` or `LYN_ENV=production` immediately throws `"Hot reloading (app:hot()) cannot be enabled when APP_ENV/LYN_ENV is production"`.
- **Disabled with `--no-hot`**: Run `./bin/lynlua serve my-app --no-hot` to serve without HMR, Studio, or the dev error overlay (`GET /_lyn/hmr` returns `404`).
- **DNS-rebinding & cross-site protection**: `/_lyn/hmr` enforces the Studio host allow-list (`localhost`, `*.localhost`, literal IP addresses, or `LYN_STUDIO_HOSTS`) and rejects `Sec-Fetch-Site: cross-site` or cross-origin requests with HTTP `403`.
- **This machine only**: like Studio, `/_lyn/hmr` answers only this computer ([the same rule as Studio's](studio.md#security-architecture-strictly-development-only)), so `serve --host=0.0.0.0` doesn't expose your file fingerprints to the network. To use HMR on a remote dev box, tunnel the port (`ssh -L 8080:127.0.0.1:8080 devbox`) and open `http://localhost:8080`.

## Common Mistakes & Troubleshooting

- **Editing a `.lynl` file does not hot-reload**: Confirm you did not pass `--no-hot` to `./bin/lynlua serve`, and check in browser DevTools Network tab that `GET /_lyn/hmr` is open (`200 text/event-stream`).
- **State resets after a refactor**: Remember HMR only restores state variables whose name and shape still match. Renaming `local count = 0` to `local total = 0` starts `total` from its new default value.
- **Stylesheet edits do not reload**: Confirm your CSS file lives in the `public` folder (configured in `lyn.json`, default `public/`) and is loaded via a same-origin `<link rel="stylesheet" href="/style.css">`.
- **Changes to `app/boot.lua` do not re-run automatically**: `app/boot.lua` executes once on process boot (`project:boot()`). After editing `app/boot.lua` (for example adding a new `Queue.register` or `Admin.group`), restart `./bin/lynlua serve` with `Ctrl+C` and re-run.

## Try It Yourself

1. Start `./bin/lynlua serve examples/kanban` and open `http://127.0.0.1:8080/`.
2. Type half a task title into the quick-add input without clicking Add.
3. Edit the page heading in `examples/kanban/ui/pages/index.lynl` and save — watch the heading update live while your typed input stays untouched.
4. Intentionally delete a closing `</section>` tag and save to see the Ignition error overlay, then put it back and save to watch the overlay clear automatically!

## Next Steps

- Take a complete tour of all 9 tabs in [Lyn Studio (`/_lyn/studio`)](studio.md).
- Wire up live compiler errors inside your editor with [Editor Support & LSP Server](editors.md).
