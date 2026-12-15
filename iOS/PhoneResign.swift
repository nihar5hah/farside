import Network
import Security
import SwiftUI
import UniformTypeIdentifiers

/// Re-sign on iPhone: renews Farside's free Apple ID signing with no Mac.
/// LocalDevVPN (App Store) routes 10.7.0.1 to this iPhone's own install service, the RemotePairing file (made once on
/// a Mac with `Resign/`'s pairfile tool) lets Farside talk to it, and `Resign/` (Rust on isideload) signs in to the
/// Apple ID, gets a new 7-day profile, re-signs a copy of Farside (or a downloaded update) and installs it over this
/// one. iOS closes Farside during the install; its data stays.
@MainActor @Observable final class PhoneResign {
    static let shared = PhoneResign()

    struct Login { let appleID: String, password: String, remember: Bool }
    struct TwoFactor: Decodable {
        struct Number: Decodable, Identifiable { let id: Int; let number: String }
        let sms: Bool, unknown: Bool, numbers: [Number], selected: Int?
    }
    struct Cert: Decodable, Identifiable {
        let serial: String, name: String?, machine: String?, expires: String?
        var id: String { serial }
    }
    enum Ask { case signIn, code(TwoFactor), revoke([Cert]) }

    /// Live stage text while a run goes on; nil when idle.
    private(set) var stage: String?
    /// A plain reason after a failed run. The error alert clears it when it closes.
    var lastError: String?
    private(set) var hasPairingFile = FileManager.default.fileExists(atPath: PhoneResign.pairingFile.path)
    /// A question for the user: answer `.signIn` with `signIn(_:)`, the others with `answer(_:)`.
    private(set) var ask: Ask?
    /// The last run's outcome, or what this launch found after iOS closed Farside mid-install.
    private(set) var result: String?
    /// The last failure's error report (secrets and tokens removed by the re-signer), in memory only.
    private(set) var details: String?
    @ObservationIgnored private var reply: ((String?) -> Void)?
    @ObservationIgnored private var signInWait: CheckedContinuation<Login?, Never>?
    /// The password to remember, saved only once Apple accepts it and this copy's team is on it ("device" stage).
    @ObservationIgnored private var toSave: (appleID: String, password: String)?
    @ObservationIgnored private var updating = false
    @ObservationIgnored private var marked = false

    /// A run's work folder (the copy of Farside, or the unpacked update).
    private static let work = URL.temporaryDirectory.appending(path: "Resign", directoryHint: .isDirectory)
    nonisolated static let deviceIP = "10.7.0.1" // LocalDevVPN's default peer address
    private static let dir: URL = {
        let url = URL.applicationSupportDirectory.appending(path: "Resign", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var u = url, values = URLResourceValues()
        values.isExcludedFromBackup = true // holds the certificate's private key and the pairing file
        try? u.setResourceValues(values)
        return url
    }()
    private static var pairingFile: URL { dir.appending(path: "pairing.plist") }
    static var appleID: String? {
        get { UserDefaults.standard.string(forKey: "resign.appleID") }
        set { UserDefaults.standard.set(newValue, forKey: "resign.appleID") }
    }

    /// The provisioning profile Xcode embeds: its expiry, and its team for re-signing.
    private static let profile: [String: Any]? = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex)
        else { return nil }
        return try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any]
    }()
    private static var expires: Date? { profile?["ExpirationDate"] as? Date }
    private static var build: Int? { (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap { Int($0) } }

    /// iOS closes Farside during the install, so a run saves a marker first; the next launch compares.
    private init() {
        try? FileManager.default.removeItem(at: Self.work) // left when iOS closed Farside mid-install
        let defaults = UserDefaults.standard
        if let from = defaults.object(forKey: "resign.updateFrom") as? Int {
            result = (Self.build ?? 0) > from ? "Updated on this iPhone." : "The last update didn't finish. Try again."
        } else if let before = defaults.object(forKey: "resign.before") as? Date, let expires = Self.expires {
            result = expires > before ? "Re-signed on this iPhone." : "The last re-sign on this iPhone didn't finish. Try again."
        }
        defaults.removeObject(forKey: "resign.updateFrom")
        defaults.removeObject(forKey: "resign.before")
    }

    func importPairingFile(_ url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        // The RemotePairing kind (what Vanish and StikDebug use; it works through LocalDevVPN) or the older kind.
        let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        guard let plist, plist["private_key"] != nil || plist["HostID"] != nil else { throw ConnectionError("That file isn't a pairing file.") }
        try data.write(to: Self.pairingFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        hasPairingFile = true
    }

    /// Re-signs the installed Farside in place.
    func resign() async { await run(update: nil) }

    /// Re-signs and installs a downloaded update. The signer checks `ipa` against `sha256` and `size` again, and that
    /// it is this app with a larger build number; it deletes `ipa` once unpacked.
    func install(update ipa: URL, sha256: String, size: Int) async { await run(update: (ipa, sha256, size)) }

    func answer(_ text: String?) {
        guard let r = reply else { return } // a late dismissal of a question already answered
        reply = nil
        ask = nil
        r(text)
    }

    /// The Apple ID sheet's answer; nil cancels the run.
    func signIn(_ login: Login?) {
        guard let w = signInWait else { return }
        signInWait = nil
        ask = nil
        w.resume(returning: login)
    }

    private func run(update: (ipa: URL, sha256: String, size: Int)?) async {
        guard stage == nil else { return }
        stage = "Starting"
        lastError = nil
        details = nil
        result = nil
        marked = false
        updating = update != nil
        UIApplication.shared.isIdleTimerDisabled = true // Auto-Lock would suspend Farside and drop the connection
        let work = Self.work
        defer {
            stage = nil; toSave = nil; UIApplication.shared.isIdleTimerDisabled = false
            try? FileManager.default.removeItem(at: work)
        }
        do {
            guard !Self.simulator else { throw ConnectionError("Only on a real iPhone. The simulator can't re-sign or install Farside.") }
            guard hasPairingFile else { throw ConnectionError("Import your pairing file first.") }
            guard let team = (Self.profile?["TeamIdentifier"] as? [String])?.first else {
                throw ConnectionError("This copy of Farside has no provisioning profile to renew.")
            }
            // Before the password, so a missing LocalDevVPN asks for nothing (`connectVPN` checks the same).
            if Self.vpnLink == nil, await !Self.deviceReachable() { throw Self.noVPN }
            guard let login = await login() else { return } // the Apple ID sheet was cancelled
            Self.appleID = login.appleID
            if login.remember { toSave = (login.appleID, login.password) } else { Keychain.delete(login.appleID) }
            try? FileManager.default.removeItem(at: work)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let app = work.appending(path: "Farside.app")
            var config: [String: Any] = [
                "apple_id": login.appleID, "password": login.password, "team_id": team, "app_path": app.path,
                "state_dir": Self.dir.path, "pairing_file": Self.pairingFile.path, "device_ip": Self.deviceIP,
                "machine_name": "Farside iPhone",
            ]
            if let update {
                config.merge(["ipa_path": update.ipa.path, "expect_bundle_id": Bundle.main.bundleIdentifier ?? "",
                              "newer_than_build": Self.build ?? Int.max, "expect_sha256": update.sha256.lowercased(),
                              "expect_size": update.size]) { $1 }
            }
            try await connectVPN()
            if update == nil {
                stage = "Copying Farside"
                try FileManager.default.copyItem(at: Bundle.main.bundleURL, to: app)
            }
            let json = String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self)
            // Its own thread, not Swift's task pool: the signer blocks for minutes while it waits for 2FA.
            let out = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    cont.resume(returning: ResignBridge.run(json, ask: { kind, body in self.wait(kind, body) }, progress: { _, stage in
                        DispatchQueue.main.async { self.progress(stage) }
                    }))
                }
            }
            let done = try JSONDecoder().decode(Outcome.self, from: Data(out.utf8))
            if !done.ok, done.stage == "login", done.detail?.contains("-22406") == true { Keychain.delete(login.appleID) } // Apple rejected the saved password
            // Another Apple ID than the one that signed this copy: forget it, so the next try asks again.
            if !done.ok, done.stage == "session", done.detail?.contains("is not on this Apple ID") == true { Keychain.delete(login.appleID) }
            details = done.ok ? nil : done.detail
            guard done.ok else { throw ConnectionError(done.error ?? "Re-signing failed.") }
            // Installed and Farside still open: nothing for the next launch to compare.
            UserDefaults.standard.removeObject(forKey: "resign.updateFrom")
            UserDefaults.standard.removeObject(forKey: "resign.before")
            let expires = done.expires.flatMap { try? Date($0, strategy: .iso8601) }
            result = (update == nil ? "Re-signed on this iPhone." : "Updated on this iPhone.")
                + (expires.map { " New signing expires \($0.formatted(date: .abbreviated, time: .shortened))." } ?? "")
        } catch {
            UserDefaults.standard.removeObject(forKey: "resign.updateFrom")
            UserDefaults.standard.removeObject(forKey: "resign.before")
            lastError = error.localizedDescription
            result = lastError
        }
    }

    private static let simulator: Bool = {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }()

    /// The saved Apple ID and password, or the Apple ID sheet's answer.
    private func login() async -> Login? {
        if let id = Self.appleID, let password = Keychain.password(id) { return Login(appleID: id, password: password, remember: true) }
        stage = "Waiting for your Apple ID"
        return await withCheckedContinuation { cont in
            signInWait = cont
            ask = .signIn
        }
    }

    private struct Outcome: Decodable { let ok: Bool; let stage: String?; let error: String?; let detail: String?; let expires: String? }

    private static let stages = [
        "unpacking": "Unpacking the update", "anisette": "Connecting to an anisette server", "login": "Signing in to Apple",
        "session": "Opening your developer account", "device": "Checking this iPhone", "certificate": "Getting a certificate",
        "profiles": "Getting a new 7-day profile", "signing": "Re-signing Farside", "installing": "Installing. Farside closes and reopens.",
    ]

    private func progress(_ key: String) {
        guard stage != nil else { return } // a tick queued before the run ended
        stage = Self.stages[key] ?? stage
        if key == "device", let s = toSave { Keychain.save(s.password, for: s.appleID); toSave = nil } // Apple accepted it
        // iOS closes Farside during the install: remember the old build (update) or the old expiry (re-sign), once
        // per run, for the next launch to compare.
        if key == "installing", !marked {
            marked = true
            if updating { UserDefaults.standard.set(Self.build ?? 0, forKey: "resign.updateFrom") }
            else if let expires = Self.expires { UserDefaults.standard.set(expires, forKey: "resign.before") }
        }
    }

    /// Called on the re-signer's thread: shows the question and blocks that thread until the user answers.
    private nonisolated func wait(_ kind: String, _ body: String) -> String? {
        let done = DispatchSemaphore(value: 0)
        let answer = Answer()
        DispatchQueue.main.async {
            let data = Data(body.utf8)
            let ask: Ask? = switch kind {
            case "2fa": (try? JSONDecoder().decode(TwoFactor.self, from: data)).map(Ask.code)
            case "revoke": (try? JSONDecoder().decode([Cert].self, from: data)).map(Ask.revoke)
            default: nil
            }
            guard let ask else { done.signal(); return }
            self.reply = { answer.text = $0; done.signal() }
            self.ask = ask
        }
        done.wait()
        return answer.text
    }

    private nonisolated final class Answer: @unchecked Sendable { var text: String? }

    /// LocalDevVPN's link that switches the VPN on and comes back to Farside; nil when LocalDevVPN isn't installed.
    private static var vpnLink: URL? {
        URL(string: "localdevvpn://enable?scheme=farside").flatMap { UIApplication.shared.canOpenURL($0) ? $0 : nil }
    }
    private static let noVPN = ConnectionError("Install LocalDevVPN from the App Store, then try again.")

    /// Opens LocalDevVPN (it switches the VPN on and comes back) unless this iPhone is already reachable.
    private func connectVPN() async throws {
        if await Self.deviceReachable() { return }
        guard let open = Self.vpnLink else { throw Self.noVPN }
        stage = "Turning on LocalDevVPN"
        await UIApplication.shared.open(open)
        // The return trip only opens farside:// and doesn't say whether the VPN came up, so check the connection.
        let end = Date.now.addingTimeInterval(30)
        while Date.now < end {
            try await Task.sleep(for: .seconds(1))
            if await Self.deviceReachable() { return }
        }
        throw ConnectionError(await Self.onWiFi()
            ? "LocalDevVPN didn't connect. Open it, turn it on, and try again. If iOS asked about the local network, allow Farside in Settings > Privacy & Security > Local Network."
            : "LocalDevVPN didn't connect: it works only on Wi-Fi. Join a Wi-Fi network or another phone's hotspot, then try again.")
    }

    /// Whether this iPhone has Wi-Fi now.
    private nonisolated static func onWiFi() async -> Bool {
        await withCheckedContinuation { cont in
            let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
            let once = Once()
            monitor.pathUpdateHandler = { path in once.run { monitor.cancel(); cont.resume(returning: path.status == .satisfied) } }
            monitor.start(queue: .global())
        }
    }

    /// Whether this iPhone's install service answers at LocalDevVPN's address.
    private nonisolated static func deviceReachable() async -> Bool {
        await withCheckedContinuation { cont in
            let conn = NWConnection(host: NWEndpoint.Host(deviceIP), port: 62078, using: .tcp)
            let once = Once()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { conn.cancel(); cont.resume(returning: true) }
                case .failed, .waiting: once.run { conn.cancel(); cont.resume(returning: false) }
                default: break
                }
            }
            conn.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { once.run { conn.cancel(); cont.resume(returning: false) } }
        }
    }

    private nonisolated final class Once: @unchecked Sendable {
        private let lock = NSLock(); private var done = false
        func run(_ f: () -> Void) { lock.lock(); defer { lock.unlock() }; if !done { done = true; f() } }
    }
}

/// The Apple ID password, only when "Remember" is on: this device only, readable only while unlocked.
private enum Keychain {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "local.sidecar.chat.phone.appleid",
         kSecAttrAccount as String: account]
    }
    static func password(_ account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    static func save(_ password: String, for account: String) {
        delete(account)
        var q = query(account)
        q[kSecValueData as String] = Data(password.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
    static func delete(_ account: String) { SecItemDelete(query(account) as CFDictionary) }
}

/// Calls the Rust re-signer (`Resign/include/farside_resign.h`), linked on devices only. Blocking: run it off the
/// main thread.
private enum ResignBridge {
    final class Box: @unchecked Sendable {
        let ask: (String, String) -> String?
        let progress: (Double, String) -> Void
        init(ask: @escaping (String, String) -> String?, progress: @escaping (Double, String) -> Void) {
            self.ask = ask
            self.progress = progress
        }
    }

    static func run(_ config: String, ask: @escaping (String, String) -> String?, progress: @escaping (Double, String) -> Void) -> String {
        #if targetEnvironment(simulator)
        return #"{"ok":false,"error":"Only on a real iPhone."}"#
        #else
        let ctx = Unmanaged.passRetained(Box(ask: ask, progress: progress)).toOpaque()
        defer { Unmanaged<Box>.fromOpaque(ctx).release() }
        let out = config.withCString { cfg in
            farside_resign(cfg, { ctx, kind, json in
                let box = Unmanaged<Box>.fromOpaque(ctx!).takeUnretainedValue()
                // Rust frees the reply with free(); nil means stop.
                return box.ask(String(cString: kind!), String(cString: json!)).flatMap { strdup($0) }
            }, { ctx, fraction, stage in
                Unmanaged<Box>.fromOpaque(ctx!).takeUnretainedValue().progress(fraction, String(cString: stage!))
            }, ctx)
        }
        guard let out else { return #"{"ok":false,"error":"The re-signer returned nothing."}"# }
        defer { farside_string_free(out) }
        return String(cString: out)
        #endif
    }
}

/// A List section for re-signing on this iPhone: Re-sign on iPhone, the pairing file, and the questions a run asks
/// (Apple ID, 2FA code, which certificate to revoke). Updates (`PhoneResign.install`) ask through this section too,
/// so show it while one runs.
struct ResignSection: View {
    @State private var resign = PhoneResign.shared
    @State private var importing = false
    @State private var importError: String?
    @State private var appleID = PhoneResign.appleID ?? ""
    @State private var password = ""
    @State private var remember = true
    @State private var code = ""

    var body: some View {
        Section {
            if let stage = resign.stage {
                HStack(spacing: 12) {
                    ProgressView()
                    Text(stage).foregroundStyle(.secondary)
                }
            } else {
                Button {
                    if resign.hasPairingFile { Task { await resign.resign() } } else { importing = true }
                } label: { Label("Re-sign on iPhone", systemImage: "iphone") }
            }
            // Always shown, so it carries the presentations (on the Section they'd attach to every row).
            Button { importing = true } label: {
                Label(resign.hasPairingFile ? "Replace Pairing File" : "Import Pairing File", systemImage: "doc")
            }
            .disabled(resign.stage != nil)
            .fileImporter(isPresented: $importing, allowedContentTypes: [.propertyList, .xml, .data]) { picked in
                importError = nil
                do { try resign.importPairingFile(picked.get()) } catch { importError = error.localizedDescription }
            }
            // Closing a question any other way counts as Cancel, so the signer never waits forever.
            .sheet(isPresented: Binding(get: { if case .signIn = resign.ask { true } else { false } },
                                        set: { if !$0 { resign.signIn(nil) } })) { signIn }
            .alert("Verification Code", isPresented: Binding(get: { if case .code = resign.ask { true } else { false } },
                                                             set: { if !$0 { resign.answer(nil) } })) {
                if case .code(let f) = resign.ask {
                    if f.unknown {
                        Button("Send to My Devices") { resign.answer("devices") }
                    } else {
                        TextField("Code", text: $code).keyboardType(.numberPad).textContentType(.oneTimeCode)
                        Button("Verify") { resign.answer("code:\(code)"); code = "" }.disabled(code.isEmpty)
                    }
                    if let n = f.numbers.first(where: { $0.id != f.selected }) ?? f.numbers.first {
                        Button("Text \(n.number)") { resign.answer("sms:\(n.id)") }
                    }
                }
                Button("Cancel", role: .cancel) { resign.answer("abort"); code = "" }
            } message: {
                if case .code(let f) = resign.ask {
                    Text(f.unknown ? "That didn't work. Get a new code another way." : f.sms ? "Enter the code Apple texted you." : "Enter the code shown on your other Apple devices.")
                }
            }
            .confirmationDialog("Too Many Certificates", isPresented: Binding(get: { if case .revoke = resign.ask { true } else { false } },
                                                                             set: { if !$0 { resign.answer(nil) } }),
                                titleVisibility: .visible) {
                if case .revoke(let certs) = resign.ask {
                    ForEach(certs) { c in
                        Button("Revoke \(c.machine ?? c.name ?? "certificate")", role: .destructive) { resign.answer(#"["\#(c.serial)"]"#) }
                    }
                }
                Button("Cancel", role: .cancel) { resign.answer("[]") }
            } message: {
                Text("Your Apple ID has the most development certificates it can. Farside needs its own. Revoke one that nothing uses: apps signed with a revoked certificate stop opening until they're re-signed. Don't revoke your Mac's or another sideloading app's.")
            }
            // A failed run says so at once; Copy Details gives the error report (no password, Apple ID or tokens).
            .alert("Re-signing didn't finish", isPresented: Binding(get: { resign.lastError != nil }, set: { if !$0 { resign.lastError = nil } })) {
                if let d = resign.details {
                    Button("Copy Details") {
                        let info = Bundle.main.infoDictionary
                        UIPasteboard.general.string = "Farside \(info?["CFBundleShortVersionString"] as? String ?? "–") (\(info?["CFBundleVersion"] as? String ?? "–"))\n\(resign.lastError ?? "")\n\n\(d)"
                    }
                }
                Button("OK", role: .cancel) {}
            } message: {
                Text((resign.lastError ?? "") + (resign.details == nil ? "" : "\n\nDetails under Re-sign on iPhone show what happened."))
            }
            if let d = resign.details, resign.stage == nil {
                DisclosureGroup("Details") {
                    Text(d).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
            }
        } header: {
            Text("Re-sign on iPhone")
        } footer: {
            Text(resign.result ?? importError
                 ?? "Renews Farside for 7 more days without the Mac. It needs Wi-Fi, the LocalDevVPN app and a pairing file made once on a Mac. Farside closes and reopens; your data stays.")
        }
    }

    private var signIn: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Apple ID", text: $appleID).textContentType(.username).keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Password", text: $password).textContentType(.password)
                    Toggle("Remember on this iPhone", isOn: $remember)
                } footer: {
                    Text("Farside signs in to Apple like SideStore does, with device data from a community anisette server. The password stays on this iPhone.")
                }
            }
            .navigationTitle("Apple ID")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { password = ""; resign.signIn(nil) } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Continue") {
                        let login = PhoneResign.Login(appleID: appleID.trimmingCharacters(in: .whitespaces), password: password, remember: remember)
                        password = ""
                        resign.signIn(login)
                    }
                    .disabled(appleID.isEmpty || password.isEmpty)
                }
            }
        }
    }
}
