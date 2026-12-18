import AppKit
import ApplicationServices

enum WindowFocus {
    /// The focused window of the frontmost app.
    static func focusedWindow() -> AXUIElement? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return AX.app(app.processIdentifier).attribute(kAXFocusedWindowAttribute)
    }

    /// Brings `window` (owned by `pid`) to the front and gives it keyboard focus.
    static func focus(_ window: AXUIElement, pid: pid_t) {
        window.set(kAXMainAttribute, kCFBooleanTrue)
        window.set(kAXFocusedAttribute, kCFBooleanTrue)
        window.perform(kAXRaiseAction)
        AX.app(pid).set(kAXFrontmostAttribute, kCFBooleanTrue)
        if let app = NSRunningApplication(processIdentifier: pid), !app.isActive {
            app.activate()
        }
        // Some apps only honour the raise once they are active.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            window.set(kAXMainAttribute, kCFBooleanTrue)
            window.perform(kAXRaiseAction)
        }
    }

    /// The AX element of a window server window.
    static func element(for windowID: CGWindowID, pid: pid_t) -> AXUIElement? {
        AX.app(pid).windows?.first { $0.windowID == windowID }
    }

    /// The screen that has focus: the focused window's, else the mouse's.
    static func currentScreen() -> NSScreen? {
        if let window = focusedWindow(), let frame = window.frame,
           let screen = NSScreen.screen(showing: window.windowID, at: frame) {
            return screen
        }
        return NSScreen.withMouse ?? NSScreen.main
    }

    /// The app the user was last working in, other than this one: while one of our
    /// windows is in front, it is the app whose window sits right behind it.
    static func lastOtherApp() -> NSRunningApplication? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard let info = WindowInfo.onScreen().first(where: { $0.layer == 0 && $0.pid != ownPID }) else { return nil }
        return NSRunningApplication(processIdentifier: info.pid)
    }
}

/// Moves keyboard focus to the frontmost window on another display.
enum DisplayFocus {
    static func focus(offset: Int, moveMouse: Bool) {
        let screens = NSScreen.ordered
        guard screens.count > 1, let current = WindowFocus.currentScreen(),
              let index = screens.firstIndex(of: current) else { return }
        focus(screens[(index + offset + screens.count) % screens.count], moveMouse: moveMouse)
    }

    private static func focus(_ screen: NSScreen, moveMouse: Bool) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let screenFrame = screen.axFrame
        for info in WindowInfo.onScreen() where info.layer == 0 && info.pid != ownPID {
            // The part on this display, if the window shows here at all.
            let visible = info.frame.intersection(screenFrame)
            guard visible.width > 50, visible.height > 50, NSScreen.screen(showing: info.id, at: info.frame) == screen,
                  let element = WindowFocus.element(for: info.id, pid: info.pid) else { continue }
            WindowFocus.focus(element, pid: info.pid)
            if moveMouse { Mouse.warp(to: CGPoint(x: visible.midX, y: visible.midY)) }
            return
        }
        // No window there: at least move the pointer so the display is "active".
        Mouse.warp(to: CGPoint(x: screenFrame.midX, y: screenFrame.midY))
    }
}
