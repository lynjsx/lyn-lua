# Project structure and lyn.json

Every Lyn port (PHP, Go, Python, Ruby, Lua and the rest) uses the same project layout and the same `lyn.json`
keys, so a Lyn app looks the same whatever language runs it. This page is the same in every port; only the
code-entry file and the module syntax change. In lyn-lua the code entry is `app/boot.lua`, and Lua has no
namespaces: a `.lynl` file is known by its path (`ui/pages/index.lynl` is `ui.pages.index`).

## The layout

`lynlua new my-app` creates:

```text
my-app/
├── lyn.json              the project's settings (below)
├── .env                  APP_NAME, APP_ENV, APP_KEY (random); never committed
├── .gitignore            .env, the cache, database/*.sqlite, storage/
├── ui/
│   ├── pages/            pages: ui/pages/index.lynl is /, ui/pages/Layout.lynl wraps them
│   └── components/       components the pages use
├── public/               static files (images, CSS, favicon), served as they are
├── database/
│   ├── app.sqlite        the default SQLite database (created on first use, gitignored)
│   └── migrations/       migrations, run in file-name order
├── app/                  server code in Lua, with the bootstrap: app/boot.lua
└── tests/                tests/test_*.lua, run by lynlua test
```

Other folders under `ui/` are yours: `ui/api/` for JSON endpoints, `ui/billing/` for a team's feature. Every
`.lynl` file under a source folder belongs to the project. A module in `app/` is loaded with its path from the
project's folder: `require("app.models.product")` is `app/models/product.lua`.

## File extensions

A source file ends in `.lynl` or in `.llua`: `Card.lynl` and `Card.llua` are the same kind of file. Use the one you
like, or both in one project; components, pages, layouts and hot reloading work across them. To switch, rename the
files: nothing in them changes, and addresses stay the same (`ui/pages/about.llua` is still `/about`).

`"extension"` in lyn.json says which one the generators write (`lynlua make`, `make:crud`, `ui:add`, Studio's UI kit).
`lynlua new my-app --ext=llua` starts an app with it. A component can't be in two files, so having both `Card.lynl` and
`Card.llua` declare `Card` is an error that names both files, and so are two layouts or two 404 pages in one folder; the
generators refuse or, with `--force`, replace the file that is there, whichever extension it has.

Every Lyn port has two extensions: its own `.lyn…` one, and `l` with the language's (`.lphp`, `.lpy`, `.lrs`).

## lyn.json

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

Every key may be left out; the default is used then, as it is for `null`. `lynlua new` writes them all so they are
easy to find and change. Paths are relative to the folder lyn.json is in (absolute paths work too).

| Key | Meaning | Default |
| --- | --- | --- |
| `name` | The app's name: the Admin Console's title (`<name> Admin`) | none (`Lyn Admin`) |
| `sources` | The source folders. Lua has no namespaces, so a list (`["ui"]`) is all it needs; of an object, as other ports write it (`{"ui": "App\\Ui"}`), the keys are the folders | `["ui"]` |
| `pages` | The pages folder; `false` for none (`-- @route` endpoints still work) | `pages` in the first source folder |
| `components` | The components folder: where `lynlua make`, `ui:add`, Studio's UI kit and the Remote Library put components | `components` in the first source folder |
| `extension` | What the generators name source files: `"lynl"` or `"llua"`. Files of both are always read | `"lynl"` |
| `public` | Static files, served as they are (never dotfiles) | `public` |
| `cache` | Compiled files, the profiler's requests, rate limits, the file cache, and in development the mails and task runs that Studio shows (`studio/`). Give it a folder of its own: `lynlua clear` deletes nothing in one that holds something of the app | `.lyn-cache` |
| `navigation` | `"spa"`: links load the next page in the background and keep shared layouts alive; `"mpa"`: every link loads a whole page | `"spa"` |
| `bootstrap` | The Lua file every entry point runs first: the database, auth, queues, the schedule, Admin groups | `app/boot.lua` when that file exists |
| `database` | The default SQLite database: used when the bootstrap connects none. Opened by the first query | none |
| `migrations` | The migrations folder: `lynlua migrate`, `make:migration`, Studio's Migrations tab | `database/migrations` |
| `port` | The port `lynlua serve` listens on unless `--port` is given | `8080` |

lyn-lua also reads `env`: the `.env` file to load (`"config/app.env"`), or `false` for none.

A key lyn-lua doesn't know is ignored. A value of the wrong type (`"port": "http"`) is named once in the terminal,
its default is used, the rest of the file still counts, and `lynlua check` and `lynlua build` fail with it. A file that
isn't a JSON object stops every command, and so does a wrong `sources` or `bootstrap`: without the bootstrap an app
would run without its sign-in rules. Windows line endings and a byte order mark are fine.

In Lua, the project has each of them: `project.name`, `project.port`, `project.database_file`,
`project.migrations_dir`, `project.components_dir`, `project:pages_path()`, `project:public_path()`,
`project:cache_path()`, `project:navigation_mode()`.

## Folder names and case

The standard folders are lowercase: `ui/pages`, `ui/components`. Lua has no rule against that. Projects with
`ui/Pages` or `ui/Components` keep working: the folder's name is taken as it is on disk. Page files are lowercase
(`ui/pages/index.lynl`, except `Layout.lynl` and `NotFound.lynl`), component files keep their component's name
(`ui/components/Counter.lynl`).

## Compatibility

Projects made before this layout keep working unchanged:

- `"sourceDir"`, `"publicDir"` and `"cacheDir"` are read as `"sources"`, `"public"` and `"cache"`, and a
  `bootstrap.lua` next to lyn.json still runs. Each prints one line that names the new one, once per start:

  ```text
  /srv/my-app/lyn.json: "sourceDir" is now "sources", "publicDir" is now "public", "cacheDir" is now "cache"
  /srv/my-app/bootstrap.lua: the bootstrap is now app/boot.lua, named in lyn.json ("bootstrap": "app/boot.lua")
  ```

- `"ssr"` still means `"mpa"`.
- A folder without a lyn.json works too, with the defaults.

`lynlua new` only writes the standard layout.

## What `lynlua new` writes

Every preset writes the same base: `lyn.json` with every key above, `.env` with a random `APP_KEY` (readable by you
only), `.gitignore`, `app/boot.lua`, a test, and the folders above (empty ones get a `.gitkeep`).

| Preset | `ui/` | Other |
| --- | --- | --- |
| (default) | layout, home, `/login`, `/register`, `/dashboard`, `<Counter>` | a `users` table, sign-in, the `admin` gate |
| `--minimal` | layout, home, `<Counter>` | no database code (`database` still works) |
| `--api` | `ui/api/health.lynl`, `ui/api/items.lynl` | an `items` table |
| `--saas` | the default ones, `/projects`, `/settings` | `users` and `projects` tables: everybody sees and changes their own projects only |

The app's name comes from its folder: `lynlua new my-shop` names it "My Shop" in `lyn.json` and `.env`. The folder may
exist when it is empty, or has only `.git`, `.gitignore`, `README.md` and `LICENSE`; nothing in it is written over.

## Upgrading an existing project

Nothing has to change. To use the standard layout:

1. `mkdir -p app && git mv bootstrap.lua app/boot.lua`, and set `"bootstrap": "app/boot.lua"` (or leave the key out: that
   file is found by itself).
2. Rename the keys: `"sourceDir": "ui"` is `"sources": ["ui"]`, `"publicDir"` is `"public"`, `"cacheDir"` is `"cache"`.
3. Name the SQLite file the app uses in `"database"`, where it is now, or move it to `database/app.sqlite`; in
   `app/boot.lua` its path is `project.database_file`. When the bootstrap does nothing with the database but connect
   it, you can take that out: the key is enough.
4. Add the keys you want: `name`, `components`, `migrations`, `port`.

The examples in `examples/` were upgraded this way.
