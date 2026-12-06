import Foundation

/// One cubic Bezier curve segment defined by endpoints `p0`, `p3` and control handles `c1`, `c2`.
public struct CubicSegment: Codable, Hashable, Sendable {
    public var p0: ScreenPoint
    public var c1: ScreenPoint
    public var c2: ScreenPoint
    public var p3: ScreenPoint

    public init(p0: ScreenPoint, c1: ScreenPoint, c2: ScreenPoint, p3: ScreenPoint) {
        self.p0 = p0
        self.c1 = c1
        self.c2 = c2
        self.p3 = p3
    }

    /// Evaluates the cubic Bezier at parameter `t` in `0...1`.
    public func evaluate(at t: Double) -> ScreenPoint {
        let u = 1.0 - t
        let uu = u * u
        let tt = t * t
        let b0 = uu * u
        let b1 = 3.0 * uu * t
        let b2 = 3.0 * u * tt
        let b3 = tt * t
        return ScreenPoint(
            x: b0 * p0.x + b1 * c1.x + b2 * c2.x + b3 * p3.x,
            y: b0 * p0.y + b1 * c1.y + b2 * c2.y + b3 * p3.y
        )
    }

    /// First derivative `Q'(t)` at parameter `t`.
    public func derivative(at t: Double) -> ScreenPoint {
        let u = 1.0 - t
        let b0 = 3.0 * u * u
        let b1 = 6.0 * u * t
        let b2 = 3.0 * t * t
        return ScreenPoint(
            x: b0 * (c1.x - p0.x) + b1 * (c2.x - c1.x) + b2 * (p3.x - c2.x),
            y: b0 * (c1.y - p0.y) + b1 * (c2.y - c1.y) + b2 * (p3.y - c2.y)
        )
    }

    /// Second derivative `Q''(t)` at parameter `t`.
    public func secondDerivative(at t: Double) -> ScreenPoint {
        let u = 1.0 - t
        let b0 = 6.0 * u
        let b1 = 6.0 * t
        return ScreenPoint(
            x: b0 * (c2.x - 2.0 * c1.x + p0.x) + b1 * (p3.x - 2.0 * c2.x + c1.x),
            y: b0 * (c2.y - 2.0 * c1.y + p0.y) + b1 * (p3.y - 2.0 * c2.y + c1.y)
        )
    }
}

/// Pure-Foundation polyline simplification, corner detection, Philip Schneider least-squares
/// cubic Bezier fitting, spatial stroke ordering, SVG export, and `Stroke` conversion.
public enum CurveFitter {

    // MARK: - 1. Ramer-Douglas-Peucker Simplification

    /// Returns the kept point indices of an iterative Ramer-Douglas-Peucker simplification within perpendicular tolerance `epsilon`.
    public static func rdpSimplifyIndices(_ points: [ScreenPoint], epsilon: Double) -> [Int] {
        guard points.count > 2, epsilon > 0 else { return Array(points.indices) }

        let epsSq = epsilon * epsilon
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true

        var stack: [(Int, Int)] = [(0, points.count - 1)]
        while let (start, end) = stack.popLast() {
            if end <= start + 1 { continue }
            let a = points[start]
            let b = points[end]
            var maxDistSq = -1.0
            var maxIdx = start

            for i in (start + 1)..<end {
                let dSq = pointToSegmentDistanceSq(points[i], a, b)
                if dSq > maxDistSq {
                    maxDistSq = dSq
                    maxIdx = i
                }
            }

            if maxDistSq > epsSq {
                keep[maxIdx] = true
                stack.append((start, maxIdx))
                stack.append((maxIdx, end))
            }
        }

        var result: [Int] = []
        result.reserveCapacity(points.count)
        for i in points.indices where keep[i] {
            result.append(i)
        }
        return result
    }

    /// Simplifies a polyline with iterative Ramer-Douglas-Peucker within perpendicular tolerance `epsilon`.
    public static func rdpSimplify(_ points: [ScreenPoint], epsilon: Double) -> [ScreenPoint] {
        guard points.count > 2, epsilon > 0 else { return points }
        return rdpSimplifyIndices(points, epsilon: epsilon).map { points[$0] }
    }

    // MARK: - 2. Corner Splitting

    /// Splits a polyline into sub-polylines wherever the turning angle exceeds `angleThresholdDeg`.
    /// Each corner vertex is shared as the end of the preceding segment and start of the next.
    public static func splitAtCorners(_ points: [ScreenPoint], angleThresholdDeg: Double = 45) -> [[ScreenPoint]] {
        let cleaned = deduplicateConsecutive(points)
        guard cleaned.count >= 3 else {
            return cleaned.isEmpty ? [] : [cleaned]
        }

        let cosThreshold = cos(angleThresholdDeg * .pi / 180.0)
        var pieces: [[ScreenPoint]] = []
        var start = 0

        for i in 1..<(cleaned.count - 1) {
            let v1x = cleaned[i].x - cleaned[i - 1].x
            let v1y = cleaned[i].y - cleaned[i - 1].y
            let v2x = cleaned[i + 1].x - cleaned[i].x
            let v2y = cleaned[i + 1].y - cleaned[i].y
            let len1 = hypot(v1x, v1y)
            let len2 = hypot(v2x, v2y)
            guard len1 > 1e-9, len2 > 1e-9 else { continue }

            // Dot product of incoming unit direction and outgoing unit direction:
            // 1.0 = straight (0° turn), 0.0 = 90° turn, -1.0 = 180° reversal.
            let cosAngle = max(-1.0, min(1.0, (v1x * v2x + v1y * v2y) / (len1 * len2)))
            if cosAngle < cosThreshold {
                pieces.append(Array(cleaned[start...i]))
                start = i
            }
        }

        if start < cleaned.count - 1 {
            pieces.append(Array(cleaned[start..<cleaned.count]))
        } else if pieces.isEmpty {
            pieces.append(cleaned)
        }
        return pieces
    }

    // MARK: - 3. Philip Schneider Least-Squares Cubic Bezier Fitter

    /// Fits a sequence of cubic Bezier segments to `points` within maximum Euclidean error `tolerance`
    /// using Philip Schneider's chord-length parameterization + Newton-Raphson reparameterization.
    public static func fitCubicBeziers(_ points: [ScreenPoint], tolerance: Double = 1.2) -> [CubicSegment] {
        let d = deduplicateConsecutive(points)
        guard d.count >= 2 else { return [] }
        if d.count == 2 {
            return [linearCubic(from: d[0], to: d[1])]
        }

        let tol = max(1e-4, tolerance)
        let errorSq = tol * tol
        let tHat1 = computeLeftTangent(d, at: 0)
        let tHat2 = computeRightTangent(d, at: d.count - 1)

        var out: [CubicSegment] = []
        fitCubic(d, first: 0, last: d.count - 1, tHat1: tHat1, tHat2: tHat2, errorSq: errorSq, out: &out, depth: 0)
        return out
    }

    private static let maxReparamIterations = 4
    private static let maxFitRecursionDepth = 24

    private static func fitCubic(
        _ d: [ScreenPoint],
        first: Int,
        last: Int,
        tHat1: ScreenPoint,
        tHat2: ScreenPoint,
        errorSq: Double,
        out: inout [CubicSegment],
        depth: Int
    ) {
        let nPts = last - first + 1
        if nPts == 2 {
            let dist = d[first].distance(to: d[last]) / 3.0
            out.append(CubicSegment(
                p0: d[first],
                c1: add(d[first], scale(tHat1, dist)),
                c2: add(d[last], scale(tHat2, dist)),
                p3: d[last]
            ))
            return
        }

        var u = chordLengthParameterize(d, first: first, last: last)
        var bez = generateBezier(d, first: first, last: last, uPrime: u, tHat1: tHat1, tHat2: tHat2)
        var (maxErrorSq, splitPoint) = computeMaxError(d, first: first, last: last, bez: bez, u: u)

        if maxErrorSq <= errorSq || depth >= maxFitRecursionDepth {
            out.append(bez)
            return
        }

        let iterationErrorSq = max(errorSq * 4.0, errorSq + 1e-6)
        if maxErrorSq < iterationErrorSq {
            for _ in 0..<maxReparamIterations {
                let uPrime = reparameterize(d, first: first, last: last, u: u, bez: bez)
                let candidate = generateBezier(d, first: first, last: last, uPrime: uPrime, tHat1: tHat1, tHat2: tHat2)
                let (errSq, sp) = computeMaxError(d, first: first, last: last, bez: candidate, u: uPrime)
                if errSq <= errorSq {
                    out.append(candidate)
                    return
                }
                if errSq < maxErrorSq {
                    bez = candidate
                    maxErrorSq = errSq
                    splitPoint = sp
                    u = uPrime
                } else {
                    break
                }
            }
        }

        // Split at point of maximum error and recursively fit each half.
        let clampedSplit = max(first + 1, min(last - 1, splitPoint))
        let tHatCenter = computeCenterTangent(d, center: clampedSplit)
        fitCubic(d, first: first, last: clampedSplit, tHat1: tHat1, tHat2: tHatCenter, errorSq: errorSq, out: &out, depth: depth + 1)
        fitCubic(d, first: clampedSplit, last: last, tHat1: negate(tHatCenter), tHat2: tHat2, errorSq: errorSq, out: &out, depth: depth + 1)
    }

    private static func chordLengthParameterize(_ d: [ScreenPoint], first: Int, last: Int) -> [Double] {
        let count = last - first + 1
        var u = [Double](repeating: 0.0, count: count)
        for i in (first + 1)...last {
            u[i - first] = u[i - first - 1] + d[i].distance(to: d[i - 1])
        }
        let total = u[count - 1]
        if total > 1e-12 {
            for i in 1..<count {
                u[i] /= total
            }
        } else {
            let denom = Double(max(1, count - 1))
            for i in 1..<count {
                u[i] = Double(i) / denom
            }
        }
        return u
    }

    private static func generateBezier(
        _ d: [ScreenPoint],
        first: Int,
        last: Int,
        uPrime: [Double],
        tHat1: ScreenPoint,
        tHat2: ScreenPoint
    ) -> CubicSegment {
        let nPts = last - first + 1
        let p0 = d[first]
        let p3 = d[last]

        var c00 = 0.0, c01 = 0.0, c11 = 0.0
        var x0 = 0.0, x1 = 0.0

        for i in 0..<nPts {
            let t = uPrime[i]
            let u = 1.0 - t
            let b0 = u * u * u
            let b1 = 3.0 * u * u * t
            let b2 = 3.0 * u * t * t
            let b3 = t * t * t

            let a1 = scale(tHat1, b1)
            let a2 = scale(tHat2, b2)

            c00 += dot(a1, a1)
            c01 += dot(a1, a2)
            c11 += dot(a2, a2)

            let baseX = p0.x * (b0 + b1) + p3.x * (b2 + b3)
            let baseY = p0.y * (b0 + b1) + p3.y * (b2 + b3)
            let tmp = ScreenPoint(x: d[first + i].x - baseX, y: d[first + i].y - baseY)

            x0 += dot(a1, tmp)
            x1 += dot(a2, tmp)
        }

        let detC0C1 = c00 * c11 - c01 * c01
        let detC0X = c00 * x1 - c01 * x0
        let detXC1 = x0 * c11 - x1 * c01

        let alphaL = abs(detC0C1) > 1e-12 ? detXC1 / detC0C1 : 0.0
        let alphaR = abs(detC0C1) > 1e-12 ? detC0X / detC0C1 : 0.0

        // Wu/Barsky heuristic fallback if either alpha is negative or tiny.
        let segLength = p0.distance(to: p3)
        let epsilon = 1e-6 * max(1.0, segLength)
        if alphaL < epsilon || alphaR < epsilon {
            let dist = segLength / 3.0
            return CubicSegment(
                p0: p0,
                c1: add(p0, scale(tHat1, dist)),
                c2: add(p3, scale(tHat2, dist)),
                p3: p3
            )
        }

        return CubicSegment(
            p0: p0,
            c1: add(p0, scale(tHat1, alphaL)),
            c2: add(p3, scale(tHat2, alphaR)),
            p3: p3
        )
    }

    private static func reparameterize(
        _ d: [ScreenPoint],
        first: Int,
        last: Int,
        u: [Double],
        bez: CubicSegment
    ) -> [Double] {
        let nPts = last - first + 1
        var uPrime = [Double](repeating: 0.0, count: nPts)
        for i in 0..<nPts {
            uPrime[i] = newtonRaphsonRootFind(bez: bez, point: d[first + i], u: u[i])
        }
        return uPrime
    }

    private static func newtonRaphsonRootFind(bez: CubicSegment, point p: ScreenPoint, u: Double) -> Double {
        let q = bez.evaluate(at: u)
        let q1 = bez.derivative(at: u)
        let q2 = bez.secondDerivative(at: u)
        let diff = ScreenPoint(x: q.x - p.x, y: q.y - p.y)

        let numerator = diff.x * q1.x + diff.y * q1.y
        let denominator = q1.x * q1.x + q1.y * q1.y + diff.x * q2.x + diff.y * q2.y
        if abs(denominator) < 1e-12 { return u }
        return max(0.0, min(1.0, u - numerator / denominator))
    }

    private static func computeMaxError(
        _ d: [ScreenPoint],
        first: Int,
        last: Int,
        bez: CubicSegment,
        u: [Double]
    ) -> (maxErrorSq: Double, splitPoint: Int) {
        var maxDistSq = 0.0
        var splitPoint = (last - first + 1) / 2 + first
        for i in (first + 1)..<last {
            let p = bez.evaluate(at: u[i - first])
            let dx = p.x - d[i].x
            let dy = p.y - d[i].y
            let distSq = dx * dx + dy * dy
            if distSq >= maxDistSq {
                maxDistSq = distSq
                splitPoint = i
            }
        }
        return (maxDistSq, splitPoint)
    }

    private static func computeLeftTangent(_ d: [ScreenPoint], at end: Int) -> ScreenPoint {
        normalize(ScreenPoint(x: d[end + 1].x - d[end].x, y: d[end + 1].y - d[end].y))
    }

    private static func computeRightTangent(_ d: [ScreenPoint], at end: Int) -> ScreenPoint {
        normalize(ScreenPoint(x: d[end - 1].x - d[end].x, y: d[end - 1].y - d[end].y))
    }

    private static func computeCenterTangent(_ d: [ScreenPoint], center: Int) -> ScreenPoint {
        let v1 = ScreenPoint(x: d[center - 1].x - d[center].x, y: d[center - 1].y - d[center].y)
        let v2 = ScreenPoint(x: d[center].x - d[center + 1].x, y: d[center].y - d[center + 1].y)
        let avg = ScreenPoint(x: (v1.x + v2.x) * 0.5, y: (v1.y + v2.y) * 0.5)
        let len = hypot(avg.x, avg.y)
        if len > 1e-9 {
            return ScreenPoint(x: avg.x / len, y: avg.y / len)
        }
        return normalize(v1)
    }

    private static func linearCubic(from a: ScreenPoint, to b: ScreenPoint) -> CubicSegment {
        CubicSegment(
            p0: a,
            c1: ScreenPoint(x: a.x + (b.x - a.x) / 3.0, y: a.y + (b.y - a.y) / 3.0),
            c2: ScreenPoint(x: a.x + 2.0 * (b.x - a.x) / 3.0, y: a.y + 2.0 * (b.y - a.y) / 3.0),
            p3: b
        )
    }

    // MARK: - 4. Spatial Nearest-Endpoint Ordering

    /// Orders strokes greedily by nearest endpoint to minimize pen-up travel distance.
    /// Reverses open strokes whose end is closer than their start (keeping `points`, `pressures`, and `svgPath` aligned).
    public static func orderNearestEndpoint(_ strokes: [DecomposedStroke]) -> [DecomposedStroke] {
        let nonEmpty = strokes.filter { !$0.points.isEmpty }
        guard nonEmpty.count > 1 else { return nonEmpty }

        var remaining = nonEmpty
        var ordered: [DecomposedStroke] = []
        ordered.reserveCapacity(remaining.count)

        var cursor = ScreenPoint(x: 0, y: 0)
        while !remaining.isEmpty {
            var bestIdx = 0
            var bestReverse = false
            var bestDistSq = Double.infinity

            for i in remaining.indices {
                let s = remaining[i]
                guard let first = s.points.first, let last = s.points.last else { continue }
                let dStart = distSq(cursor, first)
                if dStart < bestDistSq {
                    bestDistSq = dStart
                    bestIdx = i
                    bestReverse = false
                }
                if !s.closed {
                    let dEnd = distSq(cursor, last)
                    if dEnd < bestDistSq {
                        bestDistSq = dEnd
                        bestIdx = i
                        bestReverse = true
                    }
                }
            }

            var chosen = remaining.remove(at: bestIdx)
            if bestReverse {
                chosen = reverseStroke(chosen)
            }
            ordered.append(chosen)
            if let end = chosen.points.last {
                cursor = end
            }
        }
        return ordered
    }

    /// Reverses a `DecomposedStroke`'s points, pressures, and cubic `svgPath` (`M ... C ...`).
    public static func reverseStroke(_ stroke: DecomposedStroke) -> DecomposedStroke {
        let revPoints = Array(stroke.points.reversed())
        let revPressures = stroke.pressures.map { Array($0.reversed()) }
        let revSvg = reverseCubicSvgPath(stroke.svgPath) ?? stroke.svgPath
        return DecomposedStroke(
            points: revPoints,
            pressures: revPressures,
            svgPath: revSvg,
            closed: stroke.closed
        )
    }

    // MARK: - 5. SVG Path Export (`M ... C ...`)

    /// Formats fitted cubic Bezier segments as a compact SVG path (`M x,y C x1,y1 x2,y2 x3,y3 ... [Z]`).
    public static func svgPath(from segments: [CubicSegment], closed: Bool = false, precision: Int = 2) -> String {
        guard let first = segments.first else { return "" }
        let p = max(0, min(6, precision))
        var parts: [String] = ["M \(fmt(first.p0.x, p)) \(fmt(first.p0.y, p))"]
        parts.reserveCapacity(segments.count + 2)
        for seg in segments {
            parts.append(
                "C \(fmt(seg.c1.x, p)) \(fmt(seg.c1.y, p)) \(fmt(seg.c2.x, p)) \(fmt(seg.c2.y, p)) \(fmt(seg.p3.x, p)) \(fmt(seg.p3.y, p))"
            )
        }
        if closed {
            parts.append("Z")
        }
        return parts.joined(separator: " ")
    }

    /// Fits cubic Bezier segments to `points` and exports an SVG path string.
    public static func svgPath(
        from points: [ScreenPoint],
        closed: Bool = false,
        tolerance: Double = 1.2,
        precision: Int = 2
    ) -> String {
        let segments = fitCubicBeziers(points, tolerance: tolerance)
        return svgPath(from: segments, closed: closed, precision: precision)
    }

    // MARK: - 6. Conversion to `RCUCore.Stroke` (`DesktopIO.Stroke`)

    /// Converts a single normalized `DecomposedStroke` (`0...1` points) directly into a `Stroke`
    /// mapped into `frame` (preserving DT-derived per-point `pressures`).
    public static func toStroke(
        _ decomposed: DecomposedStroke,
        in frame: ScreenRect,
        defaultPressure: Double? = nil,
        dwellEndTicks: Int = 0
    ) -> Stroke {
        let mapped = decomposed.points.map { pt in
            ScreenPoint(x: frame.x + pt.x * frame.width, y: frame.y + pt.y * frame.height)
        }
        let pressures: [Double]?
        if let p = decomposed.pressures, p.count == mapped.count {
            pressures = p.map { max(0.0, min(1.0, $0)) }
        } else if let dp = defaultPressure {
            pressures = [Double](repeating: max(0.0, min(1.0, dp)), count: mapped.count)
        } else {
            pressures = nil
        }
        return Stroke(points: mapped, pressures: pressures, dwellEndTicks: dwellEndTicks)
    }

    /// Converts normalized `DecomposedStroke`s (`0...1` points) into `[Stroke]` inside `frame`,
    /// preserving aspect ratio when `viewBox` is provided and `preserveAspect` is true.
    public static func toStrokes(
        _ decomposed: [DecomposedStroke],
        in frame: ScreenRect,
        viewBox: ScreenRect? = nil,
        preserveAspect: Bool = false,
        defaultPressure: Double? = nil,
        dwellEndTicks: Int = 0
    ) -> [Stroke] {
        let targetFrame: ScreenRect
        if let vb = viewBox, vb.width > 0, vb.height > 0, preserveAspect, frame.width > 0, frame.height > 0 {
            let scale = min(frame.width / vb.width, frame.height / vb.height)
            let w = vb.width * scale
            let h = vb.height * scale
            targetFrame = ScreenRect(
                x: frame.x + (frame.width - w) * 0.5,
                y: frame.y + (frame.height - h) * 0.5,
                width: w,
                height: h
            )
        } else {
            targetFrame = frame
        }
        return decomposed.compactMap { s in
            guard s.points.count >= 2 else { return nil }
            let dwell = dwellEndTicks > 0 ? dwellEndTicks : (s.closed ? 2 : 0)
            return toStroke(s, in: targetFrame, defaultPressure: defaultPressure, dwellEndTicks: dwell)
        }
    }

    // MARK: - Helpers

    private static func deduplicateConsecutive(_ points: [ScreenPoint]) -> [ScreenPoint] {
        guard !points.isEmpty else { return [] }
        var out: [ScreenPoint] = [points[0]]
        out.reserveCapacity(points.count)
        for i in 1..<points.count {
            if distSq(points[i], out[out.count - 1]) > 1e-12 {
                out.append(points[i])
            }
        }
        return out
    }

    public static func pointToSegmentDistanceSq(_ p: ScreenPoint, _ a: ScreenPoint, _ b: ScreenPoint) -> Double {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        if lenSq <= 1e-18 {
            return distSq(p, a)
        }
        let t = max(0.0, min(1.0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
        let projX = a.x + t * dx
        let projY = a.y + t * dy
        let ex = p.x - projX
        let ey = p.y - projY
        return ex * ex + ey * ey
    }

    private static func distSq(_ a: ScreenPoint, _ b: ScreenPoint) -> Double {
        let dx = a.x - b.x
        let dy = a.y - b.y
        return dx * dx + dy * dy
    }

    private static func add(_ a: ScreenPoint, _ b: ScreenPoint) -> ScreenPoint {
        ScreenPoint(x: a.x + b.x, y: a.y + b.y)
    }

    private static func scale(_ a: ScreenPoint, _ s: Double) -> ScreenPoint {
        ScreenPoint(x: a.x * s, y: a.y * s)
    }

    private static func negate(_ a: ScreenPoint) -> ScreenPoint {
        ScreenPoint(x: -a.x, y: -a.y)
    }

    private static func dot(_ a: ScreenPoint, _ b: ScreenPoint) -> Double {
        a.x * b.x + a.y * b.y
    }

    private static func normalize(_ v: ScreenPoint) -> ScreenPoint {
        let len = hypot(v.x, v.y)
        guard len > 1e-12 else { return ScreenPoint(x: 1, y: 0) }
        return ScreenPoint(x: v.x / len, y: v.y / len)
    }

    private static func fmt(_ v: Double, _ precision: Int) -> String {
        let clean = abs(v) < 1e-9 ? 0.0 : v
        if precision == 0 {
            return String(Int(clean.rounded()))
        }
        let s = String(format: "%.\(precision)f", clean)
        if s.contains(".") {
            var trimmed = s
            while trimmed.last == "0" { trimmed.removeLast() }
            if trimmed.last == "." { trimmed.removeLast() }
            return trimmed == "-0" ? "0" : trimmed
        }
        return s
    }

    /// Reverses a simple `M x y C x1 y1 x2 y2 x3 y3 ... [Z]` path produced by `svgPath(from:)`.
    private static func reverseCubicSvgPath(_ path: String) -> String? {
        guard !path.isEmpty else { return nil }
        let tokens = path.split(whereSeparator: { $0 == " " || $0 == "," })
        guard tokens.count >= 3, tokens[0] == "M",
              let startX = Double(tokens[1]), let startY = Double(tokens[2]) else {
            return nil
        }

        var segments: [CubicSegment] = []
        var cur = ScreenPoint(x: startX, y: startY)
        var i = 3
        var closed = false
        while i < tokens.count {
            if tokens[i] == "Z" || tokens[i] == "z" {
                closed = true
                i += 1
                break
            }
            guard tokens[i] == "C", i + 6 < tokens.count,
                  let x1 = Double(tokens[i + 1]), let y1 = Double(tokens[i + 2]),
                  let x2 = Double(tokens[i + 3]), let y2 = Double(tokens[i + 4]),
                  let x3 = Double(tokens[i + 5]), let y3 = Double(tokens[i + 6]) else {
                return nil
            }
            let end = ScreenPoint(x: x3, y: y3)
            segments.append(CubicSegment(
                p0: cur,
                c1: ScreenPoint(x: x1, y: y1),
                c2: ScreenPoint(x: x2, y: y2),
                p3: end
            ))
            cur = end
            i += 7
        }
        guard !segments.isEmpty else { return nil }
        let reversed = segments.reversed().map { seg in
            CubicSegment(p0: seg.p3, c1: seg.c2, c2: seg.c1, p3: seg.p0)
        }
        return svgPath(from: reversed, closed: closed, precision: 2)
    }
}
