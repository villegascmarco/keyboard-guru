import AppKit
import ApplicationServices

enum WindowFocus {
    /// The focused window of the frontmost app.
    static func focusedWindow() -> AXUIElement? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let axApp = AX.app(app.processIdentifier)
        return axApp.attribute(kAXFocusedWindowAttribute)
    }

    /// Bring `window` (owned by `pid`) to the front and give it keyboard focus.
    static func focus(_ window: AXUIElement, pid: pid_t? = nil) {
        let pid = pid ?? window.pid
        let axApp = AX.app(pid)
        window.set(kAXMainAttribute, kCFBooleanTrue)
        window.set(kAXFocusedAttribute, kCFBooleanTrue)
        window.perform(kAXRaiseAction)
        axApp.set(kAXFrontmostAttribute, kCFBooleanTrue)
        if let app = NSRunningApplication(processIdentifier: pid), !app.isActive {
            app.activate()
        }
        // Some apps only honour the raise once they are active.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            window.set(kAXMainAttribute, kCFBooleanTrue)
            window.perform(kAXRaiseAction)
        }
    }

    /// Find the AX element of a window server window.
    static func element(for windowID: CGWindowID, pid: pid_t) -> AXUIElement? {
        let windows: [AXUIElement] = AX.app(pid).attribute(kAXWindowsAttribute) ?? []
        return windows.first { $0.windowID == windowID }
    }

    static func warpMouse(toAX point: CGPoint) {
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    /// Screen that currently "has focus": the focused window's screen, or the mouse's.
    static func currentScreen() -> NSScreen? {
        if let window = focusedWindow(), let frame = window.frame,
           let screen = NSScreen.screen(containingAX: frame) {
            return screen
        }
        return NSScreen.withMouse ?? NSScreen.main
    }
}

/// Moves keyboard focus to the frontmost window on another display.
enum DisplayFocus {
    static func focus(offset: Int) {
        let screens = NSScreen.ordered
        guard screens.count > 1, let current = WindowFocus.currentScreen(),
              let index = screens.firstIndex(of: current) else { return }
        let target = screens[(index + offset + screens.count) % screens.count]
        focus(screen: target)
    }

    static func focus(screen: NSScreen) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let screenFrame = screen.axFrame
        let candidates = WindowInfo.onScreen().filter { info in
            info.layer == 0 && info.pid != ownPID &&
                info.frame.width > 50 && info.frame.height > 50 &&
                screenFrame.contains(CGPoint(x: info.frame.midX, y: info.frame.midY))
        }
        for info in candidates {
            if let element = WindowFocus.element(for: info.id, pid: info.pid) {
                WindowFocus.focus(element, pid: info.pid)
                if AppSettings.shared.moveMouseWithDisplayFocus {
                    WindowFocus.warpMouse(toAX: CGPoint(x: info.frame.midX, y: info.frame.midY))
                }
                return
            }
        }
        // No window there: at least move the pointer so the display is "active".
        WindowFocus.warpMouse(toAX: CGPoint(x: screenFrame.midX, y: screenFrame.midY))
    }
}
