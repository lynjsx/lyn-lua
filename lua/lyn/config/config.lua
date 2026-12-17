-- Dot-notation hierarchical configuration repository (file/directory loader + recursive merge).
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}

local data = {}

local function deep_merge(dst, src)
  for k, v in pairs(src) do
    if type(v) == "table" and type(dst[k]) == "table" and not str.is_list(v) then
      deep_merge(dst[k], v)
    else
      dst[k] = str.deep_copy(v)
    end
  end
  return dst
end

function M.merge(tbl)
  if type(tbl) == "table" then
    deep_merge(data, tbl)
  end
end

function M.set(key, value)
  local parts = str.split(key, ".")
  local cur = data
  for i = 1, #parts - 1 do
    local seg = parts[i]
    if type(cur[seg]) ~= "table" then
      cur[seg] = {}
    end
    cur = cur[seg]
  end
  cur[parts[#parts]] = value
end

function M.get(key, default)
  if key == nil or key == "" then return data end
  local parts = str.split(key, ".")
  local cur = data
  for i = 1, #parts do
    if type(cur) ~= "table" then return default end
    cur = cur[parts[i]]
    if cur == nil then return default end
  end
  return cur
end

function M.has(key)
  return M.get(key) ~= nil
end

function M.load(path, prefix)
  if fs.is_file(path) then
    local chunk, err = loadfile(path, "t")
    if not chunk then error("Failed to load config " .. path .. ": " .. tostring(err)) end
    local res = chunk()
    if type(res) == "table" then
      if prefix and prefix ~= "" then
        M.set(prefix, res)
      else
        M.merge(res)
      end
    end
  elseif fs.is_dir(path) then
    for _, name in ipairs(fs.list_dir(path)) do
      if name:sub(-4) == ".lua" then
        local stem = name:sub(1, -5)
        local key = (prefix and prefix ~= "") and (prefix .. "." .. stem) or stem
        M.load(path .. "/" .. name, key)
      end
    end
  end
end

function M.all()
  return str.deep_copy(data)
end

function M.reset()
  data = {}
end

return M
