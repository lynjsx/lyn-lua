-- The pages of Lyn Studio and the Admin Console: the same files in every Lyn port (lua/lyn/dev/ui/, copied from
-- lyn-php). This module fills in their placeholders and nothing else; everything that differs between the ports comes
-- from their API (lyn.dev.port_info). Never edit the files here: change them in lyn-php and copy them again.
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local str = require("lyn.util.str")

local M = {}

local dir
function M.dir()
  if not dir then
    local source = debug.getinfo(1, "S").source
    dir = fs.join(fs.dirname((source:gsub("^@", ""))), "ui")
  end
  return dir
end

local files = {}
function M.file(name)
  files[name] = files[name] or assert(fs.read_file(fs.join(M.dir(), name)), "Missing " .. fs.join("lyn/dev/ui", name))
  return files[name]
end

-- In one pass, so a value that has another placeholder's name in it stays as it is
function M.fill(name, values)
  return (M.file(name):gsub("__%u[%u_]-__", values))
end

local HEX = { ["<"] = "\\u003C", [">"] = "\\u003E", ["&"] = "\\u0026", ["'"] = "\\u0027" }

-- JSON that can stand in a <script> and in an attribute; text that isn't UTF-8 gets U+FFFD, never an empty value
function M.script_json(value)
  return (json.encode(value)
    :gsub("\\(.)", function(c) if c == '"' then return "\\u0022" end end)
    :gsub("[<>&']", HEX)
    :gsub("\226\128\168", "\\u2028"):gsub("\226\128\169", "\\u2029"))
end

function M.studio()
  return M.fill("studio.html", { __STUDIO_GRAPH_JS__ = M.file("studio-graph.js") })
end

local function admin(name, title, prefix, more)
  more.__BASE_JSON__ = M.script_json(prefix)
  more.__ADMIN_TITLE__ = str.escape_html(str.utf8_sanitize(title))
  more.__ADMIN_PREFIX__ = str.escape_html(prefix)
  return M.fill(name, more)
end

function M.admin(title, prefix) return admin("admin.html", title, prefix, {}) end

-- login: { studioUrl = string or nil, devAccounts = { { id, name, email, role } } }
function M.admin_login(title, prefix, login)
  return admin("admin-login.html", title, prefix, {
    __LOGIN_JSON__ = M.script_json({
      studioUrl = login.studioUrl or json.null,
      devAccounts = json.array(login.devAccounts or {}),
      openAtLocalhost = login.openAtLocalhost,
    }),
  })
end

function M.admin_forbidden(title, prefix, reason)
  return admin("admin-forbidden.html", title, prefix, { __REASON__ = str.escape_html(str.utf8_sanitize(reason)) })
end

return M
