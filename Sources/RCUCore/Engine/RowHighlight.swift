import Foundation

/// Toolkits that expose no selection for list rows (Qt item views) show it only as a highlight: the selected row's
/// background stands apart from its same-sized neighbours. A click on such a row is confirmed by that highlight.
enum RowHighlight {
    /// `el` and its row-like siblings (same role, column, size and depth, stacked without overlap), top to bottom.
    /// Narrow cells (eye or lock icons beside a name) are not rows: clicking them toggles instead of selecting.
    static func rows(of el: UIElement, in snap: Snapshot) -> [UIElement]? {
        guard ["AXGroup", "AXRow", "AXCell", "AXStaticText"].contains(el.role), !el.selected, let f = el.frame,
              f.height >= 12, f.height <= 64, f.width >= 3 * f.height else { return nil }
        let rows = snap.elements.filter { o in
            guard o.role == el.role, o.depth == el.depth, o.windowRef == el.windowRef, let g = o.frame else { return false }
            return abs(g.x - f.x) <= 1 && abs(g.width - f.width) <= 1 && abs(g.height - f.height) <= 2
        }.sorted { $0.frame!.y < $1.frame!.y }
        guard rows.count >= 3, rows.contains(where: { $0.ref == el.ref }) else { return nil }
        for (a, b) in zip(rows, rows.dropFirst()) where b.frame!.y < a.frame!.maxY - 2 { return nil }
        return rows
    }

    /// A short list (two rows) has no majority to stand apart from: the empty part of its list below the last row is
    /// the unselected background to compare with. Nil when the list has no such empty strip.
    static func shortList(of el: UIElement, in snap: Snapshot) -> (rows: [UIElement], background: ScreenRect)? {
        guard ["AXGroup", "AXRow", "AXCell", "AXStaticText"].contains(el.role), !el.selected, let f = el.frame,
              f.height >= 12, f.height <= 64, f.width >= 3 * f.height else { return nil }
        let rows = snap.elements.filter { o in
            guard o.role == el.role, o.depth == el.depth, o.windowRef == el.windowRef, let g = o.frame else { return false }
            return abs(g.x - f.x) <= 1 && abs(g.width - f.width) <= 1 && abs(g.height - f.height) <= 2
        }.sorted { $0.frame!.y < $1.frame!.y }
        guard rows.count == 2, let last = rows.last?.frame, let parent = el.parentRef.flatMap({ snap.element($0)?.frame }) else { return nil }
        let strip = ScreenRect(x: last.x, y: last.maxY + 2, width: last.width, height: last.height)
        guard parent.contains(ScreenPoint(x: strip.minX, y: strip.minY)), parent.contains(ScreenPoint(x: strip.maxX - 1, y: strip.maxY - 1)),
              !snap.elements.contains(where: { $0.frame.map { $0.intersection(strip) != nil && $0.width < parent.width } ?? false && $0.windowRef == el.windowRef })
        else { return nil }
        return (rows, strip)
    }

    /// The index of the one row whose mean colour stands clearly apart from the rest, if there is exactly one.
    static func highlighted(_ rows: [ScreenRect], in image: CapturedImage) -> Int? {
        let means = rows.compactMap { mean($0, image) }
        guard means.count == rows.count, rows.count >= 3 else { return nil }
        let median = (0..<3).map { c -> Double in
            let v = means.map { $0[c] }.sorted()
            return v[v.count / 2]
        }
        let distance = means.map { m in (0..<3).map { pow(m[$0] - median[$0], 2) }.reduce(0, +).squareRoot() }
        let order = distance.indices.sorted { distance[$0] > distance[$1] }
        guard distance[order[0]] >= 12, distance[order[1]] < distance[order[0]] / 3 else { return nil }
        return order[0]
    }

    static func mean(_ r: ScreenRect, _ img: CapturedImage) -> [Double]? {
        let x0 = max(0, Int((r.x - img.origin.x) * img.scale)), y0 = max(0, Int((r.y - img.origin.y) * img.scale))
        let x1 = min(img.width, Int((r.maxX - img.origin.x) * img.scale)), y1 = min(img.height, Int((r.maxY - img.origin.y) * img.scale))
        guard x1 - x0 >= 4, y1 - y0 >= 4 else { return nil }
        var sum = [0.0, 0.0, 0.0]
        var n = 0.0
        for y in Swift.stride(from: y0, to: y1, by: 2) {
            for x in Swift.stride(from: x0, to: x1, by: 2) {
                let i = (y * img.width + x) * 4
                sum[0] += Double(img.pixels[i]); sum[1] += Double(img.pixels[i + 1]); sum[2] += Double(img.pixels[i + 2])
                n += 1
            }
        }
        return sum.map { $0 / n }
    }

    enum Check { case confirmed, notMoved, unreadable }

    /// Watches the rows for up to `timeoutMs` until the highlight sits on row `index`.
    static func confirm(_ index: Int, rows: [ScreenRect], window: UInt32?, app: AppRef, desktop: DesktopIO, timeoutMs: Int) async -> Check {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutMs) * 1_000_000
        var last: Int?
        repeat {
            guard let img = try? await desktop.capture(.window(app, windowId: window)) else { return .unreadable }
            last = highlighted(rows, in: img)
            if last == index { return .confirmed }
            try? await Task.sleep(nanoseconds: 15_000_000)
            if WaitHub.stopped { return .unreadable }
        } while DispatchTime.now().uptimeNanoseconds < deadline
        return last == nil ? .unreadable : .notMoved
    }
}
