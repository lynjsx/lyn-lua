-- `lynlua build --out=dist`: a folder that runs the app without the lyn-lua checkout.
--   dist/start     serves the app, ready for production        dist/lynlua   the other commands (queue:work, migrate)
--   dist/app/      the app, without secrets and local data      dist/lyn/     the framework
-- Building again replaces only the files the last build wrote (they are listed in lyn-build.json), so a .env, a
-- database or uploads added to dist/app stay.
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")
local Version = require("lyn.version")

local M = {}
M.MANIFEST = "lyn-build.json"

-- Never copied, wherever they are: secrets, databases, logs.
local SECRET_OR_DATA = {
  "%.env$", "^%.env", "%.pem$", "%.key$", "%.p12$", "%.pfx$", "%.sqlite3?$", "%.sqlite3?%-%a+$", "%.db$", "%.db%-%a+$",
  "%.log$", "^id_rsa", "^id_ed25519",
}
-- Folders of the app's root that aren't part of what runs
local SKIPPED_FOLDERS = { storage = true, tests = true, node_modules = true, coverage = true }

local function is_secret_or_data(name)
  name = name:lower()
  for _, pattern in ipairs(SECRET_OR_DATA) do
    if name:find(pattern) then return true end
  end
  return false
end

-- The app's files (relative paths), and those left out because they look like secrets or data.
local function app_files(project, out_dir)
  local root = project.root
  local env_file = project:env_file()
  env_file = env_file and fs.realpath(env_file)
  local cache = fs.realpath(project:cache_path())
  local files, left_out = {}, {}
  local function visit(dir, rel)
    for _, name in ipairs(fs.list_dir(dir)) do
      local abs, r = fs.join(dir, name), rel == "" and name or rel .. "/" .. name
      local real = fs.realpath(abs)
      local hidden = name:sub(1, 1) == "." and name ~= ".well-known"
      if name == "." or name == ".." or not real or real == out_dir or real == cache then
        -- not part of the app
      elseif real ~= root and not str.starts_with(real, root .. "/") then
        error("build: " .. r .. " is a link to " .. real .. ", outside the app: copy it into the app", 0)
      elseif fs.is_dir(abs) then
        if fs.is_symlink(abs) then error("build: " .. r .. " is a link to a folder: use the folder itself", 0) end
        if not hidden and not (rel == "" and SKIPPED_FOLDERS[name]) then visit(abs, r) end
      elseif real == env_file or is_secret_or_data(name) then
        left_out[#left_out + 1] = r
      elseif not hidden then
        files[#files + 1] = r
      end
    end
  end
  visit(root, "")
  table.sort(files)
  table.sort(left_out)
  return files, left_out
end

local START = [==[
#!/bin/sh
# Serves this app: ./start --host=0.0.0.0 --port=8080 (without --port: "port" in app/lyn.json, else 8080)
# Needs LuaJIT 2.1, libsqlite3, libcrypto (OpenSSL) and curl. Settings: app/.env or the environment (APP_KEY at least).
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || exit 1
: "${LYN_ENV:=production}"
export LYN_ENV
command -v "${LUAJIT:-luajit}" >/dev/null 2>&1 || { echo "LuaJIT was not found: install it, or set LUAJIT to its path" >&2; exit 1; }
exec "${LUAJIT:-luajit}" "$here/lyn/bin/lynlua" serve "--dir=$here/app" --freeze "$@"
]==]

local COMMAND = [==[
#!/bin/sh
# The other commands for this app: ./lynlua migrate, ./lynlua queue:work, ./lynlua schedule:work
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || exit 1
: "${LYN_ENV:=production}"
export LYN_ENV
exec "${LUAJIT:-luajit}" "$here/lyn/bin/lynlua" "$@" "--dir=$here/app"
]==]

local function framework_files(framework)
  local files = { "bin/lynlua", "LICENSE" }
  for _, dir in ipairs({ "lua", "runtime/dist" }) do
    for _, abs in ipairs(fs.walk(fs.join(framework, dir), { skip_dirs = {} })) do files[#files + 1] = fs.relpath(abs, framework) end
  end
  return files
end

-- A path of the manifest that really is inside the build: never absolute, never up.
local function inside(rel)
  if type(rel) ~= "string" or rel == "" or rel:sub(1, 1) == "/" or rel:find("[%z\\]") then return false end
  for part in (rel .. "/"):gmatch("([^/]*)/") do
    if part == ".." or part == "." or part == "" then return false end
  end
  return true
end

-- Writes the build. project: refreshed and without problems; framework: the lyn-lua folder; out: an absolute path.
-- Returns { out, files, left_out }.
function M.build(project, framework, out)
  out = fs.normalize(out)
  local root = project.root
  local real_out = fs.realpath(out) or out
  if real_out == root or str.starts_with(root, real_out .. "/") or real_out == "/" then
    error("build: --out=" .. out .. " holds the app itself: give a folder of its own", 0)
  end
  if real_out == framework or str.starts_with(framework, real_out .. "/") then
    error("build: --out=" .. out .. " holds lyn-lua itself: give a folder of its own", 0)
  end
  for dir in pairs(project.sources) do
    local real = fs.realpath(dir)
    if real and not str.starts_with(real .. "/", root .. "/") then
      error("build: the source folder " .. dir .. " is outside the app's folder " .. root, 0)
    end
  end
  if fs.exists(out) and not fs.is_dir(out) then error("build: " .. out .. " is a file", 0) end

  local manifest_path = fs.join(out, M.MANIFEST)
  local old = fs.is_file(manifest_path) and json.decode(fs.read_file(manifest_path) or "") or nil
  if type(old) ~= "table" or type(old.files) ~= "table" then
    old = nil
    for _, name in ipairs(fs.is_dir(out) and fs.list_dir(out) or {}) do
      if name ~= "." and name ~= ".." then
        error("build: " .. out .. " isn't empty and wasn't made by lynlua build: give another folder", 0)
      end
    end
  end

  local files, left_out = app_files(project, real_out)
  local plan = {}
  for _, rel in ipairs(files) do plan["app/" .. rel] = { from = fs.join(root, rel) } end
  for _, rel in ipairs(framework_files(framework)) do plan["lyn/" .. rel] = { from = fs.join(framework, rel) } end
  plan["start"] = { text = START, mode = 493 } -- 0755
  plan["lynlua"] = { text = COMMAND, mode = 493 }
  plan["lyn/bin/lynlua"].mode = 493

  -- What the last build wrote and this one doesn't
  for _, rel in ipairs(old and old.files or {}) do
    if inside(rel) and not plan[rel] then
      local path = fs.join(out, rel)
      local real_dir = fs.realpath(fs.dirname(path))
      if real_dir and str.starts_with(real_dir .. "/", real_out .. "/") and not fs.is_dir(path) then fs.remove(path) end
    end
  end

  local names = str.keys(plan)
  table.sort(names)
  fs.mkdir_p(out)
  for _, rel in ipairs(names) do
    local item = plan[rel]
    local data = item.text or fs.read_file(item.from)
    if not data then error("build: can't read " .. item.from, 0) end
    local path = fs.join(out, rel)
    fs.mkdir_p(fs.dirname(path))
    local ok, err = fs.write_atomic(path, data, item.mode or 420) -- 0644
    if not ok then error("build: can't write " .. path .. ": " .. tostring(err), 0) end
  end
  fs.write_atomic(manifest_path, json.encode({ lyn = Version.VERSION, files = names }, { pretty = true }))
  return { out = out, files = #names, left_out = left_out }
end

return M
