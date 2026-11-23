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

    /// Watches the rows for up to `timeoutMs` until the highlight sits on row `index`. A first look that shows it
    /// decides at once; otherwise the rows are captured again only after their pixels changed. Without a pixel watch
    /// one look decides, and a highlight elsewhere is no verdict.
    static func confirm(_ index: Int, rows: [ScreenRect], window: UInt32?, app: AppRef, desktop: DesktopIO, timeoutMs: Int) async -> Check {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeoutMs)) * 1_000_000
        func left() -> Int {
            let now = DispatchTime.now().uptimeNanoseconds
            return now < deadline ? Int((deadline - now) / 1_000_000) : 0
        }
        guard let region = union(rows) else { return .unreadable }
        func look() async -> Int?? {
            guard let img = try? await desktop.capture(.window(app, windowId: window)) else { return nil }
            return .some(highlighted(rows, in: img))
        }
        guard let first = await look() else { return .unreadable }
        if first == index { return .confirmed }
        var last = first
        var watched = false
        while left() >= minWatchMs, !WaitHub.stopped {
            guard let watch = await startWatch(region, app: app, desktop: desktop, withinMs: left()) else {
                return watched ? (last == nil ? .unreadable : .notMoved) : .unreadable
            }
            watched = true
            // Looked at again once the watch runs: a change drawn while it started would not count against its start.
            guard let seen = await look() else {
                await watch.stop()
                return .unreadable
            }
            last = seen
            if seen == index {
                await watch.stop()
                return .confirmed
            }
            let ms = left()
            let changed = await Deadline.race(ms: ms, { await watch.wait(for: .changed, quietMs: 0, timeoutMs: ms) }, fallback: { false })
            await watch.stop()
            guard changed else { break }
            if left() < minWatchMs, !WaitHub.stopped {
                guard let seen = await look() else { return .unreadable }
                last = seen
                if seen == index { return .confirmed }
                break
            }
        }
        if WaitHub.stopped || !watched { return .unreadable }
        return last == nil ? .unreadable : .notMoved
    }

    /// Less time than this left is too little to start a capture stream and see a frame.
    static let minWatchMs = 100

    /// Starts a region watch within `withinMs`. A watch that comes up after that is stopped as soon as it exists.
    static func startWatch(_ region: ScreenRect, app: AppRef, desktop: DesktopIO, withinMs: Int) async -> (any RegionWatch)? {
        let late = LateWatch()
        return await Deadline.race(ms: withinMs, {
            guard let w = try? await desktop.watchRegion(region, app: app) else { return nil }
            return late.keep(w) ? w : nil
        }, fallback: { late.abandon(); return nil })
    }

    final class LateWatch: @unchecked Sendable {
        private let lock = NSLock()
        private var watch: (any RegionWatch)?
        private var abandoned = false
        /// False when the caller already gave up: the watch is stopped instead.
        func keep(_ w: any RegionWatch) -> Bool {
            let keep: Bool = lock.withLock {
                if abandoned { return false }
                watch = w
                return true
            }
            if !keep { Task { await w.stop() } }
            return keep
        }
        func abandon() {
            let w: (any RegionWatch)? = lock.withLock {
                abandoned = true
                return watch
            }
            if let w { Task { await w.stop() } }
        }
    }

    static func union(_ rects: [ScreenRect]) -> ScreenRect? {
        guard let first = rects.first else { return nil }
        let minX = rects.map(\.x).min() ?? first.x, minY = rects.map(\.y).min() ?? first.y
        let maxX = rects.map(\.maxX).max() ?? first.maxX, maxY = rects.map(\.maxY).max() ?? first.maxY
        return ScreenRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
