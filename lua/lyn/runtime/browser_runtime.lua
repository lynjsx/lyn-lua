-- Browser runtime loader, module selector, version hashing, and script tag builder.
-- Guarantees 0 bytes of JS on static pages when not SPA and not hot-reloading.
local fs = require("lyn.util.fs")
local crypto = require("lyn.util.crypto")
local BrowserFunctions = require("lyn.runtime.browser_functions")

local M = {}

local PARTS = { "lyn", "nav", "hmr", "blocks", "components", "context", "live", "call", "server" }
local file_cache = {}
local version_cache = nil

function M.dist_dir()
  return BrowserFunctions.dist_dir()
end

function M.files()
  local dir = M.dist_dir()
  local out = {}
  for _, name in ipairs(PARTS) do
    local p = fs.join(dir, name .. ".js")
    if fs.is_file(p) then out[#out + 1] = p end
  end
  local lua_json = fs.join(dir, "lua.json")
  if fs.is_file(lua_json) then out[#out + 1] = lua_json end
  return out
end

function M.part(name)
  if file_cache[name] then return file_cache[name] end
  local p = fs.join(M.dist_dir(), name .. ".js")
  local content = fs.read_file(p)
  if not content then return nil end
  file_cache[name] = content
  return content
end

function M.version()
  if version_cache then return version_cache end
  local chunks = {}
  for _, p in ipairs(M.files()) do
    chunks[#chunks + 1] = (fs.read_file(p) or "")
  end
  version_cache = crypto.sha256(table.concat(chunks, "\n")):sub(1, 12)
  return version_cache
end

-- Select only the inline runtime modules actually needed by the page's component JS
function M.modules_for(component_js)
  if type(component_js) ~= "string" or component_js == "" then return "" end
  local out = {}
  if component_js:find("__pe%.h%(") or component_js:find("__pe%.frag%(") or component_js:find("__pe%.l%(")
    or component_js:find("__pe%.t%(") or component_js:find("__pe%.c%(") or component_js:find("blocks:%s*{") then
    out[#out + 1] = M.part("blocks") or ""
  end
  if component_js:find("__pe%.c%(") then
    out[#out + 1] = M.part("components") or ""
  end
  if component_js:find("context:%s*{") then
    out[#out + 1] = M.part("context") or ""
  end
  if component_js:find("live:%s*true") then
    out[#out + 1] = M.part("live") or ""
  end
  if component_js:find("calls:%s*%[") then
    out[#out + 1] = M.part("call") or ""
  end
  if component_js:find("__lyn%.callServer%(") or component_js:find("__lyn%.serverValue%(") or component_js:find("live:%s*true") then
    out[#out + 1] = M.part("server") or ""
  end
  return table.concat(out, "\n")
end

-- Build <script> tags for a rendered page.
-- opts: { runtime_path, component_js, spa, hot, inline_runtime, component_scripts }
-- component_scripts: the same code as component_js, as a script for each component (the dev server's, for breakpoints)
function M.scripts_for(opts)
  opts = opts or {}
  local comp_js = opts.component_js or ""
  local spa = opts.spa == true
  local hot = opts.hot == true
  local has_islands = comp_js ~= ""

  if not has_islands and not spa and not hot then
    return ""
  end

  local rpath = opts.runtime_path or "/_lyn/lyn.js"
  local ver = M.version()
  local tags = {}

  if opts.inline_runtime then
    tags[#tags + 1] = "<script data-lyn-runtime>" .. (M.part("lyn") or "") .. "</script>"
    if spa or hot then
      tags[#tags + 1] = "<script data-lyn-runtime>" .. (M.part("nav") or "") .. "</script>"
    end
    if hot then
      tags[#tags + 1] = "<script data-lyn-runtime>" .. (M.part("hmr") or "") .. "</script>"
    end
  else
    tags[#tags + 1] = '<script data-lyn-runtime src="' .. rpath .. '?v=' .. ver .. '"></script>'
    if spa or hot then
      -- nav.js MUST load before hmr.js
      tags[#tags + 1] = '<script data-lyn-runtime src="' .. rpath .. '?part=nav&v=' .. ver .. '"></script>'
    end
    if hot then
      tags[#tags + 1] = '<script data-lyn-runtime src="' .. rpath .. '?part=hmr&v=' .. ver .. '"></script>'
    end
  end

  if has_islands then
    local mods = M.modules_for(comp_js)
    local builtins = BrowserFunctions.for_js(comp_js)
    local parts = { table.concat({ mods, builtins, opts.component_scripts and "" or comp_js }, "\n") }
    for _, js in ipairs(opts.component_scripts or {}) do parts[#parts + 1] = js end
    for _, payload in ipairs(parts) do
      -- Prevent premature </script> termination inside inline JS
      payload = payload:gsub("</[Ss][Cc][Rr][Ii][Pp][Tt]", "<\\/script")
      tags[#tags + 1] = "<script data-lyn-components>" .. payload .. "</script>"
    end
  end

  return table.concat(tags, "\n")
end

function M.reset()
  file_cache = {}
  version_cache = nil
end

return M
