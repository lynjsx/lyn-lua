-- Code scaffolders for projects (--minimal/--api/--saas), components, models, migrations, and CRUD pages.
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")
local Db = require("lyn.db.db")
local Schema = require("lyn.db.schema")

local M = {}

function M.parse_fields(spec)
  local out = {}
  if type(spec) ~= "string" or str.trim(spec) == "" then return out end
  for part in spec:gmatch("[^,]+") do
    local segs = str.split(str.trim(part), ":")
    local name = str.trim(segs[1] or "")
    if name ~= "" then
      out[#out + 1] = {
        name = name,
        type = str.trim(segs[2] or "string"):lower(),
        nullable = segs[3] == "nullable",
      }
    end
  end
  return out
end

-- Names end up in generated code: plain identifiers only.
local function is_identifier(s)
  return type(s) == "string" and #s <= 64 and s:match("^[A-Za-z_][A-Za-z0-9_]*$") ~= nil
end

-- Columns a generated page must not show or accept without the developer asking for them by name.
local function is_secret_column(name)
  local low = name:lower()
  for _, w in ipairs({ "password", "passwd", "secret", "token", "api_key", "apikey", "private_key" }) do
    if low:find(w, 1, true) then return true end
  end
  return false
end

function M.introspect_fields(table_name)
  if not Db.has_connection() or not Schema.has_table(table_name) then return {} end
  local cols = Schema.columns(table_name)
  local out = {}
  for _, c in ipairs(cols) do
    if c.name ~= "id" and c.name ~= "created_at" and c.name ~= "updated_at" and is_identifier(c.name)
      and not is_secret_column(c.name) then
      local t = (c.type or "TEXT"):upper()
      local lt = "string"
      if t:find("INT", 1, true) then lt = "int"
      elseif t:find("REAL", 1, true) or t:find("FLOAT", 1, true) or t:find("NUM", 1, true) then lt = "float"
      elseif t:find("BOOL", 1, true) then lt = "bool" end
      out[#out + 1] = { name = c.name, type = lt, nullable = c.nullable }
    end
  end
  return out
end

function M.generate_crud(project, opts)
  opts = opts or {}
  local raw_model = str.trim(opts.model or "")
  if raw_model == "" then
    return { ok = false, error = "Specify a model or table name" }
  end
  if not raw_model:match("^[A-Za-z][A-Za-z0-9_ -]*$") or #raw_model > 64 then
    return { ok = false, error = "Model names can only have letters, digits, spaces, - and _" }
  end
  local pascal = str.pascal_case(raw_model)
  local slug = str.slugify(raw_model)
  local tbl = str.snake_case(raw_model)
  if not Db.has_connection() or not Schema.has_table(tbl) then
    if Schema.has_table and Db.has_connection() and Schema.has_table(str.pluralize(tbl)) then
      tbl = str.pluralize(tbl)
    end
  end
  local fields = M.parse_fields(opts.fields or "")
  if #fields == 0 then
    fields = M.introspect_fields(tbl)
  end
  if #fields == 0 then
    fields = { { name = "name", type = "string", nullable = false } }
  end

  for _, f in ipairs(fields) do
    if not is_identifier(f.name) then
      return { ok = false, error = "Invalid field name: " .. str.log_safe(f.name, 80) }
    end
  end

  local auth_line = opts.auth and "-- @auth\n" or ""
  local col_names = { '"id"' }
  local field_inputs = {}
  local state_decls = {}
  local insert_pairs = {}
  local reset_lines = {}
  for _, f in ipairs(fields) do
    col_names[#col_names + 1] = '"' .. f.name .. '"'
    state_decls[#state_decls + 1] = string.format('  local f_%s = ""', f.name)
    insert_pairs[#insert_pairs + 1] = string.format('    %s = payload.%s', f.name, f.name)
    reset_lines[#reset_lines + 1] = string.format('    f_%s = ""', f.name)
    field_inputs[#field_inputs + 1] = string.format(
      '        <input placeholder="%s" value={f_%s} onInput={function(e) f_%s = e.target.value end} />',
      str.humanize(f.name), f.name, f.name
    )
  end

  local payload_kv = {}
  for _, f in ipairs(fields) do
    payload_kv[#payload_kv + 1] = string.format("%s = f_%s", f.name, f.name)
  end

  local code = table.concat({
    "-- Auto-generated CRUD page for " .. pascal
      .. (opts.auth and "" or "\n-- WARNING: without @auth, everyone can list, create and delete these rows. Add -- @auth(...) above each function."),
    "",
    auth_line .. "-- @route('GET', '/api/" .. slug .. "')",
    "function list_" .. tbl .. "()",
    '  return db("' .. tbl .. '"):select(' .. table.concat(col_names, ", ") .. '):order_by("id", "desc"):limit(200):get()',
    "end",
    "",
    auth_line .. "function create_" .. tbl .. "(payload)",
    '  local id = db("' .. tbl .. '"):insert_get_id({',
    table.concat(insert_pairs, ",\n"),
    "  })",
    '  return db("' .. tbl .. '"):find(id)',
    "end",
    "",
    auth_line .. "function delete_" .. tbl .. "(id)",
    '  db("' .. tbl .. '"):where("id", id):delete()',
    "  return { ok = true }",
    "end",
    "",
    auth_line .. "-- @route('/" .. slug .. "')",
    "function " .. pascal .. "CrudPage()",
    "  local items = list_" .. tbl .. "()",
    table.concat(state_decls, "\n"),
    "  local function onCreate()",
    "    local created = create_" .. tbl .. "({ " .. table.concat(payload_kv, ", ") .. " })",
    "    items = table_merge({ created }, items)",
    table.concat(reset_lines, "\n"),
    "  end",
    "  local function onDelete(id)",
    "    delete_" .. tbl .. "(id)",
    "    items = table_filter(items, function(r) return r.id ~= id end)",
    "  end",
    "  return (",
    '    <main class="crud-page">',
    "      <h1>" .. pascal .. " Manager</h1>",
    '      <div class="crud-form">',
    table.concat(field_inputs, "\n"),
    '        <button type="button" onClick={onCreate}>Add ' .. pascal .. "</button>",
    "      </div>",
    "      <table>",
    "        <thead><tr>" .. table.concat(str.map(col_names, function(c) return "<th>" .. c:gsub('"', '') .. "</th>" end), "") .. "<th></th></tr></thead>",
    "        <tbody>",
    "          {table_map(items, function(row)",
    '            return <tr key={row.id}>' .. table.concat(str.map(col_names, function(c) local k = c:gsub('"', ''); return "<td>{tostring(row." .. k .. ' or "")}</td>' end), "") .. '<td><button type="button" onClick={function() onDelete(row.id) end}>Delete</button></td></tr>',
    "          end)}",
    "        </tbody>",
    "      </table>",
    "    </main>",
    "  )",
    "end",
  }, "\n")

  local pages_dir = fs.join(project:source_dir(), "pages")
  local target_path = fs.join(pages_dir, pascal .. "Page.lynl")
  if fs.is_file(target_path) and not opts.force then
    return { ok = false, error = "File already exists: " .. target_path }
  end
  fs.mkdir_p(pages_dir)
  fs.write_atomic(target_path, code)
  return {
    ok = true,
    path = target_path,
    route = "/" .. slug,
    component = pascal .. "CrudPage",
    table = tbl,
  }
end

function M.make_component(project, name, force)
  local pascal = str.pascal_case(name)
  local p = fs.join(project:source_dir(), "components", pascal .. ".lynl")
  if fs.is_file(p) and not force then
    return { ok = false, error = "Component already exists: " .. p }
  end
  local code = string.format([[function %s(title)
  title = title or "%s"
  return (
    <section class="%s">
      <h2>{title}</h2>
    </section>
  )
end
]], pascal, pascal, str.slugify(pascal))
  fs.mkdir_p(fs.dirname(p))
  fs.write_atomic(p, code)
  return { ok = true, path = p, component = pascal }
end

function M.make_model(project, name, force)
  local pascal = str.pascal_case(name)
  local tbl = str.pluralize(str.snake_case(name))
  local p = fs.join(project.root, "app", "models", str.snake_case(name) .. ".lua")
  if fs.is_file(p) and not force then
    return { ok = false, error = "Model already exists: " .. p }
  end
  local code = string.format([[local Model = require("lyn.db.model")

local %s = Model.define({
  table = "%s",
  fillable = { "name" },
  casts = { id = "int" },
  timestamps = true,
})

return %s
]], pascal, tbl, pascal)
  fs.mkdir_p(fs.dirname(p))
  fs.write_atomic(p, code)
  return { ok = true, path = p, model = pascal, table = tbl }
end

function M.make_migration(project, name)
  local stamp = os.date("%Y%m%d_%H%M%S")
  local slug = str.snake_case(name or "migration")
  local dir = fs.join(project.root, "database", "migrations")
  local p = fs.join(dir, stamp .. "_" .. slug .. ".lua")
  local code = [[local Schema = require("lyn.db.schema")

return {
  up = function()
    -- Schema.create("items", function(t)
    --   t:id()
    --   t:string("name")
    --   t:timestamps()
    -- end)
  end,
  down = function()
    -- Schema.drop_if_exists("items")
  end,
}
]]
  fs.mkdir_p(dir)
  fs.write_atomic(p, code)
  return { ok = true, path = p }
end

-- The "Lyn: browser only" option of VS Code's Run and Debug view (docs/hot-reloading.md, "Debug in VS Code")
M.VSCODE = {
  ["launch.json"] = [[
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
]],
  ["tasks.json"] = [[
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
]],
  ["settings.json"] = [[
{
  "debug.allowBreakpointsEverywhere": true
}
]],
}

function M.scaffold_app(dir, opts)
  opts = opts or {}
  local preset = opts.preset or "default"
  fs.mkdir_p(fs.join(dir, "ui", "pages"))
  fs.mkdir_p(fs.join(dir, "public"))

  local app_name = fs.basename(dir)
  fs.write_atomic(fs.join(dir, "lyn.json"), string.format([[{
  "name": "%s",
  "sourceDir": "ui",
  "publicDir": "public",
  "cacheDir": ".lyn/cache",
  "navigation": "spa",
  "bootstrap": "bootstrap.lua"
}
]], app_name))

  -- H-34: keep secrets, databases and caches out of the app's git repo
  if not fs.exists(fs.join(dir, ".gitignore")) then
    fs.write_atomic(fs.join(dir, ".gitignore"), [[# Secrets
.env
.env.*
!.env.example
*.pem
*.key
*.p12
# Local databases, uploads and other runtime data
storage/
*.sqlite
*.sqlite-wal
*.sqlite-shm
*.db
*.db-*
# Lyn caches
.lyn/
.lyn-cache/
# Tooling
node_modules/
coverage/
*.log
.DS_Store
]])
  end

  for name, text in pairs(M.VSCODE) do
    local path = fs.join(dir, ".vscode", name)
    if not fs.exists(path) then
      fs.mkdir_p(fs.dirname(path))
      fs.write_atomic(path, text)
    end
  end

  fs.write_atomic(fs.join(dir, "bootstrap.lua"), [[local Lyn = require("lyn")
local fs = require("lyn.util.fs")

-- Lyn has loaded the project's .env before this runs (variables already set in the environment win).
return function(project)
  Lyn.Db.connect("sqlite:" .. fs.join(project.root, "storage", "app.sqlite"), { wal = true })
end
]])

  fs.write_atomic(fs.join(dir, "public", "style.css"), [[body { font-family: system-ui, sans-serif; max-width: 760px; margin: 40px auto; padding: 0 20px; color: #1e293b; }
button { background: #4f5b93; color: #fff; border: none; padding: 8px 14px; border-radius: 6px; cursor: pointer; }
]])

  if preset == "api" then
    fs.write_atomic(fs.join(dir, "ui", "api.lynl"), [[-- @route('GET', '/api/health')
function api_health()
  return { ok = true, service = "]] .. app_name .. [[", time = os.time() }
end
]])
  else
    fs.write_atomic(fs.join(dir, "ui", "pages", "index.lynl"), [[-- @route('/')
function HomePage()
  local count = 0
  return (
    <main>
      <h1>Welcome to ]] .. app_name .. [[</h1>
      <p>Powered by Lyn Lua (LuaJIT + JSX).</p>
      <button type="button" onClick={function() count = count + 1 end}>Clicked {count} times</button>
    </main>
  )
end
]])
  end

  -- `lynlua test` runs it
  fs.write_atomic(fs.join(dir, "tests", "test_app.lua"), preset == "api" and [[test("the API answers", function(t)
  t:get("/api/health"):assert_ok():assert_json({ ok = true })
end)
]] or [[test("the home page opens", function(t)
  t:get("/"):assert_ok():assert_see("Welcome")
end)
]])

  if preset == "saas" then
    fs.mkdir_p(fs.join(dir, "database", "migrations"))
    fs.write_atomic(fs.join(dir, "database", "migrations", "001_init.lua"), [[local Schema = require("lyn.db.schema")
return {
  up = function()
    Schema.create("users", function(t)
      t:id()
      t:string("name")
      t:string("email"):unique()
      t:string("password_hash")
      t:string("role"):default("member")
      t:timestamps()
    end, { if_not_exists = true })
  end,
  down = function() Schema.drop_if_exists("users") end,
}
]])
  end

  return { ok = true, dir = dir, preset = preset }
end

return M
