import CoreGraphics
import Foundation

/// Moves the pointer and posts synthetic clicks. Points are in AX coordinates.
enum Mouse {
    enum Button { case left, right }

    static func warp(to point: CGPoint) {
        CGWarpMouseCursorPosition(point)
        // Without this the real mouse is ignored for a moment after the warp.
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    /// Clicks at `point`, then puts the pointer back where it was, so hinting stays
    /// keyboard-only.
    static func click(at point: CGPoint, button: Button, count: Int = 1) {
        let source = CGEventSource(stateID: .hidSystemState)
        let (down, up, cgButton): (CGEventType, CGEventType, CGMouseButton) = button == .left
            ? (.leftMouseDown, .leftMouseUp, .left)
            : (.rightMouseDown, .rightMouseUp, .right)
        let original = CGEvent(source: nil)?.location
        for i in 1...max(1, count) {
            let d = CGEvent(mouseEventSource: source, mouseType: down, mouseCursorPosition: point, mouseButton: cgButton)
            let u = CGEvent(mouseEventSource: source, mouseType: up, mouseCursorPosition: point, mouseButton: cgButton)
            d?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            u?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            d?.post(tap: .cghidEventTap)
            u?.post(tap: .cghidEventTap)
        }
        if let original {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { warp(to: original) }
        }
    }
}
