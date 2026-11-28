const fs = require('fs');
const path = require('path');
const os = require('os');
const { Client } = require('ssh2');

const TV_IP = process.env.TV_IP || '192.168.1.50';
const SSH_PORT = 9922;
const SSH_USER = 'prisoner';
const KEY_PATH = path.join(os.homedir(), '.ssh', 'lg_webos');

if (!fs.existsSync(KEY_PATH)) {
  console.log(JSON.stringify({ ok: false, reason: 'no key' }));
  process.exit(0);
}

const conn = new Client();
let done = false;
const finish = (obj) => {
  if (done) return; done = true;
  console.log(JSON.stringify(obj));
  conn.end();
};

conn.on('ready', () => {
  conn.exec(`luna-send -n 1 -f luna://com.webos.service.connectionmanager/getStatus '{}'`, (err, stream) => {
    if (err) return finish({ ok: false, reason: err.message });
    let out = '';
    stream.on('close', () => {
      try {
        const st = JSON.parse(out.trim());
        const w = st.wifi || {};
        const wire = st.wired || {};
        const info = (w.state === 'connected') ? w : wire;
        finish({
          ok: true,
          online: st.isInternetConnectionAvailable === true,
          iface: w.state === 'connected' ? 'wifi' : 'wired',
          state: info.state || 'unknown',
          ssid: w.ssid || null,
          ip: info.ipAddress || null,
          proxy: info.proxyInfo || info.proxyinfo || { method: 'direct' }
        });
      } catch (e) {
        finish({ ok: false, reason: 'parse: ' + out.slice(0, 200) });
      }
    }).on('data', d => out += d.toString());
  });
}).on('error', (e) => finish({ ok: false, reason: e.message }))
  .connect({
    host: TV_IP, port: SSH_PORT, username: SSH_USER,
    privateKey: fs.readFileSync(KEY_PATH),
    readyTimeout: 8000,
    algorithms: { serverHostKey: ['ssh-rsa', 'rsa-sha2-256', 'rsa-sha2-512'] }
  });

setTimeout(() => finish({ ok: false, reason: 'timeout' }), 12000);
