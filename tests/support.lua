-- What the Studio, Admin and project tests share: apps in a folder of their own, and calls as the pages make them.
local AppTester = require("lyn.testing.app_tester")
local Env = require("lyn.config.env")
local Lyn = require("lyn")
local ProjectConfig = require("lyn.config.project_config")
local Shapes = require("shapes")
local Signing = require("lyn.auth.signing")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

local M = {}

-- Runs fn(project folder, project) in a new folder with these files (path -> content), and removes it
function M.with_project(files, fn)
  Lyn.reset_all()
  local dir = fs.mkdtemp("lyn-parity")
  dir = fs.realpath(dir) or dir
  if not files["lyn.json"] then files["lyn.json"] = '{ "name": "Test app" }' end
  for path, content in pairs(files) do fs.write_file(fs.join(dir, path), content) end
  local notify = ProjectConfig.notify
  local lines = {}
  ProjectConfig.notify = function(line) lines[#lines + 1] = line end
  local ok, err = pcall(fn, dir, Lyn.Project.new(dir), lines)
  ProjectConfig.notify = notify
  Lyn.reset_all()
  fs.rm_rf(dir)
  if not ok then error(err, 0) end
end

-- The same with an app that has Studio and the Admin Console on: fn(tester, app, folder)
function M.with_app(files, fn)
  M.with_project(files, function(dir, project)
    local app = Lyn.App.new(project)
    app:hot()
    fn(AppTester.new(app), app, dir)
  end)
end

-- Environment values for fn (false: not set), as they were afterwards. (Sessions made before still hold: the key they
-- are signed with only changes with APP_KEY.)
function M.with_env(vars, fn)
  local saved = {}
  local function forget_key() if vars.APP_KEY ~= nil or vars.LYN_APP_KEY ~= nil then Signing.reset() end end
  for k, v in pairs(vars) do
    saved[k] = Env.raw(k) or false
    if v == false then Env.unset(k) else Env.set(k, v) end
  end
  forget_key()
  local ok, err = pcall(fn)
  for k, v in pairs(saved) do
    if v == false then Env.unset(k) else Env.set(k, v) end
  end
  forget_key()
  if not ok then error(err, 0) end
end

local STUDIO = { ["X-Lyn-Studio"] = "1", ["Sec-Fetch-Site"] = "same-origin", Origin = "http://localhost:8000" }
M.STUDIO = STUDIO

local function merged(a, b)
  local out = {}
  for k, v in pairs(a) do out[k] = v end
  for k, v in pairs(b or {}) do out[k] = v or nil end
  return out
end

-- (A null of the answer is json.null, not a missing field.) What answers with 200 is compared with the contract
local function call(t, api, action, body, headers)
  local uri = "/_lyn/" .. api .. "/api/" .. action
  local response
  if body == nil then
    response = t:get(uri, headers)
  else
    if type(body) == "table" and next(body) == nil then body = json.object({}) end
    response = t:post(uri, body, headers)
  end
  response.json = function(self) return (json.decode(self.body, { null_value = json.null })) end
  if response.status == 200 then
    local problem = Shapes.problem(api, action:match("^[^?]*"), response:json())
    if problem then error("the answer isn't the documented one: " .. problem, 3) end
  end
  return response
end

-- A call of Studio's page: GET without a body, POST with one
function M.studio(t, action, body, headers)
  return call(t, "studio", action, body, merged(STUDIO, headers))
end

local ADMIN = { ["X-Lyn-Admin"] = "1", ["Sec-Fetch-Site"] = "same-origin", Origin = "http://localhost:8000" }

-- A call of the Admin Console's page
function M.admin(t, action, body, headers)
  return call(t, "admin", action, body, merged(ADMIN, headers))
end

-- The parts of a shared file between its placeholders are in the served page, in order and unchanged
function M.same_page(served, name)
  local file, at = require("lyn.dev.shared_ui").file(name), 1
  local position = 1
  while true do
    local from, to = file:find("__%u[%u_]-__", at)
    local part = file:sub(at, (from or #file + 1) - 1)
    local found = served:find(part, position, true)
    assert(found and (at > 1 or found == 1), name .. ": the text before byte " .. tostring(from) .. " isn't served as it is")
    position = found + #part
    if not from then break end
    at = to + 1
  end
  assert(position == #served + 1, name .. ": something follows the page")
end

-- Fails unless this is code that works: "lynl" a file of components and functions, "markup" what goes in a component,
-- "lua" a Lua file
function M.compiles(kind, code, what)
  local FileCompiler = require("lyn.compiler.file_compiler")
  if kind == "markup" then
    code = "function Sample(task, project_id)\n  return <div>" .. ("\n" .. code):gsub("\n%s*%-%-[^\n]*", "\n"):gsub(">%.%.%.<", ">x<") .. "</div>\nend\n"
  end
  if kind ~= "lua" then
    local ok, compiled = pcall(FileCompiler.compile, code, { path = "ui/pages/sample.lynl", module_prefix = "pages.sample" })
    if not ok then error(what .. " doesn't compile: " .. tostring(compiled), 2) end
    code = compiled.lua_code
  end
  local fn, err = loadstring(code, "=" .. what)
  if not fn then error(what .. " isn't Lua: " .. tostring(err), 2) end
  return fn
end

M.PASSWORD = "correct horse"

-- A users table with Ada, who is an administrator, and Bob, who isn't. Returns fn(name, email, role, more columns) to
-- add another, which returns their id
function M.users(opts)
  opts = opts or {}
  local Auth, Db = Lyn.Auth, Lyn.Db
  Db.connect(opts.database or "sqlite::memory:")
  Auth.configure({ pbkdf2_iterations = 1000 })
  Lyn.Schema.create("users", function(t)
    t:id()
    t:string("name"):nullable()
    t:string("email")
    if opts.username then t:string("username"):nullable() end
    t:string("password_hash"):nullable()
    t:string("totp_secret"):nullable()
    t:string("role"):nullable()
  end)
  local hash = Auth.hash(M.PASSWORD)
  local function add(name, email, role, extra)
    local row = { name = name, email = email, role = role, password_hash = hash, totp_secret = "TOTP" }
    for k, v in pairs(extra or {}) do row[k] = v end
    return Db.table("users"):insert_get_id(row)
  end
  add("Ada", "ada@example.com", "Admin ", opts.username and { username = "ada" })
  add("Bob", "bob@example.com", "member", opts.username and { username = "Bob" })
  return add
end

-- Signs in to the console, as Ada without an email address
function M.sign_in(t, email, password, headers)
  return M.admin(t, "login", { email = email or "ada@example.com", password = password or M.PASSWORD }, headers)
end

-- The names of a table's fields, sorted: what a JSON object has in it
function M.keys(value)
  local out = {}
  for k in pairs(value) do out[#out + 1] = tostring(k) end
  table.sort(out)
  return table.concat(out, " ")
end

return M
