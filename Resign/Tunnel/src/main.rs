//! The Mac's end, run by launchd while Connect from anywhere is on (Mac/remote.mjs): SidecarTunnel <pairing.json> [port]
//! It ends with 0 when it is off, so launchd leaves it stopped, and with 1 to be started again.
use std::{path::PathBuf, process::ExitCode};

#[tokio::main(worker_threads = 2)]
async fn main() -> ExitCode {
    let mut args = std::env::args().skip(1);
    let file = PathBuf::from(args.next().expect("pairing.json"));
    let port = args.next().map_or(47518, |p| p.parse().expect("a port"));
    match farside_tunnel::mac(&file, port).await {
        Ok(false) => ExitCode::SUCCESS,
        Ok(true) => ExitCode::FAILURE,
        Err(error) => {
            eprintln!("SidecarTunnel: {error}"); // never the keys: it names a file, format or network problem
            ExitCode::FAILURE
        }
    }
}
