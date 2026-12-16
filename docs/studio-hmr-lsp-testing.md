# HMR, Lyn Studio, LSP 3.17 & Testing

## Instant State-Preserving HMR (`/_lyn/hmr`)

`lynlua serve` ships push-first **Server-Sent Events (SSE)** HMR with automatic JSON polling fallback:

- Saving a `.lynl` file hot-swaps updated component code and DOM in place while preserving active island state, shared `context()`, and scroll position.
- Saving a `public/*.css` stylesheet swaps styles instantaneously without page reload.
- Compile/syntax errors render an Ignition-style browser error overlay (`lyn.dev.error_page`) that clears automatically when saved clean.
- Strictly dev-only (disabled / `404` in production).

## Lyn Studio (`/_lyn/studio`)

Dev-only developer console featuring dark/light themes, SVG-only icons, masked `.env`, Routes/Endpoints/RPC Playground, Account Impersonation, SQLite Database Browser & SQL Runner, Migrations & Queue Monitor, Shareable UI Kit + Online Explorer + CRUD Generator, Request/SQL Profiler, and Diagnostics.

## LSP 3.17 (`lynlua lsp`) & Headless Testing

- Built-in JSON-RPC 2.0 stdio language server (`lyn.lsp.server`) for VS Code, Neovim, Helix, Zed, and Sublime.
- `lyn.testing.app_tester` (`AppTester`) and `lyn.testing.browser_session` (`BrowserSession`) plus `luajit tests/coverage.lua` and `node tests/test_browser_js_runtime.mjs`.
