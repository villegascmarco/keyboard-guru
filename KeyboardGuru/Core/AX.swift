import AppKit
import ApplicationServices

/// Private but long-stable API used by every macOS window manager to map an
/// AX window to its CGWindowID.
@_silgen_name("_AXUIElementGetWindow")
@discardableResult
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

enum AX {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    private static var didPromptThisLaunch = false

    /// Shows the system permission dialog at most once per launch, so repeated
    /// shortcut presses don't keep popping it up.
    static func promptIfNeeded() {
        guard !isTrusted, !didPromptThisLaunch else { return }
        didPromptThisLaunch = true
        requestTrust()
    }

    static func requestTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Caps how long any AX call waits for a busy app (the system default is 6 s),
    /// so one unresponsive app can't stall the main thread. Applies to every element.
    static func limitMessagingTimeout() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
    }

    static func app(_ pid: pid_t) -> AXUIElement { AXUIElementCreateApplication(pid) }

    /// A frame from the position and size values that `AXUIElement.attributes(_:)` returns.
    static func frame(position: Any?, size: Any?) -> CGRect? {
        guard let p = value(position)?.cgPoint, let s = value(size)?.cgSize else { return nil }
        return CGRect(origin: p, size: s)
    }

    private static func value(_ any: Any?) -> AXValue? {
        guard let any, CFGetTypeID(any as CFTypeRef) == AXValueGetTypeID() else { return nil }
        return (any as! AXValue)
    }
}

extension AXUIElement {
    func attribute<T>(_ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    /// False once the element is destroyed (window closed, app quit). Windows in
    /// fullscreen, minimised or in another Space are still alive.
    var isAlive: Bool {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(self, kAXRoleAttribute as CFString, &value) == .success
    }

    /// An app element's windows. Nil when the app can't answer right now (busy, or
    /// Accessibility was revoked), as opposed to [] for an app that has no windows.
    var windows: [AXUIElement]? {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(self, kAXWindowsAttribute as CFString, &value) {
        case .cannotComplete, .apiDisabled: return nil
        default: return value as? [AXUIElement] ?? []
        }
    }

    /// Fetch several attributes in one IPC round-trip. Missing values come back as nil.
    func attributes(_ names: [String]) -> [Any?] {
        var values: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(self, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values)
        guard status == .success, let array = values as? [Any] else {
            return Array(repeating: nil, count: names.count)
        }
        return array.map { item in
            // Errors are returned as AXValue of type .axError.
            if CFGetTypeID(item as CFTypeRef) == AXValueGetTypeID(),
               AXValueGetType(item as! AXValue) == .axError { return nil }
            return item
        }
    }

    @discardableResult
    func set(_ name: String, _ value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(self, name as CFString, value) == .success
    }

    @discardableResult
    func perform(_ action: String) -> Bool {
        AXUIElementPerformAction(self, action as CFString) == .success
    }

    var role: String? { attribute(kAXRoleAttribute) }
    var title: String? { attribute(kAXTitleAttribute) }
    var children: [AXUIElement] { attribute(kAXChildrenAttribute) ?? [] }

    var pid: pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(self, &pid)
        return pid
    }

    var windowID: CGWindowID? {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(self, &id) == .success && id != 0 ? id : nil
    }

    /// Frame in AX (top-left origin) global coordinates.
    var frame: CGRect? {
        let values = attributes([kAXPositionAttribute, kAXSizeAttribute])
        return AX.frame(position: values[0], size: values[1])
    }

    func setPosition(_ p: CGPoint) {
        var p = p
        if let v = AXValueCreate(.cgPoint, &p) { set(kAXPositionAttribute, v) }
    }

    func setSize(_ s: CGSize) {
        var s = s
        if let v = AXValueCreate(.cgSize, &s) { set(kAXSizeAttribute, v) }
    }

    /// Size → position → size, which makes moves across displays reliable.
    func setFrame(_ r: CGRect) {
        setSize(r.size)
        setPosition(r.origin)
        setSize(r.size)
    }
}

extension AXValue {
    var cgPoint: CGPoint? {
        var p = CGPoint.zero
        return AXValueGetValue(self, .cgPoint, &p) ? p : nil
    }

    var cgSize: CGSize? {
        var s = CGSize.zero
        return AXValueGetValue(self, .cgSize, &s) ? s : nil
    }
}

/// Converting between Cocoa screen coordinates (bottom-left origin) and the
/// AX / CoreGraphics global space (top-left origin of the primary display).
enum Geometry {
    static var primaryHeight: CGFloat {
        NSScreen.screens.first?.frame.height ?? 0
    }

    static func axRect(fromCocoa r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    static func cocoaRect(fromAX r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    /// Stays the same for a physical display across restarts and reconnects.
    var displayUUID: String? { WindowSpaces.uuid(of: displayID) }

    /// Full frame in AX coordinates.
    var axFrame: CGRect { Geometry.axRect(fromCocoa: frame) }

    /// Visible frame (minus menu bar and Dock) in AX coordinates.
    var axVisibleFrame: CGRect { Geometry.axRect(fromCocoa: visibleFrame) }

    /// Screen that contains the largest part of `axRect`, else the nearest one.
    static func screen(containingAX axRect: CGRect) -> NSScreen? {
        var best: NSScreen?
        var bestArea: CGFloat = 0
        for screen in NSScreen.screens {
            let i = screen.axFrame.intersection(axRect)
            let area = i.isNull ? 0 : i.width * i.height
            if area > bestArea { bestArea = area; best = screen }
        }
        if best == nil {
            let center = CGPoint(x: axRect.midX, y: axRect.midY)
            best = NSScreen.screens.min { a, b in
                a.axFrame.distance(to: center) < b.axFrame.distance(to: center)
            }
        }
        return best
    }

    /// The screen showing a window at `frame`: not the one holding most of it if the window
    /// is pinned to its display (see `WindowPinner`).
    static func screen(showing id: CGWindowID?, at frame: CGRect) -> NSScreen? {
        let display = id.flatMap(WindowSpaces.display)
        return screens.first { $0.displayID == display } ?? screen(containingAX: frame)
    }

    static var withMouse: NSScreen? {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) }
    }

    /// Screens ordered left to right (then top to bottom).
    static var ordered: [NSScreen] {
        NSScreen.screens.sorted { a, b in
            a.frame.minX != b.frame.minX ? a.frame.minX < b.frame.minX : a.frame.maxY > b.frame.maxY
        }
    }
}

extension CGRect {
    func distance(to p: CGPoint) -> CGFloat {
        let dx = max(minX - p.x, 0, p.x - maxX)
        let dy = max(minY - p.y, 0, p.y - maxY)
        return (dx * dx + dy * dy).squareRoot()
    }
}

/// Information about on-screen windows from the window server, front to back.
struct WindowInfo {
    let id: CGWindowID
    let pid: pid_t
    let frame: CGRect // AX coordinates
    let layer: Int
    let ownerName: String

    static func onScreen() -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return list.compactMap { dict in
            guard let id = dict[kCGWindowNumber as String] as? CGWindowID,
                  let pid = dict[kCGWindowOwnerPID as String] as? pid_t,
                  let boundsDict = dict[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else { return nil }
            let layer = dict[kCGWindowLayer as String] as? Int ?? 0
            let alpha = dict[kCGWindowAlpha as String] as? Double ?? 1
            guard alpha > 0.01 else { return nil }
            return WindowInfo(id: id, pid: pid, frame: bounds, layer: layer,
                              ownerName: dict[kCGWindowOwnerName as String] as? String ?? "")
        }
    }
}
