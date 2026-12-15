import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, readdirSync, rmSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { due, lowDisk, tidy } from '../Mac/refresh.mjs';

test('renew near the end of the 7-day signing, and retry failures hourly', () => {
  const H = 3600e3, now = Date.UTC(2026, 11, 15, 12);
  assert.ok(!due(now + 6 * 24 * H, now), 'fresh signing waits');
  assert.ok(due(now + 47 * H, now), 'within 2 days renews');
  assert.ok(due(now - H, now), 'expired renews');
  assert.ok(!due(undefined, now), 'unknown expiry and no request: nothing to do');
  assert.ok(!due(now + 24 * H, now, now - 30 * 60e3), 'a renewal that failed waits an hour');
  assert.ok(due(now + 24 * H, now, now - H), 'then retries');
  assert.ok(due(undefined, now, undefined, now - 60e3), 'the first install runs at once');
  assert.ok(due(now + 6 * 24 * H, now, now - 60e3, now - 1000), 'a new phone request runs at once');
  assert.ok(!due(undefined, now, now - 60e3, now - 120e3), 'a request that already failed waits an hour');
  assert.ok(due(undefined, now, now - H, now - 2 * H), 'then retries, so a failed first install is not stuck');
});

test('a run skips a build on a full disk, removes leftovers of killed runs and rotates a big log', t => {
  assert.match(lowDisk(tmpdir(), 1e9), /^Not enough free disk space: \d+ GB free, needs 1000000000 GB$/);
  assert.equal(lowDisk(tmpdir(), 0), null);
  const tmp = mkdtempSync(join(tmpdir(), 'sidecar-tidy-'));
  t.after(() => rmSync(tmp, { recursive: true, force: true }));
  const now = Date.now(), old = new Date(now - 3 * 3600e3);
  for (const name of ['farside-refresh-old', 'farside-refresh-new', 'other-old']) mkdirSync(join(tmp, name, 'dd'), { recursive: true });
  for (const name of ['farside-refresh-old', 'other-old']) utimesSync(join(tmp, name), old, old);
  const log = join(tmp, 'Refresh.log');
  writeFileSync(log, Buffer.alloc(5e6 + 1));
  tidy(tmp, log, now);
  assert.deepEqual(readdirSync(tmp).sort(), ['Refresh.log.1', 'farside-refresh-new', 'other-old']);
});

test('bundle IDs: kept for the same team, legacy for old configs, new for a new team or a fresh install', async () => {
  const { bundleFor, LEGACY_BUNDLE } = await import('../Mac/refresh.mjs');
  assert.equal(bundleFor('ABCDE12345', null), 'farside.abcde12345');
  assert.equal(bundleFor('ABCDE12345', { team: 'ABCDE12345' }), LEGACY_BUNDLE);
  assert.equal(bundleFor('ABCDE12345', { team: 'ABCDE12345', bundle: 'farside.abcde12345' }), 'farside.abcde12345');
  assert.equal(bundleFor('ZZZZZ99999', { team: 'ABCDE12345', bundle: LEGACY_BUNDLE }), 'farside.zzzzz99999');
  assert.equal(bundleFor('ZZZZZ99999', { team: 'ABCDE12345' }, 'com.me.farside'), 'com.me.farside');
});
