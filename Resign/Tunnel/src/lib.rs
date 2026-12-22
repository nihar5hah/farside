//! Connect from anywhere: the app's own HTTPS connection to the Mac's helper, carried over iroh (https://iroh.computer).
//!
//! iroh finds the other device by its public key. The bytes go through one of its free relays at first, and straight
//! between the devices when their networks allow it. Nothing opens a port. iroh encrypts end to end, and inside it the
//! helper's certificate, its pin and the phone's access token work as they do on Wi-Fi, so a relay sees only addresses,
//! times and sizes.
//!
//! The Mac's end takes connections from one key only: the paired phone's, in the helper's pairing.json. It passes their
//! bytes to the helper on this Mac and nowhere else, and it never sees the access token.
use iroh::{
    Endpoint, EndpointId, RelayMode, SecretKey, Watcher,
    address_lookup::{PkarrPublisher, PkarrResolver},
    endpoint::{BindError, Connection, QuicTransportConfig, RecvStream, SendStream, presets},
};
use std::{
    net::Ipv4Addr,
    path::Path,
    sync::{Arc, Mutex},
    time::{Duration, Instant, SystemTime},
};
use tokio::{
    net::{TcpListener, TcpStream},
    runtime::Runtime,
    sync::Semaphore,
    time::timeout,
};

const ALPN: &[u8] = b"farside/1";
/// Connections to the helper at once. The app uses up to 6; the helper allows 16 from one address.
const STREAMS: u32 = 12;

async fn endpoint(key: [u8; 32], alpns: Vec<Vec<u8>>) -> Result<Endpoint, BindError> {
    let transport = QuicTransportConfig::builder()
        .max_concurrent_bidi_streams(STREAMS.into())
        .max_concurrent_uni_streams(0u32.into())
        // On the relay's 60 KB/s an upload would fill a bigger one, and every small request would wait 12 s behind it.
        .stream_receive_window((128u32 * 1024).into())
        // Batched sends lose the direct path on some mobile networks (iroh issue 4647).
        .enable_segmentation_offload(false)
        .build();
    let builder = Endpoint::builder(presets::Minimal)
        .relay_mode(RelayMode::Default)
        .secret_key(SecretKey::from_bytes(&key))
        .transport_config(transport);
    // The Mac lists its relay in iroh's directory and the phone looks it up, over HTTPS. presets::N0 would also ask the
    // network's DNS server for the Mac's key, in the clear.
    if alpns.is_empty() { builder.address_lookup(PkarrResolver::n0_dns()) } else { builder.address_lookup(PkarrPublisher::n0_dns()).alpns(alpns) }
        .bind()
        .await
}

async fn join(tcp: &mut TcpStream, (send, recv): (SendStream, RecvStream)) {
    let _ = tokio::io::copy_bidirectional(tcp, &mut tokio::io::join(recv, send)).await;
}

// MARK: the Mac's end

/// This Mac's secret key and the one phone that may connect.
type Allowed = ([u8; 32], EndpointId);

/// `remote` in pairing.json, which Mac/remote.mjs writes. Err: unreadable. None: off, or no phone is paired.
fn allowed(file: &Path) -> Result<Option<Allowed>, Box<dyn std::error::Error>> {
    let state: serde_json::Value = serde_json::from_slice(&std::fs::read(file)?)?;
    let (Some(_), Some(key), Some(phone)) =
        (state["access"].as_str(), state["remote"]["key"].as_str(), state["remote"]["phone"].as_str())
    else {
        return Ok(None);
    };
    Ok(Some((key.parse::<SecretKey>()?.to_bytes(), phone.parse()?)))
}

/// Runs until something changes. True: start again (launchd does). False: it is off, so stay stopped.
pub async fn mac(file: &Path, port: u16) -> Result<bool, Box<dyn std::error::Error>> {
    let Some(on) = allowed(file)? else { return Ok(false) };
    let ep = endpoint(on.0, vec![ALPN.to_vec()]).await?;
    let handshakes = Arc::new(Semaphore::new(1024)); // many, so that a stranger's few unfinished ones can't lock the phone out
    let live = Arc::new(Mutex::new(None::<Connection>)); // the phone's one connection
    let mut tick = tokio::time::interval(Duration::from_secs(5));
    let (mut woke, mut online) = (SystemTime::now(), Instant::now());
    let again = loop {
        tokio::select! {
            incoming = ep.accept() => {
                let Some(incoming) = incoming else { break true };
                let Ok(slot) = handshakes.clone().try_acquire_owned() else { incoming.refuse(); continue };
                let live = live.clone();
                tokio::spawn(async move {
                    let Ok(Ok(conn)) = timeout(Duration::from_secs(10), incoming).await else { return };
                    drop(slot);
                    if conn.remote_id() != on.1 { return conn.close(1u32.into(), b"") }
                    // A phone that came back on another network opens a new one: the old one is dead.
                    if let Some(old) = live.lock().unwrap().replace(conn.clone()) { old.close(0u32.into(), b"") }
                    while let Ok(stream) = conn.accept_bi().await {
                        tokio::spawn(async move {
                            if let Ok(mut tcp) = TcpStream::connect((Ipv4Addr::LOCALHOST, port)).await { join(&mut tcp, stream).await }
                        });
                    }
                });
            }
            _ = tick.tick() => {
                // Unpair, a new pairing or the app's switch: at most 5 s later nothing of the old phone is left. The
                // helper itself refuses its token at once.
                if let Ok(now) = allowed(file) && now != Some(on) { break now.is_some() }
                // After sleep, or 2 minutes without a relay, start clean: iroh can stay stuck on a dead socket.
                let slept = woke.elapsed().is_ok_and(|t| t > Duration::from_secs(30));
                woke = SystemTime::now();
                if ep.home_relay_status().get().iter().any(|r| r.is_connected()) { online = Instant::now() }
                if slept || online.elapsed() > Duration::from_secs(120) { break true }
            }
        }
    };
    let _ = timeout(Duration::from_secs(3), ep.close()).await;
    Ok(again)
}

// MARK: the iPhone's end

static PHONE: Mutex<Option<Phone>> = Mutex::new(None);
struct Phone {
    runtime: Runtime,
    endpoint: Endpoint,
    port: u16,
}

/// Listens on 127.0.0.1 and passes each connection on to the Mac with this key. Returns the port. Runs until stop().
pub fn start(key: [u8; 32], mac: [u8; 32]) -> Option<u16> {
    let mut phone = PHONE.lock().unwrap();
    if let Some(phone) = phone.as_ref() {
        return Some(phone.port);
    }
    let mac = EndpointId::from_bytes(&mac).ok()?;
    let runtime = tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build().ok()?;
    let (listener, endpoint) = runtime.block_on(async {
        Some((TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.ok()?, endpoint(key, vec![]).await.ok()?))
    })?;
    let port = listener.local_addr().ok()?.port();
    let ep = endpoint.clone();
    runtime.spawn(async move {
        let link = Arc::new(tokio::sync::Mutex::new(None));
        while let Ok((mut tcp, _)) = listener.accept().await {
            let (ep, link) = (ep.clone(), link.clone());
            tokio::spawn(async move {
                if let Some(stream) = open(&ep, &link, mac).await { join(&mut tcp, stream).await }
            });
        }
    });
    *phone = Some(Phone { runtime, endpoint, port });
    Some(port)
}

/// A stream on the one connection to the Mac, made when there is none or the last one ended.
async fn open(ep: &Endpoint, link: &tokio::sync::Mutex<Option<Connection>>, mac: EndpointId) -> Option<(SendStream, RecvStream)> {
    let mut link = link.lock().await;
    if let Some(conn) = link.as_ref() && let Ok(stream) = conn.open_bi().await {
        return Some(stream);
    }
    let conn = timeout(Duration::from_secs(20), ep.connect(mac, ALPN)).await.ok()?.ok()?;
    let stream = conn.open_bi().await.ok()?;
    *link = Some(conn);
    Some(stream)
}

pub fn stop() {
    let Some(phone) = PHONE.lock().unwrap().take() else { return };
    let _ = phone.runtime.block_on(async { timeout(Duration::from_secs(1), phone.endpoint.close()).await });
    phone.runtime.shutdown_background();
}

/// See Resign/include/farside_resign.h.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn farside_tunnel_start(key: *const u8, mac: *const u8) -> u16 {
    let [key, mac] = [key, mac].map(|p| unsafe { *p.cast::<[u8; 32]>() });
    std::panic::catch_unwind(|| start(key, mac)).ok().flatten().unwrap_or(0)
}

#[unsafe(no_mangle)]
pub extern "C" fn farside_tunnel_stop() {
    let _ = std::panic::catch_unwind(stop);
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::AsyncWriteExt;

    #[tokio::test(flavor = "multi_thread")]
    #[ignore = "goes through iroh's public relay: cargo test -- --ignored"]
    async fn only_the_paired_phone_gets_through_and_unpair_ends_it() {
        let helper = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let port = helper.local_addr().unwrap().port();
        let reached = Arc::new(Mutex::new(0));
        let count = reached.clone();
        tokio::spawn(async move {
            while let Ok((mut tcp, _)) = helper.accept().await {
                *count.lock().unwrap() += 1;
                tcp.write_all(b"hello").await.unwrap();
            }
        });
        let (mac_key, phone, stranger) = (SecretKey::generate(), SecretKey::generate(), SecretKey::generate());
        let hex = |bytes: &[u8]| bytes.iter().map(|b| format!("{b:02x}")).collect::<String>();
        let file = std::env::temp_dir().join(format!("farside-tunnel-test-{}.json", std::process::id()));
        let on = serde_json::json!({"access": "x", "remote": {"key": hex(&mac_key.to_bytes()), "phone": hex(phone.public().as_bytes())}});
        std::fs::write(&file, on.to_string()).unwrap();
        let path = file.clone();
        let running = tokio::spawn(async move { mac(&path, port).await.unwrap() });
        let say = async |key: &SecretKey| {
            let (ep, link) = (endpoint(key.to_bytes(), vec![]).await.unwrap(), tokio::sync::Mutex::new(None));
            let mut got = [0; 5];
            for _ in 0..10 {
                // The Mac needs a few seconds to announce itself.
                if let Some((mut send, mut recv)) = open(&ep, &link, mac_key.public()).await {
                    let _ = send.write_all(b"hi").await;
                    if recv.read_exact(&mut got).await.is_ok() { break }
                }
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
            (got, link.into_inner(), ep)
        };
        let (got, link, _phone) = say(&phone).await;
        assert_eq!(&got, b"hello");
        assert_eq!(&say(&stranger).await.0, &[0; 5]);
        assert_eq!(*reached.lock().unwrap(), 1, "a stranger never reaches the helper");
        std::fs::write(&file, r#"{"code":null}"#).unwrap();
        assert!(!timeout(Duration::from_secs(12), running).await.unwrap().unwrap(), "off: stays stopped");
        timeout(Duration::from_secs(5), link.unwrap().closed()).await.unwrap();
        std::fs::remove_file(file).unwrap();
    }
}
