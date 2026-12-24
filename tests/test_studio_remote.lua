-- Studio's Remote Library: components from a GitHub repository, which is a stranger's text and code all the way.
-- GitHub is a table of files here; nothing goes to the network.
local T = require("harness")
local S = require("support")
local Sockets = require("sockets")
local Lyn = require("lyn")
local RemoteDemo = require("lyn.dev.remote_demo")
local RemoteRegistry = require("lyn.ui.remote_registry")
local crypto = require("lyn.util.crypto")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

local SHA, OLD = ("a1"):rep(20), ("b2"):rep(20)
local REPO = "lynjsx/lua-component"
local BADGE = "-- @param text string\nfunction Badge(text)\n  local n = state(1)\n  return <b onClick={function() n = n + 1 end}>{text}{n}</b>\nend\n"
local DEMO = 'function Demo()\n  return <section><Badge text="hello" /></section>\nend\n'

local REGISTRY = { components = {
  { name = "Badge", version = "1.2.0", description = "A badge", category = "Display", tags = { "ui", "Small", { 1 } },
    contributor = { name = "Zoë", website = "https://example.com/z", date = "2026-01-02" }, file = "components/Badge.lynl",
    demo = "demos/Badge.lynl", docs = "docs/Badge.md", image = "img/badge.png" },
  { name = "</script><b>", website = "javascript:alert(1)", description = 'say "hi" ☕\n', file = "/x/Evil.lynl", image = "img/a.exe",
    demo = "../../etc/passwd" },
  { name = "Escapes", file = "../../../etc/passwd.lynl" },
  { name = "No file" }, "junk", 5, json.null,
  { name = "Pack", file = "bundles/Pack.lyn-ui.json" },
} }

-- files: path -> text, at `commit`; answers: a part of a URL -> what GitHub says to it instead
local function github(files, answers, commit)
  local asked = {}
  RemoteRegistry.use_fetcher(function(url)
    asked[#asked + 1] = url
    for part, answer in pairs(answers or {}) do
      if url:find(part, 1, true) then
        if type(answer) == "function" then return answer(url) end
        return answer
      end
    end
    if url:find("/commits/", 1, true) then return { status = 200, body = json.encode({ sha = commit or SHA }) } end
    if url:find("/git/trees/", 1, true) then
      local tree = {}
      for path in pairs(files) do tree[#tree + 1] = { path = path, type = "blob" } end
      table.sort(tree, function(a, b) return a.path < b.path end)
      return { status = 200, body = json.encode({ tree = tree }) }
    end
    local ref, path = url:match("^https://raw%.githubusercontent%.com/[^/]+/[^/]+/(%x+)/(.+)$")
    local body = ref and files[path]
    return { status = body and 200 or 404, body = body or "404: Not Found" }
  end)
  return asked
end

local function files()
  return {
    ["registry.json"] = json.encode(REGISTRY), ["components/Badge.lynl"] = BADGE, ["demos/Badge.lynl"] = DEMO,
    ["docs/Badge.md"] = "# Badge\n", ["x/Evil.lynl"] = "function Evil()\n  return <p>",
    ["bundles/Pack.lyn-ui.json"] = json.encode({ schema = "lyn-ui/v1", name = "Pack", version = "3.0.0", license = "MIT",
      source = "function Pack()\n  return <i>pack</i>\nend\n" }),
  }
end

local PAGE = { ["ui/pages/index.lynl"] = "function HomePage()\n  return <p>home</p>\nend\n" }

local function with_remote(fn, more)
  local all = {}
  for k, v in pairs(PAGE) do all[k] = v end
  for k, v in pairs(more or {}) do all[k] = v end
  local ok, err = pcall(S.with_app, all, fn)
  RemoteRegistry.use_fetcher(nil)
  if not ok then error(err, 0) end
end

T.test("ui/remote: what a registry.json lists, cleaned", function()
  with_remote(function(t)
    local asked = github(files())
    T.same(t:get("/_lyn/studio/api/ui/remote").status, 403, "asking GitHub needs the header")
    T.same(#asked, 0)
    local d = S.studio(t, "ui/remote"):assert_ok():json()
    T.same({ d.repo, d.branch, d.commit, d.source, d.empty, d.cached }, { REPO, "main", SHA, "registry.json", false, false })
    T.same({ d.componentsDir, d.componentsNamespace, #d.items }, { "ui/components", "ui.components", 3 })
    T.same(d.items[1], { name = "Badge", version = "1.2.0", description = "A badge", category = "Display", author = "Zoë",
      website = "https://example.com/z", contributedAt = "2026-01-02", tags = { "ui", "Small" }, file = "components/Badge.lynl",
      demo = "demos/Badge.lynl", docs = "docs/Badge.md", faq = json.null, image = "img/badge.png",
      imageUrl = "https://raw.githubusercontent.com/" .. REPO .. "/" .. SHA .. "/img/badge.png", kind = "lyn", installed = false })
    local evil = d.items[2]
    T.same({ evil.name, evil.website, evil.demo, evil.image, evil.file, evil.author }, { "</script><b>", json.null, json.null, json.null, "x/Evil.lynl", "lynjsx" })
    T.same(d.items[3].kind, "bundle")
    T.same(d.categories, { "Display", "General" })
    T.same(d.tags, { "small", "ui" })
    local before = #asked
    d = S.studio(t, "ui/remote"):json()
    T.same({ d.cached, #asked }, { true, before })
    d = S.studio(t, "ui/remote?refresh=1"):json()
    T.same({ d.cached, #asked > before }, { false, true })
  end)
end)

T.test("ui/remote: a repository without a registry.json, by its folders", function()
  with_remote(function(t)
    local list = { ["registry.json"] = nil }
    for _, path in ipairs({ "components/Card/component/Card.lynl", "components/Card/demo/Demo.lynl", "components/Card/docs/a.md",
      "components/Card/preview/a.svg", "components/data-view/Grid/component/Grid.lynl", "components/data-view/Grid/faq/f.md",
      "loose/Thing.lynl", "Root.lynl", "README.md", "src/main.lua", "components/bad name/component/B.lynl",
      "components/Empty/docs/a.md" }) do list[path] = "x" end
    github(list)
    local d = S.studio(t, "ui/remote?repo=someone/parts&branch=dev/x"):assert_ok():json()
    T.same({ d.source, d.branch, #d.items }, { "github-tree", "dev/x", 5 })
    local by = {}
    for _, i in ipairs(d.items) do by[i.name] = i end
    T.same({ by.Card.file, by.Card.demo, by.Card.docs, by.Card.image, by.Card.author, by.Card.category },
      { "components/Card/component/Card.lynl", "components/Card/demo/Demo.lynl", "components/Card/docs/a.md",
        "components/Card/preview/a.svg", "someone", "Components" })
    T.same(by.Grid.faq, "components/data-view/Grid/faq/f.md")
    T.same({ by.Thing.category, by.Root.category, by.Root.website, by.Card.website }, { "Loose", "General", "https://github.com/someone", "https://github.com/someone" })
  end)
end)

T.test("ui/remote: GitHub can't be reached, limits us, or answers junk", function()
  with_remote(function(t)
    local function answer(answers, uri)
      github({}, answers)
      return S.studio(t, "ui/remote?refresh=1" .. (uri or ""))
    end
    for _, case in ipairs({
      { { ["/commits/"] = function() return nil end }, "Failed to fetch" },
      { { ["/commits/"] = { status = 403, body = '{"message":"rate limit"}' } }, "60 requests an hour" },
      { { ["/commits/"] = { status = 429, body = "" } }, "try again later" },
      { { ["/commits/"] = { status = 200, body = "<html>" } }, "to a commit" },
      { { ["/commits/"] = { status = 200, body = '{"sha":{"a":1}}' } }, "to a commit" },
      { { ["/commits/"] = { status = 200, body = '{"sha":"main"}' } }, "to a commit" },
      { { ["/commits/"] = { status = 301, body = "" } }, "has moved on GitHub" },
      { { ["/commits/"] = { status = 500, body = "" } }, "HTTP 500" },
      { { ["/git/trees/"] = { status = 403, body = "" } }, "60 requests an hour" },
      { { ["/git/trees/"] = { status = 200, body = "nope" } }, "isn't JSON" },
      { { ["registry.json"] = { status = 200, body = ("x"):rep(RemoteRegistry.MAX_FILE_BYTES + 1) } }, "is larger than" },
    }) do
      local r = answer(case[1])
      T.same(r.status, 500, case[2])
      T.contains(r:json().error, case[2])
    end
    -- Not there or without a commit: a list with nothing in it, not an error
    for _, status in ipairs({ 404, 409, 422 }) do
      local d = answer({ ["/commits/"] = { status = status, body = "" } }):assert_ok():json()
      T.same({ d.empty, d.commit, #d.items }, { true, json.null, 0 })
    end
    T.same(answer({ ["/git/trees/"] = { status = 404, body = "" } }):assert_ok():json().empty, true)
    T.same(answer({ ["/git/trees/"] = { status = 200, body = '{"tree":[1,{"type":"blob"},{"type":"blob","path":"../x.lynl"}]}' } }):json().items, {})
    T.same(#answer({ ["registry.json"] = { status = 200, body = "[]" } }):json().items, 0)
    for _, repo in ipairs({ "nope", "a/b/c", "../x", "a/..", "a b/c", "x/%0d%0aHost:y", ("a"):rep(300) .. "/b" }) do
      T.contains(answer(nil, "&repo=" .. repo):json().error, "Invalid GitHub repository", repo)
    end
    for _, branch in ipairs({ "a..b", "a%20b", "%00", ("a"):rep(300) }) do
      T.contains(answer(nil, "&branch=" .. branch):json().error, "Invalid branch name", branch)
    end
  end)
end)

T.test("ui/remote/preview: a file as it is at the commit", function()
  with_remote(function(t)
    local asked = github(files())
    local function preview(q) return S.studio(t, "ui/remote/preview?" .. q) end
    local d = preview("file=components/Badge.lynl"):assert_ok():json()
    T.same(d, { file = "components/Badge.lynl", kind = "lyn", source = BADGE, bundle = json.null, repo = REPO, branch = "main",
      commit = SHA, url = "https://raw.githubusercontent.com/" .. REPO .. "/" .. SHA .. "/components/Badge.lynl",
      sha256 = crypto.sha256(BADGE) })
    T.same(preview("file=docs/Badge.md"):json().kind, "markdown")
    d = preview("file=/bundles/Pack.lyn-ui.json"):json()
    T.same({ d.kind, d.bundle.name, d.source:sub(1, 13) }, { "bundle", "Pack", "function Pack" })
    T.same(preview("branch=" .. OLD .. "&file=components/Badge.lynl"):json().commit, OLD)
    T.contains(asked[#asked], OLD)
    T.same(preview("").status, 400)
    for _, bad in ipairs({ "../a.lynl", "a.lua", "a%00.lynl", "a%5cb.lynl", ".env" }) do
      T.contains(preview("file=" .. bad):json().error, "Invalid remote component file path", bad)
    end
    T.contains(preview("file=gone.lynl"):json().error, "HTTP 404")

    -- The file server fails: the API has the file too
    github({}, { ["raw.githubusercontent"] = { status = 503, body = "" },
      ["/contents/"] = { status = 200, body = json.encode({ content = crypto.base64_encode(BADGE):sub(1, 20) .. "\n" .. crypto.base64_encode(BADGE):sub(21) }) } })
    T.same(preview("file=components/Badge.lynl"):json().source, BADGE)
    github({}, { ["raw.githubusercontent"] = { status = 503, body = "" }, ["/contents/"] = { status = 404, body = "" } })
    T.contains(preview("file=components/Badge.lynl"):json().error, "HTTP 503")
    github({}, { ["/commits/"] = { status = 404, body = "" } })
    T.contains(preview("file=components/Badge.lynl"):json().error, "has no branch or commit 'main'")
  end)
end)

T.test("ui/remote/install: the commit that was looked at, and the lock file", function()
  with_remote(function(t, app, dir)
    github(files())
    local function install(body) return S.studio(t, "ui/remote/install", body) end
    T.same(install({}).status, 400)
    for _, commit in ipairs({ "main", "abc123", SHA:upper(), SHA .. "0", " " .. SHA }) do
      T.same(install({ file = "components/Badge.lynl", commit = commit }).status, 422, commit)
    end
    local d = install({ file = "components/Badge.lynl", commit = OLD }):assert_ok():json()
    local written = fs.read_file(dir .. "/ui/components/Badge.lynl")
    T.same(d, { ok = true, path = "ui/components/Badge.lynl", namespace = "ui.components", commit = OLD, sha256 = crypto.sha256(written) })
    local lock = json.decode(fs.read_file(dir .. "/lyn-ui.lock.json"))
    local entry = lock.components["ui/components/Badge.lynl"]
    T.same({ entry.repo, entry.commit, entry.file, entry.sourceSha256 }, { REPO, OLD, "components/Badge.lynl", crypto.sha256(BADGE) })
    T.same(S.studio(t, "ui/remote"):json().items[1].installed, true)
    T.contains(install({ file = "components/Badge.lynl", commit = OLD }):json().error, "already exists")
    T.same(install({ file = "components/Badge.lynl", commit = OLD, force = true }).status, 200)
    T.same(install({ file = "bundles/Pack.lyn-ui.json" }):assert_ok():json().path, "ui/components/Pack.lynl")
    T.contains(install({ file = "x/Evil.lynl" }):json().error, "ui/components/Evil.lynl:")
    T.same(fs.exists(dir .. "/ui/components/Evil.lynl"), false)
    T.contains(install({ file = "docs/Badge.md" }):json().error, "component files can be installed")
    local big = files()
    big["components/Big.lynl"] = "function Big()\n  return <b>x</b>\nend\n" .. ("-- a comment\n"):rep(16000)
    github(big)
    T.contains(install({ file = "components/Big.lynl" }):json().error, "Big is larger than 200,000 bytes")
    T.same(fs.exists(dir .. "/ui/components/Big.lynl"), false)
    T.same(S.studio(t, "diagnostics"):json().problems, {})

    -- The same commit with other bytes was changed on the way
    local changed = files()
    changed["components/Badge.lynl"] = BADGE .. "-- more\n"
    github(changed)
    T.contains(install({ file = "components/Badge.lynl", commit = OLD, force = true }):json().error, "doesn't match the sha256")
    T.same(fs.read_file(dir .. "/ui/components/Badge.lynl"), written)

    T.same(RemoteRegistry.verify_lock(app.project), {})
    fs.write_file(dir .. "/ui/components/Badge.lynl", "changed")
    os.remove(dir .. "/ui/components/Pack.lynl")
    T.same(RemoteRegistry.verify_lock(app.project), { ["ui/components/Badge.lynl"] = "modified", ["ui/components/Pack.lynl"] = "missing" })
    -- An empty one lists nothing yet
    fs.write_file(dir .. "/lyn-ui.lock.json", " \n")
    T.same(RemoteRegistry.verify_lock(app.project), {})
    T.same(install({ file = "bundles/Pack.lyn-ui.json" }).status, 200)
    T.same(RemoteRegistry.verify_lock(app.project), {})
    -- A lock file that can't be read is not written over
    for _, junk in ipairs({ "{", "[]", '{"components":[1]}', '{"components":{"a":5}}' }) do
      fs.write_file(dir .. "/lyn-ui.lock.json", junk)
      T.contains(install({ file = "components/Badge.lynl", force = true }):json().error, "is not a Lyn UI lock file")
      T.same(fs.read_file(dir .. "/lyn-ui.lock.json"), junk)
    end
  end)
end)

-- ---------------------------------------------------------------------------------------------------------------
-- Demos
-- ---------------------------------------------------------------------------------------------------------------

local FRAME = { ["Sec-Fetch-Site"] = "same-origin", ["Sec-Fetch-Dest"] = "iframe" }

T.test("ui/remote/demo: the component running, in a page with an origin of its own", function()
  with_remote(function(t)
    github(files())
    local function demo(q) return t:get("/_lyn/studio/api/ui/remote/demo?" .. q, FRAME) end
    local r = demo("file=components/Badge.lynl&demo=demos/Badge.lynl"):assert_ok()
    T.contains(r.body, "<!doctype html>")
    T.contains(r.body, "hello")
    T.same(r:header("content-security-policy"), "sandbox allow-scripts; frame-ancestors 'self'; form-action 'none'; base-uri 'none'")
    T.same(r:header("x-frame-options"), "SAMEORIGIN")
    T.same(r:header("cache-control"), "no-store")
    T.same(demo("file=components/Badge.lynl").status, 400)
    for q, why in pairs({ ["file=x/Evil.lynl&demo=demos/Badge.lynl"] = "demo.lynl", ["file=gone.lynl&demo=demos/Badge.lynl"] = "HTTP 404",
      ["file=components/Badge.lynl&demo=components/Badge.lynl"] = "no component named Demo" }) do
      r = demo(q)
      T.same(r.status, 500, q)
      T.contains(r.body, why)
      T.contains(r:header("content-type"), "text/plain")
      T.contains(r:header("content-security-policy"), "sandbox")
    end
  end)
end)

local function demo_of(lua, opts)
  return RemoteDemo.render("function Badge()\n  return <b>b</b>\nend", "function Demo()\n" .. lua .. "\n  return <p>{tostring(x)}</p>\nend", "T", opts)
end

T.test("a demo's code gets no files, programs, environment, FFI or bytecode", function()
  -- (a function that works, as a component can have it in its source)
  local BYTECODE = string.dump(function() return 1 end):gsub(".", function(c) return ("\\%03d"):format(c:byte()) end)
  T.contains(demo_of("local x = load('return 5')()"), ">5</p>", "text is fine")
  S.with_env({ LYN_DEMO_SECRET = "top-secret" }, function()
    for what, code in pairs({
      io = "local x = type(io)", execute = "local x = type(os.execute)", getenv = "local x = type(os.getenv)",
      ffi = "local ok, m = pcall(require, 'ffi')\n  local x = ok and pcall(function() return m.C.getpid() end) and 'got' or 'nil'",
      registry = "local x = type(debug.getregistry)", dump = "local x = type(string.dump)", loadfile = "local x = type(loadfile)",
      dofile = "local x = type(dofile)", module = "local x = type(package)", setfenv = "local x = type(setfenv)",
      getfenv = "local x = type(getfenv)",
      fs = "local x = pcall(function() return require('lyn.util.fs').read_file('/etc/passwd') end) and 'got' or 'nil'",
      bytecode = "local x = load(\"" .. BYTECODE .. "\") and 'got' or 'nil'",
      bytecode_text = "local x = loadstring(\"" .. BYTECODE .. "\") and 'got' or 'nil'",
    }) do
      T.contains(demo_of(code), ">nil</p>", what)
    end
  end)
end)

T.test("while a demo's code runs, the operating system opens nothing for it", function()
  local Process = require("lyn.util.process")
  local spawn_apart = Process.spawn_apart
  -- Asked by the process itself, with everything a demo's own code doesn't have, when the page is done
  local PROBE = [[
    local ffi, exit = require("ffi"), os.exit
    ffi.cdef("int socket(int, int, int); int execv(const char *, char *const *);")
    function os.exit(code)
      if code ~= 0 then exit(code) end
      io.stderr:write("file ", tostring(io.open("/etc/hosts")), ", own file ", tostring(io.open(arg[1] .. "/demo.json")),
        ", new file ", tostring(io.open(arg[1] .. "/new", "w")), ", connection ", ffi.C.socket(2, 1, 0) .. ", program ",
        ffi.os == "OSX" and ffi.C.execv("/bin/echo", ffi.new("char *[1]")) or -1)
      exit(1)
    end]]
  function Process.spawn_apart(argv, opts)
    return spawn_apart({ argv[1], "-e", PROBE, unpack(argv, 2) }, opts)
  end
  local said = T.err(function() demo_of("local x = os.date('%H:%M')") end)
  Process.spawn_apart = spawn_apart
  T.contains(said, "file nil, own file nil, new file nil, connection -1, program -1")
  -- And all that a page can need is there without opening anything
  T.contains(RemoteDemo.render("function Badge(text, children)\n  local n = state(1)\n  local on = state(true)\n  local label = string.upper(text) .. n\n"
    .. "  return <b onClick={function() n = n + 1; on = not on end}>{label}{on and <i>{math.floor(n / 2)}</i>}{children}</b>\nend",
    'function Demo()\n  if is_allowed("x") then return <p>no</p> end\n  Page.title("Shown")\n  return <Badge text="hello"><u>{number_format(1234.5, 1)}</u></Badge>\nend', "T"),
    "1,234.5")
end)

T.test("a demo's process gets a few variables, and none of the app's", function()
  local Process = require("lyn.util.process")
  local spawn_apart, got = Process.spawn_apart, nil
  function Process.spawn_apart(argv, opts)
    got = {}
    for name in pairs(opts.env) do got[#got + 1] = name end
    return spawn_apart(argv, opts)
  end
  local ok, err = pcall(S.with_env, { APP_KEY = ("k"):rep(32), DATABASE_URL = "x" }, function() demo_of("local x = 1") end)
  Process.spawn_apart = spawn_apart
  T.ok(ok, err)
  local allowed = { HOME = true, TMPDIR = true, LANG = true, LC_ALL = true, TZ = true, LD_LIBRARY_PATH = true, DYLD_LIBRARY_PATH = true }
  for _, name in ipairs(got) do T.ok(allowed[name], name) end
end)

T.test("a demo that runs on, prints on or fails is stopped, and says so", function()
  T.contains(T.err(function() demo_of("while true do end", { seconds = 1 }) end), "The demo")
  T.contains(T.err(function() demo_of('local x = ("x"):rep(1200000)', { max_bytes = 100000 }) end), "printed more than")
  T.contains(T.err(function() demo_of("error('broke here')") end), "broke here")
  T.contains(T.err(function() RemoteDemo.render("x", "function Demo(", "T") end), "The demo doesn't work")
  local component, demo = "function B()\n  return <b>b</b>\nend", "function Demo()\n  return <p>x</p>\nend"
  local fd = assert(fs.flock_try(RemoteDemo.lock_file(component, demo)))
  T.err(function() RemoteDemo.render(component, demo, "T", { wait = 0.1 }) end, "still running")
  fs.flock_unlock(fd)
  T.contains(RemoteDemo.render(component, demo, "T </title><b>"), "&lt;/title&gt;")
end)

-- ---------------------------------------------------------------------------------------------------------------
-- The registry for scripts
-- ---------------------------------------------------------------------------------------------------------------

T.test("the registry: renamed repositories, and commits kept for a minute", function()
  S.with_project({}, function(_, project)
    local asked = github(files())
    T.same(RemoteRegistry.resolve_commit("lyn-framework/components", ""), SHA)
    T.contains(asked[1], REPO .. "/commits/main")
    RemoteRegistry.resolve_commit(REPO, "main")
    T.same(#asked, 1)
    RemoteRegistry.clear_cache()
    RemoteRegistry.resolve_commit(REPO, "main")
    T.same(#asked, 2)
    T.same(RemoteRegistry.resolve_commit(REPO, SHA:upper()), SHA)
    T.err(function() RemoteRegistry.install(project, { file = "a.lynl", commit = "main" }) end, "Not a commit SHA")
    T.err(function() RemoteRegistry.install(project) end, "component files can be installed")
  end)
  RemoteRegistry.use_fetcher(nil)
end)

T.test("GitHub over the network: only its own answer counts, a busy one is asked again, a slow one isn't", function()
  local Outbound = require("lyn.http.outbound")
  local get, sleep, now, clock = Outbound.get, fs.sleep_ms, fs.hrtime_ms, 0
  local answers, asked, slept
  Outbound.get = function(url, opts)
    asked[#asked + 1] = { url, opts }
    local answer = table.remove(answers, 1)
    if answer.takes then clock = clock + answer.takes end
    return answer.status and answer or nil, answer.error
  end
  fs.sleep_ms = function(ms) slept[#slept + 1] = ms end
  fs.hrtime_ms = function() return clock end
  local function ask(list)
    answers, asked, slept = list, {}, {}
    RemoteRegistry.clear_cache()
    return pcall(RemoteRegistry.resolve_commit, REPO, "main")
  end
  local fine = { status = 200, body = json.encode({ sha = SHA }) }
  local ok, err = pcall(function()
    local got, sha = ask({ { error = "timed out" }, { status = 503, body = "" }, fine })
    T.same({ got, sha, #asked }, { true, SHA, 3 })
    T.same(slept, { 150, 300 })
    T.contains(asked[1][1], "https://api.github.com/repos/" .. REPO .. "/commits/main")
    T.same({ asked[1][2].max_bytes, asked[1][2].follow_redirects or false }, { RemoteRegistry.MAX_FILE_BYTES, false })
    local _, failed = ask({ { error = "no such host" }, { error = "no such host" }, { error = "no such host" } })
    T.contains(tostring(failed), "no such host")
    T.eq(#asked, 3)
    _, failed = ask({ { status = 502, body = "", takes = 3000 } })
    T.contains(tostring(failed), "502")
    T.eq(#asked, 1, "what took long isn't asked for again")
    ask({ { status = 404, body = "" } })
    T.eq(#asked, 1, "neither is what isn't there")
  end)
  Outbound.get, fs.sleep_ms, fs.hrtime_ms = get, sleep, now
  RemoteRegistry.clear_cache()
  if not ok then error(err, 0) end
end)

T.test("a lock file that can't be written is told: the component is there, its origin isn't noted", function()
  with_remote(function(_, app)
    github(files())
    local write = fs.write_atomic
    fs.write_atomic = function(path, ...)
      if path:find("lyn-ui.lock", 1, true) then return nil end
      return write(path, ...)
    end
    local ok, err = pcall(RemoteRegistry.install, app.project, { file = "components/Badge.lynl", commit = SHA })
    fs.write_atomic = write
    T.eq(ok, false)
    T.contains(tostring(err), "but could not write")
    T.eq(RemoteRegistry.install(app.project, { file = "components/Badge.lynl", commit = SHA, force = true }).commit, SHA)
  end)
end)

local SLOW_GITHUB = { ["lyn.json"] = "{}", ["ui/pages/index.lynl"] = "function HomePage()\n  return <h1>Home</h1>\nend\n",
  -- A GitHub that answers when the test has had its page (at most 60 s later)
  ["app/boot.lua"] = [[
return function()
  local json = require("lyn.util.json")
  require("lyn.ui.remote_registry").use_fetcher(function(url)
    local fs, waited = require("lyn.util.fs"), 0
    while not fs.is_file("github-answers") and waited < 60000 do fs.sleep_ms(20) waited = waited + 20 end
    if url:find("/commits/", 1, true) then return { status = 200, body = json.encode({ sha = ("a"):rep(40) }) } end
    if url:find("Big", 1, true) then return { status = 200, body = "function Big()\n  return <b>" .. ("x"):rep(3000000) .. "</b>\nend\n" } end
    return { status = 200, body = "function Badge()\n  return <b>new</b>\nend\n" }
  end)
end
]] }

T.test("the dev server answers everyone else while GitHub or a demo takes its time", function()
  S.with_project(SLOW_GITHUB, function(dir)
    local port = Sockets.free_port()
    local server = Sockets.lynlua(dir, { "serve", "--port=" .. port }, { port = port })
    local ok, err = pcall(function()
      local function ask(method_and_path, body)
        return assert(Sockets.open("127.0.0.1", port, method_and_path .. " HTTP/1.1\r\nHost: localhost:" .. port .. "\r\nX-Lyn-Studio: 1\r\n"
          .. (body and "Content-Type: application/json\r\nContent-Length: " .. #body .. "\r\n" or "") .. "Connection: close\r\n\r\n" .. (body or "")))
      end
      local commit = "&branch=" .. ("a"):rep(40)
      local waiting = ask("GET /_lyn/hmr") -- (open here when the copies are made)
      T.contains(waiting.read(5), "200 OK")
      local slow = { ask("GET /_lyn/studio/api/ui/remote/preview?file=components/Badge.lynl" .. commit),
        ask("GET /_lyn/studio/api/ui/remote/preview?file=components/Big.lynl" .. commit),
        ask("POST /_lyn/studio/api/ui/remote/install", '{"file":"components/Badge.lynl","commit":"' .. ("a"):rep(40) .. '"}') }
      local home = ask("GET /").read(30)
      T.contains(home, "<h1>Home</h1>")
      for _, request in ipairs(slow) do
        T.eq(request.read(0), "")
        T.eq(request.closed, false)
      end
      fs.write_file(dir .. "/github-answers", "")
      local badge, big, install = slow[1].read(60), slow[2].read(60), slow[3].read(60)
      T.contains(badge, "200 OK")
      T.contains(badge, "<b>new</b>")
      T.ok(#big > 1200000, "a large answer arrives whole: " .. #big)
      T.contains(big, "Connection: close")
      T.contains(install, '"ok":true')
      T.contains(fs.read_file(dir .. "/ui/components/Badge.lynl"), "<b>new</b>")
      -- What isn't allowed isn't answered apart either, and the server sees what was installed
      T.contains(ask("GET /_lyn/studio/api/ui/remote/install").read(5), "405")
      T.contains(ask("GET /_lyn/studio/api/graph").read(5), "ui.components.Badge.Badge")
      -- The copies are gone
      fs.sleep_ms(200)
      local ps = io.popen("ps -A -o ppid= -o stat= -o command=")
      for line in ps:lines() do T.ok(line:match("^%s*(%d+)") ~= tostring(server.pid), "still there: " .. line) end
      ps:close()
      waiting.close()
      for _, request in ipairs(slow) do request.close() end
    end)
    local said = server.output()
    server.stop()
    if not ok then error(tostring(err) .. "\n" .. said, 0) end
  end)
end)

T.test("no more than four requests are answered apart at a time: the fifth is the server's own", function()
  S.with_project(SLOW_GITHUB, function(dir)
    local port = Sockets.free_port()
    local server = Sockets.lynlua(dir, { "serve", "--port=" .. port }, { port = port })
    local ok, err = pcall(function()
      local function copies()
        local n, ps = 0, io.popen("ps -A -o ppid= -o stat=")
        for line in ps:lines() do
          local parent, state = line:match("^%s*(%d+)%s+(%S+)")
          if parent == tostring(server.pid) and state:sub(1, 1) ~= "Z" then n = n + 1 end
        end
        ps:close()
        return n
      end
      local slow = {}
      for i = 1, 6 do
        slow[i] = assert(Sockets.open("127.0.0.1", port, "GET /_lyn/studio/api/ui/remote/preview?file=components/Badge.lynl&branch=" .. ("a"):rep(40)
          .. " HTTP/1.1\r\nHost: localhost:" .. port .. "\r\nX-Lyn-Studio: 1\r\nConnection: close\r\n\r\n"))
      end
      local waited = 0
      while copies() < 4 and waited < 10000 do fs.sleep_ms(50) waited = waited + 50 end
      fs.sleep_ms(300)
      T.eq(copies(), 4)
      fs.write_file(dir .. "/github-answers", "")
      for i, request in ipairs(slow) do
        T.contains(request.read(60), "<b>new</b>", i)
        request.close()
      end
    end)
    local said = server.output()
    server.stop()
    if not ok then error(tostring(err) .. "\n" .. said, 0) end
  end)
end)
