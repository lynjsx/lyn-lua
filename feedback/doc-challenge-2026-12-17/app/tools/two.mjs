// Two isolated browser contexts (separate cookie jars) on the chat page.
const port = 9289;
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const ver = await (await fetch(`http://127.0.0.1:${port}/json/version`)).json();
const bws = new WebSocket(ver.webSocketDebuggerUrl);
await new Promise(r => bws.onopen = r);
let bid = 0; const bp = new Map();
const events = [];
bws.onmessage = (m) => { const d = JSON.parse(m.data); if (d.id && bp.has(d.id)) { bp.get(d.id)(d); bp.delete(d.id); } else events.push(d); };
const bsend = (method, params = {}, sessionId) => new Promise(r => { const i = ++bid; bp.set(i, r); bws.send(JSON.stringify({ id: i, method, params, sessionId })); });
async function open(url) {
  const ctx = (await bsend('Target.createBrowserContext')).result.browserContextId;
  const tid = (await bsend('Target.createTarget', { url: 'about:blank', browserContextId: ctx })).result.targetId;
  const sid = (await bsend('Target.attachToTarget', { targetId: tid, flatten: true })).result.sessionId;
  await bsend('Runtime.enable', {}, sid); await bsend('Page.enable', {}, sid); await bsend('Network.enable', {}, sid);
  await bsend('Page.navigate', { url }, sid);
  await sleep(1500);
  return { ctx, tid, sid };
}
const ev = async (s, expr) => { const r = await bsend('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true }, s.sid); return r.result?.exceptionDetails ? 'EXC ' + (r.result.exceptionDetails.exception?.description || r.result.exceptionDetails.text) : r.result?.result?.value; };
const type = (s, sel, v) => ev(s, `(()=>{const el=document.querySelector(${JSON.stringify(sel)}); el.value=${JSON.stringify(v)}; el.dispatchEvent(new Event('input',{bubbles:true})); return 1})()`);
const A = await open('http://127.0.0.1:9280/chat');
const B = await open('http://127.0.0.1:9280/chat');
const out = {};
out.A0 = await ev(A, "document.getElementById('mcount').textContent");
out.B0 = await ev(B, "document.getElementById('mcount').textContent");
const stamp = 'msg-' + Date.now();
await type(A, '#author', 'Alice <i>x</i>'); await type(A, '#body', stamp + ' שלום 👩‍👩‍👧');
await ev(A, "document.getElementById('send').click()");
const t0 = Date.now(); let seen = false;
for (let i = 0; i < 40; i++) { await sleep(250); const txt = await ev(B, "document.getElementById('msgs').textContent"); if (String(txt).includes(stamp)) { seen = true; break; } }
out.B_saw_A_message = seen; out.B_latency_ms = Date.now() - t0;
out.A_after = await ev(A, "document.getElementById('msgs').firstElementChild && document.getElementById('msgs').firstElementChild.innerHTML");
out.B_after = await ev(B, "document.getElementById('msgs').firstElementChild && document.getElementById('msgs').firstElementChild.innerHTML");
// rapid clicks: 30 synchronous clicks in A, 10 in B interleaved
await ev(A, "for (let i=0;i<30;i++) document.getElementById('click').click(); 1");
await ev(B, "for (let i=0;i<10;i++) document.getElementById('click').click(); 1");
await sleep(4000);
out.A_clicks = await ev(A, "document.getElementById('clicks').textContent");
out.B_clicks = await ev(B, "document.getElementById('clicks').textContent");
// 50 messages burst from B
const tb = Date.now();
for (let i = 0; i < 50; i++) { await type(B, '#body', 'burst ' + i); await ev(B, "document.getElementById('send').click()"); }
await sleep(3000);
out.burst_ms = Date.now() - tb;
out.A_count_after_burst = await ev(A, "document.getElementById('mcount').textContent + ' first=' + document.getElementById('msgs').firstElementChild.textContent");
const live = events.filter(e => e.method === 'Network.requestWillBeSent' && e.params.request.url.includes('/_lyn/live')).map(e => e.params.request.url);
out.live_requests = live.length; out.live_sample = live.slice(0, 3);
out.console = events.filter(e => e.method === 'Runtime.consoleAPICalled').map(e => e.params.args.map(a => a.value ?? a.description).join(' ').slice(0, 200));
console.log(JSON.stringify(out, null, 1));
await bsend('Target.disposeBrowserContext', { browserContextId: A.ctx });
await bsend('Target.disposeBrowserContext', { browserContextId: B.ctx });
process.exit(0);
