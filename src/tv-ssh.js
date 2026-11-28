const { Client } = require('ssh2');

const host = process.argv[2] || process.env.TV_IP || '192.168.1.50';
const port = parseInt(process.argv[3] || process.env.TV_PORT || '9922', 10);
const user = process.argv[4] || process.env.TV_USER || 'prisoner';
const pass = process.argv[5] || process.env.TV_PASSWORD || '';
const cmd = process.argv[6] || 'id';

if (!pass) {
  console.error('Не задан пароль SSH. Укажите 5-м аргументом или через TV_PASSWORD.');
  process.exit(2);
}

const conn = new Client();
conn.on('ready', () => {
  conn.exec(cmd, (err, stream) => {
    if (err) { console.error('EXEC ERR:', err.message); conn.end(); process.exit(1); }
    let out = '', errout = '';
    stream.on('close', (code) => {
      console.log('--- STDOUT ---');
      console.log(out);
      if (errout) { console.log('--- STDERR ---'); console.log(errout); }
      console.log('--- EXIT:', code, '---');
      conn.end();
    }).on('data', d => out += d.toString()).stderr.on('data', d => errout += d.toString());
  });
}).on('error', e => { console.error('CONN ERR:', e.message); process.exit(2); })
  .on('keyboard-interactive', (name, instr, lang, prompts, finish) => finish([pass]))
  .connect({ host, port, username: user, password: pass, tryKeyboard: true, readyTimeout: 20000 });
