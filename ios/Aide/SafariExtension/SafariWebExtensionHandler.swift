import Foundation
import SafariServices

/// Safari's side of Aide's browser extension (`Mac/MacExtension.swift`): each message from `background.js` beats
/// for Safari (`ExtensionFiles`) and gets back what holds on websites now. Sandboxed, like every app extension:
/// its entitlements open ~/Library/Application Support/Aide/extension/ and nothing more.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let item = context.inputItems.first as? NSExtensionItem
        let message = item?.userInfo?[SFExtensionMessageKey] as? [String: Any] ?? [:]
        var beat = ExtensionFiles.readBeat(Self.safari) ?? ExtensionFiles.Beat(browser: Self.safari, at: 0)
        ExtensionFiles.apply(message, to: &beat)
        ExtensionFiles.write(beat)
        let reply = NSExtensionItem()
        reply.userInfo = [SFExtensionMessageKey: ExtensionFiles.rulesMessage(ExtensionFiles.readRules())]
        context.completeRequest(returningItems: [reply], completionHandler: nil)
    }

    private static let safari = "com.apple.Safari"
}
