-- Node.js headless Fake-DOM browser E2E runner for testing compiled .lynl hydration & interactions.
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")
local crypto = require("lyn.util.crypto")

local M = {}
M.__index = M

local function repo_root()
  local info = debug.getinfo(1, "S")
  local p = info and info.source or ""
  if p:sub(1, 1) == "@" then p = p:sub(2) end
  return fs.realpath(fs.join(fs.dirname(p), "..", "..", "..")) or fs.cwd()
end

function M.new(app)
  return setmetatable({
    app = app,
    root = repo_root(),
  }, M)
end

-- Render a page via App and execute a JS test script against it inside tests/js/fake-browser.js
function M:visit_and_run(path, js_assertions)
  local AppTester = require("lyn.testing.app_tester")
  local tester = AppTester.new(self.app)
  local res = tester:get(path)
  local tmp_dir = fs.mkdtemp("lyn-e2e")
  local tmp_html = fs.join(tmp_dir, "page.html")
  local tmp_js = fs.join(tmp_dir, "run.cjs")
  fs.write_atomic(tmp_html, res.body or "")

  local runner = string.format([[
const fs = require('node:fs');
const assert = require('node:assert/strict');
const { installBrowser, settle } = require(%q);

(async () => {
  const html = fs.readFileSync(%q, 'utf8');
  const browser = installBrowser({ [%q]: { status: 200, headers: { 'Content-Type': 'text/html' }, body: html } }, %q);
  browser.start(%q);
  const { document, $, $$ } = browser;
  %s
  console.log(JSON.stringify({ ok: true, text: document.body.textContent }));
})().catch((e) => { console.error(e); process.exit(1); });
]], fs.join(self.root, "tests", "js", "fake-browser.js"), tmp_html, path, path, fs.join(self.root, "runtime", "dist", "lyn.js"), js_assertions or "")

  fs.write_atomic(tmp_js, runner)
  -- B3: a real exit status (LuaJIT's popen():close() is always true), a timeout, and a clear error without node.
  local ChildProcess = require("lyn.util.child_process")
  local ok_run, res_or_err = pcall(ChildProcess.run, { M.node_binary or "node", tmp_js }, { timeout = M.timeout or 60 })
  fs.rm_rf(tmp_dir)
  if not ok_run then
    error("BrowserSession needs Node.js: " .. tostring(res_or_err), 2)
  end
  local output = res_or_err.output
  if res_or_err.timed_out then
    return false, "node timed out after " .. tostring(M.timeout or 60) .. "s\n" .. output
  end
  if res_or_err.code ~= 0 then
    return false, output
  end
  local dec = json.decode(output:match("(%b{})%s*$") or "{}")
  return true, dec or { ok = true, raw = output }
end

return M
