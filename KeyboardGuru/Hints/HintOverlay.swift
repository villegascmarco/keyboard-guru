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

    var hints: [Hint] = [] { didSet { needsDisplay = true } }
    var typed: String = "" { didSet { needsDisplay = true } }
    var isLoading = false { didSet { needsDisplay = true } }
    var fontSize: CGFloat = 12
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

        for hint in hints where hint.label.hasPrefix(typed) {
            let text = NSMutableAttributedString(string: String(hint.label.prefix(typed.count)).uppercased(), attributes: typedAttrs)
            text.append(NSAttributedString(string: String(hint.label.dropFirst(typed.count)).uppercased(), attributes: restAttrs))
            let textSize = text.size()
            let padX: CGFloat = 4, padY: CGFloat = 1.5
            let w = textSize.width + padX * 2
            let h = textSize.height + padY * 2
            // Anchor to the left-centre of the element, kept inside the element when possible.
            var x = hint.frame.minX - screenAXOrigin.x
            var y = hint.frame.midY - screenAXOrigin.y - h / 2
            x = min(max(x, 0), bounds.width - w)
            y = min(max(y, 0), bounds.height - h)
            let rect = CGRect(x: x, y: y, width: w, height: h)
            let path = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3)
            fill.setFill()
            path.fill()
            stroke.setStroke()
            path.lineWidth = 1
            path.stroke()
            text.draw(at: CGPoint(x: x + padX, y: y + padY))
        }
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
