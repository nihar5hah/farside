// SidecarHost: tiny launchd helper for the Sidecar bridge. macOS 14+, no app bundle.
//
// Build: swiftc -O -target arm64-apple-macos14 Mac/Activation.swift -o SidecarHost
//
//   SidecarHost activate /abs/node /abs/bridge.mjs   (run by launchd; execs node)
//   SidecarHost store  < identity.pem                (key + cert PEM, max 4096 bytes)
//   SidecarHost remove
//   SidecarHost qr     < invitation.json             (shows a QR window for 3 minutes)
//
// Secrets never go to stdout, stderr, logs or disk. Errors name the step only.

import AppKit
import CoreImage.CIFilterBuiltins
import Darwin
import Security

let service = "local.sidecar.chat.mac"
let account = "tls-identity"
let maxPEM = 4096
let maxInvite = 2048

func fail(_ message: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("SidecarHost: \(message)\n".utf8))
    exit(code)
}

/// Reads at most `limit` bytes from stdin. Fails if there is more.
func readStdin(limit: Int) -> Data {
    let data = FileHandle.standardInput.readData(ofLength: limit + 1)
    if data.count > limit { fail("stdin is larger than \(limit) bytes", 2) }
    if data.isEmpty { fail("stdin is empty", 2) }
    return data
}

func keepAcrossExec(_ fd: Int32) {
    let flags = fcntl(fd, F_GETFD)
    if flags < 0 || fcntl(fd, F_SETFD, flags & ~FD_CLOEXEC) < 0 { fail("fcntl(\(fd)) errno \(errno)") }
}

var baseQuery: [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: service,
     kSecAttrAccount as String: account]
}

// MARK: activate

/// launch.h is not in Swift's Darwin module, so resolve the symbol at run time.
func launchdListeners() -> [Int32] {
    typealias Fn = @convention(c) (UnsafePointer<CChar>, UnsafeMutablePointer<UnsafeMutablePointer<Int32>?>, UnsafeMutablePointer<Int>) -> Int32
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "launch_activate_socket") else { fail("launch_activate_socket missing") }
    var fds: UnsafeMutablePointer<Int32>?
    var count = 0
    let err = unsafeBitCast(sym, to: Fn.self)("Listeners", &fds, &count)
    if err != 0 { fail("launch_activate_socket(Listeners) errno \(err); run this under launchd") }
    defer { free(fds) }
    guard let fds, count > 0 else { fail("launchd gave no Listeners sockets") }
    return Array(UnsafeBufferPointer(start: fds, count: count))
}

func activate(node: String, bridge: String) -> Never {
    guard node.hasPrefix("/"), bridge.hasPrefix("/") else { fail("node and bridge paths must be absolute", 2) }
    guard access(node, X_OK) == 0 else { fail("node is not executable", 2) }
    guard access(bridge, R_OK) == 0 else { fail("bridge is not readable", 2) }

    let listeners = launchdListeners()
    listeners.forEach(keepAcrossExec)

    var query = baseQuery
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    guard status == errSecSuccess, var pem = item as? Data else { fail("keychain read failed (OSStatus \(status)); run `SidecarHost store` first") }

    // Anonymous pipe: the PEM fits in the pipe buffer (>= 16 KiB), so write it all, close, then exec.
    var ends: [Int32] = [0, 0]
    guard pipe(&ends) == 0 else { fail("pipe errno \(errno)") }
    let written = pem.withUnsafeBytes { write(ends[1], $0.baseAddress, $0.count) }
    pem.resetBytes(in: 0..<pem.count)
    guard written == pem.count else { fail("pipe write failed") }
    close(ends[1])
    keepAcrossExec(ends[0])

    let args = [node, bridge, "serve", String(ends[0])] + listeners.map { String($0) }
    let argv = args.map { strdup($0) } + [nil]
    execv(node, argv)
    fail("execv node errno \(errno)")
}

// MARK: store / remove

func store() -> Never {
    if isatty(STDIN_FILENO) != 0 { fail("pipe the PEM on stdin; refusing to read a terminal", 2) }
    var pem = readStdin(limit: maxPEM)
    let text = String(decoding: pem, as: UTF8.self)
    guard text.contains("-----BEGIN CERTIFICATE-----"),
          text.contains("PRIVATE KEY-----"),
          !text.contains("ENCRYPTED PRIVATE KEY") else { fail("stdin must be an unencrypted private key PEM plus certificate PEM", 2) }

    var status = SecItemAdd(baseQuery.merging([kSecValueData as String: pem,
                                               kSecAttrLabel as String: "Sidecar TLS identity"]) { $1 } as CFDictionary, nil)
    if status == errSecDuplicateItem {
        status = SecItemUpdate(baseQuery as CFDictionary, [kSecValueData as String: pem] as CFDictionary)
    }
    guard status == errSecSuccess else { fail("keychain write failed (OSStatus \(status))") }
    pem.resetBytes(in: 0..<pem.count)
    print("stored")
    exit(0)
}

func remove() -> Never {
    let status = SecItemDelete(baseQuery as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else { fail("keychain delete failed (OSStatus \(status))") }
    print(status == errSecSuccess ? "removed" : "nothing to remove")
    exit(0)
}

// MARK: qr

final class QRWindow: NSObject, NSApplicationDelegate {
    let image: CGImage
    var window: NSWindow?
    init(_ image: CGImage) { self.image = image }

    func applicationDidFinishLaunching(_ note: Notification) {
        let side = CGFloat(min(image.width, 480))
        let view = NSImageView(image: NSImage(cgImage: image, size: NSSize(width: side, height: side)))
        view.setAccessibilityLabel("Farside pairing QR code")
        let label = NSTextField(labelWithString: "Scan with Farside on iPhone. This closes in 3 minutes.")
        let stack = NSStackView(views: [view, label])
        stack.orientation = .vertical
        stack.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)

        let win = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        win.title = "Pair Farside"
        win.contentView = stack
        win.setContentSize(stack.fittingSize)
        win.backgroundColor = .white
        label.textColor = .black
        win.isReleasedWhenClosed = false
        win.isRestorable = false
        win.sharingType = .none // keep it out of screenshots and screen sharing
        win.level = .floating
        win.center()
        win.makeKeyAndOrderFront(nil)
        window = win
        NSApp.activate()
        Timer.scheduledTimer(withTimeInterval: 180, repeats: false) { _ in NSApp.terminate(nil) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
}

func qr() -> Never {
    let data = readStdin(limit: maxInvite)
    guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { fail("stdin must be a JSON object", 2) }

    let filter = CIFilter.qrCodeGenerator()
    filter.message = data
    filter.correctionLevel = "M"
    guard let small = filter.outputImage else { fail("QR generation failed") }
    let scaled = small.transformed(by: CGAffineTransform(scaleX: 10, y: 10)) // integer scale keeps modules sharp
    guard let image = CIContext(options: [.cacheIntermediates: false]).createCGImage(scaled, from: scaled.extent) else { fail("QR render failed") }

    let app = NSApplication.shared
    let delegate = QRWindow(image)
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
    exit(0)
}

// MARK: main

let usage = "usage: SidecarHost activate /abs/node /abs/bridge.mjs | store | remove | qr"
let argv = CommandLine.arguments
switch (argv.count > 1 ? argv[1] : "", argv.count) {
case ("activate", 4): activate(node: argv[2], bridge: argv[3])
case ("store", 2): store()
case ("remove", 2): remove()
case ("qr", 2): qr()
default: fail(usage, 2)
}
