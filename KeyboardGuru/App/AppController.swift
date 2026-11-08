import AppKit
import Combine
import ServiceManagement

/// Owns the features and wires shortcuts to them.
final class AppController: ObservableObject {
    static let shared = AppController()

    let settings = AppSettings.shared
    let hints: HintController
    let windowManager: WindowManager

    @Published private(set) var isTrusted = AX.isTrusted
    @Published private(set) var windowManagerRunning = false
    @Published private(set) var failedShortcuts: [Action] = []

    private var cancellables = Set<AnyCancellable>()
    private var trustTimer: Timer?

    private init() {
        hints = HintController(settings: settings)
        windowManager = WindowManager(settings: settings)
    }

    func launch() {
        registerShortcuts()
        settings.$bindings
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.registerShortcuts() }
            .store(in: &cancellables)

        AX.promptIfNeeded()
        // Poll until the user grants Accessibility, then start what needs it.
        trustTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshTrust()
        }
        refreshTrust()
    }

    private func refreshTrust() {
        let trusted = AX.isTrusted
        if trusted != isTrusted { isTrusted = trusted }
        if trusted, !HotKeyCenter.shared.usesEventTap {
            // Shortcuts that keep working while menus are open.
            HotKeyCenter.shared.enableEventTapIfPossible()
        }
        if trusted, settings.windowManagerEnabled, !windowManager.isRunning {
            startWindowManager()
        }
    }

    // MARK: - Window manager

    func setWindowManager(enabled: Bool) {
        settings.windowManagerEnabled = enabled
        enabled ? startWindowManager() : stopWindowManager()
    }

    private func startWindowManager() {
        windowManager.start()
        windowManagerRunning = windowManager.isRunning
        registerShortcuts()
    }

    private func stopWindowManager() {
        windowManager.stop()
        windowManagerRunning = false
        registerShortcuts()
    }

    // MARK: - Shortcuts

    func registerShortcuts() {
        let center = HotKeyCenter.shared
        center.unregisterAll()
        var failed: [Action] = []
        var used = Set<KeyCombo>()
        for action in Action.allCases {
            // Window-manager shortcuts are only grabbed while it runs, so they
            // don't swallow keys the rest of the time.
            if action.requiresWindowManager && !windowManager.isRunning { continue }
            guard let combo = settings.combo(for: action), used.insert(combo).inserted else { continue }
            if !center.register(combo, handler: { [weak self] in self?.perform(action) }) {
                failed.append(action)
            }
        }
        failedShortcuts = failed
    }

    func perform(_ action: Action) {
        switch action {
        case .showHints: hints.toggle()
        case .focusNextDisplay: DisplayFocus.focus(offset: 1)
        case .focusPreviousDisplay: DisplayFocus.focus(offset: -1)
        case .toggleWindowManager: setWindowManager(enabled: !windowManager.isRunning)
        default: windowManager.perform(action)
        }
    }

    // MARK: - Launch at login

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("KeyboardGuru: launch at login failed: \(error)")
            }
            objectWillChange.send()
        }
    }
}
