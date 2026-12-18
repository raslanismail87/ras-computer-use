import Foundation

/// Bounded relative micro-steering verbs for a 2–5 Hz live vision-motor pilot (`GeminiLivePilot` + `ActionCritic`).
/// Every plan validates strict displacement/length/undo bounds and compiles down to standard `PlanDSL` so execution
/// still passes through `PilotCoordinator`, `IRAdmitter`, `SafetyGate`, and `DesktopLease`.
public enum MicroSteerVerb: Codable, Equatable, Hashable, Sendable {
    /// Glide the pointer relative to its current location by `(dx, dy)` screen points (no button press).
    case moveRel(dx: Double, dy: Double)
    /// Draw a short stroke segment whose waypoints are relative offsets `(dx, dy)` from the current cursor.
    case strokeSeg(points: [ScreenPoint], pressure: String? = nil)
    /// Click at the current cursor location.
    case clickHere
    /// Undo the previous action (`key cmd+z`).
    case undo
    /// Signal that the micro-steering sub-goal is finished.
    case done
}

/// Resource and displacement ceilings enforced on every micro-steering turn.
public struct MicroSteerBounds: Codable, Equatable, Hashable, Sendable {
    public var maxVerbsPerTurn: Int
    public var maxDeltaPt: Double
    public var maxSegmentPoints: Int
    public var maxConsecutiveUndos: Int

    public init(maxVerbsPerTurn: Int = 8, maxDeltaPt: Double = 240.0,
                maxSegmentPoints: Int = 24, maxConsecutiveUndos: Int = 3) {
        self.maxVerbsPerTurn = max(1, maxVerbsPerTurn)
        self.maxDeltaPt = max(1.0, maxDeltaPt)
        self.maxSegmentPoints = max(2, maxSegmentPoints)
        self.maxConsecutiveUndos = max(1, maxConsecutiveUndos)
    }

    public static let `default` = MicroSteerBounds()
}

public enum MicroSteerError: Error, Equatable, Sendable, CustomStringConvertible {
    case emptyPlan
    case tooManyVerbs(Int, limit: Int)
    case nonFiniteCoordinate
    case deltaExceedsLimit(Double, limit: Double)
    case invalidSegment(String)
    case tooManyConsecutiveUndos(Int, limit: Int)

    public var description: String {
        switch self {
        case .emptyPlan: return "micro-steer plan is empty"
        case .tooManyVerbs(let n, let limit): return "micro-steer plan has \(n) verbs (limit \(limit))"
        case .nonFiniteCoordinate: return "micro-steer verb contains a non-finite coordinate"
        case .deltaExceedsLimit(let d, let limit): return String(format: "micro-steer delta %.1f pt exceeds limit %.1f pt", d, limit)
        case .invalidSegment(let r): return "invalid micro-steer stroke segment: \(r)"
        case .tooManyConsecutiveUndos(let n, let limit): return "micro-steer exceeded \(limit) consecutive undos (got \(n))"
        }
    }
}

/// Validated single-turn batch of micro-steering verbs emitted by a live visual pilot.
public struct MicroSteerPlan: Codable, Equatable, Sendable {
    public var verbs: [MicroSteerVerb]
    public var intent: String?

    public init(verbs: [MicroSteerVerb], intent: String? = nil) {
        self.verbs = verbs
        self.intent = intent
    }

    public func validate(bounds: MicroSteerBounds = .default, priorConsecutiveUndos: Int = 0) throws {
        guard !verbs.isEmpty else { throw MicroSteerError.emptyPlan }
        guard verbs.count <= bounds.maxVerbsPerTurn else {
            throw MicroSteerError.tooManyVerbs(verbs.count, limit: bounds.maxVerbsPerTurn)
        }
        var undos = max(0, priorConsecutiveUndos)
        for verb in verbs {
            switch verb {
            case .moveRel(let dx, let dy):
                undos = 0
                guard dx.isFinite, dy.isFinite else { throw MicroSteerError.nonFiniteCoordinate }
                let dist = hypot(dx, dy)
                if dist > bounds.maxDeltaPt { throw MicroSteerError.deltaExceedsLimit(dist, limit: bounds.maxDeltaPt) }
            case .strokeSeg(let pts, _):
                undos = 0
                guard pts.count >= 2 else { throw MicroSteerError.invalidSegment("needs at least 2 points") }
                guard pts.count <= bounds.maxSegmentPoints else {
                    throw MicroSteerError.invalidSegment("\(pts.count) points exceeds limit \(bounds.maxSegmentPoints)")
                }
                for p in pts {
                    guard p.x.isFinite, p.y.isFinite else { throw MicroSteerError.nonFiniteCoordinate }
                    let dist = hypot(p.x, p.y)
                    if dist > bounds.maxDeltaPt { throw MicroSteerError.deltaExceedsLimit(dist, limit: bounds.maxDeltaPt) }
                }
            case .clickHere, .done:
                undos = 0
            case .undo:
                undos += 1
                if undos > bounds.maxConsecutiveUndos {
                    throw MicroSteerError.tooManyConsecutiveUndos(undos, limit: bounds.maxConsecutiveUndos)
                }
            }
        }
    }

    /// Compiles a validated micro-steering plan into standard `PlanDSL` anchored at `origin` inside `windowRef`
    /// (`windowFrame` is used to clamp/map `strokeSeg` coordinates cleanly without leaving the target window).
    public func toPlanDSL(origin: ScreenPoint, windowFrame: ScreenRect,
                          hand: StrokeGeometry.HandFeel = .natural,
                          pressureGamma: Double? = nil,
                          bounds: MicroSteerBounds = .default,
                          priorConsecutiveUndos: Int = 0) throws -> String {
        try validate(bounds: bounds, priorConsecutiveUndos: priorConsecutiveUndos)
        func fmt(_ v: Double) -> String {
            let r = (v * 10.0).rounded() / 10.0
            return r.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(r))" : String(format: "%.1f", r)
        }
        var cur = origin
        var lines: [String] = []
        var stepNo = 1
        let bw = max(1.0, windowFrame.width)
        let bh = max(1.0, windowFrame.height)
        for verb in verbs {
            switch verb {
            case .moveRel(let dx, let dy):
                lines.append("\(stepNo) hover cursor+(\(fmt(dx)),\(fmt(dy))) 0")
                cur = ScreenPoint(x: max(windowFrame.minX, min(windowFrame.maxX - 1, cur.x + dx)),
                                  y: max(windowFrame.minY, min(windowFrame.maxY - 1, cur.y + dy)))
                stepNo += 1
            case .strokeSeg(let pts, let pressure):
                let coords = pts.map { rel -> String in
                    let sx = max(windowFrame.minX, min(windowFrame.maxX - 1, cur.x + rel.x)) - windowFrame.minX
                    let sy = max(windowFrame.minY, min(windowFrame.maxY - 1, cur.y + rel.y)) - windowFrame.minY
                    return "\(fmt(sx)),\(fmt(sy))"
                }
                var opts = ["box=0,0,\(fmt(bw)),\(fmt(bh))", "quality=smooth", "hand=\(hand.rawValue)"]
                if let pressure, !pressure.isEmpty { opts.append("pressure=\(pressure)") }
                if let g = pressureGamma, g.isFinite, (0.15...4.0).contains(g) {
                    opts.append("pressure_gamma=\(fmt(g))")
                }
                lines.append("\(stepNo) draw canvas \"spline \(coords.joined(separator: " "))\" \(opts.joined(separator: " "))")
                if let last = pts.last {
                    cur = ScreenPoint(x: max(windowFrame.minX, min(windowFrame.maxX - 1, cur.x + last.x)),
                                      y: max(windowFrame.minY, min(windowFrame.maxY - 1, cur.y + last.y)))
                }
                stepNo += 1
            case .clickHere:
                lines.append("\(stepNo) click cursor")
                stepNo += 1
            case .undo:
                lines.append("\(stepNo) key cmd+z")
                stepNo += 1
            case .done:
                break
            }
        }
        return lines.joined(separator: "\n")
    }
}
