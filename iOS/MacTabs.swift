import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension UIPasteboard {
    static func copyLocally(_ text: String) {
        general.setItems([[UTType.utf8PlainText.identifier: text]],
                         options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(120)])
    }
}

struct MacTabs: View {
    private let api: API
    private let onUse: ((BrowserTab) -> Void)?   // nil: only to watch them
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var scale
    @State private var tabs: [BrowserTab]?
    @State private var query = ""
    @State private var loading = false
    @State private var error: String?
    @State private var copiedID: String?
    @State private var watched: BrowserTab?

    init(api: API, onUse: ((BrowserTab) -> Void)? = nil) { self.api = api; self.onUse = onUse }

    private let bg = Color.paper
    private let ink = Color.ink
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 10, style: .continuous) }
    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var filtered: [BrowserTab] {
        let ordered = (tabs ?? []).sorted { $0.active && !$1.active }
        return trimmed.isEmpty ? ordered : ordered.filter { $0.title.localizedCaseInsensitiveContains(trimmed) || ($0.url).localizedCaseInsensitiveContains(trimmed) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(onUse == nil ? "Tap a page to watch it live. While you watch, Aside answers that page’s “Are you sure?” pop-ups with OK."
                         : "Add a title and link as text. Shortened links omit the query and fragment and may open a different page.")
                        .font(.system(size: 14)).foregroundStyle(ink.opacity(0.56)).padding(.horizontal, 16).padding(.top, 8)
                    if let error, tabs != nil {
                        HStack(spacing: 10) {
                            Text(error).font(.system(size: 14)).foregroundStyle(ink).frame(maxWidth: .infinity, alignment: .leading)
                            Button("Retry") { Task { await load() } }
                                .font(.system(size: 14, weight: .medium))
                                .sheetGlassButton()
                                .disabled(loading)
                        }.padding(.horizontal, 12).padding(.vertical, 4).background(ink.opacity(0.06), in: shape)
                            .overlay(shape.stroke(ink.opacity(0.10), lineWidth: 1 / max(scale, 1))).padding(.horizontal, 12)
                    }
                    content
                }.padding(.bottom, 16)
            }
            .background(bg.ignoresSafeArea()).sheetPaperToolbar()
            .refreshable { await load() }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Filter tabs")
            .navigationTitle("Tabs").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("Refresh tabs").disabled(loading) }
            }
        }
        .tint(ink).task { if tabs == nil { await load() } }
        .fullScreenCover(item: $watched) { tab in
            LiveTabsViewer(live: LiveTabs([.init(id: tab.target ?? "", title: tab.title, url: tab.url, shortened: tab.shortened)]), running: true, api: api)
        }
        .task(id: copiedID) { guard copiedID != nil else { return }; try? await Task.sleep(for: .seconds(1.5)); if !Task.isCancelled { copiedID = nil } }
    }

    @ViewBuilder private var content: some View {
        if let tabs {
            if tabs.isEmpty { status("No Open Tabs", "Open a page in Aside on your Mac, then refresh.", "Refresh") }
            else if filtered.isEmpty { status("No Matching Tabs", "No tabs match “\(trimmed)”.", nil) }
            else {
                let visible = filtered
                LazyVStack(spacing: 0) { ForEach(visible) { tab in
                    if tab.id != visible.first?.id { Rectangle().fill(ink.opacity(0.10)).frame(height: 1 / max(scale, 1)).padding(.horizontal, 16) }
                    row(tab)
                } }.padding(.horizontal, 8)
            }
        } else if let error { status("Couldn’t Load Tabs", error, "Try Again") }
        else { VStack(spacing: 10) { ProgressView().tint(Color.activity); Text("Loading Mac tabs…").font(.system(size: 14)).foregroundStyle(ink.opacity(0.56)) }.frame(maxWidth: .infinity).padding(.top, 72) }
    }

    private func row(_ tab: BrowserTab) -> some View {
        let link = tab.url, style = RowPress(ink: ink, shape: shape)
        let urlText = link.replacingOccurrences(of: #"^https?://"#, with: "", options: [.regularExpression, .caseInsensitive])
        let raw = tab.title, title = raw.isEmpty ? (urlText.isEmpty ? "Untitled Tab" : urlText) : raw
        return HStack(spacing: 4) {
            Button {
                if let onUse { onUse(tab); dismiss() }
                else if tab.target != nil { watched = tab }
                else { error = "Update Farside on your Mac to watch tabs." }
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title).font(.system(size: 15, weight: tab.active ? .semibold : .medium)).foregroundStyle(ink).lineLimit(1)
                        if tab.active {
                            Text("Active").font(.system(size: 12, weight: .medium)).foregroundStyle(Color.ink).padding(.horizontal, 7).padding(.vertical, 2).background(Color.activity.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                    if tab.shortened == true {
                        Label("Shortened link", systemImage: "link").font(.caption).foregroundStyle(.secondary)
                    }
                    if !urlText.isEmpty { Text(urlText).font(.system(size: 14)).foregroundStyle(ink.opacity(0.56)).lineLimit(1) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 9).padding(.leading, 10).padding(.trailing, 4)
            }.buttonStyle(style).hoverEffect(.highlight)
            if onUse != nil, tab.target != nil {
                Button { watched = tab } label: {
                    Image(systemName: "play.rectangle").font(.system(size: 14, weight: .medium)).foregroundStyle(ink.opacity(0.56)).frame(width: 44, height: 44)
                }.buttonStyle(style).accessibilityLabel("Watch live")
            }
            Button { UIPasteboard.copyLocally(link); copiedID = tab.id } label: {
                Image(systemName: copiedID == tab.id ? "checkmark" : "doc.on.doc").font(.system(size: 14, weight: .medium))
                    .foregroundStyle(copiedID == tab.id ? Color.activity : ink.opacity(0.56)).frame(width: 44, height: 44)
            }.buttonStyle(style).padding(.trailing, 4).accessibilityLabel(copiedID == tab.id ? "Link copied" : "Copy link")
        }
        .background(tab.active ? Color.activity.opacity(0.08) : .clear, in: shape).padding(.vertical, 2)
        .contextMenu {
            if tab.target != nil { Button("Watch Live", systemImage: "play.rectangle") { watched = tab } }
            if let onUse { Button("Use in message", systemImage: "plus.bubble") { onUse(tab); dismiss() } }
            Button("Copy Link", systemImage: "doc.on.doc") { UIPasteboard.copyLocally(link); copiedID = tab.id }
        }
    }

    private func status(_ title: String, _ message: String, _ action: String?) -> some View {
        VStack(spacing: 8) {
            Text(title).font(.system(size: 16, weight: .semibold)).foregroundStyle(ink)
            Text(message).font(.system(size: 14)).foregroundStyle(ink.opacity(0.56)).multilineTextAlignment(.center)
            if let action {
                Button(action) { Task { await load() } }
                    .font(.system(size: 14, weight: .medium))
                    .sheetGlassButton()
                    .padding(.top, 4)
                    .disabled(loading)
            }
        }.frame(maxWidth: .infinity).padding(.horizontal, 28).padding(.top, 64)
    }

    @MainActor private func load() async {
        guard !loading else { return }
        loading = true; if tabs == nil { error = nil }; defer { loading = false }
        do {
            tabs = try await api.tabs().compactMap { tab in
                guard let link = sanitizedLink(tab.url) else { return nil }
                let title = clean(tab.title)
                return BrowserTab(id: tab.id, title: title.isEmpty ? link : title, url: link, active: tab.active,
                                  shortened: tab.shortened == true || tab.url.contains("?") || tab.url.contains("#"), target: tab.target)
            }
            error = nil
        }
        catch let err where err is CancellationError || (err as? URLError)?.code == .cancelled {}
        catch { self.error = error.localizedDescription }
    }

    private func clean(_ s: String) -> String { String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }).trimmingCharacters(in: .whitespacesAndNewlines) }
    private func sanitizedLink(_ raw: String) -> String? {
        guard var c = URLComponents(string: clean(raw)), let s = c.scheme?.lowercased(), s == "http" || s == "https", let h = c.host, !h.isEmpty else { return nil }
        c.scheme = s; c.user = nil; c.password = nil; c.query = nil; c.fragment = nil; return c.string
    }
}

private struct RowPress: ButtonStyle {
    let ink: Color; let shape: RoundedRectangle
    func makeBody(configuration: Configuration) -> some View { configuration.label.background(ink.opacity(configuration.isPressed ? 0.06 : 0), in: shape).contentShape(shape) }
}
