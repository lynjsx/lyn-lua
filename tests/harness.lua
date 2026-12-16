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
  local ok = os.execute("cp -R " .. q(M.root .. "/examples") .. "/. " .. q(dir) .. " && rm -rf " .. q(dir) .. "/*/data " .. q(dir) .. "/*/.lyn-cache " .. q(dir) .. "/.lyn-cache")
  assert(ok == 0 or ok == true, "could not copy examples/ to " .. dir)
  examples_copy = dir
  return dir
end

function M.test(name, fn)
  local ok, err = pcall(fn)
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
