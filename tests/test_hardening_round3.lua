-- Regression tests for the third hardening round: .env read before App.new's checks, and the follow-ups to round 2.
-- See feedback/hardening-round3.md. Each one fails on the code before it, unless its name says "check only".
local T = require("harness")
local Lyn = require("lyn")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local Env = require("lyn.config.env")
local Request = require("lyn.http.request")
local Response = require("lyn.http.response")
local Security = require("lyn.http.security")
local UploadedFile = require("lyn.http.uploaded_file")
local AppTester = require("lyn.testing.app_tester")
local FileCompiler = require("lyn.compiler.file_compiler")
local Db, Auth, Permissions, Queue, Live = Lyn.Db, Lyn.Auth, Lyn.Permissions, Lyn.Queue, Lyn.Live

-- ---------------------------------------------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------------------------------------------

-- The variables these tests touch. Each test starts with none of them set, and the process gets back what it had.
local ENV_KEYS = {
  "APP_ENV", "LYN_ENV", "APP_KEY", "LYN_APP_KEY", "LYN_TRUSTED_PROXIES", "LYN_PBKDF2_ITERATIONS", "LYN_REDIRECT_HOSTS",
  "LYN_ALLOWED_ORIGINS", "LYN_MAX_BODY_BYTES", "LYN_ROUND3_SEEN",
}

local function clean_env(fn)
  local saved = {}
  for _, k in ipairs(ENV_KEYS) do saved[k] = fs.getenv(k) or false; Env.unset(k) end
  Lyn.reset_all()
  local ok, err = pcall(fn)
  for _, k in ipairs(ENV_KEYS) do
    Env.unset(k)
    if saved[k] then fs.setenv(k, saved[k]) end
  end
  Lyn.reset_all()
  if not ok then error(err, 0) end
end

local PAGE = [[
-- @route('/')
function HomePage()
  return (<div>home</div>)
end
]]

local function make_project(files)
  local dir = fs.mkdtemp("lyn-round3")
  local all = { ["lyn.json"] = [[{ "name": "round3", "sourceDir": "ui", "cacheDir": ".lyn-cache" }]], ["ui/pages/index.lynl"] = PAGE }
  for rel, content in pairs(files or {}) do all[rel] = content end
  for rel, content in pairs(all) do
    if content then fs.write_file(fs.join(dir, rel), content) end
  end
  return Lyn.Project.from_config(fs.join(dir, "lyn.json")), dir
end

local function boot_error(project)
  local ok, err = pcall(Lyn.App.new, project)
  return (not ok) and tostring(err) or nil
end

local KEY = ("k"):rep(40)

-- ---------------------------------------------------------------------------------------------------------------
-- .env is read before App.new checks APP_KEY and reads the LYN_* options
-- ---------------------------------------------------------------------------------------------------------------

T.test("R3 production with APP_KEY only in .env boots (LYN_ENV from the real environment)", function()
  clean_env(function()
    fs.setenv("LYN_ENV", "production")
    local project = make_project({ [".env"] = "APP_KEY=" .. KEY .. "\n" })
    T.eq(boot_error(project), nil)
    T.eq(Env.raw("APP_KEY"), KEY)
  end)
end)

T.test("R3 LYN_TRUSTED_PROXIES, LYN_REDIRECT_HOSTS and the body limit from .env take effect", function()
  clean_env(function()
    local app = Lyn.App.new((make_project({ [".env"] = table.concat({
      "LYN_TRUSTED_PROXIES=10.0.0.0/8",
      "LYN_REDIRECT_HOSTS=pay.example.com",
      "LYN_MAX_BODY_BYTES=2048",
    }, "\n") })))
    T.ok(Security.is_trusted_proxy("10.1.2.3"), "the proxy from .env is trusted")
    local req = Request.new({ method = "GET", uri = "/", headers = { ["X-Forwarded-For"] = "203.0.113.9" },
      ip = "10.1.2.3", raw_peer = "10.1.2.3" })
    T.eq(req.ip, "203.0.113.9", "the client address behind the proxy")
    T.ok(Security.is_allowed_external_redirect("https://pay.example.com/x"))
    local res = app:handle(Request.new({ method = "POST", uri = "/", body = ("x"):rep(4096),
      headers = { ["Content-Type"] = "application/x-www-form-urlencoded" } }))
    T.eq(res.status, 413)
  end)
end)

T.test("R3 a variable in the real environment wins over .env (check only)", function()
  clean_env(function()
    fs.setenv("LYN_TRUSTED_PROXIES", "192.0.2.1")
    fs.setenv("APP_KEY", KEY)
    fs.setenv("LYN_ENV", "production")
    Lyn.App.new((make_project({ [".env"] = "LYN_TRUSTED_PROXIES=10.0.0.0/8\nAPP_KEY=short\n" })))
    T.ok(Security.is_trusted_proxy("192.0.2.1"))
    T.ok(not Security.is_trusted_proxy("10.1.2.3"), ".env replaced the real environment")
    T.eq(Env.raw("APP_KEY"), KEY)
  end)
end)

T.test("R3 a missing or short key still stops production, with the same messages", function()
  clean_env(function()
    T.contains(boot_error((make_project({ [".env"] = "LYN_ENV=production\n" }))),
      "APP_KEY is not set: production needs APP_KEY (at least 32 random bytes)")
  end)
  clean_env(function()
    T.contains(boot_error((make_project({ [".env"] = "APP_ENV=production\nAPP_KEY=too-short\n" }))),
      "APP_KEY must be at least 32 bytes in production")
  end)
  clean_env(function()
    -- bootstrap.lua that turns production on itself is checked too, after it ran
    T.contains(boot_error((make_project({ ["bootstrap.lua"] = 'require("lyn.config.env").set("LYN_ENV", "production")\n' }))),
      "APP_KEY is not set")
  end)
end)

T.test("R3 LYN_PBKDF2_ITERATIONS from .env is used: it is read when a password is hashed", function()
  clean_env(function()
    Lyn.App.new((make_project({ [".env"] = "LYN_PBKDF2_ITERATIONS=1000\n" })))
    T.contains(Auth.hash("pw"), "$pbkdf2-sha256$1000$")
    Auth.configure({ pbkdf2_iterations = 1500 })
    T.contains(Auth.hash("pw"), "$pbkdf2-sha256$1500$", "Auth.configure wins")
  end)
end)

T.test("R3 .env is loaded once before bootstrap.lua, loading it again changes nothing, lyn.json can name or turn it off", function()
  clean_env(function()
    local project, dir = make_project({
      [".env"] = "LYN_ROUND3_SEEN=from-file\n",
      ["bootstrap.lua"] = [[
local Env = require("lyn.config.env")
_G.__round3_seen = os.getenv("LYN_ROUND3_SEEN")
return function(project) Env.load(project.root .. "/.env") end
]],
    })
    project:boot() -- what CLI commands (migrate, queue:work, schedule:run) do
    T.eq(_G.__round3_seen, "from-file", "bootstrap.lua sees .env")
    fs.write_file(fs.join(dir, ".env"), "LYN_ROUND3_SEEN=changed\n")
    project:load_env()
    Lyn.App.new(project)
    Env.load(fs.join(dir, ".env"))
    T.eq(Env.get("LYN_ROUND3_SEEN"), "from-file")
    _G.__round3_seen = nil
  end)
  clean_env(function()
    local project = make_project({
      ["lyn.json"] = [[{ "name": "round3", "sourceDir": "ui", "env": false }]],
      [".env"] = "LYN_ROUND3_SEEN=yes\n",
    })
    Lyn.App.new(project)
    T.eq(Env.get("LYN_ROUND3_SEEN"), nil, '"env": false')
  end)
  clean_env(function()
    local project = make_project({
      ["lyn.json"] = [[{ "name": "round3", "sourceDir": "ui", "env": "config/app.env" }]],
      ["config/app.env"] = "LYN_ROUND3_SEEN=named\n",
    })
    Lyn.App.new(project)
    T.eq(Env.get("LYN_ROUND3_SEEN"), "named")
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- @auth(redirect=) must be a local path; a bad trusted proxy list changes nothing
-- ---------------------------------------------------------------------------------------------------------------

T.test("R3 @auth(redirect=) to another site is a compile error that lynlua check reports", function()
  local fn = "function Secret()\n  return (<div>x</div>)\nend\n"
  local route = "-- @route('/secret')\n"
  for _, target in ipairs({ "https://sso.example.com/login", "//evil.example", "/\\\\evil.example" }) do
    local ok, err = pcall(FileCompiler.compile, route .. "-- @auth(redirect='" .. target .. "')\n" .. fn, "a.lynl")
    T.ok(not ok, target .. " compiled")
    T.contains(err, "redirect must be a path on this site")
  end
  T.ok(FileCompiler.compile(route .. "-- @auth(redirect='/login?next=1')\n" .. fn, "a.lynl"))
  T.ok(FileCompiler.compile(route .. "-- @auth('admin', '/signin')\n" .. fn, "a.lynl"))
  local project = make_project({ ["ui/pages/secret.lynl"] = route .. "-- @auth('admin', 'https://sso.example.com')\n" .. fn })
  local problems = project:check()
  T.eq(#problems, 1)
  T.contains(tostring(problems[1]), "redirect must be a path on this site")
end)

T.test("R3 a bad trusted proxy entry leaves the list in force as it was", function()
  clean_env(function()
    Security.trust_proxies({ "10.0.0.0/8" })
    T.ok(not pcall(Security.trust_proxies, { "192.0.2.1", "not-an-ip" }))
    T.ok(Security.is_trusted_proxy("10.1.2.3"), "the old list is still there")
    T.ok(not Security.is_trusted_proxy("192.0.2.1"), "half of the new one isn't")
  end)
end)

