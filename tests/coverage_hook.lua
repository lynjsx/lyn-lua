-- Notes which lines of lua/lyn this process runs, for tests/coverage.lua. LUA_INIT has every LuaJIT the tests start load
-- it first. Each line is written as soon as it runs, so that a program the test kills counts too.
local dir, root = os.getenv("LYN_COVERAGE_DIR"), os.getenv("LYN_COVERAGE_ROOT")
if not dir or not root then return end
jit.off()

local getinfo = debug.getinfo
local seen, files = {}, {} -- source -> line -> true; source -> its path in the repository, or false
local ffi = require("ffi")
ffi.cdef("int getpid(void);")
local id = ffi.C.getpid() .. "-" .. os.time()
local open, out, before = io.open, nil, nil
local function start()
  before = out -- (kept: collected, it would close its number, which may be another file's by then)
  out = open(dir .. "/" .. id .. ".hits", "a") or before
  if out then out:setvbuf("no") end
  return out
end
if not start() then return end

local function path_of(source)
  local path = source:match("^@(.+)")
  if not path then return false end
  -- "/repo/./lua", "/repo/bin/../lua", and a copy of the framework (`build --out`)
  repeat
    local n, m
    path, n = path:gsub("/%./", "/")
    path, m = path:gsub("/[^/]+/%.%./", "/", 1)
  until n + m == 0
  local file = path:match("^lua/lyn/.+%.lua$") or path:match("/(lua/lyn/.+%.lua)$")
  return file or false
end

debug.sethook(function(_, line)
  local source = getinfo(2, "S").source
  local lines = seen[source]
  if not lines then
    lines = {}
    seen[source] = lines
    files[source] = path_of(source)
  end
  if lines[line] then return end
  lines[line] = true
  local file = files[source]
  -- (a program may close every file it was started with, this one too)
  if file and not out:write(file, ":", line, "\n") and start() then out:write(file, ":", line, "\n") end
end, "l")

-- The process of a component's demo may write to no file, which would end it at the next new line: it keeps its other
-- limits here. (tests/test_demo_sandbox.lua asks for this one in a process of its own.)
local load_module = require
function require(name)
  local module = load_module(name)
  if name == "lyn.dev.demo_sandbox" and not module.measured and tostring(arg and arg[0]):find("remote_demo_child.lua", 1, true) then
    local limit = module.limit
    module.measured = true
    module.limit = function(what, value) if what ~= "file_size" then limit(what, value) end end
  end
  return module
end
