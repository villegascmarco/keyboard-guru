import AppKit
import Carbon.HIToolbox

/// System-wide shortcuts.
///
/// Two delivery mechanisms:
///  • **Event tap** (preferred, needs Accessibility): sees key presses even while
///    a menu is open — macOS suppresses ordinary hotkeys during menu tracking,
///    which made the hint shortcut "dead" right after hinting a menu.
///    The tap runs on its own thread so a busy main thread can never slow typing.
///  • **Carbon RegisterEventHotKey** (fallback before permission is granted).
final class HotKeyCenter {
    static let shared = HotKeyCenter()

    /// Registered shortcuts. Guarded by `lock`: the event tap reads them on its own thread.
    private var combos: [KeyCombo: (pausable: Bool, handler: () -> Void)] = [:]
    private var paused = false
    private let lock = NSLock()
    private var tap: CFMachPort?
    private var loggedTapFailure = false

    // Carbon fallback, main thread only.
    private var carbonRefs: [UInt32: EventHotKeyRef] = [:]
    private var carbonHandlers: [UInt32: () -> Void] = [:]
    private var nextCarbonID: UInt32 = 1
    private let signature: OSType = 0x4B47_5552 // 'KGUR'

    var usesEventTap: Bool { tap != nil }

    private init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            guard status == noErr else { return status }
            HotKeyCenter.shared.fireCarbon(hotKeyID.id)
            return noErr
        }, 1, &spec, nil, nil)
    }

    // MARK: - Registration

    /// Returns false if the shortcut couldn't be registered (only the Carbon fallback can tell).
    @discardableResult
    func register(_ combo: KeyCombo, pausable: Bool = false, handler: @escaping () -> Void) -> Bool {
        lock.withLock { combos[combo] = (pausable, handler) }
        return usesEventTap || registerCarbon(combo, handler: handler)
    }

    func unregisterAll() {
        lock.withLock { combos.removeAll() }
        unregisterCarbon()
    }

    /// While paused, pausable shortcuts go to the app in front (event tap only).
    func setPaused(_ paused: Bool) {
        lock.withLock { self.paused = paused }
    }

    /// The handler of `combo`, if it is one of ours and not paused. Hint mode asks, because its own
    /// tap swallows key presses before this one sees them.
    func handler(for combo: KeyCombo) -> (() -> Void)? {
        lock.withLock {
            guard let entry = combos[combo], !(paused && entry.pausable) else { return nil }
            return entry.handler
        }
    }

    // MARK: - Event tap

    /// Switches to the event tap once Accessibility is granted. Safe to call repeatedly.
    func enableEventTapIfPossible() {
        guard tap == nil, AX.isTrusted else { return }
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask,
                                          callback: { _, type, event, _ in
                                              HotKeyCenter.shared.handleTap(type: type, event: event)
                                          }, userInfo: nil) else {
            if !loggedTapFailure { Log.write("shortcuts: event tap unavailable, using Carbon hotkeys") }
            loggedTapFailure = true
            return
        }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopRun()
        }
        thread.name = "KeyboardGuru.shortcuts"
        thread.qualityOfService = .userInteractive
        thread.start()
        // Carbon registrations are no longer needed (and would double-fire).
        unregisterCarbon()
        Log.write("shortcuts: using event tap")
    }

    /// Runs on the tap's thread.
    private func handleTap(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown, let handler = handler(for: KeyCombo(event)) else {
            return Unmanaged.passUnretained(event)
        }
        // Auto-repeat is swallowed too, but only the first press fires: holding a
        // shortcut must not toggle it over and over.
        if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            DispatchQueue.main.async(execute: handler)
        }
        return nil
    }

    // MARK: - Carbon fallback

    private func registerCarbon(_ combo: KeyCombo, handler: @escaping () -> Void) -> Bool {
        let id = nextCarbonID
        nextCarbonID += 1
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(combo.keyCode, combo.carbonModifiers,
                                         EventHotKeyID(signature: signature, id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            Log.write("shortcuts: could not register \(combo.displayString) (status \(status))")
            return false
        }
        carbonRefs[id] = ref
        carbonHandlers[id] = handler
        return true
    }

    private func unregisterCarbon() {
        carbonRefs.values.forEach { UnregisterEventHotKey($0) }
        carbonRefs.removeAll()
        carbonHandlers.removeAll()
    }

    private func fireCarbon(_ id: UInt32) {
        guard let handler = carbonHandlers[id] else { return }
        DispatchQueue.main.async(execute: handler)
    }
}
