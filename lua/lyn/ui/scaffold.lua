-- What `lynlua make`, `make:model`, `make:migration`, `make:crud` and Studio's CRUD generator write, in the folders
-- lyn.json names. (`lynlua new` is lyn.cli.new_app.)
local Db = require("lyn.db.db")
local Migrator = require("lyn.db.migrator")
local Schema = require("lyn.db.schema")
local SourceFile = require("lyn.compiler.source_file")
local Mask = require("lyn.dev.mask")
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}

local TEMPLATES = fs.join(fs.dirname((debug.getinfo(1, "S").source:gsub("^@", ""))), "templates")

local function fail(msg) error(msg, 0) end

-- { ok = true, ... } of what fn returns, or { ok = false, error }
local function result(fn, ...)
  local ok, res = pcall(fn, ...)
  if ok then
    res.ok = true
    return res
  end
  return { ok = false, error = tostring(res) }
end

-- Names end up in generated code: plain identifiers only.
local function is_identifier(s)
  return type(s) == "string" and #s <= 64 and s:match("^[A-Za-z_][A-Za-z0-9_]*$") ~= nil
end

local function write_file(path, code, force, what)
  if fs.is_symlink(path) then fail(path .. " is a symbolic link; not writing through it") end
  if not fs.mkdir_p(fs.dirname(path)) then fail("Cannot create " .. fs.dirname(path)) end
  local ok
  if force then ok = fs.write_atomic(path, code) else ok = fs.write_new_file(path, code) end
  if not ok then
    fail(fs.exists(path) and not force and what .. " already exists: " .. path or "Cannot write " .. path)
  end
end

-- ---------------------------------------------------------------------------------------------------------------
-- CRUD pages
-- ---------------------------------------------------------------------------------------------------------------

-- What a field's type means: its validate() rule
local FIELD_RULES = {
  string = "string", text = "string", int = "integer", integer = "integer", float = "numeric", number = "numeric",
  bool = "boolean", boolean = "boolean", email = "email",
}

-- "title:string,price:float,notes:text:nullable"
function M.parse_fields(spec)
  local out = {}
  for part in tostring(spec or ""):gmatch("[^,]+") do
    local bits = str.split(part, ":")
    local name = str.trim(bits[1])
    local kind = str.trim(bits[2] or "string"):lower()
    if name ~= "" and name ~= "id" then
      if not FIELD_RULES[kind] then
        local kinds = str.keys(FIELD_RULES)
        table.sort(kinds)
        fail("Unknown type '" .. str.log_safe(kind, 40) .. "' of the field " .. str.log_safe(name, 80) .. ". There are: " .. table.concat(kinds, ", "))
      end
      local last = str.trim(bits[3] or ""):lower()
      if #bits > 3 or (last ~= "" and last ~= "nullable" and last ~= "required") then
        fail("'" .. str.log_safe(str.trim(part), 100) .. "' ends in something else than :nullable")
      end
      out[#out + 1] = { name = name, type = kind, nullable = last == "nullable" }
    end
  end
  return out
end

-- What decides who may do what, which a form for everybody mustn't change
local RIGHTS = { role = true, roles = true, is_admin = true, is_staff = true, is_superuser = true, admin = true }

-- Columns a generated page must not show or accept without the developer asking for them by name: secrets, by the names
-- that Studio masks by, and rights.
local function is_kept_off(name)
  local low = name:lower()
  return Mask.is_secret_name(name) or RIGHTS[low] ~= nil or low:find("permissions?$") ~= nil
    or ("_" .. low .. "_"):find("_salt_", 1, true) ~= nil or ("_" .. low .. "_"):find("_otp_", 1, true) ~= nil
end

local SKIPPED = { created_at = true, updated_at = true, deleted_at = true }

-- What a page finds a row of this table by: its primary key, or the number SQLite gives each row. Returns { name,
-- given = whether the database makes it, not the visitor }.
local function key_of(tbl, columns)
  local keys, taken = {}, {}
  for _, c in ipairs(columns) do
    taken[c.name:lower()] = true
    if c.pk then keys[#keys + 1] = c end
  end
  -- (a table made WITHOUT ROWID has no such number)
  local numbered = false
  for _, name in ipairs({ "oid", "_rowid_", "rowid" }) do
    numbered = numbered or (not taken[name] and pcall(Db.select, "SELECT " .. name .. " FROM " .. Db.quote_identifier(tbl) .. " LIMIT 0"))
  end
  if #keys == 1 and is_identifier(keys[1].name) then
    return { name = keys[1].name, given = numbered and tostring(keys[1].type):upper() == "INTEGER" }
  end
  if numbered and not taken.rowid then return { name = "rowid", given = true } end
  fail("The table '" .. tbl .. "' has no key of one column, which a CRUD page finds its rows by")
end

-- The columns a form has: not the key the database makes, not the times, and none that is kept off
local function fields_of_columns(columns, hidden, key)
  local out = {}
  for _, c in ipairs(columns) do
    local made = SKIPPED[c.name] or (key.given and c.name == key.name)
    if not made and is_identifier(c.name) and not is_kept_off(c.name) and not hidden[c.name] then
      local t = tostring(c.type or ""):upper()
      local kind = "string"
      if t:find("INT", 1, true) then kind = "int"
      elseif t:find("REAL", 1, true) or t:find("FLO", 1, true) or t:find("DOU", 1, true) or t:find("NUM", 1, true)
        or t:find("DEC", 1, true) then kind = "float"
      elseif t:find("BOOL", 1, true) then kind = "bool" end
      out[#out + 1] = { name = c.name, type = kind, nullable = c.nullable }
    end
  end
  return out
end

local function studly(name)
  return (name:gsub("[^%w]+", " "):gsub("(%w)(%w*)", function(a, b) return a:upper() .. b end):gsub("%s+", ""))
end

local function singular_of(word)
  if word:find("[^aeiouAEIOU]ies$") then return word:sub(1, -4) .. "y" end
  if word:find("sses$") or word:find("shes$") or word:find("ches$") or word:find("xes$") or word:find("zes$") then
    return word:sub(1, -3)
  end
  local low = word:lower()
  if low:find("ss$") or low:find("us$") or low:find("is$") or low:find("news$") or low:find("series$") then return word end
  return (word:gsub("[sS]$", ""))
end

local function plural_of(word)
  local low = word:lower()
  if low:find("news$") or low:find("series$") then return word end
  return str.pluralize(word)
end

-- An ORM model of the app (app/models/invoice.lua), or nil
local function model_of(project, singular)
  local path = fs.join(project.root, "app", "models", str.snake_case(singular) .. ".lua")
  if not fs.is_file(path) then return nil end
  project:boot()
  local chunk = loadfile(path, "t")
  if not chunk then return nil end
  setfenv(chunk, require("lyn.runtime.helpers").script_scope())
  local ok, model = pcall(chunk)
  return ok and type(model) == "table" and model._table and model or nil
end

-- What one row and several are called, the table, its fields and its key. A table that is there is used as it is.
local function introspect(project, given, fields)
  local tables = {}
  if Db.has_connection() then
    for _, name in ipairs(Schema.tables()) do tables[name] = true end
  end
  local singular, plural, tbl, model
  if tables[given] then
    tbl, plural = given, studly(given)
    singular = singular_of(plural)
  else
    singular = studly(given)
    plural = plural_of(singular)
    model = model_of(project, singular)
    tbl = model and model._table or str.snake_case(plural)
    -- "Person" with a table called person, not persons
    if not model and not tables[tbl] and tables[str.snake_case(singular)] then tbl = str.snake_case(singular) end
  end
  if not singular:find("^%a") or #singular > 64 then fail("Invalid model name: '" .. str.log_safe(given, 100) .. "'") end
  if not is_identifier(tbl) then
    fail("The generator can't write a page for the table '" .. str.log_safe(tbl, 100)
      .. "': its name may only have letters, digits and underscores")
  end

  local columns = tables[tbl] and Schema.columns(tbl) or {}
  local key = #columns > 0 and key_of(tbl, columns) or { name = "id", given = true }
  local asked = #fields > 0
  if #fields == 0 and model then
    local hidden = {}
    for _, name in ipairs(model._hidden) do hidden[name] = true end
    for _, name in ipairs(model._fillable) do
      if not hidden[name] and is_identifier(name) and not is_kept_off(name) then
        local kind = tostring(model._casts[name] or "string"):lower()
        fields[#fields + 1] = { name = name, type = FIELD_RULES[kind] and kind or "string", nullable = false }
      end
    end
    if #fields == 0 then fields = fields_of_columns(columns, hidden, key) end
  elseif #fields == 0 then
    fields = fields_of_columns(columns, {}, key)
  end
  local needed, kept_off = {}, {}
  if not asked then
    for _, c in ipairs(columns) do
      if is_kept_off(c.name) then
        kept_off[#kept_off + 1] = str.log_safe(c.name, 64)
        if not c.nullable and c.default == nil then needed[#needed + 1] = str.log_safe(c.name, 64) end
      end
    end
  end
  if #fields == 0 and #kept_off > 0 then
    fail("The columns of '" .. tbl .. "' hold secrets or rights by their names (" .. table.concat(kept_off, ", ")
      .. "): name the ones the page shows in the fields")
  end
  if #fields == 0 then
    fields = { { name = "name", type = "string", nullable = false }, { name = "status", type = "string", nullable = true } }
  end
  -- A key the database doesn't make is typed in, as the first field
  local has_key = false
  for _, f in ipairs(fields) do has_key = has_key or f.name == key.name end
  if not has_key and not key.given and is_kept_off(key.name) then
    fail("The key of '" .. tbl .. "', " .. key.name .. ", looks like a secret: name it in the fields if the page may show it")
  end
  if not has_key and not key.given then table.insert(fields, 1, { name = key.name, type = "string", nullable = false }) end
  return singular, plural, tbl, fields, key, needed, tables[tbl] ~= nil
end

-- Who may open a generated page and call its functions: "public" (everybody), "admin" (whom the gate admin lets in) or
-- "user" (everybody who is signed in). A page of the accounts is for admins.
local function access_of(tbl, opts)
  if opts.public then return "public" end
  local accounts = tostring(require("lyn.auth.auth").config().table or "users"):lower()
  return (tbl:lower() == "users" or tbl:lower() == accounts) and "admin" or "user"
end
local GUARDS = { public = "", user = "-- @auth\n", admin = "-- @auth('admin')\n" }

local COLUMN_TYPES = { text = "text", int = "integer", integer = "integer", float = "float", number = "float", bool = "boolean", boolean = "boolean" }

-- The migration that makes this table
local function table_migration(tbl, fields)
  local columns = {}
  for i, f in ipairs(fields) do
    columns[i] = string.format('      t:%s("%s")%s', COLUMN_TYPES[f.type] or "string", f.name, f.nullable and ":nullable()" or "")
  end
  return string.format([[
local Schema = require("lyn.db.schema")

return {
  up = function()
    Schema.create("%s", function(t)
      t:id()
%s
      t:timestamps()
    end)
  end,
  down = function()
    Schema.drop_if_exists("%s")
  end,
}
]], tbl, table.concat(columns, "\n"), tbl)
end

-- The migration that makes this table and hasn't run (the table isn't there), or nil
local function waiting_migration(project, tbl)
  local wanted = { ["create_" .. tbl] = true, ["create_" .. tbl .. "_table"] = true }
  for _, name in ipairs(Migrator.new(project.migrations_dir):discover_files()) do
    if wanted[(name:gsub("%.%w+$", ""):gsub("^[%d_]+", ""))] then return name end
  end
  return nil
end

local function template(name) return assert(fs.read_file(fs.join(TEMPLATES, name))) end

local function fill(text, values)
  return (text:gsub("@{([%w_]+)}", values))
end

local function lua_list(names)
  return table.concat(str.map(names, function(n) return '"' .. n .. '"' end), ", ")
end

-- row.name, or row["end"]: a column can have the name of a word of Lua
local function index(name)
  return loadstring("local " .. name) and "." .. name or '["' .. name .. '"]'
end

local function page_source(singular, plural, tbl, fields, key, needed, opts)
  local names, rules, columns, converted = {}, {}, {}, {}
  for i, f in ipairs(fields) do
    names[i] = f.name
    local rule, clean = FIELD_RULES[f.type], "clean" .. index(f.name)
    rules[i] = string.format('    ["%s"] = "%s|%s",', f.name, f.nullable and f.name ~= key.name and "nullable" or "required", rule)
    columns[i] = string.format('    { key = "%s", label = "%s", hint = "%s" },', f.name, str.humanize(f.name),
      rule == "boolean" and "true or false" or (rule == "integer" or rule == "numeric") and "a number" or "")
    if rule == "boolean" then
      converted[#converted + 1] = ('  if @ ~= nil then @ = str_contains("1 true on yes", tostring(@):lower()) and 1 or 0 end'):gsub("@", clean)
    elseif f.nullable and rule ~= "string" then
      converted[#converted + 1] = ('  if @ == "" then @ = json_decode("null") end'):gsub("@", clean)
    end
  end
  local with_key = key.given and { key.name, unpack(names) } or names
  local values = {
    singular = str.snake_case(singular), plural = str.snake_case(plural), Singular = singular, Plural = plural,
    component = plural .. "Page", table = tbl, per_page = opts.virtual and "500" or "15",
    guard = GUARDS[opts.access],
    warning = opts.access ~= "public" and "-- Generated by make:crud. It is yours from here on.\n"
      or "-- Generated by make:crud. WARNING: without -- @auth above each function, everyone can read, change and delete\n"
        .. "-- these rows.\n",
    key = key.name, sortable = lua_list(with_key), searched = lua_list(names), selected = lua_list(with_key),
    row_key = "row" .. index(key.name), beside = key.given and "2" or "1",
    rules = table.concat(rules, "\n"), columns = table.concat(columns, "\n"), converted = table.concat(converted, "\n"),
    needed = #needed == 0 and "" or "  -- The table wants these in a new row too, and the page leaves them out. Set them here: "
      .. table.concat(needed, ", ") .. "\n",
    virtual_state = opts.virtual and "  local top = state(0)\n" or "",
  }
  -- (a key that is typed in is among the columns already)
  local body = template(opts.virtual and "crud-virtual.lynl" or "crud-table.lynl")
    :gsub("([^\n]*)@{made_key}([^\n]*\n)", key.given and "%1%2" or "")
  values.body = fill(body, values):gsub("\n$", "")
  return fill(template("crud.lynl"), values)
end

-- Writes a page that lists, searches, sorts, adds, edits and deletes the rows of a table. opts: model (a table, an ORM
-- model of app/models, or a new thing's name), fields ("title:string,price:float"), virtual, public (open to everybody;
-- else it is for people who are signed in, and for admins when it shows the accounts), force. A table that isn't there
-- gets a migration. A page that the app doesn't compile with is not kept.
-- The longest name of a table or column, and the most fields of a page (each is in it dozens of times)
M.MAX_NAME, M.MAX_FIELDS = 128, 200

function M.generate_crud(project, opts)
  opts = opts or {}
  return result(function()
    local given = str.trim(type(opts.model) == "string" and opts.model or "")
    if given == "" then fail("Specify a model or table name") end
    if #given > M.MAX_NAME then fail("A name is " .. #given .. " characters long: " .. M.MAX_NAME .. " is the most") end
    if opts.public and opts.auth then fail("--public lets everybody in and --auth doesn't: take one of them") end
    local singular, plural, tbl, fields, key, needed, there = introspect(project, given, M.parse_fields(opts.fields))
    if #fields > M.MAX_FIELDS then fail("A page for " .. #fields .. " fields: " .. M.MAX_FIELDS .. " is the most") end
    local seen = {}
    for _, f in ipairs(fields) do
      if #f.name > M.MAX_NAME then fail("A name is " .. #f.name .. " characters long: " .. M.MAX_NAME .. " is the most") end
      if not is_identifier(f.name) then fail("Invalid field name: " .. str.log_safe(f.name, 80)) end
      if seen[f.name] then fail("The field '" .. f.name .. "' is there twice") end
      seen[f.name] = true
    end
    if not project.pages_dir then fail('This app has no pages folder ("pages": false in lyn.json)') end
    -- A file of one of these names is not a page of its own
    local file = (plural == "Layout" or plural == "NotFound" or plural == "Index") and plural .. "Page" or plural
    local path = SourceFile.target(project.pages_dir, file, project.extension)
    if fs.lstat(path) and not opts.force then fail("CRUD page already exists: " .. path .. " (pass --force to overwrite)") end
    local waiting = not there and waiting_migration(project, tbl)
    if waiting and not (opts.force and fs.read_file(fs.join(project.migrations_dir, waiting)) == table_migration(tbl, fields)) then
      fail(project:display(project.migrations_dir) .. "/" .. waiting .. " makes the table " .. tbl
        .. " and hasn't run: `lynlua migrate` first, then make the page without fields")
    end
    local access = access_of(tbl, opts)
    project:add_file(path, page_source(singular, plural, tbl, fields, key, needed, { virtual = opts.virtual, access = access }),
      { overwrite = opts.force == true, what = "CRUD page" })
    local migration
    if not there and not waiting then
      migration = Migrator.new_file(project.migrations_dir, "create_" .. tbl .. "_table")
      local ok, err = pcall(write_file, migration, table_migration(tbl, fields), false, "Migration")
      if not ok then
        if not opts.force then fs.remove(path) end -- (a page for a table that nothing makes)
        project:refresh()
        error(err, 0)
      end
    end
    local component = project:module_prefix_for(path) .. "." .. plural .. "Page"
    local route = project:routes():for_component(component)
    return {
      path = path, component = component, table = tbl, route = route and route.path or nil,
      mode = opts.virtual and "VirtualList" or "Paginated DataTable", fields = fields,
      migration = migration, access = access,
    }
  end)
end

-- ---------------------------------------------------------------------------------------------------------------
-- Components, models, migrations
-- ---------------------------------------------------------------------------------------------------------------

-- The folder in `parent` that `name` means: one that is there, whatever its case, or a new one
local function folder_in(parent, name)
  for _, entry in ipairs(fs.is_dir(parent) and fs.list_dir(parent) or {}) do
    if entry:lower() == name:lower() and fs.is_dir(fs.join(parent, entry)) then return fs.join(parent, entry) end
  end
  return fs.join(parent, name)
end

-- name: "NoteCard", or in folders of the components folder ("cart/LineItem"); "pages/..." is in the pages folder
function M.make_component(project, name, force)
  return result(function()
    local parts = {}
    for part in tostring(name or ""):gmatch("[^/\\]+") do parts[#parts + 1] = part end
    local component = str.pascal_case(table.remove(parts) or "")
    if not component:find("^%a[%w_]*$") then fail("Give the component a name with letters and digits, for example cart/LineItem") end
    local dir = project.components_dir
    local top = parts[1] and parts[1]:lower()
    if top == "components" or (top == "pages" and project.pages_dir) then
      if top == "pages" then dir = project.pages_dir end
      table.remove(parts, 1)
    end
    for _, part in ipairs(parts) do
      if not part:find("^[%w_-]+$") then fail("'" .. str.log_safe(part, 80) .. "' is not a valid name: use letters, digits and underscores") end
      dir = folder_in(dir, part)
    end
    local path = SourceFile.target(dir, component, project.extension)
    write_file(path, string.format([[
function %s(title)
  title = title or "%s"
  return (
    <section class="%s">
      <h2>{title}</h2>
    </section>
  )
end
]], component, component, (str.snake_case(component):gsub("_", "-"))), force == true, "Component")
    return { path = path, component = component }
  end)
end

-- A page of its own: "Prices" is ui/pages/Prices.lynl, at /prices
function M.make_page(project, name, force)
  return result(function()
    local page = str.pascal_case(name or "")
    if not is_identifier(page) or not page:find("^%a") then
      fail("Give the page a name with letters and digits, for example Prices")
    end
    if not project.pages_dir then fail('This app has no pages folder ("pages": false in lyn.json)') end
    local path = SourceFile.target(project.pages_dir, page, project.extension)
    local title = str.humanize(str.snake_case(page))
    project:add_file(path, string.format([[
function %sPage()
  Page.title("%s")
  return (
    <main>
      <h1>%s</h1>
    </main>
  )
end
]], page, title, title), { overwrite = force == true, what = "Page" })
    local route = project:routes():for_component(project:module_prefix_for(path) .. "." .. page .. "Page")
    return { path = path, route = route and route.path or nil }
  end)
end

function M.make_model(project, name, force)
  return result(function()
    local model = str.pascal_case(name)
    if not is_identifier(model) then fail("Invalid model name: '" .. str.log_safe(name, 100) .. "'") end
    local tbl = str.pluralize(str.snake_case(model))
    local path = fs.join(project.root, "app", "models", str.snake_case(model) .. ".lua")
    write_file(path, string.format([[
local Model = require("lyn.db.model")

return Model.define("%s", {
  table = "%s",
  -- The columns create(), fill() and update() may set from a form: list what a visitor may send, nothing else gets in
  fillable = { "name" },
  -- Columns left out of JSON, such as password_hash
  hidden = {},
  casts = { id = "int" },
})
]], model, tbl), force == true, "Model")
    return { path = path, model = model, table = tbl }
  end)
end

function M.make_migration(project, name)
  return result(function()
    local slug = str.snake_case(tostring(name or ""):gsub("[^%w]+", "_"))
    if slug == "" then fail("Invalid migration name: '" .. str.log_safe(name, 100) .. "'") end
    local path = Migrator.new_file(project.migrations_dir, slug)
    -- add_status_to_books: a column of a table that is there
    local column, books = slug:match("^add_(.+)_to_(.+)$")
    if column then
      books = books:gsub("_table$", "")
      write_file(path, string.format([[
local Db = require("lyn.db.db")

return {
  up = function()
    Db.statement("ALTER TABLE %s ADD COLUMN %s TEXT")
  end,
  down = function()
    Db.statement("ALTER TABLE %s DROP COLUMN %s")
  end,
}
]], books, column, books, column), false, "Migration")
      return { path = path, table = books }
    end
    local tbl = slug:gsub("^create_", ""):gsub("^drop_", ""):gsub("_table$", "")
    if tbl == "" then tbl = "items" end
    write_file(path, table_migration(tbl, {}):gsub("t:id%(%)\n\n", "t:id()\n"), false, "Migration")
    return { path = path, table = tbl }
  end)
end

-- (its name before it had a module of its own)
function M.scaffold_app(dir, opts)
  return require("lyn.cli.new_app").create(dir, opts)
end

return M
