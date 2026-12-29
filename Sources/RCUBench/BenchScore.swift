import Foundation
import RCUCore

/// One line the task window prints: that it is ready, or a pointer event it handled.
public struct BenchEvent: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable { case ready, down, drag, up }

    public var kind: Kind
    /// Seconds since the task started, when the window handled the event.
    public var t: Double
    /// Canvas points, origin top left. On ready, the canvas origin in window points.
    public var x: Double?
    public var y: Double?
    public var pressure: Double?
    public var button: Int?
    /// Set on `ready`: the window's process, its window number and the system uptime the task started at.
    public var pid: Int32?
    public var window: Int?
    public var uptime: Double?

    public init(kind: Kind, t: Double, x: Double? = nil, y: Double? = nil, pressure: Double? = nil,
                pid: Int32? = nil, window: Int? = nil, uptime: Double? = nil, button: Int? = nil) {
        self.kind = kind
        self.t = t
        self.x = x
        self.y = y
        self.pressure = pressure
        self.button = button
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
    package static func exactMatches(_ label: String, in text: String) -> Int {
        text.split(separator: "\n").count { line in
            let parts = line.split(separator: " ", maxSplits: 2)
            guard parts.count == 3, parts[0].first == "@", parts[0].dropFirst().first?.isNumber == true,
                  let bracket = parts[2].range(of: " [", options: .backwards) else { return false }
            return parts[2][..<bracket.lowerBound].localizedCaseInsensitiveCompare(label) == .orderedSame
        }
    }

    public static func score(_ task: BenchTask, events: [BenchEvent]) -> BenchScore {
        let expected: Int
        var result: BenchScore
        if let drag = task.drag {
            expected = 1
            result = score(drag, events: events)
        } else if let chase = task.chase {
            expected = chase.hitsWanted
            result = score(chase, events: events)
        } else if let regions = task.regions {
            expected = regions.targets.count
            result = score(regions, events: events)
        } else if let find = task.find {
            expected = 1
            let press = events.first { $0.kind == .down }?.point.flatMap(find.label)
            let release = events.first { $0.kind == .up }?.point.flatMap(find.label)
            let hit = press == find.requested && release == find.requested
            result = BenchScore(passed: hit, headline: "wanted \(find.requested), down \(press ?? "outside"), up \(release ?? "outside")",
                                metrics: ["hits": hit ? 1 : 0])
        } else {
            return BenchScore(passed: false, headline: "no task", metrics: [:])
        }
        var down: ScreenPoint?
        var presses = 0, releases = 0, errors = 0
        var lastTime = 0.0
        for event in events where event.kind != .ready {
            if event.kind == .down { presses += 1 }
            if event.kind == .up { releases += 1 }
            guard let p = event.point, p.x.isFinite, p.y.isFinite, event.t.isFinite,
                  event.t >= lastTime, (event.button ?? 0) == 0 else {
                errors += 1
                continue
            }
            lastTime = event.t
            switch event.kind {
            case .down:
                if down != nil { errors += 1 }
                down = p
            case .drag:
                if down == nil || task.drag == nil { errors += 1 }
            case .up:
                guard let start = down else { errors += 1; continue }
                if let regions = task.regions, !regions.targets.contains(where: {
                    pointInPolygon(start, $0.polygon) && pointInPolygon(p, $0.polygon)
                }) { errors += 1 }
                down = nil
            case .ready: break
            }
        }
        result.metrics["presses"] = Double(presses)
        result.metrics["releases"] = Double(releases)
        result.metrics["contactErrors"] = Double(errors)
        if presses != expected || releases != expected || errors > 0 || down != nil {
            result.passed = false
            result.headline += ", expected \(expected) pair(s), saw \(presses) down, \(releases) up, \(errors) invalid"
        }
        return result
    }

    /// Ray-casting point-in-polygon test (inclusive of boundary within 1e-6 pt).
    public static func pointInPolygon(_ p: ScreenPoint, _ polygon: [ScreenPoint]) -> Bool {
        guard polygon.count >= 3 else { return false }
        var inside = false
        var j = polygon.count - 1
        for i in 0..<polygon.count {
            let a = polygon[i], b = polygon[j]
            let vx = b.x - a.x, vy = b.y - a.y
            let dot = (p.x - a.x) * vx + (p.y - a.y) * vy
            let u = min(1, max(0, dot / max(1e-12, vx * vx + vy * vy)))
            if hypot(p.x - a.x - u * vx, p.y - a.y - u * vy) <= 1e-6 { return true }
            let crosses = (a.y > p.y) != (b.y > p.y)
            if crosses {
                let xIntersect = (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x
                if p.x < xIntersect { inside.toggle() }
            }
            j = i
        }
        return inside
    }

    static func score(_ drag: BenchTask.Drag, events: [BenchEvent]) -> BenchScore {
        var state = DragState(drag)
        for e in events { state.apply(e) }
        let error = state.center.distance(to: drag.target)
        let moved = state.center != drag.start
        let report = KinematicReport.analyze(events)
        let drags = events.filter { $0.kind == .drag }
        let reach = drags.last?.point.flatMap { p in events.last?.point.map { p.distance(to: $0) } }
        let reached = (reach ?? .infinity) <= drag.tolerance
        let headline = moved ? String(format: "error %.1f pt, %d drag samples, last gap %.1f pt", error, drags.count, reach ?? .infinity)
                             : "handle not moved, \(state.presses) press(es)"
        return BenchScore(passed: reached && moved && state.grabs == 1 && error <= drag.tolerance, headline: headline,
                          metrics: ["error": error, "presses": Double(state.presses), "grabs": Double(state.grabs),
                                    "dragSamples": Double(drags.count), "maxJumpPt": report.maxJumpPt,
                                    "p95DtMs": report.p95DtMs, "jitterMs": report.jitterMs])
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
    static func score(_ regions: BenchTask.Regions, events: [BenchEvent]) -> BenchScore {
        var state = RegionsState(regions)
        for e in events { state.apply(e) }
        let total = regions.targets.count
        let hitRate = state.clicks > 0 ? Double(state.hits) / Double(state.clicks) : 0
        let passed = state.hits == total && state.clicks == total
        return BenchScore(passed: passed,
                          headline: "\(state.hits)/\(total) regions hit in \(state.clicks) click(s) (\(state.misses) miss)",
                          metrics: ["hits": Double(state.hits), "targets": Double(total), "clicks": Double(state.clicks),
                                    "misses": Double(state.misses), "hitRate": hitRate])
    }
}
