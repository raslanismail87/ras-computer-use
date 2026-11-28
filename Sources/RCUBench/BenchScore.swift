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
        return BenchScore(passed: false, headline: "no task", metrics: [:])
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
}
