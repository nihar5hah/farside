import AVFoundation
import SwiftUI

// Live view: the web pages a running session has open. The card shows a picture the Mac takes each time a step ends. One
// request waits there for the next picture, so nothing polls. Full screen shows video (LiveVideo).
@MainActor @Observable final class LiveTabs {
    struct Picture { let image: UIImage; let date: Date }
    private(set) var tabs: [LiveTabsReply.Tab] = []
    private(set) var pictures: [String: Picture] = [:]
    private var shown: String?
    var pinned: String?   // nil follows the tab Aside is using

    // A new run starts empty, not with the last run's pages.
    func clear() { (tabs, pictures, pinned) = ([], [:], nil) }

    init(_ tabs: [LiveTabsReply.Tab] = []) { self.tabs = tabs }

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

// Live video of one tab. The Mac answers each request with the HEVC it has ready, usually one picture, and the next request
// goes out when the last reply is here, so a slow line gets fewer pictures, never old ones.
@MainActor @Observable final class LiveVideo {
    let screen = Screen()
    private(set) var tab: String?      // whose picture is on the screen
    private(set) var size = CGSize.zero
    private(set) var state = ""        // starting, live, paused, closed, handed or failed, as the Mac says; empty when not connected
    private(set) var problem: String?
    @ObservationIgnored private(set) var shown = Date.distantPast   // when the last picture came

    final class Screen: UIView {
        override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
        var renderer: AVSampleBufferVideoRenderer { (layer as! AVSampleBufferDisplayLayer).sampleBufferRenderer }
    }

    /// Until the tab closes or the task is cancelled. The Mac stops filming when the request that waits there ends.
    func watch(_ api: API, chatID: String?, tab: String) async {
        if self.tab != tab { (self.tab, problem, state) = (nil, nil, "") }
        defer { if state != "closed" { state = "" } }
        var failures = 0.0
        while !Task.isCancelled {
            do {
                let key = try await api.videoStart(chatID, tab: tab)
                var reader = VideoReader()
                screen.renderer.flush()
                state = "starting"
                repeat {
                    let part = try await api.videoNext(key)
                    for frame in reader.add(part.data) {
                        screen.renderer.enqueue(frame)
                        size = frame.formatDescription?.presentationDimensions() ?? size
                        (self.tab, shown, problem, failures) = (tab, .now, nil, 0)
                    }
                    if state != part.state { state = part.state }
                    if screen.renderer.status == .failed { throw ConnectionError("The video stopped.") }
                } while !["closed", "handed", "failed"].contains(state)
                if state == "closed" { return }
                problem = "Can’t show this tab right now."
            } catch {
                guard !Task.isCancelled else { return }
                (state, problem) = ("", error.localizedDescription)
            }
            failures += 1
            try? await Task.sleep(for: .seconds(min(30, pow(2, failures - 1))))
        }
    }
}

// Mac/Video.swift's output: [u32 length][u32 ms][NAL units, each after its u32 length; a key frame starts with VPS, SPS and PPS].
struct VideoReader {
    private var buffer = Data()
    private(set) var format: CMFormatDescription?
    private static func int(_ data: Data, _ at: Int = 0) -> Int {
        data.dropFirst(at).prefix(4).reduce(0) { $0 << 8 | Int($1) }
    }

    mutating func add(_ data: Data) -> [CMSampleBuffer] {
        buffer += data
        var frames: [CMSampleBuffer] = []
        while buffer.count >= 8, buffer.count - 8 >= Self.int(buffer) {
            let count = Self.int(buffer), ms = Self.int(buffer, 4)
            var body = buffer.dropFirst(8).prefix(count), sets: [Data] = []
            buffer = Data(buffer.dropFirst(8 + count))
            while body.count > 4, let kind = body.dropFirst(4).first, (32...34).contains(kind >> 1 & 63) { // VPS, SPS, PPS
                let length = Self.int(body)
                sets.append(Data(body.dropFirst(4).prefix(length)))
                body = body.dropFirst(4 + length)
            }
            if sets.count == 3 { format = try? CMFormatDescription(hevcParameterSets: sets) }
            guard let format, !body.isEmpty, let block = try? CMBlockBuffer(length: body.count),
                  (try? body.withUnsafeBytes({ try block.replaceDataBytes(with: $0) })) != nil,
                  let frame = try? CMSampleBuffer(dataBuffer: block, formatDescription: format, numSamples: 1,
                      sampleTimings: [CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: CMTimeValue(ms), timescale: 1000),
                                                         decodeTimeStamp: .invalid)], sampleSizes: [body.count]) else { continue }
            // ponytail: each picture shows as it comes. If uneven gaps bother anyone, give the layer a clock that runs 0.15 s behind.
            frame.sampleAttachments[0][.displayImmediately] = true
            frames.append(frame)
        }
        return frames
    }
}

private struct VideoScreen: UIViewRepresentable {
    let screen: LiveVideo.Screen
    func makeUIView(context: Context) -> LiveVideo.Screen { screen }
    func updateUIView(_ view: LiveVideo.Screen, context: Context) {}
}

struct LiveTabsWatch: ViewModifier {
    let live: LiveTabs
    @Binding var open: Bool
    let active, running: Bool
    let api: API
    let chatID: String

    func body(content: Content) -> some View {
        content
            .fullScreenCover(isPresented: $open) { LiveTabsViewer(live: live, running: running, api: api, chatID: chatID) }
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
    let api: API
    var chatID: String?   // nil: any open tab, not a session's
    @State private var video = LiveVideo()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase

    // What the video is doing, or nil while there is none to speak of and the pictures have to do.
    private var status: String? {
        switch video.state {
        case "live": "Live"
        case "paused": "Paused while Aside signs in or takes its own picture."
        case "closed": "This tab closed on your Mac."
        case "starting": "Starting live video…"
        default: chatID == nil ? video.problem ?? "Starting live video…" : nil
        }
    }

    var body: some View {
        let tab = live.tab, picture = tab.flatMap { live.pictures[$0.id] }, target = running && phase == .active ? tab?.id : nil
        let playing = ["live", "paused"].contains(video.state)
        // Once the video fails, new pictures come again, and the newest of both is the one to show.
        let filmed = tab != nil && video.tab == tab?.id && (playing || video.state == "closed" || picture.map { $0.date < video.shown } ?? true)
        NavigationStack {
            Group {
                if filmed {
                    Zoomable(label: "Live video of \(tab?.title ?? "the page")") {
                        VideoScreen(screen: video.screen).aspectRatio(video.size, contentMode: .fit)
                    }.id(tab?.id)
                } else if let picture { ZoomableImage(image: picture.image, label: "Picture of \(tab?.title ?? "the page")").id(tab?.id) }
                else { LivePicture(image: nil).opacity(running && chatID != nil ? 1 : 0).frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            .background(Color.paper.ignoresSafeArea())
            .floatingBar {
                VStack(spacing: 10) {
                    Group {
                        if running, let status = status ?? (filmed ? video.problem ?? "The video stopped. Trying again…" : nil) {
                            HStack(spacing: 6) {
                                if video.state == "live" { Circle().fill(.red).frame(width: 7, height: 7) }
                                Text(status)
                            }.accessibilityElement(children: .combine)
                        } else if let picture {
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
        .task(id: target) { if let target { await video.watch(api, chatID: chatID, tab: target) } }
        .onChange(of: playing) { UIApplication.shared.isIdleTimerDisabled = $1 }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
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
