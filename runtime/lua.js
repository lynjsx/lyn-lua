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

  function zState() {
    if (!global.__lynZ) {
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
    len(v) {
      if (v === null || v === undefined) return 0;
      if (typeof v === 'string') return v.length;
      if (Array.isArray(v)) return v.length;
      if (typeof v === 'object') return Object.keys(v).length;
      return 0;
    },
    tostring(v) {
      if (v === null || v === undefined) return 'nil';
      if (typeof v === 'boolean') return v ? 'true' : 'false';
      return String(v);
    },
    tonumber(v, base) {
      if (typeof v === 'number') return v;
      if (typeof v !== 'string') return null;
      const s = v.trim();
      if (!s) return null;
      const n = base ? parseInt(s, base) : Number(s);
      return Number.isNaN(n) ? null : n;
    },
    type_of(v) {
      if (v === null || v === undefined) return 'nil';
      if (typeof v === 'boolean') return 'boolean';
      if (typeof v === 'number') return 'number';
      if (typeof v === 'string') return 'string';
      if (typeof v === 'function') return 'function';
      return 'table';
    },
    lua_index(obj, key) {
      if (obj === null || obj === undefined) return null;
      if (Array.isArray(obj) && typeof key === 'number' && Number.isInteger(key)) {
        return key >= 1 && key <= obj.length ? obj[key - 1] : null;
      }
      const val = php.at(obj, key);
      return val === undefined ? null : val;
    },
    lua_set_index(obj, key, val) {
      if (Array.isArray(obj) && typeof key === 'number' && Number.isInteger(key) && key >= 1) {
        if (val === null || val === undefined) {
          obj.splice(key - 1, 1);
        } else {
          obj[key - 1] = val;
        }
        return obj;
      }
      return php.put(obj, key, val);
    },
    lua_bool(v) {
      return v !== false && v !== null && v !== undefined;
    },
    lua_concat(a, b) {
      const sa = (a === null || a === undefined) ? '' : String(a);
      const sb = (b === null || b === undefined) ? '' : String(b);
      return sa + sb;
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
          out = php.strval(v);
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

    // --- Lua table / list helpers
    table_concat(t, sep, i, j) {
      const vals = valuesOf(t);
      const start = Math.max(1, Math.trunc(Number(i) || 1)) - 1;
      const end = j === undefined || j === null ? vals.length : Math.min(vals.length, Math.trunc(Number(j)));
      return vals.slice(start, end).map(php.strval).join(sep === undefined || sep === null ? '' : php.strval(sep));
    },
    table_insert(t, posOrVal, maybeVal) {
      if (!Array.isArray(t)) return t;
      if (maybeVal === undefined) {
        t.push(posOrVal);
      } else {
        const idx = Math.max(0, Math.min(t.length, Math.trunc(Number(posOrVal) || 1) - 1));
        t.splice(idx, 0, maybeVal);
      }
      return t;
    },
    table_remove(t, pos) {
      if (!Array.isArray(t) || t.length === 0) return null;
      const idx = pos === undefined || pos === null ? t.length - 1 : Math.trunc(Number(pos)) - 1;
      if (idx < 0 || idx >= t.length) return null;
      return t.splice(idx, 1)[0];
    },
    table_sort(t, comp) {
      if (!Array.isArray(t)) return t;
      if (typeof comp === 'function') {
        t.sort((a, b) => (comp(a, b) ? -1 : (comp(b, a) ? 1 : 0)));
      } else {
        t.sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
      }
      return t;
    },
    table_keys(t) { return keysOf(t); },
    table_values(t) { return valuesOf(t); },
    table_count(t) { return php.len(t); },
    count(t) { return php.len(t); },
    table_map(t, fn) {
      const vals = valuesOf(t);
      return vals.map((v, idx) => fn(v, idx + 1));
    },
    array_map(fn, t) {
      return valuesOf(t).map((v, idx) => fn(v, idx + 1));
    },
    table_filter(t, fn) {
      const vals = valuesOf(t);
      return typeof fn === 'function' ? vals.filter((v, idx) => php.lua_bool(fn(v, idx + 1))) : vals.filter((v) => php.lua_bool(v));
    },
    array_filter(t, fn) { return php.table_filter(t, fn); },
    table_reduce(t, fn, init) {
      let acc = init;
      for (const [k, v] of entriesOf(t)) acc = fn(acc, v, k);
      return acc;
    },
    table_find(t, fn) {
      for (const [k, v] of entriesOf(t)) {
        if (typeof fn === 'function' ? php.lua_bool(fn(v, k)) : v === fn) return v;
      }
      return null;
    },
    table_contains(t, needle) {
      for (const v of valuesOf(t)) if (v === needle) return true;
      return false;
    },
    in_array(needle, t) { return php.table_contains(t, needle); },
    table_slice(t, first, last) {
      const vals = valuesOf(t);
      const s = Math.max(1, Math.trunc(Number(first) || 1)) - 1;
      const e = last === undefined || last === null ? vals.length : Math.trunc(Number(last));
      return vals.slice(s, e);
    },
    table_merge(a, b) {
      if (Array.isArray(a) && Array.isArray(b)) return [...a, ...b];
      return { ...(a || {}), ...(b || {}) };
    },
    table_reverse(t) { return valuesOf(t).slice().reverse(); },
    table_unique(t) {
      const seen = new Set();
      const out = [];
      for (const v of valuesOf(t)) {
        const key = typeof v + ':' + String(v);
        if (!seen.has(key)) { seen.add(key); out.push(v); }
      }
      return out;
    },
    table_sum(t) { return valuesOf(t).reduce((acc, v) => acc + (Number(v) || 0), 0); },
    array_sum(t) { return php.table_sum(t); },
    array_values(t) { return valuesOf(t); },
    array_keys(t) { return keysOf(t); },
    array_merge(...arrs) {
      if (arrs.every((x) => Array.isArray(x))) return arrs.flat();
      // Own data properties only: Object.assign would turn an own "__proto__" key into the result's prototype
      const out = {};
      for (const a of arrs) {
        if (a === null || typeof a !== 'object') continue;
        for (const k of Object.keys(a)) Object.defineProperty(out, k, { value: a[k], enumerable: true, writable: true, configurable: true });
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
    json_encode(v, pretty) { return JSON.stringify(raw(v), null, pretty ? 2 : 0); },
    json_decode(s) { try { return JSON.parse(php.strval(s)); } catch { return null; } },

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
