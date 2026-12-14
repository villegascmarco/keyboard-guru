import CoreGraphics

/// Decides where each hint label goes so it doesn't hide the element it clicks.
///
/// A label is placed next to its element, not on top of it: to the left, above, below or to the
/// right, the first that is fully on screen without covering another target or another label.
/// In dense UI, it takes the outside spot that covers the least of other targets. Only when every
/// side is off screen or taken by labels does it fall back to the element's left edge, inside it.
/// Pure geometry (any consistent coordinate space), so it stays unit-testable.
enum HintPlacement {
    struct Item {
        let target: CGRect    // the element the label clicks
        let labelSize: CGSize
    }

    /// Gap between a label and its element.
    static let gap: CGFloat = 1

    static func place(_ items: [Item], in bounds: CGRect) -> [CGRect] {
        var placed: [CGRect] = []
        placed.reserveCapacity(items.count)
        for item in items {
            let t = item.target, s = item.labelSize
            let candidates = [
                // left, vertically centred
                CGRect(x: t.minX - gap - s.width, y: t.midY - s.height / 2, width: s.width, height: s.height),
                // above, left-aligned
                CGRect(x: t.minX, y: t.minY - gap - s.height, width: s.width, height: s.height),
                // below, left-aligned
                CGRect(x: t.minX, y: t.maxY + gap, width: s.width, height: s.height),
                // right, vertically centred
                CGRect(x: t.maxX + gap, y: t.midY - s.height / 2, width: s.width, height: s.height),
            ]
            // Pick the on-screen spot that doesn't hit another label and covers the least of other
            // elements (ties go to the earlier candidate). Covering a neighbour a little beats
            // covering the element itself, which is what this is all about.
            var best: (rect: CGRect, cost: CGFloat)?
            for rect in candidates where bounds.contains(rect) && !placed.contains(where: { $0.intersects(rect) }) {
                let cost = items.reduce(CGFloat(0)) { sum, other in
                    // Containers of this element (a row around a button, a web area) don't count:
                    // a label next to the button is necessarily inside them.
                    guard other.target != t, !other.target.contains(t) else { return sum }
                    let overlap = other.target.intersection(rect)
                    return overlap.isNull ? sum : sum + overlap.width * overlap.height
                }
                if best == nil || cost < best!.cost { best = (rect, cost) }
                if cost == 0 { break }
            }
            let chosen = best?.rect ?? fallback(target: t, size: s, bounds: bounds)
            placed.append(chosen)
        }
        return placed
    }

    /// Last resort: inside the element at its left edge, vertically centred, clamped on screen.
    private static func fallback(target t: CGRect, size s: CGSize, bounds: CGRect) -> CGRect {
        var x = t.minX, y = t.midY - s.height / 2
        x = min(max(x, bounds.minX), bounds.maxX - s.width)
        y = min(max(y, bounds.minY), bounds.maxY - s.height)
        return CGRect(x: x, y: y, width: s.width, height: s.height)
    }
}
