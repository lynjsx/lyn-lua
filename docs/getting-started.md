# Getting Started with Lyn Lua (`.lynl`)

Lyn Lua brings server-first inline JSX components to **LuaJIT 2.1+** with **zero LuaRocks dependencies** and no Node.js build pipeline.

## Requirements

- **LuaJIT 2.1+** (with built-in `ffi` and `bit` modules)
- System `libsqlite3` (loaded automatically via LuaJIT FFI)
- No LuaRocks packages and no Node.js required at runtime

## Create and Run a Project

```bash
# Scaffold a starter app (presets: default, --minimal, --api, --saas)
./bin/lynlua new my-app --saas

# Check all .lynl files for syntax, JSX, and route diagnostics
./bin/lynlua check my-app

# Start the dev server with instant SSE HMR, Lyn Studio, and Admin Console
./bin/lynlua serve my-app --port=8000
```

Open:
- App: `http://127.0.0.1:8000/`
- Lyn Studio (dev-only): `http://127.0.0.1:8000/_lyn/studio`
- Application Admin Console: `http://127.0.0.1:8000/_lyn/admin`

## Project Layout & `lyn.json`

```json
{
  "name": "my-app",
  "ui": "ui",
  "pages": "ui/pages",
  "public": "public",
  "cache": ".lyn/cache",
  "navigation": "spa"
}
```

Environment variables load automatically from `.env` via `lyn.config.env` with `${VAR:-default}` expansion and automatic secret redaction in Studio.
