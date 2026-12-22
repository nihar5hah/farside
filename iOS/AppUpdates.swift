import SwiftUI

// When this install stops opening. A free Apple ID signs for 7 days; the Mac renews it (Mac/refresh.mjs).
enum Signing {
    static let expires: Date? = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound],
                                                                     format: nil) as? [String: Any]
        else { return nil }
        return plist["ExpirationDate"] as? Date
    }()
    static var endingSoon: Bool { expires.map { $0.timeIntervalSinceNow < 2 * 86400 } ?? false }
}

struct AppUpdates: View {
    let api: API
    @Environment(\.dismiss) private var dismiss
    @State private var status: AppStatus?
    @State private var error: String?
    @State private var asked = false
    @State private var before: String?   // lastTry when Update was tapped
    @State private var askedAt = Date.distantPast
    @State private var cloud = AppUpdate.shared
    @State private var resigner = PhoneResign.shared

    private var expires: Date? { Signing.expires ?? status?.expires.flatMap(Self.date) }
    private var running: Bool { status?.running == true || asked }

    var body: some View {
        NavigationStack {
            List {
                // The 1.0 identity: Signature over Afterglow, as a compact dark card that reads the same in both modes.
                Section {
                    Horizon(height: 176, fades: true)
                        .clipShape(.rect(cornerRadius: 24, style: .continuous))
                        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                }
                RemoteSection(api: api)
                // Needs the owner's own update channel (Mac/release.mjs --setup). Without one, updates come from the Mac.
                if cloud.hasSession || cloud.error != nil {
                    // The flow that needs no Mac: the phone downloads the update the Mac published, re-signs it with
                    // your Apple ID and installs it, anywhere with internet. Shown even when the Mac can't be reached.
                    Section {
                        LabeledContent("Installed", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "–")
                        if let m = cloud.available {
                            LabeledContent("Available") { Text("\(m.version) · \(m.notes)").multilineTextAlignment(.trailing) }
                            Button { Task { await cloud.installAvailable() } } label: {
                                HStack(spacing: 10) {
                                    if cloud.progress != nil || resigner.stage != nil { ProgressView() }
                                    Text(resigner.stage ?? (cloud.progress.map { "Downloading \(Int($0 * 100))%" } ?? "Update on iPhone"))
                                }.frame(maxWidth: .infinity, minHeight: 30)
                            }
                            .disabled(cloud.progress != nil || resigner.stage != nil)
                        } else {
                            // Without a session, connect's own error (for example "run --setup") is the one to show.
                            Button { Task { await cloud.connect(api: api); if cloud.hasSession { await cloud.check() } } } label: {
                                HStack(spacing: 10) {
                                    if cloud.checking { ProgressView() }
                                    Text(cloud.checking ? "Checking…" : "Check for Update")
                                }.frame(maxWidth: .infinity, minHeight: 30)
                            }
                            .disabled(cloud.checking)
                        }
                        if let e = cloud.error { Text(e).font(.footnote).foregroundStyle(.secondary) }
                    } header: { Text("Update on iPhone") } footer: {
                        Text("Works anywhere with internet: Farside downloads each published update, then re-signs and installs it itself with your Apple ID and LocalDevVPN. It checks when you open it, at most once an hour. Needs Re-sign on iPhone (below) set up once.")
                    }
                }
                Section {
                    if let expires {
                        LabeledContent("Opens until", value: expires.formatted(date: .abbreviated, time: .shortened))
                    }
                    if let status {
                        LabeledContent("Auto-renew", value: status.autoRenew ? "On" : "Off")
                        if status.autoRenew, let at = status.renewsAt.flatMap(Self.date) {
                            LabeledContent("Next renewal", value: at.formatted(.relative(presentation: .named)))
                        }
                    }
                } header: { Text("Signing") } footer: {
                    Text(status?.autoRenew == false
                         ? "Run AutoRenew.command in the Farside folder on your Mac. It renews Farside before the 7-day signing ends."
                         : "Your Mac renews Farside over Wi-Fi while it is awake and the iPhone is on the same network.")
                }
                // Only without Update on iPhone: the Mac knows just the version it installed itself.
                if !cloud.hasSession, let status {
                    Section("Version") {
                        if let installed = status.installed {
                            LabeledContent("Installed") { Text("\(installed.subject) · \(Text(installed.commit).monospaced())").multilineTextAlignment(.trailing) }
                        }
                        if status.behind > 0, let latest = status.latest {
                            LabeledContent(status.behind == 1 ? "1 update on the Mac" : "\(status.behind) updates on the Mac") {
                                Text("\(latest.subject) · \(Text(latest.commit).monospaced())").multilineTextAlignment(.trailing)
                            }
                        } else if status.latest != nil {
                            Text("Farside is up to date.").foregroundStyle(.secondary)
                        }
                    }
                    Section {
                        Button {
                            Task { await update() }
                        } label: {
                            HStack(spacing: 10) {
                                if running { ProgressView() }
                                Text(running ? "Updating on the Mac…" : status.behind > 0 ? "Update from Mac" : "Renew from Mac")
                            }
                            .font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 30)
                        }
                        .glassAction().controlSize(.large).tint(.signal)
                        .disabled(running || !status.autoRenew)
                        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                    } footer: {
                        if running {
                            Text("The Mac builds and installs Farside. In a few minutes the app closes; open it again for the new version. Keep this iPhone unlocked and on the Mac’s Wi-Fi.")
                        } else if let result = status.result, result != "ok", result != "running" {
                            Text(result)
                        }
                    }
                }
                if let error { Section { Text(error).foregroundStyle(.secondary) } }
                if status == nil && error == nil { Section { HStack { Spacer(); ProgressView(); Spacer() } } }
                ResignSection()
            }
            .refreshable { await load() }
            .navigationTitle("Farside App").navigationBarTitleDisplayMode(.inline)
            // Closing mid re-sign would strand it waiting on a 2FA or revoke prompt this screen shows.
            .toolbar { Button("Done") { dismiss() }.disabled(resigner.stage != nil || cloud.progress != nil) }
            .interactiveDismissDisabled(resigner.stage != nil || cloud.progress != nil)
        }
        .tint(Color.ink)
        .task { await cloud.refresh(api: api, force: true) }
        .task { await load() }
        .task(id: running) {
            // Follow a running update. The app is replaced at the end, so this loop just stops with it.
            while running {
                do { try await Task.sleep(for: .seconds(8)) } catch { return } // sheet closed
                await load()
                // The agent marks itself running within seconds; a quick skip or failure changes the result.
                // If neither shows within 2 minutes, the agent never started: stop waiting and show the state.
                if status?.running == true || status?.lastTry != before || askedAt.timeIntervalSinceNow < -120 { asked = false }
            }
        }
    }

    @MainActor private func load() async {
        do { status = try await api.appStatus(); error = nil }
        catch let err where err is CancellationError || (err as? URLError)?.code == .cancelled {}
        catch { self.error = error.localizedDescription }
    }

    @MainActor private func update() async {
        // Disable the button before the request, so a second tap can't send a second update.
        before = status?.lastTry; askedAt = .now; asked = true; error = nil
        do { try await api.updateApp() } catch { asked = false; self.error = error.localizedDescription }
    }

    private static func date(_ s: String) -> Date? {
        (try? Date(s, strategy: .iso8601.time(includingFractionalSeconds: true))) ?? (try? Date(s, strategy: .iso8601))
    }
}

private extension View {
    // System Liquid Glass on iOS 26; the matching prominent capsule on iOS 18.
    @ViewBuilder func glassAction() -> some View {
        if #available(iOS 26, *) { buttonStyle(.glassProminent) }
        else { buttonStyle(.borderedProminent).buttonBorderShape(.capsule) }
    }
}
