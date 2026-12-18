import Foundation

public struct StrokeResidual: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case measured, ambiguous, unaligned
        case noMark = "no_mark"
    }

    public var status: Status
    public var changedPixels = 0
    public var startErrorPt: Double?
    public var endErrorPt: Double?
    public var endDelta: ScreenPoint?
    public var medianCrossTrackPt: Double?
    public var p95CrossTrackPt: Double?
    public var observedWidthPt: Double?
    public var expectedWidthPt: Double?
    public var coverage = 0.0
    public var overspill = 0.0
    public var confidence = 0.0

    public var summaryLine: String {
        guard changedPixels > 0 else { return "mark: \(status.rawValue)" }
        var parts = ["mark:"]
        if status != .measured { parts.append(status.rawValue) }
        if let endErrorPt, let d = endDelta {
            parts.append(String(format: "end_err=%.1fpt (%+.1f,%+.1f)", endErrorPt, d.x, d.y))
        }
        if let medianCrossTrackPt, let p95CrossTrackPt {
            parts.append(String(format: "xtrack=%.1f/%.1fpt", medianCrossTrackPt, p95CrossTrackPt))
        }
        if let observedWidthPt { parts.append(String(format: "width=%.1fpt", observedWidthPt)) }
        if let expectedWidthPt { parts.append(String(format: "expected=%.1fpt", expectedWidthPt)) }
        parts.append(String(format: "cov=%.0f%% spill=%.1f%%", coverage * 100, overspill * 100))
        parts.append("(\(changedPixels) px)")
        return parts.joined(separator: " ")
    }
}

public enum StrokeResidualAnalyzer {
    public static func analyze(before: CapturedImage, after: CapturedImage, intendedPoints: [ScreenPoint],
                               expectedWidthPt: Double? = nil, corridorHalfWidthPt: Double = 6.0,
                               deltaThreshold: Int = 24) -> StrokeResidual {
        let w = before.width, h = before.height, scale = before.scale
        var result = StrokeResidual(status: .unaligned, expectedWidthPt: expectedWidthPt.flatMap { $0.isFinite && $0 > 0 ? $0 : nil })
        guard w > 0, h > 0, w == after.width, h == after.height, before.origin == after.origin,
              scale.isFinite, scale > 0, scale == after.scale,
              min(before.pixels.count, after.pixels.count) / 4 / w >= h,
              let start = intendedPoints.first, let end = intendedPoints.last,
              intendedPoints.allSatisfy({ $0.x.isFinite && $0.y.isFinite }),
              corridorHalfWidthPt.isFinite, corridorHalfWidthPt > 0 else { return result }

        let radius = corridorHalfWidthPt
        let segments = Array(zip(intendedPoints, intendedPoints.dropFirst()))
        let length = segments.reduce(0.0) { $0 + $1.0.distance(to: $1.1) }
        guard length.isFinite else { return result }
        var mask = [Bool](repeating: false, count: w * h)
        var distances = [Double]()
        var startError = Double.infinity, endError = Double.infinity
        for y in 0..<h {
            let py = before.origin.y + (Double(y) + 0.5) / scale
            let row = segments.filter { min($0.0.y, $0.1.y) - radius <= py && py <= max($0.0.y, $0.1.y) + radius }
            for x in 0..<w {
                let index = y * w + x, i = index * 4
                let delta = abs(Int(after.pixels[i]) - Int(before.pixels[i]))
                    + abs(Int(after.pixels[i + 1]) - Int(before.pixels[i + 1]))
                    + abs(Int(after.pixels[i + 2]) - Int(before.pixels[i + 2]))
                guard delta > deltaThreshold else { continue }
                mask[index] = true
                result.changedPixels += 1
                let p = ScreenPoint(x: before.origin.x + (Double(x) + 0.5) / scale, y: py)
                startError = min(startError, start.distance(to: p))
                let error = end.distance(to: p)
                if error < endError {
                    endError = error
                    result.endDelta = ScreenPoint(x: end.x - p.x, y: end.y - p.y)
                }
                var cross = segments.isEmpty ? error : Double.infinity
                for (a, b) in row where min(a.x, b.x) - radius <= p.x && p.x <= max(a.x, b.x) + radius {
                    cross = min(cross, StrokeGeometry.distance(p, toSegment: a, b))
                }
                if cross <= radius { distances.append(cross) }
            }
        }
        guard result.changedPixels > 0 else {
            result.status = .noMark
            return result
        }
        result.startErrorPt = startError
        result.endErrorPt = endError
        let changed = Double(result.changedPixels)
        result.overspill = 1 - Double(distances.count) / changed
        if !distances.isEmpty {
            distances.sort()
            result.medianCrossTrackPt = (distances[(distances.count - 1) / 2] + distances[distances.count / 2]) / 2
            result.p95CrossTrackPt = distances[Int(ceil(Double(distances.count) * 0.95)) - 1]
            result.observedWidthPt = min(2 * radius, Double(distances.count) / (scale * scale * max(1, length)))
        }

        func covered(_ station: ScreenPoint) -> Bool {
            let (x, y) = before.pixel(of: station)
            let r = radius * scale
            let left = Int(max(0, min(Double(w), floor(x - r))))
            let right = Int(max(0, min(Double(w), ceil(x + r))))
            let top = Int(max(0, min(Double(h), floor(y - r))))
            let bottom = Int(max(0, min(Double(h), ceil(y + r))))
            for j in top..<bottom {
                for i in left..<right where mask[j * w + i] {
                    if hypot(Double(i) + 0.5 - x, Double(j) + 0.5 - y) <= r { return true }
                }
            }
            return false
        }
        let spacing = max(2, result.expectedWidthPt ?? 4, length / 100_000)
        var stations = 1, hits = covered(start) ? 1 : 0
        var next = spacing, offset = 0.0
        for (a, b) in segments {
            let span = a.distance(to: b)
            while next < offset + span {
                let t = (next - offset) / span
                if covered(ScreenPoint(x: a.x + t * (b.x - a.x), y: a.y + t * (b.y - a.y))) { hits += 1 }
                stations += 1
                next += spacing
            }
            offset += span
        }
        if length > 0 {
            stations += 1
            if covered(end) { hits += 1 }
        }
        result.coverage = Double(hits) / Double(stations)
        let fraction = changed / Double(w * h)
        result.confidence = min(1, changed / 12) * (1 - result.overspill) * max(0, min(1, (0.6 - fraction) / 0.4))
        result.status = result.confidence < 0.25 ? .ambiguous : .measured
        return result
    }
}
