// The Lua & Lyn functions browser code can call, with Lua/Lyn parity: string.*, table.*, math.*,
// len, tonumber, tostring, number_format, sprintf, json_encode, z_index*, is_allowed, and helpers.
// Each function is minified independently into dist/lua.json so pages ship only the functions they call.
(({ php, global, entriesOf, fromEntries, isArrayLike, isNumericString, isPlainObject, keysOf, raw, setKey, toNumber, typeName, utf8Length, valuesOf }) => {
  function luaRound(value, precision) {
    const p = precision || 0;
    const m = Math.pow(10, p);
    const x = Math.abs(value) * m;
    const pre = Number(x.toPrecision(15));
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

  // A table's [key, value] pairs, as pairs() gives them: a list's keys are 1..n, a map's keys in their order (see
  // ORDER in lyn.js), nil values left out. Values are read through t, so state's stay reactive.
  function luaEntries(t) {
    const r = raw(t);
    const out = [];
    if (Array.isArray(r)) {
      for (let i = 0; i < r.length; i++) if (!isNil(r[i])) out.push([i + 1, t[i]]);
    } else if (isPlainObject(r)) {
      for (const k of php.ownKeys(r)) if (!isNil(r[k])) out.push([luaKey(k), t[k]]);
    }
    return out;
  }

  // #t: a list's length (without trailing nils), a map's 1, 2, ... keys up to the first missing one
  function seqLen(r) {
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
    if (Array.isArray(r)) {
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
  // sorted; integers as integers, other numbers with %.14g
  function luaJson(v, o, depth, seen) {
    if (depth > 64) throw new Error('JSON encoding exceeded maximum nesting depth');
    if (isNil(v)) return 'null';
    if (typeof v === 'boolean') return v ? 'true' : 'false';
    if (typeof v === 'number') {
      if (!Number.isFinite(v)) throw new Error('Cannot encode non-finite number (NaN/Inf) to JSON');
      if (Number.isInteger(v) && Math.abs(v) < 9007199254740992) return Object.is(v, -0) ? '-0' : String(v);
      return fmtG(v, 14);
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

  return {
    // --- Lua core & length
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

    // --- Lua string library (1-based indexing parity)
    string_len(s) { return utf8Length(php.strval(s)); },
    strlen(s) { return utf8Length(php.strval(s)); },
    string_lower(s) { return php.strval(s).toLowerCase(); },
    strtolower(s) { return php.strval(s).toLowerCase(); },
    string_upper(s) { return php.strval(s).toUpperCase(); },
    strtoupper(s) { return php.strval(s).toUpperCase(); },
    string_reverse(s) { return php.strval(s).split('').reverse().join(''); },
    string_rep(s, n, sep) {
      const count = Math.max(0, Math.floor(Number(n) || 0));
      if (count === 0) return '';
      const str = php.strval(s);
      if (sep !== undefined && sep !== null) return Array(count).fill(str).join(php.strval(sep));
      return str.repeat(count);
    },
    string_sub(s, i, j) {
      const str = php.strval(s);
      const n = str.length;
      let start = Math.trunc(Number(i) || 1);
      let end = j === undefined || j === null ? n : Math.trunc(Number(j));
      if (start < 0) start = n + start + 1;
      if (end < 0) end = n + end + 1;
      if (start < 1) start = 1;
      if (end > n) end = n;
      if (start > end) return '';
      return str.slice(start - 1, end);
    },
    string_find(s, pat, init, plain) {
      const str = php.strval(s);
      let start = Math.trunc(Number(init) || 1);
      if (start < 0) start = Math.max(1, str.length + start + 1);
      const needle = php.strval(pat);
      const idx = str.indexOf(needle, Math.max(0, start - 1));
      return idx === -1 ? null : idx + 1;
    },
    string_gsub(s, pat, repl) {
      const str = php.strval(s);
      const needle = php.strval(pat);
      if (needle === '') return str;
      return str.split(needle).join(php.strval(repl));
    },
    string_byte(s, i) {
      const str = php.strval(s);
      let pos = Math.trunc(Number(i) || 1);
      if (pos < 0) pos = str.length + pos + 1;
      return pos >= 1 && pos <= str.length ? str.charCodeAt(pos - 1) : null;
    },
    string_char(...codes) {
      return String.fromCharCode(...codes.map((c) => Math.trunc(Number(c) || 0)));
    },
    string_format(fmt, ...args) {
      return php.sprintf(fmt, ...args);
    },
    sprintf(format, ...args) {
      let i = 0;
      return php.strval(format).replace(/%([+-0 #]*)(\d+)?(?:\.(\d+))?([dfsxXoq%])/g, (_, flags, width, prec, conv) => {
        if (conv === '%') return '%';
        const v = args[i++];
        let out;
        if (conv === 'd') out = String(Math.trunc(Number(v) || 0));
        else if (conv === 'f') out = (Number(v) || 0).toFixed(prec !== undefined ? Number(prec) : 6);
        else if (conv === 'x') out = (Math.trunc(Number(v) || 0) >>> 0).toString(16);
        else if (conv === 'X') out = (Math.trunc(Number(v) || 0) >>> 0).toString(16).toUpperCase();
        else if (conv === 'o') out = (Math.trunc(Number(v) || 0) >>> 0).toString(8);
        else if (conv === 'q') out = JSON.stringify(php.strval(v));
        else {
          out = php.tostring(v);
          if (prec !== undefined) out = out.slice(0, Number(prec));
        }
        if (width) {
          const w = Number(width);
          const padChar = flags.includes('0') && !flags.includes('-') ? '0' : ' ';
          if (out.length < w) {
            const pad = padChar.repeat(w - out.length);
            out = flags.includes('-') ? out + pad : pad + out;
          }
        }
        return out;
      });
    },
    trim(s) { return php.strval(s).trim(); },
    ltrim(s) { return php.strval(s).replace(/^\s+/, ''); },
    rtrim(s) { return php.strval(s).replace(/\s+$/, ''); },
    str_contains(h, n) { return php.strval(h).includes(php.strval(n)); },
    str_starts_with(h, n) { return php.strval(h).startsWith(php.strval(n)); },
    str_ends_with(h, n) { return php.strval(h).endsWith(php.strval(n)); },
    str_replace(search, replace, subject) {
      const needle = php.strval(search);
      if (needle === '') return php.strval(subject);
      return php.strval(subject).split(needle).join(php.strval(replace));
    },
    substr(s, start, length) {
      const str = php.strval(s);
      let st = php.intval(start);
      if (st < 0) st = Math.max(0, str.length + st);
      if (length === undefined || length === null) return str.slice(st);
      const len = php.intval(length);
      return len < 0 ? str.slice(st, Math.max(st, str.length + len)) : str.slice(st, st + len);
    },
    split(s, sep) {
      const d = php.strval(sep);
      if (d === '') return [php.strval(s)];
      return php.strval(s).split(d);
    },
    explode(sep, s) { return php.split(s, sep); },
    implode(sep, arr) {
      if (arr === undefined) { arr = sep; sep = ''; }
      return valuesOf(arr).map(php.strval).join(php.strval(sep));
    },
    rawurlencode(s) {
      return encodeURIComponent(php.strval(s)).replace(/[!'()*]/g, (c) => '%' + c.charCodeAt(0).toString(16).toUpperCase());
    },
    urlencode(s) { return php.rawurlencode(s).replace(/%20/g, '+').replace(/~/g, '%7E'); },
    http_build_query(data) {
      const out = [];
      for (const [k, v] of entriesOf(data)) {
        if (v === null || v === undefined) continue;
        out.push(php.urlencode(k) + '=' + php.urlencode(v === true ? '1' : v === false ? '0' : php.strval(v)));
      }
      return out.join('&');
    },
    escape_html(s) {
      return php.strval(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#039;' }[c]));
    },
    htmlspecialchars(s) { return php.escape_html(s); },
    nl2br(s) { return php.strval(s).replace(/\r\n|\n\r|\n|\r/g, '<br />\n'); },
    slugify(s) { return php.strval(s).toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '') || 'general'; },
    humanize(s) {
      return php.strval(s).replace(/([a-z])([A-Z])/g, '$1 $2').replace(/[_.-]+/g, ' ').trim()
        .replace(/\b\w/g, (c) => c.toUpperCase());
    },
    number_format(num, decimals, decPoint, thousandsSep) {
      const d = Math.max(0, php.intval(decimals === undefined ? 0 : decimals));
      const dp = decPoint === undefined ? '.' : php.strval(decPoint);
      const ts = thousandsSep === undefined ? ',' : php.strval(thousandsSep);
      const rounded = luaRound(Number(num) || 0, d);
      const neg = rounded < 0 ? '-' : '';
      const fixed = Math.abs(rounded).toFixed(d);
      const [intPart, fracPart] = fixed.split('.');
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
      for (const v of valuesOf(t)) {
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
    math_abs(n) { return Math.abs(Number(n) || 0); },
    abs(n) { return Math.abs(Number(n) || 0); },
    math_floor(n) { return Math.floor(Number(n) || 0); },
    floor(n) { return Math.floor(Number(n) || 0); },
    math_ceil(n) { return Math.ceil(Number(n) || 0); },
    ceil(n) { return Math.ceil(Number(n) || 0); },
    math_round(n, p) { return luaRound(Number(n) || 0, p); },
    round(n, p) { return luaRound(Number(n) || 0, p); },
    math_min(...args) { return Math.min(...args.map((x) => Number(x))); },
    min(...args) { return Math.min(...(args.length === 1 && Array.isArray(args[0]) ? args[0] : args).map((x) => Number(x))); },
    math_max(...args) { return Math.max(...args.map((x) => Number(x))); },
    max(...args) { return Math.max(...(args.length === 1 && Array.isArray(args[0]) ? args[0] : args).map((x) => Number(x))); },
    math_sqrt(n) { return Math.sqrt(Number(n) || 0); },
    math_pow(a, b) { return Math.pow(Number(a) || 0, Number(b) || 0); },
    math_fmod(a, b) { return (Number(a) || 0) % (Number(b) || 1); },
    math_clamp(n, lo, hi) { return Math.max(Number(lo), Math.min(Number(hi), Number(n))); },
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
