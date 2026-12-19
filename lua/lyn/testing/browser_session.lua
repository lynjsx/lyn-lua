-- A page of the app in a small browser made for tests (Node.js, tests/js/): the real HTML, the page's own JavaScript,
-- and a fetch() that reaches the app, so server functions, live() and navigation work. The app answers in this
-- process, so the test and the browser see the same database, fakes and signed-in user.
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

local M = {}
M.__index = M

M.port = 0 -- where the app listens while a page is open: 0 is any free port

local function repo_root()
  local info = debug.getinfo(1, "S")
  local p = info and info.source or ""
  if p:sub(1, 1) == "@" then p = p:sub(2) end
  return fs.realpath(fs.join(fs.dirname(p), "..", "..", "..")) or fs.cwd()
end

-- tester: an AppTester whose cookies the browser shares (default: a new one)
function M.new(app, tester)
  return setmetatable({
    app = app,
    tester = tester or require("lyn.testing.app_tester").new(app),
    root = repo_root(),
  }, M)
end

function M:acting_as(user)
  self.tester:acting_as(user)
  return self
end

local RUNNER = [[
const fs = require('node:fs');
const assert = require('node:assert/strict');
const { installBrowser, settle } = require(%s);
const { serverFetch, until } = require(%s);

(async () => {
  const origin = %s;
  const cookies = JSON.parse(%s);
  const start = origin + %s;
  const load = serverFetch(origin, cookies, () => start);
  const res = await load(start);
  const at = new URL(res.url);
  const here = at.pathname + at.search;
  const page = { status: 200, headers: Object.fromEntries(res.headers), body: await res.text() };
  if (!/<html|<body/i.test(page.body)) throw new Error('GET ' + here + ' gave ' + res.status + ' and no page: ' + page.body.slice(0, 300));
  const browser = installBrowser({ [here]: page }, here, origin);
  const send = serverFetch(origin, cookies, () => global.location.href);
  global.fetch = (url, opts) => {
    const u = new URL(url, global.location.href);
    browser.fetches.push({ url: u.pathname + u.search, headers: (opts && opts.headers) || {} });
    return send(url, opts);
  };
  browser.start(%s);
  const { $, $$ } = browser;
  const document = browser.document;
  const status = res.status;
  %s
  fs.writeFileSync(%s, JSON.stringify({ ok: true, status, text: global.document.body.textContent, url: global.location.href.slice(origin.length), cookies }));
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
]]

-- Opens `path` and runs a piece of JavaScript in it (async; assert, $, $$, document, browser, settle and until are
-- there). Returns true and { text, url, status }, or false and what went wrong.
function M:visit_and_run(path, js_assertions)
  local ChildProcess = require("lyn.util.child_process")
  local Process = require("lyn.util.process")
  local DevServer = require("lyn.http.dev_server")
  local node = ChildProcess.which(M.node_binary or "node")
  if not node then
    error("BrowserSession needs Node.js: '" .. tostring(M.node_binary or "node") .. "' was not found", 2)
  end
  local dir = fs.mkdtemp("lyn-e2e")
  local script, result, output = fs.join(dir, "run.cjs"), fs.join(dir, "result.json"), fs.join(dir, "output")
  local server = DevServer.new(self.app, { host = "127.0.0.1", port = M.port, quiet = true })
  local pid, code
  local timeout = M.timeout or 60
  local ok, err = pcall(function()
    server:bind()
    local values = {
      fs.join(self.root, "tests", "js", "fake-browser.js"), fs.join(self.root, "tests", "js", "server-fetch.js"),
      "http://localhost:" .. server.bound_port, json.encode(next(self.tester.cookies) and self.tester.cookies or json.object({})),
      path, fs.join(self.root, "runtime", "dist", "lyn.js"),
    }
    for i, v in ipairs(values) do values[i] = json.encode(v) end
    values[7], values[8] = js_assertions or "", json.encode(result)
    fs.write_atomic(script, RUNNER:format(unpack(values)))
    pid = Process.spawn({ "/bin/sh", "-c", 'exec "$0" "$1" >"$2" 2>&1 </dev/null', node, script, output })
    local deadline = fs.hrtime_ms() + timeout * 1000
    repeat
      server:step(10)
      code = Process.exited(pid)
    until code or fs.hrtime_ms() > deadline
  end)
  if pid and not code then Process.stop(pid, 0) end
  server:stop()
  local said, raw = fs.read_file(output) or "", fs.read_file(result)
  fs.rm_rf(dir)
  if not ok then error(err, 0) end
  if not code then return false, "node timed out after " .. tostring(timeout) .. "s\n" .. said end
  if code ~= 0 or not raw then return false, said end
  local info = json.decode(raw)
  self.tester.cookies = {}
  for k, v in pairs(info.cookies or {}) do self.tester.cookies[k] = v end
  info.cookies = nil
  info.output = said
  return true, info
end

return M
