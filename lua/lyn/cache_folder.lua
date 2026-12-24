-- What `lynlua clear` deletes. lyn.json's "cache" can name any folder, also one with the app or with somebody else's files
-- in it: a folder that holds something of the app is refused, one named .lyn-cache goes whole, and of any other only the
-- files that Lyn makes there. Links are removed, never followed.
local ffi = require("ffi")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

local M = {}
M.NAME = ".lyn-cache"

local function hex(name, length) return #name == length and not name:find("[^0-9a-f]") end

-- The names Lyn gives files, by folder, the innermost first. An app can have a compiled/ or studio/ too: what has another
-- name stays.
local OURS = {
  { "compiled", function(name) return hex(name:match("^[A-Za-z0-9_.]+%.([^.]+)%.lua$") or "", 10) end },
  { "studio/mail", function(name) return hex(name:match("^%d+%-([^.]+)%.json$") or "", 8) and #name == 30 end },
  { "studio/runs", function(name)
    local random, task = name:match("^%d+%-([^-]+)%-([^.]+)%.run$")
    return random and hex(random, 8) and hex(task, 40)
  end },
  { "studio", function(name)
    return name == "on.json" or name == "schedule.json" or name == "schedule.lock" or hex(name:match("^run%-now%-([^.]+)%.lock$") or "", 40)
      or hex(name:match("^run%-%d+%-([^.]+)%.json$") or name:match("^run%-%d+%-([^.]+)%.pid$") or "", 24)
  end },
  { "ratelimit", function(name) return hex(name:gsub("%.lock$", ""):match("^([^.]+)%.json$") or "", 64) end },
  { "schedule-locks", function(name) return hex(name:match("^([^.]+)%.lock$") or "", 64) end },
  { "", function(name, path)
    if name == "lyn-ui.flock" or hex(name:match("^remote%-ui%-([^.]+)%.json$") or "", 64) then return true end
    if name ~= "manifest.json" and name ~= "profiler.json" then return false end
    -- (a web app can have a manifest.json of its own: Lyn's lists the compiled files, and profiler.json Studio's requests)
    local data = fs.is_file(path) and json.decode(fs.read_file(path) or "")
    if type(data) ~= "table" then return false end
    if name == "profiler.json" then return type(data.entries) == "table" end
    return data.frozen == true and type(data.version) == "string" and type(data.files) == "table"
  end },
}

-- A folder and those above it
local function above(path)
  local out = { path }
  while fs.dirname(out[#out]) ~= out[#out] do out[#out + 1] = fs.dirname(out[#out]) end
  return out
end

-- Whether `thing` is the folder with this stat id or lies in it, as written or with links resolved. The file system
-- compares, so upper and lower case count where they do there. A thing that doesn't exist yet counts by the folders above
-- it that do.
local function holds(id, thing)
  for _, path in ipairs(above(thing)) do
    local real = fs.realpath(path)
    for _, up in ipairs(real and above(real) or {}) do
      local st = fs.stat(up)
      if st and st.id == id then return true end
    end
  end
  return false
end

-- What of the app is in this folder, or is this folder; nil when nothing is
local function held_by(id, project)
  local root = project.root
  if holds(id, root) then return "the app itself" end
  local own = {}
  for _, dir in ipairs(project.source_list) do own[#own + 1] = dir end
  local named = { project.pages_dir or false, project.components_dir or false, project.public_dir or false, project.migrations_dir or false, project.database_file or false }
  for _, path in ipairs(named) do
    if path then own[#own + 1] = path end
  end
  for _, name in ipairs({ "public", "app", "storage", "lyn.json", ".git" }) do own[#own + 1] = fs.join(root, name) end
  for _, path in ipairs(own) do
    if holds(id, path) then return "the app's " .. (path:sub(1, #root + 1) == root .. "/" and path:sub(#root + 2) or path) end
  end
  return nil
end

local function is_folder(path)
  local st = fs.lstat(path)
  return st ~= nil and st.is_dir
end

local function delete(path, stuck)
  if not fs.remove(path) and fs.lstat(path) then stuck[#stuck + 1] = path end
end

-- A file, a link, or a folder with all that is in it
local function delete_tree(path, stuck)
  local before = #stuck
  if is_folder(path) then
    for _, name in ipairs(fs.list_dir(path)) do delete_tree(path .. "/" .. name, stuck) end
  end
  if #stuck == before then delete(path, stuck) end
end

local function delete_ours(top, folder, is_ours, stuck)
  local dir = top
  for part in folder:gmatch("[^/]+") do
    dir = dir .. "/" .. part
    if not is_folder(dir) then return end -- (Lyn makes no links)
  end
  for _, name in ipairs(fs.list_dir(dir)) do
    local path = dir .. "/" .. name
    if is_ours((name:gsub("%.%d+%.%d+%.%d+%.tmp$", "")), path) and not is_folder(path) then delete(path, stuck) end
  end
  if dir ~= top and #fs.list_dir(dir) == 0 then delete(dir, stuck) end
end

local function shown(text) return (tostring(text):gsub("%c", function(c) return string.format("\\x%02x", c:byte()) end)) end

-- Raises (a text) when nothing was deleted, or not everything
function M.clear(project)
  local path = project:cache_path()
  local st = fs.stat(path)
  if not st and ffi.errno() == 2 then return end -- ENOENT
  local real = fs.realpath(path)
  local values = project.config or {}
  local said = 'lyn.json\'s "cache" is ' .. shown(values.cache or M.NAME)
  if not real or not st then error(said .. ", which can't be read: nothing was deleted", 0) end
  local held = held_by(st.id, project)
  if held then error(said .. ", which holds " .. shown(held) .. ": nothing was deleted", 0) end
  if not st.is_dir then error(said .. ", which isn't a folder: nothing was deleted", 0) end

  local stuck = {}
  if fs.basename(real) == M.NAME then
    for _, name in ipairs(fs.list_dir(real)) do delete_tree(real .. "/" .. name, stuck) end
  else
    for _, ours in ipairs(OURS) do delete_ours(real, ours[1], ours[2], stuck) end
  end
  -- A link stays, and so does the folder it leads to
  if #stuck == 0 and not fs.is_symlink(path) and #fs.list_dir(real) == 0 then delete(real, stuck) end
  if #stuck > 0 then error("Couldn't delete " .. shown(table.concat(stuck, ", ")), 0) end
end

return M
