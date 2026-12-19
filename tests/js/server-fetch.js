'use strict';

// fetch() for the fake browser that talks to the app BrowserSession serves: with the cookies, the Origin and the
// Sec-Fetch-Site header a real browser sends, and redirects followed. Only to that server.

const http = require('node:http');

async function encode(body) {
  if (body === undefined || body === null) return { bytes: null, type: null };
  if (typeof body === 'string') return { bytes: Buffer.from(body), type: 'text/plain;charset=UTF-8' };
  const r = new Response(body); // FormData, Blob, URLSearchParams, buffers: the encoding a browser would use
  return { bytes: Buffer.from(await r.arrayBuffer()), type: r.headers.get('content-type') };
}

function send(target, method, headers, bytes, signal) {
  return new Promise((resolve, reject) => {
    const req = http.request(target, { method, headers, signal, agent: false }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, body: Buffer.concat(chunks) }));
      res.on('error', reject);
    });
    req.on('error', (e) => reject(e.name === 'AbortError' ? e : new TypeError('Failed to fetch: ' + e.message)));
    req.end(bytes || undefined);
  });
}

// origin: the app's; cookies: { name: value }, changed as the server sets them; here(): the page's URL
function serverFetch(origin, cookies, here) {
  return async (input, opts = {}) => {
    let target = new URL(typeof input === 'string' ? input : input.url || String(input), here());
    let method = (opts.method || 'GET').toUpperCase();
    let { bytes, type } = await encode(opts.body);
    for (let hops = 0; hops < 10; hops++) {
      if (target.origin !== origin) throw new TypeError('Failed to fetch: the test browser only reaches ' + origin + ', not ' + target.href);
      const headers = {};
      new Headers(opts.headers || {}).forEach((v, k) => { headers[k] = v; });
      if (bytes) {
        if (type && !headers['content-type']) headers['content-type'] = type;
        headers['content-length'] = bytes.length;
      } else if (method !== 'GET' && method !== 'HEAD') headers['content-length'] = 0;
      if (method !== 'GET' && method !== 'HEAD') headers.origin = origin;
      headers['sec-fetch-site'] = 'same-origin';
      const jar = Object.entries(cookies).map(([k, v]) => k + '=' + v).join('; ');
      if (jar) headers.cookie = jar;
      const res = await send(target, method, headers, bytes, opts.signal);
      for (const line of res.headers['set-cookie'] || []) {
        const m = /^([^=]+)=([^;]*)/.exec(line);
        if (m && (m[2] === '' || /;\s*max-age=0\b/i.test(line))) delete cookies[m[1]];
        else if (m) cookies[m[1]] = m[2];
      }
      if ([301, 302, 303, 307, 308].includes(res.status) && res.headers.location && opts.redirect !== 'manual') {
        target = new URL(res.headers.location, target);
        if (res.status < 307 && method !== 'HEAD') { method = 'GET'; bytes = null; }
        continue;
      }
      const text = async () => res.body.toString('utf8');
      return {
        ok: res.status >= 200 && res.status < 300,
        status: res.status,
        url: target.href.replace(/#.*$/, ''),
        redirected: hops > 0,
        headers: new Headers(Object.entries(res.headers).filter(([k]) => k !== 'set-cookie').map(([k, v]) => [k, String(v)])),
        text,
        json: async () => JSON.parse(await text()),
        blob: async () => new Blob([res.body], { type: res.headers['content-type'] || '' }),
        arrayBuffer: async () => new Uint8Array(res.body).buffer,
      };
    }
    throw new TypeError('Failed to fetch: too many redirects');
  };
}

// Waits until cond() is true (or returns something); fails after ms.
async function until(cond, ms = 5000) {
  const end = Date.now() + ms;
  for (;;) {
    const got = await cond();
    if (got) return got;
    if (Date.now() > end) throw new Error('until(): still not true after ' + ms + ' ms: ' + cond);
    await new Promise((r) => setTimeout(r, 10));
  }
}

module.exports = { serverFetch, until };
