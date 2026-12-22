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

-- Environment values for fn (false: not set), as they were afterwards
function M.with_env(vars, fn)
  local saved = {}
  for k, v in pairs(vars) do
    saved[k] = Env.raw(k) or false
    if v == false then Env.unset(k) else Env.set(k, v) end
  end
  Signing.reset()
  local ok, err = pcall(fn)
  for k, v in pairs(saved) do
    if v == false then Env.unset(k) else Env.set(k, v) end
  end
  Signing.reset()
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

-- The names of a table's fields, sorted: what a JSON object has in it
function M.keys(value)
  local out = {}
  for k in pairs(value) do out[#out + 1] = tostring(k) end
  table.sort(out)
  return table.concat(out, " ")
end

return M
