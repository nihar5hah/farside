#!/bin/sh
# Safe check for Mac/Activation.swift: compile + input-validation paths only.
# Never reaches the Keychain, launchd service loading or the GUI.
set -eu
cd "$(dirname "$0")/.."
src=Mac/Activation.swift
bin="$(mktemp -d)/SidecarHost"
trap 'rm -rf "$(dirname "$bin")"' EXIT

swiftc -O -target arm64-apple-macos14 "$src" -o "$bin"

expect() { # expect <exit-code> <stderr-substring> <stdin> <args...>
  want=$1 msg=$2 input=$3; shift 3
  set +e; err=$(printf '%s' "$input" | "$bin" "$@" 2>&1 >/dev/null); got=$?; set -e
  [ "$got" = "$want" ] || { echo "FAIL $*: exit $got, want $want ($err)"; exit 1; }
  case $err in *"$msg"*) ;; *) echo "FAIL $*: stderr '$err' lacks '$msg'"; exit 1;; esac
}

expect 2 usage ''
expect 2 usage '' activate /bin/sh
expect 2 absolute '' activate node /tmp/bridge.mjs
expect 2 'not executable' '' activate /nonexistent/node /etc/hosts
expect 1 'under launchd' '' activate /bin/sh /etc/hosts   # not launchd-managed: read-only ESRCH
expect 2 'larger than 4096' "$(head -c 5000 /dev/zero | tr '\0' a)" store
expect 2 'unencrypted private key' 'not a pem' store
expect 2 'unencrypted private key' '-----BEGIN ENCRYPTED PRIVATE KEY-----
-----BEGIN CERTIFICATE-----' store
expect 2 'JSON object' 'nope' qr
expect 2 'larger than 2048' "$(head -c 3000 /dev/zero | tr '\0' a)" qr

# Static: nothing writes secrets to logs or files.
! grep -nE 'NSLog|os_log|Logger\(|createFile|write\(to:|print\(.*(pem|data|item)' "$src" || { echo 'FAIL static: secret sink'; exit 1; }

swiftc -D VALIDATE_ONLY -O -target arm64-apple-macos14 Mac/Browse.swift -o "$bin"
expect 0 '' 'https://example.org/'
for url in 'file:///invalid' 'javascript:invalid' 'http://example.invalid/' 'https://user@example.invalid/'; do
  expect 2 '' "$url"
done

echo 'activation.test.sh: ok'
