import AppKit
import ApplicationServices

/// Something on screen that can be "clicked" with a hint.
struct HintTarget {
    let element: AXUIElement
    let pid: pid_t
    let role: String
    /// AX coordinates.
    let frame: CGRect
}

/// Walks the accessibility trees of the windows visible on a screen and
/// collects actionable elements.
final class HintScanner {
    private static let actionableRoles: Set<String> = [
        kAXButtonRole, "AXLink", kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole,
        kAXMenuButtonRole, kAXComboBoxRole, kAXTextFieldRole, kAXTextAreaRole, kAXSliderRole,
        kAXIncrementorRole, kAXDisclosureTriangleRole, kAXMenuBarItemRole, "AXDockItem",
        kAXRowRole, kAXColorWellRole, "AXSegmentedControl", "AXTab",
    ]

    /// Containers whose children are never interesting.
    private static let leafRoles: Set<String> = [
        kAXButtonRole, "AXLink", kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole,
        kAXMenuButtonRole, kAXTextFieldRole, kAXSliderRole, kAXIncrementorRole,
        kAXMenuBarItemRole, "AXDockItem", kAXStaticTextRole, kAXImageRole,
    ]

    private let attributeNames = [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute,
                                  kAXChildrenAttribute, kAXEnabledAttribute, kAXSubroleAttribute]

    private let maxNodesPerWindow = 6000
    private let deadline: Date
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    /// Everything the scan needs from AppKit, captured on the main thread so the
    /// scan itself can run on a background queue without touching NSScreen /
    /// AppSettings.
    struct Context {
        let screenFrame: CGRect   // AX coordinates
        let primaryFrame: CGRect  // AX coordinates of the menu-bar display
        let frontPID: pid_t?
        let allWindows: Bool
        let includeMenuBar: Bool
        let includeDock: Bool

        /// Call on the main thread.
        init(screen: NSScreen, settings: AppSettings) {
            screenFrame = screen.axFrame
            primaryFrame = NSScreen.screens.first?.axFrame ?? screen.axFrame
            frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            allWindows = settings.hintAllWindows
            includeMenuBar = settings.hintIncludeMenuBar
            includeDock = settings.hintIncludeDock
        }
    }

    /// Apps that answered slowly once are skipped for the rest of the scan, so a
    /// single hung app can't eat the whole budget (each AX call may block up to
    /// the messaging timeout).
    private var slowPIDs = Set<pid_t>()
    /// The app you're working in is never skipped, even if it is busy.
    private var frontPID: pid_t?
    /// Apps already asked to expose their accessibility tree (once per app, not per scan).
    private static var manualAccessibilityPIDs = Set<pid_t>()
    private static let lock = NSLock()
    private let slowCall: TimeInterval = 0.25
    /// AX window elements per app, fetched once per scan.
    private var windowCache: [pid_t: [CGWindowID: AXUIElement]] = [:]

    init(timeBudget: TimeInterval = 1.5) {
        deadline = Date().addingTimeInterval(timeBudget)
    }

    /// Safe to call from any thread.
    func scan(_ context: Context) -> [HintTarget] {
        let screenFrame = context.screenFrame
        let windows = WindowInfo.onScreen()
        var targets: [HintTarget] = []
        // Rectangles of windows that sit above the one being scanned (occluders).
        var occluders: [CGRect] = []
        var scannedApps = Set<pid_t>()
        let frontPID = context.frontPID
        self.frontPID = frontPID

        // If a menu is open, only its items are clickable: label just those.
        let menuOwners = Set(windows.filter { $0.layer == Int(CGWindowLevelForKey(.popUpMenuWindow)) &&
                                              $0.frame.intersects(screenFrame) }.map(\.pid))
        if !menuOwners.isEmpty {
            for pid in menuOwners where pid != ownPID {
                collectOpenMenus(pid: pid, screen: screenFrame, into: &targets)
            }
            if !targets.isEmpty { return dedupe(targets) }
        }

        // Menu bar and Dock first: they are cheap and must not be starved by a
        // slow window tree.
        if context.includeMenuBar, let pid = frontPID {
            collectMenuBar(pid: pid, screen: screenFrame, primary: context.primaryFrame, into: &targets)
        }
        if context.includeDock {
            collectDock(screen: screenFrame, into: &targets)
        }

        for info in windows {
            if Date() > deadline { break }
            guard info.pid != ownPID, !slowPIDs.contains(info.pid) else { continue }
            let visible = info.frame.intersection(screenFrame)
            guard !visible.isNull, visible.width > 20, visible.height > 20 else {
                continue
            }
            if info.layer != 0 {
                // Menu bar, Dock, floating panels: they occlude but are handled separately.
                if info.layer > 0 && info.layer < 1000 && info.ownerName != "Dock" && info.ownerName != "Window Server" {
                    occluders.append(info.frame)
                }
                continue
            }
            if !context.allWindows && info.pid != frontPID { occluders.append(info.frame); continue }

            if !scannedApps.contains(info.pid) {
                scannedApps.insert(info.pid)
                // Ask Electron / Chromium apps to expose their full tree.
                Self.lock.lock()
                let firstTime = Self.manualAccessibilityPIDs.insert(info.pid).inserted
                Self.lock.unlock()
                if firstTime {
                    timed(info.pid) { AX.app(info.pid).set("AXManualAccessibility", kCFBooleanTrue) }
                }
            }
            if let window = windowElement(info.id, pid: info.pid) {
                // Skip windows that are entirely covered.
                if !isFullyCovered(visible, by: occluders) {
                    collect(from: window, pid: info.pid, clip: visible, occluders: occluders, into: &targets)
                }
            }
            occluders.append(info.frame)
        }
        return dedupe(targets)
    }

    /// Runs an AX call and marks the app as slow if it took too long.
    @discardableResult
    private func timed<T>(_ pid: pid_t, _ body: () -> T) -> T {
        let start = Date()
        let result = body()
        if pid != frontPID, Date().timeIntervalSince(start) > slowCall { slowPIDs.insert(pid) }
        return result
    }

    private func windowElement(_ id: CGWindowID, pid: pid_t) -> AXUIElement? {
        if let cached = windowCache[pid] { return cached[id] }
        let windows: [AXUIElement] = timed(pid) { AX.app(pid).attribute(kAXWindowsAttribute) ?? [] }
        var map: [CGWindowID: AXUIElement] = [:]
        for w in windows { if let wid = w.windowID { map[wid] = w } }
        windowCache[pid] = map
        return slowPIDs.contains(pid) ? nil : map[id]
    }

    // MARK: - Open menus

    /// Items of menus that are currently open (menu bar menus, context menus,
    /// pop-up button menus, status-item menus), including open submenus.
    private func collectOpenMenus(pid: pid_t, screen: CGRect, into targets: inout [HintTarget]) {
        let app = AX.app(pid)
        var menus: [AXUIElement] = []
        // Context / pop-up menus are children of the application element.
        menus += timed(pid) { app.children }.filter { $0.role == kAXMenuRole }
        // Menu bar (and status item) menus hang off the selected bar item.
        for barAttribute in [kAXMenuBarAttribute, "AXExtrasMenuBar"] {
            guard let bar: AXUIElement = timed(pid, { app.attribute(barAttribute) }) else { continue }
            for item in timed(pid, { bar.children }) where (item.attribute(kAXSelectedAttribute) as Bool?) == true {
                menus += item.children.filter { $0.role == kAXMenuRole }
            }
        }
        // Last resort: the focused element is often inside the open menu.
        if menus.isEmpty, let focused: AXUIElement = timed(pid, { app.attribute(kAXFocusedUIElementAttribute) }) {
            var node: AXUIElement? = focused
            for _ in 0..<4 {
                guard let n = node else { break }
                if n.role == kAXMenuRole { menus.append(n); break }
                node = n.attribute(kAXParentAttribute)
            }
        }

        var queue = menus
        var seen = 0
        while !queue.isEmpty, seen < 400, Date() <= deadline {
            let menu = queue.removeFirst()
            for item in timed(pid, { menu.children }) {
                seen += 1
                let v = timed(pid) { item.attributes([kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute,
                                                     kAXEnabledAttribute, kAXTitleAttribute, kAXChildrenAttribute]) }
                guard (v[0] as? String) == kAXMenuItemRole,
                      let p = Self.axValue(v[1])?.cgPoint, let s = Self.axValue(v[2])?.cgSize,
                      s.width > 0, s.height > 0 else { continue }
                let frame = CGRect(origin: p, size: s)
                guard frame.intersects(screen) else { continue }
                let enabled = v[3] as? Bool ?? true
                let title = v[4] as? String ?? ""
                if enabled && !title.isEmpty {
                    targets.append(HintTarget(element: item, pid: pid, role: kAXMenuItemRole, frame: frame))
                }
                // An open submenu shows up as an on-screen AXMenu child.
                for child in (v[5] as? [AXUIElement] ?? []) where child.role == kAXMenuRole {
                    if let f = self.frame(of: child), f.width > 0, f.intersects(screen) { queue.append(child) }
                }
            }
        }
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        let v = element.attributes([kAXPositionAttribute, kAXSizeAttribute])
        guard let p = Self.axValue(v[0])?.cgPoint, let s = Self.axValue(v[1])?.cgSize else { return nil }
        return CGRect(origin: p, size: s)
    }

    // MARK: - Tree walking

    private func collect(from root: AXUIElement, pid: pid_t, clip: CGRect, occluders: [CGRect], into targets: inout [HintTarget]) {
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0
        var head = 0
        while head < queue.count {
            if visited >= maxNodesPerWindow || Date() > deadline || slowPIDs.contains(pid) { return }
            let (element, depth) = queue[head]
            head += 1
            visited += 1

            let values = timed(pid) { element.attributes(attributeNames) }
            let role = values[0] as? String ?? ""
            let position = Self.axValue(values[1])?.cgPoint
            let size = Self.axValue(values[2])?.cgSize
            let children = values[3] as? [AXUIElement] ?? []
            let enabled = values[4] as? Bool ?? true
            let subrole = values[5] as? String

            var frame: CGRect?
            if let position, let size { frame = CGRect(origin: position, size: size) }

            // Prune subtrees that are scrolled out of view.
            if let frame, frame.width > 0, frame.height > 0, depth > 0,
               !frame.intersects(clip) {
                continue
            }

            if depth > 0, enabled, let frame, frame.width >= 4, frame.height >= 4,
               isActionable(role: role, subrole: subrole, frame: frame) {
                let visibleRect = frame.intersection(clip)
                if !visibleRect.isNull && visibleRect.width >= 3 && visibleRect.height >= 3 {
                    let center = CGPoint(x: visibleRect.midX, y: visibleRect.midY)
                    if !occluders.contains(where: { $0.contains(center) }) {
                        targets.append(HintTarget(element: element, pid: pid, role: role, frame: visibleRect))
                    }
                }
            }

            if Self.leafRoles.contains(role) && depth > 0 { continue }
            if depth < 60 {
                for child in children { queue.append((child, depth + 1)) }
            }
        }
    }

    private func isActionable(role: String, subrole: String?, frame: CGRect) -> Bool {
        guard Self.actionableRoles.contains(role) else { return false }
        if role == kAXRowRole {
            // Rows are useful in sidebars / lists, but not giant table rows.
            return frame.height <= 80
        }
        return true
    }

    private func collectMenuBar(pid: pid_t, screen: CGRect, primary: CGRect, into targets: inout [HintTarget]) {
        guard let menuBar: AXUIElement = timed(pid, { AX.app(pid).attribute(kAXMenuBarAttribute) }),
              !slowPIDs.contains(pid) else { return }
        for item in timed(pid, { menuBar.children }) {
            if slowPIDs.contains(pid) || Date() > deadline { return }
            guard let frame = timed(pid, { frame(of: item) }), frame.width > 0 else { continue }
            // The menu bar is reported on the primary display; mirror onto this screen.
            var shifted = frame
            if !screen.contains(CGPoint(x: frame.midX, y: frame.midY)) {
                shifted.origin.x += screen.minX - primary.minX
                shifted.origin.y += screen.minY - primary.minY
            }
            targets.append(HintTarget(element: item, pid: pid, role: kAXMenuBarItemRole, frame: shifted))
        }
    }

    private func collectDock(screen: CGRect, into targets: inout [HintTarget]) {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return }
        let pid = dock.processIdentifier
        let axDock = AX.app(pid)
        for list in timed(pid, { axDock.children }) where list.role == kAXListRole {
            for item in timed(pid, { list.children }) {
                if slowPIDs.contains(pid) || Date() > deadline { return }
                guard let frame = timed(pid, { frame(of: item) }), frame.width > 0,
                      screen.contains(CGPoint(x: frame.midX, y: frame.midY)) else { continue }
                targets.append(HintTarget(element: item, pid: dock.processIdentifier, role: "AXDockItem", frame: frame))
            }
        }
    }

    // MARK: - Helpers

    private static func axValue(_ any: Any?) -> AXValue? {
        guard let any, CFGetTypeID(any as CFTypeRef) == AXValueGetTypeID() else { return nil }
        return (any as! AXValue)
    }

    private func isFullyCovered(_ rect: CGRect, by occluders: [CGRect]) -> Bool {
        occluders.contains { $0.contains(rect) }
    }

    /// Nested elements (e.g. a button inside a link) often share a position.
    private func dedupe(_ targets: [HintTarget]) -> [HintTarget] {
        var seen = Set<String>()
        var result: [HintTarget] = []
        for t in targets {
            let key = "\(Int(t.frame.midX / 6))-\(Int(t.frame.midY / 6))"
            if seen.insert(key).inserted { result.append(t) }
        }
        return result
    }
}
