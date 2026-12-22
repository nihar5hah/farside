// Keeps Farside signed and current on your iPhone. A free Apple ID's signing lasts 7 days and only a Mac can renew it.
//
//   node Mac/refresh.mjs install   (AutoRenew.command) choose the iPhone, start the agent, renew once now
//   node Mac/refresh.mjs run [--force]   what the agent runs: renew when due, or when the phone asked
//   node Mac/refresh.mjs uninstall
//
// The agent wakes at :00 and :30 (launchd runs a missed time once after the Mac wakes) and when the phone's Update
// button writes update.request. It renews when the signing ends within 2 days, or when asked. A new request runs at
// once; a failed run retries hourly until one succeeds. It builds the last commit of the source folder, never the
// working tree, and only after the tests pass. Then it installs the app over Wi-Fi and copies the matching Mac helper
// files. The source folder is trusted: its committed tests and build run as you. Log: ~/Library/Logs/FarsideRefresh.log.
import { execFileSync, spawnSync } from 'node:child_process';
import { appendFileSync, existsSync, statSync, statfsSync, mkdirSync, mkdtempSync, openSync, closeSync, readdirSync, readFileSync, realpathSync,
  renameSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { join } from 'node:path';
import { Problem } from './aside.mjs';

const home = homedir();
export const dir = join(home, 'Library/Application Support/SidecarChat');
const config = join(dir, 'refresh.json');   // {repo, device, team, bundle}
const stateFile = join(dir, 'signing.json'); // {device, expires, commit, subject, built, lastTry, result}
const requestFile = join(dir, 'update.request');
const lock = join(dir, 'refresh.lock'); // a folder: mkdir is atomic, so only one run builds at a time
const logFile = join(home, 'Library/Logs/FarsideRefresh.log');
const label = 'local.sidecar.chat.refresh';
const plist = join(home, 'Library/LaunchAgents', label + '.plist');
const profiles = join(home, 'Library/Developer/Xcode/UserData/Provisioning Profiles');
const backup = join(dir, 'old-profiles'); // Farside's cached profiles while a build runs; survives a killed run
// Installs set up before bundle IDs were per Apple team keep this one, so the phone keeps its pairing and data.
export const LEGACY_BUNDLE = 'local.sidecar.chat.phone';
// The Apple team and the app's bundle ID that AutoRenew.command saved.
// FARSIDE_BUNDLE_ID, else the saved one for the same team (LEGACY_BUNDLE for a config from before bundle IDs were
// saved), else farside.<team>. A bundle ID belongs to one team, so a new team never inherits the old one.
export const bundleFor = (team, old, wanted) =>
  wanted || (old?.team === team && (old.bundle || LEGACY_BUNDLE)) || `farside.${team.toLowerCase()}`;
export const appID = (c = read(config, {})) => ({ team: c.team, bundle: c.bundle || LEGACY_BUNDLE });
const HOUR = 3600e3, EARLY = 48 * HOUR, COOLDOWN = 10 * 60e3;

const read = (file, fallback) => { try { return JSON.parse(readFileSync(file, 'utf8')); } catch { return fallback; } };
function write(file, value) {
  const temp = file + '.' + process.pid;
  writeFileSync(temp, JSON.stringify(value), { mode: 0o600 });
  renameSync(temp, file);
}
const log = msg => appendFileSync(logFile, `${new Date().toISOString()} ${msg}\n`);
// A run holds the lock for at most ~1 hour (30 min build + tests and install). An older lock is left from a crash.
const busy = () => { try { return Date.now() - statSync(lock).mtimeMs < 2 * HOUR; } catch { return false; } };
function take() {
  try { mkdirSync(lock); return true; } catch { /* held, or left by a crash */ }
  if (busy()) return false;
  // Stale: replace it by renaming, so two runs that both saw it stale can't both win.
  const old = `${lock}.stale.${process.pid}`;
  try { renameSync(lock, old); } catch { return false; } // the other run renamed it first
  rmSync(old, { recursive: true, force: true });
  try { mkdirSync(lock); return true; } catch { return false; }
}

// `wanted` is when the phone (or the first install) asked, while that request is still unmet. A request newer than
// the last attempt runs at once. Otherwise: at most one attempt an hour, while a request is unmet or the signing ends
// within EARLY. ponytail: if Apple keeps returning the same expiry, this rebuilds hourly until it moves (2 days at most).
export function due(expires, now, lastTry, wanted) {
  if (wanted != null && (lastTry == null || wanted > lastTry)) return true;
  if (lastTry != null && now - lastTry < HOUR) return false;
  return wanted != null || (expires != null && expires - now < EARLY);
}
// Both run while the phone waits (status, request): a hung launchctl or git must not hang the helper.
const loaded = () => spawnSync('/bin/launchctl', ['print', `gui/${process.getuid()}/${label}`], { stdio: 'ignore', timeout: 5000 }).status === 0;

const git = (repo, ...args) => execFileSync('/usr/bin/git', ['-C', repo, ...args], { encoding: 'utf8', timeout: 5000 }).trim();

// A build needs room for DerivedData and the archive; a full disk fails it halfway and can corrupt signing.json.
export function lowDisk(path = tmpdir(), needGB = 8) {
  const { bavail, bsize } = statfsSync(path), free = Math.floor(bavail * bsize / 1e9);
  return free < needGB ? `Not enough free disk space: ${free} GB free, needs ${needGB} GB` : null;
}

// Run while holding the lock: no other run is using these. A killed run leaves its farside-refresh-* folder (DerivedData,
// gigabytes) in tmp; remove those older than 2 hours. Keep one older log next to the current one, over 5 MB.
export function tidy(tmp = tmpdir(), logPath = logFile, now = Date.now()) {
  for (const name of readdirSync(tmp)) {
    const path = join(tmp, name);
    try {
      if (name.startsWith('farside-refresh-') && now - statSync(path).mtimeMs > 2 * HOUR) rmSync(path, { recursive: true, force: true });
    } catch { /* gone already, or not ours */ }
  }
  try { if (statSync(logPath).size > 5e6) renameSync(logPath, logPath + '.1'); } catch { /* no log yet */ }
}

// What the phone shows under Settings > Farside app. Never throws: the phone needs it most when something is wrong.
export function status() {
  const s = read(stateFile, {}), c = read(config, null);
  const out = { autoRenew: !!c && loaded(), expires: s.expires ?? null, installed: s.commit ? {
    commit: s.commit.slice(0, 7), subject: s.subject ?? '', built: s.built } : null, result: s.result ?? null,
    running: busy(), lastTry: s.lastTry ? new Date(s.lastTry).toISOString() : null, latest: null, behind: 0 };
  if (out.expires) out.renewsAt = new Date(Math.max(Date.parse(out.expires) - EARLY, Date.now())).toISOString();
  if (c) try {
    const [commit, subject, date] = git(c.repo, 'log', '-1', '--format=%H%x00%s%x00%cI').split('\0');
    out.latest = { commit: commit.slice(0, 7), subject, date };
    let count = 0;
    try { count = Number(git(c.repo, 'rev-list', '--count', `${s.commit}..HEAD`)); } catch { /* amended or rebased away */ }
    // After an amend, rebase, reset or branch switch, a different commit is still an update even with no count.
    out.behind = commit === s.commit ? 0 : Math.max(count, 1);
  } catch { /* Source folder moved or not a repo: status still shows the signing. */ }
  return out;
}

// The phone's Update button. The agent watches this file, so writing it starts a run.
export function request() {
  if (!existsSync(config) || !loaded()) throw new Problem('Turn on auto-renew on the Mac first: run AutoRenew.command.');
  const s = read(stateFile, {});
  if (busy()) throw new Problem('Farside is already updating.');
  // One build per 10 minutes from the phone, failed or not. A skip (phone not reachable) costs nothing.
  const wait = s.lastTry ? s.lastTry + COOLDOWN - Date.now() : 0;
  if (wait > 0 && !String(s.result).startsWith('Skipped'))
    throw new Problem(`Farside tried to update a few minutes ago. Try again in ${Math.ceil(wait / 60e3)} min.`);
  writeFileSync(requestFile, String(Date.now()), { mode: 0o600 });
  return { queued: true };
}

function devices() {
  // With only the Command Line Tools selected (common when Homebrew came first), devicectl and xcodebuild don't exist.
  if (spawnSync('/usr/bin/xcrun', ['--find', 'devicectl'], { stdio: 'ignore' }).status !== 0)
    throw new Problem('Xcode isn’t ready. Install it, open it once, then run: sudo xcode-select -s /Applications/Xcode.app');
  const t = mkdtempSync(join(tmpdir(), 'farside-'));
  try {
    execFileSync('/usr/bin/xcrun', ['devicectl', 'list', 'devices', '--json-output', join(t, 'd.json')], { stdio: 'ignore' });
    return read(join(t, 'd.json'), {}).result?.devices ?? [];
  } finally { rmSync(t, { recursive: true, force: true }); }
}

// The phone must be on the Mac's network and unlocked since it restarted, or the install fails halfway.
function reachable(device) {
  const t = mkdtempSync(join(tmpdir(), 'farside-'));
  try {
    for (const end = Date.now() + 50e3; ;) {
      const r = spawnSync('/usr/bin/xcrun', ['devicectl', 'device', 'info', 'lockState', '--device', device,
        '--json-output', join(t, 'l.json')], { stdio: 'ignore', timeout: 60e3 });
      if (r.status === 0) return read(join(t, 'l.json'), {}).result?.unlockedSinceBoot === false
        ? 'the iPhone has not been unlocked since it restarted' : null;
      if (Date.now() > end) return 'the Mac cannot see the iPhone on the network';
      spawnSync('/bin/sleep', ['5']);
    }
  } finally { rmSync(t, { recursive: true, force: true }); }
}

function expiry(app) {
  const xml = execFileSync('/usr/bin/security', ['cms', '-D', '-i', join(app, 'embedded.mobileprovision')]);
  return new Date(execFileSync('/usr/bin/plutil', ['-extract', 'ExpirationDate', 'raw', '-o', '-', '-'],
    { input: xml, encoding: 'utf8' }).trim()).toISOString();
}

function restoreProfiles() {
  for (const f of existsSync(backup) ? readdirSync(backup) : []) {
    if (!existsSync(join(profiles, f))) renameSync(join(backup, f), join(profiles, f));
  }
  rmSync(backup, { recursive: true, force: true });
}

// Builds and installs one commit. Returns {commit, subject, expires}; the Mac helper sync is reported separately.
function build(c, out) {
  const tree = mkdtempSync(join(tmpdir(), 'farside-refresh-'));
  // step: what the phone shows when it fails, e.g. "Failed: Tests failed."
  const run = (step, bin, args, opts = {}) => {
    const r = spawnSync(bin, args, { cwd: tree, stdio: ['ignore', out, out], timeout: 1800e3, ...opts });
    if (r.status !== 0) throw new Error(step);
  };
  restoreProfiles(); // a run killed mid-build left them in the backup folder
  try {
    const commit = git(c.repo, 'rev-parse', 'HEAD'), subject = git(c.repo, 'log', '-1', '--format=%s', commit);
    run('Copying the source failed', '/bin/zsh', ['-o', 'pipefail', '-c', 'git -C "$0" archive "$1" | tar -x', c.repo, commit], { env: { PATH: '/usr/bin:/bin' } });
    // Share the repo's Rust build caches, so a renewal rebuilds only Farside's own Rust, not every crate.
    for (const crate of ['Resign', 'Resign/Tunnel']) if (existsSync(join(tree, crate))) {
      mkdirSync(join(c.repo, crate, 'target'), { recursive: true });
      symlinkSync(join(c.repo, crate, 'target'), join(tree, crate, 'target'), 'dir');
    }
    run('Tests failed', process.execPath, ['--test', ...readdirSync(join(tree, 'Tests')).filter(f => f.endsWith('.test.mjs'))
      .map(f => join('Tests', f))]);
    // Xcode reuses a cached profile until it expires, so a renewal on day 5 would still stop on day 7. Moving
    // Farside's cached profiles aside makes Xcode fetch one that lasts 7 days from now.
    mkdirSync(backup, { recursive: true, mode: 0o700 });
    for (const f of existsSync(profiles) ? readdirSync(profiles) : []) {
      if (!f.endsWith('.mobileprovision')) continue;
      const body = spawnSync('/usr/bin/security', ['cms', '-D', '-i', join(profiles, f)], { encoding: 'utf8' }).stdout;
      if (body?.includes(`.${appID(c).bundle}<`)) renameSync(join(profiles, f), join(backup, f));
    }
    const version = new Date().toISOString().replace(/\D/g, '').slice(0, 12); // UTC YYYYMMDDHHMM: newer is larger
    run('Xcode build failed', '/usr/bin/xcodebuild', ['-project', 'Farside.xcodeproj', '-scheme', 'Farside', '-configuration', 'Release',
      '-destination', 'id=' + c.device, '-derivedDataPath', join(tree, 'dd'), '-allowProvisioningUpdates',
      '-allowProvisioningDeviceRegistration', 'DEVELOPMENT_TEAM=' + c.team,
      'PRODUCT_BUNDLE_IDENTIFIER=' + appID(c).bundle, 'CURRENT_PROJECT_VERSION=' + version,
      'COMPILER_INDEX_STORE_ENABLE=NO', '-quiet', 'build']);
    const app = join(tree, 'dd/Build/Products/Release-iphoneos/Farside.app');
    const expires = expiry(app);
    run('Install on iPhone failed', '/usr/bin/xcrun', ['devicectl', 'device', 'install', 'app', '--device', c.device, app]);
    rmSync(backup, { recursive: true, force: true }); // installed: the old profiles are no longer needed
    let helper = null;
    // Keep the Mac helper in step with the app. Skipped when the helper isn't installed on this Mac.
    if (existsSync(join(dir, 'bridge.mjs'))) {
      try { run('Mac helper update failed', '/bin/zsh', [join(tree, 'Mac/Update.command')]); } catch { helper = 'the Mac helper did not update' }
    }
    return { commit, subject, expires, helper };
  } finally {
    restoreProfiles();
    rmSync(tree, { recursive: true, force: true });
  }
}

export function run(force = false) {
  const c = read(config, null);
  if (!c) return;
  const s = read(stateFile, {}), now = Date.now();
  let wanted = null;
  try { wanted = Number(readFileSync(requestFile, 'utf8')) || now; } catch { /* no request */ }
  if (!force && !due(s.expires && Date.parse(s.expires), now, s.lastTry, wanted)) return;
  if (!take()) return;
  const why = force ? 'manual' : wanted ? 'request' : 'schedule';
  let out;
  try {
    tidy();
    const full = lowDisk();
    if (full) {
      log(`${why}: skipped, ${full}`);
      // "Skipped" lets the phone ask again at once, after space is freed.
      return write(stateFile, { ...s, lastTry: now, result: `Skipped. ${full}. Free some space on the Mac; it tries again in an hour.` });
    }
    write(stateFile, { ...s, lastTry: now, result: 'running' });
    const problem = reachable(c.device);
    if (problem) {
      log(`${why}: skipped, ${problem}`);
      return write(stateFile, { ...s, lastTry: now, result: `Skipped: ${problem}. The Mac tries again in an hour.` });
    }
    out = openSync(logFile, 'a');
    log(`${why}: building the last commit`);
    const r = build(c, out);
    const before = s.expires && Date.parse(s.expires);
    // An update with days left is fine either way; a renewal must push the end date later, or it retries hourly.
    const renewed = !before || Date.parse(r.expires) > before || before - now >= EARLY;
    const result = !renewed ? 'Installed, but Apple kept the same end date. The Mac tries again in an hour.'
      : r.helper ? `Installed. ${r.helper[0].toUpperCase() + r.helper.slice(1)}: run Update.command on the Mac.` : 'ok';
    write(stateFile, { device: c.device, commit: r.commit, subject: r.subject, expires: r.expires,
      built: new Date().toISOString(), lastTry: now, result });
    rmSync(requestFile, { force: true }); // met: the agent wakes once more for the deletion and finds nothing due
    log(`${why}: installed ${r.commit.slice(0, 7)}, signing ends ${r.expires}${result === 'ok' ? '' : ` (${result})`}`);
  } catch (e) {
    try { log(`${why}: failed, ${e.message}`); } catch { /* the log folder itself may be the problem */ }
    try {
      write(stateFile, { ...s, lastTry: now,
        result: `Failed: ${e.message}. See ~/Library/Logs/FarsideRefresh.log on the Mac. It tries again in an hour.` });
    } catch { /* A full disk: the lock is still released below, so the next run is not blocked. */ }
  } finally {
    if (out !== undefined) closeSync(out);
    rmSync(lock, { recursive: true, force: true });
  }
}

export function install(repo) {
  if (!existsSync(join(dir, 'bridge.mjs'))) throw new Problem('Run Install.command first.');
  try { git(repo, 'rev-parse', 'HEAD'); } catch { throw new Problem('Run AutoRenew.command from the Farside git repo.'); }
  const team = process.env.FARSIDE_TEAM || spawnSync('/usr/bin/defaults', ['read', 'com.apple.dt.Xcode',
    'IDEProvisioningTeamManagerLastSelectedTeamID'], { encoding: 'utf8' }).stdout.trim();
  if (!/^[A-Z0-9]{10}$/.test(team)) throw new Problem('No Apple team found. Add your Apple ID in Xcode > Settings > Accounts, then open Farside.xcodeproj and choose your Personal Team under Signing & Capabilities (or set FARSIDE_TEAM to its 10-character ID).');
  // The iPhone to keep signed: FARSIDE_DEVICE, else the only paired iPhone the Mac can reach now.
  const phones = devices().filter(d => d.hardwareProperties?.platform === 'iOS' && d.hardwareProperties?.reality ===
    'physical' && d.connectionProperties?.pairingState === 'paired' && d.connectionProperties?.transportType);
  const device = process.env.FARSIDE_DEVICE || (phones.length === 1 ? phones[0].hardwareProperties.udid : '');
  if (!device) throw new Problem(phones.length
    ? 'More than one iPhone is connected. Set FARSIDE_DEVICE to the UDID of yours:\n' + phones.map(d => `  ${d.hardwareProperties.udid}  ${d.deviceProperties?.name ?? 'iPhone'}`).join('\n')
    : 'No iPhone found. Connect it by cable, unlock it and tap Trust, then try again.');
  const full = lowDisk();
  if (full) throw new Problem(`${full}. Free some space, then try again.`);
  // A bundle ID is unique across Apple, so each team gets its own: FARSIDE_BUNDLE_ID, else the saved one, else
  // farside.<team>. A config from before this has no bundle and keeps LEGACY_BUNDLE.
  const old = read(config, null);
  const bundle = bundleFor(team, old, process.env.FARSIDE_BUNDLE_ID);
  if (!/^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$/.test(bundle)) throw new Problem(`${bundle} is not a bundle ID like com.example.farside.`);
  write(config, { repo: realpathSync(repo), device, team, bundle });
  writeFileSync(join(dir, 'refresh.mjs'), readFileSync(import.meta.filename), { mode: 0o600 });
  // The stable Homebrew link (…/opt/node@22/bin/node) that started this, not the versioned Cellar path it resolves to.
  const node = process.argv0.startsWith('/') ? process.argv0 : process.execPath;
  const agent = { Label: label, ProgramArguments: [node, '--no-warnings', join(dir, 'refresh.mjs'), 'run'],
    StartCalendarInterval: [{ Minute: 0 }, { Minute: 30 }], WatchPaths: [requestFile], RunAtLoad: true, ProcessType: 'Background',
    LimitLoadToSessionType: 'Aqua', StandardOutPath: logFile, StandardErrorPath: logFile,
    EnvironmentVariables: { PATH: '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin' } };
  uninstall(true);
  writeFileSync(plist, execFileSync('/usr/bin/plutil', ['-convert', 'xml1', '-o', '-', '-'], { input: JSON.stringify(agent) }));
  const from = Date.now();
  writeFileSync(requestFile, String(from), { mode: 0o600 }); // first run renews now, so the expiry is known
  execFileSync('/bin/launchctl', ['bootstrap', 'gui/' + process.getuid(), plist]);
  console.log('Auto-renew is on. Building Farside and installing it on the iPhone now; the first time takes a few minutes.\n'
    + 'Keep the iPhone unlocked. You can close this window: the build goes on. Log: ' + logFile);
  // Follow the first run, so a failed build shows here and not only in the log.
  for (;;) {
    spawnSync('/bin/sleep', ['3']);
    const s = read(stateFile, {});
    if (s.lastTry >= from && s.result !== 'running') {
      if (/^(Failed|Skipped)/.test(s.result)) throw new Problem(s.result);
      return console.log(s.result === 'ok' ? 'Farside is on your iPhone. If it’s new there, trust your Apple ID on it, then run Pair.command.' : s.result);
    }
    if (Date.now() - from > 45 * 60e3) return;
  }
}

export function uninstall(keepPlist = false) {
  spawnSync('/bin/launchctl', ['bootout', `gui/${process.getuid()}/${label}`], { stdio: 'ignore' });
  if (!keepPlist && existsSync(plist)) execFileSync('/usr/bin/trash', [plist]);
}

if (process.argv[1] && import.meta.filename === realpathSync(process.argv[1])) {
  const [cmd] = process.argv.slice(2);
  try {
    if (cmd === 'run') run(process.argv.includes('--force'));
    else if (cmd === 'install') install(join(import.meta.dirname, '..'));
    else if (cmd === 'uninstall') { uninstall(); console.log('Auto-renew is off.'); }
    else console.log(JSON.stringify(status(), null, 2));
  } catch (e) { console.error(e.message); process.exitCode = 1; }
}
