// Live video of one tab. Aside can't stream a tab, so a fixed program in Aside's own script tool takes a picture of it 4 to 8
// times a second, SidecarVideo turns the pictures into HEVC, and the phone asks for what is ready, one request after another.
import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { readFileSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { join, sep } from 'node:path';
import { createInterface } from 'node:readline';
import { filming } from './catalog.mjs';

const CAP = 105_000; // Aside ends a script after 120 s
const DONE = new Set(['closed', 'handed', 'failed']);
const cameras = new Set();
let live; // One phone, so one live view.

// The camera's program. The Mac writes tmp/ctl: "<number> film|pause|stop <ms between pictures>", and the number names the
// picture, so one that began before a pause is never taken for a newer one. Only web pages, and never `clip` or a new page
// size: those would change the agent's own pictures.
const program = ({ id, listed }) => `await (async () => {
  const tab = ${JSON.stringify(id)}, end = Date.now() + ${CAP};
  ${listed ? 'if (!(await listBrowserTabs()).some(t => t.targetId === tab && !t.incognito && !t.subProfileId)) return;' : ''}
  const page = await attachBrowserTab(tab), web = () => /^https?:/.test(page.url());
  for (let failed = 0; Date.now() < end;) {
    const began = Date.now(), [number, order, gap] = (await fs.readFile('tmp/ctl', 'utf8')).split(' ');
    if (order === 'stop') break;
    if (order === 'film') try {
      if (!web()) throw new Error();
      await page.screenshot({ path: 'tmp/part.jpg', timeout: 3000 });
      if (web()) await fs.rename('tmp/part.jpg', 'tmp/' + number + '.jpg');
      failed = 0;
    } catch (error) { if (++failed > 2) return; }
    await sleep(Math.max(failed ? 500 : 10, gap - (Date.now() - began)));
  }
  console.log('done');
})();`;

// Films a tab until `closing`. One `aside mcp` process: it keeps the tab attached between runs of the program, and lets go of
// it when its stdin closes. A run ends only between the agent's steps where it can: its end also ends the tab's emulated
// focus, which could close a menu the agent has open.
function film(root, tab, gap, launch, ready) {
  const child = launch(), calls = new Map(), logs = new Map();
  const me = { tab: tab.id, gap, state: 'starting', closing: false,
    wipe: () => { if (folder) rmSync(join(folder, 'tmp'), { recursive: true, force: true }); } }; // no picture stays on the disk
  let id = 0, folder, number = 0, order, began = 0, seen, checked = 0, wasBusy = false, handed = false, shut = false, gone = false;
  const say = message => child.stdin.write(JSON.stringify({ jsonrpc: '2.0', ...message }) + '\n');
  const ask = (method, params) => new Promise((done, fail) => {
    if (gone) return fail(new Error('gone'));
    calls.set(++id, { done, fail });
    say({ id, method, params });
  });
  const note = state => { me.state = state; if (live?.camera === me) live.wake?.(); };
  if (!cameras.size) process.on('SIGTERM', quit);
  cameras.add(me);
  child.stdin.on('error', () => {});
  createInterface({ input: child.stdout }).on('line', line => {
    let reply;
    try { reply = JSON.parse(line); } catch { return; }
    calls.get(reply.id)?.done(reply);
    calls.delete(reply.id);
  });
  new Promise(end => child.once('error', end).once('close', end)).then(() => {
    gone = true;
    cameras.delete(me);
    if (!cameras.size) process.off('SIGTERM', quit);
    for (const { fail } of calls.values()) fail(new Error('gone'));
    me.wipe();
  }).catch(() => {});

  async function run(code) {
    const late = setTimeout(() => child.kill(), CAP + 25_000); // SIGTERM: the CLI still lets go of the tab
    try {
      const { result } = await ask('tools/call', { name: 'repl', arguments: { code, title: 'Farside live view' } });
      return (result?.content ?? []).map(part => part.text ?? '').join('\n');
    } finally { clearTimeout(late); }
  }
  function tell(next) {
    const file = name => join(folder, 'tmp', name);
    rmSync(file(number + '.jpg'), { force: true });
    order = next;
    writeFileSync(file('next'), `${++number} ${order} ${me.gap}`);
    renameSync(file('next'), file('ctl'));
  }
  function check() {
    if (!order || order === 'stop') return; // between runs
    const file = join(folder, 'tmp', number + '.jpg'), at = statSync(file, { throwIfNoEntry: false })?.mtimeMs;
    const picture = at && at !== seen ? readFileSync(file) : undefined;
    if (!picture && Date.now() - checked < 200) return;
    // The picture first, then the check: a step that began while it was taken is in the log by now.
    const { show, busy, handedOff } = filming(root, tab.id, logs), age = Date.now() - began, stepEnded = wasBusy && !busy;
    [checked, wasBusy, handed] = [Date.now(), busy, handedOff];
    if (picture) seen = at;
    if (me.closing || handed) { if (!busy) tell('stop'); else if (order !== 'pause') tell('pause'); return; }
    if (show && picture) { if (me.state !== 'live') note('live'); feed(me, picture, at); }
    if (!show && me.state !== 'paused') note('paused');
    const next = !busy && age > (stepEnded ? 5000 : 90_000) ? 'stop' : show ? 'film' : 'pause';
    if (next !== order) tell(next);
  }
  // The folder is gone, say: end the program's run with the process.
  const timer = setInterval(() => { try { check(); } catch { me.closing = true; child.stdin.end(); } }, 30);

  (async () => {
    await ask('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'farside', version: '1' } });
    say({ method: 'notifications/initialized' });
    const made = await run(`await fs.mkdir('tmp', { recursive: true }); console.log('folder=' + pwd);`);
    const dir = realpathSync(made.match(/^folder=(.+)$/m)[1]);
    if (!dir.startsWith(realpathSync(join(root, 'sessions')) + sep)) return;
    folder = dir;
    await ready; // a single picture still being taken
    while (!me.closing && !handed) {
      began = Date.now();
      tell(filming(root, tab.id, logs).show ? 'film' : 'pause');
      if (/^done$/m.test(await run(program(tab)))) continue;
      // It failed. "Closed" is final for the phone, anything else it tries again.
      shut = /^shut$/m.test(await run(`if (!(await listBrowserTabs()).some(t => t.targetId === ${JSON.stringify(tab.id)})) console.log('shut');`));
      break;
    }
  })().catch(() => {}).then(() => {
    clearInterval(timer);
    note(handed ? 'handed' : shut ? 'closed' : 'failed');
    child.stdin.end();
    setTimeout(() => child.kill(), 10_000).unref();
  });
  return me;
}

// Uninstall, Pair and a shutdown end the helper this way, also in the middle of a video.
function quit() {
  for (const camera of cameras) camera.wipe();
  process.exit(143);
}

const words = (...numbers) => { const b = Buffer.alloc(numbers.length * 4); numbers.forEach((n, i) => b.writeUInt32BE(n, i * 4)); return b; };
function feed(camera, picture, at) {
  const v = live;
  if (v?.camera !== camera || v.bytes > v.link * 300) return; // 0.3 s still waits for the phone: skip it, before it is encoded
  // A still page gets sharper for a few pictures, then costs nothing.
  if (v.last?.equals(picture)) { if (++v.again > 5) return; } else v.again = 0;
  v.last = picture;
  v.encoder.stdin.write(Buffer.concat([words(picture.length, v.rate, Math.max(0, Math.round(at - v.began))), picture]));
}

const encoder = longest => spawn(join(import.meta.dirname, 'SidecarVideo'), [longest], { stdio: ['pipe', 'pipe', 'ignore'] });

// tab: {id, listed}, where listed means it isn't a session's, so the program looks for it among the open tabs first.
// away: through Connect from Anywhere, whose relay passes about 60 KB a second. Returns the key for next().
export function start(root, tab, away, launch, ready, encode = encoder) {
  const old = live, gap = away ? 250 : 125;
  const link = away ? 60 : 400; // KB a second, a first guess
  const v = { key: randomUUID(), link, rate: link * 5, most: away ? 1000 : 3000, out: [], bytes: 0, again: 0, sent: 0, began: Date.now(), listed: tab.listed };
  live = v;
  clearTimeout(old?.idle);
  old?.encoder.stdin.end();
  // Never two cameras on one tab: two pictures at once could undo each other's hiding of secrets. The one that films this tab
  // goes on, also when it was about to end; only the encoder starts over, with a full picture.
  v.camera = [...cameras].find(c => c.tab === tab.id && !DONE.has(c.state)) ?? film(root, tab, gap, launch, ready);
  v.camera.gap = gap;
  for (const camera of cameras) camera.closing = camera !== v.camera;
  v.encoder = encode(away ? '1280' : '1920');
  v.encoder.stdin.on('error', () => {});
  v.encoder.stdout.on('data', part => { v.out.push(part); v.bytes += part.length; v.wake?.(); });
  for (const event of ['error', 'close']) v.encoder.once(event, () => {
    v.broken = true;
    if (live === v) v.camera.closing = true;
    v.wake?.();
  });
  v.idle = setTimeout(stop, 15_000, v.key);
  return v.key;
}

export function stop(key) {
  if (live?.key !== key) return;
  clearTimeout(live.idle);
  live.camera.closing = true;
  live.encoder.stdin.end();
  live.wake?.();
  live = undefined;
}

// What is ready, or what comes within 10 s. The phone asks again once it has it all, so that is also how fast the line is.
// Call sent() when the reply has left.
export async function next(key) {
  const v = live;
  if (v?.key !== key) return;
  clearTimeout(v.idle);
  const took = Date.now() - v.left;
  if (v.sent > 6000) {
    const speed = v.sent / Math.max(5, took - (v.trip ?? 100));
    v.link += (speed - v.link) * (speed < v.link ? 0.5 : 0.2);
    v.rate = Math.round(Math.min(v.most, Math.max(150, v.link * 8 * 0.65)));
  } else if (v.left) v.trip = Math.min(v.trip ?? Infinity, took);
  const state = () => v.broken ? 'failed' : v.camera.state;
  if (!v.bytes && state() === v.told && !DONE.has(state())) {
    await new Promise(wake => { v.wake = wake; v.timer = setTimeout(wake, 10_000); });
    clearTimeout(v.timer);
    v.wake = undefined;
  }
  if (live !== v) return;
  const body = Buffer.concat(v.out);
  Object.assign(v, { out: [], bytes: 0, sent: body.length, told: state() });
  return { body, state: v.told, sent: () => {
    v.left = Date.now();
    if (live === v) v.idle = setTimeout(stop, 5000 + v.sent / v.link, key); // the phone went away
  } };
}

// The tab a session's viewer has on live video now.
export const filmed = () => live && !live.listed && !live.broken && !DONE.has(live.camera.state) ? live.camera.tab : undefined;
// A camera can outlast the phone's view until the agent's step ends. The helper stays for it, and takes no single pictures.
export const running = () => cameras.size > 0;
