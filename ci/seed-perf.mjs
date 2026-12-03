// LINIA2 (1027, п. 5.6): данные для замера скорости (uitest.yml, машина bgfg, шаг «Скорость и плавность»).
// A — L2_LOGIN; P — L2_C_LOGIN (на машине bgfg свободен), имя → «Скорость CI».
//   • чат A ↔ P: 300 сообщений, каждое 10-е — картинка 320×240 (PNG в сообщении), последним — «Скорость: последнее сообщение»;
//   • 100 групп A «Группа скорости N» по одному сообщению (список ~100 чатов).
// Группы и чаты удаляются шагом «Удалить тестовых пользователей» (жёсткое удаление топиков A и самих пользователей).
import zlib from 'node:zlib';

const API = 'wss://v2.chat-linia.site/v0/channels?apikey=AQEAAAABAAD_rAp4DJh05a1HAwFT3A6K';
function client(login, pass) {
  const ws = new WebSocket(API); let id = 0; const pend = {}; const opened = new Promise(r => ws.onopen = r);
  const c = { req: o => new Promise((res, rej) => { const k = String(++id); const key = Object.keys(o)[0]; o[key].id = k; pend[k] = res; ws.send(JSON.stringify(o)); setTimeout(() => rej(new Error('timeout ' + key)), 20000); }) };
  ws.onmessage = ev => { const m = JSON.parse(ev.data); if (m.ctrl && pend[m.ctrl.id]) { pend[m.ctrl.id](m.ctrl); delete pend[m.ctrl.id]; } };
  c.login = async () => { await opened; await c.req({ hi: { ver: '0.25' } });
    const l = await c.req({ login: { scheme: 'basic', secret: Buffer.from(login + ':' + pass).toString('base64') } }); c.uid = l.params?.user; return l.code; };
  return c;
}
function crc32(buf) {
  let c, crc = 0xFFFFFFFF;
  for (let n = 0; n < buf.length; n++) { c = (crc ^ buf[n]) & 0xFF; for (let k = 0; k < 8; k++) c = c & 1 ? 0xEDB88320 ^ (c >>> 1) : c >>> 1; crc = (crc >>> 8) ^ c; }
  return (crc ^ 0xFFFFFFFF) >>> 0;
}
function png(w, h, r0, g0, b0) {
  const raw = Buffer.alloc((w * 3 + 1) * h);
  for (let y = 0; y < h; y++) {
    raw[y * (w * 3 + 1)] = 0;
    for (let x = 0; x < w; x++) {
      const o = y * (w * 3 + 1) + 1 + x * 3;
      raw[o] = Math.min(255, r0 + x * 120 / w); raw[o + 1] = Math.min(255, g0 + y * 120 / h); raw[o + 2] = Math.min(255, b0 + (((x >> 4) + (y >> 4)) % 2) * 50);
    }
  }
  const chunk = (type, data) => {
    const len = Buffer.alloc(4); len.writeUInt32BE(data.length);
    const td = Buffer.concat([Buffer.from(type, 'ascii'), data]);
    const crc = Buffer.alloc(4); crc.writeUInt32BE(crc32(td));
    return Buffer.concat([len, td, crc]);
  };
  const ihdr = Buffer.alloc(13); ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4); ihdr[8] = 8; ihdr[9] = 2;
  return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk('IHDR', ihdr), chunk('IDAT', zlib.deflateSync(raw)), chunk('IEND', Buffer.alloc(0))]);
}

const env = process.env;
if (!env.L2_C_LOGIN) { console.log('нет L2_C_LOGIN — данные для замера скорости не созданы'); process.exit(1); }
const t0 = Date.now();
const A = client(env.L2_LOGIN, env.L2_PASSWORD);
const P = client(env.L2_C_LOGIN, env.L2_C_PASSWORD);
console.log('вход A', await A.login(), 'вход P', await P.login());
await P.req({ sub: { topic: 'me' } }).catch(() => {});
console.log('имя P', (await P.req({ set: { topic: 'me', desc: { public: { fn: env.L2_PERF_PEER_NAME || 'Скорость CI' } } } }).catch(e => ({ code: String(e) }))).code);
const tp = (await P.req({ sub: { topic: A.uid } })).topic || A.uid;
const ta = (await A.req({ sub: { topic: P.uid } })).topic || P.uid;
const drafty = { mime: 'text/x-drafty' };
let bad = 0;
const pub = async (who, topic, content, head) => {
  const r = await who.req({ pub: { topic, noecho: true, content, ...(head ? { head } : {}) } }).catch(e => ({ code: String(e) }));
  if ((r.code || 500) >= 300) { bad++; if (bad < 5) console.log('pub', r.code); }
};
const phrases = ['Привет! Как дела?', 'Отлично, спасибо. Что по проекту?', 'Макеты почти готовы, осталось пару экранов',
  'Длинное сообщение для проверки переноса строк в пузыре: текст аккуратно переносится и не наезжает на время и галочки, ' +
  'а лента при прокрутке не дёргается', 'Ок 👍', 'Созвонимся завтра в 10?', 'Давай', 'Не забудь про презентацию 📎'];
for (let i = 1; i <= 300; i++) {
  const fromA = i % 3 === 1;
  if (i % 10 === 0) {
    const img = png(320, 240, (i * 37) % 120, (i * 53) % 120, (i * 71) % 120);
    await pub(fromA ? A : P, fromA ? ta : tp, { txt: ' Фото ' + i, fmt: [{ at: 0, len: 1, key: 0 }],
      ent: [{ tp: 'IM', data: { mime: 'image/png', val: img.toString('base64'), width: 320, height: 240, name: `p${i}.png`, size: img.length } }] }, drafty);
  } else {
    await pub(fromA ? A : P, fromA ? ta : tp, `Сообщение ${i}. ${phrases[i % phrases.length]}`);
  }
}
console.log('чат 300 сообщений', Math.round((Date.now() - t0) / 1000), 'с');
let groups = 0;
for (let i = 1; i <= 100; i++) {
  const r = await A.req({ sub: { topic: 'new', set: { desc: { public: { fn: `Группа скорости ${i}` } } } } }).catch(e => ({ code: String(e) }));
  if ((r.code || 500) < 300 && r.topic) { groups++; await pub(A, r.topic, `Сообщение в группе ${i}`); await A.req({ leave: { topic: r.topic } }).catch(() => {}); }
  else if (i < 4) console.log('группа', r.code, r.text || '');
}
console.log('групп', groups);
await pub(P, tp, 'Скорость: последнее сообщение');
console.log('готово за', Math.round((Date.now() - t0) / 1000), 'с, ошибок pub:', bad);
process.exit(groups >= 90 && bad < 10 ? 0 : 1);
