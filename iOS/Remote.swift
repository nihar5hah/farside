import SwiftUI
import CryptoKit

/// Connect from Anywhere: lets this iPhone reach the Mac's helper over iroh (Tunnel/src/lib.rs), with no VPN. This phone and
/// the Mac each hold a key made when you turn it on, and exchange the public halves over the connection they already trust.
enum Remote {
    private struct Keys: Codable { let phone, mac: Data }   // this phone's secret key, the Mac's public key
    private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "local.sidecar.chat.phone", kSecAttrAccount as String: "anywhere"]
    // Starting and stopping block for a moment, so they run here, one at a time.
    private static let queue = DispatchQueue(label: "farside.tunnel")

    private static func keys() -> Keys? {
        var item: CFTypeRef?
        guard SecItemCopyMatching(query.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(Keys.self, from: data)
    }
    static var isOn: Bool { keys() != nil }

    static func turnOn(_ api: API) async throws {
        let key = Curve25519.Signing.PrivateKey()
        let hex = try await api.remote(key.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()) ?? ""
        let mac = Data(stride(from: 0, to: hex.count, by: 2).compactMap { UInt8(hex.dropFirst($0).prefix(2), radix: 16) })
        guard mac.count == 32 else { throw ConnectionError("Unexpected response. Check that both Farside versions match.") }
        forget()
        guard SecItemAdd(query.merging([kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                        kSecValueData as String: try JSONEncoder().encode(Keys(phone: key.rawRepresentation, mac: mac))]) { $1 }
                         as CFDictionary, nil) == errSecSuccess else { throw ConnectionError("Couldn’t save the key on this iPhone. Try again.") }
        guard await Tunnel.port?() != nil else { // find out now, not when you're away
            try? await turnOff(api)
            forget()
            throw ConnectionError("This app was built without Rust. Install Rust on the Mac (see the README), then update Farside.")
        }
    }

    static func turnOff(_ api: API) async throws {
        _ = try await api.remote(nil)
        forget()
    }

    /// Also when you disconnect or pair again: the key belongs to one pairing.
    static func forget() {
        SecItemDelete(query as CFDictionary)
        queue.async { stop() }
    }

    /// At launch. The tunnel itself starts only when the Mac doesn't answer directly.
    static func prepare() {
        Tunnel.port = { await withCheckedContinuation { done in queue.async { done.resume(returning: start()) } } }
        Tunnel.restart = { stuck in await withCheckedContinuation { done in queue.async { if stuck == running { stop() }; done.resume() } } }
    }

    // iOS can close the app's sockets while it is suspended: start clean after more than a glance at another app.
    @MainActor private static var left: Date?
    @MainActor static func phase(_ phase: ScenePhase) {
        if phase == .background { left = .now }
        if phase == .active, let away = left {
            left = nil
            if away.timeIntervalSinceNow < -5, Tunnel.sending.withLock({ $0 }) == 0 { queue.async { stop() } }
        }
    }

    nonisolated(unsafe) private static var running: Int?   // its port. Only on the queue.
    #if !targetEnvironment(simulator) || TUNNEL
    private static func start() -> Int? {
        guard let keys = keys() else { return nil }
        let port = keys.phone.withUnsafeBytes { phone in keys.mac.withUnsafeBytes { mac in
            farside_tunnel_start(phone.bindMemory(to: UInt8.self).baseAddress, mac.bindMemory(to: UInt8.self).baseAddress)
        } }
        running = port == 0 ? nil : Int(port)
        return running
    }
    private static func stop() { farside_tunnel_stop(); running = nil }
    #else // The Rust library is linked on devices only (README: how to try this in a simulator).
    private static func start() -> Int? { nil }
    private static func stop() {}
    #endif
}

struct RemoteSection: View {
    let api: API
    @State private var on = Remote.isOn
    @State private var working = false
    @State private var error: String?

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { on }, set: change)) {
                HStack(spacing: 10) {
                    Text("Connect from Anywhere")
                    if working { ProgressView() }
                }
            }
            .tint(.signal).disabled(working)
            if let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
        } header: { Text("Away from home") } footer: {
            Text("Use Farside on mobile data or any Wi-Fi, with no VPN. Turn it on while you’re on your Mac’s network. If your phone can’t connect directly, it goes through iroh’s free relay, which is slower. The relay sees your IP addresses and when you connect, never your chats.")
        }
    }

    private func change(_ value: Bool) {
        (on, working, error) = (value, true, nil)
        Task {
            do { try await value ? Remote.turnOn(api) : Remote.turnOff(api) } catch { self.error = error.localizedDescription }
            (on, working) = (Remote.isOn, false)
        }
    }
}
