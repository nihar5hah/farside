// Connect from anywhere: the switch in the app's Settings. While it is on, launchd keeps SidecarTunnel (Resign/Tunnel) running,
// which lets the one paired iPhone reach the helper over iroh, with no VPN and no open port. pairing.json holds
// remote: {key, id, phone}: this Mac's secret and public key for iroh, and the phone's public key. The key only finds
// this Mac: the phone still checks the helper's certificate and the helper still wants the phone's access token.
import { execFileSync, spawnSync } from 'node:child_process';
import { generateKeyPairSync } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { Problem } from './aside.mjs';

const label = 'local.sidecar.chat.remote', domain = 'gui/' + process.getuid();
const agents = join(homedir(), 'Library/LaunchAgents'), plist = join(agents, label + '.plist');
const launchctl = (...args) => spawnSync('/bin/launchctl', args, { stdio:'ignore', timeout:5000 }).status === 0;

export function save(file, state) {
  const temp = file + '.' + process.pid;
  writeFileSync(temp, JSON.stringify(state), { mode:0o600 });
  renameSync(temp, file);
}

// After a change of keys, or of the program itself (Update.command). Does nothing while it is off.
export const restart = () => existsSync(plist) && (launchctl('kickstart', '-k', `${domain}/${label}`) || launchctl('bootstrap', domain, plist));

function start(tunnel, file) {
  if (restart()) return true;
  mkdirSync(agents, { recursive:true });
  // A clean exit means "off": launchd starts it again only after a crash, or when it asks for a fresh start.
  const agent = { Label:label, ProgramArguments:[tunnel, file], RunAtLoad:true, KeepAlive:{ SuccessfulExit:false },
    ProcessType:'Background', LimitLoadToSessionType:'Aqua' };
  writeFileSync(plist, execFileSync('/usr/bin/plutil', ['-convert','xml1','-o','-','-'], { input:JSON.stringify(agent) }), { mode:0o600 });
  return launchctl('bootstrap', domain, plist);
}

function stop() {
  if (!existsSync(plist)) return;
  launchctl('bootout', `${domain}/${label}`);
  rmSync(plist, { force:true });
}

export function turnOn(file, phone, run = start, end = stop) {
  if (typeof phone !== 'string' || !/^[0-9a-f]{64}$/.test(phone)) throw new Problem('Update Farside on the iPhone, then try again.');
  const tunnel = join(import.meta.dirname, 'SidecarTunnel');
  if (!existsSync(tunnel)) throw new Problem('This Mac’s helper was built without Rust. Install Rust (see the README), then run Update.command on the Mac.');
  const { d, x } = generateKeyPairSync('ed25519').privateKey.export({ format:'jwk' });
  const [key, id] = [d, x].map(part => Buffer.from(part, 'base64url').toString('hex'));
  save(file, { ...JSON.parse(readFileSync(file, 'utf8')), remote:{ key, id, phone } });
  if (!run(tunnel, file)) {
    turnOff(file, end);
    throw new Problem('macOS didn’t start the connection on your Mac. Try again.');
  }
  return { mac:id };
}

export function turnOff(file, end = stop) {
  const { remote, ...state } = JSON.parse(readFileSync(file, 'utf8'));
  save(file, state);
  end();
}
