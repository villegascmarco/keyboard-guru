import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Click, then press a key combination. ⎋ cancels, ⌫ clears.
struct ShortcutRecorder: View {
    let action: Action
    @ObservedObject var settings: AppSettings
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 6) {
            Button(action: toggle) {
                Text(recording ? "Type shortcut…" : (settings.combo(for: action)?.displayString ?? "None"))
                    .font(.system(.body, design: .rounded).monospacedDigit())
                    .frame(minWidth: 110)
                    .foregroundStyle(recording ? Color.accentColor : Color.primary)
            }
            .buttonStyle(.bordered)

            if let combo = settings.combo(for: action),
               !settings.conflicts(for: combo, excluding: action).isEmpty {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                    .help("Also used by: " + settings.conflicts(for: combo, excluding: action).map(\.title).joined(separator: ", "))
            }
        }
        .onDisappear(perform: stop)
    }

    private func toggle() {
        recording ? stop() : start()
    }

    private func start() {
        recording = true
        HotKeyCenter.shared.isSuspended = true
        HotKeyCenter.shared.unregisterAll() // so the combo reaches us
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(KeyCombo.relevantModifiers)
            switch Int(event.keyCode) {
            case kVK_Escape where flags.isEmpty:
                stop()
            case kVK_Delete where flags.isEmpty, kVK_ForwardDelete where flags.isEmpty:
                settings.setCombo(nil, for: action)
                stop()
            default:
                // Require a modifier unless it's a function key.
                let functionKeys: Set<Int> = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8,
                                              kVK_F9, kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15,
                                              kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
                let isFunctionKey = functionKeys.contains(Int(event.keyCode))
                guard !flags.isEmpty || isFunctionKey else { NSSound.beep(); return nil }
                settings.setCombo(KeyCombo(keyCode: UInt32(event.keyCode), modifiers: flags), for: action)
                stop()
            }
            return nil
        }
    }

    private func stop() {
        guard recording || monitor != nil else { return }
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        HotKeyCenter.shared.isSuspended = false
        AppController.shared.registerShortcuts()
    }
}
