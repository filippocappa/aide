import AppKit

// Chrome, Arc or Brave started this binary as Aide's extension's native messaging host (`MacExtension.runHost`):
// only that, no Guard.
if MacExtension.isHost { MacExtension.runHost() }

// Aide Guard (`Mac/MacGuard.swift`): an accessory app, no Dock icon, no menu bar, started by launchd.
MainActor.assumeIsolated {
    let delegate = GuardDelegate()
    NSApplication.shared.delegate = delegate
    NSApplication.shared.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { NSApplication.shared.run() }
}
