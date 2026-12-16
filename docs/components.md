# Components, State, `call()` & Drag-and-Drop

In Lyn Lua (`.lynl`), every capitalized function is a UI component and every lowercase function is a server function or helper.

## Static vs. Interactive Components

- Components with no mutable state or event handlers ship **0 bytes of JavaScript** — pure server-rendered HTML only.
- Interactive components compile Lua handlers, derived locals, and `table_map` / `table_filter` / `table_merge` expressions into minimal ES2020 JavaScript with SourceMap v3 VLQ mappings.

## Reactive State & `call()`

- Top-level `local` variables mutated in event handlers become reactive island state automatically.
- `call(target, opts)` tracks external HTTP fetches and multipart file uploads with loading, error, status, manual trigger, and live 0–100% progress.
- `Page.title(...)`, `Page.head(...)`, `Page.status(...)`, `Page.redirect(...)`, and `Page.not_found()` synchronize SSR metadata and reactive browser updates.
- `z_index(layer)` manages semantic stacking layers (`base`, `sticky`, `dropdown`, `overlay`, `drawer`, `modal`, `popover`, `toast`, `tooltip`).

## HTML5 Drag-and-Drop

Attach camelCase `draggable="true"`, `onDragStart`, `onDragOver`, and `onDrop` handlers directly in `.lynl` JSX — calling backend RPCs directly inside `onDrop` without `async`/`await`.
