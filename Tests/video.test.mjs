import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { request } from 'node:https';
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { identity, invite, serve } from '../Mac/bridge.mjs';
import { filming } from '../Mac/catalog.mjs';
import { filmed, next, running, start, stop } from '../Mac/video.mjs';

const wait = ms => new Promise(done => setTimeout(done, ms));
async function until(what, ms = 8000) {
  for (const end = Date.now() + ms; !what();) { assert.ok(Date.now() < end, 'in time: ' + what); await wait(20); }
}

// Aside's two databases, with a session that has tab T1 and another that has none.
function account(t) {
  const root = mkdtempSync(join(tmpdir(), 'farside-video-'));
  t.after(() => rmSync(root, { recursive: true }));
  mkdirSync(join(root, 'sessions'));
  const state = new DatabaseSync(join(root, 'state.db')), bay = new DatabaseSync(join(root, 'bayside.sqlite'));
  t.after(() => { state.close(); bay.close(); });
  state.exec(`CREATE TABLE sessions (id TEXT, parent_id TEXT, status TEXT, incognito INT);
    CREATE TABLE session_tabs (session_id TEXT, target_id TEXT, data TEXT);
    INSERT INTO sessions VALUES ('a', NULL, 'running', 0), ('b', NULL, 'running', 0), ('kid', 'a', 'idle', 0);
    INSERT INTO session_tabs VALUES ('a', 'T1', '{}'), ('kid', 'T1', '{}')`);
  bay.exec('CREATE TABLE bayside_events (session TEXT, seq INT, kind TEXT, body TEXT)');
  let seq = 0;
  const log = (session, e) => bay.prepare('INSERT INTO bayside_events VALUES (?,?,?,?)').run(session, ++seq, e.kind, JSON.stringify(e));
  const call = (id, code, session = 'a', name = 'repl') =>
    log(session, { kind: 'message', message: { role: 'assistant', content: [{ type: 'toolCall', id, name, arguments: { code } }] } });
  const done = (toolCallId, session = 'a') => log(session, { kind: 'message', message: { role: 'toolResult', toolCallId, content: [] } });
  return { root, state, log, call, done };
}

test('nothing is filmed while a step may fill a password or take its own picture', t => {
  const { root, state, log, call, done } = account(t);
  let logs = new Map();
  const look = (tab = 'T1') => { const { show, busy } = filming(root, tab, logs); return [show, busy]; };
  assert.deepEqual(look(), [true, false]);
  call('1', 'await page.click("a")');
  assert.deepEqual(look(), [true, true], 'an ordinary step is filmed');
  done('1');
  call('2', 'display(await page.screenshot())');
  assert.deepEqual(look(), [false, true]);
  assert.deepEqual(look('free'), [true, false], 'a tab no session uses');
  done('2');
  assert.deepEqual(look(), [true, false]);
  // A step that began and ended since the last look: the picture could still show it.
  call('3', 'await page.screenshot()'); done('3');
  assert.deepEqual(look(), [false, false]);
  assert.deepEqual(look(), [true, false]);
  // Another session's password step might be in any tab.
  call('4', 'await passwordManager.fill(page)', 'b');
  assert.deepEqual([look(), look('free')], [[false, false], [false, false]]);
  done('4', 'b');
  assert.deepEqual(look(), [true, false]);
  // Once this session filled a secret, only between its steps: a later script may use what this one prepared.
  call('5', 'globalThis.pin = secret("pin")'); done('5');
  assert.deepEqual([look(), look()], [[false, false], [true, false]]);
  call('6', 'await field.fill(pin)');
  assert.deepEqual(look(), [false, true]);
  logs = new Map();
  assert.deepEqual(look(), [false, true], 'also for a viewer that opened later');
  log('a', { kind: 'turnEnd', turnId: 't:sub', status: 'completed' });
  assert.deepEqual(look(), [false, true], 'a turn inside this one ended');
  log('a', { kind: 'turnEnd', turnId: 't', status: 'stopped' });
  assert.deepEqual(look(), [true, false], 'a stopped turn leaves no step running');
  call('7', undefined, 'a', 'ask_user_question');
  assert.deepEqual(look(), [true, false], 'waiting for you is not a step');
  done('7');
  // A subagent's own log counts as well.
  state.exec("UPDATE sessions SET status = 'running' WHERE id = 'kid'");
  call('8', 'await page.screenshot()', 'a/kid');
  assert.deepEqual(look(), [false, true]);
  state.exec("UPDATE sessions SET status = 'idle' WHERE id = 'kid'");
  state.exec(`UPDATE session_tabs SET data = '{"handedOff":true}' WHERE session_id = 'a'`);
  assert.equal(filming(root, 'T1', logs).handedOff, true);
  state.exec("UPDATE session_tabs SET data = '{}'");
  rmSync(join(root, 'bayside.sqlite'));
  assert.deepEqual(look(), [false, true], 'when it can’t tell, it shows nothing');
});

// Stands in for `aside mcp`: it runs the camera's real program, with a page whose pictures count up.
const stub = `import { createInterface } from 'node:readline';
import { appendFileSync, mkdirSync, promises as files, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
const [root, id] = process.argv.slice(2), pwd = join(root, 'sessions', '2026-12-23_' + process.pid), at = p => join(pwd, p);
const note = text => appendFileSync(join(root, 'said'), text + '\\n');
mkdirSync(pwd);
let taken = 0;
const page = { url: () => readFileSync(join(root, 'url'), 'utf8'), screenshot: async ({ path }) => {
  if (/closed|broken/.test(page.url())) throw new Error('No picture');
  appendFileSync(join(root, 'shots'), page.url() + '\\n'); await sleep(5); writeFileSync(at(path), Buffer.from([0xff, 0xd8, 0xff, ++taken, ...Array(60).fill(taken)])); } };
const sleep = ms => new Promise(done => setTimeout(done, ms));
const fs = { mkdir: (p, o) => files.mkdir(at(p), o), readFile: (p, o) => files.readFile(at(p), o), rename: (a, b) => files.rename(at(a), at(b)) };
const attachBrowserTab = async tab => { note('attach ' + tab); return page; };
const listBrowserTabs = async () => [...page.url().includes('closed') ? [] : [{ targetId: 'T1' }], { targetId: 'P1', incognito: true }];
const input = createInterface({ input: process.stdin });
input.on('line', async line => {
  const { id, method, params } = JSON.parse(line), out = [];
  if (id === undefined) return;
  let isError = false;
  if (method === 'tools/call') try {
    await new (async () => {}).constructor('fs', 'pwd', 'sleep', 'attachBrowserTab', 'listBrowserTabs', 'console', params.arguments.code)(
      fs, pwd, sleep, attachBrowserTab, listBrowserTabs, { log: (...a) => out.push(a.join(' ')) });
  } catch (e) { isError = true; out.push(String(e)); }
  console.log(JSON.stringify({ jsonrpc: '2.0', id, result: { content: [{ type: 'text', text: out.join('\\n') }], isError } }));
});
input.on('close', () => { note('closed'); process.exit(); });`;

const aside = root => {
  writeFileSync(join(root, 'mcp.mjs'), stub);
  writeFileSync(join(root, 'url'), 'https://example.org/');
  return () => spawn(process.execPath, [join(root, 'mcp.mjs'), root], { stdio: ['pipe', 'pipe', 'inherit'] });
};
const encode = () => spawn('/bin/cat', [], { stdio: ['pipe', 'pipe', 'ignore'] }); // sends each picture back as it came

test('live video films one tab, pauses where it must, and lets go of the tab', { timeout: 40_000 }, async t => {
  const { root, state, call, done } = account(t), launch = aside(root);
  const said = () => existsSync(join(root, 'said')) ? readFileSync(join(root, 'said'), 'utf8').trim().split('\n') : [];
  const film = (tab, ready) => start(root, tab, false, launch, ready, encode);
  let key, state_, over;
  t.after(() => stop(key));
  const ask = async () => { // the newest picture's number
    assert.notEqual(key, over, 'it ended: ' + state_); // the phone doesn't ask again either
    const v = await next(key);
    assert.ok(v, 'still on');
    v.sent();
    state_ = v.state;
    if (['closed', 'failed', 'handed'].includes(state_)) over = key;
    return v.body.at(-1) ?? 0;
  };
  const picture = async () => { for (let n;;) if (n = await ask()) return n; };

  let free;
  key = film({ id: 'T1' }, new Promise(done => { free = done; }));
  await wait(400);
  assert.deepEqual([said(), filmed()], [[], 'T1'], 'waits for the single picture still being taken');
  free();
  let last = 0;
  for (let i = 0; i < 4; i++) { const n = await ask(); if (n) { assert.ok(n > last); last = n; } }
  assert.ok(last > 1);
  assert.equal(state_, 'live');
  // A step that takes its own picture: no new ones, also none taken before the pause was read.
  call('1', 'await page.screenshot()');
  while (state_ !== 'paused') last = await ask() || last;
  let quiet = true;
  const waiting = picture().then(n => { quiet = false; return n; });
  await wait(700);
  assert.ok(quiet, 'nothing while it runs');
  done('1');
  assert.ok(await waiting > last && state_ === 'live', 'and it goes on after');
  // The same tab again keeps the camera; the old key is no use.
  const old = key;
  key = film({ id: 'T1' });
  assert.equal(await next(old), undefined);
  assert.ok(await picture());
  assert.deepEqual(said(), ['attach T1']);
  // Only web pages.
  writeFileSync(join(root, 'url'), 'file:///private.pdf');
  await wait(300);
  writeFileSync(join(root, 'url'), 'https://example.org/2');
  await until(() => readFileSync(join(root, 'shots'), 'utf8').includes('/2'));
  assert.ok(!readFileSync(join(root, 'shots'), 'utf8').includes('file:'));
  // Leaving during a step: the camera ends when the step does, so a menu the agent has open stays open.
  call('2', 'await page.click("a")');
  await wait(300);
  stop(key);
  assert.equal(filmed(), undefined);
  await wait(500);
  assert.ok(running() && !said().includes('closed'));
  // Back before it ended: the same camera goes on. A second one's pictures could undo this one's hiding of secrets.
  key = film({ id: 'T1' });
  assert.ok(await picture());
  assert.deepEqual([said(), filmed()], [['attach T1'], 'T1']);
  // Its encoder fails during the step, and the phone tries again.
  key = start(root, { id: 'T1' }, false, launch, undefined, () => spawn('/usr/bin/false', { stdio: ['pipe', 'pipe', 'ignore'] }));
  while (state_ !== 'failed') await ask();
  key = film({ id: 'T1' });
  assert.ok(await picture());
  stop(key);
  done('2');
  await until(() => !running());
  assert.deepEqual(said(), ['attach T1', 'closed']);
  await until(() => !readdirSync(join(root, 'sessions'), { recursive: true }).some(name => name.includes('tmp'))); // no picture left

  // A tab that isn't a session's must be among the open tabs, and not a private one.
  key = film({ id: 'P1', listed: true });
  while (state_ !== 'failed') await ask();
  await until(() => !running());
  assert.ok(!said().includes('attach P1'));
  // It closes, or Aside hands it to you.
  for (const [end, how] of [['closed', () => writeFileSync(join(root, 'url'), 'https://closed.example/')],
    ['failed', () => writeFileSync(join(root, 'url'), 'https://broken.example/')], // still open, so the phone tries again
    ['failed', () => writeFileSync(join(root, 'url'), 'about:blank')],
    ['handed', () => state.exec(`UPDATE session_tabs SET data = '{"handedOff":true}' WHERE session_id = 'a'`)]]) {
    writeFileSync(join(root, 'url'), 'https://example.org/');
    key = film({ id: 'T1' });
    while (state_ !== 'live') await ask();
    how();
    while (!['closed', 'failed', 'handed'].includes(state_)) await ask();
    assert.deepEqual([state_, filmed()], [end, undefined]);
    await until(() => !running());
  }
  // The encoder is missing: the phone hears so, and the camera ends.
  state.exec("UPDATE session_tabs SET data = '{}'");
  key = start(root, { id: 'T1' }, true, launch, undefined, () => spawn(join(root, 'missing'), { stdio: ['pipe', 'pipe', 'ignore'] }));
  while (state_ !== 'failed') await ask();
  await until(() => !running());
  stop(key);
});

test('no picture stays on the disk when the helper is stopped during a video', { timeout: 20_000 }, async t => {
  const { root } = account(t);
  aside(root);
  const helper = spawn(process.execPath, ['--input-type=module', '-e', `import { spawn } from 'node:child_process';
    import { start } from ${JSON.stringify(new URL('../Mac/video.mjs', import.meta.url).href)};
    const run = (...args) => () => spawn(...args, { stdio: ['pipe', 'pipe', 'ignore'] });
    start(${JSON.stringify(root)}, { id: 'T1' }, false, run(process.execPath, [${JSON.stringify(join(root, 'mcp.mjs'))}, ${JSON.stringify(root)}]), undefined, run('/bin/cat', []));`],
    { stdio: 'ignore' });
  const left = () => readdirSync(join(root, 'sessions'), { recursive: true }).filter(name => name.includes('tmp'));
  await until(() => left().some(name => /\d\.jpg$/.test(name)));
  helper.kill();
  await new Promise(end => helper.once('exit', end));
  assert.deepEqual(left(), []);
});

test('the paired phone alone gets the video, and closing the viewer ends it', { timeout: 20_000 }, async t => {
  const { root, call, done } = account(t), launch = aside(root), file = join(root, 'pairing.json'), pem = identity(['127.0.0.1']);
  const { code } = invite(file, ['127.0.0.1'], 'fixture', 'demo');
  const { close, servers } = await serve(pem, [{ host: '127.0.0.1', port: 0 }], file,
    async ({ path }) => ({ key: start(root, { id: path }, false, launch, undefined, encode) }), 200);
  t.after(close);
  const send = (path, secret, input = {}) => {
    let req;
    const reply = new Promise((resolve, reject) => {
      req = request({ host: '127.0.0.1', port: servers[0].address().port, method: 'POST', path, ca: pem,
        headers: { 'Content-Type': 'application/json', Authorization: 'Bearer ' + secret } }, async res => {
        const parts = [];
        for await (const part of res) parts.push(part);
        resolve({ status: res.statusCode, headers: res.headers, body: Buffer.concat(parts) });
      }).on('error', reject);
      req.end(JSON.stringify(input));
    });
    return Object.assign(reply, { leave: () => { reply.catch(() => {}); req.destroy(); } });
  };
  const { access } = JSON.parse((await send('/pair', code)).body);
  const { key } = JSON.parse((await send('/chat', access, { action: 'videoStart', path: 'T1' })).body);
  assert.equal((await send('/chat', 'wrong', { action: 'videoNext', path: key })).status, 401);
  assert.equal((await send('/chat', access, { action: 'videoNext', path: 'other' })).status, 422);
  const ask = () => send('/chat', access, { action: 'videoNext', path: key });
  let video;
  do video = await ask(); while (!video.body.length);
  assert.deepEqual([video.status, video.headers['content-type'], video.headers['x-farside-video']], [200, 'application/octet-stream', 'live']);
  assert.deepEqual([video.body.readUInt32BE(0), video.body.length % (12 + 64)], [64, 0], 'whole pictures, byte for byte');
  call('1', 'await page.screenshot()'); // so the next request waits
  do video = await ask(); while (video.headers['x-farside-video'] !== 'paused');
  const last = ask();
  await wait(100);
  last.leave();
  await until(() => filmed() === undefined, 2000);
  await wait(700);
  assert.ok(running() && servers[0].listening, 'the helper stays until the camera could end');
  done('1');
  await until(() => !running() && !servers[0].listening);
});
