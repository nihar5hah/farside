import SwiftUI

// Live view: the web pages a running session has open. Aside can't stream a tab, so the Mac takes a picture each time a
// step ends. One request waits there for the next picture, so nothing polls.
@MainActor @Observable final class LiveTabs {
    struct Picture { let image: UIImage; let date: Date }
    private(set) var tabs: [LiveTabsReply.Tab] = []
    private(set) var pictures: [String: Picture] = [:]
    private var shown: String?
    var pinned: String?   // nil follows the tab Aside is using

    // A new run starts empty, not with the last run's pages.
    func clear() { (tabs, pictures, pinned) = ([], [:], nil) }

    var tab: LiveTabsReply.Tab? { tabs.first { $0.id == pinned ?? shown } ?? tabs.first }

    func watch(_ api: API, chatID: String) async {
        var after: String?, failures = 0.0
        while !Task.isCancelled {
            do {
                let view = try await api.tabView(chatID, tab: pinned, after: after)
                let image = await Task.detached { view.image.flatMap { try? PhotoCodec.decode($0, edge: 1600) } }.value
                guard !Task.isCancelled else { return }
                (after, failures) = (view.step, 0)
                // The tabs close as the session ends: keep the last picture.
                if !view.tabs.isEmpty { (tabs, shown) = (view.tabs, view.shown) }
                if let pinned, !tabs.contains(where: { $0.id == pinned }) { self.pinned = nil }
                if let image, let id = view.shown {
                    pictures[id] = Picture(image: image, date: .now)
                    // About 7 MB each.
                    if pictures.count > 6, let oldest = pictures.min(by: { $0.value.date < $1.value.date }) { pictures[oldest.key] = nil }
                }
            } catch { failures += 1 }
            try? await Task.sleep(for: .seconds(failures == 0 ? 1 : min(30, pow(2, failures + 1))))
        }
    }
}

struct LiveTabsWatch: ViewModifier {
    let live: LiveTabs
    @Binding var open: Bool
    let active, running: Bool
    let api: API
    let chatID: String

    func body(content: Content) -> some View {
        content
            .fullScreenCover(isPresented: $open) { LiveTabsViewer(live: live, running: running) }
            .onChange(of: running) { if running { live.clear() } }
            .task(id: "\(active)-\(live.pinned ?? "")") { if active { await live.watch(api, chatID: chatID) } }
    }
}

extension LiveTabsReply.Tab {
    var link: URL? { URL(string: url).flatMap { ["https", "http"].contains($0.scheme) ? $0 : nil } }
    var host: String { link?.host()?.replacing(/^www\./, with: "") ?? "" }
}

struct LiveTabsCard: View {
    let live: LiveTabs
    let open: () -> Void

    var body: some View {
        if let tab = live.tab {
            Button(action: open) {
                Color.ink.opacity(0.06).aspectRatio(1.6, contentMode: .fit)
                    .overlay(alignment: .top) { LivePicture(image: live.pictures[tab.id]?.image) }
                    .clipShape(.rect(cornerRadius: 20))
                    .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(Color.ink.opacity(0.12), lineWidth: 0.5) }
                    .overlay(alignment: .bottom) {
                        HStack(spacing: 8) {
                            Image(systemName: "globe")
                            Text(tab.title).fontWeight(.medium).lineLimit(1)
                            Spacer(minLength: 0)
                            if live.tabs.count > 1 { Text("\(live.tabs.count) tabs").foregroundStyle(.secondary).fixedSize() }
                        }
                        .font(.footnote).foregroundStyle(Color.ink)
                        .padding(.horizontal, 12).padding(.vertical, 8) // not glass: its text can vanish over a page
                        .background(Color.paper.opacity(0.92), in: Capsule())
                        .padding(8)
                    }
                    .contentShape(.rect(cornerRadius: 20))
            }
            .buttonStyle(.plain)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1) // the words share the picture's fixed space
            .accessibilityLabel("Live view, \(tab.title), \(live.tabs.count) \(live.tabs.count == 1 ? "tab" : "tabs")")
        }
    }
}

private struct LivePicture: View {
    let image: UIImage?
    var body: some View {
        if let image { Image(uiImage: image).resizable().scaledToFill() }
        else {
            Text("The picture arrives when this step ends.").font(.footnote).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).padding(24)
        }
    }
}

struct LiveTabsViewer: View {
    let live: LiveTabs
    let running: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        let tab = live.tab, picture = tab.flatMap { live.pictures[$0.id] }
        NavigationStack {
            Group {
                if let picture { ZoomableImage(image: picture.image, label: "Picture of \(tab?.title ?? "the page")").id(tab?.id) }
                else { LivePicture(image: nil).opacity(running ? 1 : 0).frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            .background(Color.paper.ignoresSafeArea())
            .floatingBar {
                VStack(spacing: 10) {
                    Group {
                        if let picture {
                            Text(running ? "Updated \(Text(picture.date, style: .relative)) ago. Refreshes after each step."
                                 : "The session finished. This is the last picture.")
                        } else if !running { Text("The session finished.") }
                    }
                    .font(.footnote).monospacedDigit().foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .padding(.horizontal, 14).padding(.vertical, 8).background(Color.paper.opacity(0.92), in: Capsule()).padding(.horizontal, 14)
                    if running && live.tabs.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                chip("Follow Aside", id: nil)
                                ForEach(live.tabs) { chip($0.title, id: $0.id) }
                            }.padding(.horizontal, 14)
                        }.scrollClipDisabled()
                    }
                }.padding(.vertical, 8).frame(maxWidth: .infinity)
            }
            .navigationTitle(tab?.title ?? "Live view").navigationBarTitleDisplayMode(.inline)
            .modifier(StatusSubtitle(text: tab?.host))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                // Without its query a shortened address may open another page.
                if let link = tab?.link, tab?.shortened != true {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { openURL(link) } label: { Image(systemName: "safari") }.accessibilityLabel("Open in Safari")
                    }
                }
            }
        }
        .tint(Color.ink)
    }

    private func chip(_ title: String, id: String?) -> some View {
        let on = live.pinned == id
        return Button { live.pinned = id } label: {
            Text(title).font(.subheadline.weight(on ? .semibold : .regular)).lineLimit(1).frame(maxWidth: 180)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(on ? .white : Color.ink)
                .padding(.horizontal, 14).frame(minHeight: 44).contentShape(Capsule())
                .glass(Capsule(), tint: on ? .signal : nil, interactive: true, fill: on ? .signal : .ink.opacity(0.06))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

#if targetEnvironment(simulator) && DEBUG
enum SamplePage {
    static func draw(_ title: String, rows: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 860), format: format).jpegData(withCompressionQuality: 0.8) { page in
            UIColor.white.setFill(); page.fill(CGRect(x: 0, y: 0, width: 1200, height: 860))
            UIColor(red: 0.07, green: 0.2, blue: 0.4, alpha: 1).setFill(); page.fill(CGRect(x: 0, y: 0, width: 1200, height: 120))
            (title as NSString).draw(at: CGPoint(x: 48, y: 36), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 40), .foregroundColor: UIColor.white])
            for row in 0..<rows {
                let y = 150 + CGFloat(row) * 58
                UIColor(white: row % 2 == 0 ? 0.95 : 1, alpha: 1).setFill(); page.fill(CGRect(x: 48, y: y, width: 1104, height: 56))
                ("0\(5 + row / 4):\(39 + row)     Kyoto to Osaka     Platform \(row % 4 + 1)" as NSString).draw(at: CGPoint(x: 68, y: y + 12),
                    withAttributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: 26, weight: .regular), .foregroundColor: UIColor.darkGray])
            }
        }
    }
}
#endif
