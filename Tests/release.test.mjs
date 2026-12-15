import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, randomBytes } from 'node:crypto';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { appKey, manifest, publicKey, publish, seal, stale, unseal } from '../Mac/release.mjs';
import { cloudSession, identity, invite, serve } from '../Mac/bridge.mjs';

const info = { CFBundleIdentifier: 'farside.example', CFBundleShortVersionString: '1.2', CFBundleVersion: '202612151030',
  MinimumOSVersion: '18.0' };

test('the manifest names the IPA and its hash, and refuses another app, version or build stamp', () => {
  const m = manifest(info, Buffer.from('ipa'), '1.2', 'Notes', 'farside.example');
  assert.deepEqual(m, { build: 202612151030, version: '1.2', file: 'Farside-1.2.ipa',
    sha256: createHash('sha256').update('ipa').digest('hex'), size: 3,
    bundleId: 'farside.example', minOS: '18.0', notes: 'Notes' });
  for (const [bad, why] of [[{ ...info, CFBundleIdentifier: 'other.app' }, /CFBundleIdentifier/],
      [{ ...info, CFBundleShortVersionString: '1.3' }, /CFBundleShortVersionString/], [{ ...info, CFBundleVersion: '1' }, /YYYYMMDDHHMM/],
      [{ ...info, MinimumOSVersion: undefined }, /MinimumOSVersion/]])
    assert.throws(() => manifest(bad, Buffer.from('ipa'), '1.2', '', 'farside.example'), why);
  assert.throws(() => manifest(info, Buffer.from('ipa'), '1.2/../x', '', 'farside.example'), /not a version/);
  assert.throws(() => manifest(info, Buffer.alloc(52_428_800), '1.2', '', 'farside.example'), /bucket takes under/);
});

test('update.json signs and verifies with a throwaway key; a tampered payload or another key fails', () => {
  const seed = randomBytes(32).toString('base64'), pub = publicKey(seed);
  assert.match(pub, /^[A-Za-z0-9+/]{43}=$/);
  const m = manifest(info, Buffer.from('ipa'), '1.2', 'Notes', 'farside.example');
  const envelope = seal(Buffer.from(JSON.stringify(m)), seed);
  assert.deepEqual(unseal(envelope, pub), m);
  const e = JSON.parse(envelope);
  e.payload = Buffer.from(JSON.stringify({ ...m, sha256: '0'.repeat(64) })).toString('base64');
  assert.throws(() => unseal(JSON.stringify(e), pub), /does not verify/);
  assert.throws(() => unseal(envelope, publicKey(randomBytes(32).toString('base64'))), /does not verify/);
  assert.match(appKey() ?? '', /^[A-Za-z0-9+/]{43}=$/, 'iOS/AppUpdate.swift embeds a public key');
});

test('pruning keeps the current IPA and the newest older one, comparing versions as numbers', () => {
  const names = ['update.json', 'Farside-1.0.ipa', 'Farside-1.0.10.ipa', 'Farside-1.0.2.ipa', 'Farside-1.0.1.ipa', 'Farside-x.ipa'];
  assert.deepEqual(stale(names, 'Farside-1.0.10.ipa'), ['Farside-1.0.ipa', 'Farside-1.0.1.ipa']);
  assert.deepEqual(stale(['Farside-1.0.10.ipa', 'Farside-1.0.ipa'], 'Farside-1.0.10.ipa'), []);
  assert.deepEqual(stale(['Farside-1.10.ipa', 'Farside-1.9.ipa', 'Farside-1.2.ipa'], 'Farside-2.0.ipa'), ['Farside-1.2.ipa', 'Farside-1.9.ipa']);
});

test('publish uploads the IPA without upsert, then update.json, then prunes; a failure stops the rest', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'farside-release-'));
  t.after(() => rmSync(dir, { recursive: true }));
  const ipa = join(dir, 'Farside-1.0.10.ipa');
  writeFileSync(ipa, 'ipa');
  const calls = [];
  const http = fail => async (url, { method, headers, body }) => {
    calls.push({ method, path: url.replace(/^https:\/\/[^/]*\/storage\/v1\//, ''), headers, body: String(body) });
    if (fail && url.endsWith(fail)) return new Response('{"error":"Duplicate"}', { status: 409 });
    return new Response(url.endsWith('/list/updates') ? JSON.stringify(['update.json', 'Farside-1.0.ipa', 'Farside-1.0.1.ipa',
      'Farside-1.0.2.ipa', 'Farside-1.0.10.ipa'].map(name => ({ name }))) : '{}');
  };
  for (const key of ['legacy.jwt.key', 'sb_secret_test']) {
    calls.length = 0;
    await publish(ipa, '{"payload":"","signature":""}', 'U', key, http(), () => {});
    assert.deepEqual(calls.map(c => `${c.method} ${c.path} ${c.headers['x-upsert'] ?? ''}`.trim()), ['POST object/updates/U/Farside-1.0.10.ipa',
      'POST object/updates/U/update.json true', 'POST object/list/updates', 'DELETE object/updates']);
    assert.equal(calls[1].headers['cache-control'], 'no-cache');
    assert.deepEqual(JSON.parse(calls[3].body), { prefixes: ['U/Farside-1.0.ipa', 'U/Farside-1.0.1.ipa'] });
    assert.equal(calls[0].headers.apikey, key);
    assert.equal(calls[0].headers.Authorization, key.startsWith('sb_secret_') ? undefined : `Bearer ${key}`);
  }
  for (const [step, n, hint] of [['Farside-1.0.10.ipa', 1, /Nothing is published/], ['update.json', 2, /new version/],
      ['list/updates', 3, /dashboard/]]) {
    calls.length = 0;
    await assert.rejects(publish(ipa, '{}', 'U', 'sb_secret_test', http(step), () => {}), hint);
    assert.equal(calls.length, n, `nothing runs after the failed ${step}`);
  }
});

test('cloudSession signs in as the Keychain user and returns the session, never the password', async () => {
  const item = () => JSON.stringify({ url: 'https://ref.supabase.co', anonKey: 'sb_publishable_x', email: 'a@farside.invalid',
    password: 'secret-password', userId: 'u1' });
  let sent;
  const ok = async (url, init) => {
    sent = { url, init };
    return new Response(JSON.stringify({ access_token: 'at', refresh_token: 'rt', expires_at: 1700000000, user: { id: 'u1' } }));
  };
  const s = await cloudSession(item, ok);
  assert.deepEqual(s, { url: 'https://ref.supabase.co', anonKey: 'sb_publishable_x', accessToken: 'at', refreshToken: 'rt',
    expiresAt: 1700000000, folder: 'u1' });
  assert.equal(sent.url, 'https://ref.supabase.co/auth/v1/token?grant_type=password');
  assert.equal(sent.init.headers.apikey, 'sb_publishable_x');
  assert.ok(!JSON.stringify(s).includes('secret-password'));
  await assert.rejects(cloudSession(() => { throw new Error('not found'); }, ok), /release\.mjs --setup/);
  await assert.rejects(cloudSession(item, async () => new Response('{"error":"invalid_grant"}', { status: 400 })), /refused/);
  await assert.rejects(cloudSession(item, async () => { throw new TypeError('fetch failed'); }), /could not reach/);
});

test('cloudSession is a write action: the bridge wants a nonce and never sends it to Aside', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'farside-cloud-'));
  t.after(() => rmSync(dir, { recursive: true }));
  const file = join(dir, 'pairing.json'), pem = identity(['127.0.0.1']);
  const invitation = invite(file, ['127.0.0.1'], 'fixture', 'demo');
  const aside = [];
  const server = await serve(pem, [{ host: '127.0.0.1', port: 0 }], file, async input => { aside.push(input.action); return {}; }, 200);
  t.after(server.close);
  const { request } = await import('node:https');
  const call = (path, secret, body) => new Promise((resolve, reject) => {
    const req = request({ host: '127.0.0.1', port: server.servers[0].address().port, method: 'POST', path, ca: pem,
      headers: { 'Content-Type': 'application/json', Authorization: 'Bearer ' + secret } }, res => {
      let text = '';
      res.on('data', d => { text += d; });
      res.on('end', () => resolve({ status: res.statusCode, body: JSON.parse(text) }));
    });
    req.on('error', reject);
    req.end(JSON.stringify(body));
  });
  const { body: { access } } = await call('/pair', invitation.code, {});
  assert.equal((await call('/chat', access, { action: 'cloudSession' })).status, 400);
  assert.equal((await call('/chat', access, { action: 'cloudSession', nonce: 'not-a-uuid' })).status, 400);
  assert.deepEqual(aside, []);
});
