import AppKit
import SwiftUI

extension View {
    /// Keeps the Settings window resizable and on the screen. SwiftUI doesn't make it resizable,
    /// and saves its frame: a window that was once taller than the screen (Settings used to be
    /// as tall as everything in it) kept opening that way, its bottom out of reach.
    func settingsWindowFitsScreen() -> some View {
        background(SettingsWindowSizer())
    }
}

private struct SettingsWindowSizer: NSViewRepresentable {
    func makeNSView(context: Context) -> SizerView { SizerView() }

    func updateNSView(_ view: SizerView, context: Context) {}

    final class SizerView: NSView {
        /// The most of the screen's height the window opens at.
        static let openingShare: CGFloat = 0.75

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            let center = NotificationCenter.default
            center.addObserver(
                self, selector: #selector(screenChanged), name: NSWindow.didChangeScreenNotification, object: window)
            center.addObserver(self, selector: #selector(changed), name: NSWindow.didResizeNotification, object: window)
            center.addObserver(
                self, selector: #selector(changed), name: NSWindow.didBecomeKeyNotification, object: window)
            // Once SwiftUI has sized and placed it.
            DispatchQueue.main.async { [weak self] in self?.fit(opening: true) }
        }

        // Only here to find the window: clicks go through.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        @objc private func screenChanged(_ notification: Notification) { fit(opening: true) }

        @objc private func changed(_ notification: Notification) { fit(opening: false) }

        /// Resizable, and no taller than the screen: opening, at most three quarters of it, so
        /// the form scrolls; resized by hand, up to all of it.
        private func fit(opening: Bool) {
            guard let window else { return }
            if !window.styleMask.contains(.resizable) { window.styleMask.insert(.resizable) }
            guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
            window.maxSize.height = visible.height
            var frame = window.frame
            let limit = opening ? (visible.height * Self.openingShare).rounded() : visible.height
            if frame.height > limit {
                frame.origin.y = frame.maxY - limit
                frame.size.height = limit
            }
            // Below the menu bar and above the Dock.
            if frame.maxY > visible.maxY { frame.origin.y = visible.maxY - frame.height }
            if frame.minY < visible.minY { frame.origin.y = visible.minY }
            guard frame != window.frame else { return }
            window.setFrame(frame, display: true)
        }
    }
}
