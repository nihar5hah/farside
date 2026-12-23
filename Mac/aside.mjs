import { execFile, spawn } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import { existsSync, mkdirSync, writeFileSync, lstatSync, rmSync, closeSync, constants, fstatSync, openSync, readSync, realpathSync } from 'node:fs';
import { archived, assistantEntry, filming, forkNote, history, historyImage, links, listed, liveTabs, models, photoNote, readableArchived, readableChild, routines, search, sessionDetails, sessionFiles, settledStep, shortenTabURL, stepDetail } from './catalog.mjs';
import { filmed, running, start } from './video.mjs';
import { homedir } from 'node:os';
import { basename, join } from 'node:path';

const home = homedir();
// FARSIDE_ASIDE, else the two places Aside itself installs its CLI (the daemon checks the same pair).
const executable = process.env.FARSIDE_ASIDE
  || ['.local/bin/aside', '.aside/bin/aside'].map(p => join(home, p)).find(p => existsSync(p)) || join(home, '.local/bin/aside');
const sessionID = /^[A-Za-z0-9_][A-Za-z0-9_-]{0,127}$/;
const providerID = /^[A-Za-z0-9_][A-Za-z0-9_.:-]{0,127}$/;
const targetID = /^[A-Za-z0-9_-]{1,128}$/;
const modelID = /^[A-Za-z0-9_][A-Za-z0-9_./:@+-]{0,255}$/;
// Choices from the CLI's own `--effort` and `--speed` options (MODEL_THINKING_LEVELS + ultrabrowse, speedOptions).
export const efforts = ['off', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max', 'ultrabrowse'];
export const speeds = ['default', 'fast', 'ultrafast'];
// New sessions only: Guard (the CLI's `ask`, the default) or Full access, as Aside's own permission picker.
const permissions = { guard: 'ask', 'full-access': 'full-access' };
const MAX_HISTORY = 1000;
const time = v => typeof v === 'string' ? Date.parse(v) : NaN;

// Daemon isSessionUnread(): CLI runs kept off the chat list never count as unread.
function unread(s) {
  const t = s.trigger;
  const cli = t?.type === 'user' && (t.client === 'mcp' || t.client === 'cli' || t.source === 'cli') ||
    t === undefined && s.title === 'Aside CLI' && s.ephemeral === true && s.incognito === false;
  const updated = time(s.updatedAt), read = time(s.readAt);
  return !(s.ephemeral === true && cli) && !Number.isNaN(updated) && (Number.isNaN(read) || read < updated);
}

export class Problem extends Error {}

const env = { HOME: home, PATH: '/usr/bin:/bin:/usr/sbin:/sbin', ASIDE_CLI_UPDATE_CHECK: '0', CI: '1' };
function cli(args, input = '', timeout = 25_000) {
  return new Promise((resolve, reject) => {
    const child = execFile(executable, ['--host', 'local', ...args], {
      env, timeout, maxBuffer: 12 * 1024 * 1024
    }, (error, stdout, stderr) => {
      let result;
      try { result = JSON.parse(stdout); } catch { /* Never return raw CLI diagnostics. */ }
      if (result?.outcome === 'timed_out' && result.session?.id) {
        resolve({ session: result.session });
      } else if (error?.code === 'ENOENT') {
        reject(new Problem('Aside’s command-line tool is not installed on this Mac (~/.local/bin/aside). Install it from Aside > Settings > Developers.'));
      } else if (error?.code === 'ERR_CHILD_PROCESS_STDIO_MAXBUFFER') { // checked before killed: Node kills the child for it
        reject(new Problem('Aside’s reply was too large to show on the phone. Open it on the Mac.'));
      } else if (error?.killed) {
        reject(new Problem('Aside may still be working. Check the chat before trying again.', {cause:{killed:true}}));
      } else if (error || !result || result.outcome === 'failed') {
        // Aside's own words when its app is closed: its background part still answers, and lists the chats.
        reject(new Problem(/is not connected to the daemon/.test(stdout + stderr) ? 'Aside isn’t open on your Mac. Open it there, then try again.'
          : 'Aside could not complete the request. Check the chat and model on your Mac.'));
      } else resolve(result);
    });
    child.stdin.on('error', () => {}); // CLI can exit before consuming input.
    child.stdin.end(input);
  });
}

// Every phone request checks the account, which costs a CLI call. Reuse a good answer for 30 s; a sign-out shows
// within that time. After 15 s ask again without waiting, so a phone in use rarely waits. Only for the real CLI, so
// callers that pass their own run always ask.
let lastAccount, asking;
export async function accountKey(run = cli) {
  if (run !== cli) return askAccount(run);
  const age = lastAccount ? Date.now() - lastAccount.at : Infinity;
  if (age >= 15_000) {
    const began = Date.now();
    asking ??= askAccount(cli).then(key => { lastAccount = { at: began, key }; return key; }).finally(() => { asking = undefined; });
    if (age >= 30_000) return asking;
    asking.catch(() => {}); // the next request after 30 s reports it
  }
  return lastAccount.key;
}
async function askAccount(run) {
  const { account } = await run(['account', 'status', '--json']);
  if (!Number.isSafeInteger(account?.id) || account.id < 0 || account.createdAt == null ||
      (account.mode === 'cloud' && (!account.hasSession || account.authStatus === 'paused')))
    throw new Problem('Sign in on the Mac.');
  return { id: account.id, identity: createHash('sha256').update(JSON.stringify([account.id, account.createdAt])).digest('hex') };
}

// A history reply with only what changed since the one the phone has (`have`, its tag): keep that one's messages from
// `drop` on, `keep` of them, then add these. A running session is polled every 2 s, and iroh's relay takes over a second
// for a whole long chat. Tags are hashes of the content, so an unchanged chat matches after the helper restarted too.
const sent = new Map();
export function changes(messages, have) {
  const rows = messages.map(m => JSON.stringify(m)), tag = createHash('sha256').update(rows.join('\n')).digest('base64url');
  const old = tag === have ? rows : sent.get(have) ?? [], drop = Math.max(0, old.indexOf(rows[0]));
  let keep = 0;
  while (keep < rows.length && rows[keep] === old[drop + keep]) keep++;
  sent.delete(tag);
  sent.set(tag, rows);
  if (sent.size > 4) sent.delete(sent.keys().next().value);
  return { tag, drop, keep, messages: messages.slice(keep) };
}

// A fixed program: nothing in it comes from the phone.
// Aside.listTabs already filters by browser mode. Use only the normal account profile.
const listTabs = 'console.log(JSON.stringify((await listBrowserTabs()).filter(t => !t.incognito && !t.subProfileId).map(({title,url,active,targetId}) => ({title,url,active,targetId}))))';

function tabReferences(result) {
  for (const part of result.run?.content ?? []) {
    if (part.type !== 'text') continue;
    let rows;
    try { rows = JSON.parse(part.text); } catch { continue; }
    if (!Array.isArray(rows)) continue;
    const tabs = [];
    for (const row of rows) {
      if (!row || row.incognito || row.subProfileId || typeof row.url !== 'string') continue;
      const url = URL.parse(row.url);
      if (!url || !['http:', 'https:'].includes(url.protocol) || url.username || url.password) continue;
      const shortened = shortenTabURL(url);
      if (url.href.length > 4096) continue;
      const title = typeof row.title === 'string' ? row.title.replace(/[\p{Cc}\p{Cf}]/gu, ' ').trim().slice(0, 256) : '';
      tabs.push({id:String(tabs.length), title:title || url.hostname, url:url.href, active:row.active === true, shortened,
        ...typeof row.targetId === 'string' && targetID.test(row.targetId) && { target:row.targetId }});
    }
    return tabs;
  }
  throw new Problem('Aside did not return the list of tabs.');
}

// Live view. Aside can't stream a tab to a script, so this takes one picture of the visible page, at its normal size and with
// the secrets Aside filled hidden. The tab is a row of the session's own tabs, never text from the phone.
// When a script run ends, Aside also ends the tab's emulated focus. In the middle of an agent's step that could close a menu
// the agent has open, so tabView only takes a picture between steps, as Aside does for its own previews.
// The script gives up by itself: a killed CLI would leave Aside attached to the tab for half an hour. It checks the address
// again, because you may have opened a file in that tab since.
const pictureScript = tab => `const shoot = async page => {
  if (/^https?:/.test(page.url())) await display(await page.screenshot({timeout: 5000}));
};
await Promise.race([attachBrowserTab(${JSON.stringify(tab)}).then(shoot),
  new Promise((_, give) => setTimeout(() => give(new Error('No answer')), 15000))]);`;
const MAX_PICTURE = 6 * 1024 * 1024;
let picturing; // the picture being taken. One at a time: two at once could undo each other's hiding of secrets.

function browse(url) {
  return new Promise((resolve, reject) => {
    const child = execFile(join(import.meta.dirname, 'SidecarBrowse'), [], {timeout:10000}, error => {
      if (error) reject(new Problem('Could not open the page in Aside on the Mac.'));
      else resolve({id:'opened'});
    });
    child.stdin.on('error', () => {});
    child.stdin.end(url);
  });
}

function readOutput(files, path) {
  const found = files.find(file => file.path === path);
  const unavailable = new Problem('This file is no longer available.');
  if (!found) throw unavailable;
  const full = join(found.dir, found.path);
  const max = 8 * 1024 * 1024;
  let fd;
  try {
    if (realpathSync(full) !== full) throw unavailable;
    fd = openSync(full, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    const stat = fstatSync(fd);
    // A directory or file could have been replaced since the listing.
    if (!stat.isFile() || stat.dev !== found.stat.dev || stat.ino !== found.stat.ino) throw unavailable;
    if (stat.size > max) throw new Problem('This file is larger than 8 MB. Open it on the Mac.');
    const data = Buffer.alloc(stat.size);
    for (let offset = 0; offset < data.length;) {
      const count = readSync(fd, data, offset, data.length - offset);
      if (!count) throw unavailable;
      offset += count;
    }
    if (fstatSync(fd).size !== stat.size) throw unavailable;
    return { name: basename(path), data: data.toString('base64') };
  } catch (error) {
    throw error instanceof Problem ? error : unavailable;
  } finally { if (fd !== undefined) closeSync(fd); }
}

// Aside's local CLI accepts text. Only explicitly sent JPEGs become private Mac files.
const photoOwner = (account, id) => createHash('sha256').update(account + '/' + id).digest('hex');
function savePhotos(root, photos, prompt) {
  if (!Array.isArray(photos) || !photos.length || photos.length > 4) throw new Problem('Choose up to four photos.');
  const images = photos.map(value => {
    if (typeof value !== 'string' || value.length > 2097152) throw new Problem('Each photo must fit in 1.5 MB.');
    const data = Buffer.from(value, 'base64');
    if (data.length < 16 || data.toString('base64') !== value || data.readUInt16BE() !== 0xffd8 ||
        data[2] !== 0xff || data.readUInt16BE(data.length - 2) !== 0xffd9)
      throw new Problem('Choose a valid JPEG image.');
    return data;
  });
  mkdirSync(root, {recursive:true, mode:0o700});
  if (realpathSync(root) !== root) throw new Problem('Check the Farside photos folder on your Mac.');
  const dir = join(root, randomBytes(16).toString('hex'));
  const paths = images.map((_, i) => join(dir, (i + 1) + '.jpg'));
  const input = prompt + photoNote + paths.join('\n');
  if (input.length > 16000 || Buffer.byteLength(input) > 32768) throw new Problem('Shorten the message to include photos.');
  mkdirSync(dir, {mode:0o700});
  try {
    images.forEach((data,i) => writeFileSync(paths[i], data, {flag:'wx', mode:0o600}));
    return {dir, input};
  } catch (error) {
    rmSync(dir, {recursive:true, force:true});
    throw error;
  }
}

// Aside's own Branch copies a session inside its app, and its CLI has no command for it. So a fork is a new session whose
// first message carries the last messages, at most 20 and 24,000 bytes, as Aside seeds a side chat.
// ponytail: text only, no tool results or open tabs. Use the CLI's own branch command once it has one.
function forkInput(prompt, id, rows) {
  const intro = `${id} (for more, try aside.sessions.messages(${JSON.stringify(id)}) in the REPL):\n\n`, lines = [];
  let room = Math.min(24000, 32768 - Buffer.byteLength(prompt + forkNote + intro));
  // Your messages and the replies that end a turn, not the notes Aside writes between its steps: those can fill all 20.
  const texts = rows.filter(m => ['user', 'assistant'].includes(m.role) && m.text)
    .filter((m, i, all) => m.role === 'user' || m.endedAt || all[i + 1]?.role !== 'assistant');
  for (const m of texts.slice(-20).reverse()) {
    // Indented, so that text it quotes from a page or an email can't pass for a message of yours.
    const who = m.role === 'user' ? 'User: ' : 'Assistant: ', text = Buffer.from(m.text.replace(/\r\n?|[\n\u2028\u2029]/g, '\n  '));
    const over = who.length + text.length + 2 - room;
    if (over > 0) {
      // The newest message always goes along, if only its end.
      if (!lines.length && room > 1000) lines.push(who + '… ' + text.subarray(over + 4).toString().replace(/^\uFFFD+/, ''));
      break;
    }
    room = -over;
    lines.unshift(who + text + '\n\n');
  }
  if (!lines.length) throw new Problem(rows.length ? 'Shorten the message to fork this session.' : 'This session has no messages to fork yet.');
  return prompt + forkNote + intro + lines.join('').trimEnd();
}

function phoneHistory(rows, root, owner) {
  for (const message of rows) {
    if (message.role !== 'user') continue;
    message.text = message.text.split(forkNote, 1)[0];
    const start = message.text.lastIndexOf(photoNote);
    if (start < 0) continue;
    const files = message.text.slice(start + photoNote.length).split('\n');
    const key = files[0].slice(root.length + 1, root.length + 33);
    if (!/^[a-f0-9]{32}$/.test(key) || files.length > 4 ||
        !files.every((file,i) => file === join(root,key,(i + 1) + '.jpg'))) continue;
    // A pasted file reference in another session must never grant access.
    message.text = message.text.slice(0, start);
    if (lstatSync(join(root,key,owner), {throwIfNoEntry:false})?.isFile())
      message.images = files.map((_, i) => 'phone/' + key + '/' + (i + 1) + '.jpg');
  }
  return rows;
}

export async function connect(run = cli, expected, base = home, openPage = browse, hold = 12_000) {
  const account = await accountKey(run);
  if (expected && account.identity !== expected) throw new Problem('The Mac account changed. Pair again.');
  const root = join(base, '.aside/u', String(account.id));
  const invoke = (args, input, timeout) => run(['--account', 'u' + account.id, ...args], input, timeout);
  async function list() {
    const rows = run === cli && listed(root);
    if (rows) return rows.filter(s => typeof s.id === 'string' && sessionID.test(s.id));
    const { sessions } = await invoke(['session', 'list', '--json']);
    return sessions.filter(s => !s.incognito && typeof s.id === 'string' && sessionID.test(s.id));
  }
  const photosRoot = join(realpathSync(base), 'Library/Application Support/SidecarChat/Photos');
  const messagesFor = (id, limit) => {
    const rows = history(root, id, limit);
    // A busy or changed database: never fall back to `session inspect`, which would replace the chat with one message.
    if (!rows) throw new Problem('Couldn’t read this session on the Mac. Pull to retry.');
    return phoneHistory(rows, photosRoot, photoOwner(account.identity, id));
  };
  function picture(tab) {
    return picturing = invoke(['repl', ...tab.profile ? ['--profile=' + tab.profile] : [],
      '--title', 'Farside', '--json', '--file', '-'], pictureScript(tab.id), 28_000).then(({ run }) => {
      const data = run.content.findLast(part => part.type === 'image').data, bytes = Buffer.from(data, 'base64');
      if (bytes.length <= MAX_PICTURE && bytes.readUInt16BE() === 0xffd8) return data;
    }).catch(() => { /* The tab closed, or its page doesn't answer: the next step tries again. */ }).finally(() => { picturing = undefined; });
  }
  // Answers at once when the phone has nothing yet (no `after`), else waits for the next step to end. A page can still be
  // loading when its step ends, so a quiet session gets a new picture at the end of each wait too. While the phone watches one
  // of these tabs live it needs no picture, only word of the tab Aside moves on to.
  async function tabView(id, wanted, after, gone) {
    for (const end = Date.now() + hold;; await new Promise(next => setTimeout(next, 500))) {
      const tabs = liveTabs(root, id), late = after == null || Date.now() >= end;
      // The last one in use: a subagent's, while the session waits for it.
      const tab = tabs.find(t => t.id === wanted) ?? tabs.findLast(t => t.current) ?? tabs[0];
      const reply = { tabs: tabs.map(({ id, title, url, shortened }) => ({ id, title, url, shortened })), shown: tab?.id };
      const film = filmed(), moved = film && tab && tab.id !== film;
      const steps = tab && !picturing && !running() ? tab.sessions.map(session => settledStep(root, session)) : [];
      const step = steps.every(Boolean) && steps.join();
      if (gone()) return reply;
      if (step && (late || step !== after)) return { ...reply, step, image: await picture(tab) };
      if (late || moved) return { ...reply, step: after ?? '' };
    }
  }
  // started: when the request reached the Mac. The phone gives up after 50 s, and a retry would send a message twice,
  // so a write that would start after 20 s is refused instead.
  return async ({ action, id, path, prompt, model, limit, confirm, effort, speed, permission, photos, have }, started = Date.now(), gone = () => false, away = false) => {
    const inTime = () => {
      if (Date.now() - started > 20_000) throw new Problem('Aside is slow right now. Nothing was sent; try again.');
    };
    const uploads = { photoNew:'new', photoResume:'resume', photoFork:'fork' };
    const uploading = Object.hasOwn(uploads, action);
    if (!uploading && photos != null) throw new Problem('Add photos to a new session or idle follow-up.');
    if (uploading) action = uploads[action];
    if (action === 'skills') {
      const skills = await invoke(['skills','list','--json']);
      return skills.filter(skill => typeof skill?.name === 'string' && providerID.test(skill.name))
        .map(({name, description}) => ({name, description:typeof description === 'string' ? description.slice(0, 1024) : ''}));
    }
    if (action === 'tabs') return tabReferences(await invoke(['repl','--json','--file','-'], listTabs));
    if (action === 'videoStart') { // path: the tab. id: its session, or none for any tab that `tabs` lists.
      const known = typeof path === 'string' && targetID.test(path);
      if (known && filming(root, path, new Map()).handedOff) throw new Problem('Aside is waiting for you in this tab on your Mac.');
      const tab = known && (id == null ? { id: path, listed: true } : liveTabs(root, id).find(t => t.id === path));
      if (!tab) throw new Problem('This tab is no longer open on your Mac.');
      if (gone()) return {}; // the viewer closed meanwhile: nobody would watch
      return { key: start(root, tab, away, () => spawn(executable, ['--host', 'local', '--account', 'u' + account.id, 'mcp',
        ...tab.profile ? ['--profile=' + tab.profile] : []], { env, stdio: ['pipe', 'pipe', 'ignore'] }), picturing) };
    }
    if (action === 'open') {
      const url = typeof prompt === 'string' && Buffer.byteLength(prompt) <= 8192 &&
        /^https:\/\//i.test(prompt) && !/[\s\p{Cc}\p{Cf}\\]/u.test(prompt) && URL.parse(prompt);
      if (!url || url.protocol !== 'https:' || url.username || url.password || Buffer.byteLength(url.href) > 8192)
        throw new Problem('Use a valid HTTPS address without login details.');
      return openPage(url.href);
    }
    if (action === 'sessions') {
      const sessions = await list();
      const details = sessionDetails(root, sessions.map(s => s.id));
      // The status may have changed between the CLI snapshot and the database read.
      for (const s of sessions) if (s.status !== 'suspended') { delete details.get(s.id)?.pending; delete details.get(s.id)?.ask; }
      return sessions.map(s => ({
        id: s.id, title: typeof s.title === 'string' && s.title.trim() || 'Untitled chat',
        status: typeof s.status === 'string' ? s.status : 'unknown',
        updatedAt: typeof s.updatedAt === 'string' ? s.updatedAt : '',
        pinned: s.pinnedAt != null, unread: unread(s), temporary: s.ephemeral === true,
        ...details.get(s.id)
      }));
    }
    if (action === 'savesChats') {
      const settings = await run(['settings', 'get']);
      return settings.accountId === account.id && settings.saveSessions === true;
    }
    if (action === 'models') return models(root);
    if (action === 'routines') return routines(root);
    if (action === 'archived') return archived(root);
    if (action === 'search') {
      if (typeof prompt !== 'string' || !prompt.trim() || prompt.includes('\0') || Buffer.byteLength(prompt) > 200)
        throw new Problem('Enter a search up to 200 bytes.');
      return search(root, prompt.trim());
    }
    if (action === 'memory') {
      if (typeof prompt !== 'string' || !prompt.trim() || prompt.includes('\0') || Buffer.byteLength(prompt) > 500)
        throw new Problem('Enter a nonempty search up to 500 bytes.');
      try {
        const results = await invoke(['memory', 'search', '--json', '--limit', '10', '--', prompt]);
        return results.filter(r => typeof r?.path === 'string' && r.path).slice(0, 10).map(({path, title, excerpt}) => ({
          path, title: typeof title === 'string' && title.trim() || basename(path),
          snippet: typeof excerpt === 'string' ? excerpt.slice(0, 500).toWellFormed() : ''
        }));
      } catch { throw new Problem('Turn on Memory in Aside on your Mac.'); }
    }
    if (!['history', 'image', 'outputs', 'file', 'links', 'tabView', 'stepDetail', 'new', 'fork', 'resume', 'stop', 'steer', 'queue', 'archive', 'delete'].includes(action))
      throw new Problem('Unknown action.');
    if (action === 'delete' && confirm !== true) throw new Problem('Confirm before deleting this chat.');
    if (action !== 'new') {
      const valid = typeof id === 'string' && sessionID.test(id), listed = valid ? await list() : [];
      // Routine runs and subagents are read-only from the phone: open them, never act on them.
      const reading = ['history', 'image', 'outputs', 'file', 'links', 'tabView', 'stepDetail', 'fork'].includes(action);
      const session = valid && (listed.find(s => s.id === id) ||
        (reading && readableChild(root, id, new Set(listed.map(s => s.id))) && { id }) ||
        // Archived sessions: read them, or delete them (confirmed), never act on them.
        ((reading || action === 'delete') && readableArchived(root, id) && { id }));
      if (!session) throw new Problem('This chat is no longer available.');
      if (action === 'links') return links(root, id);
      if (action === 'tabView') return tabView(id, path, prompt, gone); // path: the tab, prompt: the last reply's step
      if (action === 'stepDetail') { // path carries the step's callId
        const detail = typeof path === 'string' && stepDetail(root, id, path);
        if (!detail) throw new Problem('This step is no longer available.');
        return detail;
      }
      if (action === 'image') {
        const unavailable = new Problem('This image is no longer available on the Mac.');
        if (typeof path !== 'string' || path.length > 1024) throw unavailable;
        if (path.startsWith('phone/')) {
          if (!messagesFor(id, MAX_HISTORY).some(m => m.images?.includes(path)) ||
              !/^phone\/[a-f0-9]{32}\/[1-4]\.jpg$/.test(path)) throw unavailable;
          const file = path.slice(6);
          const stat = lstatSync(join(photosRoot,file), {throwIfNoEntry:false});
          if (!stat?.isFile() || stat.nlink !== 1) throw unavailable;
          return readOutput([{dir:photosRoot, path:file, stat}], file);
        }
        const bytes = historyImage(root, session, path);
        if (!bytes) throw unavailable;
        return {data:bytes.toString('base64')};
      }
      if (action === 'outputs' || action === 'file') {
        const files = sessionFiles(root, session);
        if (action === 'file') return readOutput(files, path);
        return files.map(({path, stat}) => ({ path, size: stat.size, modified: stat.mtime.toISOString() }));
      }
    }
    if (action === 'archive' || action === 'delete') {
      // `session delete` refuses non-interactive runs without --yes; the bridge requires confirm:true first.
      inTime();
      await invoke(['session', action, id, ...(action === 'delete' ? ['--yes'] : []), '--json']);
      return { id, outcome: action === 'archive' ? 'archived' : 'deleted' };
    }
    if (action === 'history') {
      if (limit != null && !(Number.isSafeInteger(limit) && limit > 0 && limit <= MAX_HISTORY))
        throw new Problem('Ask for 1 to 1000 messages.');
      let messages = messagesFor(id, limit ?? undefined);
      if (!messages.length) {
        const { answer } = await invoke(['session', 'inspect', id, '--json']);
        messages = answer ? [assistantEntry(answer)] : [];
      }
      return typeof have === 'string' ? changes(messages, have) : messages; // an app before 1.6 sends no `have`
    }
    if (action !== 'stop' && (typeof prompt !== 'string' || !prompt.trim() ||
        prompt.includes('\0') || Buffer.byteLength(prompt) > 32768))
      throw new Problem('Send a nonempty message up to 32 KB.');
    let source;
    if (action === 'fork') { // id: the session, path: the message to fork after, else all of it
      const rows = history(root, id, MAX_HISTORY), end = path == null ? rows?.length : rows?.findIndex(m => m.eventID === path) + 1;
      if (!end && (!rows || path != null)) throw new Problem('Couldn’t read this message on the Mac. Refresh the chat and try again.');
      source = rows.slice(0, end);
      action = 'new';
    }
    if (permission != null && (action !== 'new' || typeof permission !== 'string' || !Object.hasOwn(permissions, permission)))
      throw new Problem('Use permission: guard or full-access.');
    const args = action === 'new' ? ['exec', '--permission', permissions[permission ?? 'guard']] : ['session', action, id];
    if (model != null) {
      if (action !== 'new' || typeof model.provider !== 'string' || !providerID.test(model.provider) ||
          typeof model.id !== 'string' || !modelID.test(model.id))
        throw new Problem('Check the provider and model ID.');
      args.push('--model', model.provider + '/' + model.id);
    }
    // Per-run choices only: the CLI applies them to this session, never to saved settings.
    for (const [flag, value, choices] of [['--effort', effort, efforts], ['--speed', speed, speeds]]) {
      if (value == null) continue;
      if (action !== 'new' || !choices.includes(value)) throw new Problem(`Use ${flag.slice(2)}: ${choices.join(', ')}.`);
      args.push(flag, value);
    }
    args.push('--json');
    const turn = action === 'new' || action === 'resume';
    if (turn) args.push('--timeout', '5s');
    // Steer and queue accept positional arguments only. Keep prompt text after the option terminator.
    if (action === 'steer' || action === 'queue') args.push('--', prompt);
    inTime();
    const upload = uploading ? savePhotos(photosRoot, photos, prompt) : null;
    let result;
    const bindPhotos = session => writeFileSync(join(upload.dir, photoOwner(account.identity, session)), '', {flag:'wx', mode:0o600});
    try {
      if (upload && action === 'resume') bindPhotos(id);
      const input = upload?.input ?? prompt;
      result = await invoke(args, !turn ? undefined : source ? forkInput(input, id, source) : input);
    } catch (error) {
      // Killing the CLI does not cancel a turn already accepted by Aside.
      if (upload && !error?.cause?.killed) rmSync(upload.dir, {recursive:true, force:true});
      throw error;
    }
    if (upload && action === 'new') bindPhotos(result.session.id);
    let answer = result.answer ?? null;
    if (turn && typeof answer === 'string') {
      answer = answer.trim();
      // The reply, not a notice (a compaction, say) that the log placed after it.
      // Already sent: an unreadable log must not turn into an error the phone would retry.
      answer = history(root, result.session.id, 20, answer)?.findLast(m => m.role === 'assistant')?.text ?? assistantEntry(answer).text;
    }
    return { id: result.session.id, answer };
  };
}
