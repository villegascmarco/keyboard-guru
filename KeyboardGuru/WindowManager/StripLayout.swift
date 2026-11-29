import CoreGraphics

/// Pure geometry for the scrolling strip. No AX / AppKit state, so it can be unit tested.
enum StripLayout {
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

    /// - peek: when the strip overflows the screen, how much (points) of each neighbouring
    ///   column must stay visible beside the focused one, so you can see what Focus left /
    ///   Focus right would land on. Columns are capped so they leave room for that peek
    ///   (plus a gap) on both sides. Strips that fit on screen are unaffected.
    static func compute(columns: [ColumnSpec], focusedIndex: Int, currentScroll: CGFloat,
                        areaWidth: CGFloat, gap: CGFloat, centerMode: AppSettings.CenterMode,
                        centerRequested: Bool, peek: CGFloat = 0) -> Result {
        guard !columns.isEmpty else { return Result(xs: [], widths: [], requested: [], total: 0, scroll: 0) }
        var requested = columns.map {
            columnWidth(fraction: $0.fraction, isFullWidth: $0.isFullWidth, areaWidth: areaWidth, gap: gap)
        }
        let uncapped = effectiveWidths(requested, columns)
        let uncappedTotal = uncapped.reduce(0, +) + gap * CGFloat(uncapped.count - 1)
        let fi = min(max(focusedIndex, 0), columns.count - 1)
        // A full-width focused column fills the area edge to edge: no peek at all.
        let focusedFull = columns[fi].isFullWidth || columns[fi].fraction >= 0.999
        let peeking = peek > 0 && columns.count > 1 && uncappedTotal > areaWidth + 0.5 && !focusedFull
        let inset = peeking ? peek + gap : 0
        if peeking {
            let cap = max(100, (areaWidth - 2 * inset).rounded())
            requested = requested.map { min($0, cap) }
        }
        let widths = effectiveWidths(requested, columns)
        var xs: [CGFloat] = []
        var x: CGFloat = 0
        for w in widths {
            xs.append(x)
            x += w + gap
        }
        let total = max(0, x - gap)

        let fx = xs[fi], fw = widths[fi]
        // Room to keep free for a neighbour's peek; none at the ends of the strip.
        let leftInset = fi > 0 ? inset : 0
        let rightInset = fi < columns.count - 1 ? inset : 0
        let centered = fx + fw / 2 - areaWidth / 2
        var scroll = currentScroll
        if centerRequested || centerMode == .always || (centerMode == .onOverflow && total > areaWidth) {
            scroll = centered
        } else {
            if fx - leftInset < scroll { scroll = fx - leftInset }
            if fx + fw + rightInset > scroll + areaWidth { scroll = fx + fw + rightInset - areaWidth }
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
    /// spill onto a neighbouring display.
    static func placement(of rect: CGRect, area: CGRect, screenFrame: CGRect, otherScreens: [CGRect]) -> Placement {
        let fits = rect.minX >= area.minX - 1 && rect.maxX <= area.maxX + 1
        let spills = otherScreens.contains { $0.intersects(rect) }
        let partlyVisible = rect.intersects(screenFrame) && !spills
        if fits || partlyVisible { return .place }
        return .park(rect.minX < area.minX ? .left : .right)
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
