// The Lua & Lyn functions browser code can call, with Lua/Lyn parity: string.*, table.*, math.*,
// len, tonumber, tostring, number_format, sprintf, json_encode, z_index*, is_allowed, and helpers.
// Each function is minified independently into dist/lua.json so pages ship only the functions they call.
(({ php, global, entriesOf, fromEntries, isArrayLike, isNumericString, isPlainObject, keysOf, raw, setKey, toNumber, typeName, utf8Length, valuesOf }) => {
  // round(n, p) as lyn.runtime.helpers: |n| × 10^p to 15 significant digits (C's %.15g), then half away from zero
  function luaRound(value, precision) {
    if (!Number.isFinite(value)) return value;
    const m = Math.pow(10, iArg(precision, 0));
    const pre = Number(fmtG(Math.abs(value) * m, 15));
    const r = Math.floor(pre + 0.5) / m;
    return value < 0 ? -r : r;
  }

  // C's printf("%.<p>g", v): how LuaJIT writes numbers (tostring, .., json_encode use %.14g). Its digits come from
  // toExponential, except that C rounds an exact tie (123456789012345 to 14 digits) to even where JS rounds it up.
  function fmtG(v, p) {
    if (v === 0) return Object.is(v, -0) ? '-0' : '0';
    const a = Math.abs(v);
    const [m, e] = a.toExponential(p - 1).split('e');
    let digits = m.replace('.', '');
    let x = Number(e);
    if (a.toExponential(p).split('e')[0].replace('.', '')[p] === '5') {
      const [lm, le] = a.toExponential(100).split('e');
      const ld = lm.replace('.', '');
      if (ld[p] === '5' && /^0*$/.test(ld.slice(p + 1)) && Number(ld[p - 1]) % 2 === 0) {
        digits = ld.slice(0, p);
        x = Number(le);
      }
    }
    const strip = (t) => (t.includes('.') ? t.replace(/0+$/, '').replace(/\.$/, '') : t);
    let out;
    if (x < -4 || x >= p) {
      out = strip(digits[0] + '.' + digits.slice(1)) + 'e' + (x < 0 ? '-' : '+') + String(Math.abs(x)).padStart(2, '0');
    } else if (x >= 0) {
      out = strip(digits.slice(0, x + 1) + '.' + digits.slice(x + 1));
    } else {
      out = strip('0.' + '0'.repeat(-x - 1) + digits);
    }
    return v < 0 ? '-' + out : out;
  }

  // tostring(n) in LuaJIT: %.14g, and inf, -inf, nan
  function luaNum(v) {
    if (v === Infinity) return 'inf';
    if (v === -Infinity) return '-inf';
    if (v !== v) return 'nan';
    if (Number.isInteger(v) && Math.abs(v) < 1e14 && !Object.is(v, -0)) return String(v);
    return fmtG(v, 14);
  }

  // A value as .. and table.concat write it: numbers as LuaJIT does
  function luaStr(v) {
    if (typeof v === 'string') return v;
    if (typeof v === 'number') return luaNum(v);
    return php.strval(v);
  }

  // A Lua key as the JS property it is stored under. 1 and "1" become the same property: JS can't tell them apart.
  function keyStr(key) {
    if (typeof key === 'string') return key;
    if (typeof key === 'number') {
      if (key !== key) throw new TypeError('table index is NaN');
      return Number.isInteger(key) ? String(key === 0 ? 0 : key) : luaNum(key);
    }
    if (key === null || key === undefined) throw new TypeError('table index is nil');
    return String(key);
  }

  // A JS property as the Lua key it stands for: an integer-like one is the integer, others stay strings
  function luaKey(k) {
    return /^-?(0|[1-9]\d*)$/.test(k) && k !== '-0' && Number.isSafeInteger(Number(k)) ? Number(k) : k;
  }

  function isNil(v) {
    return v === null || v === undefined;
  }

  // A browser list that isn't a JS array (a FileList, a NodeList, an HTMLCollection): read as a Lua list, so
  // e.target.files[1] is the first file and #e.target.files their number (DC-09)
  function hostList(r) {
    return r !== null && typeof r === 'object' && !Array.isArray(r) && !isPlainObject(r)
      && typeof r.length === 'number' && typeof r.item === 'function';
  }

  // What pcall() gives for an error: a server function's as { message, status, errors, data } (errors: a
  // validation's fields), error(v)'s v, and other errors' message
  function luaErr(err) {
    if (err && typeof err === 'object' && 'luaValue' in err) return err.luaValue;
    if (err && err.name === 'LynServerError') {
      const data = err.data === undefined ? null : err.data;
      const out = { message: err.message, status: err.status };
      if (data !== null && typeof data === 'object') {
        if (data.errors !== undefined) out.errors = data.errors;
        out.data = data;
      }
      return out;
    }
    return err && typeof err.message === 'string' ? err.message : String(err);
  }

  // A table's [key, value] pairs, as pairs() gives them: a list's keys are 1..n, a map's keys in their order (see
  // ORDER in lyn.js), nil values left out. Values are read through t, so state's stay reactive.
  function luaEntries(t) {
    const r = raw(t);
    const out = [];
    if (hostList(r)) {
      for (let i = 0; i < r.length; i++) out.push([i + 1, r[i]]);
    } else if (Array.isArray(r)) {
      for (let i = 0; i < r.length; i++) if (!isNil(r[i])) out.push([i + 1, t[i]]);
    } else if (isPlainObject(r)) {
      for (const k of php.ownKeys(r)) if (!isNil(r[k])) out.push([luaKey(k), t[k]]);
    }
    return out;
  }

  // #t: a list's length (without trailing nils), a map's 1, 2, ... keys up to the first missing one
  function seqLen(r) {
    if (hostList(r)) return r.length;
    if (Array.isArray(r)) {
      let n = r.length;
      while (n > 0 && isNil(r[n - 1])) n--;
      return n;
    }
    if (!isPlainObject(r)) return 0;
    let n = 0;
    while (Object.prototype.hasOwnProperty.call(r, String(n + 1)) && !isNil(r[n + 1])) n++;
    return n;
  }

  // A table from [key, value] pairs (Lua keys): a list when its keys are 1..n, else a map in the pairs' order
  function fromLua(entries) {
    let list = true;
    for (let i = 0; i < entries.length; i++) {
      if (entries[i][0] !== i + 1) { list = false; break; }
    }
    if (list) return entries.map(([, v]) => v);
    const keys = new Set(entries.map(([k]) => k));
    if (entries.every(([k]) => typeof k === 'number' && Number.isInteger(k) && k >= 1 && k <= entries.length) && keys.size === entries.length) {
      const out = new Array(entries.length);
      for (const [k, v] of entries) out[k - 1] = v;
      return out;
    }
    const out = {};
    for (const [k, v] of entries) setKey(out, keyStr(k), raw(v));
    return out;
  }

  // t[key] = v with Lua's rules: nil removes the key; a list takes keys 1..#t+1 and becomes a map for any
  // other key (returned: the caller stores it where the list was)
  function luaSet(obj, key, v) {
    if (isNil(key)) throw new TypeError('table index is nil');
    const r = raw(obj);
    const nil = isNil(v);
    if (Array.isArray(r)) {
      const n = r.length;
      if (typeof key === 'number' && Number.isInteger(key) && key >= 1 && key <= n + 1) {
        if (key === n + 1) {
          if (!nil) obj.push(v);
        } else if (nil && key === n) {
          let m = n - 1;
          while (m > 0 && isNil(r[m - 1])) m--;
          obj.length = m;
        } else {
          obj[key - 1] = nil ? null : v;
        }
        return obj;
      }
      if (nil) return obj;
      const map = {};
      for (let i = 0; i < n; i++) if (!isNil(r[i])) setKey(map, String(i + 1), r[i]);
      setKey(map, keyStr(key), raw(v));
      return map;
    }
    const k = keyStr(key);
    if (nil) {
      if (Object.prototype.hasOwnProperty.call(r, k)) php.delKey(obj, k);
    } else {
      php.setKey(obj, k, v);
    }
    return obj;
  }

  // Values in a sequence: t[1], t[2], ... up to the first nil (ipairs)
  function seqValues(t) {
    const r = raw(t);
    const out = [];
    if (hostList(r)) {
      for (let i = 0; i < r.length; i++) out.push(r[i]);
    } else if (Array.isArray(r)) {
      for (let i = 0; i < r.length && !isNil(r[i]); i++) out.push(t[i]);
    } else if (isPlainObject(r)) {
      for (let i = 1; Object.prototype.hasOwnProperty.call(r, String(i)) && !isNil(r[i]); i++) out.push(t[i]);
    }
    return out;
  }

  // Whether str.is_list() says t is a list: its keys are 1..n (an empty table is one)
  function isLuaList(t) {
    const r = raw(t);
    if (!Array.isArray(r) && !isPlainObject(r)) return false;
    const ents = luaEntries(r);
    let max = 0;
    for (const [k] of ents) {
      if (typeof k !== 'number' || k < 1 || !Number.isInteger(k)) return false;
      if (k > max) max = k;
    }
    return max === ents.length;
  }

  // json_encode as lyn.util.json writes it: a table with keys 1..n is a list, any other an object with its keys
  // sorted; integers below 2^53 as integers, other numbers in the shortest of %.15g, %.16g, %.17g that reads back
  // as the same double; NaN and infinities as null
  function luaJson(v, o, depth, seen) {
    if (depth > 256) throw new Error('JSON encoding exceeded maximum nesting depth (256)');
    if (isNil(v)) return 'null';
    if (typeof v === 'boolean') return v ? 'true' : 'false';
    if (typeof v === 'number') {
      if (!Number.isFinite(v)) return 'null';
      if (Number.isInteger(v) && Math.abs(v) < 9007199254740992) return Object.is(v, -0) ? '-0' : String(v);
      for (let p = 15; p <= 16; p++) {
        const t = fmtG(v, p);
        if (Number(t) === v) return t;
      }
      return fmtG(v, 17);
    }
    if (typeof v === 'string') {
      const s = JSON.stringify(v);
      return o.hex_tag ? s.replace(/[<>&'\u2028\u2029]/g, (c) => '\\u' + c.charCodeAt(0).toString(16).padStart(4, '0')) : s;
    }
    const r = raw(v);
    if (!Array.isArray(r) && !isPlainObject(r)) throw new Error("Cannot encode Lua type '" + php.type_of(v) + "' to JSON");
    if (seen.has(r)) throw new Error('Circular reference detected during JSON encoding');
    seen.add(r);
    const ents = luaEntries(r);
    const ind = o.pretty ? '  '.repeat(depth) : '';
    const ind1 = o.pretty ? '  '.repeat(depth + 1) : '';
    let max = 0;
    let seq = true;
    for (const [k] of ents) {
      if (typeof k !== 'number' || k < 1 || !Number.isInteger(k)) { seq = false; break; }
      if (k > max) max = k;
    }
    seq = seq && (ents.length === max) && (Array.isArray(r) || ents.length > 0);
    let res;
    if (seq) {
      const parts = ents.slice().sort((a, b) => a[0] - b[0]).map(([, x]) => luaJson(x, o, depth + 1, seen));
      res = parts.length === 0 ? '[]' : o.pretty ? '[\n' + ind1 + parts.join(',\n' + ind1) + '\n' + ind + ']' : '[' + parts.join(',') + ']';
    } else {
      const keyed = ents.map(([k, x]) => [typeof k === 'string' ? k : luaStr(k), x]);
      if (o.sort_keys !== false) keyed.sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0));
      const sep = o.pretty ? ': ' : ':';
      const parts = keyed.map(([k, x]) => luaJson(k, o, depth + 1, seen) + sep + luaJson(x, o, depth + 1, seen));
      res = parts.length === 0 ? '{}' : o.pretty ? '{\n' + ind1 + parts.join(',\n' + ind1) + '\n' + ind + '}' : '{' + parts.join(',') + '}';
    }
    seen.delete(r);
    return res;
  }

  // json_decode as lyn.util.json reads it: objects keep the text's key order; null is nil (a key with it is left out)
  function dropNils(v) {
    if (v === null || typeof v !== 'object') return v;
    if (Array.isArray(v)) {
      for (let i = 0; i < v.length; i++) v[i] = dropNils(v[i]);
      return v;
    }
    for (const k of php.ownKeys(v)) {
      if (v[k] === null) php.delKey(v, k);
      else v[k] = dropNils(v[k]);
    }
    return v;
  }

  // tonumber(s) in LuaJIT: decimal, hex (0x, with a fraction and p exponent), binary (0b), inf and nan; spaces around
  function strNum(str) {
    const s = str.replace(/^[ \t\n\v\f\r]+|[ \t\n\v\f\r]+$/g, '');
    if (/^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$/.test(s)) return Number(s);
    let m = /^([+-]?)0[xX]([0-9a-fA-F]*)(?:\.([0-9a-fA-F]*))?(?:[pP]([+-]?\d+))?$/.exec(s);
    if (m && (m[2] + (m[3] || '')) !== '') {
      let n = 0;
      for (const c of m[2] + (m[3] || '')) n = n * 16 + parseInt(c, 16);
      n = n / Math.pow(16, (m[3] || '').length) * Math.pow(2, Number(m[4] || 0));
      return m[1] === '-' ? -n : n;
    }
    m = /^([+-]?)0[bB]([01]+)$/.exec(s);
    if (m) return (m[1] === '-' ? -1 : 1) * parseInt(m[2], 2);
    m = /^([+-]?)(inf|infinity|nan)$/i.exec(s);
    if (m) return m[2].toLowerCase() === 'nan' ? NaN : (m[1] === '-' ? -Infinity : Infinity);
    return null;
  }

  // A number for arithmetic: numbers, and strings as tonumber() reads them (Lua coerces "10" + 1 to 11)
  function arith(v) {
    if (typeof v === 'number') return v;
    if (typeof v === 'string') {
      const n = strNum(v);
      if (n !== null) return n;
    }
    throw new TypeError('attempt to perform arithmetic on a ' + (isNil(v) ? 'nil' : typeof v === 'string' ? 'string' : typeof v === 'boolean' ? 'boolean' : 'table') + ' value');
  }

  // lyn.runtime.html's css_escape
  function cssEsc(v) {
    return luaStr(v).replace(/[\;{}]/g, (c) => '\\' + c);
  }

  function zState() {
    // Not just any value: an element with id="__lynZ" is window.__lynZ until something is assigned there
    const z = global.__lynZ;
    if (!z || Object.getPrototypeOf(z) !== Object.prototype) {
      global.__lynZ = {
        layers: { base: 0, sticky: 100, dropdown: 200, overlay: 300, drawer: 400, modal: 500, popover: 600, toast: 700, tooltip: 800 },
        stacks: {},
      };
    }
    return global.__lynZ;
  }

  function lynPermissions() {
    if (Array.isArray(global.__lyn_permissions)) return global.__lyn_permissions;
    if (global.document && typeof global.document.querySelector === 'function') {
      const meta = global.document.querySelector('meta[name="lyn-permissions"]');
      if (meta) {
        try {
          const parsed = JSON.parse(meta.getAttribute('content') || '[]');
          if (Array.isArray(parsed)) return parsed;
        } catch {}
      }
    }
    return [];
  }

  function permMatches(grants, needed) {
    const n = String(needed || '').trim().toLowerCase();
    if (!n) return false;
    for (const rawGrant of grants) {
      const g = String(rawGrant || '').trim().toLowerCase();
      if (!g) continue;
      if (g === '*' || g === n) return true;
      if (g.endsWith('.*') && n.startsWith(g.slice(0, -1))) return true;
      if (g.endsWith(':*') && n.startsWith(g.slice(0, -1))) return true;
    }
    return false;
  }

  // A Lua string's bytes (its UTF-8): a JS string's, a lone surrogate being U+FFFD's (as TextEncoder writes it)
  function utf8Bytes(s) {
    const out = [];
    for (let i = 0; i < s.length; i++) {
      let c = s.charCodeAt(i);
      if (c < 0x80) { out.push(c); continue; }
      if (c >= 0xD800 && c <= 0xDBFF && i + 1 < s.length) {
        const d = s.charCodeAt(i + 1);
        if (d >= 0xDC00 && d <= 0xDFFF) { c = 0x10000 + ((c - 0xD800) << 10) + (d - 0xDC00); i++; }
      }
      if (c >= 0xD800 && c <= 0xDFFF) c = 0xFFFD;
      if (c < 0x800) out.push(0xC0 | (c >> 6), 0x80 | (c & 63));
      else if (c < 0x10000) out.push(0xE0 | (c >> 12), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
      else out.push(0xF0 | (c >> 18), 0x80 | ((c >> 12) & 63), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
    }
    return out;
  }

  // Bytes b[from..to) as a JS string. An invalid UTF-8 sequence (half a character cut by string.sub) becomes U+FFFD,
  // as TextDecoder reads it and as lyn.util.str's utf8_sanitize writes it into JSON and HTML on the server.
  function utf8Text(b, from, to) {
    let out = '';
    let i = from === undefined ? 0 : from;
    const n = to === undefined ? b.length : to;
    while (i < n) {
      const c = b[i];
      if (c < 0x80) { out += String.fromCharCode(c); i++; continue; }
      let len = 0;
      let lo = 0x80;
      let hi = 0xBF;
      if (c >= 0xC2 && c <= 0xDF) len = 2;
      else if (c === 0xE0) { len = 3; lo = 0xA0; }
      else if (c === 0xED) { len = 3; hi = 0x9F; }
      else if (c >= 0xE1 && c <= 0xEF) len = 3;
      else if (c === 0xF0) { len = 4; lo = 0x90; }
      else if (c >= 0xF1 && c <= 0xF3) len = 4;
      else if (c === 0xF4) { len = 4; hi = 0x8F; }
      if (len === 0) { out += '�'; i++; continue; }
      let cp = c & (len === 2 ? 0x1F : len === 3 ? 0x0F : 0x07);
      let k = 1;
      for (; k < len; k++) {
        const d = i + k < n ? b[i + k] : -1;
        if (d < lo || d > hi) break;
        cp = (cp << 6) | (d & 63);
        lo = 0x80;
        hi = 0xBF;
      }
      if (k < len) { out += '�'; i += k; continue; }
      out += String.fromCodePoint(cp);
      i += len;
    }
    return out;
  }

  // Whether every character of s is ASCII (then its bytes are its characters)
  function isAscii(s) {
    return !/[^\x00-\x7f]/.test(s);
  }

  // A string argument as Lua's string functions take it: numbers as tostring() writes them
  function sArg(v) {
    return typeof v === 'string' ? v : luaStr(v);
  }

  // A whole-number argument (string.sub's i, string.rep's n...): numeric strings too, as Lua coerces them
  function iArg(v, dflt) {
    if (v === null || v === undefined) return dflt;
    const n = arith(v);
    return n >= 0 ? Math.floor(n) : Math.ceil(n);
  }

  // Lua 5.1 patterns (lstrlib.c's matcher, as LuaJIT has it) over bytes: string.find, match, gmatch and gsub find
  // the same things, at the same byte positions, as on the server. ms: { s, p, level, cap: [[start, len]], depth }
  function patClass(c, cl) {
    const lower = cl | 0x20;
    let res;
    if (lower === 0x61) res = (c >= 65 && c <= 90) || (c >= 97 && c <= 122); // a
    else if (lower === 0x63) res = c < 32 || c === 127; // c
    else if (lower === 0x64) res = c >= 48 && c <= 57; // d
    else if (lower === 0x6c) res = c >= 97 && c <= 122; // l
    else if (lower === 0x70) res = (c >= 33 && c <= 47) || (c >= 58 && c <= 64) || (c >= 91 && c <= 96) || (c >= 123 && c <= 126); // p
    else if (lower === 0x73) res = c === 32 || (c >= 9 && c <= 13); // s
    else if (lower === 0x75) res = c >= 65 && c <= 90; // u
    else if (lower === 0x77) res = (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122); // w
    else if (lower === 0x78) res = (c >= 48 && c <= 57) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102); // x
    else if (lower === 0x7a) res = c === 0; // z
    else return cl === c;
    return (cl >= 65 && cl <= 90) ? !res : res;
  }

  function patBracket(ms, c, p, ec) {
    const pat = ms.p;
    let sig = true;
    if (pat[p + 1] === 94) { sig = false; p++; }
    while (++p < ec) {
      if (pat[p] === 37) {
        p++;
        if (patClass(c, pat[p])) return sig;
      } else if (pat[p + 1] === 45 && p + 2 < ec) {
        p += 2;
        if (pat[p - 2] <= c && c <= pat[p]) return sig;
      } else if (pat[p] === c) return sig;
    }
    return !sig;
  }

  function patClassEnd(ms, p) {
    const pat = ms.p;
    const c = pat[p++];
    if (c === 37) {
      if (p >= pat.length) throw new Error("malformed pattern (ends with '%')");
      return p + 1;
    }
    if (c === 91) {
      if (pat[p] === 94) p++;
      do {
        if (p >= pat.length) throw new Error("malformed pattern (missing ']')");
        const cc = pat[p++];
        if (cc === 37 && p < pat.length) p++;
      } while (pat[p] !== 93);
      return p + 1;
    }
    return p;
  }

  function patSingle(ms, si, p, ep) {
    if (si >= ms.s.length) return false;
    const c = ms.s[si];
    const pc = ms.p[p];
    if (pc === 46) return true;
    if (pc === 37) return patClass(c, ms.p[p + 1]);
    if (pc === 91) return patBracket(ms, c, p, ep - 1);
    return pc === c;
  }

  function patDo(ms, si, p) {
    if (++ms.depth > 200) throw new Error('pattern too complex');
    try {
      const s = ms.s;
      const pat = ms.p;
      for (;;) {
        if (p >= pat.length) return si;
        const pc = pat[p];
        if (pc === 40) { // (
          const pos = pat[p + 1] === 41;
          if (ms.level >= 32) throw new Error('too many captures');
          ms.cap[ms.level] = [si, pos ? -2 : -1];
          ms.level++;
          const r = patDo(ms, si, p + (pos ? 2 : 1));
          if (r === -1) ms.level--;
          return r;
        }
        if (pc === 41) { // )
          let l = ms.level - 1;
          while (l >= 0 && ms.cap[l][1] !== -1) l--;
          if (l < 0) throw new Error('invalid pattern capture');
          ms.cap[l][1] = si - ms.cap[l][0];
          const r = patDo(ms, si, p + 1);
          if (r === -1) ms.cap[l][1] = -1;
          return r;
        }
        if (pc === 36 && p + 1 === pat.length) return si === s.length ? si : -1; // $ at the end
        if (pc === 37 && pat[p + 1] === 98) { // %b
          if (p + 3 >= pat.length) throw new Error('missing arguments to %b');
          if (si >= s.length || s[si] !== pat[p + 2]) return -1;
          const b = pat[p + 2];
          const e = pat[p + 3];
          let cont = 1;
          let k = si;
          let found = -1;
          while (++k < s.length) {
            if (s[k] === e) { if (--cont === 0) { found = k + 1; break; } } else if (s[k] === b) cont++;
          }
          if (found === -1) return -1;
          si = found;
          p += 4;
          continue;
        }
        if (pc === 37 && pat[p + 1] === 102) { // %f
          p += 2;
          if (pat[p] !== 91) throw new Error("missing '[' after '%f' in pattern");
          const ep = patClassEnd(ms, p);
          const prev = si === 0 ? 0 : s[si - 1];
          const cur = si < s.length ? s[si] : 0;
          if (patBracket(ms, prev, p, ep - 1) || !patBracket(ms, cur, p, ep - 1)) return -1;
          p = ep;
          continue;
        }
        if (pc === 37 && pat[p + 1] >= 48 && pat[p + 1] <= 57) { // %1 ... %9
          const l = pat[p + 1] - 49;
          if (l < 0 || l >= ms.level || ms.cap[l][1] === -1) throw new Error('invalid capture index');
          const [cs, clen] = ms.cap[l];
          if (s.length - si < clen) return -1;
          for (let k = 0; k < clen; k++) if (s[cs + k] !== s[si + k]) return -1;
          si += clen;
          p += 2;
          continue;
        }
        const ep = patClassEnd(ms, p);
        const m = patSingle(ms, si, p, ep);
        const op = pat[ep];
        if (op === 63) { // ?
          if (m) {
            const r = patDo(ms, si + 1, ep + 1);
            if (r !== -1) return r;
          }
          p = ep + 1;
          continue;
        }
        if (op === 42 || op === 43) { // * +
          if (op === 43 && !m) return -1;
          let i = op === 43 ? 1 : 0;
          while (patSingle(ms, si + i, p, ep)) i++;
          while (i >= (op === 43 ? 1 : 0)) {
            const r = patDo(ms, si + i, ep + 1);
            if (r !== -1) return r;
            i--;
          }
          return -1;
        }
        if (op === 45) { // -
          for (;;) {
            const r = patDo(ms, si, ep + 1);
            if (r !== -1) return r;
            if (patSingle(ms, si, p, ep)) si++;
            else return -1;
          }
        }
        if (!m) return -1;
        si++;
        p = ep;
      }
    } finally {
      ms.depth--;
    }
  }

  // Capture i of a match [s, e): a string, a position (a number) for (), or the whole match when there are none
  function patCapture(ms, i, s, e) {
    if (i >= ms.level) {
      if (i === 0) return utf8Text(ms.s, s, e);
      throw new Error('invalid capture index');
    }
    const [cs, clen] = ms.cap[i];
    if (clen === -1) throw new Error('unfinished capture');
    if (clen === -2) return cs + 1;
    return utf8Text(ms.s, cs, cs + clen);
  }

  function patCaptures(ms, s, e, whole) {
    const n = ms.level === 0 && whole ? 1 : ms.level;
    const out = [];
    for (let i = 0; i < n; i++) out.push(patCapture(ms, i, s, e));
    return out;
  }

  function patState(str, pat) {
    return { s: utf8Bytes(str), p: utf8Bytes(pat), level: 0, cap: [], depth: 0 };
  }

  // string.find(s, pat, init, plain) and string.match(s, pat, init), all their values: [start, end, captures...]
  // for find, [captures...] for match; [] when nothing matches
  function strFind(s, pat, init, plain, find) {
    const str = sArg(s);
    const p = sArg(pat);
    const ms = patState(str, p);
    const len = ms.s.length;
    let st = iArg(init, 1);
    if (st < 0) st += len; else st--;
    if (st < 0) st = 0;
    if (st > len) st = len;
    if (find && (php.lua_bool(plain) || !/[\^$*+?.([%-]/.test(p))) {
      const at = isAscii(str) ? str.indexOf(p, st) : (() => {
        const n = ms.p.length;
        outer: for (let i = st; i + n <= len; i++) {
          for (let k = 0; k < n; k++) if (ms.s[i + k] !== ms.p[k]) continue outer;
          return i;
        }
        return -1;
      })();
      return at === -1 ? [] : [at + 1, at + ms.p.length];
    }
    let pi = 0;
    const anchor = ms.p[0] === 94;
    if (anchor) pi = 1;
    let si = st;
    do {
      ms.level = 0;
      const e = patDo(ms, si, pi);
      if (e !== -1) return find ? [si + 1, e].concat(patCaptures(ms, si, e, false)) : patCaptures(ms, si, e, true);
      si++;
    } while (si <= len && !anchor);
    return [];
  }

  // string.gsub(s, pat, repl, n): [result, number of matches]
  function strGsub(s, pat, repl, max) {
    const str = sArg(s);
    const ms = patState(str, sArg(pat));
    const src = ms.s;
    const len = src.length;
    const maxN = max === undefined || max === null ? len + 1 : iArg(max, len + 1);
    const anchor = ms.p[0] === 94;
    const pi = anchor ? 1 : 0;
    const rt = typeof repl === 'string' || typeof repl === 'number' ? 's' : typeof repl === 'function' ? 'f' : (repl !== null && typeof repl === 'object') ? 't' : null;
    if (!rt) throw new TypeError("bad argument #3 to 'gsub' (string/function/table expected)");
    const rs = rt === 's' ? utf8Bytes(sArg(repl)) : null;
    const out = [];
    let si = 0;
    let n = 0;
    while (n < maxN) {
      ms.level = 0;
      const e = patDo(ms, si, pi);
      if (e !== -1) {
        n++;
        if (rt === 's') {
          for (let i = 0; i < rs.length; i++) {
            const c = rs[i];
            if (c !== 37) { out.push(c); continue; }
            const d = rs[++i];
            if (d === undefined) { out.push(37); break; }
            if (d < 48 || d > 57) { out.push(d); continue; }
            const v = d === 48 ? utf8Text(src, si, e) : patCapture(ms, d - 49, si, e);
            for (const b of utf8Bytes(sArg(v))) out.push(b);
          }
        } else {
          const caps = patCaptures(ms, si, e, true);
          const v = rt === 'f' ? repl(...caps) : php.lua_index(repl, caps[0]);
          if (v === null || v === undefined || v === false) {
            for (let k = si; k < e; k++) out.push(src[k]);
          } else if (typeof v === 'string' || typeof v === 'number') {
            for (const b of utf8Bytes(sArg(v))) out.push(b);
          } else {
            throw new TypeError('invalid replacement value (a ' + php.type_of(v) + ')');
          }
        }
      }
      if (e !== -1 && e > si) si = e;
      else if (si < len) out.push(src[si++]);
      else break;
      if (anchor) break;
    }
    for (let k = si; k < len; k++) out.push(src[k]);
    return [utf8Text(out), n];
  }

  // The exact decimal digits of a finite double a >= 0: [digits, e], a = digits × 10^e
  function exactDec(a) {
    if (a === 0) return [0n, 0];
    const dv = new DataView(new ArrayBuffer(8));
    dv.setFloat64(0, a);
    const hi = dv.getUint32(0);
    let e = (hi >>> 20) & 0x7ff;
    let m = (BigInt(hi & 0xfffff) << 32n) | BigInt(dv.getUint32(4));
    if (e === 0) e = 1; else m |= 1n << 52n;
    e -= 1075;
    if (e >= 0) return [m << BigInt(e), 0];
    return [m * 5n ** BigInt(-e), e];
  }

  // d (a BigInt) / 10^cut, rounded: ties to even as C's printf does, or away from zero
  function roundDiv(d, cut, away) {
    if (cut <= 0) return d * 10n ** BigInt(-cut);
    const p10 = 10n ** BigInt(cut);
    let q = d / p10;
    const twice = (d % p10) * 2n;
    if (twice > p10 || (twice === p10 && (away || (q & 1n) === 1n))) q += 1n;
    return q;
  }

  // a >= 0 with prec digits after the point, from its exact value: C's %.<prec>f, or with away number_format's rule
  function fixedStr(a, prec, away) {
    const [d, e] = exactDec(a);
    let s = roundDiv(d, -(e + prec), away).toString();
    if (prec > 0) {
      s = s.padStart(prec + 1, '0');
      s = s.slice(0, s.length - prec) + '.' + s.slice(s.length - prec);
    }
    return s;
  }

  // a >= 0 to p significant digits (ties to even): [digits (p of them), decimal exponent of the first]
  function sigDigits(a, p) {
    if (a === 0) return ['0'.repeat(p), 0];
    const [d, e] = exactDec(a);
    const len = d.toString().length;
    let q = roundDiv(d, len - p, false).toString();
    let x = len - 1 + e;
    if (q.length > p) { q = q.slice(0, p); x++; }
    return [q.padEnd(p, '0'), x];
  }

  // C's %e and %g for a >= 0 (flags: '#' keeps the point and zeros)
  function expStr(a, prec, upper) {
    const [dg, x] = sigDigits(a, prec + 1);
    const m = prec > 0 ? dg[0] + '.' + dg.slice(1) : dg[0];
    return m + (upper ? 'E' : 'e') + (x < 0 ? '-' : '+') + String(Math.abs(x)).padStart(2, '0');
  }

  function gStr(a, prec, alt, upper) {
    const P = prec === 0 ? 1 : prec;
    const [, x] = sigDigits(a, P);
    let out = x < -4 || x >= P ? expStr(a, P - 1, upper) : fixedStr(a, P - 1 - x, false);
    if (!alt && out.includes('.')) {
      const ei = out.search(/[eE]/);
      const mant = ei === -1 ? out : out.slice(0, ei);
      out = mant.replace(/0+$/, '').replace(/\.$/, '') + (ei === -1 ? '' : out.slice(ei));
    }
    return out;
  }

  return {
    // --- Lua core & length
    // pcall(f, ...) in a handler: f may call the server, so this waits for it; [ok, result or error]
    pcall(f, ...args) { return php.pcall_mv(f, ...args).then((r) => r[0]); },
    pcall_mv(f, ...args) {
      return (async () => {
        try {
          return [true, await f(...args)];
        } catch (err) {
          return [false, luaErr(err)];
        }
      })();
    },
    // pcall(f, ...) outside a handler (a derived value, markup): f runs as it is
    pcall_sync(f, ...args) { return php.pcall_sync_mv(f, ...args)[0]; },
    pcall_sync_mv(f, ...args) {
      try {
        return [true, f(...args)];
      } catch (err) {
        return [false, luaErr(err)];
      }
    },
    // error(v): throws v (pcall gives it back as it was)
    lua_error(v) {
      const err = new Error(typeof v === 'string' ? v : typeof v === 'number' ? luaNum(v) : 'error object (a ' + php.type_of(v) + ' value)');
      err.luaValue = v;
      throw err;
    },
    lua_assert(v, msg, ...rest) {
      if (v === false || v === null || v === undefined) php.lua_error(msg === undefined || msg === null ? 'assertion failed!' : msg);
      return v;
    },
    lua_print(...args) {
      if (global.console && typeof global.console.log === 'function') global.console.log(args.map((a) => php.tostring(a)).join('\t'));
      return null;
    },
    // len(v) / count(v), as lyn.runtime.helpers: a string's bytes, a table's number of keys
    len(v) {
      if (typeof v === 'string') return utf8Length(v);
      const r = raw(v);
      if (Array.isArray(r) || isPlainObject(r)) return luaEntries(r).length;
      return 0;
    },
    // #v: a string's bytes, a table's sequence length (its border)
    lua_len(v) {
      if (typeof v === 'string') return utf8Length(v);
      if (typeof v === 'number') return utf8Length(luaNum(v));
      return v !== null && typeof v === 'object' ? seqLen(raw(v)) : 0;
    },
    tostring(v) {
      if (v === null || v === undefined) return 'nil';
      if (typeof v === 'boolean') return v ? 'true' : 'false';
      if (typeof v === 'number') return luaNum(v);
      if (typeof v === 'string') return v;
      if (typeof v === 'function') return 'function';
      const r = raw(v);
      if (Array.isArray(r) || isPlainObject(r)) return 'table';
      return String(v);
    },
    tonumber(v, base) {
      if (base === undefined || base === null || Math.trunc(Number(base)) === 10) {
        if (typeof v === 'number') return v;
        return typeof v === 'string' ? strNum(v) : null;
      }
      const b = Math.trunc(Number(base));
      let s = typeof v === 'number' ? luaNum(v) : typeof v === 'string' ? v : null;
      if (s === null || !(b >= 2 && b <= 36)) return null;
      s = s.replace(/^[ \t\n\v\f\r]+|[ \t\n\v\f\r]+$/g, '');
      const neg = s.startsWith('-');
      if (neg) s = s.slice(1);
      if (b === 16) s = s.replace(/^0x/i, '');
      if (!/^[0-9a-z]+$/i.test(s)) return null;
      let n = 0;
      for (const c of s.toLowerCase()) {
        const d = parseInt(c, 36);
        if (d >= b) return null;
        n = n * b + d;
      }
      return neg ? -n : n;
    },
    type_of(v) {
      if (v === null || v === undefined) return 'nil';
      if (typeof v === 'boolean') return 'boolean';
      if (typeof v === 'number') return 'number';
      if (typeof v === 'string') return 'string';
      if (typeof v === 'function') return 'function';
      return 'table';
    },
    // t[key]: a list's keys are 1..n; a map's own keys only (never Object.prototype's); nil for anything missing
    lua_index(obj, key) {
      if (obj === null || obj === undefined || key === null || key === undefined) return null;
      if (typeof obj !== 'object' && typeof obj !== 'function') return null;
      const r = raw(obj);
      if (Array.isArray(r)) {
        if (typeof key !== 'number' || !Number.isInteger(key) || key < 1 || key > r.length) return null;
        const v = obj[key - 1];
        return v === undefined ? null : v;
      }
      if (typeof key === 'number' && key !== key) return null;
      if (hostList(r) && typeof key === 'number') {
        if (!Number.isInteger(key) || key < 1 || key > r.length) return null;
        const v = r[key - 1];
        return v === undefined ? null : v;
      }
      const k = keyStr(key);
      if (!isPlainObject(r)) {
        const v = obj[k]; // a DOM node, an event...: its JS property
        return v === undefined ? null : v;
      }
      if (!Object.prototype.hasOwnProperty.call(r, k)) return null;
      const v = obj[k];
      return v === undefined ? null : v;
    },
    lua_set_index(obj, key, val) {
      return php.lua_put(obj, [key], val);
    },
    // root[k1][k2]... = value, Lua's way (see luaSet). Returns root, or the map a list root became, which the
    // compiled assignment stores back.
    lua_put(root, keys, value) {
      const set = (obj, i) => {
        if (obj === null || obj === undefined) throw new TypeError('attempt to index a nil value');
        if (typeof obj !== 'object' && typeof obj !== 'function') throw new TypeError('attempt to index a ' + php.type_of(obj) + ' value');
        const last = i === keys.length - 1;
        const r = raw(obj);
        if (!Array.isArray(r) && !isPlainObject(r)) {
          const k = keyStr(keys[i]); // a DOM node, an event...: a JS property
          if (last) obj[k] = value;
          else set(obj[k], i + 1);
          return obj;
        }
        if (last) return luaSet(obj, keys[i], value);
        const cur = php.lua_index(obj, keys[i]);
        const next = set(cur, i + 1);
        return next === cur ? obj : luaSet(obj, keys[i], next);
      };
      return set(root, 0);
    },
    // A table constructor with keys: [[key, value], ...] in source order, a null key for the next positional
    // item. As in Lua, nil values add nothing and a positional item wins over [n] = v for the same n.
    lua_table(pairs) {
      let npos = 0;
      for (const [k] of pairs) if (k === null) npos++;
      const out = [];
      const at = new Map();
      let pos = 0;
      for (const [k, v] of pairs) {
        let key = k;
        if (k === null) key = ++pos;
        else {
          if (k === undefined) throw new TypeError('table index is nil');
          if (typeof k === 'number' && Number.isInteger(k) && k >= 1 && k <= npos) continue;
        }
        const ks = keyStr(key);
        if (isNil(v)) {
          if (at.has(ks)) { out[at.get(ks)] = null; at.delete(ks); }
          continue;
        }
        if (at.has(ks)) out[at.get(ks)][1] = v;
        else { at.set(ks, out.length); out.push([typeof key === 'string' ? luaKey(key) : key, v]); }
      }
      return fromLua(out.filter((e) => e !== null));
    },
    // for k, v in pairs(t): [key, value] pairs (a list's keys are 1..n; a map's in their order)
    lua_pairs(t) {
      return t !== null && typeof t === 'object' ? luaEntries(t) : [];
    },
    // for i, v in ipairs(t): t[1], t[2], ... up to the first nil
    lua_ipairs(t) {
      return t !== null && typeof t === 'object' ? seqValues(t).map((v, i) => [i + 1, v]) : [];
    },
    lua_bool(v) {
      return v !== false && v !== null && v !== undefined;
    },
    lua_concat(a, b) {
      const sa = (a === null || a === undefined) ? '' : luaStr(a);
      const sb = (b === null || b === undefined) ? '' : luaStr(b);
      return sa + sb;
    },
    // a + b: numbers, or strings Lua coerces to numbers ("10" + 1 is 11, not "101")
    lua_add(a, b) {
      if (typeof a === 'number' && typeof b === 'number') return a + b;
      return arith(a) + arith(b);
    },
    // a % b: Lua's modulo takes the divisor's sign (-7 % 3 is 2)
    lua_mod(a, b) {
      const x = arith(a);
      const y = arith(b);
      return x - Math.floor(x / y) * y;
    },
    // A text binding's value as lyn.runtime.html writes it: numbers as tostring() does, a table's list part
    lua_text(v) {
      if (typeof v === 'number') return luaNum(v);
      if (v === null || typeof v !== 'object') return v;
      const r = raw(v);
      return Array.isArray(r) || isPlainObject(r) ? seqValues(r).map((x) => php.lua_text(x)) : v;
    },
    // A value of the server's as a child of markup the browser renders. Markup (children, a component only the
    // server renders) is listed in p.$html, and its elements are the server's: in the page where its return is shown,
    // in a hidden element next to the island where it isn't. They move into the element of the place that shows
    // them (site), so handlers and state in them stay. part: which copy, when a return shows the value twice.
    lua_slot(p, name, site, part) {
      const own = p.$html;
      if (!own || !Object.prototype.hasOwnProperty.call(own, name)) return php.lua_text(p[name]);
      const all = global.__lynSlots || (global.__lynSlots = new WeakMap());
      let slots = all.get(own);
      if (!slots) all.set(own, (slots = { sites: new Map(), parts: new Map() }));
      let from = slots.parts.get(part);
      let to = slots.sites.get(site);
      if (!from) {
        for (const el of document.querySelectorAll('[data-lyn-slot="' + own['#'] + ':' + part + '"]')) {
          if (!el.closest('[data-pe-html]')) { from = el; break; }
        }
        if (!from) return null;
        if (!to) slots.sites.set(site, (to = from));
      } else if (!from.isConnected) {
        // It was off the page: islands in it whose live(), call() or onMount stopped then start again
        const again = new Set();
        for (const el of from.querySelectorAll('*')) {
          if (el.__lynCleanups === null) again.add(el.closest('[data-pe-id]'));
        }
        const islands = [];
        for (const el of again) {
          if (!el || !from.contains(el)) continue;
          const copy = el.cloneNode(true);
          el.parentNode.replaceChild(copy, el);
          islands.push(copy);
        }
        if (islands.length) {
          Promise.resolve().then(() => {
            global.__lyn.hydrateAll();
            for (const el of islands) if (el.__peUpdate) el.__peUpdate();
          });
        }
      }
      if (!to) {
        to = document.createElement('div');
        to.style.display = 'contents';
        slots.sites.set(site, to);
      }
      if (to !== from) while (from.firstChild) to.appendChild(from.firstChild);
      slots.parts.set(part, to);
      return to;
    },
    // An element attribute's value as lyn.runtime.html.attribute() writes it: Lua truthiness for boolean
    // attributes, numbers as tostring() does, a style table's sorted declarations, a class table's tokens
    lua_attr(name, v) {
      const lower = String(name === 'className' ? 'class' : name).toLowerCase();
      if (/^(disabled|checked|selected|readonly|required|multiple|hidden|open|autofocus|novalidate)$/.test(lower)) return v !== false && !isNil(v);
      if (typeof v === 'number') return luaNum(v);
      if (v === null || typeof v !== 'object') return v;
      const r = raw(v);
      if (!Array.isArray(r) && !isPlainObject(r)) return v;
      if (lower === 'style') {
        const decls = luaEntries(r).map(([k, x]) => [typeof k === 'string' ? k : luaStr(k), x])
          .sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0))
          .filter(([, x]) => x !== false)
          .map(([k, x]) => cssEsc(k) + ':' + cssEsc(x));
        return decls.length ? decls.join(';') : null;
      }
      const out = [];
      for (let i = 1, n = seqLen(r); i <= n; i++) {
        const x = php.lua_index(r, i);
        if (!isNil(x) && x !== false && x !== '') out.push(luaStr(x));
      }
      const names = [];
      for (const [k, x] of luaEntries(r)) if (typeof k === 'string' && x !== false) names.push(k);
      names.sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
      const cls = out.concat(names).join(' ');
      return lower === 'class' && cls === '' ? null : cls;
    },

    // --- Lua string library: bytes, as in LuaJIT (a cut character reads as U+FFFD), and Lua patterns
    string_len(s) { return utf8Length(sArg(s)); },
    strlen(s) { return utf8Length(sArg(s)); },
    // characters (code points), as validate()'s min/max count them
    utf8_len(s) { let n = 0; for (const _ of sArg(s)) n++; return n; },
    // ASCII letters only, as Lua's (C locale) string.lower/upper
    string_lower(s) { return sArg(s).replace(/[A-Z]+/g, (m) => m.toLowerCase()); },
    strtolower(s) { return php.string_lower(s); },
    string_upper(s) { return sArg(s).replace(/[a-z]+/g, (m) => m.toUpperCase()); },
    strtoupper(s) { return php.string_upper(s); },
    string_reverse(s) {
      const str = sArg(s);
      return isAscii(str) ? str.split('').reverse().join('') : utf8Text(utf8Bytes(str).reverse());
    },
    string_rep(s, n, sep) {
      const count = iArg(n, 0);
      if (count <= 0) return '';
      const str = sArg(s);
      if (sep !== undefined && sep !== null) return Array(count).fill(str).join(sArg(sep));
      return str.repeat(count);
    },
    string_sub(s, i, j) {
      const str = sArg(s);
      const ascii = isAscii(str);
      const b = ascii ? null : utf8Bytes(str);
      const n = ascii ? str.length : b.length;
      let start = iArg(i, 1);
      let end = iArg(j, -1);
      if (start < 0) start = n + start + 1;
      if (end < 0) end = n + end + 1;
      if (start < 1) start = 1;
      if (end > n) end = n;
      if (start > end) return '';
      return ascii ? str.slice(start - 1, end) : utf8Text(b, start - 1, end);
    },
    // string.find(s, pat, init, plain): a Lua pattern unless plain; the start (local i, j = ... gives both)
    string_find(s, pat, init, plain) {
      const r = php.string_find_mv(s, pat, init, plain);
      return r.length ? r[0] : null;
    },
    string_find_mv(s, pat, init, plain) { return strFind(s, pat, init, plain, true); },
    string_match(s, pat, init) {
      const r = php.string_match_mv(s, pat, init);
      return r.length ? r[0] : null;
    },
    string_match_mv(s, pat, init) { return strFind(s, pat, init, false, false); },
    // for a, b in string.gmatch(s, pat): each match's captures
    string_gmatch_all(s, pat) {
      const ms = patState(sArg(s), sArg(pat));
      const out = [];
      let si = 0;
      while (si <= ms.s.length) {
        ms.level = 0;
        const e = patDo(ms, si, 0);
        if (e !== -1) {
          out.push(patCaptures(ms, si, e, true));
          si = e === si ? si + 1 : e;
        } else {
          si++;
        }
      }
      return out;
    },
    string_gsub(s, pat, repl, n) { return php.string_gsub_mv(s, pat, repl, n)[0]; },
    string_gsub_mv(s, pat, repl, n) { return strGsub(s, pat, repl, n); },
    string_byte(s, i) {
      const r = php.string_byte_mv(s, i, i);
      return r.length ? r[0] : null;
    },
    string_byte_mv(s, i, j) {
      const b = utf8Bytes(sArg(s));
      const n = b.length;
      let st = iArg(i, 1);
      let en = iArg(j, st);
      if (st < 0) st = n + st + 1;
      if (en < 0) en = n + en + 1;
      if (st < 1) st = 1;
      if (en > n) en = n;
      return st > en ? [] : b.slice(st - 1, en);
    },
    string_char(...codes) {
      return utf8Text(codes.map((c) => {
        const b = iArg(c, 0);
        if (b < 0 || b > 255) throw new RangeError("bad argument to 'char' (invalid value)");
        return b;
      }));
    },
    string_format(fmt, ...args) {
      return php.sprintf(fmt, ...args);
    },
    // string.format as LuaJIT writes it (C's printf): %d %i %u %c %x %X %o %e %E %f %g %G %q %s %%, flags, width
    // (in bytes) and precision; %f/%e/%g round the double's exact value, ties to even
    sprintf(format, ...args) {
      let i = 0;
      return sArg(format).replace(/%([-+ #0]*)(\d*)(?:\.(\d*))?([diucxXoeEfgGqs%])/g, (_, flags, width, precRaw, conv) => {
        if (conv === '%') return '%';
        const v = args[i++];
        const prec = precRaw === undefined ? undefined : Number(precRaw || 0);
        let out;
        let sign = '';
        let numeric = true;
        if (conv === 'd' || conv === 'i' || conv === 'u') {
          const n = Math.trunc(arith(v));
          if (n < 0) sign = '-';
          out = Math.abs(n) < 2 ** 53 ? String(Math.abs(n)) : BigInt(Math.abs(n)).toString();
          if (prec !== undefined) out = out.padStart(prec, '0');
        } else if (conv === 'x' || conv === 'X' || conv === 'o') {
          const n = BigInt.asUintN(64, BigInt(Math.trunc(arith(v))));
          out = n.toString(conv === 'o' ? 8 : 16);
          if (conv === 'X') out = out.toUpperCase();
          if (prec !== undefined) out = out.padStart(prec, '0');
          if (flags.includes('#') && n !== 0n) out = (conv === 'o' ? '0' : conv === 'x' ? '0x' : '0X') + out;
        } else if (conv === 'c') {
          numeric = false;
          out = utf8Text([iArg(v, 0) & 255]);
        } else if ('eEfgG'.includes(conv)) {
          const n = arith(v);
          if (n < 0 || Object.is(n, -0)) sign = '-';
          const a = Math.abs(n);
          const p = prec === undefined ? 6 : prec;
          if (a === Infinity || a !== a) out = a !== a ? 'nan' : 'inf';
          else if (conv === 'f') out = fixedStr(a, p, false);
          else if (conv === 'e' || conv === 'E') out = expStr(a, p, conv === 'E');
          else out = gStr(a, p, flags.includes('#'), conv === 'G');
          if (conv === 'E' || conv === 'G') out = out.toUpperCase();
        } else if (conv === 'q') {
          numeric = false;
          const str = sArg(v);
          out = '"' + str.replace(/[\\"\n\r\0-\x1f\x7f]/g, (c, at) => {
            if (c === '\\' || c === '"') return '\\' + c;
            if (c === '\n') return '\\\n';
            const code = c.charCodeAt(0);
            return /[0-9]/.test(str.charAt(at + 1)) ? '\\' + String(code).padStart(3, '0') : '\\' + code;
          }) + '"';
        } else {
          numeric = false;
          out = php.tostring(v);
          if (prec !== undefined && utf8Length(out) > prec) out = isAscii(out) ? out.slice(0, prec) : utf8Text(utf8Bytes(out).slice(0, prec));
        }
        if (numeric && sign === '') {
          if (flags.includes('+')) sign = '+';
          else if (flags.includes(' ')) sign = ' ';
        }
        const w = width ? Number(width) : 0;
        let body = sign + out;
        const size = utf8Length(body);
        if (size < w) {
          if (flags.includes('-')) body += ' '.repeat(w - size);
          else if (numeric && flags.includes('0') && (prec === undefined || !'diuxXo'.includes(conv)) && /^[0-9]/.test(out)) body = sign + '0'.repeat(w - size) + out;
          else body = ' '.repeat(w - size) + body;
        }
        return body;
      });
    },
    // trim, ltrim, rtrim: ASCII white space (space, \t, \n, \v, \f, \r), as on the server
    trim(s) { return sArg(s).replace(/^[ \t\n\v\f\r]+|[ \t\n\v\f\r]+$/g, ''); },
    ltrim(s) { return sArg(s).replace(/^[ \t\n\v\f\r]+/, ''); },
    rtrim(s) { return sArg(s).replace(/[ \t\n\v\f\r]+$/, ''); },
    str_contains(h, n) { return sArg(h).includes(sArg(n)); },
    str_starts_with(h, n) { return sArg(h).startsWith(sArg(n)); },
    str_ends_with(h, n) { return sArg(h).endsWith(sArg(n)); },
    str_replace(search, replace, subject) {
      const needle = sArg(search);
      if (needle === '') return sArg(subject);
      return sArg(subject).split(needle).join(sArg(replace));
    },
    // substr(s, start, length): PHP's, on bytes (start 0-based; a negative start or length counts from the end)
    substr(s, start, length) {
      const str = sArg(s);
      const ascii = isAscii(str);
      const b = ascii ? null : utf8Bytes(str);
      const n = ascii ? str.length : b.length;
      let st = iArg(start, 0);
      if (st < 0) st = Math.max(0, n + st);
      if (st >= n) return '';
      let en = n;
      if (length !== undefined && length !== null) {
        const l = iArg(length, 0);
        en = l < 0 ? Math.max(st, n + l) : Math.min(n, st + l);
      }
      return ascii ? str.slice(st, en) : utf8Text(b, st, en);
    },
    split(s, sep) {
      const d = sArg(sep);
      if (d === '') return [sArg(s)];
      return sArg(s).split(d);
    },
    explode(sep, s) { return php.split(s, sep); },
    // implode(sep, list) or implode(list): the list's items joined
    implode(sep, arr) {
      if (arr === undefined || arr === null) { arr = sep; sep = ''; }
      return seqValues(arr).map(sArg).join(sArg(sep));
    },
    rawurlencode(s) {
      return utf8Bytes(sArg(s)).map((c) => (/[A-Za-z0-9_.~-]/.test(String.fromCharCode(c)) ? String.fromCharCode(c) : '%' + c.toString(16).toUpperCase().padStart(2, '0'))).join('');
    },
    urlencode(s) { return php.rawurlencode(s).replace(/%20/g, '+').replace(/~/g, '%7E'); },
    // http_build_query(t): keys sorted (as strings), true/false as 1/0, nil left out
    http_build_query(data) {
      const out = luaEntries(data).map(([k, v]) => [typeof k === 'string' ? k : luaStr(k), v]);
      out.sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0));
      return out.map(([k, v]) => php.urlencode(k) + '=' + php.urlencode(v === true ? '1' : v === false ? '0' : sArg(v))).join('&');
    },
    // escape_html as lyn.util.str: & < > " ', and control characters HTML doesn't allow as U+FFFD
    escape_html(s) {
      return sArg(s).replace(/[\0-\x08\x0b\x0e-\x1f\x7f]/g, '�').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#039;' }[c]));
    },
    htmlspecialchars(s) { return php.escape_html(s); },
    nl2br(s) { return sArg(s).replace(/\r\n|\n\r|\n|\r/g, (m) => '<br />' + m); },
    slugify(s) { return php.string_lower(s).replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '') || 'general'; },
    // humanize as lyn.util.str: words split at camelCase and _ - ., lower case, each word capitalized
    humanize(s) {
      const clean = sArg(s).replace(/([a-z])([A-Z])/g, '$1 $2').replace(/[_.-]+/g, ' ').replace(/[ \t\n\v\f\r]+/g, ' ')
        .replace(/^[ \t\n\v\f\r]+|[ \t\n\v\f\r]+$/g, '');
      return php.string_lower(clean).replace(/([A-Za-z])([A-Za-z0-9]*)/g, (_, a, b) => a.toUpperCase() + b);
    },
    // number_format(n, decimals, dec_point, thousands_sep): half away from zero on the double's exact value
    // (0.125 -> "0.13", -0.5 -> "-1"), never "-0", every digit of large numbers (1e21 -> "1,000,...")
    number_format(num, decimals, decPoint, thousandsSep) {
      const d = Math.min(99, Math.max(0, iArg(decimals, 0)));
      const dp = decPoint === undefined || decPoint === null ? '.' : sArg(decPoint);
      const ts = thousandsSep === undefined || thousandsSep === null ? ',' : sArg(thousandsSep);
      const n = php.tonumber(num) ?? 0;
      if (n !== n) return 'nan';
      if (!Number.isFinite(n)) return n > 0 ? 'inf' : '-inf';
      const fixed = fixedStr(Math.abs(n), d, true);
      const [intPart, fracPart] = fixed.split('.');
      const neg = n < 0 && /[1-9]/.test(fixed) ? '-' : '';
      const grouped = intPart.replace(/\B(?=(\d{3})+(?!\d))/g, ts);
      return neg + grouped + (fracPart !== undefined ? dp + fracPart : '');
    },

    // --- Lua table / list helpers (lists are t[1..#t]; the others go over every key, as lyn.runtime.helpers does)
    table_concat(t, sep, i, j) {
      const r = raw(t);
      const start = i === undefined || i === null ? 1 : Math.trunc(Number(i));
      const end = j === undefined || j === null ? seqLen(r) : Math.trunc(Number(j));
      const out = [];
      for (let k = start; k <= end; k++) out.push(luaStr(php.lua_index(r, k)));
      return out.join(sep === undefined || sep === null ? '' : luaStr(sep));
    },
    table_insert(t, posOrVal, maybeVal) {
      const r = raw(t);
      if (Array.isArray(r)) {
        if (maybeVal === undefined) {
          t.push(posOrVal);
        } else {
          const idx = Math.max(0, Math.min(r.length, Math.trunc(Number(posOrVal) || 1) - 1));
          t.splice(idx, 0, maybeVal);
        }
      } else if (isPlainObject(r)) {
        const n = seqLen(r);
        if (maybeVal === undefined) {
          if (!isNil(posOrVal)) php.setKey(t, String(n + 1), posOrVal);
        } else {
          const pos = Math.max(1, Math.min(n + 1, Math.trunc(Number(posOrVal) || 1)));
          for (let k = n; k >= pos; k--) php.setKey(t, String(k + 1), r[k]);
          php.setKey(t, String(pos), maybeVal);
        }
      }
      return t;
    },
    table_remove(t, pos) {
      const r = raw(t);
      if (Array.isArray(r)) {
        if (r.length === 0) return null;
        const idx = pos === undefined || pos === null ? r.length - 1 : Math.trunc(Number(pos)) - 1;
        if (idx < 0 || idx >= r.length) return null;
        return t.splice(idx, 1)[0];
      }
      if (!isPlainObject(r)) return null;
      const n = seqLen(r);
      if (n === 0) return null;
      const p = pos === undefined || pos === null ? n : Math.trunc(Number(pos));
      if (p < 1 || p > n) return null;
      const v = t[p];
      for (let k = p; k < n; k++) php.setKey(t, String(k), r[k + 1]);
      php.delKey(t, String(n));
      return v;
    },
    table_sort(t, comp) {
      if (!Array.isArray(raw(t))) return t;
      if (typeof comp === 'function') {
        t.sort((a, b) => (php.lua_bool(comp(a, b)) ? -1 : (php.lua_bool(comp(b, a)) ? 1 : 0)));
      } else {
        t.sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
      }
      return t;
    },
    table_keys(t) { return luaEntries(t).map(([k]) => k); },
    table_values(t) { return luaEntries(t).map(([, v]) => v); },
    table_count(t) { return php.len(t); },
    count(t) { return php.len(t); },
    table_map(t, fn) {
      return seqValues(t).map((v, idx) => fn(v, idx + 1));
    },
    array_map(fn, t) {
      return valuesOf(t).map((v, idx) => fn(v, idx + 1));
    },
    table_filter(t, fn) {
      const vals = seqValues(t);
      return typeof fn === 'function' ? vals.filter((v, idx) => php.lua_bool(fn(v, idx + 1))) : vals.filter((v) => php.lua_bool(v));
    },
    array_filter(t, fn) { return php.table_filter(t, fn); },
    table_reduce(t, fn, init) {
      let acc = init;
      for (const [k, v] of luaEntries(t)) acc = fn(acc, v, k);
      return acc;
    },
    table_find(t, fn) {
      for (const [k, v] of luaEntries(t)) {
        if (typeof fn === 'function' ? php.lua_bool(fn(v, k)) : v === fn) return v;
      }
      return null;
    },
    table_contains(t, needle) {
      for (const [, v] of luaEntries(t)) if (v === needle) return true;
      return false;
    },
    in_array(needle, t) { return php.table_contains(t, needle); },
    table_slice(t, first, last) {
      const r = raw(t);
      const n = seqLen(r);
      const s = Math.max(1, isNil(first) ? 1 : Math.trunc(Number(first)));
      const e = Math.min(n, isNil(last) ? n : Math.trunc(Number(last)));
      const out = [];
      for (let k = s; k <= e; k++) out.push(php.lua_index(t, k));
      return out;
    },
    table_merge(a, b) {
      if (isLuaList(a) && isLuaList(b)) return seqValues(a).concat(seqValues(b));
      const entries = new Map();
      for (const src of [a, b]) for (const [k, v] of luaEntries(src)) entries.set(typeof k === 'number' ? k : 's:' + k, [k, v]);
      return fromLua([...entries.values()]);
    },
    table_reverse(t) { return seqValues(t).reverse(); },
    table_unique(t) {
      const seen = new Set();
      const out = [];
      for (const v of seqValues(t)) {
        const key = typeof v + ':' + String(v);
        if (!seen.has(key)) { seen.add(key); out.push(v); }
      }
      return out;
    },
    table_sum(t) { return luaEntries(t).reduce((acc, [, v]) => acc + (php.tonumber(v) ?? 0), 0); },
    array_sum(t) { return php.table_sum(t); },
    array_values(t) { return valuesOf(t); },
    array_keys(t) { return keysOf(t); },
    array_merge(...arrs) {
      if (arrs.every((x) => Array.isArray(x))) return arrs.flat();
      // Own keys only, in their order (setKey keeps an own "__proto__" a key, never the result's prototype)
      const out = {};
      for (const a of arrs) {
        if (a === null || typeof a !== 'object') continue;
        const r = raw(a);
        for (const k of php.ownKeys(r)) setKey(out, k, r[k]);
      }
      return out;
    },
    array_slice(t, offset, length) {
      const vals = valuesOf(t);
      const st = offset < 0 ? Math.max(0, vals.length + offset) : offset;
      return length === undefined || length === null ? vals.slice(st) : vals.slice(st, st + length);
    },

    // --- Math & Time
    math_abs(n) { return Math.abs(php.tonumber(n) ?? 0); },
    abs(n) { return Math.abs(php.tonumber(n) ?? 0); },
    math_floor(n) { return Math.floor(php.tonumber(n) ?? 0); },
    floor(n) { return Math.floor(php.tonumber(n) ?? 0); },
    math_ceil(n) { return Math.ceil(php.tonumber(n) ?? 0); },
    ceil(n) { return Math.ceil(php.tonumber(n) ?? 0); },
    math_round(n, p) { return luaRound(php.tonumber(n) ?? 0, p); },
    round(n, p) { return luaRound(php.tonumber(n) ?? 0, p); },
    math_min(...args) { return Math.min(...args.map((x) => Number(x))); },
    min(...args) { return Math.min(...(args.length === 1 && args[0] !== null && typeof args[0] === 'object' ? seqValues(args[0]) : args).map((x) => php.tonumber(x) ?? 0)); },
    math_max(...args) { return Math.max(...args.map((x) => Number(x))); },
    max(...args) { return Math.max(...(args.length === 1 && args[0] !== null && typeof args[0] === 'object' ? seqValues(args[0]) : args).map((x) => php.tonumber(x) ?? 0)); },
    math_sqrt(n) { return Math.sqrt(Number(n) || 0); },
    math_pow(a, b) { return Math.pow(Number(a) || 0, Number(b) || 0); },
    math_fmod(a, b) { return (Number(a) || 0) % (Number(b) || 1); },
    math_clamp(n, lo, hi) { return Math.max(php.tonumber(lo) ?? 0, Math.min(php.tonumber(hi) ?? 0, php.tonumber(n) ?? 0)); },
    math_random(m, n) {
      if (m === undefined) return Math.random();
      if (n === undefined) return Math.floor(Math.random() * Math.trunc(Number(m))) + 1;
      const lo = Math.trunc(Number(m));
      const hi = Math.trunc(Number(n));
      return Math.floor(Math.random() * (hi - lo + 1)) + lo;
    },
    os_time() { return Math.floor(Date.now() / 1000); },
    time() { return Math.floor(Date.now() / 1000); },

    // --- JSON
    // As lyn.util.json: json_encode(v, { pretty = true, sort_keys = false, hex_tag = true }) (or json_encode(v, true))
    json_encode(v, opts) {
      const o = opts === true ? { pretty: true } : (opts !== null && typeof opts === 'object' ? raw(opts) : {});
      return luaJson(v, o, 0, new Set());
    },
    json_decode(s) {
      if (typeof s !== 'string') return null;
      try { return dropNils(php.parseJson(s)); } catch { return null; }
    },

    // --- Z-Index Layer Manager (SSR + Browser parity)
    z_index(layer, offset) {
      const st = zState();
      const k = String(layer || 'base').trim().toLowerCase();
      const base = Object.prototype.hasOwnProperty.call(st.layers, k) ? st.layers[k] : 0;
      return base + (offset ? Math.trunc(Number(offset)) : 0);
    },
    z_index_next(layer) {
      const st = zState();
      const k = String(layer || 'modal').trim().toLowerCase();
      const base = Object.prototype.hasOwnProperty.call(st.layers, k) ? st.layers[k] : 500;
      const stack = st.stacks[k] || (st.stacks[k] = []);
      const top = stack.length === 0 ? base : Math.max(...stack);
      const next = top + 1;
      stack.push(next);
      return next;
    },
    z_index_current(layer) {
      const st = zState();
      const k = String(layer || 'modal').trim().toLowerCase();
      const base = Object.prototype.hasOwnProperty.call(st.layers, k) ? st.layers[k] : 500;
      const stack = st.stacks[k] || [];
      return stack.length === 0 ? base : Math.max(...stack);
    },
    z_index_release(layer, val) {
      const st = zState();
      const k = String(layer || 'modal').trim().toLowerCase();
      const stack = st.stacks[k];
      if (!stack) return false;
      const idx = stack.indexOf(Number(val));
      if (idx === -1) return false;
      stack.splice(idx, 1);
      return true;
    },

    // --- RBAC Permissions (SSR + Browser parity via <meta name="lyn-permissions">)
    is_allowed(key) {
      const grants = lynPermissions();
      const parts = String(key || '').split(/[|,]/).map((s) => s.trim()).filter(Boolean);
      for (const p of parts) {
        if (permMatches(grants, p)) return true;
      }
      return false;
    },
    isAllowed(key) { return php.is_allowed(key); },
  };
});
