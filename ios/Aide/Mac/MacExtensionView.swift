import AppKit
import SafariServices
import SwiftUI

/// Settings → This Mac → Screen Time → Browser extension (`MacExtension`): each browser on this Mac, whether Aide's
/// extension runs there (and in private windows), and how to turn it on. Read again every few seconds.
struct MacExtensionSection: View {
    var body: some View {
        Section {
            TimelineView(.periodic(from: .now, by: 5)) { _ in
                let beats = ExtensionFiles.readBeats()
                ForEach(Self.browsers, id: \.id) { browser in
                    row(browser, beats: beats)
                }
            }
            Button {
                let folder = MacExtension.chromiumFolder
                if FileManager.default.fileExists(atPath: folder.path) {
                    NSWorkspace.shared.activateFileViewerSelecting([folder])
                } else {
                    NSWorkspace.shared.open(folder.deletingLastPathComponent())
                }
            } label: {
                Label("Show the extension for Chrome, Arc and Brave", systemImage: "folder")
            }
            Button {
                SFSafariApplication.showPreferencesForExtension(withIdentifier: Self.safariExtension) { _ in }
            } label: {
                Label("Open Safari's extensions", systemImage: "safari")
            }
        } header: {
            Text("Browser extension")
        } footer: {
            Text(Self.howTo)
        }
    }

    private func row(_ browser: (id: String, name: String, url: URL), beats: [String: ExtensionFiles.Beat]) -> some View {
        let (text, color) = status(browser.id, beats: beats)
        return HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: browser.url.path)).resizable().frame(width: 22, height: 22)
            Text(browser.name)
            Spacer()
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).foregroundStyle(.secondary)
        }
    }

    private func status(_ id: String, beats: [String: ExtensionFiles.Beat]) -> (String, Color) {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first else {
            return beats[id] == nil ? ("Not set up yet", .orange) : ("Not open", .secondary.opacity(0.4))
        }
        switch MacExtension.state(of: app, beats: beats) {
        case .fine: return ("On", .green)
        case .starting: return ("Starting", .secondary.opacity(0.4))
        case .noPrivate: return ("Not in private windows", .orange)
        case .missing, .cantHave: return ("Off", .red)
        }
    }

    private static let howTo = """
        While a lock, a limit or a ration holds a website, Aide's extension stops it before it loads, and the parts \
        of a site a list names (youtube.com/shorts). A browser without it, or with it kept out of private windows, \
        closes meanwhile; Firefox too. Chrome, Arc, Brave: open chrome://extensions, turn on Developer mode, Load \
        unpacked and choose the folder above, then Details → Allow in Incognito. Safari: Settings → Extensions → \
        Aide Screen Time, Allow in Private Browsing, and Always Allow on Every Website.
        """

    private static var safariExtension: String { (Bundle.main.bundleIdentifier ?? "") + ".safari" }

    /// Safari and the Chromium browsers installed here.
    private static var browsers: [(id: String, name: String, url: URL)] {
        ([MacExtension.safari] + MacExtension.chromium.keys.sorted()).compactMap { id in
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
            return (id, FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""), url)
        }
    }
}
