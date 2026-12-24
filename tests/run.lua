#!/usr/bin/env luajit
-- Plain test runner (no coverage hook): runs every suite in tests/suites.lua, or only the one named in arg[1].
-- Exit 0 when every test passes, 1 otherwise. This is the command CI gates on.
local src = debug.getinfo(1, "S").source:gsub("^@", "")
local tests_dir = src:match("^(.*)/[^/]+$") or "."
local root = tests_dir:match("^(.*)/tests$") or (tests_dir == "tests" and ".") or (tests_dir .. "/..")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. tests_dir .. "/?.lua;" .. package.path

local close_workspace = require("workspace").open()
local T = require("harness")
local port_base = tonumber(os.getenv("LYN_TEST_PORT_BASE") or "")
if port_base then require("lyn.testing.browser_session").port = port_base + 49 end
local only = arg[1]
local ran = 0
for _, name in ipairs(require("suites")) do
  if not only or only == name then
    ran = ran + 1
    local p0, f0, t0 = T.passed, T.failed, os.clock()
    io.stdout:write("Running " .. name .. "...\n")
    io.stdout:flush()
    local ok, err = pcall(require, name)
    if not ok then
      T.failed = T.failed + 1
      T.failures[#T.failures + 1] = { name = name .. " (load)", err = tostring(err) }
      io.stderr:write("  [LOAD FAIL] " .. name .. ": " .. tostring(err) .. "\n")
    end
    io.stdout:write(string.format("  %d passed, %d failed (%.1fs cpu)\n", T.passed - p0, T.failed - f0, os.clock() - t0))
  end
end
close_workspace()
if only and ran == 0 then
  io.stderr:write("Unknown suite: " .. only .. "\n")
  os.exit(1)
end
io.stdout:write(string.format("\nTESTS: %d passed, %d failed\n", T.passed, T.failed))
if T.failed > 0 then
  for _, f in ipairs(T.failures) do io.stderr:write("FAILED: " .. f.name .. "\n  " .. f.err .. "\n") end
  os.exit(1)
end
