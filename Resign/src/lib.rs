//! On-device signing for Farside: signs a copy of the app, or a downloaded build of it,
//! with a development certificate of the user's own Apple ID and installs it over the running app. C ABI in
//! include/farside_resign.h.
//! For installing your own builds on your own device.
//!
//! Steps: anisette data (the first anisette server that answers) → Apple ID login → developer session → register
//! this iPhone → reuse or create a development certificate → fetch profiles for the EXISTING bundle ids → sign with
//! the entitlements Xcode already signed → install over the running app through LocalDevVPN. On the iPhone that means
//! a RemotePairing tunnel to 10.7.0.1:49152 with an existing RP pairing file (never a new pairing); a legacy lockdown
//! pairing file (10.7.0.1:62078) still works from a Mac but iOS refuses it through the VPN loopback.
//! It never renames bundle ids, never creates app groups and never revokes a certificate unless the
//! user picks it in the "revoke" prompt.
pub use farside_tunnel::{farside_tunnel_start, farside_tunnel_stop}; // keeps them in the static library
use apple_codesign_quick::{BundleSigningSettings, ProvisioningProfile, RustCryptoCmsSigner, sign_bundle};
use idevice::{
    IdeviceService, RsdService,
    afc::AfcClient,
    lockdown::LockdownClient,
    pairing_file::PairingFile,
    provider::TcpProvider,
    remote_pairing::{RemotePairingClient, RpPairingFile, RpPairingSocket, connect_tls_psk_tunnel_native},
    rsd::RsdHandshake,
    tcp::{adapter::Adapter, handle::AdapterHandle},
};
use isideload::{
    anisette::{AnisetteDataGenerator, AnisetteProvider, remote_v3::RemoteV3AnisetteProvider},
    auth::{
        apple_account::{AppleAccount, TwoFactorCallbackParams, TwoFactorCallbackResponse},
        grandslam::GrandSlam,
    },
    dev::{
        app_ids::{AppIdsApi, Profile},
        certificates::DevelopmentCertificate,
        developer_session::DeveloperSession,
        devices::DevicesApi,
        teams::TeamsApi,
    },
    sideload::{
        application::Application, builder::MaxCertsBehavior, cert_identity::CertificateIdentity,
    },
    util::{device::IdeviceInfo, fs_storage::FsStorage},
};
use plist::{Dictionary, Value};
use rootcause::prelude::*;
use serde::Deserialize;
use std::{
    cell::Cell,
    collections::BTreeMap,
    ffi::{CStr, CString, c_char, c_void},
    panic::{AssertUnwindSafe, catch_unwind},
    path::{Path, PathBuf},
    sync::{Arc, Once},
    time::Duration,
};

type AskFn = Option<unsafe extern "C" fn(*mut c_void, *const c_char, *const c_char) -> *mut c_char>;
type ProgressFn = Option<unsafe extern "C" fn(*mut c_void, f64, *const c_char)>;

/// The Swift callbacks. Swift promises they are safe to call from any thread.
#[derive(Clone, Copy)]
struct Ui {
    ask: AskFn,
    progress: ProgressFn,
    ctx: *mut c_void,
}
unsafe impl Send for Ui {}
unsafe impl Sync for Ui {}

impl Ui {
    /// Blocks until Swift answers. None = no answer / abort.
    fn ask(&self, kind: &str, json: &str) -> Option<String> {
        let f = self.ask?;
        let (kind, json) = (cstring(kind), cstring(json));
        let reply = unsafe { f(self.ctx, kind.as_ptr(), json.as_ptr()) };
        if reply.is_null() {
            return None;
        }
        let text = unsafe { CStr::from_ptr(reply) }.to_string_lossy().into_owned();
        unsafe { libc::free(reply.cast()) };
        Some(text)
    }

    fn progress(&self, fraction: f64, stage: &str) {
        if let Some(f) = self.progress {
            let stage = cstring(stage);
            unsafe { f(self.ctx, fraction, stage.as_ptr()) };
        }
    }
}

fn cstring(s: &str) -> CString {
    CString::new(s.replace('\0', "")).unwrap_or_default()
}

#[derive(Deserialize)]
struct Config {
    apple_id: String,
    password: String,
    team_id: String,
    app_path: PathBuf,
    state_dir: PathBuf,
    pairing_file: PathBuf,
    device_ip: String,
    #[serde(default)]
    anisette_url: Option<String>,
    /// RemotePairing port; LocalDevVPN's loopback uses 49152 (the check programs pass the Wi-Fi port).
    #[serde(default)]
    rp_port: Option<u16>,
    machine_name: String,
    /// Update on iPhone: a downloaded IPA. Its app is unpacked into app_path (which must not exist yet) and checked
    /// against the keys below, then signed and installed like a copy of this app. All four are required with it.
    #[serde(default)]
    ipa_path: Option<PathBuf>,
    #[serde(default)]
    expect_bundle_id: Option<String>,
    /// The installed CFBundleVersion; the update's must be larger.
    #[serde(default)]
    newer_than_build: Option<u64>,
    /// The IPA's SHA-256 (64 lowercase hex) and size in bytes, checked again on the file the signer opens.
    #[serde(default)]
    expect_sha256: Option<String>,
    #[serde(default)]
    expect_size: Option<u64>,
}

/// Re-signs and reinstalls the app. Blocking; call it on a background thread. Free the result with
/// `farside_string_free`.
///
/// # Safety
/// `config_json` must be a valid NUL-terminated UTF-8 string. The callbacks may be null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn farside_resign(
    config_json: *const c_char,
    ask: AskFn,
    progress: ProgressFn,
    ctx: *mut c_void,
) -> *mut c_char {
    let ui = Ui { ask, progress, ctx };
    let config = if config_json.is_null() {
        None
    } else {
        Some(unsafe { CStr::from_ptr(config_json) }.to_string_lossy().into_owned())
    };
    let out = on_big_stack(move || {
        catch_unwind(AssertUnwindSafe(|| run(config, ui))).unwrap_or_else(|panic| {
            let msg = panic
                .downcast_ref::<&str>()
                .map(|s| s.to_string())
                .or_else(|| panic.downcast_ref::<String>().cloned())
                .unwrap_or_default();
            failure("internal", "Something went wrong inside the signer.", &format!("panic: {msg}"))
        })
    })
    .unwrap_or_else(|| failure("internal", "Could not start the signer.", "thread spawn or join failed"));
    cstring(&out).into_raw()
}

/// Runs `f` on its own thread with a 64 MB stack (only the pages it touches are used). Swift calls in from a GCD
/// thread with 512 KB, which the tunnel's futures overflowed (crash in jktcp::AdapterHandle::new, 2026-10-15).
fn on_big_stack<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    std::thread::Builder::new().stack_size(64 << 20).spawn(f).ok()?.join().ok()
}

/// Frees a string returned by `farside_resign`. Null is ignored.
///
/// # Safety
/// `s` must come from `farside_resign` and must not be freed twice.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn farside_string_free(s: *mut c_char) {
    if !s.is_null() {
        drop(unsafe { CString::from_raw(s) });
    }
}

fn failure(stage: &str, error: &str, detail: &str) -> String {
    serde_json::json!({ "ok": false, "stage": stage, "error": error, "detail": detail }).to_string()
}

static INIT: Once = Once::new();

fn run(config: Option<String>, ui: Ui) -> String {
    INIT.call_once(|| {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let _ = isideload::init();
    });
    let config: Config = match config.as_deref().map(serde_json::from_str) {
        Some(Ok(c)) => c,
        Some(Err(e)) => return failure("config", "The signing settings are invalid.", &e.to_string()),
        None => return failure("config", "The signing settings are missing.", ""),
    };
    let runtime = match tokio::runtime::Builder::new_multi_thread().enable_all().build() {
        Ok(r) => r,
        Err(e) => return failure("internal", "Could not start the signer.", &e.to_string()),
    };
    let stage = Cell::new("anisette");
    match runtime.block_on(resign(&config, ui, &stage)) {
        Ok(expires) => serde_json::json!({ "ok": true, "expires": expires }).to_string(),
        Err(e) => {
            let detail = scrub(&format!("{e:?}"), &config);
            failure(stage.get(), &plain_error(stage.get(), &detail), &detail)
        }
    }
}

fn plain_error(stage: &str, detail: &str) -> String {
    let has = |s: &str| detail.contains(s);
    if has("7460") || has("Maximum number of certificates") {
        return "Your Apple ID already has the most development certificates it can have. Pick one to revoke, or revoke one on a Mac, then try again.".into();
    }
    if has("Not enough available app IDs") {
        return "Your free Apple ID has used its new App IDs for this week. Try again in a few days.".into();
    }
    if has("no longer allows") {
        return "Apple's new profile is missing a permission Farside uses. Nothing was installed.".into();
    }
    if has("Status(503") || has("Status(429") {
        return "Apple's sign-in service is busy or limiting sign-ins from this network. Your password wasn't checked. Try again later, or once on mobile data.".into();
    }
    if has("-80045") {
        return "Apple refused the sign-in right now (error -80045). Try again later.".into();
    }
    if has("-22406") {
        return "Apple says the Apple ID or password is wrong.".into();
    }
    if has(TUNNEL_FAILED) {
        return "Could not open the connection to this iPhone. Turn on LocalDevVPN, check the pairing file (use the one Vanish/StikDebug uses), and try again.".into();
    }
    if has(LEGACY_FAILED) && (has("Socket(") || has("BrokenPipe") || has("lockdown session")) {
        return "This pairing file is the older lockdown kind, which iOS doesn't accept through LocalDevVPN. Import a RemotePairing pairing file (the kind StikDebug and Vanish use), then try again.".into();
    }
    if has("aborting") {
        return "Sign-in was cancelled.".into();
    }
    if has("is not the installed app's") {
        return "This update is a different app, not your Farside. Nothing was installed.".into();
    }
    if has("is not newer than") {
        return "This update is not newer than the Farside you have. Nothing was installed.".into();
    }
    match stage {
        "unpacking" => "Could not unpack or check the update. Nothing was installed.",
        "anisette" => "Couldn't reach a working anisette server (they help Apple trust the sign-in). Try again in a few minutes.",
        "login" => "Could not sign in to your Apple ID.",
        "session" => "Signed in, but could not open your developer account or team.",
        "device" => "Could not reach this iPhone. Turn on LocalDevVPN, check the pairing file (use the one Vanish/StikDebug uses), and try again.",
        "certificate" => "Could not get a development certificate.",
        "profiles" => "Could not get a provisioning profile for Farside.",
        "signing" => "Could not sign the app.",
        "installing" => "Could not install the signed app.",
        _ => "Re-signing failed.",
    }
    .into()
}

async fn resign(c: &Config, ui: Ui, stage: &Cell<&'static str>) -> Result<String, Report> {
    let set = |s: &'static str, f: f64| {
        stage.set(s);
        ui.progress(f, s);
    };

    // 0. Update on iPhone: the downloaded app, checked before anything reaches Apple.
    let update = c.ipa_path.is_some();
    if let Some(ipa) = &c.ipa_path {
        set("unpacking", 0.01);
        let (Some(id), Some(build), Some(sha256), Some(size)) =
            (&c.expect_bundle_id, c.newer_than_build, &c.expect_sha256, c.expect_size)
        else {
            bail!("ipa_path needs expect_bundle_id, newer_than_build, expect_sha256 and expect_size")
        };
        unpack_update(ipa, sha256, size, &c.app_path, id, build)?;
    }

    // 1. Anisette from the first server that works, then login. The certificate key lives in state_dir.
    set("anisette", 0.02);
    let (url, dir) = anisette(c).await?;
    set("login", 0.08);
    let anisette = RemoteV3AnisetteProvider::new(&url, Box::new(FsStorage::new(dir)), "0".into())?;
    let two_factor = move |p: TwoFactorCallbackParams| async move { Ok::<_, Report>(two_factor_reply(&ui, &p)) };
    let mut account = AppleAccount::builder(&c.apple_id)
        .anisette_provider(anisette)
        .login(&c.password, two_factor)
        .await?;

    // 2. Developer session + team.
    set("session", 0.15);
    let mut dev = DeveloperSession::from_account(&mut account).await?;
    let team = dev
        .list_teams()
        .await?
        .into_iter()
        .find(|t| t.team_id == c.team_id)
        .ok_or_else(|| report!("Team {} is not on this Apple ID", c.team_id))?;

    // 3. This iPhone, through the loopback VPN, and its UDID on the team.
    set("device", 0.25);
    let (name, udid) = Device::open(c).await?.info().await?;
    dev.ensure_device_registered(&team, &name, &udid, None).await?;

    // 4. Certificate: reuse ours (same machine name + stored key) or ask before revoking anything.
    set("certificate", 0.35);
    let revoke = move |certs: Vec<DevelopmentCertificate>| async move { Ok::<_, Report>(revoke_reply(&ui, &certs)) };
    let storage = FsStorage::new(c.state_dir.clone());
    let cert = CertificateIdentity::retrieve(
        &c.machine_name,
        &c.apple_id,
        &mut dev,
        &team,
        &storage,
        &MaxCertsBehavior::Prompt(revoke),
    )
    .await?;

    // 5–6. App IDs for the bundle ids as they are (existing ids are left alone), then profiles.
    set("profiles", 0.5);
    let app = Application::new(c.app_path.clone())?;
    let main_id = app.main_bundle_id()?;
    let mut profiles: BTreeMap<String, Profile> = BTreeMap::new();
    for app_id in app.register_app_ids(&mut dev, &team).await? {
        let profile = dev.download_team_provisioning_profile(&team, &app_id, None).await?;
        profiles.insert(app_id.identifier, profile);
    }
    let main_profile = profiles
        .remove(&main_id)
        .ok_or_else(|| report!("No App ID or profile for {main_id}"))?;

    // 7. Sign each bundle with its current entitlements (or, outside an update, the profile fallback).
    set("signing", 0.6);
    let parsed_main = ProvisioningProfile::parse(main_profile.encoded_profile.as_ref())?;
    let chain = cert.profile_to_certificate_chain(&parsed_main)?;
    let signer = RustCryptoCmsSigner::new(cert.private_key.clone(), cert.certificate.clone(), chain);
    let mut ents_by_id = BTreeMap::new();
    // Every extension needs its own profile: without one it would be signed with no entitlements.
    for ext in app.bundle.app_extensions() {
        let folder = ext.bundle_dir.file_name().unwrap_or_default().to_string_lossy();
        let id = ext.bundle_identifier().ok_or_else(|| report!("{folder} has no bundle id"))?;
        let profile = profiles.get(id).ok_or_else(|| report!("No App ID or profile for {id}"))?;
        let parsed = ProvisioningProfile::parse(profile.encoded_profile.as_ref())?;
        let ents = entitlements_for(&ext.bundle_dir, &ext.app_info, id, &team.team_id, parsed.entitlements(), update)?;
        ents_by_id.insert(id.to_string(), ents);
    }
    let main_ents = entitlements_for(&c.app_path, &app.bundle.app_info, &main_id, &team.team_id, parsed_main.entitlements(), update)?;
    let mut settings = BundleSigningSettings::new(&team.team_id, main_ents, Some(&signer));
    settings.embedded_mobileprovision = Some(main_profile.encoded_profile.as_ref());
    settings.embedded_mobileprovisions_by_bundle_id =
        profiles.iter().map(|(id, p)| (id.clone(), p.encoded_profile.as_ref())).collect();
    settings.entitlements_by_bundle_id = ents_by_id;
    sign_bundle(&c.app_path, &settings)?;

    // 8. Install over the running app. Report first: iOS will likely kill us mid-install.
    set("installing", 0.8);
    // A fresh connection: iOS may close one that sat idle through signing.
    let mut device = Device::open(c).await?;
    device.clear_staging(&c.app_path).await;
    device
        .install(&c.app_path, |pct| ui.progress(0.8 + 0.2 * (pct.min(100) as f64) / 100.0, "installing"))
        .await?;
    Ok(main_profile.date_expire.to_xml_format())
}

/// Markers that `plain_error` looks for in the error report.
const TUNNEL_FAILED: &str = "RemotePairing tunnel failed";
const LEGACY_FAILED: &str = "Legacy lockdown pairing failed";
/// Name this host gives the iPhone. RemotePairingClient only sends it during a NEW pairing, which we never do.
const RP_HOSTNAME: &str = "Farside";
const RP_PORT: u16 = 49152;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
/// One RemotePairing attempt (a wrong port that accepts TCP but never answers ends here).
const PORT_TIMEOUT: Duration = Duration::from_secs(15);

/// Read-only connection check for `src/bin/devicecheck.rs`: opens the connection the re-sign uses and reads the
/// iPhone's UDID. Changes nothing on the phone. Returns which kind of connection was used.
#[doc(hidden)]
/// Blocking, on the same big-stack thread as `farside_resign`, so calling it from a small-stack thread checks that too.
pub fn device_check(device_ip: &str, pairing_file: &Path, rp_port: Option<u16>) -> Result<&'static str, String> {
    let c = Config {
        apple_id: String::new(), password: String::new(), team_id: String::new(), app_path: PathBuf::new(),
        state_dir: std::env::temp_dir().join("farside-devicecheck"), pairing_file: pairing_file.into(), device_ip: device_ip.into(), anisette_url: None,
        machine_name: String::new(), rp_port, ipa_path: None, expect_bundle_id: None, newer_than_build: None,
        expect_sha256: None, expect_size: None,
    };
    on_big_stack(move || {
        INIT.call_once(|| {
            let _ = rustls::crypto::ring::default_provider().install_default();
            let _ = isideload::init();
        });
        let runtime = tokio::runtime::Builder::new_multi_thread().enable_all().build().map_err(|e| e.to_string())?;
        runtime.block_on(async {
            std::fs::create_dir_all(&c.state_dir).map_err(|e| e.to_string())?;
            let mut device = Device::open(&c).await.map_err(|e| format!("{e:?}"))?;
            let kind = if matches!(device, Device::Rp { .. }) { "RemotePairing tunnel" } else { "legacy lockdown" };
            device.info().await.map_err(|e| format!("{e:?}"))?;
            Ok(kind)
        })
    })
    .unwrap_or_else(|| Err("thread spawn or join failed".into()))
}

/// The connection to this iPhone: one for the "device" stage, a fresh one for install.
enum Device {
    /// RemotePairing tunnel (what works on the iPhone through LocalDevVPN). The adapter's background
    /// task runs on our tokio runtime until the last handle is dropped.
    Rp { adapter: AdapterHandle, handshake: RsdHandshake },
    /// Classic lockdown with a legacy pairing file (works from a Mac; iOS refuses it over the VPN).
    Legacy(TcpProvider),
}

impl Device {
    async fn open(c: &Config) -> Result<Self, Report> {
        let ip: std::net::IpAddr = c.device_ip.parse().context("device_ip is not an IP address")?;
        let bytes = std::fs::read(&c.pairing_file).context("Could not read the pairing file")?;
        let dict: Dictionary = plist::from_bytes(&bytes).context("The pairing file is not a plist")?;
        // A combined file (RP keys plus HostID and the legacy certificates) takes the RP path. Both parsers
        // read `bytes` on their own and ignore keys they don't know.
        if is_rp_pairing(&dict) {
            let mut rpf = RpPairingFile::from_bytes(&bytes).context("The pairing file is damaged")?;
            // The RemotePairing port isn't fixed: other tools assume 49152, but a test iPhone listened on 52912 and
            // did not advertise it over Bonjour. Try the given port, the last one that worked and 49152,
            // then every open port on the iPhone; only the RemotePairing service passes the pairing check.
            let saved = c.state_dir.join("rp_port");
            let mut ports: Vec<u16> = Vec::new();
            for p in c.rp_port.into_iter().chain(std::fs::read_to_string(&saved).ok().and_then(|s| s.trim().parse().ok())).chain([RP_PORT]) {
                if !ports.contains(&p) {
                    ports.push(p);
                }
            }
            let mut last = None;
            for scanned in [false, true] {
                if scanned {
                    let known = ports.clone();
                    ports = open_ports(ip).await.into_iter().filter(|p| *p != 62078 && !known.contains(p)).collect();
                }
                for &port in &ports {
                    let attempt = tokio::time::timeout(PORT_TIMEOUT, rp_tunnel(std::net::SocketAddr::new(ip, port), &mut rpf))
                        .await
                        .map_err(|_| report!("port {port}: timed out after {}s", PORT_TIMEOUT.as_secs()))
                        .and_then(|r| r);
                    match attempt {
                        Ok((adapter, handshake)) => {
                            let _ = std::fs::write(&saved, port.to_string());
                            return Ok(Device::Rp { adapter, handshake });
                        }
                        Err(e) => last = Some(e.context(format!("RemotePairing port {port}")).into_dynamic()),
                    }
                }
            }
            Err(last.unwrap_or_else(|| report!("No open RemotePairing port on this iPhone")).context(TUNNEL_FAILED).into_dynamic())
        } else if dict.contains_key("HostID") {
            let pairing_file = PairingFile::from_bytes(&bytes).context("The pairing file is damaged")?;
            Ok(Device::Legacy(TcpProvider { addr: ip, scope_id: None, pairing_file, label: "farside".into() }))
        } else {
            bail!("The pairing file is neither a RemotePairing nor a lockdown pairing file")
        }
    }

    /// (DeviceName, UniqueDeviceID).
    async fn info(&mut self) -> Result<(String, String), Report> {
        match self {
            Device::Rp { adapter, handshake } => {
                let mut lockdown = LockdownClient::connect_rsd(adapter, handshake)
                    .await
                    .context("Could not open lockdown over the tunnel")
                    .context(TUNNEL_FAILED)?;
                let mut get = async |key: &str| -> Result<String, Report> {
                    let value = lockdown.get_value(Some(key), None).await.context(format!("Could not read {key}"))?;
                    Ok(value.as_string().ok_or_else(|| report!("{key} is not a string"))?.to_string())
                };
                let udid = get("UniqueDeviceID").await?;
                let name = get("DeviceName").await.unwrap_or_else(|_| "iPhone".into());
                Ok((name, udid))
            }
            Device::Legacy(provider) => {
                let info = IdeviceInfo::from_device(provider).await.context(LEGACY_FAILED)?;
                Ok((info.name, info.udid))
            }
        }
    }

    /// Best effort: an upload cut off earlier (Farside suspended or killed) leaves files that break the next
    /// install's seal.
    async fn clear_staging(&mut self, app_path: &Path) {
        let dir = format!("PublicStaging/{}", app_path.file_name().unwrap_or_default().to_string_lossy());
        let afc = match self {
            Device::Rp { adapter, handshake } => AfcClient::connect_rsd(adapter, handshake).await,
            Device::Legacy(provider) => AfcClient::connect(provider).await,
        };
        if let Ok(mut afc) = afc {
            let _ = afc.remove_all(dir).await;
        }
    }

    async fn install(&mut self, app_path: &Path, progress: impl Fn(u64) + Send + Sync) -> Result<(), Report> {
        match self {
            Device::Rp { adapter, handshake } => {
                isideload::sideload::install::install_app_rsd(adapter, handshake, app_path, progress).await
            }
            Device::Legacy(provider) => isideload::sideload::install::install_app(provider, app_path, progress).await,
        }
    }
}

/// RemotePairing tunnel with an EXISTING pairing file: pair-verify only. RemotePairingClient::connect would fall
/// back to a full pair-setup when verify fails; we never pair, so we call the verify steps directly.
async fn rp_tunnel(addr: std::net::SocketAddr, rpf: &mut RpPairingFile) -> Result<(AdapterHandle, RsdHandshake), Report> {
    let ip = addr.ip();
    let stream = tcp_connect(addr).await.context("Could not connect to the RemotePairing service")?;
    let mut rpc = RemotePairingClient::new(RpPairingSocket::new(stream), RP_HOSTNAME);
    rpc.attempt_pair_verify().await.context("RemotePairing handshake failed")?;
    rpc.validate_pairing(rpf).await.context("This iPhone did not accept the pairing file")?;

    let port = rpc.create_tcp_listener().await.context("Could not open the tunnel listener")?;
    let stream = tcp_connect(std::net::SocketAddr::new(ip, port)).await.context("Could not connect to the tunnel")?;
    let tunnel = connect_tls_psk_tunnel_native(stream, rpc.encryption_key()).await.context("Tunnel handshake failed")?;
    let client_ip: std::net::IpAddr = tunnel.info.client_address.parse().context("Bad tunnel client address")?;
    let server_ip: std::net::IpAddr = tunnel.info.server_address.parse().context("Bad tunnel server address")?;
    let (mtu, rsd_port) = (tunnel.info.mtu as usize, tunnel.info.server_rsd_port);

    let mut adapter = Adapter::new(Box::new(tunnel.into_inner()), client_ip, server_ip);
    adapter.set_mss(mtu.saturating_sub(60));
    let mut adapter = adapter.to_async_handle();
    let rsd = adapter.connect(rsd_port).await.context("Could not reach RSD through the tunnel")?;
    let handshake = RsdHandshake::new(rsd).await.context("RSD handshake failed")?;
    Ok((adapter, handshake))
}

/// Open TCP ports from 49152 up on the iPhone. Through the VPN loopback a closed port refuses at once.
// ponytail: tries all 16,384 ports, 128 at a time (iOS apps get few file descriptors). Upgrade: Bonjour names the
// port, but not every iPhone advertises it.
async fn open_ports(ip: std::net::IpAddr) -> Vec<u16> {
    let ports: Vec<u16> = (49152..=65535).collect();
    let mut open = Vec::new();
    for chunk in ports.chunks(128) {
        let mut set = tokio::task::JoinSet::new();
        for &port in chunk {
            set.spawn(async move {
                let connect = tokio::net::TcpStream::connect(std::net::SocketAddr::new(ip, port));
                matches!(tokio::time::timeout(Duration::from_millis(500), connect).await, Ok(Ok(_))).then_some(port)
            });
        }
        while let Some(r) = set.join_next().await {
            if let Ok(Some(port)) = r {
                open.push(port);
            }
        }
    }
    open.sort_unstable();
    open
}

/// RemotePairing keys win over the legacy HostID: the RP tunnel is the only path that works on the iPhone.
fn is_rp_pairing(dict: &Dictionary) -> bool {
    ["public_key", "private_key", "identifier"].iter().all(|k| dict.contains_key(*k))
}

async fn tcp_connect(addr: std::net::SocketAddr) -> Result<tokio::net::TcpStream, Report> {
    Ok(tokio::time::timeout(CONNECT_TIMEOUT, tokio::net::TcpStream::connect(addr))
        .await
        .map_err(|_| report!("timed out connecting to {addr}"))??)
}

/// Community anisette servers. jkcoxson's (isideload's default since d424b17) first: on 2026-10-15 Apple answered
/// 503 to sign-ins with the others' anisette. The rest are fallbacks for when it is down.
const ANISETTE_SERVERS: [&str; 4] =
    ["https://ani.jkcoxson.com", "https://ani.stikstore.app", "https://ani.npeg.us", "https://ani.sidestore.io"];

/// Provisions with the first anisette server that works and returns its URL and state folder. These servers
/// drop connections at times; nothing here uses the Apple ID yet, so trying the next one is safe. Login itself
/// is never retried (a wrong password or code must not be sent again).
async fn anisette(c: &Config) -> Result<(String, PathBuf), Report> {
    let urls: Vec<&str> = c.anisette_url.as_deref().map_or(ANISETTE_SERVERS.to_vec(), |u| vec![u]);
    let mut last = None;
    for url in urls {
        let dir = c.state_dir.join("anisette").join(url.trim_start_matches("https://"));
        let tried: Result<(), Report> = async {
            std::fs::create_dir_all(&dir).context("Could not create the anisette folder")?;
            let provider = RemoteV3AnisetteProvider::new(url, Box::new(FsStorage::new(dir.clone())), "0".into())?;
            let gs = Arc::new(GrandSlam::new(provider.get_client_info().await?, false, None).await?);
            AnisetteDataGenerator::new(Arc::new(tokio::sync::RwLock::new(provider))).get_anisette_data(gs).await?;
            Ok(())
        }
        .await;
        match tried {
            Ok(()) => return Ok((url.to_string(), dir)),
            Err(e) => last = Some(e.context(format!("Anisette server {url}")).into_dynamic()),
        }
    }
    Err(last.unwrap_or_else(|| report!("No anisette server to try")))
}

/// The error report made safe to show and share: no source locations, password, Apple ID or token-like strings.
fn scrub(detail: &str, c: &Config) -> String {
    let mut text = detail.to_string();
    for secret in [c.password.as_str(), c.apple_id.as_str()] {
        if !secret.is_empty() {
            text = text.replace(secret, "[hidden]");
        }
    }
    let mut out = String::new();
    for line in text.lines() {
        let t = line.trim_start_matches(|ch: char| " │├╰".contains(ch));
        if t.is_empty() || t.starts_with('/') {
            continue; // tree spacers and source locations
        }
        let mut run = String::new();
        for ch in t.chars().chain(std::iter::once('\n')) {
            if ch.is_ascii_alphanumeric() || "+/=_-".contains(ch) {
                run.push(ch);
                continue;
            }
            out.push_str(if run.len() >= 32 { "[hidden]" } else { &run });
            run.clear();
            out.push(ch);
        }
    }
    out.trim_end().to_string()
}

fn two_factor_reply(ui: &Ui, p: &TwoFactorCallbackParams) -> TwoFactorCallbackResponse {
    let numbers: Vec<_> = p
        .numbers
        .iter()
        .map(|n| serde_json::json!({ "id": n.id, "number": n.number_with_dial_code }))
        .collect();
    let json = serde_json::json!({ "sms": p.sms, "unknown": p.unknown, "numbers": numbers, "selected": p.selected_number_id });
    let reply = ui.ask("2fa", &json.to_string()).unwrap_or_default();
    let reply = reply.trim();
    if let Some(code) = reply.strip_prefix("code:") {
        return TwoFactorCallbackResponse::SubmitCode(code.trim().to_string());
    }
    if let Some(id) = reply.strip_prefix("sms:").and_then(|s| s.trim().parse().ok()) {
        return TwoFactorCallbackResponse::SendSms(id);
    }
    match reply {
        "devices" => TwoFactorCallbackResponse::SendToDevices,
        "resend" => TwoFactorCallbackResponse::ResendCode,
        _ => TwoFactorCallbackResponse::Abort,
    }
}

/// Only serials that were offered can come back; anything else means "revoke nothing".
fn revoke_reply(ui: &Ui, certs: &[DevelopmentCertificate]) -> Option<Vec<String>> {
    let list: Vec<_> = certs
        .iter()
        .map(|c| {
            serde_json::json!({
                "serial": c.serial_number,
                "name": c.name,
                "machine": c.machine_name,
                "expires": c.expiration_date.map(|d| d.to_xml_format()),
            })
        })
        .collect();
    let reply = ui.ask("revoke", &serde_json::Value::Array(list).to_string())?;
    let picked: Vec<String> = serde_json::from_str(&reply).ok()?;
    let offered: Vec<&str> = certs.iter().filter_map(|c| c.serial_number.as_deref()).collect();
    let picked: Vec<String> = picked.into_iter().filter(|s| offered.contains(&s.as_str())).collect();
    (!picked.is_empty()).then_some(picked)
}

/// Most an update may unpack to. Farside.app is far smaller.
const MAX_UNPACKED: u64 = 1 << 30;
/// Most entries an update may hold (an app bundle holds a few hundred at most).
const MAX_ENTRIES: usize = 10_000;

/// Update on iPhone: unpacks the single Payload/<name>.app of `ipa` into `dest` (created here, so it must not exist
/// yet) and checks it is `bundle_id` with a build above `newer_than`. The IPA is removed once unpacked; on failure
/// `dest` is removed.
fn unpack_update(ipa: &Path, sha256: &str, size: u64, dest: &Path, bundle_id: &str, newer_than: u64) -> Result<(), Report> {
    std::fs::create_dir(dest).context("Could not create the folder for the update")?;
    let done = unpack(ipa, sha256, size, dest).and_then(|()| {
        let _ = std::fs::remove_file(ipa); // 150 to 300 MB that signing and install don't need
        check_update(dest, bundle_id, newer_than)
    });
    if done.is_err() {
        let _ = std::fs::remove_dir_all(dest);
    }
    done
}

/// SHA-256 of everything `r` reads, as lowercase hex.
fn sha256_hex(r: &mut impl std::io::Read) -> std::io::Result<String> {
    use sha2::{Digest, Sha256};
    let (mut hash, mut buf) = (Sha256::new(), vec![0u8; 1 << 16]);
    loop {
        match r.read(&mut buf)? {
            0 => break,
            n => hash.update(&buf[..n]),
        }
    }
    Ok(hash.finalize().iter().map(|b| format!("{b:02x}")).collect())
}

fn unpack(ipa: &Path, sha256: &str, size: u64, dest: &Path) -> Result<(), Report> {
    use std::{io::{Read, Seek}, os::unix::fs::OpenOptionsExt, path::Component};
    // The app checked the download, then may have sat in the background: check again on the very handle the zip
    // reader gets, so the file can't be swapped in between.
    let mut file = std::fs::File::open(ipa).context("Could not open the update")?;
    if file.metadata()?.len() != size || sha256_hex(&mut file)? != sha256 {
        bail!("The update does not match the download that was checked");
    }
    file.rewind()?;
    let mut zip = zip::ZipArchive::new(file).context("The update is not an IPA")?;
    if zip.len() > MAX_ENTRIES {
        bail!("The update holds more than {MAX_ENTRIES} entries");
    }
    let (mut app, mut total) = (None, 0u64);
    for i in 0..zip.len() {
        let mut f = zip.by_index(i)?;
        let raw = f.name().to_string();
        let path = f
            .enclosed_name()
            .filter(|_| !raw.starts_with(['/', '\\']) && !raw.split(['/', '\\']).any(|p| p == ".."))
            .ok_or_else(|| report!("Unsafe path in the update: {raw:?}"))?;
        // Farside's bundle has none, and a link (even to ".") can make later folder scans loop.
        if f.is_symlink() {
            bail!("The update holds a symlink: {raw:?}");
        }
        let mut parts = path.components();
        if parts.next() != Some(Component::Normal("Payload".as_ref())) {
            continue; // META-INF, __MACOSX and the like
        }
        let Some(Component::Normal(name)) = parts.next() else { continue };
        if Path::new(name).extension() != Some("app".as_ref()) {
            continue;
        }
        if app.get_or_insert_with(|| name.to_owned()).as_os_str() != name {
            bail!("The update holds more than one app");
        }
        let (rel, out) = (parts.as_path(), dest.join(parts.as_path()));
        if f.is_dir() {
            std::fs::create_dir_all(&out).context(format!("Could not create {raw}"))?;
            continue;
        }
        if rel.as_os_str().is_empty() {
            bail!("{raw:?} is not a folder");
        }
        if let Some(parent) = out.parent() {
            std::fs::create_dir_all(parent).context(format!("Could not create the folder of {raw}"))?;
        }
        // Executables keep their mode; the owner can always write, so signing can rewrite the file.
        let mode = f.unix_mode().unwrap_or(0o644) & 0o777 | 0o600;
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(mode)
            .open(&out)
            .context(format!("Could not create {raw}"))?;
        // Counts what really comes out, not the sizes the archive claims.
        total += std::io::copy(&mut (&mut f).take(MAX_UNPACKED + 1 - total), &mut file).context(format!("Could not unpack {raw}"))?;
        if total > MAX_UNPACKED {
            bail!("The update unpacks to more than {} MB", MAX_UNPACKED >> 20);
        }
    }
    if app.is_none() {
        bail!("The update has no app in Payload/");
    }
    Ok(())
}

fn check_update(app: &Path, bundle_id: &str, newer_than: u64) -> Result<(), Report> {
    let info: Dictionary = plist::from_file(app.join("Info.plist")).context("The update's Info.plist is missing or damaged")?;
    let get = |k: &str| info.get(k).and_then(Value::as_string).unwrap_or_default();
    let id = get("CFBundleIdentifier");
    if id != bundle_id {
        bail!("The update's bundle id {id:?} is not the installed app's {bundle_id:?}");
    }
    // As strict as the app's own reading (Swift `Int()`): ASCII digits only, at most Int64.max.
    let build = get("CFBundleVersion");
    match build.parse::<i64>() {
        Ok(_) if !build.bytes().all(|c| c.is_ascii_digit()) => bail!("The update's build {build:?} is not plain digits"),
        Ok(b) if b as u64 > newer_than => {}
        Ok(_) => bail!("The update's build {build} is not newer than {newer_than}"),
        Err(_) => bail!("The update's build {build:?} is not a whole number"),
    }
    // Every extension must belong to this app, so no other app's App ID gets registered or signed.
    let plugins = app.join("PlugIns");
    for entry in std::fs::read_dir(&plugins).into_iter().flatten() {
        let name = entry?.file_name();
        let ext: Option<Dictionary> = plist::from_file(plugins.join(&name).join("Info.plist")).ok();
        let ext_id = ext.as_ref().and_then(|d| d.get("CFBundleIdentifier")).and_then(Value::as_string).unwrap_or_default();
        if !ext_id.starts_with(&format!("{bundle_id}.")) {
            bail!("The update's PlugIns/{} is {ext_id:?}, not part of {bundle_id:?}", name.to_string_lossy());
        }
    }
    Ok(())
}

/// Entitlements Xcode signed into this bundle's executable, when they belong to `team`. If the new profile no longer
/// grants one of them, stop: installing without it would quietly break the app. A build with no team in its
/// signature (an update's download, signed ad hoc or only by the linker) gets what Xcode adds to an app without an
/// entitlements file: the profile's ids and get-task-allow, and the keychain group `<team>.<bundle id>`, where the
/// app's Keychain items (the paired Mac, the Apple ID password) live. A re-sign of a copy with no readable signature,
/// or one from another team, falls back to the profile's entitlements with that group; an update from another team
/// stops. In every case the profile must allow the keychain groups.
fn entitlements_for(
    bundle_dir: &Path,
    info: &Dictionary,
    bundle_id: &str,
    team: &str,
    profile: &Dictionary,
    update: bool,
) -> Result<Dictionary, Report> {
    // An update with no entitlements blob is an unsigned or linker-signed build: same as an ad-hoc one with none.
    let signed = bundle_entitlements(bundle_dir, info).or_else(|| update.then(Dictionary::new));
    let team_of = |e: &Dictionary| e.get("com.apple.developer.team-identifier").and_then(Value::as_string).map(str::to_owned);
    let all_granted = |e: &Dictionary| {
        let missing: Vec<&String> = e.keys().filter(|k| !profile.contains_key(k.as_str())).collect();
        if missing.is_empty() { Ok(()) } else { Err(report!("The new profile for {bundle_id} no longer allows {missing:?}")) }
    };
    let groups = vec![Value::String(format!("{team}.{bundle_id}"))];
    let e = match signed {
        Some(e)
            if team_of(&e).as_deref() == Some(team)
                && e.get("application-identifier").and_then(Value::as_string)
                    == Some(format!("{team}.{bundle_id}").as_str()) =>
        {
            all_granted(&e)?;
            e
        }
        Some(mut e) if team_of(&e).is_none() => {
            all_granted(&e)?;
            for k in ["application-identifier", "com.apple.developer.team-identifier", "get-task-allow"] {
                if let Some(v) = profile.get(k) {
                    e.insert(k.into(), v.clone());
                }
            }
            e.insert("keychain-access-groups".into(), Value::Array(groups));
            e
        }
        _ if update => bail!("The update's {bundle_id} is signed by another team"),
        _ => {
            let mut e = profile.clone();
            e.insert("keychain-access-groups".into(), Value::Array(groups));
            e
        }
    };
    // What will be signed, against the profile: each group must match one of its entries ("<team>.*" matches all).
    let strings = |d: &Dictionary| -> Vec<String> {
        let list = d.get("keychain-access-groups").and_then(Value::as_array);
        list.into_iter().flatten().filter_map(Value::as_string).map(str::to_owned).collect()
    };
    let allowed = strings(profile);
    for g in strings(&e) {
        if !allowed.iter().any(|a| *a == g || a.strip_suffix('*').is_some_and(|p| g.starts_with(p))) {
            bail!("The new profile for {bundle_id} no longer allows keychain group {g:?}");
        }
    }
    Ok(e)
}

/// Entitlements signed into this bundle's executable, when they can be read.
fn bundle_entitlements(bundle_dir: &Path, info: &Dictionary) -> Option<Dictionary> {
    info.get("CFBundleExecutable")
        .and_then(Value::as_string)
        .and_then(|exe| std::fs::read(bundle_dir.join(exe)).ok())
        .and_then(|bin| signed_entitlements(&bin))
}

/// Reads the XML entitlements blob (slot 5) from a thin arm64 Mach-O's code signature.
fn signed_entitlements(bin: &[u8]) -> Option<Dictionary> {
    // Farside's executable is thin arm64 (no fat header to skip).
    let be = |o: usize| bin.get(o..o + 4).map(|b| u32::from_be_bytes(b.try_into().unwrap()));
    let le = |o: usize| bin.get(o..o + 4).map(|b| u32::from_le_bytes(b.try_into().unwrap()));
    if le(0)? != 0xfeed_facf {
        return None;
    }
    let mut cmd = 32;
    for _ in 0..le(16)? {
        let (kind, size) = (le(cmd)?, le(cmd + 4)? as usize);
        if size < 8 {
            return None; // damaged: a load command is at least 8 bytes, and 0 would never move on
        }
        if kind == 0x1d {
            // LC_CODE_SIGNATURE → SuperBlob (big-endian) → entitlements blob 0xfade7171.
            let sig = le(cmd + 8)? as usize;
            if be(sig)? != 0xfade_0cc0 {
                return None;
            }
            for j in 0..be(sig + 8)? as usize {
                let entry = sig + 12 + j * 8;
                if be(entry)? == 5 {
                    let blob = sig + be(entry + 4)? as usize;
                    if be(blob)? != 0xfade_7171 {
                        return None;
                    }
                    let len = be(blob + 4)? as usize;
                    return plist::from_bytes(bin.get(blob + 8..blob + len)?).ok();
                }
            }
            return None;
        }
        cmd += size;
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn combined_pairing_file_takes_rp_path() {
        let mut d = Dictionary::new();
        d.insert("HostID".into(), Value::String("H".into()));
        assert!(!is_rp_pairing(&d));
        for k in ["public_key", "private_key", "identifier"] {
            d.insert(k.into(), Value::String("x".into()));
        }
        assert!(is_rp_pairing(&d));
        d.remove("identifier");
        assert!(!is_rp_pairing(&d));
        // The older kind fails through the VPN; the message says which kind works.
        let msg = plain_error("device", &format!("{LEGACY_FAILED}: Socket(BrokenPipe)"));
        assert!(msg.contains("older lockdown kind") && msg.contains("RemotePairing"), "{msg}");
    }

    #[test]
    fn scrub_hides_secrets_and_locations() {
        let c: Config = serde_json::from_value(serde_json::json!({
            "apple_id": "me@example.com", "password": "hunter2!", "team_id": "T", "app_path": "/a", "state_dir": "/s",
            "pairing_file": "/p", "device_ip": "10.7.0.1", "machine_name": "m"
        }))
        .unwrap();
        let report = " ● \"Failed to log in to Apple ID\"\n ├ /Users/x/.cargo/src/auth.rs:212\n │\n ● bad password hunter2! for me@example.com, token AAAAbbbbCCCCddddEEEEffffGGGGhhhh1234 ec -22406";
        let out = scrub(report, &c);
        assert!(out.contains("Failed to log in to Apple ID") && out.contains("-22406"), "{out}");
        assert!(!out.contains("hunter2") && !out.contains("example.com") && !out.contains("AAAAbbbb"), "{out}");
        assert!(!out.contains("auth.rs") && !out.contains('│'), "{out}");
    }

    /// A minimal arm64 Mach-O with one code signature holding `xml`.
    fn macho_with_entitlements(xml: &[u8]) -> Vec<u8> {
        let mut bin = vec![0u8; 32 + 16];
        bin[0..4].copy_from_slice(&0xfeed_facfu32.to_le_bytes());
        bin[16..20].copy_from_slice(&1u32.to_le_bytes());
        bin[32..36].copy_from_slice(&0x1du32.to_le_bytes());
        bin[36..40].copy_from_slice(&16u32.to_le_bytes());
        let sig = bin.len() as u32;
        bin[40..44].copy_from_slice(&sig.to_le_bytes());
        let mut superblob = Vec::new();
        for v in [0xfade_0cc0u32, 0, 1, 5, 20] {
            superblob.extend(v.to_be_bytes());
        }
        superblob.extend(0xfade_7171u32.to_be_bytes());
        superblob.extend((8 + xml.len() as u32).to_be_bytes());
        superblob.extend(xml);
        bin.extend(superblob);
        bin
    }

    #[test]
    fn reads_entitlements_from_signature() {
        let xml = br#"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>application-identifier</key><string>T.a</string></dict></plist>"#;
        let bin = macho_with_entitlements(xml);
        let e = signed_entitlements(&bin).expect("entitlements");
        assert_eq!(e.get("application-identifier").and_then(Value::as_string), Some("T.a"));
        assert!(signed_entitlements(&bin[..40]).is_none());
        // A load command of size 0 with a huge count: returns at once instead of rereading it 4 billion times.
        let mut bad = bin.clone();
        bad[16..20].copy_from_slice(&u32::MAX.to_le_bytes());
        bad[32..36].copy_from_slice(&0x19u32.to_le_bytes());
        bad[36..40].copy_from_slice(&0u32.to_le_bytes());
        assert!(signed_entitlements(&bad).is_none());
    }

    #[test]
    fn hashes_like_sha256() {
        assert_eq!(sha256_hex(&mut &b"abc"[..]).unwrap(), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    }

    /// A scratch folder for one test, empty at the start.
    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("farside-resign-test-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn info_plist(id: &str, build: &str) -> Vec<u8> {
        let mut d = Dictionary::new();
        d.insert("CFBundleIdentifier".into(), Value::String(id.into()));
        d.insert("CFBundleVersion".into(), Value::String(build.into()));
        d.insert("CFBundleExecutable".into(), Value::String("Farside".into()));
        let mut out = Vec::new();
        plist::to_writer_xml(&mut out, &d).unwrap();
        out
    }

    enum Entry<'a> {
        Dir(&'a str),
        File(&'a str, &'a [u8], u32),
        Link(&'a str, &'a str),
    }

    /// Writes an IPA-like zip (deflated, with Unix modes) and returns its path.
    fn ipa(dir: &Path, entries: &[Entry]) -> PathBuf {
        use std::io::Write;
        use zip::write::SimpleFileOptions;
        let path = dir.join("Farside.ipa");
        let mut w = zip::ZipWriter::new(std::fs::File::create(&path).unwrap());
        for e in entries {
            match *e {
                Entry::Dir(n) => w.add_directory(n, SimpleFileOptions::default()).unwrap(),
                Entry::File(n, data, mode) => {
                    w.start_file(n, SimpleFileOptions::default().unix_permissions(mode)).unwrap();
                    w.write_all(data).unwrap();
                }
                Entry::Link(n, target) => w.add_symlink(n, target, SimpleFileOptions::default()).unwrap(),
            }
        }
        w.finish().unwrap();
        path
    }

    const ID: &str = "local.sidecar.chat.phone";
    const TEAM: &str = "ABCDE12345";

    /// A free team's profile for `id`: the keys a free team's development profile grants.
    fn profile(id: &str) -> Dictionary {
        let mut p = Dictionary::new();
        p.insert("application-identifier".into(), Value::String(format!("{TEAM}.{id}")));
        p.insert("com.apple.developer.team-identifier".into(), Value::String(TEAM.into()));
        p.insert("get-task-allow".into(), Value::Boolean(true));
        p.insert("keychain-access-groups".into(), Value::Array(vec![Value::String(format!("{TEAM}.*"))]));
        p
    }

    /// `unpack_update` for `ID`, with the hash and size the app would pass for this file.
    fn unpack_checked(ipa: &Path, app: &Path, newer_than: u64) -> Result<(), Report> {
        let sha = sha256_hex(&mut std::fs::File::open(ipa).unwrap()).unwrap();
        unpack_update(ipa, &sha, std::fs::metadata(ipa).unwrap().len(), app, ID, newer_than)
    }

    #[test]
    fn unpacks_the_app_with_modes_and_folders() {
        use std::os::unix::fs::PermissionsExt;
        let dir = scratch("unpack");
        let (info, widget) = (info_plist(ID, "202612061530"), info_plist(&format!("{ID}.widgets"), "202612061530"));
        let ipa = ipa(&dir, &[
            Entry::Dir("Payload/"),
            Entry::Dir("Payload/Farside.app/"),
            Entry::File("Payload/Farside.app/Info.plist", &info, 0o644),
            Entry::File("Payload/Farside.app/Farside", b"binary", 0o755),
            Entry::File("Payload/Farside.app/PlugIns/FarsideWidgets.appex/Info.plist", &widget, 0o644),
            Entry::File("META-INF/ignored", b"x", 0o644),
        ]);
        let app = dir.join("Farside.app");
        unpack_checked(&ipa, &app, 202612061529).unwrap();
        assert_eq!(std::fs::read(app.join("Farside")).unwrap(), b"binary");
        assert_eq!(std::fs::metadata(app.join("Farside")).unwrap().permissions().mode() & 0o777, 0o755);
        assert_eq!(std::fs::metadata(app.join("Info.plist")).unwrap().permissions().mode() & 0o777, 0o644);
        assert_eq!(std::fs::read(app.join("PlugIns/FarsideWidgets.appex/Info.plist")).unwrap(), widget);
        assert!(!dir.join("META-INF").exists() && !app.join("META-INF").exists());
        assert!(!ipa.exists(), "the IPA is removed once unpacked");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// Each archive is refused with `why` in the report, and leaves no app folder behind.
    #[test]
    fn refuses_unsafe_or_wrong_updates() {
        let good = info_plist(ID, "202612061530");
        let wrong_id = info_plist("com.example.other", "202612061530");
        let foreign_ext = info_plist("com.example.other.widgets", "202612061530");
        let lookalike_ext = info_plist(&format!("{ID}x.widgets"), "202612061530");
        let (plus, huge, spaced) =
            (info_plist(ID, "+202612061530"), info_plist(ID, "9223372036854775808"), info_plist(ID, " 202612061530"));
        let main = || Entry::File("Payload/Farside.app/Info.plist", &good, 0o644);
        let names: Vec<String> = (0..=MAX_ENTRIES).map(|i| format!("META-INF/{i}/")).collect();
        let cases: Vec<(&str, Vec<Entry>, &str)> = vec![
            ("dotdot", vec![Entry::File("Payload/Farside.app/../../evil", b"x", 0o644)], "Unsafe path"),
            ("absolute", vec![Entry::File("/Payload/Farside.app/evil", b"x", 0o644)], "Unsafe path"),
            ("link-up", vec![Entry::Link("Payload/Farside.app/l", "../../etc")], "symlink"),
            ("link-abs", vec![Entry::Link("Payload/Farside.app/l", "/etc")], "symlink"),
            ("link-down", vec![main(), Entry::Link("Payload/Farside.app/Frameworks/X.framework/Current", "Versions/A")], "symlink"),
            ("link-self", vec![main(), Entry::Link("Payload/Farside.app/loop", ".")], "symlink"),
            ("link-outside-app", vec![main(), Entry::Link("META-INF/l", "x")], "symlink"),
            ("many-entries", names.iter().map(|n| Entry::Dir(n)).collect(), "more than 10000 entries"),
            (
                "two-apps",
                vec![
                    Entry::File("Payload/Farside.app/Info.plist", &good, 0o644),
                    Entry::File("Payload/Other.app/Info.plist", &good, 0o644),
                ],
                "more than one app",
            ),
            ("no-app", vec![Entry::File("Payload/readme", b"x", 0o644)], "no app"),
            ("wrong-id", vec![Entry::File("Payload/Farside.app/Info.plist", &wrong_id, 0o644)], "is not the installed app's"),
            ("same-build", vec![Entry::File("Payload/Farside.app/Info.plist", &good, 0o644)], "is not newer than"),
            ("plus-build", vec![Entry::File("Payload/Farside.app/Info.plist", &plus, 0o644)], "not plain digits"),
            ("spaced-build", vec![Entry::File("Payload/Farside.app/Info.plist", &spaced, 0o644)], "not a whole number"),
            ("huge-build", vec![Entry::File("Payload/Farside.app/Info.plist", &huge, 0o644)], "not a whole number"),
            ("foreign-ext", vec![main(), Entry::File("Payload/Farside.app/PlugIns/W.appex/Info.plist", &foreign_ext, 0o644)], "not part of"),
            ("lookalike-ext", vec![main(), Entry::File("Payload/Farside.app/PlugIns/W.appex/Info.plist", &lookalike_ext, 0o644)], "not part of"),
            ("no-plist-ext", vec![main(), Entry::File("Payload/Farside.app/PlugIns/W.appex/W", b"x", 0o755)], "not part of"),
        ];
        for (name, entries, why) in cases {
            let dir = scratch(name);
            let ipa = ipa(&dir, &entries);
            let app = dir.join("Farside.app");
            let newer_than = if name == "same-build" { 202612061530 } else { 202612061529 };
            let err = format!("{:?}", unpack_checked(&ipa, &app, newer_than).expect_err(name));
            assert!(err.contains(why), "{name}: {err}");
            assert!(!app.exists(), "{name}: app folder left behind");
            assert!(!dir.join("evil").exists() && !Path::new("/Payload").exists(), "{name}: wrote outside");
            std::fs::remove_dir_all(&dir).unwrap();
        }
        // An older build is refused like the same one, and plain_error says so.
        let dir = scratch("older");
        let ipa = ipa(&dir, &[Entry::File("Payload/Farside.app/Info.plist", &good, 0o644)]);
        let err = format!("{:?}", unpack_checked(&ipa, &dir.join("Farside.app"), 202701010000).unwrap_err());
        assert!(plain_error("unpacking", &err).contains("not newer"), "{err}");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// A file that differs from what the app checked (other bytes, or same hash claimed with another size) is
    /// refused before anything is unpacked, and the IPA stays for the app to remove.
    #[test]
    fn refuses_a_changed_download() {
        let dir = scratch("changed");
        let ipa = ipa(&dir, &[Entry::File("Payload/Farside.app/Info.plist", &info_plist(ID, "2"), 0o644)]);
        let (sha, size) = (sha256_hex(&mut std::fs::File::open(&ipa).unwrap()).unwrap(), std::fs::metadata(&ipa).unwrap().len());
        let app = dir.join("Farside.app");
        for (sha, size) in [("0".repeat(64), size), (sha.clone(), size + 1), (sha.to_uppercase(), size)] {
            let err = format!("{:?}", unpack_update(&ipa, &sha, size, &app, ID, 1).unwrap_err());
            assert!(err.contains("does not match the download"), "{err}");
            assert!(!app.exists() && ipa.exists());
        }
        unpack_update(&ipa, &sha, size, &app, ID, 1).unwrap();
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn refuses_an_existing_app_folder() {
        let dir = scratch("exists");
        let ipa = ipa(&dir, &[Entry::File("Payload/Farside.app/Info.plist", &info_plist(ID, "2"), 0o644)]);
        std::fs::create_dir(dir.join("Farside.app")).unwrap();
        std::fs::write(dir.join("Farside.app/keep"), b"x").unwrap();
        assert!(unpack_checked(&ipa, &dir.join("Farside.app"), 1).is_err());
        assert!(dir.join("Farside.app/keep").exists(), "an existing folder must be left alone");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// Xcode's own signature is kept; an ad-hoc or linker-signed update gets what Xcode adds; anything the new profile
    /// doesn't grant stops the install.
    #[test]
    fn entitlements_from_signature_or_profile() {
        let dir = scratch("ents");
        let info: Dictionary = plist::from_bytes(&info_plist(ID, "1")).unwrap();
        let exe = dir.join("Farside");
        let strings = |e: &Dictionary, k: &str| -> Vec<String> {
            e.get(k).and_then(Value::as_array).unwrap().iter().map(|v| v.as_string().unwrap().to_string()).collect()
        };
        let xcode = format!(
            r#"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>application-identifier</key><string>{TEAM}.{ID}</string><key>com.apple.developer.team-identifier</key><string>{TEAM}</string><key>get-task-allow</key><true/><key>keychain-access-groups</key><array><string>{TEAM}.{ID}</string></array></dict></plist>"#
        );

        // Re-sign and update of an Xcode build for this team: its own entitlements, as they are.
        std::fs::write(&exe, macho_with_entitlements(xcode.as_bytes())).unwrap();
        for update in [false, true] {
            let e = entitlements_for(&dir, &info, ID, TEAM, &profile(ID), update).unwrap();
            assert_eq!(Some(e), signed_entitlements(&std::fs::read(&exe).unwrap()));
        }

        // An update signed ad hoc (empty dict) or only by the linker (no entitlements blob): what Xcode adds.
        let empty = br#"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict/></plist>"#;
        for bin in [macho_with_entitlements(empty), b"linker-signed".to_vec()] {
            std::fs::write(&exe, bin).unwrap();
            let e = entitlements_for(&dir, &info, ID, TEAM, &profile(ID), true).unwrap();
            let mut keys: Vec<&str> = e.keys().map(String::as_str).collect();
            keys.sort_unstable();
            assert_eq!(keys, ["application-identifier", "com.apple.developer.team-identifier", "get-task-allow", "keychain-access-groups"]);
            assert_eq!(strings(&e, "keychain-access-groups"), [format!("{TEAM}.{ID}")]);
        }

        // Re-sign of a copy with no readable signature: the profile's entitlements with the app's own group.
        let e = entitlements_for(&dir, &info, ID, TEAM, &profile(ID), false).unwrap();
        assert_eq!(strings(&e, "keychain-access-groups"), [format!("{TEAM}.{ID}")]);

        // An update from another team stops; so does a key or keychain group the new profile doesn't grant.
        let foreign = br#"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>com.apple.developer.team-identifier</key><string>OTHERTEAM1</string></dict></plist>"#;
        std::fs::write(&exe, macho_with_entitlements(foreign)).unwrap();
        let err = format!("{:?}", entitlements_for(&dir, &info, ID, TEAM, &profile(ID), true).unwrap_err());
        assert!(err.contains("another team"), "{err}");
        std::fs::write(&exe, macho_with_entitlements(xcode.as_bytes())).unwrap();
        let mut no_get_task = profile(ID);
        no_get_task.remove("get-task-allow");
        let err = format!("{:?}", entitlements_for(&dir, &info, ID, TEAM, &no_get_task, false).unwrap_err());
        assert!(err.contains("no longer allows") && plain_error("signing", &err).contains("missing a permission"), "{err}");
        let mut other_groups = profile(ID);
        other_groups.insert("keychain-access-groups".into(), Value::Array(vec![Value::String(format!("{TEAM}.other"))]));
        let err = format!("{:?}", entitlements_for(&dir, &info, ID, TEAM, &other_groups, false).unwrap_err());
        assert!(err.contains("keychain group"), "{err}");
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
