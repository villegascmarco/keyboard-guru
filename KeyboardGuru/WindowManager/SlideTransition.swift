import AppKit
import QuartzCore

/// Carousel-style slides done with snapshots instead of the real windows.
///
/// Every window has a spot on its display's strip (the "belt"). When focus
/// changes, the whole belt slides together: every window moves by the same
/// amount, entering and leaving through the side edges of the display.
///
/// Moving real windows through the Accessibility API is too slow for that
/// (several ms per window per frame) and can't be clipped to one display, so:
///   1. snapshot the windows on the belt that are, or will be, on screen,
///   2. cover the display with a click-through overlay showing the snapshots
///      at their old belt spots, and tuck the real windows away,
///   3. let Core Animation glide the snapshots to their new spots (GPU, full
///      refresh rate, clipped to the display),
///   4. drop the real windows at their final frames and remove the overlay.
/// Windows that will be pinned (see `WindowPinner`), or are now, go to their final frames
/// during step 3 already, hidden, and only show in step 4: they need time to settle there.
final class SlideTransition {
    struct Move {
        let window: ManagedWindow
        /// Belt spots (AX coordinates) before and after.
        let from: CGRect
        let to: CGRect
        /// 0 when the window isn't really shown at that end (e.g. a partly
        /// visible column that is parked), so it fades instead of popping.
        let fromAlpha: Float
        let toAlpha: Float
        /// Real frame now, and the real frame to set when the slide lands.
        let current: CGRect?
        let final: CGRect
    }

    var onFinish: (() -> Void)?
    private(set) var isRunning = false

    private let pinner: WindowPinner
    private let snapshotter = WindowSnapshotter()
    private var panel: NSPanel?
    private var container: CALayer?
    private var screen: NSScreen?
    private var clip: CGRect = .zero

    private final class Track {
        let window: ManagedWindow
        let layer: CALayer
        var to: CGRect
        var toAlpha: Float
        var final: CGRect
        init(window: ManagedWindow, layer: CALayer, to: CGRect, toAlpha: Float, final: CGRect) {
            self.window = window
            self.layer = layer
            self.to = to
            self.toAlpha = toAlpha
            self.final = final
        }
    }

    private var tracks: [CGWindowID: Track] = [:]
    private var pending: [CGWindowID: Move] = [:]
    private var pendingDuration: CFTimeInterval = 0.25
    private var pendingBounce: CGFloat?
    private var capturing = false
    private var generation = 0

    static var isAvailable: Bool { WindowSnapshotter.hasPermission }

    init(pinner: WindowPinner) {
        self.pinner = pinner
    }

    func prefetch() { snapshotter.prefetch() }

    /// Slides `moves` on `screen`. Moves that never touch the screen are
    /// applied straight away.
    func run(_ moves: [Move], on screen: NSScreen, duration: CFTimeInterval) {
        if isRunning, let current = self.screen, current != screen { finishNow() }
        let clip = screen.axVisibleFrame
        for m in moves {
            let id = m.window.id
            if tracks[id] == nil, pending[id] == nil, !clip.intersects(m.from), !clip.intersects(m.to) {
                pinner.move(m.window, to: m.final)
                continue
            }
            if let earlier = pending[id] {
                pending[id] = Move(window: m.window, from: earlier.from, to: m.to, fromAlpha: earlier.fromAlpha,
                                   toAlpha: m.toAlpha, current: earlier.current, final: m.final)
            } else {
                pending[id] = m
            }
        }
        pinner.hold(pending.values.map(\.window))
        pendingDuration = duration
        begin(on: screen, clip: clip)
    }

    /// Nudges the visible windows by `dx` and springs back: "end of the strip".
    func bounce(_ windows: [(window: ManagedWindow, frame: CGRect)], dx: CGFloat, on screen: NSScreen) {
        guard !isRunning, !windows.isEmpty else { return }
        let clip = screen.axVisibleFrame
        for (window, frame) in windows where clip.intersects(frame) {
            pending[window.id] = Move(window: window, from: frame, to: frame, fromAlpha: 1, toAlpha: 1,
                                      current: frame, final: frame)
        }
        pendingBounce = dx
        pendingDuration = 0.22
        begin(on: screen, clip: clip)
    }

    /// Lands everything immediately.
    func finishNow() {
        generation += 1
        pending.values.forEach { pinner.move($0.window, to: $0.final) }
        pending.removeAll()
        pendingBounce = nil
        tracks.values.forEach {
            pinner.move($0.window, to: $0.final)
            $0.layer.removeFromSuperlayer()
        }
        tracks.removeAll()
        container?.removeAllAnimations()
        panel?.orderOut(nil)
        isRunning = false
    }

    // MARK: - Running

    private func begin(on screen: NSScreen, clip: CGRect) {
        guard !pending.isEmpty, !capturing else { return }
        isRunning = true
        self.screen = screen
        self.clip = clip

        let needed = pending.values.filter { tracks[$0.window.id] == nil }
        guard !needed.isEmpty else { start(images: [:]); return }
        capturing = true
        let requests = needed.map { (id: $0.window.id, size: $0.current?.size ?? $0.from.size) }
        snapshotter.capture(requests, scale: screen.backingScaleFactor, timeout: 0.12) { [weak self] images in
            guard let self else { return }
            self.capturing = false
            self.start(images: images)
        }
    }

    private func start(images: [CGWindowID: CGImage]) {
        let moves = Array(pending.values)
        pending.removeAll()
        guard let screen, let container = preparePanel() else { finishNow(); return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Freeze every in-flight snapshot where it is right now, and measure
        // how far the belt still lags behind its old target.
        var lags: [CGFloat] = []
        for track in tracks.values {
            let current = track.layer.presentation()?.frame ?? track.layer.frame
            let opacity = track.layer.presentation()?.opacity ?? track.layer.opacity
            lags.append(current.minX - local(track.to).minX)
            track.layer.removeAllAnimations()
            track.layer.frame = current
            track.layer.opacity = opacity
        }
        lags.sort()
        let lag = lags.isEmpty ? 0 : lags[lags.count / 2]

        var toHide: [(window: ManagedWindow, size: CGSize?)] = []
        var toPin: [ManagedWindow] = []
        for m in moves {
            let id = m.window.id
            let resize = m.current.map { $0.size != m.final.size } ?? false
            if let track = tracks[id] {
                track.to = m.to
                track.toAlpha = m.toAlpha
                if pinner.hides(m.window) {
                    toPin.append(m.window)
                } else if track.final.size != m.final.size {
                    m.window.element.setSize(m.final.size)
                }
                track.final = m.final
            } else if let image = images[id] {
                let layer = CALayer()
                layer.contents = image
                layer.contentsGravity = .resize
                layer.contentsScale = screen.backingScaleFactor
                // New windows join a belt that may still be moving: line them up with it.
                layer.frame = local(m.from).offsetBy(dx: lag, dy: 0)
                layer.opacity = m.fromAlpha
                container.addSublayer(layer)
                tracks[id] = Track(window: m.window, layer: layer, to: m.to, toAlpha: m.toAlpha, final: m.final)
                if pinner.hides(m.window) {
                    toPin.append(m.window)
                } else if let current = m.current, screen.axFrame.insetBy(dx: -1, dy: -1).intersects(current) {
                    toHide.append((m.window, resize ? m.final.size : nil))
                } else if resize {
                    m.window.element.setSize(m.final.size)
                }
            } else {
                // No snapshot in time: just jump this one.
                pinner.move(m.window, to: m.final)
            }
        }
        CATransaction.commit()

        guard !tracks.isEmpty else { pendingBounce = nil; cleanUp(generation: generation); return }

        panel?.orderFrontRegardless()
        panel?.display()
        CATransaction.flush()

        generation += 1
        let gen = generation
        let duration = pendingDuration
        let bounce = pendingBounce
        pendingBounce = nil
        // Give the overlay one frame to reach the screen before the real
        // windows disappear underneath it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
            guard let self, gen == self.generation else { return }
            self.pinner.hide(toPin)
            for (window, size) in toHide {
                window.jump {
                    if let size { $0.setSize(size) }
                    $0.setPosition(self.hiddenOrigin)
                }
            }
            self.animate(generation: gen, duration: duration, bounce: bounce)
            for window in toPin {
                if let final = self.tracks[window.id]?.final { self.pinner.prepare(window, at: final) }
            }
        }
    }

    private func animate(generation gen: Int, duration: CFTimeInterval, bounce: CGFloat?) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        // Leaves quickly, settles gently.
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.22, 0.9, 0.3, 1))
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, gen == self.generation else { return }
            self.land(generation: gen)
        }
        for track in tracks.values {
            track.layer.frame = local(track.to)
            track.layer.opacity = track.toAlpha
        }
        if let bounce {
            let nudge = CAKeyframeAnimation(keyPath: "transform.translation.x")
            nudge.values = [0, bounce, 0]
            nudge.keyTimes = [0, 0.35, 1]
            nudge.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeInEaseOut)]
            nudge.duration = duration
            container?.add(nudge, forKey: "bounce")
        }
        CATransaction.commit()
    }

    private func land(generation gen: Int) {
        let landed = Array(tracks.values)
        tracks.removeAll()
        let wait = landed.map { pinner.move($0.window, to: $0.final) }.max() ?? 0
        // Keep the snapshots up for two more frames while the real windows
        // reach the window server, so there is no flash.
        DispatchQueue.main.asyncAfter(deadline: .now() + wait + 0.035) { [weak self] in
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

    private func preparePanel() -> CALayer? {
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
