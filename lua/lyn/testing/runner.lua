-- `lynlua test`: runs an app's tests/test_*.lua (and *_test.lua). Every test gets a fresh app on an empty database in
-- memory, with mail, files, the cache and outside calls faked, so it can't touch the app's data or the world.
local fs = require("lyn.util.fs")
local str = require("lyn.util.str")

local M = {}

function M.find(dir)
  local files = {}
  if not fs.is_dir(dir) then return files end
  for _, f in ipairs(fs.walk(dir, { extensions = { lua = true } })) do
    local base = fs.basename(f)
    if base:match("^test_.*%.lua$") or base:match("_test%.lua$") then files[#files + 1] = f end
  end
  table.sort(files)
  return files
end

local function show(v)
  if type(v) == "string" then return string.format("%q", v) end
  if type(v) == "table" then
    local ok, text = pcall(require("lyn.util.json").encode, v)
    if ok then return text end
  end
  return tostring(v)
end

local function same(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  for k, v in pairs(a) do if not same(v, b[k]) then return false end end
  for k in pairs(b) do if a[k] == nil then return false end end
  return true
end

-- The app of one test: make_project() gives a new Project.
function M.fresh_app(make_project)
  local Lyn = require("lyn")
  local Db = require("lyn.db.db")
  Lyn.reset_all()
  Db.memory_only(true) -- whatever file bootstrap.lua connects to
  local project = make_project()
  local app = Lyn.App.new(project)
  require("lyn.auth.rate_limiter").reset() -- counts in memory, not in the app's cache folder
  require("lyn.cache").use_memory()
  require("lyn.mail.mailer").fake()
  local Storage = require("lyn.storage.storage")
  for _, name in ipairs(Storage.disk_names()) do Storage.fake(name) end
  require("lyn.http.outbound").use_sender(function(method, url)
    error("a test doesn't call other servers: " .. method .. " " .. url .. " (answer it with Outbound.use_sender)", 0)
  end)
  local migrations = fs.join(project.root, "database", "migrations")
  if fs.is_dir(migrations) and Db.has("default") then require("lyn.db.migrator").migrate(migrations) end
  return app
end

-- opts: root, make_project, files (default: those in tests/), filter (text in a test's name), out, err.
-- Returns the numbers of passed and failed tests.
function M.run(opts)
  local AppTester = require("lyn.testing.app_tester")
  local passed, failed = 0, 0
  local function result(name, ok, why, ms)
    if ok then
      passed = passed + 1
      opts.out(string.format("  ok    %s (%.0f ms)", name, ms))
    else
      failed = failed + 1
      opts.err("  FAIL  " .. name .. "\n        " .. tostring(why):gsub("\n", "\n        "))
    end
  end

  for _, file in ipairs(opts.files) do
    opts.out(fs.relpath(file, opts.root))
    local scope = require("lyn.runtime.helpers").script_scope()
    local names = {}
    rawset(scope, "assert_eq", function(got, want, what)
      if not same(got, want) then
        error((what and what .. ": " or "") .. "expected " .. show(want) .. ", got " .. show(got), 2)
      end
    end)
    rawset(scope, "assert_error", function(fn, text)
      local ok, err = pcall(fn)
      if ok then error("expected an error, there was none", 2) end
      local message = type(err) == "table" and err.message or tostring(err)
      if text and not message:find(text, 1, true) then
        error("expected an error with " .. show(text) .. ", got " .. show(message), 2)
      end
      return err
    end)
    rawset(scope, "test", function(name, fn)
      if type(name) ~= "string" or type(fn) ~= "function" then
        error('test("what it shows", function(t) ... end)', 2)
      end
      names[#names + 1] = name
      if opts.filter and not name:lower():find(opts.filter:lower(), 1, true) then return end
      local started = fs.hrtime_ms()
      local ok, why = xpcall(function()
        fn(AppTester.new(M.fresh_app(opts.make_project)))
      end, function(e)
        if type(e) == "table" and e.message then return tostring(e.message) end
        return tostring(e)
      end)
      result(name, ok, why, fs.hrtime_ms() - started)
    end)
    local chunk, err = loadfile(file, "t")
    if chunk then
      setfenv(chunk, scope)
      local ok, why = pcall(chunk)
      if not ok then result(fs.basename(file), false, why) end
      if ok and #names == 0 then result(fs.basename(file), false, "no test(...) in this file") end
    else
      result(fs.basename(file), false, err)
    end
  end
  require("lyn").reset_all()
  require("lyn.db.db").memory_only(false)
  opts.out(string.format("%d passed, %d failed", passed, failed))
  return passed, failed
end

-- The arguments of `lynlua test` as files: names of tests, files or folders.
function M.resolve(root, args, cwd)
  if #args == 0 then return M.find(fs.join(root, "tests")) end
  local files = {}
  for _, a in ipairs(args) do
    local found
    for _, p in ipairs({ str.starts_with(a, "/") and a or fs.join(cwd, a), fs.join(root, "tests", a), fs.join(root, "tests", a .. ".lua") }) do
      if fs.is_file(p) then found = { p } elseif fs.is_dir(p) then found = M.find(p) end
      if found then break end
    end
    if not found then return nil, "No such test file: " .. a end
    for _, f in ipairs(found) do files[#files + 1] = f end
  end
  return files
end

return M
