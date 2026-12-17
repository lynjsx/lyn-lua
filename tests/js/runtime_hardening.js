'use strict';

// What navigation swaps in and runs, and what HTML shown with html={...} can reach (hardening round 2); component
// scripts that throw during navigation and hot reload; tag names from data (brokenScripts, brokenHotReload, tagNames).
//   node runtime_hardening.js <scenario> <pages.json> <runtime/dist>
// pages.json maps "/counter" (forms), or "/" and "/about" (navigation), to the pages the framework rendered for the
// app that the calling test describes. Prints "ok", or the failure with exit code 1.

const assert = require('assert');
const fs = require('fs');
const path = require('path');
const { installBrowser, settle } = require('./fake-browser.js');

const [scenario, pagesFile, dist] = process.argv.slice(2);
const pages = JSON.parse(fs.readFileSync(pagesFile, 'utf8'));
const runtime = path.join(path.resolve(dist), 'lyn.js');

/**
 * A browser's own Element.prototype.closest and Node.prototype.parentElement, which the name of a form control
 * doesn't get in the way of.
 */
function nativeDom() {
  const up = (el) => { const p = el.parentNode; return p && p.nodeType === 1 ? p : null; };
  Object.defineProperty(global.Node.prototype, 'parentElement', { configurable: true, get() { return up(this); } });
  global.Element = class Element {
    closest(selector) {
      for (let el = this; el; el = up(el)) if (el.matches(selector)) return el;
      return null;
    }
  };
}

const scenarios = {
  // <form data-pe-id><input name="getAttribute"></form> in html={...} must not stop the islands of the page
  async forms() {
    const { $, $$, errors, start, document } = installBrowser(pages, '/counter');
    const forms = $$('form');
    assert.strictEqual(forms.length, 2, 'the page shows the HTML it was given');
    for (const form of forms) for (const input of form.querySelectorAll('input')) form[input.getAttribute('name')] = input;
    // Before the island in document order, as a comment shown above it
    const holder = document.createElement('div');
    holder.setAttribute('data-pe-html', '');
    document.body.insertBefore(holder, document.body.childNodes[0]);
    holder.appendChild(forms[0]);
    nativeDom();
    start(runtime);
    $('button').click();
    await settle();
    assert.strictEqual($('button').textContent, '1', 'the island around it hydrated');
    assert.strictEqual(errors.length, 0);
  },

  // Navigation swaps in pages only: not a download, not a sandboxed document, and when the new page's policy has
  // nonces, only its scripts with one run
  async navigation() {
    const pwn = 'global.pwned = (global.pwned || 0) + 1;';
    for (const page of Object.values(pages)) {
      page.headers = Object.fromEntries(Object.entries(page.headers).filter(([k]) => k.toLowerCase() !== 'content-security-policy'));
    }
    // An uploaded file that copies a page of the site, with a script of its own
    const upload = (headers, edit = (body) => body) => ({
      status: 200,
      headers: { ...pages['/about'].headers, ...headers },
      body: edit(pages['/about'].body.replace('</body>', `<script data-lyn-components>${pwn}</script></body>`)),
    });
    pages['/upload'] = upload({ 'Content-Disposition': 'attachment; filename="cv.html"' });
    pages['/sandboxed'] = upload({ 'Content-Security-Policy': "default-src 'none'; sandbox" });
    // A page whose content carries an injected script its own policy blocks: no nonce, or a guessed one
    pages['/injected'] = upload({ 'Content-Security-Policy': "script-src 'self' 'nonce-r4nd0m'" }, (body) => body
      .replace('</head>', `<script>${pwn}</script><script src="/plain.js"></script></head>`)
      .replace('</body>', `<script data-lyn-components nonce="guess">${pwn}</script>`
        + '<script data-lyn-components nonce="r4nd0m">global.allowed = true;</script></body>'));
    pages['/'].body = pages['/'].body.replace('<script data-lyn-runtime', '<script data-lyn-runtime nonce="here"');

    const b = installBrowser(pages, '/');
    b.start(runtime);
    for (const to of ['/upload', '/sandboxed']) {
      await window.__lyn.navigate(to);
      await settle();
      assert.strictEqual(global.pwned, undefined, to + ' runs no script');
      assert.deepStrictEqual(b.fullLoads, ['https://app.test' + to], to + ' is left to the browser');
      assert.strictEqual(location.pathname, '/');
      b.fullLoads.length = 0;
    }
    await window.__lyn.navigate('/injected');
    await settle();
    assert.strictEqual(location.pathname, '/injected', 'the page itself is shown');
    assert.strictEqual(global.pwned, undefined, "a script without the nonce of the page's policy does not run");
    assert.strictEqual(global.allowed, true, 'one with it does');
    const added = b.$$('script[src="/plain.js"]')[0];
    assert.ok(added && added.getAttribute('nonce') === null, "a script file without a nonce does not get this page's");
    assert.ok(!b.$$('script').some((s) => s.parentNode === document.head && /pwned/.test(s.textContent)), 'nor is an inline one added to the head');
    await window.__lyn.navigate('/about');
    await settle();
    assert.strictEqual(location.pathname, '/about');
    assert.strictEqual(b.fullLoads.length, 0, 'pages without such a policy are swapped in as before');
  },

  // Three component scripts (as while debugging), the middle one broken: after a navigation the scripts after it
  // still run, so the islands after it work. The broken one is reported once, with its component when its script
  // names one: through lyn.evalScript, then as a browser runs an added <script> (its error goes to the window).
  async brokenScripts() {
    const nav = '<script data-lyn-runtime src="/lyn.js"></script><script data-lyn-runtime src="/lyn.js?part=nav"></script>';
    // A component's code that doesn't parse (it never gets to lyn.guard(), which would catch a throw inside it)
    const syntaxError = (suffix) => `__lyn.guard("Broken${suffix}", () => { __lyn.register("Broken${suffix}", { ) });`;
    pages['/'] = brokenPage('', nav, '<p>home</p>', '', '');
    pages['/eval'] = brokenPage('', nav, ...threeIslands('E', syntaxError('E')));
    pages['/browser'] = brokenPage('', nav, ...threeIslands('B', syntaxError('B')));
    const b = installBrowser(pages, '/');
    b.start(runtime);
    const island = (comp) => b.$('[data-pe-comp="' + comp + '"]');
    const works = (comp) => {
      const el = island(comp);
      el.querySelector('button').dispatchEvent({ type: 'click' });
      return !!el.__peState && el.__peState.n === 1;
    };
    const failures = () => b.errors.map((e) => e.component + ': ' + e.where + ': ' + e.error.name);

    // Through lyn.evalScript (the fake browser's eval)
    await window.__lyn.navigate('/eval');
    await settle(30);
    assert.deepStrictEqual(b.fullLoads, [], 'swapped in place');
    assert.strictEqual(location.pathname, '/eval');
    assert.deepStrictEqual(failures(), ['BrokenE: navigating: SyntaxError'], 'the broken script is reported once, with its component');
    assert.ok(works('FirstE'), 'the island before it works');
    assert.ok(works('ThirdE'), 'the island after it works');
    assert.strictEqual(island('BrokenE').__peState, undefined, 'the broken one stays static');

    // As a browser runs an added <script>: its error isn't thrown to the code that added it, but fired on the window
    window.__lyn.evalScript = null;
    const appendChild = document.body.appendChild;
    const prevented = [];
    document.body.appendChild = function (node) {
      const out = appendChild.call(this, node);
      if (node.tagName === 'SCRIPT' && !node.hasAttribute('type')) { // (not the islands' state)
        try {
          (0, eval)(node.textContent);
        } catch (error) {
          const event = { type: 'error', error, message: String(error), defaultPrevented: false, preventDefault() { this.defaultPrevented = true; } };
          global.dispatchEvent(event);
          prevented.push(event.defaultPrevented);
        }
      }
      return out;
    };
    b.errors.length = 0;
    await window.__lyn.navigate('/browser');
    await settle(30);
    assert.strictEqual(location.pathname, '/browser');
    assert.deepStrictEqual(failures(), ['BrokenB: navigating: SyntaxError'], 'reported once, from the error event');
    assert.deepStrictEqual(prevented, [true], 'and not also left to the browser as uncaught');
    b.errors.length = 0;
    global.dispatchEvent({ type: 'error', error: new Error('later'), preventDefault() {} });
    assert.deepStrictEqual(b.errors, [], 'the listener is gone once the script ran');
    assert.ok(works('FirstB'), 'the island before it works');
    assert.ok(works('ThirdB'), 'the island after it works');
    // An error event without an error (a script from elsewhere, its details hidden) is reported too
    document.body.appendChild = function (node) {
      const out = appendChild.call(this, node);
      if (node.tagName === 'SCRIPT' && !node.hasAttribute('type')) global.dispatchEvent({ type: 'error', message: 'Script error.' });
      return out;
    };
    await window.__lyn.navigate('/eval');
    await settle(30);
    assert.deepStrictEqual(b.errors.map((e) => e.component + ': ' + e.error.message), ['FirstE: Script error.', 'BrokenE: Script error.', 'ThirdE: Script error.']);
  },

  // Hot reloading: the edited page's code has a script that throws, ahead of a new island's
  async brokenHotReload() {
    const hmr = '<meta name="lyn-hmr" content="/_lyn/hmr">';
    const runtimeTags = '<script data-lyn-runtime src="/lyn.js"></script><script data-lyn-runtime src="/lyn.js?part=nav"></script>'
      + '<script data-lyn-runtime src="/lyn.js?part=hmr"></script>';
    const throws = 'window.__brokenRuns = (window.__brokenRuns || 0) + 1; throw new Error("broken");';
    pages['/'] = brokenPage(hmr, runtimeTags, ...threeIslands('H', '/* fine for now */'));
    const edited = brokenPage(hmr, runtimeTags, ...threeIslands('Hot', throws));
    pages['/_lyn/hmr'] = { status: 200, headers: { 'Content-Type': 'application/json' }, body: '{"code":"a","css":"a"}' };
    const b = installBrowser(pages, '/');
    nativeDom();
    b.start(runtime);
    assert.strictEqual(window.__lyn.hmrMode(), 'poll');
    await settle(10);
    window.__lyn.hmrInterval = 1e9;
    assert.deepStrictEqual(b.errors, []);
    pages['/'] = edited;
    pages['/_lyn/hmr'].body = '{"code":"b","css":"a"}';
    assert.strictEqual(await window.__lyn.hmrCheck(), 'code');
    assert.strictEqual(window.__brokenRuns, 1);
    assert.deepStrictEqual(b.errors.map((e) => e.component + ': ' + e.where + ': ' + e.error.message), ['null: hot reload: broken'], 'reported once');
    for (const comp of ['FirstHot', 'ThirdHot']) {
      const el = b.$('[data-pe-comp="' + comp + '"]');
      el.querySelector('button').dispatchEvent({ type: 'click' });
      assert.strictEqual(el.__peState && el.__peState.n, 1, comp + ' works');
    }
    assert.strictEqual(b.$('[data-pe-comp="BrokenHot"]').__peState, undefined);
  },

  // An island whose blocks take their tag names from state: an element that would run that data as code (<script>,
  // also in SVG) or send the page's URLs elsewhere (<base>) is never made, nor one for what is not a tag name
  async tagNames() {
    pages['/'] = brokenPage('', '<script data-lyn-runtime src="/lyn.js"></script><script data-lyn-runtime src="/lyn.js?part=blocks"></script>',
      '<div data-pe-id="pe-port" data-pe-comp="Port">'
      + '<!--pe:b:0--><p>hi</p><!--/pe:b:0--><!--pe:b:1--><b>before</b><p>hi</p><i>after</i><!--/pe:b:1-->'
      + '<!--pe:b:2--><!--/pe:b:2--><svg><!--pe:b:3--><circle></circle><!--/pe:b:3--></svg></div>', '',
      '<script type="application/json" data-pe-state="pe-port">{"state":{"tag":"p","text":"hi","on":false,"svgTag":"circle"},"props":{}}</script>');
    const { $, errors, start, document } = installBrowser(pages, '/');
    start(runtime);
    // Every element the runtime makes, by tag name
    const made = [];
    const createElement = document.createElement.bind(document);
    const createElementNS = document.createElementNS.bind(document);
    document.createElement = (t) => { made.push(String(t).toLowerCase()); return createElement(t); };
    document.createElementNS = (ns, t) => { made.push(String(t).toLowerCase()); return createElementNS(ns, t); };
    const tpl = JSON.stringify({ tree: ['div', {}, ['SCRIPT', {}, 'window.ran = true'], ['b', {}, 0]], parts: [[[1, 0], 2, null]] });
    window.__lyn.register('Port', {
      blocks: {
        0: (s) => __pe.h(s.tag, null, s.text),
        1: (s) => __pe.frag(__pe.h('b', null, 'before'), __pe.h(s.tag, null, s.text), __pe.h('i', null, 'after')),
        2: (s) => (s.on ? __pe.t(tpl, null, [s.text]) : null),
        3: (s) => __pe.h(s.svgTag, { r: '1' }, s.text),
      },
    });
    const island = $('[data-pe-comp="Port"]');
    const P = island.__peState;
    const reports = () => errors.map((e) => e.component + ': ' + e.where);
    const tags = (node = island) => node.childNodes.filter((n) => n.nodeType === 1)
      .flatMap((el) => [el.tagName.toLowerCase(), ...tags(el)]);
    assert.ok(P, 'the island hydrated');
    assert.deepStrictEqual(tags(), ['p', 'b', 'p', 'i', 'svg', 'circle']);

    P.tag = 'script';
    P.text = 'window.ran = true';
    await settle();
    assert.deepStrictEqual(tags(), ['b', 'i', 'svg', 'circle'], 'a <script> from data renders nothing; what is around it stays');
    assert.deepStrictEqual(reports(), ['Port: rendering <script>'], 'reported once');
    for (const tag of ['SCRIPT', 'ScRiPt']) {
      P.tag = tag;
      P.text = 'window.ran = "' + tag + '"';
      await settle();
      assert.deepStrictEqual(tags(), ['b', 'i', 'svg', 'circle'], 'in any case');
    }
    assert.strictEqual(errors.length, 1, 'still reported once');

    P.tag = 'base';
    P.text = '';
    await settle();
    assert.deepStrictEqual(tags(), ['b', 'i', 'svg', 'circle'], 'nor a <base>');
    P.tag = '#node';
    await settle();
    P.tag = 42;
    await settle();
    assert.deepStrictEqual(tags(), ['b', 'i', 'svg', 'circle'], 'nor what is not a tag name');

    // In an <svg>, where a script is an SVG element that runs as well
    P.svgTag = 'script';
    await settle();
    P.svgTag = 'svg:script';
    await settle();
    assert.deepStrictEqual(tags(), ['b', 'i', 'svg']);

    // A template that holds one: it keeps its shape, with an inert <template> where the script was
    P.on = true;
    P.text = 'hole';
    await settle();
    const div = island.querySelector('div');
    assert.deepStrictEqual(div.childNodes.map((n) => n.tagName.toLowerCase()), ['template', 'b']);
    assert.strictEqual(div.querySelector('b').textContent, 'hole', "the template's values still go where they belong");

    // The island goes on working
    P.tag = 'p';
    P.text = 'back';
    P.svgTag = 'circle';
    await settle();
    assert.deepStrictEqual(tags(), ['p', 'b', 'p', 'i', 'div', 'template', 'b', 'svg', 'circle']);
    assert.strictEqual(island.querySelector('p').textContent, 'back');
    assert.ok(!made.includes('script') && !made.includes('base') && !made.includes('svg:script'), 'no such element was ever made: ' + made.join(','));
    assert.strictEqual(window.ran, undefined);
    assert.deepStrictEqual(reports(), [
      'Port: rendering <script>', 'Port: rendering <base>', 'Port: rendering <#node>', 'Port: rendering <42>', 'Port: rendering <svg:script>',
    ], 'each refused name once (any case)');
    assert.ok(/could run data as code/.test(errors[0].error.message));
    assert.ok(/not a tag name/.test(errors[2].error.message));
  },
};

/** A page with SPA navigation: $head and $runtime (script tags), then the slot's islands, their scripts and state. */
function brokenPage(head, runtimeTags, islands, scripts, state) {
  return {
    status: 200,
    headers: { 'Content-Type': 'text/html; charset=utf-8' },
    body: '<!DOCTYPE html><html><head><meta name="lyn-navigation" content="spa"><meta name="lyn-layouts" content="">'
      + '<meta name="lyn-version" content="1">' + head + '<title>T</title></head>'
      + '<body><a href="/">Home</a> <a href="/eval">Eval</a> <a href="/browser">Browser</a>'
      + '<lyn-slot data-pe-slot="">' + islands + '</lyn-slot>' + runtimeTags + scripts + state + '</body></html>',
  };
}

/** Islands First, Broken and Third (their names ending in suffix), each with its own script; Broken's is `broken`. */
function threeIslands(suffix, broken) {
  let islands = '';
  let scripts = '';
  let state = '';
  ['First', 'Broken', 'Third'].forEach((name, i) => {
    const id = 'i' + (i + 1);
    islands += `<div data-pe-id="${id}" data-pe-comp="${name}${suffix}"><button data-pe-e="0">0</button></div>`;
    scripts += '<script data-lyn-components>' + (name === 'Broken' ? broken
      : `__lyn.guard("${name}${suffix}", () => { __lyn.register("${name}${suffix}", { events: [{ el: 0, event: "click", fn: (s) => { s.n++; } }], texts: {} }); });`) + '</script>';
    state += `<script type="application/json" data-pe-state="${id}">{"state":{"n":0},"props":{}}</script>`;
  });
  return [islands, scripts, state];
}

console.error = () => {};
scenarios[scenario]().then(() => console.log('ok'), (e) => { console.log((e && e.stack) || String(e)); process.exit(1); });
