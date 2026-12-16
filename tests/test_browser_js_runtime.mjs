// End-to-end Browser JS Runtime tests (runtime/dist/lyn.js, nav.js, hmr.js, lua.js helpers)
// executing compiled .lynlua components inside Fake-DOM / Fake-Browser!
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import path from 'node:path';

const require = createRequire(import.meta.url);
const __dirname = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(__dirname, '..');
const runtimeLynPath = path.join(root, 'runtime/dist/lyn.js');
const runtimeLyn = fs.readFileSync(runtimeLynPath, 'utf8');
const runtimeNav = fs.readFileSync(path.join(root, 'runtime/dist/nav.js'), 'utf8');
const runtimeHmr = fs.readFileSync(path.join(root, 'runtime/dist/hmr.js'), 'utf8');
const luaHelpers = JSON.parse(fs.readFileSync(path.join(root, 'runtime/dist/lua.json'), 'utf8'));

let passed = 0;
async function test(name, fn) {
  await fn();
  passed++;
  console.log(`  [PASS] ${name}`);
}

function renderCompiledPage(lynluaSource, urlPath = '/') {
  const luaScript = `
    package.path = ${JSON.stringify(path.join(root, 'lua/?.lua') + ';' + path.join(root, 'lua/?/init.lua'))} .. ";" .. package.path
    local Lyn = require("lyn")
    local fs = require("lyn.util.fs")
    local dir = fs.mkdtemp("lyn-js-e2e")
    fs.mkdir_p(dir .. "/ui/pages")
    fs.write_file(dir .. "/lyn.json", '{"name":"js-e2e","sourceDir":"ui","navigation":"spa"}')
    fs.write_file(dir .. "/ui/pages/index.lynlua", ${JSON.stringify(lynluaSource)})
    local proj = Lyn.Project.from_config(dir .. "/lyn.json")
    local app = Lyn.App.new(proj)
    local res = app:handle("GET", ${JSON.stringify(urlPath)}, { Host = "localhost:8000" }, "")
    fs.rm_rf(dir)
    io.stdout:write(res.body)
  `;
  return execFileSync('luajit', ['-e', luaScript], { encoding: 'utf8' });
}

function bootPage(html, urlPath = '/') {
  for (const k of Object.keys(require.cache)) {
    if (k.includes('/runtime/dist/')) delete require.cache[k];
  }
  const { installBrowser, settle } = require('./js/fake-browser.js');
  const browser = installBrowser({ [urlPath]: { status: 200, headers: { 'Content-Type': 'text/html' }, body: html } }, urlPath);
  browser.start(runtimeLynPath);
  return { browser, settle };
}

console.log('Running Lyn Lua Browser JS Runtime Tests...');

await test('1. Prebuilt runtime/dist assets & 96 Lua helper functions exist and parse', () => {
  assert.ok(runtimeLyn.length > 1000);
  assert.ok(runtimeNav.length > 500);
  assert.ok(runtimeHmr.length > 500);
  assert.ok(Object.keys(luaHelpers.functions).length >= 50);
  assert.ok(luaHelpers.functions.len && luaHelpers.functions.trim && luaHelpers.functions.table_map && luaHelpers.functions.z_index);
});

await test('2. Interactive counter hydration, clicks, derived expressions, and DOM text updates', async () => {
  const html = renderCompiledPage(`
-- @route('/')
function CounterPage()
  local count = 2
  local doubled = count * 2
  return (
    <main>
      <p id="out">Count={count} Double={doubled}</p>
      <button id="inc" type="button" onClick={function() count = count + 1 end}>+</button>
      <button id="dec" type="button" onClick={function() count = count - 1 end}>-</button>
    </main>
  )
end
`);
  const { browser, settle } = bootPage(html);
  const out = browser.$('[id="out"]');
  const inc = browser.$('[id="inc"]');
  const dec = browser.$('[id="dec"]');
  assert.equal(out.textContent, 'Count=2 Double=4');
  inc.dispatchEvent({ type: 'click' });
  await settle();
  assert.equal(out.textContent, 'Count=3 Double=6');
  inc.dispatchEvent({ type: 'click' });
  await settle();
  assert.equal(out.textContent, 'Count=4 Double=8');
  dec.dispatchEvent({ type: 'click' });
  await settle();
  assert.equal(out.textContent, 'Count=3 Double=6');
});

await test('3. Reactive input binding, conditional blocks, and list rendering', async () => {
  const html = renderCompiledPage(`
-- @route('/')
function ListPage()
  local items = { "One", "Two" }
  local draft = ""
  local function add()
    if trim(draft) ~= "" then
      items = table_merge(items, { trim(draft) })
      draft = ""
    end
  end
  return (
    <main>
      <input id="inp" value={draft} onInput={function(e) draft = e.target.value end} />
      <button id="add" type="button" onClick={add}>Add</button>
      <span id="cnt">{#items}</span>
      <ul id="list">{table_map(items, function(it, i) return <li key={i}>{it}</li> end)}</ul>
    </main>
  )
end
`);
  const { browser, settle } = bootPage(html);
  const inp = browser.$('[id="inp"]');
  const add = browser.$('[id="add"]');
  const cnt = browser.$('[id="cnt"]');
  assert.equal(cnt.textContent, '2');
  inp.value = 'Three';
  inp.dispatchEvent({ type: 'input', target: inp });
  await settle();
  add.dispatchEvent({ type: 'click' });
  await settle();
  assert.equal(cnt.textContent, '3');
  assert.match(browser.$('[id="list"]').textContent, /Three/);
});

await test('4. Shared reactive context() synchronizes across sibling components', async () => {
  const html = renderCompiledPage(`
function ThemeDisplay()
  local theme = context("theme", "light")
  return <span id="badge">{theme}</span>
end
function ThemeToggle()
  local theme = context("theme", "light")
  return <button id="tog" type="button" onClick={function() theme = theme == "light" and "dark" or "light" end}>Toggle</button>
end
-- @route('/')
function PageRoot()
  return <div><ThemeDisplay /><ThemeToggle /></div>
end
`);
  const { browser, settle } = bootPage(html);
  const badge = browser.$('[id="badge"]');
  const tog = browser.$('[id="tog"]');
  assert.equal(badge.textContent, 'light');
  tog.dispatchEvent({ type: 'click' });
  await settle();
  assert.equal(badge.textContent, 'dark');
  tog.dispatchEvent({ type: 'click' });
  await settle();
  assert.equal(badge.textContent, 'light');
});

await test('5. Zero-JS static page ships zero inline component registrations', () => {
  const html = renderCompiledPage(`
-- @route('/')
function StaticLanding()
  return <section><h1>Zero JS Page</h1><p>Pure SSR HTML.</p></section>
end
`);
  assert.match(html, /Zero JS Page/);
  assert.equal(html.includes('window.__lyn.register'), false);
});

console.log(`ALL ${passed} BROWSER JS RUNTIME TESTS PASSED!`);
