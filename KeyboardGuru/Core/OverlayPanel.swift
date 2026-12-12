import AppKit

/// A borderless, transparent panel that never takes focus and shows on every
/// Space, over fullscreen apps too: the base of every overlay the app draws.
func makeOverlayPanel(level: NSWindow.Level, clickThrough: Bool) -> NSPanel {
    let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
    panel.configureAsOverlay(level: level, clickThrough: clickThrough)
    return panel
}

extension NSPanel {
    func configureAsOverlay(level: NSWindow.Level, clickThrough: Bool) {
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = clickThrough
        self.level = level
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
    }
}
