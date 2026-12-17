-- Semantic Z-Index & stacking-layer manager with SSR + browser JS parity.
local str = require("lyn.util.str")

local M = {}

M.DEFAULT_LAYERS = {
  base = 0,
  sticky = 100,
  dropdown = 200,
  overlay = 300,
  drawer = 400,
  modal = 500,
  popover = 600,
  toast = 700,
  tooltip = 800,
}

local layers = str.deep_copy(M.DEFAULT_LAYERS)
local stacks = {}

function M.configure(custom, replace)
  local base = replace and {} or str.deep_copy(layers)
  for name, val in pairs(custom or {}) do
    local clean = str.trim(name):lower()
    if clean == "" or not clean:match("^[a-z][a-z0-9_%-]*$") then
      error("Invalid z-index layer name: '" .. tostring(name) .. "'")
    end
    base[clean] = tonumber(val) or 0
  end
  layers = base
end

function M.define(name, val)
  M.configure({ [name] = val })
end

function M.layers()
  return str.deep_copy(layers)
end

function M.layer(name, offset)
  local k = str.trim(name or "base"):lower()
  if layers[k] == nil then
    error("Unknown z-index layer '" .. tostring(name) .. "'")
  end
  return layers[k] + (tonumber(offset) or 0)
end

function M.next(name)
  local base = M.layer(name or "modal")
  local k = str.trim(name or "modal"):lower()
  local st = stacks[k] or {}
  local top = base
  for _, v in ipairs(st) do if v > top then top = v end end
  local nxt = top + 1
  st[#st + 1] = nxt
  stacks[k] = st
  return nxt
end

function M.current(name)
  local base = M.layer(name or "modal")
  local k = str.trim(name or "modal"):lower()
  local st = stacks[k] or {}
  local top = base
  for _, v in ipairs(st) do if v > top then top = v end end
  return top
end

function M.release(name, value)
  M.layer(name)
  local k = str.trim(name):lower()
  local st = stacks[k] or {}
  if value == nil and #st > 0 then
    table.remove(st)
    return true
  end
  for i, v in ipairs(st) do
    if v == value then
      table.remove(st, i)
      return true
    end
  end
  return false
end

function M.stack(name)
  M.layer(name)
  return str.deep_copy(stacks[str.trim(name):lower()] or {})
end

function M.css_vars(selector)
  selector = selector or ":root"
  local keys = str.keys(layers)
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do
    parts[#parts + 1] = "--z-" .. k .. ":" .. tostring(layers[k])
  end
  return selector .. "{" .. table.concat(parts, ";") .. "}"
end

-- The stacks belong to one rendered page: without this they grew with every request and every visitor.
function M.begin_request()
  if next(stacks) ~= nil then stacks = {} end
end

function M.reset()
  layers = str.deep_copy(M.DEFAULT_LAYERS)
  stacks = {}
end

return M
