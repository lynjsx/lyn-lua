#!/usr/bin/env luajit
-- Which lines of lua/lyn the tests run: LuaJIT's own bytecode says which lines there are, a debug hook which ran, in
-- this process and in the programs the tests start (`lynlua serve`, workers, a component's demo), which get the hook
-- through LUA_INIT (tests/coverage_hook.lua).
--
-- Usage: luajit tests/coverage.lua [suite] [--min=PCT] [--hits=DIR] [--report]
--   --min=PCT   fail below this many percent (default: MINIMUM, what CI asks for)
--   --hits=DIR  keep the lines that ran in this folder, so that suites can run side by side and add to it
--   --report    run nothing: only report what is in --hits=DIR
local MINIMUM = 97.7

jit.off()

local jutil = require("jit.util")
local script_dir = (arg[0] or "tests/coverage.lua"):match("^(.*)/[^/]+$") or "tests"
local root = script_dir:gsub("/tests$", "")
if root == "tests" then root = "." end
-- Canonicalize root via pwd BEFORE setting package.path so debug.getinfo().source matches abs_root!
local p = io.popen("cd '" .. root:gsub("'", "'\\''") .. "' && pwd")
local abs_root = p:read("*l"); p:close()
package.path = abs_root .. "/lua/?.lua;" .. abs_root .. "/lua/?/init.lua;" .. abs_root .. "/tests/?.lua;" .. package.path
local lua_root = abs_root .. "/lua/lyn/"
local lua_root_at = "@" .. lua_root

local only, min_pct, hits_dir, report_only = nil, MINIMUM, nil, false
for _, a in ipairs(arg) do
  min_pct = tonumber(a:match("^%-%-min=([%d%.]+)$")) or min_pct
  hits_dir = a:match("^%-%-hits=(.+)$") or hits_dir
  report_only = report_only or a == "--report"
  if a:sub(1, 2) ~= "--" then only = a end
end
local function sh(command)
  local pipe = io.popen(command)
  local out = pipe:read("*a")
  pipe:close()
  return out
end
local temporary = not hits_dir
hits_dir = hits_dir or sh("mktemp -d"):match("[^\n]+")

if not report_only then
  local ffi = require("ffi")
  ffi.cdef("int setenv(const char *name, const char *value, int overwrite);")
  ffi.C.setenv("LYN_COVERAGE_DIR", hits_dir, 1)
  ffi.C.setenv("LYN_COVERAGE_ROOT", abs_root, 1)
  ffi.C.setenv("LUA_INIT", "@" .. abs_root .. "/tests/coverage_hook.lua", 1)
  dofile(abs_root .. "/tests/coverage_hook.lua")
end

local close_workspace = require("workspace").open()
local T = require("harness")

-- A program that gets only the environment named for it (a component's demo) needs to be told
if not report_only then
  local Process = require("lyn.util.process")
  local spawn_apart = Process.spawn_apart
  function Process.spawn_apart(argv, opts)
    local env = {}
    for name, value in pairs(opts.env or {}) do env[name] = value end
    for _, name in ipairs({ "LUA_INIT", "LYN_COVERAGE_DIR", "LYN_COVERAGE_ROOT" }) do env[name] = os.getenv(name) end
    opts.env = env
    return spawn_apart(argv, opts)
  end
end

local suites = report_only and {} or require("suites")

for _, name in ipairs(suites) do
  if not only or only == name then
    io.stdout:write("Running " .. name .. "...\n")
    local ok, err = pcall(require, name)
    if not ok then
      T.failed = T.failed + 1
      T.failures[#T.failures + 1] = { name = name .. " (load)", err = tostring(err) }
      io.stderr:write("  [LOAD FAIL] " .. name .. ": " .. tostring(err) .. "\n")
    end
  end
end

debug.sethook()
close_workspace()

-- file -> line -> true, of every process that ran
local hits = {}
for name in sh("ls '" .. hits_dir .. "'"):gmatch("[^\n]+") do
  for line in io.lines(hits_dir .. "/" .. name) do
    local file, number = line:match("^(.*):(%d+)$")
    if file then
      hits[file] = hits[file] or {}
      hits[file][tonumber(number)] = true
    end
  end
end
if temporary then sh("find '" .. hits_dir .. "' -name '*.hits' -exec unlink {} ';'; rmdir '" .. hits_dir .. "'") end

-- Discover all lua/lyn/**/*.lua files
local files = {}
local fp = io.popen('find "' .. lua_root .. '" -name "*.lua" | sort')
for line in fp:lines() do files[#files + 1] = line end
fp:close()

local function exec_lines_of(path)
  local fn, err = loadfile(path)
  if not fn then error("Failed to parse " .. path .. ": " .. tostring(err)) end
  local lines = {}
  local function walk(proto)
    local fi = jutil.funcinfo(proto)
    if fi and fi.bytecodes then
      -- (from 1: instruction 0 is the head of the function itself, on the line of its name, and never reported to a hook)
      for pc = 1, fi.bytecodes - 1 do
        local info = jutil.funcinfo(proto, pc)
        if info and info.currentline and info.currentline > 0 then
          lines[info.currentline] = true
        end
      end
    end
    if fi and fi.gcconsts then
      for i = -1, -fi.gcconsts, -1 do
        local k = jutil.funck(proto, i)
        if type(k) == "proto" then walk(k) end
      end
    end
  end
  walk(fn)
  return lines
end

local grand_total, grand_hit = 0, 0
local low_files = {}
io.stdout:write("\n=== Lyn Lua Line Coverage Report ===\n")
for _, file in ipairs(files) do
  local exec = exec_lines_of(file)
  local fhits = hits[file:sub(#abs_root + 2)] or {}
  local total, hit = 0, 0
  local missed = {}
  for l in pairs(exec) do
    total = total + 1
    if fhits[l] then hit = hit + 1 else missed[#missed + 1] = l end
  end
  table.sort(missed)
  grand_total = grand_total + total
  grand_hit = grand_hit + hit
  local pct = total > 0 and (hit * 100.0 / total) or 100.0
  local rel = file:sub(#abs_root + 2)
  if pct < 100 then
    low_files[#low_files + 1] = { rel = rel, hit = hit, total = total, pct = pct, missed = missed }
  end
  io.stdout:write(string.format("  %-52s %4d / %4d (%5.1f%%)\n", rel, hit, total, pct))
end

local total_pct = grand_total > 0 and (grand_hit * 100.0 / grand_total) or 100.0
io.stdout:write(string.format("\nTOTAL COVERAGE: %d / %d executable lines (%.2f%%)\n", grand_hit, grand_total, total_pct))
io.stdout:write(string.format("TESTS: %d passed, %d failed\n", T.passed, T.failed))

if #low_files > 0 then
  io.stdout:write("\nMissed lines:\n")
  for _, lf in ipairs(low_files) do
    local shown = {}
    for i = 1, #lf.missed do shown[i] = tostring(lf.missed[i]) end
    io.stdout:write(string.format("  %-48s %5.1f%%  missed: %s\n", lf.rel, lf.pct, table.concat(shown, ",")))
  end
end

if T.failed > 0 then os.exit(1) end
if not only and total_pct < min_pct then
  io.stderr:write(string.format("Coverage %.2f%% is below the minimum of %.2f%%\n", total_pct, min_pct))
  os.exit(2)
end
