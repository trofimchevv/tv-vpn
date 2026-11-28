const http = require('http');
const fs = require('fs');
const path = require('path');
const os = require('os');
const { Client } = require('ssh2');

const TV_IP = process.env.TV_IP || '192.168.1.50';
const PROXY = process.env.AEGIS_PROXY || '192.168.1.2:1080';
const SSH_PORT = 9922;
const SSH_USER = 'prisoner';
const KEY_PATH = path.join(os.homedir(), '.ssh', 'lg_webos');
const LOG = path.join(process.env.LOCALAPPDATA, 'vpn', 'tv-setup.log');

function log(msg) {
  const line = `[${new Date().toISOString()}] ${msg}`;
  console.log(line);
  try { fs.appendFileSync(LOG, line + '\n'); } catch (e) {}
}

function fetchKey() {
  return new Promise((resolve, reject) => {
    const url = `http://${TV_IP}:9991/webos_rsa`;
    const req = http.get(url, { timeout: 5000 }, (res) => {
      if (res.statusCode !== 200) { res.resume(); return reject(new Error('HTTP ' + res.statusCode)); }
      let data = '';
      res.setEncoding('utf8');
      res.on('data', d => data += d);
      res.on('end', () => {
        if (!data.includes('PRIVATE KEY')) return reject(new Error('not a key'));
        fs.mkdirSync(path.dirname(KEY_PATH), { recursive: true });
        fs.writeFileSync(KEY_PATH, data, { mode: 0o600 });
        resolve(KEY_PATH);
      });
    });
    req.on('error', reject);
    req.on('timeout', () => { req.destroy(new Error('timeout')); });
  });
}

function sshExec(cmd) {
  return new Promise((resolve, reject) => {
    const conn = new Client();
    let done = false;
    conn.on('ready', () => {
      conn.exec(cmd, (err, stream) => {
        if (err) { conn.end(); return reject(err); }
        let out = '', errout = '';
        stream.on('close', () => { conn.end(); resolve({ out, errout }); })
          .on('data', d => out += d.toString())
          .stderr.on('data', d => errout += d.toString());
      });
    }).on('error', (e) => { if (!done) { done = true; reject(e); } else { reject(e); } })
      .connect({
        host: TV_IP, port: SSH_PORT, username: SSH_USER,
        privateKey: fs.readFileSync(KEY_PATH),
        readyTimeout: 20000,
        algorithms: { serverHostKey: ['ssh-rsa', 'rsa-sha2-256', 'rsa-sha2-512'] },
        keepaliveInterval: 5000
      });
  });
}

async function waitForKey(maxMinutes) {
  const end = Date.now() + maxMinutes * 60000;
  let attempt = 0;
  while (Date.now() < end) {
    attempt++;
    try {
      log(`try #${attempt}: fetching key from http://${TV_IP}:9991/webos_rsa`);
      const key = await fetchKey();
      log('key saved: ' + key);
      return;
    } catch (e) {
      if (attempt % 6 === 0) log('still waiting: ' + e.message);
      await new Promise(r => setTimeout(r, 5000));
    }
  }
  throw new Error('key server did not appear');
}

async function main() {
  log('=== TV proxy setup start ===');
  const waitMin = parseInt(process.env.TV_WAIT_MIN || '30', 10);
  await waitForKey(waitMin);

  log('testing ssh...');
  const id = await sshExec('id');
  log('ssh ok: ' + id.out.trim());

  const st = await sshExec(`luna-send -n 1 -f luna://com.webos.service.connectionmanager/getStatus '{}'`);
  log('getStatus: ' + st.out.trim());
  let status;
  try { status = JSON.parse(st.out.trim()); } catch (e) {
    throw new Error('cannot parse getStatus: ' + st.out);
  }
  const wifi = status.wifi || {};
  const ssid = wifi.ssid || wifi.networkName || wifi.SSID;
  log('wifi state=' + wifi.state + ' ssid=' + ssid + ' ip=' + wifi.ipAddress);

  let cmd;
  if (ssid) {
    cmd = `luna-send -n 1 -f luna://com.webos.service.connectionmanager/setProxy '{"method":"manual","servers":["${PROXY}"],"ssid":"${ssid}"}'`;
  } else {
    cmd = `luna-send -n 1 -f luna://com.webos.service.connectionmanager/setProxy '{"method":"manual","servers":["${PROXY}"]}'`;
  }
  log('running: ' + cmd);
  const set = await sshExec(cmd);
  log('setProxy out: ' + set.out.trim());
  if (set.errout) log('setProxy err: ' + set.errout.trim());

  const chk = await sshExec(`luna-send -n 1 -f luna://com.webos.service.connectionmanager/findProxyForURL '{"url":"https://www.youtube.com","host":"www.youtube.com"}'`);
  log('findProxyForURL: ' + chk.out.trim());

  const st2 = await sshExec(`luna-send -n 1 -f luna://com.webos.service.connectionmanager/getStatus '{}'`);
  log('getStatus after: ' + st2.out.trim());

  log('=== done ===');
}

main().catch(e => { log('ERROR: ' + e.message); process.exit(1); });
