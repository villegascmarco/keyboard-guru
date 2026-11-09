import AppKit
import ScreenCaptureKit

/// Captures still images of individual windows with ScreenCaptureKit.
/// Requires the Screen Recording permission.
final class WindowSnapshotter {
    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    static func requestPermission() {
        CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private var scWindows: [CGWindowID: SCWindow] = [:]
    private var refreshing: Task<Void, Never>?

    private final class Box {
        var images: [CGWindowID: CGImage] = [:]
        var done = false
    }

    /// Refreshes the list of shareable windows in the background.
    func prefetch() {
        guard Self.hasPermission, refreshing == nil else { return }
        refreshing = Task { @MainActor in
            await self.refreshWindows()
            self.refreshing = nil
        }
    }

    /// Captures the given windows in parallel. `completion` runs on the main
    /// thread with whatever arrived before `timeout` (possibly nothing).
    func capture(_ requests: [(id: CGWindowID, size: CGSize)], scale: CGFloat, timeout: TimeInterval,
                 completion: @escaping ([CGWindowID: CGImage]) -> Void) {
        let box = Box()
        let finish = {
            guard !box.done else { return }
            box.done = true
            completion(box.images)
        }
        guard !requests.isEmpty else { finish(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: finish)

        Task { @MainActor in
            if requests.contains(where: { self.scWindows[$0.id] == nil }) {
                await self.refreshWindows()
            }
            let jobs: [(CGWindowID, SCContentFilter, SCStreamConfiguration)] = requests.compactMap { r in
                guard let window = self.scWindows[r.id] else { return nil }
                let config = SCStreamConfiguration()
                config.width = max(1, Int(r.size.width * scale))
                config.height = max(1, Int(r.size.height * scale))
                config.showsCursor = false
                config.ignoreShadowsSingleWindow = true
                return (r.id, SCContentFilter(desktopIndependentWindow: window), config)
            }
            await withTaskGroup(of: (CGWindowID, CGImage?).self) { group in
                for (id, filter, config) in jobs {
                    group.addTask {
                        (id, try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config))
                    }
                }
                for await (id, image) in group {
                    if let image, !box.done { box.images[id] = image }
                }
            }
            finish()
        }
    }

    @MainActor
    private func refreshWindows() async {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        else { return }
        var map: [CGWindowID: SCWindow] = [:]
        for w in content.windows { map[w.windowID] = w }
        scWindows = map
    }
}
