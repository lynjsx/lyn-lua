# UI Kit, Shareable Bundles & CRUD Scaffolding

Lyn Lua includes a built-in **UI Kit** (`lyn.ui.ui_kit`) of copy-into-your-project `.lynl` components, a shareable `lyn-ui/v1` JSON bundle format, a GitHub **Remote Component Registry** (`lyn.ui.remote_registry`), and a **CRUD Page Generator** (`./bin/lynlua make:crud`). Because components are copied as plain `.lynl` files directly into `ui/components/`, you own 100% of the code and can customize every class, column, and interaction.

## What You Will Learn

- The 4 built-in UI Kit components (`DataTable`, `Pagination`, `VirtualList`, `CrudPanel`) and their exact props.
- How to list, install, export, and share components with `ui:list`, `ui:add`, `ui:export`, and `ui:install`.
- How to look at, try and install components from GitHub repositories with Lyn Studio's Remote Library or `RemoteRegistry`.
- How to generate an instant SQLite-backed CRUD page with `./bin/lynlua make:crud`.

## Built-In UI Kit Catalog

Run `./bin/lynlua ui:list` to inspect the 4 components bundled with Lyn Lua:

```bash
./bin/lynlua ui:list --dir=my-app
```

```text
  DataTable      v1.0.0             — Sortable, searchable data table component with reactive filtering.
  Pagination     v1.0.0             — Accessible pagination bar with prev/next controls and page counters.
  VirtualList    v1.0.0             — Windowed virtual scrolling list for 10,000+ records with minimal DOM nodes.
  CrudPanel      v1.0.0             — Turnkey CRUD container with filter bar and responsive table.
```

Install any component into `ui/components/` with `ui:add`:

```bash
./bin/lynlua ui:add DataTable --dir=my-app
./bin/lynlua ui:add Pagination --dir=my-app
./bin/lynlua ui:add VirtualList --dir=my-app
./bin/lynlua ui:add CrudPanel --dir=my-app
```

Pass `--force` if you want to reset an already-installed component back to its default template.

---

## Using Each Built-In Component

### 1. `DataTable(rows, columns, title, emptyText)`

Provides live client-side search across all declared columns plus clickable column headers with ascending/descending sort toggles.

| Prop | Type | Default | Description |
| --- | --- | --- | --- |
| `rows` | list of tables | `{}` | Array of row records (ideally each with `id`). |
| `columns` | list of strings or `{ key, label }` tables | `{}` | Columns to display and search. |
| `title` | string | `""` | Optional heading rendered beside the search input. |
| `emptyText` | string | `"No records found."` | Message shown when 0 rows match. |

```lua
-- ui/pages/students.lynl
function StudentsPage()
  Page.title("Students — Directory")
  local rows = db("students"):order_by("name", "asc"):get()
  local columns = {
    { key = "id", label = "ID" },
    { key = "name", label = "Full Name" },
    { key = "major", label = "Major" },
    { key = "gpa", label = "GPA" },
  }

  return (
    <main>
      <DataTable
        rows={rows}
        columns={columns}
        title="Enrolled Students"
        emptyText="No students match your search."
      />
    </main>
  )
end
```

### 2. `Pagination(page, lastPage, total, onChange)`

Accessible pagination bar showing `Page X of Y (N total)` with automatically disabled `Prev` / `Next` buttons at boundaries. Pair it directly with `db(table):paginate(per_page, page)`!

```lua
-- ui/pages/orders.lynl
function fetch_orders_page(page_num)
  return db("orders"):order_by("id", "desc"):paginate(15, tonumber(page_num) or 1)
end

function OrdersPage()
  local paged = fetch_orders_page(1)

  local function goToPage(nextPage)
    paged = fetch_orders_page(nextPage)
  end

  return (
    <main>
      <h1>Orders</h1>
      <ul>
        {table_map(paged.items, function(o)
          return <li key={o.id}>Order #{o.id} — ${number_format(o.total, 2)}</li>
        end)}
      </ul>
      <Pagination
        page={paged.page}
        lastPage={paged.lastPage}
        total={paged.total}
        onChange={goToPage}
      />
    </main>
  )
end
```

### 3. `VirtualList(items, rowHeight, viewportHeight)`

Renders only the visible window of rows (plus a 4-row overscan buffer) using `onScroll` and `translateY` positioning, keeping the DOM silky smooth even for **10,000+ records**.

| Prop | Type | Default | Description |
| --- | --- | --- | --- |
| `items` | list of tables or strings | `{}` | Displays `item.label`, `item.title`, `item.name`, or `tostring(item)`. |
| `rowHeight` | number (px) | `40` | Fixed height of each row in pixels. |
| `viewportHeight` | number (px) | `400` | Scrollable container height in pixels. |

```lua
function AuditLogsPage()
  local logs = db("audit_logs"):order_by("id", "desc"):limit(10000):get()
  return (
    <main>
      <h1>Audit Stream ({#logs} events)</h1>
      <VirtualList items={logs} rowHeight={36} viewportHeight={520} />
    </main>
  )
end
```

### 4. `CrudPanel(title, rows, columns, emptyText)`

Turnkey CRUD container combining a header bar, filter input, empty-state fallback, and responsive data table.

```lua
<CrudPanel
  title="Inventory Items"
  rows={items}
  columns={{ "id", "sku", "name", "stock" }}
  emptyText="No inventory items recorded."
/>
```

---

## Exporting & Sharing `.lyn-ui.json` Component Bundles

Built a great modal, date picker, or alert card in your project? Export it into the portable `lyn-ui/v1` JSON schema to share across teams or courses:

```bash
./bin/lynlua ui:export ui/components/AlertBanner.lynl \
  --dir=my-app \
  --name=AlertBanner \
  --version=1.0.0 \
  --author="Ada Lovelace" \
  --description="Dismissible alert banner with tone variants" \
  > AlertBanner.lyn-ui.json
```

The exported JSON looks like:

```json
{
  "schema": "lyn-ui/v1",
  "name": "AlertBanner",
  "version": "1.0.0",
  "description": "Dismissible alert banner with tone variants",
  "author": "Ada Lovelace",
  "license": "MIT",
  "tags": ["lyn-ui"],
  "components": ["AlertBanner"],
  "source": "function AlertBanner(text, tone)\n..."
}
```

A component that uses others of your app names them under `requires`; the app it goes to must have those first. Any other Lyn Lua project can install that file in one command:

```bash
./bin/lynlua ui:install AlertBanner.lyn-ui.json --dir=other-app
```

## GitHub Remote Component Registry (`lyn.ui.remote_registry`)

Lyn Studio's **UI & Generator** tab (`/_lyn/studio`) has a **Remote Library** (`lyn.ui.remote_registry`; default repository `lynjsx/lua-component`, branch `main`):

- It lists the components of any public GitHub repository `owner/repo`: those in its `registry.json`, or, without one, every `.lynl` and `.lyn-ui.json` file, with demos, documentation and pictures in the folders `components/<Category>/<Name>/{component,demo,docs,faq,preview}/`.
- You can read a component's source and documentation, and run its demo, before you install it. A demo runs apart from your app, and its page has no access to Studio: see [below](#what-a-demo-can-do-on-your-computer).
- Every branch is resolved to a commit, and the file is taken from that commit, so what you looked at is what you get. `lyn-ui.lock.json` in the project's folder says which commit and which bytes (`sha256`) each installed component came from: commit it, and `RemoteRegistry.verify_lock(project)` tells you which files changed since.
- A component that doesn't compile in your app, has the name of a file or component you have, or is larger than 200,000 bytes isn't written.
- GitHub answers 60 questions an hour without a token. The list is kept for 5 minutes, and Studio says so when the limit is reached.

An installed component is code that runs on your server: read it first, and install only from repositories you trust. From Lua: `RemoteRegistry.install(project, { repo = "owner/repo", file = "components/Badge.lynl", commit = "<40 hex digits>" })`; it raises when something is wrong.

### What a Demo Can Do on Your Computer

A demo is a stranger's Lua code, and it runs on your computer when you click **Demo**: in a process of its own, for at most 10 seconds, 5 MB of output and 1 GB of memory, without your app's environment variables, its database or anything else the server has open. Two layers keep it in:

- Lua: it has the plain parts of the language (`string`, `table`, `math`, ...), but no `io`, `package`, `ffi` or bytecode, and of `os` only the clock. Code gets around such lists sooner or later, so
- the operating system refuses that process, whatever its code does: opening or changing any file, any connection, starting a program or a process, and signalling another. On macOS its sandbox does, on Linux with an x86-64 or ARM64 processor a filter of system calls (seccomp).

**Where there is neither, a demo isn't run**, and Studio says so: on Linux with another processor, and in containers that allow no such filter. What is left is a hole in the kernel or in macOS's sandbox itself.

The page of a demo is shown in a sandboxed frame with an origin of its own (`Content-Security-Policy: sandbox allow-scripts`), so its JavaScript can't call Studio or your app, but it can reach the web. Look at the **Source** of a component from a repository you don't know before you run its demo, and before you install it: an installed component is part of your app, with all that your app may do.

## Generating Full CRUD Pages (`make:crud`)

`make:crud` writes a page for a SQLite table: `ui/pages/<Plural>.lynl` with the server functions `list_<plural>`, `save_<singular>` (with `validate()`) and `delete_<singular>`, a searchable, sortable, paged table and a form for adding and changing rows. It is yours from then on.

```bash
# 1. For a table that exists, whatever its name (its columns are read from the database):
./bin/lynlua make:crud tasks --dir=my-app

# 2. Or with the fields you name, and the migration that makes the table:
./bin/lynlua make:crud Book --dir=my-app title:string author:string pages:int:nullable
./bin/lynlua migrate my-app
```

```text
Created CRUD page /path/to/my-app/ui/pages/Books.lynl (/books)
Created migration /path/to/my-app/database/migrations/2026_12_24_101500_create_books_table.lua
```

**Who may open it**: people who are signed in (`-- @auth` above the page and each of its functions). A page of the `users` table is for those whom the gate `admin` lets in. `--public` opens the page and its functions to everyone. The command says which it is, and the way in. An app without a page `/login` (`lynlua new --minimal`) needs one first, or `--public`.

Field types are `string`, `text`, `int`, `float`, `bool` and `email`; `:nullable` makes one optional. `--fields=title:string,pages:int` says the same as the words. `--virtual` shows a long list in a scrolling window instead of pages.

Rows are found by the table's primary key, whatever it is called; a key that the database doesn't make (`code TEXT PRIMARY KEY`) is typed in as the first field. A table without a primary key works too: its rows go by the number SQLite gives them. One that is `WITHOUT ROWID` needs a key of one column.

Whole numbers beyond 2^53, which neither Lua nor JavaScript has a number for, go to the browser as text (`exact()` in the page's query) and come back digit by digit, so Edit and Delete find the row they were clicked on. A save or a delete that changed no row, because the row is gone or a trigger keeps it, says so.

You can also trigger this exact generator visually from **Lyn Studio -> UI & Generator**!

## Common Mistakes & Troubleshooting

- **`Component already exists` when running `ui:add` or `ui:install`**: Lyn Lua protects your custom edits by default. Pass `--force` only if you want to overwrite the existing file in `ui/components/`.
- **`DataTable` shows blank cells**: Make sure every entry in `columns` matches the exact Lua table key on your rows (for example `{ key = "created_at", label = "Created" }`, not `"Created"` if the SQL column is `created_at`).
- **`VirtualList` looks squished or misaligned**: Ensure your CSS `.lyn-vlist-row` height and `box-sizing: border-box` match the `rowHeight` prop passed to `<VirtualList>`.

## Try It Yourself

Run `./bin/lynlua ui:add DataTable --dir=my-app`, inspect `my-app/ui/components/DataTable.lynl`, add a CSS class to highlight sorted column headers, and render `<DataTable>` on a page backed by SQLite rows.

## Next Steps

- Build JSON APIs and master all 27 validation rules in [JSON Endpoints & Validation](endpoints.md).
- Dive into SQLite FFI, migrations, and the ActiveRecord ORM in [Database, Migrations & ORM](database.md).
