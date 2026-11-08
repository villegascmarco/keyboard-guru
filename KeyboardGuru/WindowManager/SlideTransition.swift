import AppKit
import QuartzCore

/// A smooth horizontal slide done with snapshots instead of the real windows.
///
/// Moving real windows through the Accessibility API is slow (several ms per
/// window per frame) and the windows can't be clipped to one display. So we:
///   1. snapshot the windows that will move,
///   2. cover the display with a click-through overlay showing those snapshots
///      at their old frames, and tuck the real windows away out of sight,
///   3. let Core Animation glide the snapshots to their new frames (GPU, full
///      refresh rate, clipped to the display),
///   4. drop the real windows at their final frames and remove the overlay.
final class SlideTransition {
    struct Move {
        let window: ManagedWindow
        let from: CGRect
        let to: CGRect
    }

    var duration: CFTimeInterval = 0.24
    var onFinish: (() -> Void)?
    private(set) var isRunning = false

    private let snapshotter = WindowSnapshotter()
    private var panel: NSPanel?
    private var container: CALayer?
    private var screen: NSScreen?
    private var clip: CGRect = .zero

    private final class Track {
        let window: ManagedWindow
        let layer: CALayer
        var to: CGRect
        init(window: ManagedWindow, layer: CALayer, to: CGRect) {
            self.window = window
            self.layer = layer
            self.to = to
        }
    }

    private var tracks: [CGWindowID: Track] = [:]
    private var pending: [CGWindowID: Move] = [:]
    private var capturing = false
    private var generation = 0

    static var isAvailable: Bool { WindowSnapshotter.hasPermission }

    func prefetch() { snapshotter.prefetch() }

    /// Animates `moves` on `screen`. Moves that never touch the screen are
    /// applied straight away.
    func run(_ moves: [Move], on screen: NSScreen) {
        if isRunning, let current = self.screen, current != screen { finishNow() }
        let clip = screen.axVisibleFrame
        for m in moves {
            let id = m.window.id
            if tracks[id] == nil, pending[id] == nil, !clip.intersects(m.from), !clip.intersects(m.to) {
                m.window.element.setFrame(m.to)
                continue
            }
            let from = pending[id]?.from ?? m.from
            pending[id] = Move(window: m.window, from: from, to: m.to)
        }
        guard !pending.isEmpty, !capturing else { return }
        isRunning = true
        self.screen = screen
        self.clip = clip

        let needed = pending.values.filter { tracks[$0.window.id] == nil }
        guard !needed.isEmpty else { start(images: [:]); return }
        capturing = true
        snapshotter.capture(needed.map { ($0.window.id, $0.from.size) }, scale: screen.backingScaleFactor,
                            timeout: 0.12) { [weak self] images in
            guard let self else { return }
            self.capturing = false
            self.start(images: images)
        }
    }

    /// Lands everything immediately.
    func finishNow() {
        generation += 1
        pending.values.forEach { $0.window.element.setFrame($0.to) }
        pending.removeAll()
        tracks.values.forEach {
            $0.window.element.setFrame($0.to)
            $0.layer.removeFromSuperlayer()
        }
        tracks.removeAll()
        panel?.orderOut(nil)
        isRunning = false
    }

    // MARK: - Running

    private func start(images: [CGWindowID: CGImage]) {
        let moves = Array(pending.values)
        pending.removeAll()
        guard let screen, let container = preparePanel(on: screen) else { finishNow(); return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Freeze every in-flight snapshot where it is right now.
        for track in tracks.values {
            let current = track.layer.presentation()?.frame ?? track.layer.frame
            track.layer.removeAllAnimations()
            track.layer.frame = current
        }
        var toHide: [(track: Track, resize: Bool)] = []
        for m in moves {
            let id = m.window.id
            if let track = tracks[id] {
                track.to = m.to
                if m.from.size != m.to.size { m.window.element.setSize(m.to.size) }
            } else if let image = images[id] {
                let layer = CALayer()
                layer.contents = image
                layer.contentsGravity = .resize
                layer.contentsScale = screen.backingScaleFactor
                layer.frame = local(m.from)
                container.addSublayer(layer)
                let track = Track(window: m.window, layer: layer, to: m.to)
                tracks[id] = track
                toHide.append((track, m.from.size != m.to.size))
            } else {
                // No snapshot in time: just jump this one.
                m.window.element.setFrame(m.to)
            }
        }
        CATransaction.commit()

        guard !tracks.isEmpty else { cleanUp(generation: generation); return }

        panel?.orderFrontRegardless()
        panel?.display()
        CATransaction.flush()

        generation += 1
        let gen = generation
        // Give the overlay one frame to reach the screen before the real
        // windows disappear underneath it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
            guard let self, gen == self.generation else { return }
            for (track, resize) in toHide {
                if resize { track.window.element.setSize(track.to.size) }
                track.window.element.setPosition(self.hiddenOrigin)
            }
            self.animate(generation: gen)
        }
    }

    private func animate(generation gen: Int) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        // Ease-out: leaves quickly, settles gently.
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.22, 0.9, 0.3, 1))
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, gen == self.generation else { return }
            self.land(generation: gen)
        }
        for track in tracks.values { track.layer.frame = local(track.to) }
        CATransaction.commit()
    }

    private func land(generation gen: Int) {
        let landed = Array(tracks.values)
        tracks.removeAll()
        for track in landed { track.window.element.setFrame(track.to) }
        // Keep the snapshots up for two more frames while the real windows
        // reach the window server, so there is no flash.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) { [weak self] in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            landed.forEach { $0.layer.removeFromSuperlayer() }
            CATransaction.commit()
            self?.cleanUp(generation: gen)
        }
        snapshotter.prefetch()
    }

    private func cleanUp(generation gen: Int) {
        guard gen == generation, tracks.isEmpty, pending.isEmpty, !capturing else { return }
        panel?.orderOut(nil)
        isRunning = false
        onFinish?()
    }

    // MARK: - Geometry

    /// Where real windows wait during the slide: off the bottom-right corner
    /// of this display (as far out of view as macOS allows).
    private var hiddenOrigin: CGPoint {
        let f = screen?.axFrame ?? clip
        return CGPoint(x: f.maxX - 1, y: f.maxY - 1)
    }

    /// AX rect → overlay layer rect (container is flipped: top-left origin).
    private func local(_ r: CGRect) -> CGRect {
        r.offsetBy(dx: -clip.minX, dy: -clip.minY)
    }

    private func preparePanel(on screen: NSScreen) -> CALayer? {
        let panel = self.panel ?? {
            let p = makeOverlayPanel(level: NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1),
                                     clickThrough: true)
            let view = NSView()
            view.wantsLayer = true
            p.contentView = view
            let container = CALayer()
            container.isGeometryFlipped = true
            container.masksToBounds = true
            view.layer?.addSublayer(container)
            self.container = container
            self.panel = p
            return p
        }()
        let frame = Geometry.cocoaRect(fromAX: clip)
        if panel.frame != frame { panel.setFrame(frame, display: false) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        container?.frame = CGRect(origin: .zero, size: frame.size)
        CATransaction.commit()
        return container
    }
}
