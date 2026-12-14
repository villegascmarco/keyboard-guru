import AppKit
import QuartzCore

/// Slides windows to their new frames with a short ease-out, driven by the
/// display's refresh rate.
///
/// Only the position is interpolated: a window's size (if it changes) is set
/// once up front, because resizing every frame forces the app to re-layout
/// and is far more expensive than moving it. Each frame costs one AX call
/// per animating window.
final class WindowAnimator {
    /// Kept short so the motion reads as a glide, not a wait.
    private let duration: CFTimeInterval = 0.2

    /// Called on every frame (and once at the end) so overlays can follow.
    var onFrame: (() -> Void)?
    var onFinish: (() -> Void)?

    private struct Track {
        let window: ManagedWindow
        let from: CGPoint
        let to: CGRect
        var current: CGPoint
    }

    private var tracks: [CGWindowID: Track] = [:]
    private var start: CFTimeInterval = 0
    private var link: CADisplayLink?
    /// Apps whose AXEnhancedUserInterface we switched off for the duration.
    private var enhancedUIApps = Set<pid_t>()
    // Diagnostics for the log.
    private var frames = 0
    private var axTime: CFTimeInterval = 0

    var isAnimating: Bool { !tracks.isEmpty }

    /// Frame the window is currently shown at, if it is mid-animation.
    func currentFrame(of id: CGWindowID) -> CGRect? {
        guard let t = tracks[id] else { return nil }
        return CGRect(origin: t.current, size: t.to.size)
    }

    /// Starts (or retargets) the animation of `window` to `frame`. `from` is
    /// where the window is now; an in-flight position takes precedence so a
    /// quick second key press continues smoothly from where it is.
    func animate(_ window: ManagedWindow, from: CGRect, to frame: CGRect) {
        let origin = tracks[window.id]?.current ?? from.origin
        disableEnhancedUI(window.pid)
        if from.width.rounded() != frame.width.rounded() || from.height.rounded() != frame.height.rounded() {
            window.element.setSize(frame.size)
        }
        // Restart the clock so every window in this batch moves together.
        start = CACurrentMediaTime()
        tracks[window.id] = Track(window: window, from: origin, to: frame, current: origin)
        ensureLink()
    }

    /// Jumps a window straight to `frame`, cancelling any animation on it.
    func cancel(_ id: CGWindowID) {
        tracks[id] = nil
    }

    /// Finishes every animation immediately.
    func finishAll() {
        guard isAnimating else { return }
        complete()
    }

    private func complete() {
        // Size was already applied when the animation started: only land the position.
        tracks.values.forEach { $0.window.element.setPosition($0.to.origin) }
        let count = tracks.count
        tracks.removeAll()
        stopLink()
        restoreEnhancedUI()
        if frames > 0 {
            Log.write(String(format: "animator: %d windows, %d frames in %.0f ms, AX %.1f ms/frame",
                             count, frames, (CACurrentMediaTime() - start) * 1000, axTime * 1000 / Double(frames)))
        }
        frames = 0
        axTime = 0
        onFrame?()
        onFinish?()
    }

    /// Chromium/Electron apps (and others) with AXEnhancedUserInterface on
    /// respond very slowly to moves; switch it off while animating.
    private func disableEnhancedUI(_ pid: pid_t) {
        guard !enhancedUIApps.contains(pid) else { return }
        let app = AX.app(pid)
        guard let on: Bool = app.attribute("AXEnhancedUserInterface"), on else { return }
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        enhancedUIApps.insert(pid)
    }

    private func restoreEnhancedUI() {
        for pid in enhancedUIApps {
            AXUIElementSetAttributeValue(AX.app(pid), "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        enhancedUIApps.removeAll()
    }

    // MARK: - Driving

    private func ensureLink() {
        guard link == nil else { return }
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let link = screen?.displayLink(target: self, selector: #selector(tick(_:))) else {
            finishAll()
            return
        }
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        let t = min(max((CACurrentMediaTime() - start) / duration, 0), 1)
        if t >= 1 {
            complete()
            return
        }
        let e = Self.easeOut(t)
        let axStart = CACurrentMediaTime()
        defer { frames += 1; axTime += CACurrentMediaTime() - axStart }
        for (id, var track) in tracks {
            let p = CGPoint(x: track.from.x + (track.to.minX - track.from.x) * e,
                            y: track.from.y + (track.to.minY - track.from.y) * e).rounded
            guard p != track.current else { continue }
            track.window.element.setPosition(p)
            track.current = p
            tracks[id] = track
        }
        onFrame?()
    }

    /// Ease-out cubic: quick departure, soft landing.
    private static func easeOut(_ t: Double) -> CGFloat {
        CGFloat(1 - pow(1 - t, 3))
    }
}

private extension CGPoint {
    var rounded: CGPoint { CGPoint(x: x.rounded(), y: y.rounded()) }
}
