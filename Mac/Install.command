#!/bin/zsh
set -eu
cd "${0:A:h}"
for node in /opt/homebrew/opt/node@22/bin/node /opt/homebrew/bin/node /usr/local/bin/node; do
  if [[ -x "$node" ]] && "$node" --no-warnings -e 'require("node:sqlite")' 2>/dev/null; then
    action=${0:t:r:l}
    if [[ ( "$action" == install || "$action" == pair ) && ( ! -x ./SidecarHost || Activation.swift -nt ./SidecarHost ) ]]; then
      /usr/bin/swiftc -O -target arm64-apple-macos14 Activation.swift -o SidecarHost
    fi
    if [[ ( "$action" == install || "$action" == update ) && ( ! -x ./SidecarBrowse || Browse.swift -nt ./SidecarBrowse ) ]]; then
      /usr/bin/swiftc -O -target arm64-apple-macos14 Browse.swift -o SidecarBrowse
    fi
    if [[ ( "$action" == install || "$action" == update ) && ( ! -x ./SidecarVideo || Video.swift -nt ./SidecarVideo ) ]]; then
      /usr/bin/swiftc -O -target arm64-apple-macos14 Video.swift -o SidecarVideo
    fi
    # Connect from anywhere needs Rust from rustup, like the app's own build. Without it, or if this fails, the rest still installs.
    if [[ ( "$action" == install || "$action" == update ) && -x ~/.cargo/bin/cargo ]]; then
      echo "Building SidecarTunnel for Connect from anywhere (about a minute the first time)…"
      (cd ../Resign/Tunnel && PATH=~/.cargo/bin:"$PATH" cargo build --release --locked --quiet) && cp ../Resign/Tunnel/target/release/farside-tunnel SidecarTunnel ||
        echo "It didn't build, so Connect from anywhere stays as it was."
    fi
    exec "$node" --no-warnings setup.mjs "$action"
  fi
done
echo "Farside requires Node.js 22.13 or newer with node:sqlite."
exit 1
