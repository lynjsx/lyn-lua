-- The process that renders a demo from a GitHub repository (see lyn.dev.remote_demo, which starts it and stops it):
--   luajit remote_demo_child.lua <folder with demo.lynl and demo.json> <seconds>
-- It prints the page; or it prints what went wrong to standard error and ends with code 1.
local script, dir, seconds = arg[0], arg[1], tonumber(arg[2]) or 10
local lua_root = script:match("^(.*)/lyn/dev/[^/]+$")
package.path, package.cpath = lua_root .. "/?.lua;" .. lua_root .. "/?/init.lua", ""

local ffi = require("ffi")
local osx = ffi.os == "OSX"
ffi.cdef([[
  struct lyn_rlimit { uint64_t cur; uint64_t max; };
  int setrlimit(int resource, const struct lyn_rlimit *limit);
  int close(int fd);
  int sandbox_init(const char *profile, uint64_t flags, char **error);
]])
-- What is still open from the dev server: the sockets it listens on, the app's database
for fd = 3, 1023 do ffi.C.close(fd) end

local function limit(resource, value) ffi.C.setrlimit(resource, ffi.new("struct lyn_rlimit", value, value)) end
limit(0, math.ceil(seconds) + 1) -- CPU time
limit(1, 20000000) -- the largest file it may write
limit(4, 0) -- no core dump
limit(osx and 7 or 6, 0) -- no more processes
if not osx then limit(9, 1073741824) end -- memory; macOS doesn't enforce it

-- All of Lyn's own code is loaded now: the demo's environment has no way to load any
local FileCompiler = require("lyn.compiler.file_compiler")
local CompileError = require("lyn.compiler.compile_error")
local BrowserFunctions = require("lyn.runtime.browser_functions")
local BrowserRuntime = require("lyn.runtime.browser_runtime")
local ComponentRegistry = require("lyn.runtime.component_registry")
local Helpers = require("lyn.runtime.helpers")
local Pages = require("lyn.routing.pages")
local RpcError = require("lyn.runtime.rpc_error")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
require("lyn.auth.auth")
require("lyn.db.schema")
require("lyn.queue.queue")
require("lyn.permissions")
require("lyn.live.live")
require("lyn.validation.validator")

-- ---------------------------------------------------------------------------------------------------------------
-- The demo's environment
-- ---------------------------------------------------------------------------------------------------------------

local env = {}
env._G = env
for _, name in ipairs({ "assert", "error", "ipairs", "next", "pairs", "pcall", "rawequal", "rawget", "rawset", "select",
  "setmetatable", "getmetatable", "tonumber", "tostring", "type", "unpack", "xpcall", "_VERSION" }) do
  env[name] = _G[name]
end
local function copy(from, names)
  local out = {}
  for _, name in ipairs(names) do out[name] = from[name] end
  return out
end
env.math, env.table, env.coroutine, env.bit = math, table, coroutine, require("bit")
env.string = string
string.dump = nil -- (`string` is also what ("x"):upper() goes through)
env.os = copy(os, { "time", "date", "clock", "difftime" })
env.debug = copy(debug, { "traceback" })
env.print = function() end -- it would stand before the page's doctype
-- Text only: bytecode can do anything
env.load = function(chunk, name, _, e) return load(chunk, name, "t", e or env) end
env.loadstring = function(text, name) return load(text, name, "t", env) end

-- A module a demo can't use: its functions say so
local function unavailable(name)
  return setmetatable({}, {
    __index = function(_, key)
      return function() error(name .. "." .. tostring(key) .. "() isn't available in a demo", 2) end
    end,
  })
end

local helpers = {}
for name, value in pairs(Helpers) do helpers[name] = value end
for _, name in ipairs({ "db", "env", "config", "dispatch", "job_progress", "script_scope" }) do
  helpers[name] = function() error(name .. "() isn't available in a demo", 2) end
end

local modules = {
  ["lyn.runtime.html"] = require("lyn.runtime.html"),
  ["lyn.runtime.raw_html"] = require("lyn.runtime.raw_html"),
  ["lyn.runtime.component_context"] = require("lyn.runtime.component_context"),
  ["lyn.runtime.component_registry"] = ComponentRegistry,
  ["lyn.runtime.page"] = require("lyn.runtime.page"),
  ["lyn.runtime.helpers"] = helpers,
  ["lyn.runtime.rpc_error"] = RpcError,
  ["lyn.util.json"] = json,
  ["lyn.util.str"] = require("lyn.util.str"),
  ["lyn.runtime.server_registry"] = { register_symbol = function() end, expose_rpc = function() end },
  bit = env.bit,
}
env.require = function(name)
  modules[name] = modules[name] or unavailable(tostring(name))
  return modules[name]
end

-- From here on the operating system refuses it too: no file or connection can be opened (no more descriptors), and on
-- macOS its sandbox lets nothing through, programs included. What the page needs is read before.
local function shut()
  BrowserRuntime.version()
  for _, part in ipairs({ "lyn", "blocks", "components", "context", "live", "call", "server" }) do BrowserRuntime.part(part) end
  BrowserFunctions.load_bundle()
  os.date() -- (the time zone)
  if osx then pcall(function() ffi.C.sandbox_init("(version 1)(deny default)", 0, ffi.new("char *[1]")) end) end
  limit(osx and 8 or 7, 0)
end

-- ---------------------------------------------------------------------------------------------------------------
-- The page
-- ---------------------------------------------------------------------------------------------------------------

local function document()
  local title = json.decode(fs.read_file(dir .. "/demo.json")).title
  local names, source = {}, fs.read_file(dir .. "/demo.lynl")
  for name in ("\n" .. source):gmatch("\n%s*function%s+([%a_][%w_]*)%s*%(") do names[name] = name end
  if not names.Demo then error("the demo file has no component named Demo", 0) end
  local compiled = FileCompiler.compile(source, {
    path = "demo.lynl",
    resolve_server_fn = function(name) return name:find("^%l") and names[name] or nil end,
    resolve_component = function(name) return name:find("^%u") and names[name] or nil end,
  })
  local chunk, err = load(compiled.lua_code, "@demo.lynl", "t", env)
  if not chunk then error(err, 0) end
  shut()
  for name, value in pairs(chunk()) do env[name] = value end
  local html = Pages.render_component("Demo", {}, { title = title, inline_runtime = true })
  -- Clean padding inside Studio's frame
  return (html:gsub("<body>", '<body style="margin:0;padding:16px;background:#f8fafc;'
    .. 'font-family:ui-sans-serif,system-ui,sans-serif">', 1))
end

local ok, page = pcall(document)
if ok then
  io.stdout:write(page)
  io.stdout:flush()
  os.exit(0)
end
if CompileError.is_error(page) then page = page.message .. " (demo.lynl, line " .. tostring(page.line) .. ")" end
io.stderr:write(RpcError.is_error(page) and page.message or tostring(page), "\n")
os.exit(1)
