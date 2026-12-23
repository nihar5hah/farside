import { createServer } from 'node:https';
import { createHash, randomBytes, timingSafeEqual } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { isIPv4 } from 'node:net';
import { once } from 'node:events';
import { closeSync, readFileSync, realpathSync } from 'node:fs';
import { join } from 'node:path';
import { gzipSync } from 'node:zlib';
import { accountKey, connect, Problem } from './aside.mjs';
import { request, status } from './refresh.mjs';
import { save, turnOff, turnOn } from './remote.mjs';
import { next, running, stop } from './video.mjs';

export function kind(ip) {
  if (!isIPv4(ip)) return;
  const [a,b] = ip.split('.').map(Number);
  if (a === 100 && b >= 64 && b <= 127) return 'Tailscale / private VPN';
  if (a === 10 || (a === 192 && b === 168) || (a === 172 && b >= 16 && b <= 31))
    return 'Wi-Fi / VPN';
}

const token = () => randomBytes(32).toString('base64url');
const digest = s => createHash('sha256').update(s).digest('hex');
function valid(auth, hash) {
  return !!hash && typeof auth === 'string' && auth.startsWith('Bearer ') &&
    timingSafeEqual(Buffer.from(digest(auth.slice(7))), Buffer.from(hash));
}

// Anyone who connects can read the certificate, so it carries no addresses: the phone checks only its fingerprint.
export function identity(hosts = []) {
  return execFileSync('/usr/bin/openssl', ['req','-x509','-nodes','-newkey','rsa:2048',
    '-keyout','/dev/stdout','-subj','/CN=Sidecar','-days','365','-sha256',
    ...(hosts.length ? ['-addext','subjectAltName=' + hosts.map(ip => 'IP:' + ip).join(',')] : [])], { stdio: ['ignore','pipe','ignore'] });
}

// Unpair.command, for a lost phone: its access and any open code stop working at the next request, and SidecarTunnel
// ends its connection within seconds.
export function revoke(file) {
  const { access, seen, remote, ...state } = JSON.parse(readFileSync(file, 'utf8'));
  save(file, { ...state, code:null, until:0 });
  return !!access;
}

export function invite(file, hosts, pin, account, port = 47518) {
  const code = token();
  // A new code must not sign out the phone paired now: keep its access until /pair replaces it. Another Mac
  // account drops it, so that phone never sees the new account's chats.
  let old = {};
  try { old = JSON.parse(readFileSync(file, 'utf8')); } catch { /* first pairing */ }
  const kept = old.account === account && old.access ? { access:old.access, seen:old.seen ?? [], remote:old.remote } : {};
  save(file, { ...kept, hosts, pin, account, code:digest(code), until:Date.now() + 180000 });
  return { hosts, port, pin, code };
}

// Update on iPhone (iOS/AppUpdate.swift): signs in as Farside's one Supabase user (node Mac/release.mjs --setup keeps
// {url, anonKey, email, password, userId} in the login Keychain) and hands the paired phone that session. The phone
// keeps the refresh token and reads its update folder from anywhere; the password never leaves the Mac.
const cloudUser = () => execFileSync('/usr/bin/security', ['find-generic-password', '-s', 'farside-supabase-user',
  '-a', 'farside', '-w'], { encoding:'utf8', stdio:['ignore','pipe','ignore'], timeout:5000 });
export async function cloudSession(item = cloudUser, post = fetch) {
  let c, r, s;
  try { c = JSON.parse(item()); } catch { throw new Problem('Run node Mac/release.mjs --setup on the Mac first.'); }
  try {
    r = await post(`${c.url}/auth/v1/token?grant_type=password`, { method:'POST', signal:AbortSignal.timeout(10000),
      headers:{ apikey:c.anonKey, 'Content-Type':'application/json' }, body:JSON.stringify({ email:c.email, password:c.password }) });
    s = await r.json();
  } catch { throw new Problem('The Mac could not reach the update server. Try again later.'); }
  if (!r.ok || typeof s?.access_token !== 'string' || typeof s.refresh_token !== 'string' || typeof s.user?.id !== 'string')
    throw new Problem('The update server refused the Mac’s sign-in. Run node Mac/release.mjs --setup on the Mac.');
  return { url:c.url, anonKey:c.anonKey, accessToken:s.access_token, refreshToken:s.refresh_token,
    expiresAt:s.expires_at ?? Math.floor(Date.now() / 1000) + s.expires_in, folder:s.user.id };
}

// launchd listens on every address (0.0.0.0) and advertises _farside._tcp over Bonjour, so the phone finds the Mac on
// any Wi-Fi they share, or on the iPhone's Personal Hotspot, with no reinstall. A connection is kept only when it arrived
// on a private address (home or office Wi-Fi, hotspot 172.20.10.x, Tailscale 100.64-127.x) or one approved at install.
// Public addresses are dropped before TLS starts. On a shared network others can reach the port, but every request
// still needs this phone's 256-bit access token, over TLS with the pinned certificate. If you approved only Tailscale
// addresses, it answers on Tailscale alone: that is how to stay off the Wi-Fi you're on.
const TAILSCALE = 'Tailscale / private VPN';
export const onlyTailscale = hosts => hosts.length > 0 && hosts.every(ip => kind(ip) === TAILSCALE);
export function allowedLocal(address, hosts) {
  const ip = String(address ?? '').replace(/^::ffff:/, '');
  return isIPv4(ip) && (hosts.includes(ip) || (onlyTailscale(hosts) ? kind(ip) === TAILSCALE : !!kind(ip)));
}

// SidecarTunnel, on this Mac, passes on what the paired phone sent through iroh. Everything else in the helper stays the
// same for it, except that pairing and turning it on need the phone on a private network, next to the Mac.
const LOOPBACK = '127.0.0.1';
const fromTunnel = (ip, { hosts, remote }) => !!remote && ip === LOOPBACK && !hosts?.includes(ip);

export async function serve(pem, sockets, file, perform, idle = 12000, remote = { on:turnOn, off:turnOff }) {
  let busy = 0, timer, closed = false;
  const servers = [], peers = new Map();
  function close() {
    if (closed) return;
    closed = true;
    clearTimeout(timer);
    for (const server of servers) {
      server.close();
      // Only idle keep-alive connections: a request that arrived just now still gets its reply.
      server.closeIdleConnections();
      // A connection that never sends a request isn't "idle" to Node. Left open, it would keep this process alive with
      // no listener, and launchd wouldn't start another: the phone would be locked out.
      setInterval(() => { if (!busy) server.closeAllConnections(); }, idle / 2).unref();
    }
  }
  function onIdle() {
    clearTimeout(timer);
    if (!closed && !busy) timer = setTimeout(() => { if (running()) onIdle(); else if (!busy) close(); }, idle);
  }
  async function handle(req, res) {
    let away = false;
    const reply = (status, data) => {
      let body = JSON.stringify(data);
      // iroh's free relay passes about 60 KB a second: a long chat shrinks to a fifth, a picture by a quarter.
      const zip = away && body.length > 1024 && /\bgzip\b/.test(req.headers['accept-encoding']);
      if (zip) body = gzipSync(body);
      res.writeHead(status, { 'Content-Type':'application/json', 'Cache-Control':'no-store', ...zip && { 'Content-Encoding':'gzip' } });
      res.end(body);
    };
    if (req.method !== 'POST' || req.headers.origin ||
        req.headers['content-type'] !== 'application/json') return reply(400, {});
    // The phone's reachability probe skips the cap: a 429 there reads as "Can't reach the paired Mac" during a burst.
    if (busy >= 8 && req.url !== '/ready') return reply(429, {});
    clearTimeout(timer);
    busy++;
    try {
      const state = JSON.parse(readFileSync(file, 'utf8'));
      const auth = req.headers.authorization;
      away = fromTunnel(req.socket.remoteAddress, state);
      const pairing = !away && Date.now() < state.until && valid(auth, state.code);
      const authorized = valid(auth, state.access);
      if (req.url === '/ready' && (pairing || authorized)) return reply(204, {});
      if (req.url === '/pair' && pairing) {
        const access = token();
        save(file, { ...state, code:null, access:digest(access), seen:[], remote:undefined }); // the old phone's
        return reply(200, { access });
      }
      if (req.url !== '/chat' || !authorized) return reply(401, {});
      const upload = req.headers['x-farside-photos'] === '1';
      const maxBody = upload ? 9 * 1024 * 1024 : 131072;
      let size = 0;
      const parts = [];
      for await (const part of req) {
        size += part.length;
        if (size > maxBody) return reply(413, {});
        parts.push(part);
      }
      // The write deadline counts from here: a slow photo upload is not Aside being slow. The phone allows for both.
      const started = Date.now();
      const input = JSON.parse(Buffer.concat(parts).toString());
      if (!input || typeof input.action !== 'string' || upload !== ['photoNew','photoResume','photoFork'].includes(input.action)) return reply(400, {});
      const current = JSON.parse(readFileSync(file, 'utf8'));
      if (current.access !== state.access) return reply(401, {});
      if (!['sessions','history','image','models','savesChats','tabs','skills','appStatus','outputs','file','links','tabView','videoStart','videoNext','routines','memory','archived','search','stepDetail'].includes(input.action)) {
        if (typeof input.nonce !== 'string' || !/^[a-f0-9-]{36}$/i.test(input.nonce)) return reply(400, {});
        if (current.seen.includes(input.nonce)) return reply(409, {});
        save(file, { ...current, seen:[...current.seen.slice(-255), input.nonce] });
      }
      // The app's own signing and updates: no Aside call, so they work while Aside is closed.
      if (input.action === 'appStatus') return reply(200, status());
      if (input.action === 'updateApp') return reply(200, request());
      if (input.action === 'cloudSession') return reply(200, await cloudSession());
      if (input.action === 'remote') { // path: the phone's public key, or none to turn it off
        if (input.path == null) {
          // Through the tunnel, answer first: turning it off ends the tunnel this answer needs.
          if (away) setTimeout(() => remote.off(file), 1000); else remote.off(file);
          return reply(200, { mac:null });
        }
        if (away) throw new Problem('Connect to the same Wi-Fi as your Mac first.');
        return reply(200, remote.on(file, input.path));
      }
      if (input.action === 'videoNext') { // path: the key from videoStart. No Aside call: the phone asks several times a second.
        res.once('close', () => { if (!res.writableFinished) stop(input.path); }); // the viewer closed
        const video = await next(input.path);
        if (!video) throw new Problem('Live view stopped. Open it again.');
        res.once('finish', video.sent);
        res.writeHead(200, { 'Content-Type':'application/octet-stream', 'Cache-Control':'no-store', 'X-Farside-Video':video.state });
        return res.end(video.body);
      }
      const dispatch = perform ?? await connect(undefined, state.account);
      reply(200, await dispatch(input, started, () => res.destroyed, away));
    } catch (error) {
      reply(422, { error: error instanceof Problem ? error.message : 'Check Aside on your Mac.' });
    } finally { busy--; onIdle(); }
  }
  try {
    for (const socket of sockets) {
      const server = createServer({ key:pem, cert:pem, minVersion:'TLSv1.3',
        handshakeTimeout:5000, headersTimeout:10000,
        // A 9 MB photo upload takes over two minutes through iroh's relay. The token is checked before the body is read.
        requestTimeout:300000 }, handle);
      server.maxConnections = 24;
      server.on('connection', socket => {
        let state = {};
        try { state = JSON.parse(readFileSync(file, 'utf8')); } catch { /* no state: refuse */ }
        // Both ends: a router that forwards the port shows a public sender. One device gets at most 16 of the 24
        // connections, so it can't take them all (the phone uses up to 6).
        const from = socket.remoteAddress, open = peers.get(from) ?? 0;
        if (open >= 16 || ![socket.localAddress, from].every(ip => allowedLocal(ip, state.hosts ?? []) || fromTunnel(ip, state))) return socket.destroy();
        peers.set(from, open + 1);
        socket.once('close', () => { const n = peers.get(from) - 1; if (n) peers.set(from, n); else peers.delete(from); });
      });
      servers.push(server);
      server.listen(socket);
      await once(server, 'listening');
    }
    onIdle();
    return { close, servers };
  } catch (error) { close(); throw error; }
}

if (process.argv[2] === 'serve' && import.meta.filename === realpathSync(process.argv[1])) {
  const [mode, source, ...listeners] = process.argv.slice(2);
  if (mode !== 'serve' || !listeners.length) process.exit(1);
  const pem = readFileSync(Number(source));
  closeSync(Number(source));
  accountKey().catch(() => {}); // the first request needs it: ask while the phone is still connecting
  await serve(pem, listeners.map(fd => ({fd:Number(fd)})), join(import.meta.dirname,'pairing.json'));
}
