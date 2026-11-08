import SwiftUI

struct MenuContent: View {
    @ObservedObject var controller: AppController
    @ObservedObject var settings: AppSettings

    var body: some View {
        if !controller.isTrusted {
            Button("⚠︎ Grant Accessibility Permission…") {
                AX.requestTrust()
                AX.openAccessibilitySettings()
            }
            Divider()
        }

        Button(label("Show Hints", .showHints)) { controller.perform(.showHints) }
        Button(label("Focus Next Display", .focusNextDisplay)) { controller.perform(.focusNextDisplay) }

        Divider()

        Toggle("Window Manager", isOn: Binding(
            get: { controller.windowManagerRunning },
            set: { controller.setWindowManager(enabled: $0) }
        ))
        Toggle("Focus Border", isOn: $settings.focusBorder)
        Toggle("Dim Inactive Windows", isOn: $settings.dimInactive)

        Divider()

        Button("Settings…") { SettingsWindowController.shared.show() }
            .keyboardShortcut(",")
        Button("Quit Keyboard Guru") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func label(_ title: String, _ action: Action) -> String {
        guard let combo = settings.combo(for: action) else { return title }
        return "\(title)    \(combo.displayString)"
    }
}
