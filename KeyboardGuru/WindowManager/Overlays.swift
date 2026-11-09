import AppKit

func makeOverlayPanel(level: NSWindow.Level, clickThrough: Bool) -> NSPanel {
    let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.ignoresMouseEvents = clickThrough
    panel.level = level
    panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
    panel.isReleasedWhenClosed = false
    panel.hidesOnDeactivate = false
    return panel
}

// MARK: - Focus border

final class FocusBorder {
    private let panel = makeOverlayPanel(level: .floating, clickThrough: true)
    private let view = BorderView()

    init() {
        panel.contentView = view
    }

    /// `animated` glides the border from where it is (focus moved without the
    /// strip scrolling); otherwise it jumps.
    func show(aroundAX frame: CGRect, width: CGFloat, animated: Bool = false) {
        view.lineWidth = width
        let target = Geometry.cocoaRect(fromAX: frame.insetBy(dx: -width, dy: -width))
        if animated, panel.isVisible, panel.frame != target {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.9, 0.3, 1)
                panel.animator().setFrame(target, display: true)
            }
        } else if panel.frame != target {
            panel.setFrame(target, display: true)
        }
        view.needsDisplay = true
        panel.orderFrontRegardless()
    }

    func hide() { panel.orderOut(nil) }

    private final class BorderView: NSView {
        var lineWidth: CGFloat = 4
        override func draw(_ dirtyRect: NSRect) {
            let rect = bounds.insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
            let path = NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12)
            path.lineWidth = lineWidth
            NSColor.systemOrange.setStroke()
            path.stroke()
        }
    }
}

// MARK: - Dim inactive

/// Translucent black panels ordered directly above inactive windows.
final class DimOverlays {
    private var panels: [CGWindowID: NSPanel] = [:]

    func update(windows: [(id: CGWindowID, frame: CGRect)]) {
        let wanted = Set(windows.map(\.id))
        for (id, panel) in panels where !wanted.contains(id) {
            panel.orderOut(nil)
            panels[id] = nil
        }
        for w in windows {
            let panel = panels[w.id] ?? {
                let p = makeOverlayPanel(level: .normal, clickThrough: true)
                let v = NSView()
                v.wantsLayer = true
                v.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
                v.layer?.cornerRadius = 10
                p.contentView = v
                panels[w.id] = p
                return p
            }()
            panel.setFrame(Geometry.cocoaRect(fromAX: w.frame), display: false)
            panel.order(.above, relativeTo: Int(w.id))
        }
    }

    func hideAll() {
        panels.values.forEach { $0.orderOut(nil) }
        panels.removeAll()
    }
}

// MARK: - Tab bars

final class TabBars {
    static let height: CGFloat = 26

    private var panels: [ObjectIdentifier: NSPanel] = [:]

    /// `onSelect(column, index)` is called when a tab is clicked.
    func update(bars: [(column: Column, frame: CGRect)], refreshTitles: Bool = true,
                onSelect: @escaping (Column, Int) -> Void) {
        let wanted = Set(bars.map { ObjectIdentifier($0.column) })
        for (key, panel) in panels where !wanted.contains(key) {
            panel.orderOut(nil)
            panels[key] = nil
        }
        for bar in bars {
            let key = ObjectIdentifier(bar.column)
            let panel = panels[key] ?? {
                let p = makeOverlayPanel(level: .floating, clickThrough: false)
                p.contentView = TabBarView()
                panels[key] = p
                return p
            }()
            let view = panel.contentView as! TabBarView
            panel.setFrame(Geometry.cocoaRect(fromAX: bar.frame), display: true)
            // Titles are AX calls; skip them on per-frame animation updates.
            guard refreshTitles || view.titles.isEmpty else { continue }
            view.titles = bar.column.windows.map(\.title)
            view.activeIndex = bar.column.activeIndex
            let column = bar.column
            view.onSelect = { index in onSelect(column, index) }
            view.needsDisplay = true
            panel.orderFrontRegardless()
        }
    }

    func hideAll() {
        panels.values.forEach { $0.orderOut(nil) }
        panels.removeAll()
    }

    private final class TabBarView: NSView {
        var titles: [String] = []
        var activeIndex = 0
        var onSelect: ((Int) -> Void)?

        override func draw(_ dirtyRect: NSRect) {
            guard !titles.isEmpty else { return }
            let background = NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7)
            NSColor.windowBackgroundColor.withAlphaComponent(0.95).setFill()
            background.fill()
            let w = bounds.width / CGFloat(titles.count)
            for (i, title) in titles.enumerated() {
                let rect = CGRect(x: CGFloat(i) * w, y: 0, width: w, height: bounds.height).insetBy(dx: 2, dy: 2)
                if i == activeIndex {
                    NSColor.controlAccentColor.withAlphaComponent(0.35).setFill()
                    NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
                }
                let style = NSMutableParagraphStyle()
                style.alignment = .center
                style.lineBreakMode = .byTruncatingTail
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 11, weight: i == activeIndex ? .semibold : .regular),
                    .foregroundColor: NSColor.labelColor,
                    .paragraphStyle: style,
                ]
                let textRect = rect.insetBy(dx: 6, dy: (rect.height - 14) / 2)
                (title as NSString).draw(in: textRect, withAttributes: attrs)
            }
        }

        override func mouseDown(with event: NSEvent) {
            guard !titles.isEmpty else { return }
            let p = convert(event.locationInWindow, from: nil)
            let index = Int(p.x / (bounds.width / CGFloat(titles.count)))
            onSelect?(min(max(index, 0), titles.count - 1))
        }
    }
}

// MARK: - Strip indicator

/// A small map of the strip shown near the bottom of the display while you
/// navigate: one block per column, the focused one highlighted, and an outline
/// for the part currently on screen. Click a block to jump to that column.
final class StripIndicator {
    struct Block {
        let start: CGFloat      // offset from the strip start, as a fraction of the screen width
        let width: CGFloat      // fraction of the screen width
        let rows: Int           // windows stacked in the column
        let focused: Bool
    }

    private let panel = makeOverlayPanel(level: .floating, clickThrough: false)
    private let view = IndicatorView()
    private var hideWork: DispatchWorkItem?

    init() {
        panel.contentView = view
    }

    /// - viewport: start/end of the visible area, as fractions of the screen width from the strip start.
    func show(blocks: [Block], viewport: ClosedRange<CGFloat>, on screen: NSScreen, onSelect: @escaping (Int) -> Void) {
        guard !blocks.isEmpty else { hide(); return }
        view.blocks = blocks
        view.viewport = viewport
        view.onSelect = onSelect
        let unit: CGFloat = 46 // points per screen width
        let total = (blocks.last.map { $0.start + $0.width } ?? 1) * unit + 16
        let size = CGSize(width: min(max(total, 40), screen.visibleFrame.width - 40), height: 30)
        let frame = CGRect(x: screen.visibleFrame.midX - size.width / 2, y: screen.visibleFrame.minY + 14,
                           width: size.width, height: size.height)
        panel.setFrame(frame, display: true)
        view.unit = unit
        view.needsDisplay = true
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.3
                self?.panel.animator().alphaValue = 0
            }, completionHandler: { self?.panel.orderOut(nil) })
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    func hide() {
        hideWork?.cancel()
        panel.orderOut(nil)
    }

    private final class IndicatorView: NSView {
        var blocks: [Block] = []
        var viewport: ClosedRange<CGFloat> = 0...1
        var unit: CGFloat = 46
        var onSelect: ((Int) -> Void)?
        private var rects: [CGRect] = []

        override func draw(_ dirtyRect: NSRect) {
            let bg = NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9)
            NSColor.black.withAlphaComponent(0.55).setFill()
            bg.fill()

            let inner = bounds.insetBy(dx: 8, dy: 6)
            let natural = (blocks.last.map { $0.start + $0.width } ?? 1) * unit
            let scale = natural > inner.width ? inner.width / natural : 1
            rects = []
            for block in blocks {
                let x = inner.minX + block.start * unit * scale
                let w = max(block.width * unit * scale - 2, 3)
                let column = CGRect(x: x, y: inner.minY, width: w, height: inner.height)
                rects.append(column)
                let color = block.focused ? NSColor.systemOrange : NSColor.white.withAlphaComponent(0.45)
                color.setFill()
                let rowH = (column.height - CGFloat(block.rows - 1) * 2) / CGFloat(block.rows)
                for r in 0..<block.rows {
                    let row = CGRect(x: column.minX, y: column.minY + CGFloat(r) * (rowH + 2), width: w, height: rowH)
                    NSBezierPath(roundedRect: row, xRadius: 2, yRadius: 2).fill()
                }
            }
            // Visible area outline.
            let vx = inner.minX + viewport.lowerBound * unit * scale
            let vw = (viewport.upperBound - viewport.lowerBound) * unit * scale
            let outline = NSBezierPath(roundedRect: CGRect(x: vx - 2, y: inner.minY - 3, width: vw + 4, height: inner.height + 6),
                                       xRadius: 4, yRadius: 4)
            outline.lineWidth = 1.5
            NSColor.white.withAlphaComponent(0.9).setStroke()
            outline.stroke()
        }

        override func mouseDown(with event: NSEvent) {
            let p = convert(event.locationInWindow, from: nil)
            if let i = rects.firstIndex(where: { $0.minX - 2 <= p.x && p.x <= $0.maxX + 2 }) {
                onSelect?(i)
            }
        }
    }
}

// MARK: - Peek cards

/// Translucent "ghost" cards filling the free margin beside the focused column. Each
/// shows the app icon, name and window title of the neighbour that Focus left /
/// Focus right would switch to. Overlays are used rather than letting the real window
/// hang off the screen edge, because with another display on that side the window
/// would appear on the other monitor and has to be parked out of sight.
final class PeekCards {
    struct Card {
        let key: String
        /// Region to fill, AX coordinates.
        let frame: CGRect
        let pid: pid_t
        let title: String
        /// The real window is partly on screen: draw a small badge instead of filling `frame`.
        let compact: Bool
        let onSelect: () -> Void
    }

    private var panels: [String: (panel: NSPanel, view: CardView)] = [:]

    func update(cards: [Card]) {
        let wanted = Set(cards.map(\.key))
        for (key, entry) in panels where !wanted.contains(key) {
            entry.panel.orderOut(nil)
            panels[key] = nil
        }
        for card in cards {
            let entry = panels[card.key] ?? {
                let p = makeOverlayPanel(level: .floating, clickThrough: false)
                let v = CardView()
                p.contentView = v
                let e = (panel: p, view: v)
                panels[card.key] = e
                return e
            }()
            let app = NSRunningApplication(processIdentifier: card.pid)
            entry.view.icon = app?.icon
            entry.view.name = app?.localizedName ?? ""
            entry.view.title = card.title == entry.view.name ? "" : card.title
            entry.view.onSelect = card.onSelect
            var frame = card.frame
            if card.compact {
                let size = CGSize(width: min(card.frame.width - 8, 180), height: min(card.frame.height, 150))
                frame = CGRect(x: card.frame.midX - size.width / 2, y: card.frame.midY - size.height / 2,
                               width: size.width, height: size.height)
            }
            entry.panel.setFrame(Geometry.cocoaRect(fromAX: frame), display: false)
            entry.view.needsDisplay = true
            entry.panel.orderFrontRegardless()
        }
    }

    func hideAll() {
        panels.values.forEach { $0.panel.orderOut(nil) }
        panels.removeAll()
    }

    private final class CardView: NSView {
        var icon: NSImage?
        var name = ""
        var title = ""
        var onSelect: (() -> Void)?

        override func draw(_ dirtyRect: NSRect) {
            let bg = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
            NSColor.black.withAlphaComponent(0.55).setFill()
            bg.fill()
            bg.lineWidth = 1
            NSColor.white.withAlphaComponent(0.25).setStroke()
            bg.stroke()

            let contentWidth = min(bounds.width - 10, 240)
            guard contentWidth > 10 else { return }
            let iconSize = min(contentWidth, 64)
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.lineBreakMode = .byWordWrapping
            let nameAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: contentWidth < 90 ? 11 : 14, weight: .semibold),
                .foregroundColor: NSColor.white, .paragraphStyle: style,
            ]
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: contentWidth < 90 ? 9 : 11),
                .foregroundColor: NSColor.white.withAlphaComponent(0.75), .paragraphStyle: style,
            ]
            let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
            let nameH = min((name as NSString).boundingRect(with: CGSize(width: contentWidth, height: 60),
                                                            options: options, attributes: nameAttrs).height, 60)
            let titleH = title.isEmpty ? 0 : min((title as NSString).boundingRect(
                with: CGSize(width: contentWidth, height: 70), options: options, attributes: titleAttrs).height, 70)
            let total = iconSize + 8 + nameH + (titleH > 0 ? 4 + titleH : 0)
            var y = bounds.midY + total / 2   // top of the block (flipped = false, so go down)
            let x = bounds.midX - contentWidth / 2

            y -= iconSize
            icon?.draw(in: CGRect(x: bounds.midX - iconSize / 2, y: y, width: iconSize, height: iconSize))
            y -= 8 + nameH
            (name as NSString).draw(with: CGRect(x: x, y: y, width: contentWidth, height: nameH),
                                    options: options, attributes: nameAttrs)
            if titleH > 0 {
                y -= 4 + titleH
                (title as NSString).draw(with: CGRect(x: x, y: y, width: contentWidth, height: titleH),
                                         options: options, attributes: titleAttrs)
            }
        }

        override func mouseDown(with event: NSEvent) { onSelect?() }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
}
