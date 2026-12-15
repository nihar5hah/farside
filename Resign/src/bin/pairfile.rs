//! Makes the RemotePairing pairing file that Re-sign on iPhone needs, for an iPhone on this Mac's cable that already
//! trusts this Mac. It asks usbmuxd (as idevice's usbmuxd module does; that feature is off here) for the Mac's lockdown
//! pairing with the phone, starts the phone's RemotePairing service through lockdown and pairs: the phone may ask to
//! Trust once more. It adds that one pairing on the phone and changes nothing else.
//!   pairfile <udid> <out file>          (the UDID: the last value in parentheses in `xcrun xctrace list devices`)
use idevice::{
    Idevice, IdeviceService, lockdown::LockdownClient, pairing_file::PairingFile,
    remote_pairing::{RemotePairingLockdownService, RpPairingFile},
};
use plist::{Dictionary, Value};
use std::{io::Write, os::unix::fs::OpenOptionsExt};
use tokio::{io::{AsyncReadExt, AsyncWriteExt}, net::UnixStream};

/// One usbmuxd request on a new connection: the reply, and the connection (after a Connect, a pipe to the phone).
async fn mux(pairs: Vec<(&str, Value)>) -> (UnixStream, Dictionary) {
    let mut s = UnixStream::connect("/var/run/usbmuxd").await.expect("usbmuxd");
    let mut body = Vec::new();
    let req: Dictionary = pairs.into_iter().chain([("ClientVersionString", "farside-pairfile".into()), ("kLibUSBMuxVersion", 3u64.into())]).collect();
    plist::to_writer_xml(&mut body, &req).unwrap();
    let head = [16 + body.len() as u32, 1, 8, 1].map(u32::to_le_bytes).concat(); // length, XML, plist message, tag
    s.write_all(&[head, body].concat()).await.expect("usbmuxd write");
    let mut head = [0u8; 16];
    s.read_exact(&mut head).await.expect("usbmuxd read");
    let mut body = vec![0; u32::from_le_bytes(head[..4].try_into().unwrap()) as usize - 16];
    s.read_exact(&mut body).await.expect("usbmuxd read");
    (s, plist::from_bytes(&body).expect("usbmuxd reply"))
}

#[tokio::main]
async fn main() {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let mut args = std::env::args().skip(1);
    let (udid, out) = (args.next().expect("udid"), args.next().expect("out file"));
    let (_, list) = mux(vec![("MessageType", "ListDevices".into())]).await;
    let on_cable = |d: &&Dictionary| d.get("Properties").and_then(Value::as_dictionary).is_some_and(|p| {
        p.get("SerialNumber").and_then(Value::as_string) == Some(&udid) && p.get("ConnectionType").and_then(Value::as_string) == Some("USB")
    });
    let devices = list.get("DeviceList").and_then(Value::as_array).expect("usbmuxd device list");
    let device = devices.iter().filter_map(Value::as_dictionary).find(on_cable).expect("no iPhone with this UDID on the cable");
    let id = device.get("DeviceID").cloned().expect("DeviceID");
    let (_, rec) = mux(vec![("MessageType", "ReadPairRecord".into()), ("PairRecordID", udid.as_str().into())]).await;
    let rec = rec.get("PairRecordData").and_then(Value::as_data).expect("this Mac has no pairing with the iPhone: tap Trust");
    let pairing = PairingFile::from_bytes(rec).expect("the Mac's pairing record");
    let connect = async |port: u16| {
        let (s, r) = mux(vec![("MessageType", "Connect".into()), ("DeviceID", id.clone()), ("PortNumber", port.to_be().into())]).await;
        assert_eq!(r.get("Number").and_then(Value::as_unsigned_integer), Some(0), "usbmuxd could not reach port {port}");
        Idevice::new(Box::new(s), "farside-pairfile")
    };
    let mut lockdown = LockdownClient::new(connect(62078).await);
    lockdown.start_session(&pairing).await.expect("lockdown session (unlock the iPhone)");
    let (port, ssl) = lockdown.start_service(RemotePairingLockdownService::service_name()).await.expect("RemotePairing service");
    let mut service = connect(port).await;
    if ssl { service.start_session(&pairing, false).await.expect("service session") }
    let mut client = RemotePairingLockdownService::new(service).into_client("farside-pairfile").expect("client");
    let mut file = RpPairingFile::generate("farside-pairfile");
    // It will hold the key the iPhone trusts: only you may read it, and it never replaces another file. It is made
    // before the pairing, so an existing file or a missing folder stops here, not after the iPhone trusts a lost key.
    let mut f = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&out).expect("a new out file");
    println!("If the iPhone asks, unlock it and tap Trust.");
    // On the cable the iPhone sends its pairing data at once, and the code it expects is the fixed "000000" (an
    // empty code made idevice 0.1.68 panic; found on an iPhone with iOS 26.6).
    if let Err(e) = client.connect(&mut file, || async { "000000".to_string() }).await {
        let _ = std::fs::remove_file(&out);
        panic!("pairing: {e:?}");
    }
    f.write_all(&file.to_bytes()).expect("write the pairing file");
    println!("Wrote {out}. Copy it into Farside (AirDrop it and use Import Pairing File, or run this with Farside's");
    println!("bundle ID from ~/Library/Application Support/SidecarChat/refresh.json), then delete it here:");
    println!("  xcrun devicectl device copy to --device {udid} --domain-type appDataContainer --domain-identifier <bundle id> --source '{out}' --destination 'Library/Application Support/Resign/pairing.plist'");
}
