const port = 9289; const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const ver = await (await fetch(`http://127.0.0.1:${port}/json/version`)).json();
const bws = new WebSocket(ver.webSocketDebuggerUrl); await new Promise(r => bws.onopen = r);
let bid = 0; const bp = new Map(); const events = [];
bws.onmessage = (m) => { const d = JSON.parse(m.data); if (d.id && bp.has(d.id)) { bp.get(d.id)(d); bp.delete(d.id); } else events.push(d); };
const bsend = (method, params = {}, sessionId) => new Promise(r => { const i = ++bid; bp.set(i, r); bws.send(JSON.stringify({ id: i, method, params, sessionId })); });
const ctx = (await bsend('Target.createBrowserContext')).result.browserContextId;
const tid = (await bsend('Target.createTarget', { url: 'about:blank', browserContextId: ctx })).result.targetId;
const sid = (await bsend('Target.attachToTarget', { targetId: tid, flatten: true })).result.sessionId;
await bsend('Runtime.enable', {}, sid); await bsend('Network.enable', {}, sid);
await bsend('Page.navigate', { url: 'http://127.0.0.1:9280/chat' }, sid); await sleep(1500);
const ev = async (expr) => (await bsend('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true }, sid)).result?.result?.value;
const mode = process.argv[2];
if (mode === 'burst') { await ev("for (let i=0;i<30;i++) document.getElementById('click').click(); 1"); }
else { for (let i = 0; i < 30; i++) { await ev("document.getElementById('click').click(); 1"); await sleep(60); } }
await sleep(3000);
const a = await ev("document.getElementById('clicks').textContent");
await ev("document.getElementById('click').click(); 1"); await sleep(800);
const b = await ev("document.getElementById('clicks').textContent");
const rpcs = events.filter(e => e.method === 'Network.requestWillBeSent' && e.params.request.url.includes('/_lyn/rpc')).length;
const cookies = (await bsend('Network.getCookies', { urls: ['http://127.0.0.1:9280/'] }, sid)).result.cookies.map(c => c.name);
console.log(JSON.stringify({ mode, after30: a, afterOneMore: b, rpcRequests: rpcs, cookies }));
await bsend('Target.disposeBrowserContext', { browserContextId: ctx }); process.exit(0);
