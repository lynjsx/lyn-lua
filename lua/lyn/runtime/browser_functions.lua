-- Tree-shaker for browser Lua built-in functions (reads runtime/dist/lua.json).
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

local M = {}

local cached_bundle = nil
local cached_dir = nil

local function default_dist_dir()
  -- Resolve relative to this Lua file: lua/lyn/runtime/browser_functions.lua -> runtime/dist
  local info = debug.getinfo(1, "S")
  local src = info and info.source or ""
  if src:sub(1, 1) == "@" then
    local file = src:sub(2)
    local root = fs.dirname(fs.dirname(fs.dirname(fs.dirname(file))))
    local candidate = fs.join(root, "runtime", "dist")
    if fs.is_dir(candidate) then return candidate end
  end
  return fs.join(fs.getcwd(), "runtime", "dist")
end

function M.set_dist_dir(dir)
  cached_dir = dir
  cached_bundle = nil
end

function M.dist_dir()
  return cached_dir or default_dist_dir()
end

function M.load_bundle()
  if cached_bundle then return cached_bundle end
  local path = fs.join(M.dist_dir(), "lua.json")
  local raw = assert(fs.read_file(path), "Missing runtime/dist/lua.json at " .. path)
  cached_bundle = json.decode_strict(raw)
  return cached_bundle
end

-- Given assembled component JS for a page, emit `__pe.php.extend(...)` containing ONLY
-- the Lua/Lyn built-ins and helper dependencies actually referenced in that JS.
function M.for_js(js_code)
  if type(js_code) ~= "string" or js_code == "" then return "" end
  local bundle = M.load_bundle()
  local funcs = bundle.functions or {}
  local helpers = bundle.helpers or {}
  local needs = bundle.needs or {}

  local used_funcs = {}
  local used_helpers = {}
  local queue = {}

  for name in js_code:gmatch("__pe%.php%.([A-Za-z_][A-Za-z0-9_]*)") do
    if funcs[name] and not used_funcs[name] then
      used_funcs[name] = true
      queue[#queue + 1] = name
    end
  end

  if #queue == 0 then return "" end

  -- Transitive dependency closure
  local qi = 1
  while qi <= #queue do
    local cur = queue[qi]
    qi = qi + 1
    for _, dep in ipairs(needs[cur] or {}) do
      if helpers[dep] and not used_helpers[dep] then
        used_helpers[dep] = true
        queue[#queue + 1] = dep
      elseif funcs[dep] and not used_funcs[dep] then
        used_funcs[dep] = true
        queue[#queue + 1] = dep
      end
    end
  end

  local h_names, f_names = {}, {}
  for k in pairs(used_helpers) do h_names[#h_names + 1] = k end
  for k in pairs(used_funcs) do f_names[#f_names + 1] = k end
  table.sort(h_names)
  table.sort(f_names)

  local h_parts = {}
  for i, k in ipairs(h_names) do h_parts[i] = helpers[k] end
  local f_parts = {}
  for i, k in ipairs(f_names) do f_parts[i] = funcs[k] end

  return "__pe.php.extend((" .. (bundle.params or "{php}") .. ")=>{"
    .. table.concat(h_parts, "")
    .. "return{" .. table.concat(f_parts, ",") .. "}});"
end

function M.is_supported(name)
  local bundle = M.load_bundle()
  return bundle.functions and bundle.functions[name] ~= nil
end

function M.bundle_for(names)
  local fake_refs = {}
  for i, n in ipairs(names or {}) do fake_refs[i] = "__pe.php." .. tostring(n) end
  return M.for_js(table.concat(fake_refs, " "))
end

function M.reset()
  cached_bundle = nil
end

return M
