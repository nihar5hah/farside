// Publishes a Farside update for Update on iPhone (iOS/AppUpdate.swift), which the phone downloads from anywhere.
//
//   node Mac/release.mjs --setup                                 once per Mac
//   node Mac/release.mjs <version> [--notes "text"] [--dry-run]  version like 1.2 or 1.2.1
//
// --setup makes Farside's one Supabase user (a random email at a non-routable domain and a random password, kept only
// in the login Keychain as farside-supabase-user) and the Ed25519 update-signing key (farside-update-signing), then
// prints the PUBLIC key that iOS/AppUpdate.swift embeds. It keeps both when they already exist. The bridge's
// cloudSession action signs in as that user and hands the paired phone the session (Mac/bridge.mjs).
// A release builds Farside-<version>.ipa from the last commit (like Mac/refresh.mjs, but unsigned, then ad-hoc signed
// with the entitlements the phone's re-signer needs), writes update.json ({payload: base64 manifest, signature: base64
// Ed25519 over those bytes}), checks it with the app's public key, and uploads to updates/<user id>/ in Farside's
// private bucket (supabase/migrations/*_update_channel.sql): the IPA first (never over an existing one: a version is
// published once), then update.json, so the phone never sees a manifest whose file is missing. Then it removes older
// IPAs but the newest one. Before the uploads it updates this Mac's helper (Update.command). --dry-run does all of it
// but the helper and the uploads, and leaves the files in the folder it prints.
// The service key comes from the Supabase CLI (supabase login) into memory only: never printed, written or passed in
// an argument. The signing key goes from the Keychain to this process the same way.
import { execFileSync, spawnSync } from 'node:child_process';
import { createHash, createPrivateKey, createPublicKey, randomBytes, sign, verify } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { basename, join } from 'node:path';
import { parseArgs } from 'node:util';
import { appID, dir } from './refresh.mjs';

// Your own Supabase project: FARSIDE_SUPABASE_REF, else the one --setup saved. The Apple team and bundle ID are the
// ones AutoRenew.command saved, so the update is the same app as the installed one.
const releaseFile = join(dir, 'release.json');
const saved = (() => { try { return JSON.parse(readFileSync(releaseFile, 'utf8')); } catch { return {}; } })();
const REF = process.env.FARSIDE_SUPABASE_REF || saved.ref || '', HOST = `https://${REF}.supabase.co`;
const { team: TEAM, bundle: BUNDLE } = appID();
const USER = ['farside-supabase-user', 'farside'], SIGNING = ['farside-update-signing', 'ed25519']; // Keychain service, account
const MAX_SIZE = 52_428_800; // the bucket's file limit (50 MB)
const IPA = /^Farside-([0-9]+(?:\.[0-9]+){0,2})\.ipa$/;
const repo = join(import.meta.dirname, '..');

const keychain = ([service, account]) => {
  const r = spawnSync('/usr/bin/security', ['find-generic-password', '-s', service, '-a', account, '-w'],
    { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
  return r.status === 0 ? r.stdout.replace(/\n$/, '') : null;
};
// Through `security -i` on stdin, so the secret is in no process's arguments. Never replaces an item.
function store(item, secret) {
  spawnSync('/usr/bin/security', ['-i'], { stdio: ['pipe', 'ignore', 'ignore'],
    input: `add-generic-password -s ${item[0]} -a ${item[1]} -X ${Buffer.from(secret).toString('hex')}\n` });
  if (keychain(item) !== secret) throw new Error(`Could not save ${item[0]} in the login Keychain.`);
}

// Ed25519 with the raw 32-byte private key (base64), as CryptoKit's Curve25519.Signing keys take it.
const privateKey = seed => createPrivateKey({ format: 'der', type: 'pkcs8',
  key: Buffer.concat([Buffer.from('302e020100300506032b657004220420', 'hex'), Buffer.from(seed, 'base64')]) });
export const publicKey = seed => Buffer.from(createPublicKey(privateKey(seed)).export({ format: 'jwk' }).x, 'base64url').toString('base64');
export const seal = (payload, seed) => JSON.stringify({ payload: payload.toString('base64'), signature: sign(null, payload, privateKey(seed)).toString('base64') });
// update.json's manifest, if its signature verifies with the public key (base64); else throws.
export function unseal(envelope, pub) {
  const e = JSON.parse(envelope), payload = Buffer.from(e.payload, 'base64');
  const key = createPublicKey({ format: 'jwk', key: { kty: 'OKP', crv: 'Ed25519', x: Buffer.from(pub, 'base64').toString('base64url') } });
  if (!verify(null, payload, key, Buffer.from(e.signature, 'base64'))) throw new Error('update.json does not verify with the app’s public key.');
  return JSON.parse(payload);
}
// The key the app checks with: iOS/AppUpdate.swift's publicKey.
export const appKey = (file = join(repo, 'iOS/AppUpdate.swift')) =>
  readFileSync(file, 'utf8').match(/static let publicKey\b.*base64Encoded: "([A-Za-z0-9+/]{43}=)"/)?.[1];

// The manifest that update.json signs, from the built app's Info.plist (as JSON) and the IPA's bytes.
export function manifest(info, ipa, version, notes, bundle = BUNDLE) {
  if (!/^[0-9]+(\.[0-9]+){0,2}$/.test(version)) throw new Error(`${version} is not a version like 1.2 or 1.2.1.`);
  const want = { CFBundleIdentifier: bundle, CFBundleShortVersionString: version };
  for (const k in want) if (info[k] !== want[k]) throw new Error(`The app's ${k} is ${info[k]}, not ${want[k]}.`);
  if (!/^[0-9]{12}$/.test(info.CFBundleVersion)) throw new Error(`The app's CFBundleVersion ${info.CFBundleVersion} is not a UTC time YYYYMMDDHHMM.`);
  if (!/^[0-9]+(\.[0-9]+)*$/.test(info.MinimumOSVersion ?? '')) throw new Error('The app has no MinimumOSVersion.');
  if (ipa.length >= MAX_SIZE) throw new Error(`The IPA is ${ipa.length} bytes; the bucket takes under ${MAX_SIZE}.`);
  return { build: Number(info.CFBundleVersion), version, file: `Farside-${version}.ipa`,
    sha256: createHash('sha256').update(ipa).digest('hex'), size: ipa.length, bundleId: bundle, minOS: info.MinimumOSVersion, notes };
}

// The other IPAs in the folder to remove: all but the newest of them. Versions compare as numbers (1.0 < 1.0.2 < 1.0.10).
export function stale(names, current) {
  const parts = n => n.match(IPA)[1].split('.').map(Number);
  const order = (a, b) => { const x = parts(a), y = parts(b); for (let i = 0; i < Math.max(x.length, y.length); i++)
    if ((x[i] ?? -1) !== (y[i] ?? -1)) return (x[i] ?? -1) - (y[i] ?? -1); return 0; };
  return names.filter(n => IPA.test(n) && n !== current).sort(order).slice(0, -1);
}

// A legacy key is a JWT and goes in both headers; a secret key (sb_secret_...) in apikey alone.
const auth = key => key.split('.').length === 3 ? { apikey: key, Authorization: `Bearer ${key}` } : { apikey: key };

// The project's service key (the legacy service_role key, else a secret key) and the key the phone sends (the
// publishable key, else the legacy anon key), from the signed-in Supabase CLI.
function apiKeys() {
  if (!/^[a-z0-9]{20}$/.test(REF)) throw new Error('Set FARSIDE_SUPABASE_REF to your Supabase project ref (Project Settings > General), then run --setup.');
  const r = spawnSync('supabase', ['projects', 'api-keys', '--project-ref', REF, '-o', 'json'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
  let list = [];
  try { list = JSON.parse(r.stdout); } catch { /* signed out: no JSON */ }
  const pick = (...tests) => tests.map(t => list.find(t)?.api_key).find(k => typeof k === 'string' && /^[\w.-]+$/.test(k));
  const keys = { service: pick(k => k.name === 'service_role', k => k.type === 'secret'),
    anon: pick(k => k.type === 'publishable', k => k.name === 'anon') };
  if (!keys.service || !keys.anon) throw new Error(`No usable API keys for project ${REF}: sign in with supabase login.`);
  return keys;
}

async function call(http, method, path, key, body, headers = {}) {
  const r = await http(`${HOST}/${path}`, { method, headers: { ...auth(key), ...headers }, body });
  const text = await r.text();
  if (!r.ok) throw new Error(`${method} ${path}: HTTP ${r.status} ${text.slice(0, 300)}`);
  return text;
}

// The IPA (no upsert), then update.json (replaced, no-cache), then the older IPAs but one. Each failure stops the rest.
export async function publish(ipa, envelope, uid, key, http = fetch, log = console.log) {
  const dir = `updates/${uid}`, name = basename(ipa), json = { 'content-type': 'application/json' };
  try { await call(http, 'POST', `storage/v1/object/${dir}/${name}`, key, readFileSync(ipa), { 'content-type': 'application/octet-stream' }); }
  catch (e) { throw new Error(`${e.message}\nNothing is published. If ${name} is already there, publish a new version.`); }
  try { await call(http, 'POST', `storage/v1/object/${dir}/update.json`, key, envelope, { ...json, 'x-upsert': 'true', 'cache-control': 'no-cache' }); }
  catch (e) { throw new Error(`${e.message}\n${name} is uploaded but update.json is not, so the phone sees nothing new. Publish a new version, or delete ${dir}/${name} in the Supabase dashboard (Storage) and run the same command again.`); }
  log(`Published ${name}: Update on iPhone offers it at its next check.`);
  try {
    const names = JSON.parse(await call(http, 'POST', 'storage/v1/object/list/updates', key, JSON.stringify({ prefix: `${uid}/`, limit: 1000 }), json)).map(o => o.name);
    const old = stale(names, name);
    if (old.length) await call(http, 'DELETE', 'storage/v1/object/updates', key, JSON.stringify({ prefixes: old.map(n => `${uid}/${n}`) }), json);
  } catch (e) { throw new Error(`${e.message}\nRemoving the older IPAs failed: delete them in the Supabase dashboard (Storage > ${dir}), keeping ${name} and the newest older one.`); }
}

async function setup(http = fetch) {
  const { service, anon } = apiKeys();
  mkdirSync(dir, { recursive: true, mode: 0o700 }); // --setup may come before Install.command
  writeFileSync(releaseFile, JSON.stringify({ ref: REF }), { mode: 0o600 });
  let user = JSON.parse(keychain(USER) ?? 'null');
  if (user) console.log(`Kept the existing Farside user ${user.userId}.`);
  else {
    const email = `farside-${randomBytes(8).toString('hex')}@farside.invalid`, password = randomBytes(32).toString('base64url');
    const r = await http(`${HOST}/auth/v1/admin/users`, { method: 'POST', headers: { ...auth(service), 'content-type': 'application/json' },
      body: JSON.stringify({ email, password, email_confirm: true }) });
    const made = await r.json().catch(() => ({}));
    if (!r.ok || typeof made.id !== 'string') throw new Error(`Creating the user failed: HTTP ${r.status} ${made.msg ?? made.message ?? ''}`);
    user = { url: HOST, anonKey: anon, email, password, userId: made.id };
    try { store(USER, JSON.stringify(user)); }
    catch (e) { throw new Error(`${e.message} Delete user ${made.id} in the Supabase dashboard (Authentication), then run --setup again.`); }
    console.log(`Made the Farside user ${made.id}; its sign-in is in the login Keychain (${USER[0]}).`);
  }
  // What the phone gets from the bridge: proves the Keychain item, the sign-in and the folder.
  const { cloudSession } = await import('./bridge.mjs');
  const s = await cloudSession(() => keychain(USER), http);
  if (s.folder !== user.userId) throw new Error(`The sign-in is user ${s.folder}, not ${user.userId}.`);
  console.log(`The bridge's cloudSession works: the phone reads updates/${s.folder}/.`);
  const settings = await (await http(`${HOST}/auth/v1/settings`, { headers: { apikey: anon } })).json();
  if (settings.disable_signup !== true) console.warn('Public sign-ups are ON. Turn them off: Supabase dashboard > Authentication > Sign In / Providers > Allow new users to sign up.');
  let seed = keychain(SIGNING);
  if (seed) console.log(`Kept the existing update-signing key (${SIGNING[0]}).`);
  else { store(SIGNING, seed = randomBytes(32).toString('base64')); console.log(`Made the update-signing key in the login Keychain (${SIGNING[0]}).`); }
  console.log(`Public key for iOS/AppUpdate.swift (publicKey): ${publicKey(seed)}`);
}

// Builds Farside-<version>.ipa from the last commit and returns the app's Info.plist (as JSON).
function build(version, ipa) {
  const tree = mkdtempSync(join(tmpdir(), 'farside-release-'));
  const run = (bin, args, opts = {}) => {
    const r = spawnSync(bin, args, { cwd: tree, stdio: ['ignore', 'inherit', 'inherit'], timeout: 1800e3, ...opts });
    if (r.status !== 0) throw new Error(`${basename(bin)} ${args[0] ?? ''} failed`.trim());
  };
  try {
    run('/bin/zsh', ['-o', 'pipefail', '-c', 'git -C "$0" archive HEAD | tar -x', repo], { env: { PATH: '/usr/bin:/bin' } });
    // Share the repo's Rust build cache, so only the re-signer itself rebuilds (not about 1 minute of crates).
    if (existsSync(join(repo, 'Resign/target')) && existsSync(join(tree, 'Resign'))) symlinkSync(join(repo, 'Resign/target'), join(tree, 'Resign/target'), 'dir');
    const stamp = new Date().toISOString().replace(/\D/g, '').slice(0, 12); // UTC YYYYMMDDHHMM: newer is larger
    run('/usr/bin/xcodebuild', ['-project', 'Farside.xcodeproj', '-scheme', 'Farside', '-configuration', 'Release',
      '-destination', 'generic/platform=iOS', '-derivedDataPath', join(tree, 'dd'), 'CODE_SIGNING_ALLOWED=NO',
      'PRODUCT_BUNDLE_IDENTIFIER=' + BUNDLE, 'CURRENT_PROJECT_VERSION=' + stamp, 'MARKETING_VERSION=' + version, 'COMPILER_INDEX_STORE_ENABLE=NO', '-quiet', 'build']);
    const app = join(tree, 'Payload/Farside.app');
    mkdirSync(join(tree, 'Payload'));
    renameSync(join(tree, 'dd/Build/Products/Release-iphoneos/Farside.app'), app);
    // The on-phone re-signer needs an entitlements blob. Use what Xcode's development signing gives the installed app,
    // so the update keeps its Keychain items and devicectl can still copy files into it.
    writeFileSync(join(tree, 'app.entitlements'), execFileSync('/usr/bin/plutil', ['-convert', 'xml1', '-o', '-', '-'],
      { input: JSON.stringify({ 'application-identifier': `${TEAM}.${BUNDLE}`, 'com.apple.developer.team-identifier': TEAM,
        'get-task-allow': true, 'keychain-access-groups': [`${TEAM}.${BUNDLE}`] }) }));
    for (const sub of ['Frameworks', 'PlugIns']) for (const f of existsSync(join(app, sub)) ? readdirSync(join(app, sub)) : [])
      run('/usr/bin/codesign', ['-f', '-s', '-', join(app, sub, f)]);
    run('/usr/bin/codesign', ['-f', '-s', '-', '--entitlements', join(tree, 'app.entitlements'), app]);
    const signed = execFileSync('/usr/bin/codesign', ['-d', '--entitlements', '-', '--xml', app], { stdio: ['ignore', 'pipe', 'ignore'] });
    if (!signed.includes(`${TEAM}.${BUNDLE}`)) throw new Error('The app’s signature lacks its entitlements.');
    run('/usr/bin/zip', ['-qry', ipa, 'Payload']);
    return JSON.parse(execFileSync('/usr/bin/plutil', ['-convert', 'json', '-o', '-', join(app, 'Info.plist')], { encoding: 'utf8' }));
  } finally { rmSync(tree, { recursive: true, force: true }); }
}

async function release(version, notes, dry) {
  if (!/^[0-9]+(\.[0-9]+){0,2}$/.test(version ?? '')) throw new Error('Usage: node Mac/release.mjs <version like 1.2> [--notes "text"] [--dry-run] | --setup');
  // The build takes the last commit, so a clean tree means you publish what you see. A dry run publishes nothing.
  if (execFileSync('/usr/bin/git', ['-C', repo, 'status', '--porcelain'], { encoding: 'utf8' }).trim()) {
    if (!dry) throw new Error('The work tree has changes: commit or stash them first (git status).');
    console.warn('The work tree has changes; the dry run builds the last commit anyway.');
  }
  if (!TEAM) throw new Error('Run Mac/AutoRenew.command first: it saves your Apple team and the app’s bundle ID.');
  const pub = appKey(), seed = keychain(SIGNING), user = JSON.parse(keychain(USER) ?? 'null');
  if (!seed || !user) throw new Error('Run node Mac/release.mjs --setup first.');
  if (publicKey(seed) !== pub) throw new Error('The signing key in the Keychain is not the one in iOS/AppUpdate.swift (publicKey).');
  const key = dry ? null : apiKeys().service;
  const out = mkdtempSync(join(tmpdir(), `farside-release-v${version}-`)), ipa = join(out, `Farside-${version}.ipa`);
  const info = build(version, ipa);
  const m = manifest(info, readFileSync(ipa), version, notes || `Farside ${version}`);
  const envelope = seal(Buffer.from(JSON.stringify(m)), seed);
  writeFileSync(join(out, 'update.json'), envelope);
  // Read back as the phone will: the signature with the app's key, then the IPA hashed again.
  const signed = unseal(readFileSync(join(out, 'update.json'), 'utf8'), pub);
  if (JSON.stringify(signed) !== JSON.stringify(manifest(info, readFileSync(ipa), version, m.notes))) throw new Error('update.json does not match the IPA.');
  console.log(`update.json is signed and matches ${basename(ipa)}: ${JSON.stringify(signed)}`);
  if (dry) return console.log(`Dry run: nothing uploaded. Files: ${out}`);
  // Update on iPhone replaces only the app, so this Mac's helper moves to the same version here. Helper first: it
  // serves older apps too, but a new app may need the new helper.
  if (existsSync(join(dir, 'bridge.mjs')) && spawnSync('/bin/zsh', [join(repo, 'Mac/Update.command')], { stdio: ['ignore', 'inherit', 'inherit'] }).status !== 0)
    throw new Error('The Mac helper did not update, so nothing is published. Run Mac/Update.command to see why.');
  await publish(ipa, envelope, user.userId, key);
  rmSync(out, { recursive: true, force: true });
}

if (process.argv[1] && import.meta.filename === realpathSync(process.argv[1])) {
  try {
    const { values: o, positionals: [version, ...extra] } = parseArgs({ allowPositionals: true,
      options: { setup: { type: 'boolean' }, notes: { type: 'string' }, 'dry-run': { type: 'boolean' } } });
    if (extra.length || (o.setup && (version || o.notes || o['dry-run']))) throw new Error('Usage: node Mac/release.mjs <version> [--notes "text"] [--dry-run] | --setup');
    await (o.setup ? setup() : release(version, o.notes, !!o['dry-run']));
  } catch (e) { console.error(e.message); process.exitCode = 1; }
}
