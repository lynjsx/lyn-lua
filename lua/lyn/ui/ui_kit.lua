-- Shareable UI Kit catalog, installer, and .lyn-ui.json bundle export/import.
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}

local CATALOG = {
  {
    name = "DataTable",
    version = "1.0.0",
    description = "Sortable, searchable data table component with reactive filtering.",
    tags = { "table", "data", "search", "sort" },
    file = "DataTable.lynlua",
  },
  {
    name = "Pagination",
    version = "1.0.0",
    description = "Accessible pagination bar with prev/next controls and page counters.",
    tags = { "pagination", "navigation", "list" },
    file = "Pagination.lynlua",
  },
  {
    name = "VirtualList",
    version = "1.0.0",
    description = "Windowed virtual scrolling list for 10,000+ records with minimal DOM nodes.",
    tags = { "virtual", "performance", "list" },
    file = "VirtualList.lynlua",
  },
  {
    name = "CrudPanel",
    version = "1.0.0",
    description = "Turnkey CRUD container with filter bar and responsive table.",
    tags = { "crud", "admin", "panel" },
    file = "CrudPanel.lynlua",
  },
}

local function kit_dir()
  local info = debug.getinfo(1, "S")
  local src = info and info.source or ""
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return fs.join(fs.dirname(path), "components")
end

function M.catalog(project)
  local comp_dir = project and fs.join(project:source_dir(), "components") or nil
  local out = {}
  for _, item in ipairs(CATALOG) do
    local installed = comp_dir ~= nil and fs.is_file(fs.join(comp_dir, item.file))
    out[#out + 1] = {
      name = item.name,
      version = item.version,
      description = item.description,
      tags = item.tags,
      file = item.file,
      installed = installed,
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

function M.add(project, name, force)
  local item = M.find(name)
  if not item then
    return { ok = false, error = "Unknown UI Kit component: " .. tostring(name) }
  end
  local src_path = fs.join(kit_dir(), item.file)
  local content = fs.read_file(src_path)
  if not content then
    return { ok = false, error = "Component template missing: " .. src_path }
  end
  local target_dir = fs.join(project:source_dir(), "components")
  local target_path = fs.join(target_dir, item.file)
  if fs.is_file(target_path) and not force then
    return { ok = false, error = "Component already exists at " .. target_path .. " (pass force=true to overwrite)" }
  end
  fs.mkdir_p(target_dir)
  fs.write_atomic(target_path, content)
  return {
    ok = true,
    name = item.name,
    path = target_path,
    namespace = "ui.components",
  }
end

function M.export_bundle(project, file_path, opts)
  opts = opts or {}
  local full = file_path
  if not str.starts_with(full, "/") then
    full = fs.join(project.root, file_path)
  end
  local real_root = fs.realpath(project.root) or project.root
  local real_file = fs.realpath(full)
  if not real_file or not str.starts_with(real_file, real_root .. "/") or not fs.is_file(real_file) then
    return { ok = false, error = "File not found inside project: " .. tostring(file_path) }
  end
  local source = fs.read_file(real_file)
  local base = fs.basename(real_file):gsub("%.lynlua$", "")
  local bundle = {
    schema = "lyn-ui/v1",
    language = "lua",
    name = (opts.name and opts.name ~= "") and opts.name or base,
    version = (opts.version and opts.version ~= "") and opts.version or "1.0.0",
    author = opts.author or "",
    description = opts.description or "",
    file = fs.basename(real_file),
    source = source,
  }
  return { ok = true, bundle = bundle }
end

function M.install_bundle(project, bundle_or_json, force)
  local bundle = bundle_or_json
  if type(bundle) == "string" then
    local dec, err = json.decode(bundle)
    if err or type(dec) ~= "table" then
      return { ok = false, error = "Invalid JSON bundle: " .. tostring(err) }
    end
    bundle = dec
  end
  if type(bundle) ~= "table" or bundle.schema ~= "lyn-ui/v1" or type(bundle.source) ~= "string" then
    return { ok = false, error = "Bundle must have schema 'lyn-ui/v1' and a string 'source'" }
  end
  local name = tostring(bundle.name or "Component"):gsub("[^A-Za-z0-9_]", "")
  if name == "" then name = "Component" end
  local target_dir = fs.join(project:source_dir(), "components")
  local target_path = fs.join(target_dir, name .. ".lynlua")
  if fs.is_file(target_path) and not force then
    return { ok = false, error = "Component already exists at " .. target_path }
  end
  fs.mkdir_p(target_dir)
  fs.write_atomic(target_path, bundle.source)
  return {
    ok = true,
    name = name,
    path = target_path,
    namespace = "ui.components",
  }
end

return M
