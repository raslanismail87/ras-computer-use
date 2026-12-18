import Foundation
import RCUCore

/// One line the task window prints: that it is ready, or a pointer event it handled.
public struct BenchEvent: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable { case ready, down, drag, up }

    public var kind: Kind
    /// Seconds since the task started, when the window handled the event.
    public var t: Double
    /// Canvas points, origin top left.
    public var x: Double?
    public var y: Double?
    public var pressure: Double?
    /// Set on `ready`: the window's process, its window number and the system uptime the task started at.
    public var pid: Int32?
    public var window: Int?
    public var uptime: Double?

    public init(kind: Kind, t: Double, x: Double? = nil, y: Double? = nil, pressure: Double? = nil,
                pid: Int32? = nil, window: Int? = nil, uptime: Double? = nil) {
        self.kind = kind
        self.t = t
        self.x = x
        self.y = y
        self.pressure = pressure
        self.pid = pid
        self.window = window
        self.uptime = uptime
    }

    public var point: ScreenPoint? { x.flatMap { x in y.map { ScreenPoint(x: x, y: $0) } } }
}

public struct BenchScore: Codable, Sendable, Hashable {
    public var passed: Bool
    /// The few numbers that matter, in words: "f1 0.97, error 0.8 pt".
    public var headline: String
    public var metrics: [String: Double]
}

/// Objective cursor-naturalness metrics computed from recorded pointer event timestamps and coordinates.
public struct KinematicReport: Codable, Equatable, Sendable {
    public var sampleCount: Int
    public var medianDtMs: Double
    public var p95DtMs: Double
    /// Mean absolute deviation of inter-sample `dt` around `medianDtMs` (lower = cleaner compositor pacing).
    public var jitterMs: Double
    /// Fraction of stroke duration (`0...1`) at which peak instantaneous speed occurred (`~0.35–0.45` is human-like skewed).
    public var peakVelocityFraction: Double
    public var maxJumpPt: Double
    public var hasTeleport: Bool

    public static func analyze(_ events: [BenchEvent], teleportThresholdPt: Double = 80.0) -> KinematicReport {
        let pts = events.compactMap { e -> (t: Double, p: ScreenPoint)? in
            guard e.kind == .drag || e.kind == .down || e.kind == .up, let p = e.point else { return nil }
            return (e.t, p)
        }
        guard pts.count >= 2 else {
            return KinematicReport(sampleCount: pts.count, medianDtMs: 0, p95DtMs: 0, jitterMs: 0,
                                   peakVelocityFraction: 0.5, maxJumpPt: 0, hasTeleport: false)
        }
        var dts: [Double] = []
        var maxJump = 0.0
        var peakSpeed = -1.0
        var peakT = pts[0].t
        let totalT = max(1e-6, pts[pts.count - 1].t - pts[0].t)
        for i in 1..<pts.count {
            let dt = max(0, pts[i].t - pts[i - 1].t)
            let dtMs = dt * 1000.0
            dts.append(dtMs)
            let d = pts[i - 1].p.distance(to: pts[i].p)
            if d > maxJump { maxJump = d }
            if dt > 1e-6 {
                let speed = d / dt
                if speed > peakSpeed {
                    peakSpeed = speed
                    peakT = 0.5 * (pts[i - 1].t + pts[i].t)
                }
            }
        }
        let sorted = dts.sorted()
        let median = sorted[sorted.count / 2]
        let p95 = sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * 0.95).rounded(.up)))]
        let mad = dts.map { abs($0 - median) }.reduce(0, +) / Double(dts.count)
        let peakFrac = max(0.0, min(1.0, (peakT - pts[0].t) / totalT))
        return KinematicReport(
            sampleCount: pts.count,
            medianDtMs: median,
            p95DtMs: p95,
            jitterMs: mad,
            peakVelocityFraction: peakFrac,
            maxJumpPt: maxJump,
            hasTeleport: maxJump > teleportThresholdPt
        )
    }
}

/// The handle as the window moves it: pressed inside, it follows the pointer with the offset it was grabbed at.
public struct DragState: Sendable {
    public private(set) var center: ScreenPoint
    public private(set) var presses = 0
    public private(set) var grabs = 0
    public let side: Double
    private var offset: ScreenPoint?

    public init(_ task: BenchTask.Drag) {
        center = task.start
        side = task.side
    }

    public func contains(_ p: ScreenPoint) -> Bool { abs(p.x - center.x) <= side / 2 && abs(p.y - center.y) <= side / 2 }

    public mutating func apply(_ e: BenchEvent) {
        guard let p = e.point else { return }
        switch e.kind {
        case .down:
            presses += 1
            if contains(p) {
                grabs += 1
                offset = ScreenPoint(x: p.x - center.x, y: p.y - center.y)
            }
        case .drag, .up:
            if let o = offset { center = ScreenPoint(x: p.x - o.x, y: p.y - o.y) }
            if e.kind == .up { offset = nil }
        case .ready: break
        }
    }
}

/// Clicks on the moving dot, judged where the dot was when the window handled each press.
public struct ChaseState: Sendable {
    public let task: BenchTask.Chase
    public private(set) var clicks = 0
    public private(set) var hits = 0
    /// Distance from the dot's centre at each press.
    public private(set) var distances: [Double] = []
    /// When the wanted number of hits was reached.
    public private(set) var doneAt: Double?

    public init(_ task: BenchTask.Chase) { self.task = task }

    public mutating func apply(_ e: BenchEvent) {
        guard e.kind == .down, let p = e.point else { return }
        clicks += 1
        let d = p.distance(to: task.position(at: e.t))
        distances.append(d)
        if d <= task.radius {
            hits += 1
            if hits == task.hitsWanted { doneAt = e.t }
        }
    }
}

/// Clicks on static geometric regions, scored via point-in-polygon hit testing.
public struct RegionsState: Sendable {
    public let task: BenchTask.Regions
    public private(set) var clicks = 0
    public private(set) var misses = 0
    public private(set) var hitIds: Set<String> = []

    public init(_ task: BenchTask.Regions) { self.task = task }

    public var hits: Int { hitIds.count }

    public mutating func apply(_ e: BenchEvent) {
        guard e.kind == .down, let p = e.point else { return }
        clicks += 1
        if let target = task.targets.first(where: { BenchScoring.pointInPolygon(p, $0.polygon) }) {
            hitIds.insert(target.id)
        } else {
            misses += 1
        }
    }
}

public enum BenchScoring {
    /// How many calls sent some step as real input (the app brought to the front, the real pointer moved), from each
    /// call's delivery modes.
    public static func foregroundCalls(_ modes: [[String]?]) -> Int {
        modes.filter { $0?.contains("foreground") == true }.count
    }

    /// The headline's words for calls that took the real pointer. Oracle programs carry no expectations, so without
    /// `--foreground` (`asked`) no oracle call has evidence for real input.
    public static func foregroundNote(_ count: Int, oracle: Bool, asked: Bool) -> String? {
        guard count > 0 else { return nil }
        return ", \(count) call(s) took the real pointer" + (oracle && !asked ? " (a regression: oracle calls carry no expectation)" : "")
    }

    public static func score(_ task: BenchTask, events: [BenchEvent]) -> BenchScore {
        if let trace = task.trace { return score(trace, events: events) }
        if let drag = task.drag { return score(drag, events: events) }
        if let chase = task.chase { return score(chase, events: events) }
        if let scene = task.scene { return score(scene, events: events) }
        if let regions = task.regions { return score(regions, events: events) }
        return BenchScore(passed: false, headline: "no task", metrics: [:])
    }

    /// Ray-casting point-in-polygon test (inclusive of boundary within 1e-6 pt).
    public static func pointInPolygon(_ p: ScreenPoint, _ polygon: [ScreenPoint]) -> Bool {
        guard polygon.count >= 3 else { return false }
        var inside = false
        var j = polygon.count - 1
        for i in 0..<polygon.count {
            let a = polygon[i], b = polygon[j]
            if StrokeGeometry.distance(p, toSegment: a, b) <= 1e-6 { return true }
            let crosses = (a.y > p.y) != (b.y > p.y)
            if crosses {
                let xIntersect = (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x
                if p.x < xIntersect { inside.toggle() }
            }
            j = i
        }
        return inside
    }

    /// The scene's shapes flattened into polylines, grouped by shape.
    public static func sceneOutlines(_ scene: BenchTask.Scene) -> [[[ScreenPoint]]] {
        let options = StrokeGeometry.Options(viewBox: BenchTask.canvas, stretch: true, maxSpeed: 1e9, tolerance: 0.2, minSpacing: 0)
        return scene.shapes.map { shape in
            ((try? StrokeGeometry.strokes(shape.path, in: BenchTask.canvas, options: options)) ?? []).map(\.points)
        }
    }

    /// The pointer paths between each press and release.
    public static func strokes(_ events: [BenchEvent]) -> [[ScreenPoint]] {
        var out: [[ScreenPoint]] = []
        var current: [ScreenPoint]?
        for e in events {
            guard let p = e.point else { continue }
            switch e.kind {
            case .down: current = [p]
            case .drag: current?.append(p)
            case .up:
                if var s = current {
                    s.append(p)
                    out.append(s)
                }
                current = nil
            case .ready: break
            }
        }
        if let current { out.append(current) }
        return out
    }

    /// The outline as polylines, flattened by the same parser `draw` uses.
    public static func outline(_ trace: BenchTask.Trace) -> [[ScreenPoint]] {
        let options = StrokeGeometry.Options(viewBox: BenchTask.canvas, stretch: true, maxSpeed: 1e9, tolerance: 0.2, minSpacing: 0)
        return ((try? StrokeGeometry.strokes(trace.path, in: BenchTask.canvas, options: options)) ?? []).map(\.points)
    }

    /// Points every `spacing` points along each polyline, ends included.
    public static func resample(_ lines: [[ScreenPoint]], spacing: Double = 1) -> [ScreenPoint] {
        guard spacing > 0, spacing.isFinite else { return lines.flatMap { $0 } }
        var out: [ScreenPoint] = []
        for line in lines {
            guard let first = line.first else { continue }
            out.append(first)
            var carried = 0.0
            for (a, b) in zip(line, line.dropFirst()) {
                let length = a.distance(to: b)
                guard length > 0 else { continue }
                var s = spacing - carried
                while s <= length {
                    out.append(ScreenPoint(x: a.x + (b.x - a.x) * s / length, y: a.y + (b.y - a.y) * s / length))
                    s += spacing
                }
                carried = length - (s - spacing)
            }
            if let last = line.last, out.last != last { out.append(last) }
        }
        return out
    }

    public static func distance(_ p: ScreenPoint, to lines: [[ScreenPoint]]) -> Double {
        var best = Double.infinity
        for line in lines {
            if line.count == 1 { best = min(best, p.distance(to: line[0])) }
            for (a, b) in zip(line, line.dropFirst()) { best = min(best, StrokeGeometry.distance(p, toSegment: a, b)) }
        }
        return best
    }

    /// Coverage: the share of the outline that has ink within the tolerance. Precision: the share of the ink that lies
    /// within it of the outline. A trace passes when both are high (F1 at least 0.9).
    static func score(_ trace: BenchTask.Trace, events: [BenchEvent]) -> BenchScore {
        let target = outline(trace)
        let ink = strokes(events)
        let targetSamples = resample(target)
        let inkSamples = resample(ink)
        guard !inkSamples.isEmpty, !targetSamples.isEmpty else {
            return BenchScore(passed: false, headline: "nothing drawn", metrics: ["coverage": 0, "precision": 0, "f1": 0, "strokes": 0])
        }
        let covered = targetSamples.filter { distance($0, to: ink) <= trace.tolerance }.count
        let errors = inkSamples.map { distance($0, to: target) }
        let coverage = Double(covered) / Double(targetSamples.count)
        let precision = Double(errors.filter { $0 <= trace.tolerance }.count) / Double(errors.count)
        let f1 = coverage + precision > 0 ? 2 * coverage * precision / (coverage + precision) : 0
        let mean = errors.reduce(0, +) / Double(errors.count)
        return BenchScore(passed: f1 >= 0.9, headline: String(format: "f1 %.2f, coverage %.2f, precision %.2f, error %.1f pt", f1, coverage, precision, mean),
                          metrics: ["coverage": coverage, "precision": precision, "f1": f1, "meanError": mean,
                                    "maxError": errors.max() ?? 0, "strokes": Double(ink.count)])
    }

    static func score(_ drag: BenchTask.Drag, events: [BenchEvent]) -> BenchScore {
        var state = DragState(drag)
        for e in events { state.apply(e) }
        let error = state.center.distance(to: drag.target)
        let moved = state.center != drag.start
        return BenchScore(passed: error <= drag.tolerance,
                          headline: moved ? String(format: "error %.1f pt, %d press(es), %d grab(s)", error, state.presses, state.grabs)
                                          : "handle not moved, \(state.presses) press(es)",
                          metrics: ["error": error, "presses": Double(state.presses), "grabs": Double(state.grabs)])
    }

    static func score(_ chase: BenchTask.Chase, events: [BenchEvent]) -> BenchScore {
        var state = ChaseState(chase)
        for e in events { state.apply(e) }
        let sorted = state.distances.sorted()
        let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        var metrics: [String: Double] = ["clicks": Double(state.clicks), "hits": Double(state.hits),
                                         "hitRate": state.clicks > 0 ? Double(state.hits) / Double(state.clicks) : 0,
                                         "medianDistance": median, "speed": chase.speed]
        if let doneAt = state.doneAt { metrics["doneAt"] = doneAt }
        return BenchScore(passed: state.hits >= chase.hitsWanted,
                          headline: String(format: "%d/%d hits in %d click(s), median distance %.0f pt", state.hits, chase.hitsWanted, state.clicks, median),
                          metrics: metrics)
    }

    /// Scores a multi-shape geometric scene: overall F1 >= 0.85 and every individual shape >= 0.80 coverage.
    static func score(_ scene: BenchTask.Scene, events: [BenchEvent]) -> BenchScore {
        let perShape = sceneOutlines(scene)
        let targetAll = perShape.flatMap { $0 }
        let ink = strokes(events)
        let targetSamples = resample(targetAll)
        let inkSamples = resample(ink)
        guard !inkSamples.isEmpty, !targetSamples.isEmpty else {
            return BenchScore(passed: false, headline: "nothing drawn",
                              metrics: ["coverage": 0, "precision": 0, "f1": 0, "minShapeCoverage": 0, "strokes": 0])
        }
        let covered = targetSamples.filter { distance($0, to: ink) <= scene.tolerance }.count
        let errors = inkSamples.map { distance($0, to: targetAll) }
        let coverage = Double(covered) / Double(targetSamples.count)
        let precision = Double(errors.filter { $0 <= scene.tolerance }.count) / Double(errors.count)
        let f1 = coverage + precision > 0 ? 2 * coverage * precision / (coverage + precision) : 0
        let mean = errors.reduce(0, +) / Double(errors.count)
        let shapeCovs = perShape.map { lines -> Double in
            let s = resample(lines)
            guard !s.isEmpty else { return 0 }
            let hit = s.filter { distance($0, to: ink) <= scene.tolerance }.count
            return Double(hit) / Double(s.count)
        }
        let minShape = shapeCovs.min() ?? 0
        let passed = f1 >= 0.85 && minShape >= 0.80
        return BenchScore(passed: passed,
                          headline: String(format: "f1 %.2f, min-shape %.2f, error %.1f pt, %d stroke(s)", f1, minShape, mean, ink.count),
                          metrics: ["coverage": coverage, "precision": precision, "f1": f1, "minShapeCoverage": minShape,
                                    "meanError": mean, "maxError": errors.max() ?? 0, "strokes": Double(ink.count)])
    }

    /// Scores clicks inside seeded geometric regions: all targets hit within 2× clicks.
    static func score(_ regions: BenchTask.Regions, events: [BenchEvent]) -> BenchScore {
        var state = RegionsState(regions)
        for e in events { state.apply(e) }
        let total = regions.targets.count
        let hitRate = state.clicks > 0 ? Double(state.hits) / Double(state.clicks) : 0
        let passed = state.hits == total && state.clicks <= total * 2
        return BenchScore(passed: passed,
                          headline: "\(state.hits)/\(total) regions hit in \(state.clicks) click(s) (\(state.misses) miss)",
                          metrics: ["hits": Double(state.hits), "targets": Double(total), "clicks": Double(state.clicks),
                                    "misses": Double(state.misses), "hitRate": hitRate])
    }
}
