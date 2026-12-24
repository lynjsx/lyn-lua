-- What an error tells (its message, file, source, stack, SQL, headers) is for a visitor at this computer only, and
-- without passwords for them too.
local T = require("harness")
local S = require("support")
local Lyn = require("lyn")
local ErrorPage = require("lyn.dev.error_page")
local Mask = require("lyn.dev.mask")
local Request = require("lyn.http.request")
local ServerRegistry = require("lyn.runtime.server_registry")
local TestResponse = require("lyn.testing.test_response")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

local X = Mask.TEXT
local FILES = {
  ["ui/pages/boom.lynl"] = [[
function BoomPage()
  local rows = require("lyn.db.db").connection():query("SELECT 'q-word' AS password_is WHERE 'password=q-secret' <> ''")
  error("the-message for redis://app:pw-secret@cache with hunter2-mail") -- the-source-line
  return <p>{#rows}</p>
end
]],
  ["ui/api/fail.lynl"] = [[
function fail_call()
  error("the-message for redis://app:pw-secret@cache")
end

function odd_answer()
  return { f = print }
end

-- @route('GET', '/api/fail')
function api_fail()
  error("the-message for redis://app:pw-secret@cache")
end

function wants(n)
  require("lyn.runtime.rpc_error").raise("This one is meant for the visitor", 409)
end
]],
  ["ui/pages/index.lynl"] = [[
function HomePage()
  return <button onClick={function() fail_call() odd_answer() wants(1) end}>Go</button>
end
]],
}

local TELLS = { "the-message", "the-source-line", "boom.lynl", "fail.lynl", "LuaError", "traceback", "SELECT" }
local REMOTE = {
  { "192.0.2.7" }, { "" }, { "2001:db8::1" }, { "192.0.2.7", { ["X-Forwarded-For"] = "127.0.0.1" } },
  { "127.0.0.1", { ["X-Forwarded-For"] = "192.0.2.7" } },
}

local function ask(app, peer, uri, headers, body)
  local all = { Host = "localhost" }
  for name, value in pairs(headers or {}) do all[name] = value end
  return TestResponse.new(app:handle(Request.new({ method = body and "POST" or "GET", uri = uri, headers = all, body = body,
    raw_peer = peer })))
end

local function rpc(app, peer, headers, body)
  local all = { ["Content-Type"] = "application/json", ["X-Lyn-RPC"] = "1" }
  for name, value in pairs(headers or {}) do all[name] = value end
  return ask(app, peer, "/_lyn/rpc", all, json.encode(body))
end

-- fn(app), once with hot reloading and once with debug only; the reports go to the list `reported`
local function with_error_app(fn)
  for _, mode in ipairs({ "hot", "debug" }) do
    S.with_app(FILES, function(_, _, dir)
      local app = Lyn.App.new(Lyn.Project.from_config(fs.join(dir, "lyn.json")))
      local reported = {}
      Lyn.Db.connect("sqlite::memory:")
      if mode == "hot" then app:hot() end
      ServerRegistry.configure({ debug = mode == "debug", error_reporter = function(err) reported[#reported + 1] = tostring(err) end })
      local ok, err = pcall(S.with_env, { MAIL_PASSWORD = "hunter2-mail" }, function() fn(app, reported, mode) end)
      ServerRegistry.configure({ debug = false, error_reporter = false })
      if not ok then error(err, 0) end
    end)
  end
end

local function says_nothing(res, where)
  T.eq(res.status, 500, where)
  for _, text in ipairs(TELLS) do T.ok(not res.body:find(text, 1, true), where .. " tells " .. text) end
end

T.test("a page: the source line for this computer, one plain sentence for everybody else", function()
  with_error_app(function(app, reported, mode)
    for _, peer in ipairs({ "127.0.0.1", "::1", "::ffff:127.0.0.1" }) do
      local page = ask(app, peer, "/boom").body
      for _, text in ipairs({ "the-message for redis://" .. X .. "@cache with " .. X, "the-source-line", "boom.lynl:3", "SELECT", "Stack Trace" }) do
        T.contains(page, text, mode .. " " .. peer)
      end
      T.ok(not page:find("pw-secret", 1, true) and not page:find("hunter2", 1, true) and not page:find("q-secret", 1, true),
        "passwords in the message, the source, the stack and the SQL")
    end
    for i, who in ipairs(REMOTE) do
      local res = ask(app, who[1], "/boom", who[2])
      says_nothing(res, mode .. " " .. i)
      T.contains(res.body, "<title>Lyn error</title>", "hmr.js shows the text of a page with this title")
      T.contains(res.body, "<h1>Something went wrong</h1>\n<p>The details are in the terminal of the development server, and in a "
        .. "browser on the developer's own computer.</p>")
      local as_json = ask(app, who[1], "/boom", { Accept = "application/json", ["X-Forwarded-For"] = "192.0.2.7" })
      T.same(as_json:json(), { ok = false, error = "Internal Server Error" })
    end
    T.eq(#reported, 3 + 2 * #REMOTE, "the terminal has each of them")
    T.contains(reported[#reported], "the-message")
  end)
end)

T.test("a page that doesn't compile, and an error outside the app's own pages", function()
  with_error_app(function(app, reported, mode)
    fs.write_file(fs.join(app.project:base_dir(), "ui/pages/bad.lynl"), "function BadPage()\n  return <p>the-message\nend\n")
    app.project:refresh(true)
    T.contains(ask(app, "127.0.0.1", "/bad").body, "bad.lynl", mode)
    says_nothing(ask(app, "192.0.2.7", "/bad"), mode)
    local Session = require("lyn.auth.session")
    local start = Session.start_from_request
    Session.start_from_request = function() error("the-message of the session store") end
    local here, there = ask(app, "127.0.0.1", "/"), ask(app, "192.0.2.7", "/")
    Session.start_from_request = start
    T.contains(here.body, "the-message of the session store")
    says_nothing(there, mode)
    T.contains(reported[#reported], "the-message of the session store")
  end)
end)

T.test("server functions and API addresses: the message for this computer, without its password", function()
  with_error_app(function(app, reported, mode)
    local fail = { fn = "fail_call", args = json.array({}) }
    local here = rpc(app, "127.0.0.1", nil, fail)
    T.eq(here.status, 500)
    T.contains(here:json().error, "the-message for redis://" .. X .. "@cache", mode)
    T.contains(rpc(app, "127.0.0.1", nil, { batch = { fail } }):json().results[1].error, "the-message for redis://" .. X)
    T.contains(rpc(app, "127.0.0.1", nil, { fn = "odd_answer", args = json.array({}) }):json().error, "Could not encode")
    T.contains(ask(app, "127.0.0.1", "/api/fail"):json().error, "the-message for redis://" .. X)
    local before = #reported
    for i, who in ipairs(REMOTE) do
      for _, name in ipairs({ "fail_call", "odd_answer" }) do
        T.same(rpc(app, who[1], who[2], { fn = name, args = json.array({}) }):json(), { ok = false, error = "Internal Server Error" }, mode .. i)
      end
      T.same(rpc(app, who[1], who[2], { batch = { fail } }):json().results[1].error, "Internal Server Error")
      local api = ask(app, who[1], "/api/fail", who[2])
      says_nothing(api, mode)
      T.same(api:json(), { ok = false, error = "Internal Server Error" })
    end
    T.eq(#reported - before, 4 * #REMOTE)
    -- What an app says on purpose is for everyone
    local meant = rpc(app, "192.0.2.7", nil, { fn = "wants", args = json.array({ 1 }) })
    T.same({ meant.status, meant:json().error }, { 409, "This one is meant for the visitor" })
  end)
end)

T.test("the error page leaves out the secrets of the request", function()
  S.with_app(FILES, function(_, app)
    local req = Request.new({ method = "GET", uri = "/reset?token=url-secret&page=2", raw_peer = "127.0.0.1", headers = {
      Cookie = "c-secret", ["Set-Cookie"] = "s-secret", Authorization = "Bearer a-secret", ["Proxy-Authorization"] = "Basic p-secret",
      ["X-CSRF-Token"] = "t-secret", ["X-Api-Key"] = "k-secret", Referer = "https://app.example/reset?token=r-secret&page=1",
      ["User-Agent"] = "LynTest/1.0" } })
    local page = ErrorPage.render("login failed", app.project, req, { { sql = "ALTER USER shop SET password = 'q-secret'" } }).body
    T.ok(not page:find("%a+%-secret"), page:match("%a+%-secret"))
    T.contains(page, "ALTER USER shop SET password = " .. X)
    T.contains(page, "GET /reset?token=" .. X .. "&amp;page=2")
    T.contains(page, "https://app.example/reset?token=" .. X .. "&amp;page=1")
    T.contains(page, "LynTest/1.0", "other headers stay")
  end)
end)

T.test("headers and addresses without their secrets", function()
  for _, name in ipairs({ "cookie", "Set-Cookie", "AUTHORIZATION", "Proxy-Authorization", "x-csrf-token", "X-Api-Key", "X-Client-Secret" }) do
    T.eq(Mask.header(name, "v"), X, name)
  end
  T.eq(Mask.header("Accept", "text/html"), "text/html")
  T.eq(Mask.url("/a?page=1#token=x"), "/a?page=1#token=x", "only a query")
  T.eq(Mask.url("/a?api_key=1&x=1&reset%5Ftoken=2"), "/a?api_key=" .. X .. "&x=1&reset%5Ftoken=" .. X)
  T.eq(Mask.url("/a?token=&b"), "/a?token=&b", "nothing to hide")
  -- An address in an address
  for _, next_page in ipairs({ "/x?token=abc", "%2Fx%3Ftoken%3Dabc", "%252Fx%253Fa%253D1%2526token%253Dabc", "/x?a=1%26token=abc",
    "%2525252Fx%2525253Ftoken%2525253Dabc" }) do
    T.eq(Mask.url("/login?next=" .. next_page .. "&b=2"), "/login?next=" .. X .. "&b=2", next_page)
  end
  for _, next_page in ipairs({ "/x?page=2", "%2Fx%3Fpage%3D2", "100%25", "a%", "%2Ftoken%3Dabc", "/x?token=" }) do
    T.eq(Mask.url("/login?next=" .. next_page .. "&b=2"), "/login?next=" .. next_page .. "&b=2", next_page)
  end
end)
