import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Hint mode: press the shortcut, labels appear beside every clickable thing on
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
    private var scanStart = Date()
    /// Incremented on every start/cancel so a slow, outdated scan can't show stale hints.
    private var generation = 0
    private lazy var keyTap = KeyTap { [weak self] press in self?.handle(press) }
    /// AX actions block until the target app handles them; they never run on the main
    /// thread, or the next hint shortcut would be ignored.
    private static let actionQueue = DispatchQueue(label: "KeyboardGuru.hint-actions", qos: .userInitiated)

    init(settings: AppSettings) {
        self.settings = settings
    }

    /// Shows the hints, or hides them. Pressing the shortcut again while the screen is
    /// still being read keeps waiting instead of cancelling.
    func toggle() {
        guard !isScanning else { return }
        if overlay == nil { start() } else { cancel() }
    }

    private func start() {
        guard AX.isTrusted else { AX.promptIfNeeded(); return }
        guard let screen = WindowFocus.currentScreen() else { return }
        // Swallow keys from now on, so early typing isn't lost to the app. Without the
        // tap, typing a label (or Escape) would never reach us: don't show anything.
        guard keyTap.start() else { NSSound.beep(); return }
        isScanning = true
        scanStart = Date()
        generation += 1
        Log.write("hint shortcut pressed")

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
                self.present(found)
            }
        }
    }

    private func cancel() {
        isScanning = false
        generation += 1
        keyTap.stop()
        overlay?.orderOut(nil)
        overlay = nil
        targets = []
        typed = ""
    }

    private func present(_ found: [HintTarget]) {
        guard let overlay, !found.isEmpty else { cancel(); NSSound.beep(); return }
        // Reading order: top-to-bottom in 12pt bands, then left-to-right.
        let sorted = found.sorted { a, b in
            let ra = Int(a.frame.midY / 12), rb = Int(b.frame.midY / 12)
            return ra != rb ? ra < rb : a.frame.minX < b.frame.minX
        }
        let labels = HintLabeler.labels(count: sorted.count, alphabet: settings.effectiveAlphabet,
                                        minimumLength: max(1, settings.hintMinLength))
        targets = Array(zip(labels, sorted)).map { (label: $0.0, target: $0.1) }
        typed = ""
        overlay.hintView.isLoading = false
        overlay.hintView.typed = ""
        overlay.hintView.hints = targets.map { HintView.Hint(label: $0.label, frame: $0.target.frame) }
        overlay.orderFrontRegardless()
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
        case kVK_Delete:
            if !typed.isEmpty { typed.removeLast() }
            overlay?.hintView.typed = typed
        default:
            typeLabel(press)
        }
    }

    /// One more character of a label. While the screen is still being read there are
    /// no labels yet, so every key beeps.
    private func typeLabel(_ press: KeyTap.KeyPress) {
        // A press queued before the hints closed.
        guard overlay != nil else { return }
        guard let ch = press.characters.lowercased().first, settings.effectiveAlphabet.contains(ch) else {
            NSSound.beep()
            return
        }
        let candidate = typed + String(ch)
        let matches = targets.filter { $0.label.hasPrefix(candidate) }
        guard !matches.isEmpty else { NSSound.beep(); return }
        typed = candidate
        overlay?.hintView.typed = typed
        guard matches.count == 1, matches[0].label == typed else { return }

        let target = matches[0].target
        let flags = press.flags
        cancel()
        Self.actionQueue.async {
            let start = Date()
            Self.activate(target, flags: flags)
            Log.write("hint activated role=\(target.role) in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        }
    }

    // MARK: - Activation

    private static func activate(_ target: HintTarget, flags: NSEvent.ModifierFlags) {
        let center = CGPoint(x: target.frame.midX, y: target.frame.midY)
        if flags.contains(.option) {
            Mouse.warp(to: center)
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
