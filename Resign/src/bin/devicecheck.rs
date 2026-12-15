//! Read-only check of the re-sign's connection to the iPhone (RemotePairing tunnel or legacy lockdown) from the Mac
//! over Wi-Fi: verifies the existing pairing (never creates one), opens the tunnel and reads the UDID. It calls the
//! library from a 512 KB thread, like iOS's GCD threads, so a stack overflow in the tunnel code fails here too.
//!   devicecheck <phone ip> <pairing file> [RemotePairing port, from `dns-sd -L <id> _remotepairing._tcp`]
fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let (ip, file) = (args[0].clone(), args[1].clone());
    let port = args.get(2).map(|p| p.parse().expect("port"));
    let result = std::thread::Builder::new()
        .stack_size(512 << 10)
        .spawn(move || farside_resign::device_check(&ip, std::path::Path::new(&file), port))
        .expect("thread")
        .join()
        .expect("join");
    match result {
        Ok(kind) => println!("OK: connected through the {kind} and read the device ID"),
        Err(e) => println!("FAILED: {e}"),
    }
}
