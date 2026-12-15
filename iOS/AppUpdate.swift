import CryptoKit
import Foundation
import Observation
import Security

/// Update on iPhone: finds a newer Farside build in this phone's folder of the private Storage bucket
/// "updates" on Farside's own Supabase project, downloads it over any internet connection, checks it, and hands it to
/// `PhoneResign`, which re-signs and installs it (data stays).
/// The folder holds update.json: {"payload": base64 manifest JSON, "signature": base64 Ed25519 over those bytes}, signed
/// on the Mac by node Mac/release.mjs, and the IPA it names. Nothing from the network counts until that signature checks
/// out with `publicKey`.
/// The phone never has a password: the paired Mac hands it a session (the bridge's cloudSession action) the first time it
/// answers, without a tap. The phone keeps it in its Keychain and refreshes the access token itself, so updates work
/// anywhere, like Tally's.
@MainActor @Observable final class AppUpdate {
    static let shared = AppUpdate()

    /// What update.json describes, signed on the Mac. `file` is the IPA's name in the same folder.
    struct Manifest: Decodable, Equatable, Sendable {
        let build: Int, version: String, file: String, sha256: String, size: Int, bundleId: String, minOS: String, notes: String
    }

    /// The public half of the Mac's update-signing key (Ed25519). The private half stays in the Mac's login Keychain.
    nonisolated static let publicKey = try! Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: "g52BOjNbbqP6oNC40P81WCg1jK4M+DigADfflhLpC3E=")!)
    nonisolated static let maxSize = 52_428_800 // bytes: the bucket's file limit

    /// The newer build that the last check found.
    var available: Manifest?
    /// A check or a download runs.
    var checking = false
    /// A plain message from the last check or download, "Farside is up to date." included.
    var error: String?
    /// This phone has a session from the Mac (`connect(api:)`).
    var hasSession = SessionStore.load() != nil
    /// The download, 0...1, while one runs.
    var progress: Double?

    private init() {}

    /// Disconnect: this phone stops reading the Mac's update folder until it pairs again.
    func forget() {
        SessionStore.clear()
        hasSession = false
        available = nil
    }

    /// When the last automatic check ran: like Tally, at most one an hour.
    private var checkedAt = Date.distantPast

    /// What Farside does by itself, so updating never needs a trip to the Mac: whenever the Mac answers, it picks up the
    /// update session if it has none; then, at most once an hour (or now with `force`), it checks for a newer build.
    func refresh(api: API?, force: Bool = false) async {
        if !hasSession, let api { await connect(api: api, quiet: true) }
        guard hasSession, force || checkedAt < .now - 3600 else { return }
        checkedAt = .now
        await check()
    }

    /// Asks the paired Mac for a session, only while this phone has none. `quiet`: a background try that keeps any
    /// failure to itself (the Mac may be away, or not set up for updates).
    func connect(api: API, quiet: Bool = false) async {
        guard !hasSession, !checking else { return }
        checking = true // the button shows Checking… and can't be tapped again while the Mac answers
        defer { checking = false }
        do {
            let s = try await api.cloudSession()
            guard let url = URL(string: s.url), url.scheme == "https", url.host?.isEmpty == false, url.user == nil,
                  s.folder.range(of: "^[0-9a-f-]{36}$", options: .regularExpression) != nil,
                  !s.accessToken.isEmpty, !s.refreshToken.isEmpty else { throw ConnectionError("The Mac sent an unusable update session.") }
            try SessionStore.save(s)
            hasSession = true
            error = nil
        } catch { if !quiet { self.error = error.localizedDescription } }
    }

    /// Fetches update.json and sets `available` to the newer build it offers, or `error` to a plain message.
    func check() async {
        guard !checking else { return }
        checking = true
        error = nil
        defer { checking = false }
        do {
            let installed = Self.installed
            guard let build = installed.build else { throw ConnectionError("This build has no build number to compare.") }
            let (bytes, response) = try await URLSession.shared.bytes(for: try await request("update.json"))
            try Self.accept(response, also: [400, 404]) // https first; Storage's 400 and 404 are read below
            var data = Data()
            for try await byte in bytes { data.append(byte); if data.count > 65_536 { break } } // past the cap is damaged anyway
            if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
                // Storage answers 400 for most errors and names the real one in the body: "not_found" for a missing
                // object (or one this user can't read).
                struct StorageError: Decodable { let error: String? }
                let name = status == 404 ? "not_found" : (try? JSONDecoder().decode(StorageError.self, from: data))?.error?
                    .split(whereSeparator: \.isWhitespace).joined(separator: " ")
                if name == "not_found" { throw ConnectionError("No update is published yet.") }
                throw ConnectionError("The update server answered with error \(status)\(name.map { $0.isEmpty ? "" : " (\($0.prefix(60)))" } ?? ""). Try again later.")
            }
            available = try Self.manifest(data, bundleID: installed.id, build: build)
        } catch {
            available = nil
            self.error = error.localizedDescription
        }
    }

    /// Downloads `available`, checks its size and SHA-256 against the signed manifest, then hands it to `PhoneResign`.
    func installAvailable() async {
        guard let m = available, !checking, let file = await download(m) else { return }
        await PhoneResign.shared.install(update: file, sha256: m.sha256, size: m.size)
    }

    private func download(_ m: Manifest) async -> URL? {
        checking = true
        error = nil
        progress = 0
        defer { checking = false; progress = nil }
        let file = URL.temporaryDirectory.appending(path: m.file) // a plain name: `manifest` checked it
        do {
            try await Self.download(m, try await request(m.file), to: file) { p in Task { @MainActor in AppUpdate.shared.progress = p } }
            try await Self.verify(file, m)
            return file
        } catch {
            try? FileManager.default.removeItem(at: file)
            self.error = error.localizedDescription
            return nil
        }
    }

    /// A GET for a file in this phone's update folder, with a fresh access token.
    private func request(_ file: String) async throws -> URLRequest {
        let s = try await session()
        guard let url = URL(string: "\(s.url)/storage/v1/object/authenticated/updates/\(s.folder)/\(file)") else {
            throw ConnectionError("The update session is damaged.")
        }
        var r = URLRequest(url: url)
        r.setValue("Bearer " + s.accessToken, forHTTPHeaderField: "Authorization")
        r.setValue(s.anonKey, forHTTPHeaderField: "apikey")
        r.cachePolicy = .reloadIgnoringLocalCacheData // Storage may send a max-age; always ask it again
        return r
    }

    /// The stored session, its access token refreshed when it ends within a minute. Supabase replaces the refresh token
    /// on each refresh, so the new one is saved at once.
    /// ponytail: refreshes by the stored end time only; a 401 from Storage (a phone clock far off) shows as an error.
    private func session() async throws -> CloudSession {
        guard var s = SessionStore.load() else { hasSession = false; throw Self.noSession }
        guard Double(s.expiresAt) - 60 < Date.now.timeIntervalSince1970 else { return s }
        guard let url = URL(string: "\(s.url)/auth/v1/token?grant_type=refresh_token") else { throw ConnectionError("The update session is damaged.") }
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.setValue(s.anonKey, forHTTPHeaderField: "apikey")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONEncoder().encode(["refresh_token": s.refreshToken])
        let (data, response) = try await URLSession.shared.data(for: r)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 400 || status == 401 { // the refresh token was used, revoked, or its user removed
            SessionStore.clear()
            hasSession = false
            throw Self.noSession
        }
        struct Reply: Decodable { let access_token: String, refresh_token: String, expires_at: Int }
        guard status == 200, let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            throw ConnectionError("The update server answered with error \(status). Try again later.")
        }
        s.accessToken = reply.access_token
        s.refreshToken = reply.refresh_token
        s.expiresAt = reply.expires_at
        try SessionStore.save(s)
        return s
    }
    private static let noSession = ConnectionError("Open Farside on your Mac’s network once (Wi-Fi or Tailscale) to turn on updates.")

    /// This app: its bundle ID, its build (CFBundleVersion, one integer: the build's UTC time) and its version.
    nonisolated static var installed: (id: String, build: Int?, version: String) {
        let info = Bundle.main.infoDictionary ?? [:]
        return (Bundle.main.bundleIdentifier ?? "", (info["CFBundleVersion"] as? String).flatMap { Int($0) },
                info["CFBundleShortVersionString"] as? String ?? "–")
    }

    /// Opens update.json: the signature first, then the manifest against this app (bundle ID, a larger build, iOS).
    /// ponytail: whoever serves the folder could replay an older signed manifest that is still newer than this build;
    /// fine for a personal app, add an expiry to the manifest if that ever matters.
    nonisolated static func manifest(_ envelope: Data, key: Curve25519.Signing.PublicKey = publicKey, bundleID: String, build: Int,
                                     os: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) throws -> Manifest {
        struct Envelope: Decodable { let payload: String, signature: String }
        let damaged = ConnectionError("The update file is damaged.")
        guard envelope.count <= 65_536, let e = try? JSONDecoder().decode(Envelope.self, from: envelope),
              let payload = Data(base64Encoded: e.payload), let signature = Data(base64Encoded: e.signature) else { throw damaged }
        guard key.isValidSignature(signature, for: payload) else { throw ConnectionError("The update isn't signed with Farside's key, so Farside ignores it.") }
        // Signed by the Mac from here on, but still checked against this app.
        guard let m = try? JSONDecoder().decode(Manifest.self, from: payload) else { throw damaged }
        let parts = m.minOS.split(separator: ".", omittingEmptySubsequences: false), minOS = parts.compactMap { Int($0) }
        guard m.sha256.count == 64, m.sha256.allSatisfy({ "0123456789abcdef".contains($0) }), !minOS.isEmpty, minOS.count == parts.count
        else { throw damaged }
        // A plain name in the same folder: [A-Za-z0-9._-]+, so no slash, and not "." or "..".
        guard !m.file.isEmpty, m.file.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) || "._-".contains($0) }), m.file != ".", m.file != ".."
        else { throw damaged }
        guard m.size > 0, m.size < maxSize else { throw ConnectionError("The update is too big (50 MB at most).") }
        guard m.bundleId == bundleID else { throw ConnectionError("The update is for another app (\(m.bundleId)).") }
        guard m.build > build else { throw ConnectionError("Farside is up to date.") }
        guard ![os.majorVersion, os.minorVersion, os.patchVersion].lexicographicallyPrecedes(minOS) else {
            throw ConnectionError("Farside \(m.version) needs iOS \(m.minOS) or later. Update iOS first.")
        }
        return m
    }

    /// Downloads the IPA to `file` (replacing it) and reports 0...1 as it goes. Check it with `verify` before use.
    private nonisolated static func download(_ m: Manifest, _ request: URLRequest, to file: URL,
                                             progress: @escaping @Sendable (Double) -> Void) async throws {
        var r = request
        r.setValue("identity", forHTTPHeaderField: "Accept-Encoding") // a compressed reply could unpack past the signed size
        let watch = Watch(size: Int64(m.size), report: progress)
        let temp: URL, response: URLResponse
        do { (temp, response) = try await URLSession.shared.download(for: r, delegate: watch) }
        catch { throw ConnectionError(watch.tooBig ? "The download is bigger than the update says. Try again." : "The download stopped: \(error.localizedDescription) Try again.") }
        defer { try? FileManager.default.removeItem(at: temp) }
        try accept(response)
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: temp, to: file)
    }

    /// A reply the update channel takes: 200 (or a status in `also`, for the caller to read) over https, after any redirect.
    private nonisolated static func accept(_ response: URLResponse, also: Set<Int> = []) throws {
        guard response.url?.scheme?.lowercased() == "https" else { throw ConnectionError("The update server's reply didn't come over https.") }
        if let http = response as? HTTPURLResponse, http.statusCode != 200, !also.contains(http.statusCode) {
            throw ConnectionError("The update server answered with error \(http.statusCode). Try again later.")
        }
    }

    /// Checks the downloaded IPA against the signed manifest: its exact size, then its SHA-256, read 1 MB at a time.
    /// Nonisolated and async, so the hashing runs off the main thread.
    nonisolated static func verify(_ file: URL, _ m: Manifest) async throws {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? -1
        guard size == m.size else { throw ConnectionError("The download is the wrong size. Try again.") }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var sha = SHA256()
        while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 1 << 20) }), !chunk.isEmpty { sha.update(data: chunk) }
        guard sha.finalize().map({ String(format: "%02x", $0) }).joined() == m.sha256 else {
            throw ConnectionError("The download doesn't match the signed update. Try again.")
        }
    }
}

/// The Mac's cloudSession reply in this phone's Keychain: this device only, readable while unlocked.
private enum SessionStore {
    static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.sidecar.chat.phone.cloud",
         kSecAttrAccount as String: "session"]
    }
    static func load() -> CloudSession? {
        var item: CFTypeRef?
        var q = query
        q[kSecReturnData as String] = true
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(CloudSession.self, from: data)
    }
    static func clear() { SecItemDelete(query as CFDictionary) }
    static func save(_ s: CloudSession) throws {
        var q = query
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        q[kSecValueData as String] = try JSONEncoder().encode(s)
        clear()
        guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw ConnectionError("Couldn’t save update access on this iPhone.") }
    }
}

/// Reports the download by whole percent, and stops one that runs past the signed size. The async download never calls
/// the delegate's progress methods, so this watches the task's byte count, on URLSession's thread: hence the lock.
private final class Watch: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let size: Int64, report: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var percent = -1, big = false, seen: NSKeyValueObservation?
    var tooBig: Bool { lock.withLock { big } }
    init(size: Int64, report: @escaping @Sendable (Double) -> Void) { self.size = size; self.report = report }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let seen = task.observe(\.countOfBytesReceived) { [weak self] task, _ in
            guard let self else { return }
            let got = task.countOfBytesReceived, p = Int(got * 100 / max(size, 1))
            let step: Int? = lock.withLock {
                if got > self.size { self.big = true; return nil }
                if p == self.percent { return nil }
                self.percent = p
                return p
            }
            if got > size { task.cancel() } else if let step { report(Double(step) / 100) }
        }
        lock.withLock { self.seen = seen }
    }
}
