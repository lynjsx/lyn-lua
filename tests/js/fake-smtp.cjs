// An SMTP server small enough for the mail tests.
// node fake-smtp.cjs <port file> <ssl|starttls|plain> <key> <cert>: accepts ann / "p:a\"ss\\ 1", records each mail as one JSON line in
// <port file>.log. RCPT TO <gone@x.test> is refused.
const net = require('node:net');
const tls = require('node:tls');
const fs = require('node:fs');
const [portFile, mode, keyFile, certFile] = process.argv.slice(2);
const USER = 'ann';
const PASS = 'p:a"ss\\ 1';
const cert = keyFile ? { key: fs.readFileSync(keyFile), cert: fs.readFileSync(certFile) } : null;

function talk(sock, secure, greet) {
  let buf = '';
  let data = null;
  let login = null;
  let plain = false; // curl waits for a 334 before it sends the answer
  const mail = { secure, auth: null, ehlo: null, from: null, to: [] };
  const say = (s) => sock.write(s + '\r\n');
  const check = (user, pass, how) => {
    const ok = user === USER && pass === PASS;
    mail.auth = ok ? how : null;
    say(ok ? '235 ok' : '535 5.7.8 bad credentials');
  };
  const un64 = (s) => Buffer.from(s, 'base64').toString('utf8');
  sock.setEncoding('utf8');
  sock.on('error', () => {});
  const onData = (chunk) => {
    buf += chunk;
    for (;;) {
      if (data !== null) {
        const end = buf.indexOf('\r\n.\r\n');
        if (end < 0) return;
        mail.raw = buf.slice(0, end);
        buf = buf.slice(end + 5);
        data = null;
        fs.appendFileSync(portFile + '.log', JSON.stringify(mail) + '\n');
        say('250 queued');
        continue;
      }
      const nl = buf.indexOf('\r\n');
      if (nl < 0) return;
      const line = buf.slice(0, nl);
      buf = buf.slice(nl + 2);
      const up = line.toUpperCase();
      if (plain) {
        plain = false;
        const p = un64(line).split('\0');
        check(p[1], p[2], 'plain');
      } else if (login) {
        if (login.user === undefined) { login.user = un64(line); say('334 UGFzc3dvcmQ6'); }
        else { const u = login.user; login = null; check(u, un64(line), 'login'); }
      } else if (up.startsWith('EHLO')) {
        mail.ehlo = line.slice(5);
        say('250-fake');
        if (mode === 'starttls' && !secure) say('250 STARTTLS'); else say('250 AUTH PLAIN LOGIN');
      } else if (up === 'STARTTLS' && mode === 'starttls') {
        say('220 go');
        sock.removeListener('data', onData);
        const up2 = new tls.TLSSocket(sock, { isServer: true, ...cert });
        up2.on('error', () => {});
        talk(up2, true, false);
        return;
      } else if (up.startsWith('AUTH PLAIN')) {
        const rest = line.slice(11);
        if (rest) { const p = un64(rest).split('\0'); check(p[1], p[2], 'plain'); } else { plain = true; say('334 '); }
      } else if (up.startsWith('AUTH LOGIN')) {
        login = {};
        if (line.length > 11) { login.user = un64(line.slice(11)); say('334 UGFzc3dvcmQ6'); } else say('334 VXNlcm5hbWU6');
      } else if (up.startsWith('MAIL FROM:')) { mail.from = line.slice(10); say('250 ok'); }
      else if (up.startsWith('RCPT TO:')) {
        if (up.includes('GONE@')) say('550 no such mailbox'); else { mail.to.push(line.slice(8)); say('250 ok'); }
      } else if (up === 'DATA') { data = ''; say('354 go on'); }
      else if (up === 'QUIT') { say('221 bye'); sock.end(); return; }
      else say('502 what?');
    }
  };
  sock.on('data', onData);
  if (greet) say('220 fake ESMTP');
}

const server = mode === 'ssl'
  ? tls.createServer(cert, (s) => talk(s, true, true))
  : net.createServer((s) => talk(s, false, true));
server.on('tlsClientError', () => {});
server.listen(Number(process.env.LYN_TEST_PORT || 0), '127.0.0.1', () => {
  fs.writeFileSync(portFile + '.tmp', String(server.address().port));
  fs.renameSync(portFile + '.tmp', portFile);
});
setTimeout(() => process.exit(0), 60000); // (never outlives the tests by much)
