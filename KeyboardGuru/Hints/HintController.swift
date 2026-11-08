import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Hint mode: press the shortcut, labels appear over every clickable thing on
/// the current display, type a label to click it.
///
/// While typing the final character:
///   • no modifier → click / press
///   • ⇧ Shift     → right-click (context menu)
///   • ⌥ Option    → just move the mouse pointer there
///   • ⌘ Command   → double-click
final class HintController {
    private let settings: AppSettings
    private var overlay: HintOverlayWindow?
    private var targets: [(label: String, target: HintTarget)] = []
    private var typed = ""
    private var isScanning = false
    private static let actionQueue = DispatchQueue(label: "KeyboardGuru.hint-actions", qos: .userInitiated)
    private var scanStart = Date()
    /// Incremented on every start/cancel so a slow, outdated scan can't show stale hints.
    private var generation = 0
    private lazy var keyTap = KeyTap { [weak self] press in self?.handle(press) }

    init(settings: AppSettings) {
        self.settings = settings
    }

    var isActive: Bool { overlay != nil || isScanning }

    enum ToggleDecision: Equatable { case start, cancel, keepWaiting }

    /// Pressing the shortcut again while still scanning just keeps waiting;
    /// pressing it while hints are shown dismisses them.
    static func toggleDecision(hasOverlay: Bool, isScanning: Bool) -> ToggleDecision {
        if isScanning { return .keepWaiting }
        return hasOverlay ? .cancel : .start
    }

    func toggle() {
        switch Self.toggleDecision(hasOverlay: overlay != nil, isScanning: isScanning) {
        case .start: start()
        case .cancel: cancel()
        case .keepWaiting: break
        }
    }

    func start() {
        guard AX.isTrusted else { AX.promptIfNeeded(); return }
        guard !isActive, let screen = WindowFocus.currentScreen() else { return }
        // Never wait more than 0.5 s on an app that is busy (default is 6 s).
        AXUIElementSetMessagingTimeout(AX.systemWide, 0.5)
        isScanning = true
        scanStart = Date()
        Log.write("hint shortcut pressed")
        generation += 1
        // Start swallowing keys right away so early typing isn't lost to the app.
        keyTap.start()

        // Immediate feedback while the screen is read.
        let window = HintOverlayWindow(screen: screen)
        window.hintView.fontSize = CGFloat(settings.hintFontSize)
        window.hintView.isLoading = true
        window.orderFrontRegardless()
        overlay = window

        scan(screen: screen, generation: generation, retriesLeft: 1)
    }

    private func scan(screen: NSScreen, generation: Int, retriesLeft: Int) {
        // Snapshot AppKit state here on the main thread; the scan runs in the background.
        let context = HintScanner.Context(screen: screen, settings: settings)
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let found = HintScanner().scan(context)
            DispatchQueue.main.async {
                guard let self, self.isScanning, self.generation == generation else { return }
                // Chromium/Electron build their accessibility tree lazily the
                // first time we ask, so an empty first result is worth one retry.
                if found.isEmpty && retriesLeft > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        guard self.isScanning, self.generation == generation else { return }
                        self.scan(screen: screen, generation: generation, retriesLeft: retriesLeft - 1)
                    }
                    return
                }
                self.isScanning = false
                Log.write("hints ready: \(found.count) targets in \(Int(Date().timeIntervalSince(self.scanStart) * 1000)) ms")
                self.present(found, on: screen)
            }
        }
    }

    func cancel() {
        isScanning = false
        generation += 1
        keyTap.stop()
        overlay?.orderOut(nil)
        overlay = nil
        targets = []
        typed = ""
    }

    private func present(_ found: [HintTarget], on screen: NSScreen) {
        guard !found.isEmpty else { cancel(); NSSound.beep(); return }
        // Reading order: top-to-bottom in 12pt bands, then left-to-right.
        let sorted = found.sorted { a, b in
            let ra = Int(a.frame.midY / 12), rb = Int(b.frame.midY / 12)
            return ra != rb ? ra < rb : a.frame.minX < b.frame.minX
        }
        let labels = HintLabeler.labels(count: sorted.count, alphabet: settings.effectiveAlphabet,
                                        minimumLength: max(1, settings.hintMinLength))
        targets = Array(zip(labels, sorted)).map { (label: $0.0, target: $0.1) }

        let window = overlay ?? HintOverlayWindow(screen: screen)
        window.hintView.fontSize = CGFloat(settings.hintFontSize)
        window.hintView.isLoading = false
        window.hintView.typed = ""
        window.hintView.hints = targets.map { HintView.Hint(label: $0.label, frame: $0.target.frame) }
        window.orderFrontRegardless()
        overlay = window
        typed = ""
    }

    // MARK: - Typing

    private func handle(_ press: KeyTap.KeyPress) {
        // Our own shortcuts still work in hint mode (e.g. ⌘⇧Space again closes it).
        if !press.flags.isEmpty,
           let shortcut = HotKeyCenter.shared.handler(for: KeyCombo(keyCode: UInt32(press.keyCode), modifiers: press.flags)) {
            shortcut()
            return
        }
        switch press.keyCode {
        case kVK_Escape:
            cancel()
            return
        case kVK_Delete:
            if !typed.isEmpty { typed.removeLast() }
            overlay?.hintView.typed = typed
            return
        default:
            break
        }
        // Keys typed while still scanning: ignore everything but Escape.
        guard overlay != nil else { return }
        guard let ch = press.characters.lowercased().first,
              settings.effectiveAlphabet.contains(ch) else {
            NSSound.beep()
            return
        }
        let candidate = typed + String(ch)
        let matches = targets.filter { $0.label.hasPrefix(candidate) }
        if matches.isEmpty {
            NSSound.beep()
            return
        }
        typed = candidate
        overlay?.hintView.typed = typed
        if matches.count == 1, matches[0].label == typed {
            let target = matches[0].target
            cancel()
            let flags = press.flags
            // AX actions block until the target app handles them; never block
            // the main thread, or the next hint shortcut would be ignored.
            Self.actionQueue.async { [weak self] in
                let start = Date()
                self?.activate(target, flags: flags)
                Log.write("hint activated role=\(target.role) in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
            }
        }
    }

    // MARK: - Activation

    private func activate(_ target: HintTarget, flags: NSEvent.ModifierFlags) {
        let center = CGPoint(x: target.frame.midX, y: target.frame.midY)
        if flags.contains(.option) {
            WindowFocus.warpMouse(toAX: center)
            return
        }
        if flags.contains(.shift) {
            if !target.element.perform(kAXShowMenuAction) {
                Mouse.click(at: center, button: .right)
            }
            return
        }
        if flags.contains(.command) {
            Mouse.click(at: center, button: .left, count: 2)
            return
        }

        switch target.role {
        case kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole:
            // Clicking places the caret and focuses the window in one go.
            Mouse.click(at: center, button: .left)
        case kAXRowRole:
            if !target.element.set(kAXSelectedAttribute, kCFBooleanTrue) {
                Mouse.click(at: center, button: .left)
            }
        default:
            if !target.element.perform(kAXPressAction) {
                Mouse.click(at: center, button: .left)
            }
        }
    }
}

enum Mouse {
    enum Button { case left, right }

    static func click(at point: CGPoint, button: Button, count: Int = 1) {
        let source = CGEventSource(stateID: .hidSystemState)
        let (down, up, cgButton): (CGEventType, CGEventType, CGMouseButton) = button == .left
            ? (.leftMouseDown, .leftMouseUp, .left)
            : (.rightMouseDown, .rightMouseUp, .right)
        let original = CGEvent(source: nil)?.location
        for i in 1...max(1, count) {
            let d = CGEvent(mouseEventSource: source, mouseType: down, mouseCursorPosition: point, mouseButton: cgButton)
            let u = CGEvent(mouseEventSource: source, mouseType: up, mouseCursorPosition: point, mouseButton: cgButton)
            d?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            u?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            d?.post(tap: .cghidEventTap)
            u?.post(tap: .cghidEventTap)
        }
        // Put the pointer back where it was, so hinting stays keyboard-only.
        if let original {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                CGWarpMouseCursorPosition(original)
            }
        }
    }
}
