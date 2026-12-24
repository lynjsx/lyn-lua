-- The UI kit: components that are copied into a project (lynlua ui:list, ui:add), and portable .lyn-ui.json bundles
-- made from a project's own (ui:export, ui:install). A component is copied, not required: the project owns it from
-- then on.
local SourceFile = require("lyn.compiler.source_file")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}

M.SCHEMA = "lyn-ui/v1"

local CATALOG = {
  { name = "DataTable", category = "Data", tags = { "table", "data", "search", "sort" },
    description = "Sortable, searchable data table component with reactive filtering." },
  { name = "Pagination", category = "Navigation", tags = { "pagination", "navigation", "list" },
    description = "Accessible pagination bar with prev/next controls and page counters." },
  { name = "VirtualList", category = "Data", tags = { "virtual", "performance", "list" },
    description = "Windowed virtual scrolling list for 10,000+ records with minimal DOM nodes." },
  { name = "CrudPanel", category = "CRUD", tags = { "crud", "admin", "panel" },
    description = "Turnkey CRUD container with filter bar and responsive table." },
}

local KIT_DIR = fs.join(fs.dirname((debug.getinfo(1, "S").source:gsub("^@", ""))), "components")

-- { ok = true, ... } of what fn returns, or { ok = false, error }
local function result(fn, ...)
  local ok, res = pcall(fn, ...)
  if ok then
    res.ok = true
    return res
  end
  return { ok = false, error = tostring(res) }
end

-- The folder components are installed into, and the module it is ("ui.components")
function M.target(project)
  local dir = project.components_dir
  return dir, (project:display(dir):gsub("[/\\]+", "."))
end

-- Whether the components folder has this component, with either extension
function M.is_there(dir, name) return fs.is_file(SourceFile.target(dir, name)) end

function M.catalog(project)
  local dir = project and M.target(project)
  local out = json.array({})
  for i, item in ipairs(CATALOG) do
    out[i] = {
      name = item.name, version = "1.0.0", category = item.category, description = item.description,
      tags = json.array({ unpack(item.tags) }), installed = dir ~= nil and M.is_there(dir, item.name),
    }
  end
  return out
end

function M.find(name)
  local low = tostring(name or ""):lower()
  for _, item in ipairs(CATALOG) do
    if item.name:lower() == low then return item end
  end
  return nil
end

-- The name of a component's file: letters, digits and _, with a capital first. nil when nothing usable is left
-- or it is a path.
function M.component_name(name)
  name = tostring(name or "")
  if name:find("[/\\]") or name:find("..", 1, true) then return nil end
  local clean = name:gsub("[^A-Za-z0-9_]", "")
  if not clean:find("^%a") then return nil end
  return clean:sub(1, 1):upper() .. clean:sub(2)
end

-- The most bytes a component to install may have: compiling takes many times the memory. (The bundled ones have a few
-- thousand.)
M.MAX_SOURCE = 200000

local function write(project, name, source, force, requires)
  local file = M.component_name(name) or error("Invalid component name: '" .. str.log_safe(name, 100) .. "'", 0)
  if #source > M.MAX_SOURCE then
    error(str.log_safe(file, 100) .. " is larger than 200,000 bytes, the most a component to install may have", 0)
  end
  local dir, namespace = M.target(project)
  local path = SourceFile.target(dir, file, project.extension)
  project:refresh()
  local have, missing = {}, {}
  for _, c in pairs(project:components()) do have[c.name] = true end
  for _, need in ipairs(type(requires) == "table" and requires or {}) do
    if type(need) == "string" and not have[need] then missing[#missing + 1] = str.log_safe(need, 100) end
  end
  if #missing > 0 then
    error(file .. " needs " .. table.concat(missing, ", ") .. ", which this project doesn't have: install that first", 0)
  end
  project:add_file(path, source, { overwrite = force == true, what = "Component" })
  return { name = file, path = path, namespace = namespace }
end

-- Puts a component's source into the project's components folder: { ok, name, path, namespace } or { ok = false,
-- error }. A component that doesn't compile there, or has a name the app already uses, is refused.
function M.write(project, name, source, force, requires)
  return result(write, project, name, source, force, requires)
end

function M.add(project, name, force)
  return result(function()
    local item = M.find(name)
    if not item then
      local names = str.map(CATALOG, function(c) return c.name end)
      error("Unknown UI component '" .. str.log_safe(name, 100) .. "'. Available: " .. table.concat(names, ", "), 0)
    end
    return write(project, item.name, assert(fs.read_file(fs.join(KIT_DIR, item.name .. ".lynl"))), force)
  end)
end

-- The source file of the project a path (from its root, or absolute) names, or nil: nothing else is ever exported
function M.source_file(project, file_path)
  if type(file_path) ~= "string" or file_path:find("%z") then return nil end
  local path = fs.realpath(str.starts_with(file_path, "/") and file_path or fs.join(project.root, file_path))
  for _, abs in ipairs(path and project:files() or {}) do
    if fs.realpath(abs) == path then return abs end
  end
  return nil
end

-- Packs a source file of the project: { ok, bundle }. The bundle names, under "requires", the app's other components
-- it uses. opts: name, version, author, description, license, tags.
function M.export_bundle(project, file_path, opts)
  opts = opts or {}
  local function field(key, default)
    local v = opts[key]
    return type(v) == "string" and v ~= "" and v or default
  end
  return result(function()
    project:refresh()
    local path = M.source_file(project, file_path)
    local source = path and fs.read_file(path)
    if not source then
      error("Only ." .. table.concat(SourceFile.EXTENSIONS, " and .") .. " files inside configured project sources can be exported: "
        .. str.log_safe(tostring(file_path or ""), 300), 0)
    end
    project:compile_source(path, source)
    local here, requires, names = project:display(path), json.array({}), json.array({})
    local by_id = {}
    local components = project:graph().components
    for _, c in ipairs(components) do by_id[c.id] = c end
    for _, c in ipairs(components) do
      if c.file == here then
        names[#names + 1] = c.name
        for _, use in ipairs(c.renders) do
          local other = by_id[use.component]
          if other and other.file ~= here and not str.contains_value(requires, other.name) then
            requires[#requires + 1] = other.name
          end
        end
      end
    end
    if #names == 0 then error("No Lyn components found in " .. here, 0) end
    local name = field("name", SourceFile.name(path))
    name = M.component_name(name) or error("Invalid component name: '" .. str.log_safe(name, 100) .. "'", 0)
    return { bundle = {
      schema = M.SCHEMA, name = name, version = field("version", "1.0.0"),
      description = field("description", "Shareable Lyn UI component (" .. name .. ")"), author = field("author", ""),
      license = field("license", "MIT"), tags = json.array(type(opts.tags) == "table" and opts.tags or { "lyn-ui" }),
      components = names, source = source, requires = #requires > 0 and requires or nil,
    } }
  end)
end

-- Installs a bundle (its JSON, or the decoded table).
function M.install_bundle(project, bundle, force)
  return result(function()
    if type(bundle) == "string" then
      local decoded, err = json.decode(bundle)
      if err then error("Invalid .lyn-ui.json bundle: " .. tostring(err), 0) end
      bundle = decoded
    end
    if type(bundle) ~= "table" or bundle.schema ~= M.SCHEMA then
      error("Unsupported UI bundle schema (expected " .. M.SCHEMA .. ")", 0)
    end
    for _, key in ipairs({ "name", "source" }) do
      if bundle[key] ~= nil and type(bundle[key]) ~= "string" then
        error("The UI bundle's \"" .. key .. "\" must be text", 0)
      end
    end
    if (bundle.source or "") == "" then error("UI bundle is missing component source", 0) end
    if bundle.language ~= nil and bundle.language ~= "lua" then
      error("This UI bundle is for another language: " .. str.log_safe(bundle.language, 50), 0)
    end
    return write(project, bundle.name, bundle.source, force, bundle.requires)
  end)
end

return M
