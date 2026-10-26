import Foundation
import RCUCore
import RCUPaint

/// Where the canvas is on screen and how image pixels map to screen points, measured from captures of the app's own
/// window (no app-specific knowledge: a page that differs from the surrounding canvas border).
public struct CanvasViewState: Codable, Sendable, Equatable {
    /// The canvas widget area in screen points (where the page or the border colour shows).
    public var viewport: ScreenRect
    /// Image → screen: screen = origin + pointsPerPixel · image.
    public var mapping: CanvasMapping
    /// Colour of the canvas border around the page.
    public var border: [UInt8]
}

/// Visible edges of the page in screen points (nil when that edge is outside the viewport).
public struct PageEdges: Sendable, Equatable, CustomStringConvertible {
    public var left: Double?
    public var right: Double?
    public var top: Double?
    public var bottom: Double?

    public var description: String {
        func f(_ v: Double?) -> String { v.map { String(format: "%.2f", $0) } ?? "–" }
        return "left \(f(left)) right \(f(right)) top \(f(top)) bottom \(f(bottom))"
    }
}

public enum CanvasView {
    static func pixel(_ c: CapturedImage, _ x: Int, _ y: Int) -> (Double, Double, Double) {
        let i = (y * c.width + x) * 4
        return (Double(c.pixels[i]), Double(c.pixels[i + 1]), Double(c.pixels[i + 2]))
    }

    static func luma(_ c: CapturedImage, _ x: Int, _ y: Int) -> Double {
        let (r, g, b) = pixel(c, x, y)
        return 0.299 * r + 0.587 * g + 0.114 * b
    }

    static func isBorder(_ c: CapturedImage, _ x: Int, _ y: Int, _ border: [UInt8]) -> Bool {
        let (r, g, b) = pixel(c, x, y)
        return abs(r - Double(border[0])) <= 6 && abs(g - Double(border[1])) <= 6 && abs(b - Double(border[2])) <= 6
    }

    /// The whole page on a fresh (white) document: the largest near-white region, edges refined to sub-pixel precision,
    /// and the canvas viewport grown from it over the border colour. Needs the entire page to be visible.
    public static func measureWholePage(_ cap: CapturedImage, imageWidth: Int, imageHeight: Int) throws -> CanvasViewState {
        let w = cap.width, h = cap.height, step = 2
        var label = [Int32](repeating: 0, count: w * h)
        func white(_ x: Int, _ y: Int) -> Bool {
            let (r, g, b) = pixel(cap, x, y)
            return r > 245 && g > 245 && b > 245
        }
        // Among near-white regions (title bars and icons are white too), the page is the one with the document's shape.
        let aspect = Double(imageWidth) / Double(imageHeight)
        var best = (n: 0, x0: 0, y0: 0, x1: 0, y1: 0)
        var next: Int32 = 0
        for sy in Swift.stride(from: 0, to: h, by: step) {
            for sx in Swift.stride(from: 0, to: w, by: step) where label[sy * w + sx] == 0 && white(sx, sy) {
                next += 1
                var stack = [sy * w + sx]
                label[sy * w + sx] = next
                var n = 0, x0 = w, y0 = h, x1 = 0, y1 = 0
                while let p = stack.popLast() {
                    let x = p % w, y = p / w
                    n += 1
                    x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
                    for (dx, dy) in [(step, 0), (-step, 0), (0, step), (0, -step)] {
                        let nx = x + dx, ny = y + dy
                        guard nx >= 0, ny >= 0, nx < w, ny < h, label[ny * w + nx] == 0, white(nx, ny) else { continue }
                        label[ny * w + nx] = next
                        stack.append(ny * w + nx)
                    }
                }
                let bw = Double(x1 - x0 + 1), bh = Double(y1 - y0 + 1)
                let fill = Double(n) * Double(step * step) / (bw * bh)
                if bw > 60, bh > 60, abs(bw / bh - aspect) / aspect < 0.05, fill > 0.9, n > best.n { best = (n, x0, y0, x1, y1) }
            }
        }
        guard best.n > 400, best.x1 - best.x0 > 60, best.y1 - best.y0 > 60 else { throw CanvasError.calibration("no blank page visible on the canvas") }
        let mx = (best.x0 + best.x1) / 2, my = (best.y0 + best.y1) / 2
        let left = transition(cap, from: max(0, best.x0 - 6), to: best.x0 + 4, fixed: my, horizontal: true)
        let right = transition(cap, from: min(w - 1, best.x1 + 6), to: best.x1 - 4, fixed: my, horizontal: true)
        let top = transition(cap, from: max(0, best.y0 - 6), to: best.y0 + 4, fixed: mx, horizontal: false)
        let bottom = transition(cap, from: min(h - 1, best.y1 + 6), to: best.y1 - 4, fixed: mx, horizontal: false)
        let s = cap.scale
        let page = ScreenRect(x: cap.origin.x + left / s, y: cap.origin.y + top / s, width: (right - left) / s, height: (bottom - top) / s)
        // Border colour just outside the page; the viewport extends over it.
        let bx = max(0, best.x0 - 8)
        let (br, bg, bb) = pixel(cap, bx, my)
        let border = [UInt8(br), UInt8(bg), UInt8(bb)]
        var vx0 = best.x0, vx1 = best.x1, vy0 = best.y0, vy1 = best.y1
        while vx0 > 0, isBorder(cap, vx0 - 1, my, border) || vx0 > best.x0 - 8 { vx0 -= 1 }
        while vx1 < w - 1, isBorder(cap, vx1 + 1, my, border) || vx1 < best.x1 + 8 { vx1 += 1 }
        while vy0 > 0, isBorder(cap, mx, vy0 - 1, border) || vy0 > best.y0 - 8 { vy0 -= 1 }
        while vy1 < h - 1, isBorder(cap, mx, vy1 + 1, border) || vy1 < best.y1 + 8 { vy1 += 1 }
        let viewport = ScreenRect(x: cap.origin.x + Double(vx0) / s, y: cap.origin.y + Double(vy0) / s,
                                  width: Double(vx1 - vx0 + 1) / s, height: Double(vy1 - vy0 + 1) / s)
        let sx = page.width / Double(imageWidth), sy = page.height / Double(imageHeight)
        let mapping = CanvasMapping(imageWidth: imageWidth, imageHeight: imageHeight, origin: Point(x: page.x, y: page.y),
                                    pointsPerPixel: (sx + sy) / 2, orientation: .identity, aspectError: abs(sx - sy) / max(sx, sy))
        return CanvasViewState(viewport: viewport, mapping: mapping, border: border)
    }

    /// The whole page when it is already painted: all four edges where the known border colour ends.
    public static func paintedPage(_ cap: CapturedImage, viewport: ScreenRect, border: [UInt8], imageWidth: Int, imageHeight: Int) -> CanvasViewState? {
        // Scan lines must cross the page: first its rough extent, everything inside the viewport that is not border.
        let s = cap.scale
        let x0 = max(0, Int((viewport.x - cap.origin.x) * s) + 4), x1 = min(cap.width - 1, Int((viewport.maxX - cap.origin.x) * s) - 4)
        let y0 = max(0, Int((viewport.y - cap.origin.y) * s) + 4), y1 = min(cap.height - 1, Int((viewport.maxY - cap.origin.y) * s) - 4)
        guard x1 > x0 + 10, y1 > y0 + 10 else { return nil }
        var bx0 = Int.max, by0 = Int.max, bx1 = Int.min, by1 = Int.min
        for y in Swift.stride(from: y0, to: y1, by: 3) {
            for x in Swift.stride(from: x0, to: x1, by: 3) where !isBorder(cap, x, y, border) {
                bx0 = min(bx0, x); bx1 = max(bx1, x); by0 = min(by0, y); by1 = max(by1, y)
            }
        }
        guard bx1 > bx0 + 20, by1 > by0 + 20 else { return nil }
        let rough = ScreenRect(x: cap.origin.x + Double(bx0) / s, y: cap.origin.y + Double(by0) / s,
                               width: Double(bx1 - bx0) / s, height: Double(by1 - by0) / s)
        let e = visibleEdges(cap, viewport: viewport, border: border, page: rough)
        guard let l = e.left, let r = e.right, let t = e.top, let b = e.bottom, r - l > 30, b - t > 30 else { return nil }
        let sx = (r - l) / Double(imageWidth), sy = (b - t) / Double(imageHeight)
        let mapping = CanvasMapping(imageWidth: imageWidth, imageHeight: imageHeight, origin: Point(x: l, y: t),
                                    pointsPerPixel: (sx + sy) / 2, orientation: .identity, aspectError: abs(sx - sy) / max(sx, sy))
        return CanvasViewState(viewport: viewport, mapping: mapping, border: border)
    }

    /// Sub-pixel position of the luma transition between `from` (outside) and `to` (inside) along a row or column.
    static func transition(_ cap: CapturedImage, from a: Int, to b: Int, fixed: Int, horizontal: Bool) -> Double {
        func f(_ i: Int) -> Double { horizontal ? luma(cap, i, fixed) : luma(cap, fixed, i) }
        let mid = (f(a) + f(b)) / 2
        var i = a
        let dir = b > a ? 1 : -1
        while i != b {
            let n = i + dir
            if (f(i) - mid) * (f(n) - mid) <= 0, f(n) != f(i) {
                let t = (mid - f(i)) / (f(n) - f(i))
                // Pixel i covers [i, i+1): the edge between pixels lies at their shared boundary.
                return Double(i) + 0.5 + t * Double(dir)
            }
            i = n
        }
        return Double(b) + 0.5
    }

    /// Page edges visible inside the viewport: where border colour meets non-border, scanning inward from each side.
    /// `page` is where the page is expected (from the current mapping): scan lines run through it.
    public static func visibleEdges(_ cap: CapturedImage, viewport: ScreenRect, border: [UInt8], page: ScreenRect? = nil) -> PageEdges {
        let s = cap.scale
        func px(_ v: Double, _ o: Double) -> Int { Int(((v - o) * s).rounded(.down)) }
        let x0 = max(0, px(viewport.x, cap.origin.x) + 2), x1 = min(cap.width - 1, px(viewport.x + viewport.width, cap.origin.x) - 3)
        let y0 = max(0, px(viewport.y, cap.origin.y) + 2), y1 = min(cap.height - 1, px(viewport.y + viewport.height, cap.origin.y) - 3)
        guard x1 > x0 + 10, y1 > y0 + 10 else { return PageEdges() }
        // Probe several lines and take the median, so painted content touching one line cannot fool it.
        func scan(_ lines: [Int], from a: Int, to b: Int, horizontal: Bool) -> Double? {
            var hits: [Double] = []
            for line in lines {
                let dir = b > a ? 1 : -1
                func onBorder(_ i: Int) -> Bool { horizontal ? isBorder(cap, i, line, border) : isBorder(cap, line, i, border) }
                // A viewport measured a few points too large starts on the widget's frame (a tab bar's separator): the
                // border region is looked for just inside it.
                var start = a
                while start != b, abs(start - a) < Int(6 * s), !onBorder(start) { start += dir }
                guard onBorder(start) else { continue }
                var i = start
                while i != b, onBorder(i) { i += dir }
                guard i != b, abs(i - start) > 1 else { continue }
                hits.append(transition(cap, from: i - 3 * dir, to: i + 3 * dir, fixed: line, horizontal: horizontal))
            }
            guard hits.count >= max(1, lines.count / 2) else { return nil }
            return hits.sorted()[hits.count / 2]
        }
        var ry0 = y0, ry1 = y1, cx0 = x0, cx1 = x1
        if let page, let visible = page.intersection(viewport) {
            ry0 = max(y0, px(visible.y, cap.origin.y)); ry1 = min(y1, px(visible.y + visible.height, cap.origin.y))
            cx0 = max(x0, px(visible.x, cap.origin.x)); cx1 = min(x1, px(visible.x + visible.width, cap.origin.x))
        }
        let rows = (1...5).map { ry0 + (ry1 - ry0) * $0 / 6 }, cols = (1...5).map { cx0 + (cx1 - cx0) * $0 / 6 }
        var e = PageEdges()
        e.left = scan(rows, from: x0, to: x1, horizontal: true).map { cap.origin.x + $0 / s }
        e.right = scan(rows, from: x1, to: x0, horizontal: true).map { cap.origin.x + $0 / s }
        e.top = scan(cols, from: y0, to: y1, horizontal: false).map { cap.origin.y + $0 / s }
        e.bottom = scan(cols, from: y1, to: y0, horizontal: false).map { cap.origin.y + $0 / s }
        // Opposite edges in the wrong order are no page (a border-coloured strip inside it): neither is kept.
        if let l = e.left, let r = e.right, r <= l { e.left = nil; e.right = nil }
        if let t = e.top, let b = e.bottom, b <= t { e.top = nil; e.bottom = nil }
        return e
    }

    /// Corrects the mapping's origin from whichever page edges are visible (scale is known).
    public static func refine(_ mapping: CanvasMapping, with e: PageEdges) -> (CanvasMapping, corrected: (x: Bool, y: Bool)) {
        var m = mapping
        let s = mapping.pointsPerPixel
        var cx = false, cy = false
        if let l = e.left { m.origin.x = l; cx = true } else if let r = e.right { m.origin.x = r - s * Double(mapping.imageWidth); cx = true }
        if let t = e.top { m.origin.y = t; cy = true } else if let b = e.bottom { m.origin.y = b - s * Double(mapping.imageHeight); cy = true }
        return (m, (cx, cy))
    }

    /// The zoom percentage the app shows (e.g. "400,0 %" in a status bar), read by OCR from the bottom of its window.
    public static func zoomPercent(desktop: DesktopIO, app: AppRef, window: ScreenRect) async -> Double? {
        let strip = ScreenRect(x: window.x, y: window.y + window.height - 40, width: window.width, height: 40)
        guard let boxes = try? await desktop.ocr(strip, in: app) else { return nil }
        let re = try! NSRegularExpression(pattern: #"(\d{1,4}(?:[.,]\d+)?)\s?%"#)
        for box in boxes.sorted(by: { $0.frame.x > $1.frame.x }) {
            let t = box.text
            guard let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)), let r = Range(m.range(at: 1), in: t) else { continue }
            if let v = Double(t[r].replacingOccurrences(of: ",", with: ".")), v >= 1, v <= 6400 { return v }
        }
        return nil
    }
}
