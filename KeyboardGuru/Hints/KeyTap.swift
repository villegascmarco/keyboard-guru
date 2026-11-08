import AppKit
import CoreGraphics

/// Temporarily captures every key press system-wide (without stealing focus
/// from the frontmost app). Requires the Accessibility permission.
final class KeyTap {
    struct KeyPress {
        let keyCode: Int
        let flags: NSEvent.ModifierFlags
        let characters: String
    }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private let onKey: (KeyPress) -> Void

    init(onKey: @escaping (KeyPress) -> Void) {
        self.onKey = onKey
    }

    var isActive: Bool { tap != nil }

    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: CGEventMask(mask),
                                          callback: { _, type, event, refcon in
                                              guard let refcon else { return Unmanaged.passUnretained(event) }
                                              let me = Unmanaged<KeyTap>.fromOpaque(refcon).takeUnretainedValue()
                                              return me.handle(type: type, event: event)
                                          }, userInfo: refcon) else {
            NSLog("KeyboardGuru: failed to create event tap (Accessibility permission?)")
            return false
        }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        source = nil
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        case .keyDown:
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            let nsEvent = NSEvent(cgEvent: event)
            let flags = nsEvent?.modifierFlags.intersection(KeyCombo.relevantModifiers) ?? []
            let chars = nsEvent?.charactersIgnoringModifiers ?? ""
            let press = KeyPress(keyCode: keyCode, flags: flags, characters: chars)
            // Handle outside the tap callback so it can safely stop the tap.
            DispatchQueue.main.async { [onKey] in onKey(press) }
            return nil
        case .keyUp:
            return nil
        default:
            return Unmanaged.passUnretained(event)
        }
    }
}
