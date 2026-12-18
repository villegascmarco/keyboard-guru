import CoreGraphics

/// Pure geometry for the scrolling strip. No AX / AppKit state, so it can be unit tested.
enum StripLayout {
    /// When the strip scrolls to put the focused column in the middle of the screen.
    enum CenterMode: String, CaseIterable, Identifiable {
        case never, onOverflow, always
        var id: String { rawValue }
    }

    /// A window that would not take the width we asked for: `actual` is what
    /// it kept when asked for `requested` (min/max sizes, cell rounding).
    struct WidthOverride: Equatable {
        var requested: CGFloat
        var actual: CGFloat
    }

    struct ColumnSpec {
        var fraction: CGFloat
        var isFullWidth: Bool
        /// Widths the column's windows refused. When the column would ask for
        /// `requested` again, it is laid out at `actual` instead, so the next
        /// column starts where this one really ends.
        var overrides: [WidthOverride] = []
    }

    struct Result {
        /// Column left offsets within the strip.
        var xs: [CGFloat]
        /// Widths the columns occupy (what windows really take).
        var widths: [CGFloat]
        /// Widths the strip asked for before overrides; the key for `WidthOverride.requested`.
        var requested: [CGFloat]
        /// Total strip width (without trailing gap).
        var total: CGFloat
        /// New viewport offset.
        var scroll: CGFloat
    }

    enum Side: Equatable { case left, right }

    enum Placement: Equatable {
        case place
        case park(Side)
    }

    static func columnWidth(fraction: CGFloat, isFullWidth: Bool, areaWidth: CGFloat, gap: CGFloat) -> CGFloat {
        if isFullWidth { return areaWidth }
        let f = min(max(fraction, 0.05), 1)
        return max(100, ((areaWidth + gap) * f - gap).rounded())
    }

    /// Columns keep the widths they ask for: no room is reserved for neighbours. A
    /// neighbour shows only when it happens to fit in the space the others leave.
    static func compute(columns: [ColumnSpec], focusedIndex: Int, currentScroll: CGFloat,
                        areaWidth: CGFloat, gap: CGFloat, centerMode: CenterMode,
                        centerRequested: Bool) -> Result {
        guard !columns.isEmpty else { return Result(xs: [], widths: [], requested: [], total: 0, scroll: 0) }
        let requested = columns.map {
            columnWidth(fraction: $0.fraction, isFullWidth: $0.isFullWidth, areaWidth: areaWidth, gap: gap)
        }
        let fi = min(max(focusedIndex, 0), columns.count - 1)
        let widths = effectiveWidths(requested, columns)
        var xs: [CGFloat] = []
        var x: CGFloat = 0
        for w in widths {
            xs.append(x)
            x += w + gap
        }
        let total = max(0, x - gap)

        let fx = xs[fi], fw = widths[fi]
        let centered = fx + fw / 2 - areaWidth / 2
        var scroll = currentScroll
        if centerRequested || centerMode == .always || (centerMode == .onOverflow && total > areaWidth) {
            scroll = centered
        } else {
            if fx < scroll { scroll = fx }
            if fx + fw > scroll + areaWidth { scroll = fx + fw - areaWidth }
        }
        if centerMode == .never || total <= areaWidth {
            scroll = min(max(scroll, 0), max(0, total - areaWidth))
        }
        return Result(xs: xs, widths: widths, requested: requested, total: total, scroll: scroll)
    }

    /// The width each column really occupies: the widest width its windows kept
    /// when asked for exactly this requested width, else the requested width.
    private static func effectiveWidths(_ requested: [CGFloat], _ columns: [ColumnSpec]) -> [CGFloat] {
        zip(requested, columns).map { width, column in
            let kept = column.overrides.filter { abs($0.requested - width) < 1 }.map(\.actual)
            return kept.max() ?? width
        }
    }

    /// Whether a column rect (AX coordinates) is laid out normally or parked off-screen.
    /// Partly visible columns stay put, cut off by the screen edge, unless they would
    /// spill onto a display in `otherScreens` (see `offLimits`).
    static func placement(of rect: CGRect, area: CGRect, screenFrame: CGRect, otherScreens: [CGRect]) -> Placement {
        let fits = rect.minX >= area.minX - 1 && rect.maxX <= area.maxX + 1
        let spills = otherScreens.contains { $0.intersects(rect) }
        let partlyVisible = rect.intersects(screenFrame) && !spills
        if fits || partlyVisible { return .place }
        return .park(rect.minX < area.minX ? .left : .right)
    }

    /// The displays a column with these window frames must keep off, because it would show there.
    /// With separate Spaces, macOS shows a window only on the display holding most of it, cut
    /// off at the edge: a column may hang over the next display as long as that is its own one,
    /// or if its windows can be pinned to it (see `WindowPinner`).
    static func offLimits(for windows: [CGRect], screenFrame: CGRect, otherScreens: [CGRect],
                          separateSpaces: Bool, canPin: Bool) -> [CGRect] {
        guard separateSpaces else { return otherScreens }
        let staysHome = windows.allSatisfy {
            displayHolding(mostOf: $0, screenFrame: screenFrame, otherScreens: otherScreens) == nil
        }
        return staysHome || canPin ? [] : otherScreens
    }

    /// The display in `otherScreens` that holds more of `frame` than the window's own display,
    /// if any. Counts from a little less, since apps round their sizes.
    static func displayHolding(mostOf frame: CGRect, screenFrame: CGRect, otherScreens: [CGRect]) -> CGRect? {
        func area(on screen: CGRect) -> CGFloat {
            let part = frame.intersection(screen)
            return part.isNull ? 0 : part.width * part.height
        }
        let own = area(on: screenFrame)
        return otherScreens.max { area(on: $0) < area(on: $1) }.flatMap { area(on: $0) > own * 0.9 ? $0 : nil }
    }

    /// The frame a window pinned to its display can have at `frame`, while most of it lies over
    /// a display whose visible area is `visible`: AppKit makes it fit that one's height.
    static func pinnedFrame(for frame: CGRect, over visible: CGRect) -> CGRect {
        let top = max(frame.minY, visible.minY)
        let bottom = min(frame.maxY, visible.maxY)
        return CGRect(x: frame.minX, y: top, width: frame.width, height: max(bottom - top, 0))
    }

    /// Width of a parked window left showing at the screen edge.
    static let peek: CGFloat = 8

    /// Where a window whose spot on the strip is `frame` goes when parked: the same size,
    /// moved off its side of the screen with only `peek` showing. If a display sits on that
    /// side it goes off the other edge, and with displays on both sides it is tucked under a
    /// bottom corner. `frame` must carry the column's real width (overrides included): parked
    /// narrower than it keeps, a window would stick out onto the screen.
    static func parkedFrame(for frame: CGRect, side: Side, screenFrame sf: CGRect, otherScreens: [CGRect]) -> CGRect {
        let left = CGPoint(x: sf.minX - frame.width + peek, y: frame.minY)
        let right = CGPoint(x: sf.maxX - peek, y: frame.minY)
        let corners = [CGPoint(x: sf.maxX - 1, y: sf.maxY - 1), CGPoint(x: sf.minX - frame.width + 1, y: sf.maxY - 1)]
        let options = (side == .left ? [left, right] : [right, left]) + corners
        let origin = options.first { p in
            !otherScreens.contains { $0.intersects(CGRect(origin: p, size: frame.size)) }
        } ?? options[0]
        return CGRect(origin: origin, size: frame.size)
    }

    /// Heights for windows stacked in a column; they always add up to `height` (plus gaps).
    static func stackHeights(weights: [CGFloat], height: CGFloat, gap: CGFloat) -> [CGFloat] {
        guard !weights.isEmpty else { return [] }
        let clamped = weights.map { max($0, 0.1) }
        let totalWeight = clamped.reduce(0, +)
        let available = height - gap * CGFloat(weights.count - 1)
        var result: [CGFloat] = []
        var used: CGFloat = 0
        for (i, w) in clamped.enumerated() {
            if i == clamped.count - 1 {
                result.append(height - used)
            } else {
                let h = (available * w / totalWeight).rounded()
                result.append(h)
                used += h + gap
            }
        }
        return result
    }

    /// Next width preset for "Cycle width": the first preset larger than the current
    /// width, wrapping to the smallest.
    static func nextWidth(current: CGFloat, isFullWidth: Bool, presets: [CGFloat]) -> CGFloat? {
        let sorted = presets.filter { $0 > 0 && $0 <= 1 }.sorted()
        guard !sorted.isEmpty else { return nil }
        let value = isFullWidth ? 1 : current
        return sorted.first { $0 > value + 0.01 } ?? sorted[0]
    }
}
