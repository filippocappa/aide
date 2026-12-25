import AppKit
import SafariServices
import SwiftUI

/// The Locks page's Browsers tab (`MacExtension`): each browser on this Mac, whether Aide's
/// extension runs there (and in private windows), and how to turn it on. Read again every few seconds.
struct MacExtensionSection: View {
    var body: some View {
        MacCardsHeading(title: "Browser extension",
                        detail: "Stops a held website before it loads, and parts of sites: youtube.com/shorts.")
        MacCard {
            TimelineView(.periodic(from: .now, by: 5)) { _ in
                let beats = ExtensionFiles.readBeats()
                VStack(spacing: 10) {
                    ForEach(Self.browsers, id: \.id) { browser in
                        row(browser, beats: beats)
                    }
                }
            }
        }
        HStack(spacing: 10) {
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
        }
        .padding(.horizontal, 4)
        MacCard {
            Text("Turning it on").font(.headline)
            Text(Self.howTo).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
        case .fine:
            if let profiles = MacExtension.profiles(of: id) {
                return ("On in \(profiles.on) of \(profiles.all) profiles", .orange)
            }
            return ("On", .green)
        case .starting: return ("Starting", .secondary.opacity(0.4))
        case .asleep: return ("Asleep in the background", .secondary.opacity(0.4))
        case .noPrivate: return ("Not in private windows", .orange)
        case .missing, .cantHave: return ("Off", .red)
        }
    }

    private static let howTo = """
        Chrome, Arc, Brave: open chrome://extensions, turn on Developer mode, Load unpacked and choose the folder \
        above, then Details → Allow in Incognito. Each profile needs it, and a guest window can't have it. Safari: \
        Settings → Extensions → Aide Screen Time, Allow in Private Browsing, and Always Allow on Every Website. While a website is held, a browser without it (or kept out of \
        private windows) closes; Firefox too.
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
