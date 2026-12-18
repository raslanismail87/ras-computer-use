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
    case unsupported(String)
    case tooManyVerbs(Int, limit: Int)
    case nonFiniteCoordinate
    case deltaExceedsLimit(Double, limit: Double)
    case invalidSegment(String)
    case tooManyConsecutiveUndos(Int, limit: Int)

    public var description: String {
        switch self {
        case .unsupported(let reason): return "unsupported micro-steer program: \(reason)"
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

    private static func validateDelta(_ dx: Double, _ dy: Double, bounds: MicroSteerBounds) throws {
        guard dx.isFinite, dy.isFinite else { throw MicroSteerError.nonFiniteCoordinate }
        let distance = hypot(dx, dy)
        if distance > bounds.maxDeltaPt {
            throw MicroSteerError.deltaExceedsLimit(distance, limit: bounds.maxDeltaPt)
        }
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
                try Self.validateDelta(dx, dy, bounds: bounds)
            case .strokeSeg(let pts, _):
                undos = 0
                guard pts.count >= 2 else { throw MicroSteerError.invalidSegment("needs at least 2 points") }
                guard pts.count <= bounds.maxSegmentPoints else {
                    throw MicroSteerError.invalidSegment("\(pts.count) points exceeds limit \(bounds.maxSegmentPoints)")
                }
                for p in pts {
                    try Self.validateDelta(p.x, p.y, bounds: bounds)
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

    /// Returns the undo streak after successful execution. Read-only steps cannot reset the limit.
    @discardableResult
    public static func validateAdmittedProgram(_ program: Program, bounds: MicroSteerBounds = .default,
                                               priorConsecutiveUndos: Int = 0) throws -> Int {
        let resolved = program.resolved(with: [:])
        guard resolved.handlers.isEmpty else { throw MicroSteerError.unsupported("event handlers") }
        guard !resolved.steps.isEmpty else { throw MicroSteerError.emptyPlan }
        let steps = PlanDSL.allSteps(resolved)
        guard steps.count <= bounds.maxVerbsPerTurn else {
            throw MicroSteerError.tooManyVerbs(steps.count, limit: bounds.maxVerbsPerTurn)
        }
        var undos = max(0, priorConsecutiveUndos)
        for step in steps {
            switch step.action {
            case .hover, .click:
                guard let target = step.target, target.fallbacks.isEmpty else {
                    throw MicroSteerError.unsupported("missing or alternative pointer target")
                }
                if let offset = target.cursorOffset {
                    try validateDelta(offset.x, offset.y, bounds: bounds)
                }
                if step.action == .click { undos = 0 }
            case .draw:
                guard step.options?["fill"] == nil else {
                    throw MicroSteerError.invalidSegment("fill has a frame-dependent stroke count")
                }
                let paths: [StrokeGeometry.Path]
                do { paths = try StrokeGeometry.parse(step.text ?? "") }
                catch { throw MicroSteerError.invalidSegment("\(error)") }
                for path in paths {
                    let points = 1 + path.segments.count
                    guard points <= bounds.maxSegmentPoints else {
                        throw MicroSteerError.invalidSegment("\(points) points exceeds limit \(bounds.maxSegmentPoints)")
                    }
                }
                undos = 0
            case .key:
                guard step.text.flatMap(KeyCombo.init(parsing:)) == KeyCombo(key: "z", modifiers: [.command]) else {
                    throw MicroSteerError.unsupported("only key cmd+z is allowed")
                }
                undos += 1
                guard undos <= bounds.maxConsecutiveUndos else {
                    throw MicroSteerError.tooManyConsecutiveUndos(undos, limit: bounds.maxConsecutiveUndos)
                }
            case .wait, .frame: break
            default: throw MicroSteerError.unsupported(step.action.rawValue)
            }
        }
        return undos
    }

    public static func validateObservation(_ program: Program, window: WindowInfo, canvas: CanvasFrame?) throws {
        let resolved = program.resolved(with: [:])
        if let unseen = TaskEngine.bareRefs(resolved).first(where: { $0 != window.ref }) {
            throw MicroSteerError.unsupported("the observation did not show \(unseen)")
        }
        var bound = window.windowId != nil && canvas?.windowId == window.windowId
        for step in resolved.steps {
            if step.target?.canvasTarget != nil && !bound {
                throw MicroSteerError.unsupported("no bound canvas; use frame canvas = \(window.ref)@(x,y,w,h) first")
            }
            if step.action == .frame {
                guard step.target == nil || step.target == Target(ref: window.ref) else {
                    throw MicroSteerError.unsupported("bind the observed window \(window.ref)")
                }
                bound = true
            }
        }
    }

    public func toPlanDSL(origin: ScreenPoint, canvasFrame: ScreenRect,
                          hand: StrokeGeometry.HandFeel = .natural,
                          pressureGamma: Double? = nil,
                          bounds: MicroSteerBounds = .default,
                          priorConsecutiveUndos: Int = 0) throws -> String {
        try toPlanDSL(origin: origin, windowFrame: canvasFrame, canvasFrame: canvasFrame, hand: hand,
                      pressureGamma: pressureGamma, bounds: bounds, priorConsecutiveUndos: priorConsecutiveUndos)
    }

    public func toPlanDSL(origin: ScreenPoint, windowFrame: ScreenRect, canvasFrame: ScreenRect? = nil,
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
        let canvas = canvasFrame ?? windowFrame
        guard !canvas.isEmpty else { throw MicroSteerError.invalidSegment("empty canvas") }
        for verb in verbs {
            switch verb {
            case .moveRel(let dx, let dy):
                lines.append("\(stepNo) hover cursor+(\(fmt(dx)),\(fmt(dy))) 0")
                cur = ScreenPoint(x: max(windowFrame.minX, min(windowFrame.maxX - 1, cur.x + dx)),
                                  y: max(windowFrame.minY, min(windowFrame.maxY - 1, cur.y + dy)))
                stepNo += 1
            case .strokeSeg(let pts, let pressure):
                let coords = pts.map { rel -> String in
                    let sx = max(canvas.minX, min(canvas.maxX - 1, cur.x + rel.x)) - canvas.minX
                    let sy = max(canvas.minY, min(canvas.maxY - 1, cur.y + rel.y)) - canvas.minY
                    return "\(fmt(sx)),\(fmt(sy))"
                }
                var opts = ["box=0,0,\(fmt(canvas.width)),\(fmt(canvas.height))", "quality=smooth", "hand=\(hand.rawValue)"]
                if let pressure, !pressure.isEmpty { opts.append("pressure=\(pressure)") }
                if let g = pressureGamma, g.isFinite, (0.15...4.0).contains(g) {
                    opts.append("pressure_gamma=\(fmt(g))")
                }
                lines.append("\(stepNo) draw canvas \"spline \(coords.joined(separator: " "))\" \(opts.joined(separator: " "))")
                if let last = pts.last {
                    cur = ScreenPoint(x: max(canvas.minX, min(canvas.maxX - 1, cur.x + last.x)),
                                      y: max(canvas.minY, min(canvas.maxY - 1, cur.y + last.y)))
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
