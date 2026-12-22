import ImageIO
import PhotosUI
import SwiftUI
import UIKit

struct PhotoSelection: View {
    @Binding var photos: [Data]
    @Binding var picking: Bool
    @Binding var loading: Bool
    @State private var selection: [PhotosPickerItem] = []
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !photos.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(photos.indices, id: \.self) { index in
                            let data = photos[index]
                            Button {
                                if photos.indices.contains(index) { photos.remove(at: index) }
                            } label: {
                                PhotoTile(data: data).overlay(alignment: .topTrailing) {
                                    Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, .black.opacity(0.7)).padding(3)
                                }
                            }
                            .buttonStyle(.plain).accessibilityLabel("Remove photo \(index + 1)")
                        }
                    }
                }
                Text("Sending saves a copy on your Mac for Aside to read.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if loading { ProgressView("Preparing photos…").controlSize(.small) }
        }
        .photosPicker(isPresented: $picking, selection: $selection, maxSelectionCount: max(1, 4 - photos.count),
                      selectionBehavior: .ordered, matching: .images, preferredItemEncoding: .compatible)
        .onChange(of: selection) { _, items in loading = !items.isEmpty }
        .task(id: selection) {
            guard !selection.isEmpty else { return }
            let items = selection
            defer {
                if selection == items { selection = []; loading = false }
            }
            for item in items.prefix(max(0, 4 - photos.count)) {
                let photo = try? await item.loadTransferable(type: PickedPhoto.self)
                guard !Task.isCancelled else { return }
                if let photo { photos.append(photo.jpeg) } else { failed = true }
            }
        }
        .alert("Couldn’t prepare a photo", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: { Text("Choose a smaller photo or make sure it’s downloaded on this iPhone.") }
    }
}

private struct PhotoTile: View {
    let data: Data
    @State private var image: UIImage?

    var body: some View {
        Color.ink.opacity(0.06).frame(width: 60, height: 60)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .clipShape(.rect(cornerRadius: 12))
            .task(id: data) {
                let preview = await Task.detached { try? PhotoCodec.decode(data, edge: 180) }.value
                if !Task.isCancelled { image = preview }
            }
    }
}

// Only the selected file is opened. Re-encode pixels after applying orientation, without source metadata.
private struct PickedPhoto: Transferable {
    let jpeg: Data
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { file in
            let size = try file.file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard (1...50 * 1024 * 1024).contains(size) else { throw PhotoCodec.invalid }
            let data = try Data(contentsOf: file.file, options: .mappedIfSafe)
            for edge in [2048, 1536, 1024] {
                let image = try PhotoCodec.decode(data, edge: edge)
                for quality in [0.84, 0.65, 0.45] {
                    if let jpeg = image.jpegData(compressionQuality: quality), jpeg.count <= 1_572_864 {
                        return PickedPhoto(jpeg: jpeg)
                    }
                }
            }
            throw PhotoCodec.invalid
        }
    }
}

enum PhotoCodec {
    static let invalid = ConnectionError("Couldn’t open this image.")
    static func decode(_ data: Data, edge: Int) throws -> UIImage {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: edge
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              (1...24_000).contains(w), (1...24_000).contains(h), w * h <= 120_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw invalid }
        return UIImage(cgImage: image)
    }
}

struct SessionPhoto: View {
    let api: API
    let chatID: String
    let path: String
    @State private var preview: UIImage?
    @State private var visible = false
    @State private var enlarged = false
    @State private var attempt = 0
    @State private var failed = false

    var body: some View {
        Group {
            if let preview {
                Button { enlarged = true } label: {
                    Image(uiImage: preview).resizable().scaledToFit()
                        .frame(maxWidth: 230, maxHeight: 240)
                        .clipShape(.rect(cornerRadius: 16))
                }
                .buttonStyle(.plain).accessibilityLabel("Open attached photo")
                .fullScreenCover(isPresented: $enlarged) {
                    PhotoViewer(preview: preview) { try await PhotoFetchGate.shared.image(api, chatID: chatID, path: path) }
                }
            } else if failed {
                Button("Photo unavailable · Retry", systemImage: "arrow.clockwise") { failed = false; attempt += 1 }
                    .font(.footnote).sheetGlassButton()
            } else {
                ProgressView().frame(width: 180, height: 135)
                    .background(Color.ink.opacity(0.06), in: .rect(cornerRadius: 16))
                    .accessibilityLabel("Loading photo")
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
        .task(id: visible ? attempt : nil) {
            guard visible, preview == nil, !failed else { return }
            do {
                let data = try await PhotoFetchGate.shared.image(api, chatID: chatID, path: path)
                try Task.checkCancellation()
                let image = try await Task.detached { try PhotoCodec.decode(data, edge: 720) }.value
                if !Task.isCancelled { preview = image }
            } catch { failed = !Task.isCancelled }
        }
    }
}

// Pinch, or double-tap for 2x.
struct ZoomableImage: View {
    let image: UIImage
    let label: String
    var body: some View { Zoomable(label: label) { Image(uiImage: image).resizable().scaledToFit() } }
}

struct Zoomable<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content
    @State private var zoom: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1

    var body: some View {
        GeometryReader { proxy in
            let scale = min(4, max(1, zoom * pinch))
            ScrollView([.horizontal, .vertical], showsIndicators: false) {
                content
                    .frame(width: proxy.size.width * scale, height: proxy.size.height * scale)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { zoom = zoom > 1 ? 1 : 2 }
                    .accessibilityLabel(label)
            }
            .defaultScrollAnchor(.center)
            .simultaneousGesture(MagnifyGesture().updating($pinch) { value, state, _ in
                state = value.magnification
            }.onEnded { zoom = min(4, max(1, zoom * $0.magnification)) })
        }
    }
}

private struct PhotoViewer: View {
    let preview: UIImage
    let fetch: () async throws -> Data
    @Environment(\.dismiss) private var dismiss
    @State private var full: UIImage?

    var body: some View {
        NavigationStack {
            ZoomableImage(image: full ?? preview, label: "Attached photo")
                .background(.black).navigationTitle("Photo").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { dismiss() } }
        }
        .preferredColorScheme(.dark).tint(.white)
        .task {
            // Keep the preview if the Mac disconnects. Only a full-screen viewer holds the larger image.
            guard let data = try? await fetch(), !Task.isCancelled else { return }
            full = await Task.detached { try? PhotoCodec.decode(data, edge: 3072) }.value
        }
    }
}

// Leave capacity for sending and polling even when a message contains many photos.
private actor PhotoFetchGate {
    static let shared = PhotoFetchGate()
    private var available = 2
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func image(_ api: API, chatID: String, path: String) async throws -> Data {
        try Task.checkCancellation()
        if available == 0 {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            available -= 1
        }
        defer {
            if waiting.isEmpty { available += 1 }
            else { waiting.removeFirst().resume() }
        }
        // A row scrolled off screen while waiting passes its slot on without a request.
        try Task.checkCancellation()
        return try await api.image(chatID, path: path)
    }
}
