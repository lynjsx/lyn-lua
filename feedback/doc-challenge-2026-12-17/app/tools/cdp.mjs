// Minimal CDP driver. Usage: node cdp.mjs plan.json  (Chrome must be listening on 9289)
import fs from 'node:fs';
const plan = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
const port = plan.port || 9289;
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
async function newTarget() {
  const r = await fetch(`http://127.0.0.1:${port}/json/new?about:blank`, { method: 'PUT' });
  return r.json();
}
const t = await newTarget();
const ws = new WebSocket(t.webSocketDebuggerUrl);
await new Promise(r => ws.onopen = r);
let id = 0; const pending = new Map(); const events = [];
ws.onmessage = (m) => {
  const d = JSON.parse(m.data);
  if (d.id && pending.has(d.id)) { pending.get(d.id)(d); pending.delete(d.id); }
  else if (d.method) events.push(d);
};
const send = (method, params = {}) => new Promise(r => { const i = ++id; pending.set(i, r); ws.send(JSON.stringify({ id: i, method, params })); });
await send('Page.enable'); await send('Runtime.enable'); await send('Network.enable'); await send('Log.enable');
const results = [];
async function evaluate(expr) {
  const r = await send('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true });
  if (r.result?.exceptionDetails) return { error: r.result.exceptionDetails.exception?.description || r.result.exceptionDetails.text };
  return r.result?.result?.value;
}
for (const step of plan.steps) {
  if (step.goto) {
    const loaded = new Promise(res => { const iv = setInterval(() => { if (events.some(e => e.method === 'Page.loadEventFired' && !e._seen)) { events.forEach(e => { if (e.method === 'Page.loadEventFired') e._seen = true; }); clearInterval(iv); res(); } }, 20); });
    await send('Page.navigate', { url: step.goto });
    await Promise.race([loaded, sleep(10000)]);
    await sleep(step.wait ?? 300);
  } else if (step.eval) {
    const v = await evaluate(step.eval);
    results.push({ label: step.label || step.eval.slice(0, 60), value: v });
  } else if (step.click) {
    const v = await evaluate(`(()=>{const el=document.querySelector(${JSON.stringify(step.click)}); if(!el) return 'NO ELEMENT'; el.click(); return 'ok'})()`);
    if (v !== 'ok') results.push({ label: 'click ' + step.click, value: v });
    await sleep(step.wait ?? 150);
  } else if (step.type) {
    const [sel, text] = step.type;
    const v = await evaluate(`(()=>{const el=document.querySelector(${JSON.stringify(sel)}); if(!el) return 'NO ELEMENT'; el.value=${JSON.stringify(text)}; el.dispatchEvent(new Event('input',{bubbles:true})); el.dispatchEvent(new Event('change',{bubbles:true})); return 'ok'})()`);
    if (v !== 'ok') results.push({ label: 'type ' + sel, value: v });
    await sleep(step.wait ?? 150);
  } else if (step.sleep) {
    await sleep(step.sleep);
  }
}
const consoleMsgs = events.filter(e => e.method === 'Runtime.consoleAPICalled').map(e => e.params.type + ': ' + e.params.args.map(a => a.value ?? a.description).join(' '));
const exceptions = events.filter(e => e.method === 'Runtime.exceptionThrown').map(e => e.params.exceptionDetails.exception?.description || e.params.exceptionDetails.text);
const logs = events.filter(e => e.method === 'Log.entryAdded').map(e => e.params.entry.level + ': ' + e.params.entry.text + ' ' + (e.params.entry.url || ''));
const reqs = plan.captureRequests ? events.filter(e => e.method === 'Network.requestWillBeSent' && (!plan.captureRequests.length || plan.captureRequests.some(p => e.params.request.url.includes(p)))).map(e => ({ url: e.params.request.url, method: e.params.request.method, headers: e.params.request.headers, body: e.params.request.postData && e.params.request.postData.slice(0, 2000), bodyLen: e.params.request.postData && e.params.request.postData.length })) : undefined;
const resps = plan.captureRequests ? events.filter(e => e.method === 'Network.responseReceived' && (!plan.captureRequests.length || plan.captureRequests.some(p => e.params.response.url.includes(p)))).map(e => ({ url: e.params.response.url, status: e.params.response.status })) : undefined;
console.log(JSON.stringify({ results, console: consoleMsgs, exceptions, logs, requests: reqs, responses: resps }, null, 1));
await fetch(`http://127.0.0.1:${port}/json/close/${t.id}`);
process.exit(0);
