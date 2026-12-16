'use strict';

// The browser half of tests/test_parity.lua: runs each fixture, compiled to JS by lua_to_js, on runtime/dist (lyn.js
// and every function of lua.json, as a page gets them) and prints what it returned, dumped as dump() in the test
// does it: each key's type shown, so that JSON can't hide 1 vs "1" or a list's 0-based keys.
//
//   node tests/js/parity-runner.js <runtime/dist dir> <cases.json>
//
// cases.json: [{ name, js, state }], state being the server's JSON for t (a fixture's variable) when it has one.
// Prints [{ name, out, json }]: out the dump of what the fixture returned ("error" when it threw), json the state
// written back as the browser sends it to the server (php.json of what it parsed).

const fs = require('fs');
const path = require('path');

const [dist, casesFile] = process.argv.slice(2);
globalThis.document = undefined; // no DOM: lyn.js only sets up __pe and __lyn
(0, eval)(fs.readFileSync(path.join(dist, 'lyn.js'), 'utf8'));
const bundle = JSON.parse(fs.readFileSync(path.join(dist, 'lua.json'), 'utf8'));
// What lyn.runtime.browser_functions sends a page, with every function
(0, eval)('__pe.php.extend((' + (bundle.params || '{php}') + ')=>{' + Object.values(bundle.helpers || {}).join('')
  + 'return{' + Object.values(bundle.functions).join(',') + '}});');
const php = globalThis.__pe.php;
// A runtime from before parseJson/json (state was read with JSON.parse and written with JSON.stringify)
const parseJson = php.parseJson || JSON.parse;
const toJson = php.json || JSON.stringify;

// %.17g, as C writes it (the test's Lua half uses string.format)
function fmtG(v, p) {
  const a = Math.abs(v);
  const [m, e] = a.toExponential(p - 1).split('e');
  const digits = m.replace('.', '');
  const x = Number(e);
  const strip = (t) => (t.includes('.') ? t.replace(/0+$/, '').replace(/\.$/, '') : t);
  let out;
  if (x < -4 || x >= p) out = strip(digits[0] + '.' + digits.slice(1)) + 'e' + (x < 0 ? '-' : '+') + String(Math.abs(x)).padStart(2, '0');
  else if (x >= 0) out = strip(digits.slice(0, x + 1) + '.' + digits.slice(x + 1));
  else out = strip('0.' + '0'.repeat(-x - 1) + digits);
  return v < 0 ? '-' + out : out;
}

function num(v) {
  if (v !== v) return 'nan';
  if (v === Infinity) return 'inf';
  if (v === -Infinity) return '-inf';
  if (Number.isInteger(v) && Math.abs(v) < 2 ** 53) return Object.is(v, -0) ? '-0' : String(v);
  return fmtG(v, 17);
}

// A JS property as the Lua key the browser takes it for: an integer-like one is a number
const keyTag = (k) => (/^-?(0|[1-9]\d*)$/.test(k) ? 'n' + k : 's' + JSON.stringify(k));

function dump(v) {
  if (v === null || v === undefined) return 'nil';
  if (typeof v === 'boolean') return String(v);
  if (typeof v === 'number') return 'n' + num(v);
  if (typeof v === 'string') return 's' + JSON.stringify(v);
  if (typeof v === 'function') return 'function';
  if (typeof v !== 'object') return typeof v;
  const items = [];
  if (Array.isArray(v)) {
    v.forEach((x, i) => { if (x !== null && x !== undefined) items.push('n' + (i + 1) + '=' + dump(x)); });
    // a list with other keys (how older runtimes built { "a", x = 1 })
    for (const k of Object.keys(v)) if (!/^\d+$/.test(k) && v[k] !== null && v[k] !== undefined) items.push(keyTag(k) + '=' + dump(v[k]));
  } else {
    for (const k of Object.keys(v)) if (v[k] !== null && v[k] !== undefined) items.push(keyTag(k) + '=' + dump(v[k]));
  }
  items.sort();
  return '{' + items.join(',') + '}';
}

const out = [];
for (const c of JSON.parse(fs.readFileSync(casesFile, 'utf8'))) {
  const res = { name: c.name };
  try {
    const t = c.state === undefined || c.state === null ? null : parseJson(c.state);
    if (t !== null) res.json = toJson(t);
    const fn = (0, eval)('(function (t) { "use strict"; const p = {}, s = {}; return (' + c.js + '); })');
    res.out = dump(fn(t === null ? null : parseJson(c.state)));
  } catch (err) {
    res.out = 'error';
    res.err = String(err && err.message);
  }
  out.push(res);
}
process.stdout.write(JSON.stringify(out));
