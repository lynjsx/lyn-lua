# Editor Support & LSP 3.17 Server (`lynlua lsp`)

Writing `.lynl` files is much faster when your editor catches JSX syntax mistakes as you type, autocompletes HTML tags, component names, and `-- @route` / `-- @admin` annotations, shows hover documentation for Lyn Lua built-ins, and jumps straight to function definitions across files.

Lyn Lua ships a built-in, zero-dependency **Language Server Protocol (LSP) 3.17** server over Content-Length framed JSON-RPC 2.0 stdio (`lua/lyn/lsp/server.lua` and `lua/lyn/lsp/analyzer.lua`). Start it with `./bin/lynlua lsp`.

## What You Will Learn

- Every LSP 3.17 capability supported by `./bin/lynlua lsp`.
- Ready-to-paste configurations for **VS Code**, **Neovim**, **Helix**, **Zed**, and **Sublime Text**.
- How to verify and debug the LSP server directly from your terminal.

## Supported LSP 3.17 Capabilities

When an editor sends `initialize`, `lynlua-lsp` advertises and implements:

| LSP Feature | Trigger / Behavior |
| --- | --- |
| **Live Diagnostics** (`textDocument/publishDiagnostics`) | Compiles open `.lynl` buffers on `didOpen`, `didChange`, and `didSave` via `FileCompiler.compile` and highlights `CompileError` line/column ranges immediately; clears on `didClose`. |
| **Autocomplete** (`textDocument/completion`) | Trigger characters: `<`, `@`, `.`, `:`. Suggests HTML tags + capitalized Lyn Components after `<`, annotations (`@route`, `@auth`, `@permission`, `@admin`, `@rate_limit`, `@service`) after `-- @`, and Lyn built-in functions (`context`, `live`, `call`, `navigate`, `is_allowed`, `z_index`, `db`, `validate`, `dispatch`). |
| **Hover Documentation** (`textDocument/hover`) | Hovering over any Lyn built-in, annotation (`@route`, `@admin`, etc.), or browser-compatible helper (`table_map`, `trim`, `number_format`, ...) shows its Markdown signature and description. |
| **Go to Definition** (`textDocument/definition`) | Jumps directly to `function Name(...)` declarations in the current file or across open workspace `.lynl` documents. |
| **Document Outline / Symbols** (`textDocument/documentSymbol`) | Lists capitalized Components (Class symbol) and lowercase Server Functions (Function symbol) in your editor's outline/breadcrumbs view. |

---

## Editor Setup Guides

In each snippet below, replace `/path/to/lyn-lua/bin/lynlua` with your absolute path (or simply `lynlua` if `lyn-lua/bin` is on your `PATH`).

### 1. Visual Studio Code (VS Code)

First, map `.lynl` files to Lua syntax highlighting in your workspace `.vscode/settings.json`:

```json
{
  "files.associations": {
    "*.lynl": "lua"
  }
}
```

To attach `./bin/lynlua lsp` in VS Code without writing a custom extension, install a generic LSP client extension (or add a lightweight language-client snippet) configured with:
- **Language ID**: `lua` (or custom `lynl`) matching `**/*.lynl`
- **Command**: `/path/to/lyn-lua/bin/lynlua`
- **Args**: `["lsp"]`

### 2. Neovim (`nvim-lspconfig` / built-in `vim.lsp`)

Add this to your `init.lua` (works out of the box on Neovim 0.10+):

```lua
-- Recognize .lynl files as Lua syntax with custom filetype `lynl`
vim.filetype.add({
  extension = {
    lynl = "lynl",
  },
})

-- Reuse Lua Treesitter highlighting for .lynl files
pcall(vim.treesitter.language.register, "lua", "lynl")

-- Auto-start Lyn Lua LSP 3.17 whenever opening a .lynl buffer
vim.api.nvim_create_autocmd("FileType", {
  pattern = "lynl",
  callback = function(args)
    vim.lsp.start({
      name = "lynlua-lsp",
      cmd = { "/path/to/lyn-lua/bin/lynlua", "lsp" },
      root_dir = vim.fs.root(args.buf, { "lyn.json", ".git" }),
    })
  end,
})
```

### 3. Helix (`~/.config/helix/languages.toml`)

```toml
[language-server.lynlua-lsp]
command = "/path/to/lyn-lua/bin/lynlua"
args = ["lsp"]

[[language]]
name = "lynl"
scope = "source.lynl"
injection-regex = "lynl"
file-types = ["lynl"]
comment-token = "--"
indent = { tab-width = 2, unit = "  " }
language-servers = ["lynlua-lsp"]
```

### 4. Zed (`~/.config/zed/settings.json`)

```json
{
  "file_types": {
    "Lua": ["lynl"]
  },
  "lsp": {
    "lynlua-lsp": {
      "binary": {
        "path": "/path/to/lyn-lua/bin/lynlua",
        "arguments": ["lsp"]
      }
    }
  }
}
```

### 5. Sublime Text (with the `LSP` Package)

Open **Preferences -> Package Settings -> LSP -> Settings** and add:

```json
{
  "clients": {
    "lynlua-lsp": {
      "enabled": true,
      "command": ["/path/to/lyn-lua/bin/lynlua", "lsp"],
      "selector": "source.lua",
      "file_patterns": ["*.lynl"]
    }
  }
}
```

---

## Verifying the LSP Server from the Terminal

You can test `./bin/lynlua lsp` directly by piping an LSP `initialize` JSON-RPC frame to stdin:

```bash
printf 'Content-Length: 74\r\n\r\n{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}' \
  | ./bin/lynlua lsp
```

Expected response:

```text
Content-Length: 213

{"id":1,"jsonrpc":"2.0","result":{"capabilities":{"completionProvider":{"triggerCharacters":["<","@",".",":"]},"definitionProvider":true,"documentSymbolProvider":true,"hoverProvider":true,"textDocumentSync":1},"serverInfo":{"name":"lynlua-lsp","version":"0.10.0"}}}
```

## Common Mistakes & Troubleshooting

- **Editor reports `spawn lynlua ENOENT`**: GUI editors (VS Code, Zed, Sublime) often do not inherit your interactive shell `PATH`. Always use the full absolute path `/path/to/lyn-lua/bin/lynlua` in editor configs, and verify `luajit` is in a standard system location (`/opt/homebrew/bin` or `/usr/local/bin` or `/usr/bin`).
- **Syntax errors don't show up until saving**: Make sure your LSP client uses full document sync (`textDocumentSync = 1`), which sends the buffer text on `textDocument/didChange` so diagnostics update live as you type.
- **No syntax highlighting on `.lynl` files**: Map `*.lynl` to Lua syntax highlighting as shown in the editor configs above.

## Try It Yourself

Configure your preferred editor from the snippets above, open `examples/kanban/ui/pages/index.lynl`, hover over `live`, `table_map`, and `@route`, and intentionally delete a closing `</section>` tag to see live inline diagnostics highlight the exact line!

## Next Steps

- Write automated tests and measure bytecode line coverage in [Testing & Coverage](testing.md).
- Configure production admin dashboards and Granular RBAC in [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md).
