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

function exec(conn, cmd) {
  return new Promise((resolve, reject) => {
    conn.exec(cmd, (err, stream) => {
      if (err) return reject(err);
      let out = '', errout = '';
      stream.on('close', () => resolve({ out, errout }))
        .on('data', d => out += d.toString())
        .stderr.on('data', d => errout += d.toString());
    });
  });
}

const conn = new Client();
let done = false;
const finish = (obj) => {
  if (done) return; done = true;
  console.log(JSON.stringify(obj));
  conn.end();
  setTimeout(() => process.exit(0), 300);
};

conn.on('ready', async () => {
  try {
    const st = await exec(conn, `luna-send -n 1 -f luna://com.webos.service.connectionmanager/getStatus '{}'`);
    const status = JSON.parse(st.out.trim());
    const wifi = status.wifi || {};
    const ssid = wifi.ssid;
    const results = [];
    const wifiCmd = ssid
      ? `luna-send -n 1 -f luna://com.webos.service.connectionmanager/setProxy '{"method":"direct","ssid":"${ssid}"}'`
      : null;
    if (wifiCmd) {
      const r = await exec(conn, wifiCmd);
      results.push({ target: 'wifi', out: r.out.trim(), err: r.errout.trim() });
    }
    const r2 = await exec(conn, `luna-send -n 1 -f luna://com.webos.service.connectionmanager/setProxy '{"method":"direct"}'`);
    results.push({ target: 'default', out: r2.out.trim(), err: r2.errout.trim() });
    finish({ ok: true, results });
  } catch (e) {
    finish({ ok: false, reason: e.message });
  }
}).on('error', (e) => finish({ ok: false, reason: e.message }))
  .connect({
    host: TV_IP, port: SSH_PORT, username: SSH_USER,
    privateKey: fs.readFileSync(KEY_PATH),
    readyTimeout: 8000,
    algorithms: { serverHostKey: ['ssh-rsa', 'rsa-sha2-256', 'rsa-sha2-512'] }
  });

setTimeout(() => finish({ ok: false, reason: 'timeout' }), 25000);
