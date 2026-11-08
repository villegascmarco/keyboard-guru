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

    // Registered shortcuts (guarded by `lock`, read from the tap thread).
    private var combos: [KeyCombo: () -> Void] = [:]
    private let lock = NSLock()

    // Carbon fallback.
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var carbonHandlers: [UInt32: () -> Void] = [:]
    private var nextID: UInt32 = 1
    private var eventHandler: EventHandlerRef?
    private let signature: OSType = 0x4B47_5552 // 'KGUR'

    // Event tap.
    private var tap: CFMachPort?
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?

    /// While true, presses are ignored (used by the shortcut recorder).
    var isSuspended: Bool {
        get { lock.withLock { suspended } }
        set { lock.withLock { suspended = newValue } }
    }
    private var suspended = false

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
        }, 1, &spec, nil, &eventHandler)
    }

    // MARK: - Registration

    @discardableResult
    func register(_ combo: KeyCombo, handler: @escaping () -> Void) -> Bool {
        lock.withLock { combos[combo] = handler }
        if usesEventTap { return true }
        return registerCarbon(combo, handler: handler)
    }

    func unregisterAll() {
        lock.withLock { combos.removeAll() }
        unregisterCarbon()
    }

    /// Does `press` match a registered shortcut? Used by hint mode, whose own
    /// tap swallows keys first.
    func handler(for combo: KeyCombo) -> (() -> Void)? {
        lock.withLock { suspended ? nil : combos[combo] }
    }

    // MARK: - Event tap

    /// Switch to the event tap once Accessibility is granted. Safe to call repeatedly.
    func enableEventTapIfPossible() {
        guard tap == nil, AXIsProcessTrusted() else { return }
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask,
                                          callback: { _, type, event, _ in
                                              HotKeyCenter.shared.handleTap(type: type, event: event)
                                          }, userInfo: nil) else {
            NSLog("KeyboardGuru: shortcut event tap unavailable, using Carbon hotkeys")
            return
        }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let thread = Thread { [weak self] in
            let rl = CFRunLoopGetCurrent()
            self?.tapRunLoop = rl
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopRun()
        }
        thread.name = "KeyboardGuru.shortcuts"
        thread.qualityOfService = .userInteractive
        thread.start()
        tapThread = thread
        // Carbon registrations are no longer needed (and would double-fire).
        unregisterCarbon()
        Log.write("shortcuts: using event tap")
    }

    private func handleTap(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown else { return Unmanaged.passUnretained(event) }
        // Ignore auto-repeat so holding a shortcut doesn't toggle repeatedly.
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
            let combo = KeyCombo(event)
            return lock.withLock({ combos[combo] != nil && !suspended }) ? nil : Unmanaged.passUnretained(event)
        }
        let combo = KeyCombo(event)
        guard let handler = handler(for: combo) else { return Unmanaged.passUnretained(event) }
        DispatchQueue.main.async(execute: handler)
        return nil // swallow: the shortcut belongs to us
    }

    // MARK: - Carbon fallback

    private func registerCarbon(_ combo: KeyCombo, handler: @escaping () -> Void) -> Bool {
        let id = nextID
        nextID += 1
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(combo.keyCode, combo.carbonModifiers,
                                         EventHotKeyID(signature: signature, id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            NSLog("KeyboardGuru: could not register \(combo.displayString) (status \(status))")
            return false
        }
        refs[id] = ref
        carbonHandlers[id] = handler
        return true
    }

    private func unregisterCarbon() {
        for ref in refs.values { UnregisterEventHotKey(ref) }
        refs.removeAll()
        carbonHandlers.removeAll()
    }

    private func fireCarbon(_ id: UInt32) {
        guard !isSuspended, let handler = carbonHandlers[id] else { return }
        DispatchQueue.main.async(execute: handler)
    }
}

extension KeyCombo {
    /// Build a combo from a key-down CGEvent.
    init(_ event: CGEvent) {
        let code = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
        var flags: NSEvent.ModifierFlags = []
        let f = event.flags
        if f.contains(.maskCommand) { flags.insert(.command) }
        if f.contains(.maskAlternate) { flags.insert(.option) }
        if f.contains(.maskControl) { flags.insert(.control) }
        if f.contains(.maskShift) { flags.insert(.shift) }
        self.init(keyCode: code, modifiers: flags)
    }
}
