import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Records new shortcuts for the Shortcuts tab, one action at a time: click a
/// shortcut, then press the new keys. ⎋ cancels, ⌫ clears.
final class ShortcutRecording: ObservableObject {
    /// The action being recorded, if any.
    @Published private(set) var action: Action?
    private var monitor: Any?
    private let controller: AppController

    init(controller: AppController) {
        self.controller = controller
    }

    func toggle(_ action: Action) {
        let wasRecording = self.action == action
        stop()
        if !wasRecording { start(action) }
    }

    func stop() {
        guard action != nil else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        action = nil
        controller.resumeShortcuts()
    }

    private func start(_ action: Action) {
        self.action = action
        controller.suspendShortcuts()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.record(event, for: action)
            return nil
        }
    }

    private func record(_ event: NSEvent, for action: Action) {
        let flags = event.modifierFlags.intersection(KeyCombo.relevantModifiers)
        let code = Int(event.keyCode)
        if flags.isEmpty, code == kVK_Escape {
            stop()
        } else if flags.isEmpty, code == kVK_Delete || code == kVK_ForwardDelete {
            controller.settings.setCombo(nil, for: action)
            stop()
        } else if flags.isEmpty, !Self.functionKeys.contains(code) {
            // A global shortcut without a modifier would take the key from every app.
            NSSound.beep()
        } else {
            controller.settings.setCombo(KeyCombo(keyCode: UInt32(code), modifiers: flags), for: action)
            stop()
        }
    }

    private static let functionKeys: Set<Int> = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    ]
}

/// The shortcut button of one action, with a warning when another action uses the same keys.
struct ShortcutRecorder: View {
    let action: Action
    @ObservedObject var settings: AppSettings
    @ObservedObject var recording: ShortcutRecording

    var body: some View {
        let isRecording = recording.action == action
        let combo = settings.combo(for: action)
        let conflicts = combo.map { settings.conflicts(for: $0, excluding: action) } ?? []
        HStack(spacing: 6) {
            Button { recording.toggle(action) } label: {
                Text(isRecording ? "Type shortcut…" : (combo?.displayString ?? "None"))
                    .font(.system(.body, design: .rounded).monospacedDigit())
                    .frame(minWidth: 110)
                    .foregroundStyle(isRecording ? Color.accentColor : Color.primary)
            }
            .buttonStyle(.bordered)

            if !conflicts.isEmpty {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                    .help("Also used by: " + conflicts.map(\.title).joined(separator: ", "))
            }
        }
    }
}
