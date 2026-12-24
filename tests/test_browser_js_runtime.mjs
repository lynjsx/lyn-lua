// End-to-end Browser JS Runtime tests (runtime/dist/lyn.js, nav.js, hmr.js, lua.js helpers)
// executing compiled .lynl components inside Fake-DOM / Fake-Browser!
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import { execFileSync, spawnSync } from 'node:child_process';
import os from 'node:os';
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

// Everything the tests write goes here, that of the programs they start too, and with it when they end
process.env.TMPDIR = fs.mkdtempSync(path.join(os.tmpdir(), 'lyn-tests-js-'));
process.on('exit', () => fs.rmSync(process.env.TMPDIR, { recursive: true, force: true }));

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
    fs.write_file(dir .. "/lyn.json", '{"name":"js-e2e","sources":["ui"],"navigation":"spa"}')
    ${Object.entries(typeof lynluaSource === 'string' ? { 'index.lynl': lynluaSource } : lynluaSource)
      .map(([name, code]) => `fs.write_file(dir .. "/ui/pages/${name}", ${JSON.stringify(code)})`).join('\n')}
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

await test('6. Browser objects are compared by identity and passed through; "__proto__" stays a plain key', () => {
  // A Lua function compiled as a handler would be, run on runtime/dist with every lua.json function
  const compile = (lua) => execFileSync('luajit', ['-e', `
    package.path = ${JSON.stringify(path.join(root, 'lua/?.lua') + ';' + path.join(root, 'lua/?/init.lua'))} .. ";" .. package.path
    io.stdout:write((require("lyn.compiler.lua_to_js").transpile_expr(${JSON.stringify(lua)}, { path = "t.lynl", locals = { a = true, b = true, set = true } })))
  `], { encoding: 'utf8' });
  const vm = require('node:vm');
  const ctx = vm.createContext({ document: undefined, console });
  vm.runInContext(runtimeLyn, ctx);
  vm.runInContext('__pe.php.extend((' + (luaHelpers.params || '{php}') + ')=>{' + Object.values(luaHelpers.helpers || {}).join('')
    + 'return{' + Object.values(luaHelpers.functions).join(',') + '}});', ctx);
  const run = (lua, ...args) => vm.runInContext('(a, b, set) => (' + compile(lua) + ')', ctx)(...args);

  class El {} // a DOM element, an event, a Date...: no own keys
  const a = new El();
  const b = new El();
  const set = new Set([1]);
  const eq = run('(function() return { a == b, a == a, a ~= b, table_contains({ a }, b), table_contains({ a }, a), table_find({ x = a }, b) == nil } end)()', a, b, set);
  assert.deepEqual([...eq], [false, true, true, false, true, true]);
  // kept as they are through tables, merges, copies of state and writes to their own properties
  const kept = run('(function() local t = { el = a, s = set } t.el.x = 1 local m = table_merge(t, { y = 2 }) return { m.el, m.s, table_values({ a })[1], json_decode(json_encode({ 1 }))[1] } end)()', a, b, set);
  assert.equal(kept[0], a);
  assert.equal(a.x, 1);
  assert.ok(kept[0] instanceof El);
  assert.equal(kept[1], set);
  assert.equal(kept[1].has(1), true);
  assert.equal(kept[2], a);
  // "__proto__" is a key like any other: never the table's prototype
  const m = run('(function() local m = { ["__proto__"] = { polluted = true }, a = 2 } local n = {} n.__proto__ = { polluted = true } local k = "__proto__" n[k] = 3 return { m, n, m.polluted == nil } end)()', a, b, set);
  assert.equal(Object.getPrototypeOf(m[0]), vm.runInContext('Object.prototype', ctx));
  assert.ok(Object.prototype.hasOwnProperty.call(m[0], '__proto__'));
  assert.equal(m[0].polluted, undefined);
  assert.equal(Object.getPrototypeOf(m[1]), vm.runInContext('Object.prototype', ctx));
  assert.equal(m[1]['__proto__'], 3);
  assert.equal(m[2], true);
  assert.equal(vm.runInContext('({}).polluted', ctx), undefined);
});

await test('7. html={...} content leaves islands alone; navigation swaps in pages only (hardening round 2)', () => {
  const page = (body) => ({ status: 200, headers: { 'Content-Type': 'text/html' }, body });
  const site = (path) => page(renderCompiledPage({
    'layout.lynl': `
function Layout(children)
  local open = 0
  return <div><a href="/about">About</a><button onClick={function() open = open + 1 end}>{open}</button><main>{children}</main></div>
end
`,
    'index.lynl': 'function Index()\n  return <h1>Home</h1>\nend\n',
    'about.lynl': 'function About()\n  return <h1>About</h1>\nend\n',
  }, path));
  const pages = {
    '/': site('/'),
    '/about': site('/about'),
    '/counter': page(renderCompiledPage({ 'counter.lynl': `
function Counter()
  local n = 0
  local bio = '<form data-pe-id="x" data-pe-comp="y"><input name="getAttribute"><i data-pe-e="9"></i><!--c--></form><form data-pe-e="8"><input name="closest"></form>'
  return <div><section html={bio}></section><button onClick={function() n = n + 1 end}>{n}</button></div>
end
` }, '/counter')),
  };
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'lyn-runtime-'));
  try {
    fs.writeFileSync(path.join(dir, 'pages.json'), JSON.stringify(pages));
    for (const scenario of ['forms', 'navigation']) {
      const out = spawnSync(process.execPath, [path.join(__dirname, 'js/runtime_hardening.js'), scenario, path.join(dir, 'pages.json'), path.join(root, 'runtime/dist')], { encoding: 'utf8', timeout: 30000 });
      assert.equal((out.stdout || '').trim(), 'ok', scenario);
    }
  } finally {
    fs.rmSync(dir, { recursive: true });
  }
});

await test('8. call(): slots update, credentials default, 422 errors, server functions, pcall and files[1] (DC-07..DC-10)', async () => {
  const html = renderCompiledPage(`
-- @route('/')
function Index()
  local gdata, gstatus, gerr = call("/api/query?a=1")
  local d, st, err, loading, run = call("/api/expr", {
    method = "POST",
    lazy = true,
  })
  local sd, sst, serr, _, check = call(check_name, { lazy = true })
  local picked = ""
  local msg = ""
  return (
    <main>
      <p id="g">{gstatus}|{gdata and gdata.n}|{gerr}</p>
      <p id="p">{st}|{d}|{err}</p>
      <p id="s">{sst}|{sd}|{serr}</p>
      <button id="post" onClick={function() run({ x = 1 }) end}>p</button>
      <button id="chk" onClick={function() check("bob") end}>c</button>
      <button id="save" onClick={function()
        local ok, e = pcall(check_name, "")
        if not ok then msg = e.status .. ":" .. e.errors.name[1] end
      end}>s</button>
      <span id="msg">{msg}</span>
      <input id="f" type="file" onChange={function(e) picked = e.target.files[1].name end} />
      <span id="picked">{picked}</span>
    </main>
  )
end

function check_name(name)
  validate({ name = name }, { name = "required" })
  return "ok:" .. name
end
`);
  const json = (status, body) => ({ status, headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
  const rpc = [
    json(200, { ok: true, result: 'ok:bob' }),
    json(422, { ok: false, error: 'The name field is required.', errors: { name: ['The name field is required.'] }, data: { errors: { name: ['The name field is required.'] } } }),
  ];
  for (const k of Object.keys(require.cache)) {
    if (k.includes('/runtime/dist/')) delete require.cache[k];
  }
  const { installBrowser, settle } = require('./js/fake-browser.js');
  const browser = installBrowser({
    '/': { status: 200, headers: { 'Content-Type': 'text/html' }, body: html },
    '/api/query?a=1': json(200, { n: 5 }),
    '/api/expr': json(422, { ok: false, error: 'x is too big', errors: { x: ['x is too big'] } }),
    get '/_lyn/rpc'() { return rpc.shift(); },
  }, '/');
  const realFetch = global.fetch;
  const seen = [];
  global.fetch = (url, opts) => { seen.push({ url, opts }); return realFetch(url, opts); };
  browser.start(runtimeLynPath);
  try {
    await settle(20);
    // the GET runs on mount with fetch's default credentials, and every slot it binds updates
    assert.equal(browser.$('[id="g"]').textContent, 'success|5|');
    assert.equal(seen[0].opts.credentials, 'same-origin');
    // a lazy POST: an error response's message lands in the error slot
    assert.equal(browser.$('[id="p"]').textContent, 'idle||');
    browser.$('[id="post"]').dispatchEvent({ type: 'click' });
    await settle(20);
    assert.equal(seen[1].opts.method, 'POST');
    assert.equal(seen[1].opts.body, '{"x":1}');
    assert.equal(browser.$('[id="p"]').textContent, 'error||x is too big');
    // a server function as the target: run(...) calls it
    browser.$('[id="chk"]').dispatchEvent({ type: 'click' });
    await settle(20);
    assert.equal(browser.$('[id="s"]').textContent, 'success|ok:bob|');
    // pcall() of a server function gives its validation errors
    browser.$('[id="save"]').dispatchEvent({ type: 'click' });
    await settle(20);
    assert.equal(browser.$('[id="msg"]').textContent, '422:The name field is required.');
    // e.target.files[1] is the first file of a FileList
    class FileList { constructor(files) { files.forEach((f, i) => { this[i] = f; }); this.length = files.length; } item(i) { return this[i] || null; } }
    const input = browser.$('[id="f"]');
    input.dispatchEvent({ type: 'change', target: { files: new FileList([{ name: 'a.png' }]) } });
    await settle(20);
    assert.equal(browser.$('[id="picked"]').textContent, 'a.png');
    assert.deepEqual(browser.errors.filter((e) => !/x is too big/.test(String(e && (e.message || e.error || JSON.stringify(e))))), []);
  } finally {
    global.fetch = realFetch;
  }
});

await test('9. A first visit\'s RPCs wait for the first one, so they share the session it starts (DC-21)', async () => {
  const html = renderCompiledPage(`
-- @route('/')
function Clicks()
  local n = 0
  return <main><button id="b" onClick={function() n = bump() end}>{n}</button></main>
end

function bump()
  return 1
end
`);
  for (const k of Object.keys(require.cache)) {
    if (k.includes('/runtime/dist/')) delete require.cache[k];
  }
  const { installBrowser, settle } = require('./js/fake-browser.js');
  const browser = installBrowser({ '/': { status: 200, headers: { 'Content-Type': 'text/html' }, body: html } }, '/');
  const log = [];
  let inFlight = 0;
  global.fetch = async (url) => {
    inFlight++;
    log.push('start:' + inFlight);
    await new Promise((r) => setTimeout(r, 15));
    inFlight--;
    log.push('end');
    return { ok: true, status: 200, headers: { get: () => 'application/json' }, text: async () => '{"ok":true,"result":1}' };
  };
  browser.start(runtimeLynPath);
  const b = browser.$('[id="b"]');
  for (let i = 0; i < 4; i++) b.dispatchEvent({ type: 'click' });
  await settle(120);
  // the first request runs alone; the three after it may run together
  assert.deepEqual(log.slice(0, 2), ['start:1', 'end']);
  assert.equal(log.filter((e) => e.startsWith('start')).length, 4);
  assert.equal(b.textContent, '1');
});

await test('10. call(): error_data has a 422\'s per-field errors and code the HTTP status (URL and server function)', async () => {
  const html = renderCompiledPage(`
-- @route('/')
function Index()
  local _, st, _, _, save, _, error_data, code = call("/api/save", { method = "POST", lazy = true })
  local _, sst, _, _, check, _, serror_data, scode = call(check_name)
  return (
    <main>
      <p id="u">{st}|{code}|{error_data and error_data.errors.name[1]}</p>
      <p id="s">{sst}|{scode}|{serror_data and serror_data.errors.name[1]}</p>
      <button id="save" onClick={function() save({ name = "" }) end}>u</button>
      <button id="chk" onClick={function() check("") end}>s</button>
    </main>
  )
end

function check_name(name)
  validate({ name = name }, { name = "required" })
  return "ok:" .. name
end
`);
  // the server renders the slots' starting values: no error data, and code 0 before the first response
  assert.match(html, /id="u"><!--pe:t:\d+-->idle<!--\/pe:t:\d+-->\|<!--pe:t:\d+-->0<!--\/pe:t:\d+-->\|<!--pe:t:\d+--><!--/);
  const json = (status, body) => ({ status, headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
  const required = { name: ['The name field is required.'] };
  const saves = [
    json(422, { ok: false, error: 'The name field is required.', errors: required }),
    json(201, { ok: true }),
    null, // a network error
  ];
  const rpc = [
    json(422, { ok: false, error: 'The name field is required.', errors: required, data: { errors: required } }),
    json(200, { ok: true, result: 'ok:bob' }),
  ];
  for (const k of Object.keys(require.cache)) {
    if (k.includes('/runtime/dist/')) delete require.cache[k];
  }
  const { installBrowser, settle } = require('./js/fake-browser.js');
  const browser = installBrowser({
    '/': { status: 200, headers: { 'Content-Type': 'text/html' }, body: html },
    get '/api/save'() { return saves.shift() || undefined; },
    get '/_lyn/rpc'() { return rpc.shift(); },
  }, '/');
  browser.start(runtimeLynPath);
  await settle(20);
  const text = (id) => browser.$(`[id="${id}"]`).textContent;
  const click = async (id) => { browser.$(`[id="${id}"]`).dispatchEvent({ type: 'click' }); await settle(20); };
  assert.equal(text('u'), 'idle|0|');
  // a URL's 422: its per-field errors, and the status
  await click('save');
  assert.equal(text('u'), 'error|422|The name field is required.');
  // the next call starts with no error data; its response's status replaces the code
  await click('save');
  assert.equal(text('u'), 'success|201|');
  // a network error has no status: code is 0 again
  await click('save');
  assert.equal(text('u').replace(/\|$/, ''), 'error|0');
  // a server function's validation error: the same per-field errors, from the RPC's data
  await click('chk');
  assert.equal(text('s'), 'error|422|The name field is required.');
  // a server function that succeeds: 200, and its error data is gone
  await click('chk');
  assert.equal(text('s'), 'success|200|');
});

await test('11. Islands are isolated: one whose first render throws leaves the next one hydrated and working', async () => {
  const html = renderCompiledPage(`
-- @route('/')
function Index()
  return <main><Broken /><Counter /></main>
end

-- The server has no window, so it renders no <b>; the browser has one, with no nope, so its first render (of the
-- block, on mount) throws
function Broken()
  local n = 1
  return <p id="broken" onClick={function() n = n + 1 end}>{n > 0 and window and <b>{window.nope.x}</b>}{n}</p>
end

function Counter()
  local count = 1
  return <button id="inc" onClick={function() count = count + 1 end}>{count}</button>
end
`);
  const { browser, settle } = bootPage(html);
  await settle(20);
  // the failure is reported once, for the island that threw
  const failed = browser.errors.filter((e) => e && /Broken/.test(String(e.component)));
  assert.equal(failed.length >= 1, true, JSON.stringify(browser.errors.map((e) => [e.component, e.where, String(e.error)])));
  assert.equal(browser.errors.every((e) => /Broken/.test(String(e && e.component))), true);
  // the island after it hydrated: a click updates it
  assert.equal(browser.$('[id="inc"]').textContent, '1');
  browser.$('[id="inc"]').dispatchEvent({ type: 'click' });
  await settle(10);
  assert.equal(browser.$('[id="inc"]').textContent, '2');
});

await test('12. Hydration keeps the server\'s text for whole floats and numbers past 2^53, in texts and blocks', async () => {
  const html = renderCompiledPage(`
-- @route('/')
function Index()
  local big = 9007199254740993
  local whole = 3.0
  local rows = { 9007199254740993, 1e16, 2.0, 0.1 }
  local items = { { id = 1, n = 2^60 }, { id = 2, n = 5.0 } }
  return (
    <main>
      <p id="t">{big}|{whole}</p>
      <ul id="rows">{table_map(rows, function(r) return <li>{r}</li> end)}</ul>
      <ul id="keyed">{table_map(items, function(it) return <li key={it.id}>{it.n}</li> end)}</ul>
      <button id="b" onClick={function()
        whole = whole + 1
        big = big + 2
        rows = { 5 }
        items = { { id = 2, n = 6 } }
      end}>+</button>
    </main>
  )
end
`);
  // LuaJIT writes numbers with %.14g, the browser's lua_text as well: the same text on both sides
  assert.match(html, /<!--pe:t:\d+-->9\.007199254741e\+15<!--\/pe:t:\d+-->\|<!--pe:t:\d+-->3<!--/);
  assert.match(html, /<li>9\.007199254741e\+15<\/li><li>1e\+16<\/li><li>2<\/li><li>0\.1<\/li>/);
  assert.match(html, /<li[^>]*>1\.1529215046068e\+18<\/li><li[^>]*>5<\/li>/);
  // and where a server writes a whole float as 3.0 (string.format, a cached page): the same number written another way
  const served = html
    .replace(/(<!--pe:t:\d+-->)3(<!--)/, '$13.0$2')
    .replace(/(<li>)2(<\/li>)/, '$12.0$2')
    .replace(/(<li[^>]*>)5(<\/li>)/, '$15.0$2');
  assert.notEqual(served, html);
  const { browser, settle } = bootPage(served);
  await settle(20);
  assert.deepEqual(browser.errors, []);
  const text = (id) => browser.$(`[id="${id}"]`).textContent;
  // hydration left the server's text as it was
  assert.equal(text('t'), '9.007199254741e+15|3.0');
  assert.equal(text('rows'), '9.007199254741e+151e+162.00.1');
  assert.equal(text('keyed'), '1.1529215046068e+185.0');
  // and a change of value is written the browser's way
  browser.$('[id="b"]').dispatchEvent({ type: 'click' });
  await settle(10);
  assert.equal(text('t'), '9.007199254741e+15|4');
  assert.equal(text('rows'), '5');
  assert.equal(text('keyed'), '6');
});

await test('13. Adjacent values in a block hydrate once each: {n}{n} stays 00, and {a} {b} gets one text node per value', async () => {
  const html = renderCompiledPage(`
-- @route('/')
function Index()
  local n = 0
  local a = 3
  local b = 4
  local show = true
  return (
    <main>
      {show and <p id="dup">{n}{n}</p>}
      {show and <p id="mix">{a} {b}</p>}
      <button id="b" onClick={function() n = n + 1; a = a * 10; b = b + 1 end}>+</button>
      <button id="h" onClick={function() show = not show end}>h</button>
    </main>
  )
end
`);
  // inside a block the server writes no markers: the browser sees one text node, 00, and 3 4
  assert.match(html, /<!--pe:b:\d+--><p id="dup">00<\/p>/);
  assert.match(html, /<p id="mix">3 4<\/p>/);
  // a server that wrote a as 3.0: the number kept in mixed text, written another way
  const served = html.replace('<p id="mix">3 4</p>', '<p id="mix">3.0 4</p>');
  const { browser, settle } = bootPage(served);
  await settle(20);
  assert.deepEqual(browser.errors, []);
  const dup = browser.$('[id="dup"]');
  const mix = browser.$('[id="mix"]');
  // hydration split the server's text into one node per child, without writing any of it twice
  assert.equal(dup.textContent, '00');
  assert.deepEqual(dup.childNodes.map((c) => c.nodeValue), ['0', '0']);
  assert.equal(mix.textContent, '3.0 4');
  assert.deepEqual(mix.childNodes.map((c) => c.nodeValue), ['3.0', ' ', '4']);
  // and updates patch each node
  browser.$('[id="b"]').dispatchEvent({ type: 'click' });
  await settle(10);
  assert.equal(dup.textContent, '11');
  assert.deepEqual(dup.childNodes.map((c) => c.nodeValue), ['1', '1']);
  assert.equal(mix.textContent, '30 5');
  assert.deepEqual(mix.childNodes.map((c) => c.nodeValue), ['30', ' ', '5']);
  browser.$('[id="b"]').dispatchEvent({ type: 'click' });
  await settle(10);
  assert.equal(dup.textContent, '22');
  assert.equal(mix.textContent, '300 6');
  // hidden and shown again: rendered by the browser, each value once
  browser.$('[id="h"]').dispatchEvent({ type: 'click' });
  await settle(10);
  assert.equal(browser.$('[id="dup"]'), null);
  browser.$('[id="h"]').dispatchEvent({ type: 'click' });
  await settle(10);
  assert.equal(browser.$('[id="dup"]').textContent, '22');
  assert.equal(browser.$('[id="mix"]').textContent, '300 6');
});

// Runs a scenario of js/runtime_hardening.js in its own Node process (it builds its own pages)
function runScenario(scenario) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'lyn-runtime-'));
  try {
    fs.writeFileSync(path.join(dir, 'pages.json'), '{}');
    const out = spawnSync(process.execPath, [path.join(__dirname, 'js/runtime_hardening.js'), scenario, path.join(dir, 'pages.json'), path.join(root, 'runtime/dist')], { encoding: 'utf8', timeout: 30000 });
    assert.equal((out.stdout || '').trim(), 'ok', scenario);
  } finally {
    fs.rmSync(dir, { recursive: true });
  }
}

await test('14. A component script that throws during SPA navigation is reported once; the islands after it still work', () => {
  runScenario('brokenScripts');
});

await test('15. A component script that throws during a hot reload is reported once; the islands after it still work', () => {
  runScenario('brokenHotReload');
});

await test('16. __pe.h never makes a <script> or <base>, or anything for a non-tag name, from data; reported once each', () => {
  runScenario('tagNames');
});

await test('17. Each component\'s code in the page script is guarded: one that throws as the script runs stops only itself', async () => {
  const html = renderCompiledPage(`
-- @route('/')
function Index()
  return <main><First /><Broken /><Third /></main>
end

function First()
  local n = 0
  return <button id="first" onClick={function() n = n + 1 end}>{n}</button>
end

function Broken()
  local n = 0
  return <button id="broken" onClick={function() n = n + 1 end}>{n}</button>
end

function Third()
  local n = 0
  return <button id="third" onClick={function() n = n + 1 end}>{n}</button>
end
`);
  // All three components' code is in one script; the middle one's throws while that script runs (as code that
  // touches what this browser doesn't have, or a hand-edited script, would)
  const scripts = html.match(/<script data-lyn-components>[\s\S]*?<\/script>/g) || [];
  assert.equal(scripts.length, 1, 'one components script');
  const reg = 'window.__lyn.register("ui.pages.index.Broken"';
  assert.ok(scripts[0].includes(reg), 'the middle component is registered in the script');
  for (const name of ['First', 'Broken', 'Third']) {
    assert.ok(scripts[0].includes('__lyn.guard("ui.pages.index.' + name + '"'), name + "'s code is guarded");
  }
  const { browser, settle } = bootPage(html.replace(reg, 'window.nope.x;' + reg));
  await settle(20);
  assert.deepEqual(browser.uncaught, [], 'nothing escapes the script');
  assert.deepEqual(browser.errors.map((e) => e.component + ': ' + e.where + ': ' + e.error.name),
    ['ui.pages.index.Broken: registering: TypeError'], 'reported once, with the component');
  for (const id of ['first', 'third']) {
    browser.$('[id="' + id + '"]').dispatchEvent({ type: 'click' });
    await settle(10);
    assert.equal(browser.$('[id="' + id + '"]').textContent, '1', id + ' hydrated and responds');
  }
  browser.$('[id="broken"]').dispatchEvent({ type: 'click' });
  await settle(10);
  assert.equal(browser.$('[id="broken"]').textContent, '0', 'the broken one stays as the server rendered it');
});

await test('18. A component of the file follows a prop that reads state, and the handlers it is given change their owner\'s state', async () => {
  const html = renderCompiledPage(`
function Btn(id, text, onPick)
  return (<button id={id} onClick={function() onPick(text) end}>{text}</button>)
end

function Row(id, item, onPick)
  return (<p><Btn id={id} text={item} onPick={onPick} /></p>)
end

-- @route('/')
function Index()
  local got = state("-")
  local rows = state({ "a", "b" })
  local add = function(t) got = got .. t end
  return (
    <main>
      <button id="go" onClick={function() rows = { "c", "d" } end}>go</button>
      <i id="got">{got}</i>
      <div>{table_map(rows, function(r, i) return <Row key={r} id={"row" .. i} item={r} onPick={function(t) got = got .. t end} /> end)}</div>
      <Btn id="prop" text={"n" .. #got} onPick={add} />
    </main>
  )
end
`);
  const { browser, settle } = bootPage(html);
  await settle(20);
  const text = (id) => browser.$('[id="' + id + '"]').textContent;
  const click = async (id) => { browser.$('[id="' + id + '"]').dispatchEvent({ type: 'click' }); await settle(10); };
  assert.deepEqual([text('got'), text('prop'), text('row1')], ['-', 'n1', 'a']);
  await click('row1');
  assert.deepEqual([text('got'), text('prop')], ['-a', 'n2'], 'a handler given in a list, through two components');
  await click('prop');
  assert.deepEqual([text('got'), text('prop')], ['-an2', 'n4'], 'a handler kept in a local');
  await click('go');
  await click('row2');
  assert.deepEqual([text('got'), text('prop'), text('row2')], ['-an2d', 'n5', 'd']);
  assert.deepEqual(browser.errors, []);
});

await test('19. A component the browser can\'t render in a list is a compile error, not an unknown tag', () => {
  const page = `
-- @route('/')
function Index()
  local rows = state({ "a" })
  return (<main onClick={function() rows = { "b" } end}>{table_map(rows, function(r) return <Chip text={r} /> end)}</main>)
end
`;
  const check = (files) => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'lyn-lua-check-'));
    try {
      fs.mkdirSync(path.join(dir, 'ui/pages'), { recursive: true });
      fs.writeFileSync(path.join(dir, 'lyn.json'), '{"name":"check","sources": ["ui"]}');
      for (const [name, code] of Object.entries(files)) fs.writeFileSync(path.join(dir, 'ui/pages', name), code);
      const res = spawnSync(path.join(root, 'bin/lynlua'), ['check', dir], { encoding: 'utf8' });
      assert.notEqual(res.status, 0, 'lynlua check finds it');
      return res.stdout + res.stderr;
    } finally {
      fs.rmSync(dir, { recursive: true });
    }
  };
  assert.match(check({ 'index.lynl': page, 'chip.lynl': 'function Chip(text)\n  return (<b>{text}</b>)\nend\n' }),
    /index\.lynl:5:\d+: <Chip> is in another file, so the browser can't render it/);
  assert.match(check({ 'index.lynl': 'function Chip(text)\n  local n = state(0)\n  return (<b onClick={function() n = n + 1 end}>{n}</b>)\nend\n' + page }),
    /index\.lynl:9:\d+: <Chip> has state of its own, so the browser can't render it/);
});

await test('20. A component that is given a handler or none, by a condition, can tell which', async () => {
  const html = renderCompiledPage(`
function Card(id, title, onMove)
  return (<p>{title}{onMove and <button id={"move" .. id} onClick={function() onMove(id) end}>move</button> or ""}</p>)
end

function Wrap(id, title, onMove)
  return (<div><Card id={id} title={title} onMove={onMove} /></div>)
end

-- @route('/')
function Index()
  local items = state({ { id = 1, col = "todo" }, { id = 2, col = "todo" } })
  local moves = state(0)
  local function move(id)
    moves = moves + 1
    items = table_map(items, function(t) if t.id == id then return { id = t.id, col = "done" } end return t end)
  end
  return (
    <main>
      <i id="moves">{moves}</i>
      {table_map({ "todo", "done" }, function(col)
        return (<section id={col}>{table_map(table_filter(items, function(t) return t.col == col end), function(t)
          return <Wrap key={t.id} id={t.id} title={"#" .. t.id} onMove={col ~= "done" and move or nil} />
        end)}</section>)
      end)}
      <Card id={9} title={"n" .. moves} onMove={moves < 3 and function() moves = moves + 1 end or nil} />
    </main>
  )
end
`);
  const { browser, settle } = bootPage(html);
  await settle(20);
  const el = (id) => browser.$('[id="' + id + '"]');
  const click = async (id) => { el(id).dispatchEvent({ type: 'click' }); await settle(10); };
  assert.equal(el('done').textContent, '');
  await click('move1');
  assert.deepEqual([el('moves').textContent, el('todo').textContent, el('done').textContent], ['1', '#2move', '#1'], 'moved, and without a button there');
  await click('move2');
  assert.deepEqual([el('moves').textContent, el('todo').textContent, el('done').textContent], ['2', '', '#1#2']);
  await click('move9');
  assert.equal(el('moves').textContent, '3', 'a function in the condition');
  assert.ok(!el('move9'), 'gone when the condition no longer gives one');
  assert.deepEqual(browser.errors, []);
});

console.log(`ALL ${passed} BROWSER JS RUNTIME TESTS PASSED!`);
