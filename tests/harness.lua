-- Lightweight LuaJIT test assertion harness.
local M = {
  passed = 0,
  failed = 0,
  failures = {},
}

-- Repo root, derived from this file's location (tests/harness.lua), never a hard-coded path.
do
  local src = debug.getinfo(1, "S").source:gsub("^@", "")
  local dir = src:match("^(.*)/tests/[^/]+$") or (src:match("^tests/") and ".") or "."
  if dir:sub(1, 1) ~= "/" then
    local p = io.popen("cd '" .. dir:gsub("'", "'\\''") .. "' && pwd")
    dir = p:read("*l") or dir
    p:close()
  end
  M.root = dir
end

-- A fresh copy of the repo's examples/ in a temp dir, so demo tests never write into the checkout
-- (example databases, uploads, .lyn-cache). Copied once per process.
local examples_copy
function M.examples_copy()
  if examples_copy then return examples_copy end
  local fs = require("lyn.util.fs")
  local dir = fs.mkdtemp("lyn-examples")
  local q = function(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
  local ok = os.execute("cp -R " .. q(M.root .. "/examples") .. "/. " .. q(dir) .. " && rm -rf " .. q(dir) .. "/*/data " .. q(dir) .. "/*/storage " .. q(dir) .. "/*/database/*.sqlite* " .. q(dir) .. "/*/.lyn-cache " .. q(dir) .. "/.lyn-cache")
  assert(ok == 0 or ok == true, "could not copy examples/ to " .. dir)
  examples_copy = dir
  return dir
end

-- fn(), and then the process environment as it was: a project's .env and Env.set() write to it
local function keeping_env(fn)
  local fs = require("lyn.util.fs")
  local setenv, unsetenv, before = fs.setenv, fs.unsetenv, {}
  local function note(key) if before[key] == nil then before[key] = fs.getenv(key) or false end end
  function fs.setenv(key, value) note(key) return setenv(key, value) end
  function fs.unsetenv(key) note(key) return unsetenv(key) end
  local ok, err = pcall(fn)
  fs.setenv, fs.unsetenv = setenv, unsetenv
  for key, value in pairs(before) do
    if value then setenv(key, value) else unsetenv(key) end
  end
  return ok, err
end

function M.test(name, fn)
  local ok, err = keeping_env(fn)
  if ok then
    M.passed = M.passed + 1
  else
    M.failed = M.failed + 1
    M.failures[#M.failures + 1] = { name = name, err = tostring(err) }
    io.stderr:write("  [FAIL] " .. name .. "\n         " .. tostring(err) .. "\n")
  end
end

function M.ok(cond, msg)
  if not cond then error(msg or "Expected truthy value", 2) end
end

function M.eq(actual, expected, msg)
  if actual ~= expected then
    error((msg and (msg .. ": ") or "") .. "expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

-- Any value as text with its keys in order, for the messages of `same`
local function show(v, depth)
  if type(v) == "string" then return string.format("%q", v) end
  if type(v) ~= "table" or depth > 6 then return tostring(v) end
  local parts, keys = {}, {}
  for k in pairs(v) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  for _, k in ipairs(keys) do
    parts[#parts + 1] = (type(k) == "number" and "" or tostring(k) .. " = ") .. show(v[k], depth + 1)
  end
  return next(v) == nil and tostring(v):find("null", 1, true) and "null" or "{ " .. table.concat(parts, ", ") .. " }"
end

local function same(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  local null = require("lyn.util.json").null
  if a == null or b == null then return false end
  for k, v in pairs(a) do if not same(v, b[k]) then return false end end
  for k in pairs(b) do if a[k] == nil then return false end end
  return true
end

-- Equal in everything they hold, tables too (json null is only equal to itself)
function M.same(actual, expected, msg)
  if not same(actual, expected) then
    error((msg and (msg .. ": ") or "") .. "expected " .. show(expected, 0) .. ", got " .. show(actual, 0), 2)
  end
end

function M.contains(haystack, needle, msg)
  if not tostring(haystack or ""):find(tostring(needle), 1, true) then
    error((msg and (msg .. ": ") or "") .. "expected '" .. tostring(haystack):sub(1, 160) .. "' to contain '" .. tostring(needle) .. "'", 2)
  end
end

function M.err(fn, substr, msg)
  local ok, e = pcall(fn)
  if ok then
    error((msg and (msg .. ": ") or "") .. "expected error, but succeeded", 2)
  end
  if substr and not tostring(e):find(substr, 1, true) then
    error((msg and (msg .. ": ") or "") .. "expected error containing '" .. substr .. "', got: " .. tostring(e), 2)
  end
  return e
end

return M
