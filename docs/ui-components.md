# UI Kit, Shareable Bundles & CRUD Scaffolding

Lyn Lua includes a built-in **UI Kit** (`lyn.ui.ui_kit`) of copy-into-your-project `.lynl` components, a shareable `lyn-ui/v1` JSON bundle format, a GitHub **Remote Component Registry** (`lyn.ui.remote_registry`), and a **CRUD Page Generator** (`./bin/lynlua make:crud`). Because components are copied as plain `.lynl` files directly into `ui/components/`, you own 100% of the code and can customize every class, column, and interaction.

## What You Will Learn

- The 4 built-in UI Kit components (`DataTable`, `Pagination`, `VirtualList`, `CrudPanel`) and their exact props.
- How to list, install, export, and share components with `ui:list`, `ui:add`, `ui:export`, and `ui:install`.
- How to install community components from GitHub repositories via Lyn Studio's Online Component Explorer or `RemoteRegistry`.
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
  "language": "lua",
  "name": "AlertBanner",
  "version": "1.0.0",
  "author": "Ada Lovelace",
  "description": "Dismissible alert banner with tone variants",
  "file": "AlertBanner.lynl",
  "source": "function AlertBanner(text, tone)\n..."
}
```

Any other Lyn Lua project can install that file in one command:

```bash
./bin/lynlua ui:install AlertBanner.lyn-ui.json --dir=other-app
```

## GitHub Remote Component Registry (`lyn.ui.remote_registry`)

Lyn Studio's **UI & Generator** tab (`/_lyn/studio`) includes an **Online Component Explorer** powered by `lyn.ui.remote_registry` (default repository `lynjsx/lua-component`, branch `main`). It lets you:
- Browse categorized components from any GitHub `owner/repo` hosting a `registry.json`.
- Preview component source code, documentation markdown, and demo snippets before installing.
- Pin installs to a specific commit SHA for reproducible builds. An installed component is code that runs on your server: read it first, and install only from repositories you trust.
- Path-validate repository names, git refs, and file paths to block path traversal (`..`).

## Generating Full CRUD Pages (`make:crud`)

When you already have a SQLite table (or want to prototype one quickly), `make:crud` generates a complete page in `ui/pages/<Model>Page.lynl` with server RPCs (`list_<table>`, `create_<table>`, `delete_<table>`), typed form inputs, and a live table:

```bash
# 1. Introspect columns automatically from an existing SQLite table `tasks`:
./bin/lynlua make:crud Task --dir=my-app

# 2. Or specify explicit fields and require authentication (`-- @auth`):
./bin/lynlua make:crud Book --dir=my-app --fields="title:string,author:string,pages:int" --auth
```

```text
Created CRUD page /path/to/my-app/ui/pages/BookPage.lynl (/book)
```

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
