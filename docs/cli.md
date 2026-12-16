# CLI Commands & Scaffolding (`lynlua`)

Lyn Lua ships a complete zero-dependency CLI at `bin/lynlua`:

| Command | Description |
| --- | --- |
| `lynlua new <dir> [--minimal\|--api\|--saas]` | Scaffold a new Lyn Lua project |
| `lynlua serve [dir] [--host=127.0.0.1] [--port=8000] [--no-hot] [--split]` | Start the non-blocking HTTP + SSE HMR dev server, Studio, and Admin Console |
| `lynlua check [dir]` | Run static JSX, Lua, and route diagnostics across all `.lynl` files |
| `lynlua list [dir]` | List discovered pages, JSON endpoints, components, and server RPCs |
| `lynlua compile <file.lynl>` | Inspect compiled Lua SSR + tree-shaken JavaScript output |
| `lynlua build [dir]` / `cache [dir]` / `clear [dir]` | Compile or clean `.lyn/cache` |
| `lynlua make <Name>` / `make:model` / `make:crud` / `make:migration` | Code generators for components, models, CRUD pages, and migrations |
| `lynlua ui:list` / `ui:add` / `ui:export` / `ui:install` | Manage built-in & shareable `.lyn-ui.json` UI Kit components |
| `lynlua migrate` / `migrate:status` / `migrate:rollback` | Execute, inspect, or roll back SQLite migrations |
| `lynlua queue:work` / `queue:status` / `queue:failed` / `queue:retry` | Process or inspect durable background jobs |
| `lynlua schedule:list` / `schedule:run` / `schedule:work` | Inspect or execute 5-field cron schedules |
| `lynlua split:plan` / `service:keygen` | Inspect `--split` microservice topology and generate HMAC signing keys |
| `lynlua lsp` | Start the built-in LSP 3.17 JSON-RPC 2.0 language server over stdio |
