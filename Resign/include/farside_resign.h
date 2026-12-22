/* On-device re-signing for Farside (Rust static library libfarside_resign.a, source: Resign/src/lib.rs). */
#ifndef FARSIDE_RESIGN_H
#define FARSIDE_RESIGN_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Asks the user something and blocks until they answer. Called on the signer's thread.
 * Return a malloc'd UTF-8 string (for example strdup); Rust copies it and calls free().
 * Return NULL to abort.
 *
 * kind "2fa":    json {"sms":bool,"unknown":bool,"numbers":[{"id":n,"number":"+91..."}],"selected":n|null}
 *                reply "code:123456" | "sms:<id>" | "devices" | "resend" | "abort"
 * kind "revoke": sent only when the Apple ID has the maximum number of development certificates.
 *                json [{"serial":"...","name":"...","machine":"...","expires":"<ISO8601>"}]
 *                reply a JSON array of serials to revoke; "[]" or NULL revokes nothing and stops.
 */
typedef char *(*farside_ask_fn)(void *ctx, const char *kind, const char *json);

/*
 * Reports progress. fraction is 0..1. stage is one of
 * "unpacking" (first, and only with "ipa_path"), "anisette", "login", "session", "device", "certificate", "profiles",
 * "signing", "installing".
 * "device" opens the connection to this iPhone (RemotePairing tunnel to device_ip:49152, or legacy lockdown
 * on device_ip:62078), reads its UDID and registers it on the team; the connection stays open until install.
 * "installing" is sent before the install starts: iOS will likely end the app during the install.
 */
typedef void (*farside_progress_fn)(void *ctx, double fraction, const char *stage);

/*
 * Re-signs the app at app_path with its existing bundle ids and installs it over the running app.
 * Blocking: call it on a background thread. Never returns NULL. Free the result with farside_string_free.
 *
 * config_json: {"apple_id","password","team_id","app_path" (writable copy of Farside.app),
 *               "state_dir" (persistent: anisette state, certificate key, last RemotePairing port),
 *               "pairing_file" (plist path; either format:
 *                 - RemotePairing file (public_key, private_key, identifier), the kind Vanish/StikDebug use.
 *                   Needed on the iPhone: iOS refuses classic lockdown through LocalDevVPN. Used whenever these
 *                   keys are present, even if the file also has HostID. Only verified, never paired.
 *                 - legacy lockdown file (HostID + certificates). Works from a Mac only.),
 *               "device_ip" (LocalDevVPN: "10.7.0.1"), optional "anisette_url" (default: the first working of ani.jkcoxson.com, ani.stikstore.app, ani.npeg.us, ani.sidestore.io),
 *               "machine_name" (for example "Farside iPhone"),
 *               optional, to install a downloaded update instead of a copy of the running app:
 *               "ipa_path" (the downloaded IPA; its single Payload/*.app is unpacked into app_path, which must not
 *                 exist yet, and the IPA is removed once unpacked), "expect_bundle_id" (the installed app's bundle id;
 *                 each PlugIns/ bundle id must start with it and a dot), "newer_than_build" (JSON integer: the
 *                 update's CFBundleVersion must be plain ASCII digits, at most Int64.max, and larger),
 *               "expect_sha256" (64 lowercase hex) and "expect_size" (JSON integer, bytes): checked again on the file
 *                 the signer opens, before unpacking. All four are required with "ipa_path"}
 *
 * Result: {"ok":true,"expires":"<ISO8601 profile expiry>"}
 *      or {"ok":false,"stage":"<stage or config/internal>","error":"<safe to show>","detail":"<report without secrets, tokens or source paths>"}
 */
char *farside_resign(const char *config_json, farside_ask_fn ask, farside_progress_fn progress, void *ctx);

/* Frees a string returned by farside_resign. NULL is ignored. */
void farside_string_free(char *s);

/*
 * Connect from Anywhere (Rust source: Tunnel/src/lib.rs, part of the same library). Listens on 127.0.0.1 and passes each
 * connection on to the Mac over iroh. key: this phone's secret Ed25519 key; mac: the Mac's public one; 32 bytes each.
 * Returns the port, the same one until farside_tunnel_stop, or 0 when it can't start. Both block for up to about a second.
 */
uint16_t farside_tunnel_start(const uint8_t *key, const uint8_t *mac);
void farside_tunnel_stop(void);

#ifdef __cplusplus
}
#endif

#endif /* FARSIDE_RESIGN_H */
