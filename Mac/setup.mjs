import { execFileSync, spawnSync } from 'node:child_process';
import { X509Certificate } from 'node:crypto';
import { copyFileSync, existsSync, mkdirSync, readFileSync, realpathSync, renameSync, writeFileSync } from 'node:fs';
import { homedir, networkInterfaces } from 'node:os';
import { join } from 'node:path';
import { connect as tlsConnect } from 'node:tls';
import { createInterface } from 'node:readline/promises';
import { accountKey, Problem } from './aside.mjs';
import { identity, invite, kind, onlyTailscale, revoke } from './bridge.mjs';
import { restart, save, turnOff } from './remote.mjs';

process.umask(0o077);
const label = 'local.sidecar.chat.mac';
const domain = 'gui/' + process.getuid();
const home = homedir();
const dir = join(home, 'Library/Application Support/SidecarChat');
const config = join(dir, 'pairing.json');
const host = join(dir, 'SidecarHost');
const agents = join(home, 'Library/LaunchAgents');
const plist = join(agents, label + '.plist');
const service = domain + '/' + label;
const run = (bin, args, input) => execFileSync(bin, args, { input, stdio:['pipe','pipe','pipe'] });
const loaded = () => spawnSync('/bin/launchctl',['print', service], {stdio:'ignore'}).status === 0;

function routes() {
  const privateIPs = new Map(Object.entries(networkInterfaces()).flatMap(([name, all]) =>
    all.filter(i => !i.internal && kind(i.address)).map(i => [i.address, name])));
  // The standalone or Homebrew CLI, the App Store app's own binary, else any `tailscale` on PATH.
  let tail = '';
  for (const bin of ['/usr/local/bin/tailscale', '/opt/homebrew/bin/tailscale', '/Applications/Tailscale.app/Contents/MacOS/Tailscale', 'tailscale']) {
    const ts = spawnSync(bin, ['ip','-4'], {encoding:'utf8', timeout:3000});
    if (ts.status === 0) { tail = ts.stdout.trim(); break; }
  }
  return [...privateIPs].map(([ip, name]) => ({ip, name, tail:ip === tail}));
}

async function choose(mode) {
  const choices = routes();
  if (mode === 'both') {
    const tail = choices.find(r => r.tail);
    if (!tail) throw new Problem('Connect Tailscale and retry.');
    const wifi = run('/usr/sbin/ipconfig',['getifaddr','en0']).toString().trim();
    if (!choices.some(r => r.ip === wifi && !r.tail)) throw new Problem('Check the Wi-Fi address.');
    return [tail.ip, wifi];
  }
  if (!choices.length) throw new Problem('Connect Wi-Fi or Tailscale and retry.');
  console.log('How will your iPhone reach this Mac? Tailscale works away from home.');
  console.log('With a Wi-Fi address chosen, Farside answers on every private network this Mac joins. With only Tailscale, it answers on Tailscale alone.');
  // Docker, VPNs and virtual machines add private addresses too, so name the Wi-Fi one.
  const wifi = spawnSync('/usr/sbin/networksetup',['-listallhardwareports'],{encoding:'utf8'}).stdout?.match(/Wi-Fi\nDevice: (\w+)/)?.[1];
  choices.forEach((r,i) => console.log(i+1, r.ip, r.tail ? 'Tailscale' : r.name === wifi ? 'Wi-Fi' : `Other network (${r.name})`));
  const term = createInterface({input:process.stdin, output:process.stdout});
  try {
    const selection = await term.question('Address numbers to enable, separated by commas (Enter cancels): ');
    const ips = [...new Set(selection.split(',').map(n => choices[Number(n.trim())-1]?.ip))];
    if (ips.includes(undefined) || ips.length > 8) throw new Problem('No valid selection. Nothing changed.');
    return ips;
  } finally { term.close(); }
}

function pair(hosts, pin, account) {
  const invitation = invite(config, hosts, pin, account);
  console.log('Scan the code with Farside on your iPhone. It expires in three minutes.');
  run(join(import.meta.dirname, 'SidecarHost'), ['qr'], JSON.stringify(invitation));
}

function agentXML(hosts) {
  const plan = {
    Label:label, ProgramArguments:[host,'activate',process.argv0.startsWith('/') ? process.argv0 : process.execPath,join(dir,'bridge.mjs')],
    // One listener on every address; bridge.mjs keeps only connections that arrive on the approved addresses or the
    // iPhone's Personal Hotspot. hosts stays in pairing.json for that check and for the pairing code.
    Sockets:{Listeners:[{SockFamily:'IPv4', SockType:'stream', SockProtocol:'TCP', SockNodeName:'0.0.0.0', SockServiceName:'47518',
      Bonjour:'farside'}]}, // launchd advertises _farside._tcp itself; nothing else runs while idle
    ThrottleInterval:3, ProcessType:'Background', LimitLoadToSessionType:'Aqua',
    // launchd starts the helper without your shell's variables: keep a custom Aside CLI path.
    ...(process.env.FARSIDE_ASIDE ? { EnvironmentVariables:{ FARSIDE_ASIDE:process.env.FARSIDE_ASIDE } } : {})
  };
  return run('/usr/bin/plutil',['-convert','xml1','-o','-','-'],JSON.stringify(plan));
}

function reachable(ip, pin) {
  return new Promise(resolve => {
    // No token is sent. Require the installed certificate, including on a different private network.
    const s = tlsConnect({host:ip, port:47518, rejectUnauthorized:false});
    const finish = ok => { s.destroy(); resolve(ok); };
    s.setTimeout(4000, () => finish(false));
    s.once('error', () => finish(false));
    s.once('secureConnect', () =>
      finish(s.getPeerCertificate().fingerprint256?.replaceAll(':','').toLowerCase() === pin));
  });
}

// The addresses for the pairing code. When a saved one is gone (a new Wi-Fi address), use the Mac's private addresses
// now, plus a saved Tailscale address that is only switched off. The one listener (0.0.0.0) answers on all of them and
// the phone pins the certificate, so an address change never needs a reinstall.
export function currentHosts(saved, local) {
  if (saved.every(ip => local.includes(ip)) || onlyTailscale(saved)) return saved; // never widen a Tailscale-only install
  return [...new Set([...saved.filter(ip => local.includes(ip) || kind(ip) === 'Tailscale / private VPN'), ...local])].slice(0, 8);
}

async function ensureListeners(hosts, pin) {
  const local = routes().map(r => r.ip), now = currentHosts(hosts, local);
  const available = now.filter(ip => local.includes(ip));
  if (!available.length) throw new Problem('Connect Wi-Fi or Tailscale and retry.');
  if (now !== hosts) {
    save(config, {...JSON.parse(readFileSync(config,'utf8')), hosts:now}); // keeps the pin, account and the phone's access
    console.log('Updated the Mac’s addresses:', now.join(', '));
  }
  const ready = async () => (await Promise.all(available.map(ip => reachable(ip, pin)))).every(Boolean);
  if (loaded() && await ready()) return now;
  // The VPN may have come up after launchd tried to bind at login.
  if (loaded()) run('/bin/launchctl',['bootout',service]);
  run('/bin/launchctl',['bootstrap',domain,plist]);
  if (!await ready()) throw new Problem('Could not reach the selected addresses. Check the login agent and Keychain.');
  return now;
}

// SidecarTunnel is missing when Rust isn't installed: everything but Connect from anywhere works without it.
const resources = ['SidecarBrowse','SidecarVideo','catalog.mjs','aside.mjs','bridge.mjs','refresh.mjs','remote.mjs','video.mjs','SidecarTunnel']
  .filter(name => name !== 'SidecarTunnel' || existsSync(join(import.meta.dirname, name)));

async function install(mode) {
  // The folder alone doesn't mean installed: release.mjs --setup may have made it first, for release.json.
  if (existsSync(plist) || existsSync(config) || existsSync(host) || loaded())
    throw new Problem('Already installed. Use Pair.command or run Uninstall.command before changing the installation.');
  const {identity:account} = await accountKey(); // before the questions: without Aside there is nothing to install
  const hosts = await choose(mode);
  const pem = identity();
  const pin = new X509Certificate(pem).fingerprint256.replaceAll(':','').toLowerCase();
  const xml = agentXML(hosts);
  mkdirSync(agents, {recursive:true});
  mkdirSync(dir, {recursive:true, mode:0o700});
  try {
    for (const name of ['SidecarHost',...resources])
      copyFileSync(join(import.meta.dirname,name),join(dir,name));
    run(host,['store'],pem);
    pem.fill(0);
    save(config,{hosts,pin,account});
    writeFileSync(plist,xml,{flag:'wx',mode:0o600});
    run('/bin/launchctl',['bootstrap',domain,plist]);
    if (!loaded()) throw new Problem('macOS did not load the login agent.');
  } catch {
    throw new Problem('Setup failed. Run Uninstall.command to remove the partial install before retrying.');
  }
  console.log(`Installed on port 47518, on ${onlyTailscale(hosts) ? 'Tailscale only' : 'the private networks this Mac joins'}. Keep the Mac awake and signed in.`);
  if (mode !== 'both') {
    await ensureListeners(hosts,pin);
    pair(hosts,pin,account);
  }
}

async function main(action,mode) {
  if (action === 'install') return install(mode);
  if (action === 'autorenew') return (await import('./refresh.mjs')).install(join(import.meta.dirname, '..'));
  if (action === 'update') {
    if (!existsSync(config) || !existsSync(host) || !existsSync(plist)) throw new Problem('Run Install.command first.');
    // Stage complete files before replacing any. Keep the launch agent, TLS identity and pairing intact.
    for (const name of resources) copyFileSync(join(import.meta.dirname,name),join(dir,name + '.next'));
    for (const name of resources) renameSync(join(dir,name + '.next'),join(dir,name));
    restart(); // Connect from anywhere, if it is on: use the new SidecarTunnel
    // Older installs listen only on the addresses chosen at install. Move them to the single listener, so the iPhone's
    // Personal Hotspot works too. Only a real launchd file with per-address listeners is rewritten.
    const agent = readFileSync(plist,'utf8');
    if (agent.includes('<key>SockNodeName</key>') && (!agent.includes('<string>0.0.0.0</string>') || !agent.includes('<key>Bonjour</key>'))) {
      const {hosts} = JSON.parse(readFileSync(config,'utf8'));
      writeFileSync(plist,agentXML(hosts),{mode:0o600});
      if (loaded()) run('/bin/launchctl',['bootout',service]);
      run('/bin/launchctl',['bootstrap',domain,plist]);
      console.log('The helper now also answers on any Wi-Fi it shares with your iPhone, and on its Personal Hotspot.');
    }
    console.log('Updated. Close Farside on the phone for 15 seconds, then reconnect. Pairing is unchanged.');
    return;
  }
  if (action === 'unpair') {
    if (!existsSync(config)) throw new Problem('No Farside installation found.');
    const had = revoke(config);
    turnOff(config); // Connect from anywhere was that phone's
    return console.log(had ? 'Signed out the paired iPhone. Run Pair.command to pair again.' : 'No iPhone was paired.');
  }
  if (action === 'pair' || action === 'repair') {
    if (!existsSync(config) || !existsSync(plist)) throw new Problem('Run Install.command first.');
    const {hosts,pin} = JSON.parse(readFileSync(config,'utf8'));
    const live = await ensureListeners(hosts,pin);
    if (action === 'repair') return console.log('Farside is reachable. Existing pairing kept.');
    const account = await accountKey();
    return pair(live,pin,account.identity);
  }
  if (action !== 'uninstall' || !(existsSync(dir) || existsSync(plist) || loaded())) throw new Problem('No Farside installation found.');
  if (loaded()) run('/bin/launchctl',['bootout',service]);
  (await import('./refresh.mjs')).uninstall(); // the auto-renew agent runs a script inside the folder removed below
  if (existsSync(config)) turnOff(config); // so does Connect from anywhere
  const remover = existsSync(host) ? host : join(import.meta.dirname, 'SidecarHost');
  if (existsSync(remover)) run(remover,['remove']);
  const paths = [dir,plist].filter(p=>existsSync(p));
  if (paths.length) run('/usr/bin/trash',paths);
  console.log('Removed the Farside listener, login agent and Keychain identity.');
}

if (process.argv[1] && import.meta.filename === realpathSync(process.argv[1])) {
  try { await main(...process.argv.slice(2)); }
  catch (e) {
    console.error(e instanceof Problem ? e.message : 'Farside setup stopped. Check Aside, Node.js, Keychain and your private connection.');
    process.exitCode=1;
  }
}
