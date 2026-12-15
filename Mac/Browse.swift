// Single-use URL handoff. Input travels over stdin, never in process arguments.
import AppKit

let input = FileHandle.standardInput.readData(ofLength: 8193)
guard input.count <= 8192, let raw = String(data: input, encoding: .utf8),
      let url = URL(string: raw, encodingInvalidCharacters: false),
      url.scheme == "https", url.host?.isEmpty == false, url.user == nil, url.password == nil else { exit(2) }
#if VALIDATE_ONLY
exit(0)
#else
guard let aside = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "at.studio.AsideBrowser") else { exit(3) }

let configuration = NSWorkspace.OpenConfiguration()
configuration.activates = false
configuration.addsToRecentItems = false
NSWorkspace.shared.open([url], withApplicationAt: aside, configuration: configuration) { app, error in
    exit(app != nil && error == nil ? 0 : 1)
}
dispatchMain()
#endif
