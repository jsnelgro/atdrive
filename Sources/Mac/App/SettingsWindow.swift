import AppKit
import SwiftUI

/// The Settings window: a plain AppKit window, titled, resizable, with the form scrolling inside.
/// It isn't SwiftUI's `Settings` scene, which sizes its window to the form (taller than a laptop's
/// screen once every section shows), doesn't let it be resized, and saves that size.
@MainActor
enum SettingsWindow {
    private static var window: NSWindow?

    /// The size it opens at the first time; after that, the size it was left at.
    private static let defaultSize = NSSize(width: 520, height: 680)
    private static let minimumSize = NSSize(width: 460, height: 300)

    /// Opens the window, or brings it to the front.
    static func show(app: AppModel, encryption: EncryptionModel) {
        NSApp.activate()
        if let window, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let host = NSHostingController(rootView: SettingsView(app: app, encryption: encryption))
        // The window's size is the person's, not the form's.
        host.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.contentViewController = host
        window.title = "ATDrive Settings"
        window.isReleasedWhenClosed = false
        window.contentMinSize = minimumSize
        window.setContentSize(defaultSize)
        window.center()
        // Restores the size and place it was left at, if it was.
        window.setFrameAutosaveName("ATDriveSettingsWindow")
        keepOnScreen(window)
        self.window = window
        window.makeKeyAndOrderFront(nil)
    }

    /// No bigger than the screen's visible part (below the menu bar, above the Dock), and in it.
    /// Opening, no taller than three quarters of it.
    private static func keepOnScreen(_ window: NSWindow) {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        var frame = window.frame
        frame.size.width = min(frame.width, visible.width)
        frame.size.height = min(frame.height, (visible.height * 0.75).rounded())
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        if frame != window.frame { window.setFrame(frame, display: false) }
    }
}
