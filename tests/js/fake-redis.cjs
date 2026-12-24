// A Redis small enough for the cache tests: AUTH, SELECT, GET, SET [PX], PTTL, STRLEN, DEL, SCAN MATCH over RESP2.
// node fake-redis.cjs <port file> [password]. Writes its port to the file; every command goes to <port file>.log.
// GET lyn:cache:slow answers nothing, GET lyn:cache:drop hangs up, GET lyn:cache:big comes in many small pieces.
const net = require('node:net');
const fs = require('node:fs');
const [portFile, password] = process.argv.slice(2);
const data = new Map();
const bulk = (s) => (s == null ? '$-1\r\n' : '$' + s.length + '\r\n' + s + '\r\n');
const glob = (p) => new RegExp('^' + p.replace(/\\(.)|([*])|([.+?^${}()|[\]])/g, (m, esc, star, special) =>
  star ? '.*' : '\\' + (esc || special)) + '$', 's');

const server = net.createServer((sock) => {
  let buf = '';
  let authed = !password;
  sock.setEncoding('latin1'); // one character per byte: RESP counts bytes
  const write = sock.write.bind(sock);
  sock.write = (s) => write(s, 'latin1');
  sock.on('error', () => {});
  sock.on('data', (chunk) => {
    buf += chunk;
    for (;;) {
      const head = /^\*(\d+)\r\n/.exec(buf);
      if (!head) return;
      let pos = head[0].length;
      const args = [];
      for (let i = 0; i < Number(head[1]); i++) {
        const len = /^\$(\d+)\r\n/.exec(buf.slice(pos));
        if (!len) return;
        pos += len[0].length;
        const n = Number(len[1]);
        if (buf.length < pos + n + 2) return;
        args.push(buf.slice(pos, pos + n));
        pos += n + 2;
      }
      buf = buf.slice(pos);
      fs.appendFileSync(portFile + '.log', args.slice(0, 2).join(' ') + '\n');
      const cmd = args[0].toUpperCase();
      if (cmd === 'AUTH') {
        authed = args[args.length - 1] === password;
        sock.write(authed ? '+OK\r\n' : '-WRONGPASS invalid password ' + args[args.length - 1] + '\r\n');
      } else if (!authed) sock.write('-NOAUTH Authentication required.\r\n');
      else if (cmd === 'SELECT') sock.write('+OK\r\n');
      else if (cmd === 'GET') {
        if (args[1] === 'lyn:cache:slow') return;
        if (args[1] === 'lyn:cache:drop') { data.set(args[1], '"back"'); if (!server.dropped) { server.dropped = true; sock.destroy(); return; } }
        const e = data.get(args[1]);
        const v = e && typeof e === 'object' ? (e.until && e.until <= Date.now() ? null : e.v) : e;
        const out = bulk(v);
        if (args[1] === 'lyn:cache:big') {
          const mid = Math.floor(out.length / 2);
          sock.write(out.slice(0, 3));
          setTimeout(() => sock.write(out.slice(3, mid)), 10);
          setTimeout(() => sock.write(out.slice(mid)), 20);
        } else sock.write(out);
      } else if (cmd === 'SET') {
        data.set(args[1], { v: args[2], until: args[3] === 'PX' ? Date.now() + Number(args[4]) : 0 });
        sock.write('+OK\r\n');
      } else if (cmd === 'PTTL') {
        const e = data.get(args[1]);
        sock.write(':' + (!e || (e.until && e.until <= Date.now()) ? -2 : e.until ? e.until - Date.now() : -1) + '\r\n');
      } else if (cmd === 'STRLEN') {
        sock.write(':' + (data.get(args[1])?.v ?? '').length + '\r\n');
      } else if (cmd === 'DEL') {
        let n = 0;
        for (const k of args.slice(1)) if (data.delete(k)) n++;
        sock.write(':' + n + '\r\n');
      } else if (cmd === 'SCAN') {
        const re = glob(args[3]);
        const all = [...data.keys()].filter((k) => re.test(k));
        // two pages, as a real SCAN has
        const page = args[1] === '0' ? all.slice(0, 2) : all;
        const next = args[1] === '0' && all.length > 2 ? '7' : '0';
        sock.write('*2\r\n' + bulk(next) + '*' + page.length + '\r\n' + page.map(bulk).join(''));
      } else sock.write("-ERR unknown command '" + args[0] + "', with args beginning with: " + args.slice(1).join(' ') + '\r\n');
    }
  });
});
server.listen(Number(process.env.LYN_TEST_PORT || 0), '127.0.0.1', () => {
  fs.writeFileSync(portFile + '.tmp', String(server.address().port));
  fs.renameSync(portFile + '.tmp', portFile);
});
setTimeout(() => process.exit(0), 60000).unref(); // (never outlives the tests by much)
setTimeout(() => process.exit(0), 60000);
