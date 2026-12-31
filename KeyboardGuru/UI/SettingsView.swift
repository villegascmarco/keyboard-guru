import SwiftUI

final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()
    private var window: NSWindow?
    private let recording = ShortcutRecording(controller: .shared)

    func show() {
        if window == nil {
            let view = SettingsView(controller: .shared, settings: .shared, recording: recording)
            let w = NSWindow(contentViewController: NSHostingController(rootView: view))
            w.title = "Keyboard Guru Settings"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.setContentSize(NSSize(width: 640, height: 560))
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            window = w
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    /// Closing the window mid-recording must not leave every shortcut switched off.
    func windowWillClose(_ notification: Notification) {
        recording.stop()
    }
}

struct SettingsView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var settings: AppSettings
    let recording: ShortcutRecording

    var body: some View {
        TabView {
            GeneralTab(controller: controller, settings: settings)
                .tabItem { Label("General", systemImage: "gearshape") }
            HintsTab(settings: settings)
                .tabItem { Label("Hints", systemImage: "character.cursor.ibeam") }
            WindowManagerTab(controller: controller, settings: settings)
                .tabItem { Label("Windows", systemImage: "rectangle.split.3x1") }
            ShortcutsTab(controller: controller, settings: settings, recording: recording)
                .tabItem { Label("Shortcuts", systemImage: "keyboard") }
        }
        .padding()
        .frame(minWidth: 600, minHeight: 500)
    }
}

private struct GeneralTab: View {
    @ObservedObject var controller: AppController
    @ObservedObject var settings: AppSettings
    @State private var screenRecording = WindowSnapshotter.hasPermission

    var body: some View {
        Form {
            Section("Permissions") {
                HStack {
                    Image(systemName: controller.isTrusted ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(controller.isTrusted ? .green : .red)
                    Text(controller.isTrusted ? "Accessibility access granted" : "Accessibility access is required")
                    Spacer()
                    if !controller.isTrusted {
                        Button("Open System Settings") {
                            AX.requestTrust()
                            AX.openAccessibilitySettings()
                        }
                    }
                }
                HStack {
                    Image(systemName: screenRecording ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .foregroundStyle(screenRecording ? .green : .orange)
                    Text(screenRecording ? "Screen Recording granted: windows slide smoothly"
                                         : "Screen Recording makes window slides smooth (used only for the animation)")
                    Spacer()
                    if !screenRecording {
                        Button("Allow") { WindowSnapshotter.requestPermission() }
                    }
                }
            }
            Section("Startup") {
                Toggle("Launch at login", isOn: Binding(
                    get: { controller.launchAtLogin },
                    set: { controller.launchAtLogin = $0 }
                ))
            }
            Section("Displays") {
                Toggle("Move the mouse pointer when focusing another display", isOn: $settings.moveMouseWithDisplayFocus)
            }
        }
        .formStyle(.grouped)
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            screenRecording = WindowSnapshotter.hasPermission
        }
    }
}

private struct HintsTab: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        Form {
            Section {
                TextField("Hint characters", text: $settings.hintAlphabet)
                    .font(.system(.body, design: .monospaced))
                Text("Labels are built from these characters, in this order. With \(settings.effectiveAlphabet.count) characters: up to \(settings.effectiveAlphabet.count) targets use 1 character, up to \(settings.effectiveAlphabet.count * settings.effectiveAlphabet.count) use 2, then 3…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Stepper("Minimum label length: \(settings.hintMinLength)", value: $settings.hintMinLength, in: 1...4)
                HStack {
                    Text("Label size")
                    Slider(value: $settings.hintFontSize, in: 9...22, step: 1)
                    Text("\(Int(settings.hintFontSize)) pt").monospacedDigit()
                }
            } header: {
                Text("Labels")
            }
            Section("What gets labelled") {
                Toggle("Every visible window on the display (not only the frontmost app)", isOn: $settings.hintAllWindows)
                Toggle("Menu bar of the frontmost app", isOn: $settings.hintIncludeMenuBar)
                Toggle("Dock", isOn: $settings.hintIncludeDock)
            }
            Section("While typing the last character") {
                Text("Plain key: click · ⇧ Shift: right-click · ⌘ Command: double-click · ⌥ Option: move pointer only · ⌫ undo a character · ⎋ cancel")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct WindowManagerTab: View {
    @ObservedObject var controller: AppController
    @ObservedObject var settings: AppSettings
    @State private var presetsText = ""
    @State private var floatingText = ""
    @State private var screens = NSScreen.ordered

    var body: some View {
        Form {
            Section {
                Toggle("Enable window manager", isOn: Binding(
                    get: { controller.windowManagerRunning },
                    set: { controller.setWindowManager(enabled: $0) }
                ))
                Text("Windows are laid out as columns on a horizontal strip per display. The strip scrolls to keep the focused window in view.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Use the window manager on") {
                ForEach(Array(screens.enumerated()), id: \.element.displayID) { index, screen in
                    if let uuid = screen.displayUUID {
                        Toggle(isOn: Binding(
                            get: { settings.usesWindowManager(on: uuid) },
                            set: { settings.setUsesWindowManager($0, on: uuid) }
                        )) {
                            Text(screen.localizedName)
                            Text(detail(of: screen, at: index))
                        }
                    }
                }
                Text(screens.contains { settings.usesWindowManager(on: $0.displayUUID) }
                     ? "Windows on the other displays are left alone. Hints work on every display."
                     : "No display selected, so windows won't be arranged. Hints still work.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
                screens = NSScreen.ordered
            }
            Section("Size") {
                TextField("Width presets (%)", text: $presetsText)
                    .onSubmit(savePresets)
                    .onAppear {
                        presetsText = settings.widthPresets.map { String(Int(($0 * 100).rounded())) }.joined(separator: ", ")
                    }
                Text("Comma separated, used by Cycle width. Press ↩ to apply.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text("New window width")
                    Slider(value: $settings.defaultWidth, in: 0.2...1, step: 0.05)
                    Text("\(Int(settings.defaultWidth * 100))%").monospacedDigit().frame(width: 44)
                }
                HStack {
                    Text("Gap between windows")
                    Slider(value: $settings.gap, in: 0...40, step: 1)
                    Text("\(Int(settings.gap)) pt").monospacedDigit().frame(width: 44)
                }
                HStack {
                    Text("Gap at screen edges")
                    Slider(value: $settings.outerGap, in: 0...40, step: 1)
                    Text("\(Int(settings.outerGap)) pt").monospacedDigit().frame(width: 44)
                }
                Picker("Centre focused column", selection: $settings.centerMode) {
                    ForEach(StripLayout.CenterMode.allCases) { Text($0.title).tag($0) }
                }
            }
            Section("Appearance") {
                Toggle("Focus border", isOn: $settings.focusBorder)
                if settings.focusBorder {
                    HStack {
                        Text("Border width")
                        Slider(value: $settings.focusBorderWidth, in: 1...10, step: 1)
                        Text("\(Int(settings.focusBorderWidth)) pt").monospacedDigit().frame(width: 44)
                    }
                }
                Toggle("Dim inactive windows", isOn: $settings.dimInactive)
                Toggle("Mouse follows focus", isOn: $settings.mouseFollowsFocus)
                Toggle("Animate window movement", isOn: $settings.animateWindows)
            }
            Section("Floating apps") {
                TextField("Bundle identifiers", text: $floatingText, axis: .vertical)
                    .font(.system(.body, design: .monospaced))
                    .onSubmit(saveFloating)
                    .onAppear { floatingText = settings.floatingBundleIDs.joined(separator: "\n") }
                HStack {
                    Text("One per line. These apps are never tiled.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Add frontmost app", action: addFrontmostApp)
                        .help("Adds the app whose window is right behind this one")
                    Button("Apply", action: saveFloating)
                }
            }
        }
        .formStyle(.grouped)
    }

    /// Tells displays of the same model apart.
    private func detail(of screen: NSScreen, at index: Int) -> String {
        var parts = ["\(Int(screen.frame.width)) × \(Int(screen.frame.height))"]
        let sideBySide = zip(screens, screens.dropFirst()).allSatisfy { $0.frame.maxX <= $1.frame.minX + 1 }
        if sideBySide, screens.count > 1 {
            switch index {
            case 0: parts.insert("Left", at: 0)
            case screens.count - 1: parts.insert("Right", at: 0)
            default: parts.insert(screens.count == 3 ? "Middle" : "\(index + 1) of \(screens.count) from the left", at: 0)
            }
        }
        if screen == NSScreen.screens.first { parts.append("main display") }
        return parts.joined(separator: " · ")
    }

    private func savePresets() {
        let values = presetsText.split(whereSeparator: { $0 == "," || $0 == " " })
            .compactMap { Double($0) }
            .map { $0 > 1 ? $0 / 100 : $0 }
            .filter { $0 > 0 && $0 <= 1 }
        if !values.isEmpty { settings.widthPresets = values.sorted() }
    }

    private var floatingIDs: [String] {
        floatingText.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func saveFloating() {
        settings.floatingBundleIDs = floatingIDs
    }

    /// This window is in front while the button is clicked, so "frontmost" means the
    /// app the user was in just before.
    private func addFrontmostApp() {
        guard let id = WindowFocus.lastOtherApp()?.bundleIdentifier else { NSSound.beep(); return }
        if !floatingIDs.contains(id) { floatingText += (floatingText.isEmpty ? "" : "\n") + id }
        saveFloating()
    }
}

private struct ShortcutsTab: View {
    @ObservedObject var controller: AppController
    @ObservedObject var settings: AppSettings
    let recording: ShortcutRecording

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !controller.failedShortcuts.isEmpty {
                Label("Couldn't register: \(controller.failedShortcuts.map(\.title).joined(separator: ", ")). Another app may already use them.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .font(.caption)
            }
            Form {
                ForEach(Action.Group.allCases, id: \.self) { group in
                    Section(group.rawValue) {
                        ForEach(Action.allCases.filter { $0.group == group }) { action in
                            HStack {
                                Text(action.title)
                                Spacer()
                                ShortcutRecorder(action: action, settings: settings, recording: recording)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Text("Click a shortcut, then press the new keys. ⌫ clears, ⎋ cancels. Window shortcuts are active only while the window manager runs.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Restore defaults") { settings.resetBindings() }
            }
        }
        .onDisappear { recording.stop() }
    }
}

private extension StripLayout.CenterMode {
    var title: String {
        switch self {
        case .never: return "Never"
        case .onOverflow: return "When the strip overflows"
        case .always: return "Always"
        }
    }
}
