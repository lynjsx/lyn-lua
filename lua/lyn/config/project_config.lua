-- lyn.json, the file every Lyn port shares (docs/project-structure.md): reads its keys, and what older lyn-lua
-- projects wrote for them. One wrong value is named and its default used; the other keys still count.
local CompileError = require("lyn.compiler.compile_error")
local SourceFile = require("lyn.compiler.source_file")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}

M.DEFAULT_PORT = 8080

-- Tells the developer something about lyn.json, each line once per process (tests replace it)
local said = {}
function M.notify(line) io.stderr:write(line .. "\n") end
function M.say(line)
  if said[line] then return end
  said[line] = true
  M.notify(line)
end
function M.reset() said = {} end

-- Keys that had another name before the format was the same in every port
local OLD_KEYS = { { "sourceDir", "sources" }, { "publicDir", "public" }, { "cacheDir", "cache" } }

local function is_text(v) return type(v) == "string" and str.trim(v) ~= "" and not v:find("%z") end

local function is_port(v)
  local n = (type(v) == "number" or (type(v) == "string" and v:find("^%d+$"))) and tonumber(v)
  return n and n == math.floor(n) and n >= 1 and n <= 65535
end

-- A list of folders, or an object whose keys are the folders (what they map to is another port's namespace)
local function source_list(v)
  if type(v) ~= "table" or json.is_null(v) then return nil end
  local out = {}
  if json.is_array(v) then
    for i = 1, #v do
      if not is_text(v[i]) then return nil end
      out[i] = v[i]
    end
  else
    for dir, target in pairs(v) do
      if not is_text(dir) or type(target) ~= "string" then return nil end
      out[#out + 1] = dir
    end
    table.sort(out, function(a, b) -- (the order of the file isn't known here)
      if (a == "ui") ~= (b == "ui") then return a == "ui" end
      return a < b
    end)
  end
  return out
end

local FOLDER, SQLITE = "is the path of a folder", "is the path of a SQLite file"

-- key -> { a check, what a right value is }
local KEYS = {
  name = { is_text, "is the app's name, a string" },
  pages = { function(v) return v == false or is_text(v) end, "is a folder path, or false for none" },
  components = { is_text, FOLDER },
  extension = { function(v) return str.contains_value(SourceFile.EXTENSIONS, v) end,
    'is "' .. table.concat(SourceFile.EXTENSIONS, '" or "') .. '"' },
  public = { is_text, FOLDER },
  cache = { is_text, FOLDER },
  migrations = { is_text, FOLDER },
  database = { is_text, SQLITE },
  navigation = { function(v) return v == "spa" or v == "mpa" or v == "ssr" end, 'is "spa" or "mpa"' },
  port = { is_port, "is a port number (1-65535)" },
  env = { function(v) return v == false or is_text(v) end, "is the path of the .env file, or false for none" },
}
local KEY_ORDER = { "name", "pages", "components", "extension", "public", "cache", "navigation", "database", "migrations", "port", "env" }

local function line_of(raw, key)
  local at = raw:find('"' .. key .. '"%s*:')
  if not at then return 1 end
  local _, newlines = raw:sub(1, at):gsub("\n", "")
  return newlines + 1
end

-- Reads the text of a lyn.json. path is for messages. Returns { values = key -> value, problems = CompileErrors }.
-- What no app can run without (the JSON itself, "sources", "bootstrap") is an error when it is wrong.
function M.parse(raw, path)
  local text = raw:gsub("^\239\187\191", "") -- (a Windows editor's byte order mark)
  local config, err = json.decode(text, { null_value = json.null })
  if err then
    error(path .. " is not valid JSON: " .. tostring(err):gsub("^JSON decode error[^:]*: ", ""), 0)
  end
  if type(config) ~= "table" or json.is_null(config) or json.is_array(config) then
    error(path .. " must be a JSON object", 0)
  end
  local values = {}
  for key, value in pairs(config) do
    if not json.is_null(value) then values[key] = value end
  end

  local renamed, ignored = {}, {}
  for _, pair in ipairs(OLD_KEYS) do
    local old, new = pair[1], pair[2]
    if values[old] ~= nil then
      if values[new] == nil then
        renamed[#renamed + 1] = '"' .. old .. '" is now "' .. new .. '"'
        values[new] = values[old]
        if new == "sources" and type(values[new]) == "string" then values[new] = json.array({ values[new] }) end
      else
        ignored[#ignored + 1] = '"' .. old .. '" is not used next to "' .. new .. '"'
      end
      values[old] = nil
    end
  end
  for _, s in ipairs(ignored) do renamed[#renamed + 1] = s end
  if #renamed > 0 then M.say(path .. ": " .. table.concat(renamed, ", ")) end

  if values.sources ~= nil then
    values.sources = source_list(values.sources)
      or error(path .. ': "sources" is a list of folders, or maps folders to namespaces', 0)
  end
  if values.bootstrap ~= nil and not is_text(values.bootstrap) then
    error(path .. ': "bootstrap" is the path of a Lua file', 0)
  end

  local problems, wrong = {}, {}
  for _, key in ipairs(KEY_ORDER) do
    local value, rule = values[key], KEYS[key]
    if value ~= nil and not rule[1](value) then
      wrong[#wrong + 1] = '"' .. key .. '" ' .. rule[2]
      problems[#problems + 1] = CompileError.new('lyn.json: "' .. key .. '" ' .. rule[2], "lyn.json", line_of(raw, key), 1)
      values[key] = nil
    end
  end
  if #wrong > 0 then M.say(path .. ": " .. table.concat(wrong, "; ") .. " (the default is used)") end
  if values.port then values.port = tonumber(values.port) end
  if values.navigation == "ssr" then values.navigation = "mpa" end
  return { values = values, problems = problems }
end

local function absolute(root, path)
  if path:sub(1, 1) == "/" then return fs.normalize(path) end
  return fs.join(root, path)
end

-- The folder `name` in the first source folder; written with a capital by projects that did
local function in_sources(sources, name)
  local first = sources[1]
  if not first then return nil end
  local capital = name:gsub("^%l", string.upper)
  for _, entry in ipairs(fs.is_dir(first) and fs.list_dir(first) or {}) do
    if entry == name then return fs.join(first, name) end
    if entry == capital and fs.is_dir(fs.join(first, capital)) then return fs.join(first, capital) end
  end
  return fs.join(first, name)
end

-- Every folder and setting of the project in `root`, with the defaults filled in. path: its lyn.json, or nil when it
-- has none.
function M.resolve(root, path)
  local parsed = { values = {}, problems = {} }
  if path then
    local raw, err = fs.read_file(path)
    if not raw then error("Cannot read lyn.json at " .. tostring(path) .. ": " .. tostring(err), 0) end
    parsed = M.parse(raw, path)
  end
  local v = parsed.values
  local out = { values = v, problems = parsed.problems, name = v.name, navigation = v.navigation or "spa", port = v.port,
    extension = v.extension or SourceFile.EXTENSIONS[1] }

  local sources = {}
  for i, dir in ipairs(v.sources or { "ui" }) do sources[i] = absolute(root, dir) end
  if not path and not fs.is_dir(sources[1]) then sources[1] = root end -- a folder of .lynl files, no project
  out.sources = sources

  if v.pages ~= false then out.pages = v.pages and absolute(root, v.pages) or in_sources(sources, "pages") end
  out.components = v.components and absolute(root, v.components) or in_sources(sources, "components")
  local public = absolute(root, v.public or "public")
  out.public = fs.is_dir(public) and public or nil
  out.cache = absolute(root, v.cache or ".lyn-cache")
  out.migrations = absolute(root, v.migrations or "database/migrations")
  out.database = v.database and absolute(root, v.database) or nil

  if v.bootstrap then
    out.bootstrap = absolute(root, v.bootstrap)
    if not fs.is_file(out.bootstrap) then
      error((path or root) .. ': the "bootstrap" file ' .. v.bootstrap .. " does not exist", 0)
    end
  else
    local old = fs.join(root, "bootstrap.lua")
    if fs.is_file(old) then
      out.bootstrap = old
      M.say(old .. ': the bootstrap is now app/boot.lua, named in lyn.json ("bootstrap": "app/boot.lua")')
    elseif fs.is_file(fs.join(root, "app/boot.lua")) then
      out.bootstrap = fs.join(root, "app/boot.lua")
    end
  end
  return out
end

return M
