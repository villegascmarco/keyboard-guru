import AppKit

/// A transparent, click-through window covering one screen that draws hint labels.
final class HintOverlayWindow: NSPanel {
    let hintView: HintView

    init(screen: NSScreen) {
        hintView = HintView(frame: CGRect(origin: .zero, size: screen.frame.size))
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        contentView = hintView
        setFrame(screen.frame, display: false)
        hintView.screenAXOrigin = screen.axFrame.origin
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class HintView: NSView {
    struct Hint {
        let label: String
        let frame: CGRect // AX coordinates
    }

    var hints: [Hint] = [] { didSet { labelRects = nil; needsDisplay = true } }
    var typed: String = "" { didSet { needsDisplay = true } }
    var isLoading = false { didSet { needsDisplay = true } }
    var fontSize: CGFloat = 12 { didSet { labelRects = nil } }
    /// Label rects in view coordinates, one per hint. Computed once per hint set (labels are
    /// monospaced, so typing doesn't change their size) so they don't move while typing.
    private var labelRects: [CGRect]?
    private static let padX: CGFloat = 4, padY: CGFloat = 1.5
    var screenAXOrigin: CGPoint = .zero

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        if isLoading {
            drawLoadingBadge()
            return
        }
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .bold)
        let typedAttrs: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: NSColor(calibratedWhite: 0.25, alpha: 0.55),
        ]
        let restAttrs: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: NSColor.black,
        ]
        let fill = NSColor(calibratedRed: 1.0, green: 0.84, blue: 0.25, alpha: 0.95)
        let stroke = NSColor(calibratedRed: 0.75, green: 0.55, blue: 0.0, alpha: 1)

        let rects = labelRects ?? computeLabelRects(font: font)
        labelRects = rects
        let padX = Self.padX, padY = Self.padY
        for (hint, rect) in zip(hints, rects) where hint.label.hasPrefix(typed) {
            let text = NSMutableAttributedString(string: String(hint.label.prefix(typed.count)).uppercased(), attributes: typedAttrs)
            text.append(NSAttributedString(string: String(hint.label.dropFirst(typed.count)).uppercased(), attributes: restAttrs))
            let x = rect.minX, y = rect.minY
            let path = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3)
            fill.setFill()
            path.fill()
            stroke.setStroke()
            path.lineWidth = 1
            path.stroke()
            text.draw(at: CGPoint(x: x + padX, y: y + padY))
        }
    }

    /// Places labels beside their elements (see `HintPlacement`) so the element stays visible.
    private func computeLabelRects(font: NSFont) -> [CGRect] {
        let items = hints.map { hint -> HintPlacement.Item in
            let size = NSAttributedString(string: hint.label.uppercased(), attributes: [.font: font]).size()
            let target = hint.frame.offsetBy(dx: -screenAXOrigin.x, dy: -screenAXOrigin.y)
            return .init(target: target, labelSize: CGSize(width: ceil(size.width) + Self.padX * 2,
                                                           height: ceil(size.height) + Self.padY * 2))
        }
        return HintPlacement.place(items, in: bounds)
    }

    /// Small pill at the top centre of the screen shown while scanning.
    private func drawLoadingBadge() {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.black,
        ]
        let text = NSAttributedString(string: "Finding targets…", attributes: attrs)
        let size = text.size()
        let rect = CGRect(x: bounds.midX - size.width / 2 - 10, y: 40, width: size.width + 20, height: size.height + 8)
        NSColor(calibratedRed: 1.0, green: 0.84, blue: 0.25, alpha: 0.95).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill()
        text.draw(at: CGPoint(x: rect.minX + 10, y: rect.minY + 4))
    }
}
