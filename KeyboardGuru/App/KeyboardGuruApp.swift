import SwiftUI

@main
struct KeyboardGuruApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var controller = AppController.shared

    var body: some Scene {
        // Lives only in the menu bar (LSUIElement = YES, so no Dock icon).
        MenuBarExtra("Keyboard Guru", systemImage: "keyboard") {
            MenuContent(controller: controller, settings: controller.settings)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Unit tests host inside the app: don't grab hotkeys or ask for permissions.
        guard !Self.isRunningTests else { return }
        AppController.shared.launch()
        Updater.shared.start()
    }

    static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil ||
            NSClassFromString("XCTestCase") != nil
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Put parked windows back on screen.
        guard !Self.isRunningTests else { return }
        AppController.shared.windowManager.stop()
    }
}
