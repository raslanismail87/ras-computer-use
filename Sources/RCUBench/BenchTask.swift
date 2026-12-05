import Foundation
import RCUCore

/// SplitMix64: the same seed gives the same task on every machine and Swift version.
public struct SeededRandom: Sendable {
    private var state: UInt64

    public init(seed: UInt64) { state = seed }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    public mutating func unit() -> Double { Double(next() >> 11) / Double(UInt64(1) << 53) }

    public mutating func range(_ lo: Double, _ hi: Double) -> Double { lo + (hi - lo) * unit() }
}

public enum BenchKind: String, Codable, Sendable, CaseIterable {
    /// Follow an outline that only pixels show.
    case trace
    /// Move a handle onto a target.
    case drag
    /// Click a target that keeps moving.
    case chase
    /// Draw a multi-shape original geometric scene on the canvas.
    case scene
    /// Click inside seeded geometric regions (including concave shapes) shown only in pixels.
    case regions

    public var levels: ClosedRange<Int> {
        switch self {
        case .trace, .drag: return 1...3
        case .chase: return 1...4
        case .scene, .regions: return 1...2
        }
    }
}

/// One benchmark task, generated from its kind, level and seed. Coordinates are canvas points, origin top left.
/// Nothing a task draws is exposed through accessibility: only the canvas itself is, as a group named "Canvas".
public struct BenchTask: Codable, Sendable, Hashable {
    public static let canvas = ScreenRect(x: 0, y: 0, width: 480, height: 360)

    public var kind: BenchKind
    public var level: Int
    public var seed: UInt64
    public var trace: Trace?
    public var drag: Drag?
    public var chase: Chase?
    public var scene: Scene?
    public var regions: Regions?

    public struct Scene: Codable, Sendable, Hashable {
        public struct Shape: Codable, Sendable, Hashable {
            public var name: String
            /// SVG path data in canvas points.
            public var path: String
        }
        public var shapes: [Shape]
        public var tolerance: Double
    }

    public struct Regions: Codable, Sendable, Hashable {
        public struct Target: Codable, Sendable, Hashable {
            public var id: String
            public var label: String
            /// Closed polygon vertices in canvas points.
            public var polygon: [ScreenPoint]
            /// Guaranteed interior seed point (safe for concave shapes).
            public var seedPoint: ScreenPoint
        }
        public var targets: [Target]
    }

    public struct Trace: Codable, Sendable, Hashable {
        /// SVG path data in canvas points.
        public var path: String
        /// How far, in points, a drawn point may lie from the outline and still count as on it.
        public var tolerance: Double
    }

    public struct Drag: Codable, Sendable, Hashable {
        /// Centre of the square handle.
        public var start: ScreenPoint
        public var side: Double
        /// Centre of the ring the handle must end on.
        public var target: ScreenPoint
        public var tolerance: Double

        public var ringRadius: Double { side / 2 + 6 }
    }

    public struct Chase: Codable, Sendable, Hashable {
        public var start: ScreenPoint
        /// Points per second; the dot bounces off the canvas edges.
        public var velocity: ScreenPoint
        public var radius: Double
        public var hitsWanted: Int

        public var speed: Double { velocity.distance(to: ScreenPoint(x: 0, y: 0)) }

        /// Where the dot is `t` seconds after the task started.
        public func position(at t: Double) -> ScreenPoint {
            let c = BenchTask.canvas
            return ScreenPoint(x: Self.bounce(start.x + velocity.x * t, c.minX + radius, c.maxX - radius),
                               y: Self.bounce(start.y + velocity.y * t, c.minY + radius, c.maxY - radius))
        }

        /// `u` folded into `lo…hi` as a ball reflecting off both walls.
        static func bounce(_ u: Double, _ lo: Double, _ hi: Double) -> Double {
            let span = hi - lo
            guard span > 0 else { return lo }
            var m = (u - lo).truncatingRemainder(dividingBy: 2 * span)
            if m < 0 { m += 2 * span }
            return lo + (m <= span ? m : 2 * span - m)
        }
    }

    public struct InvalidLevel: Error, CustomStringConvertible {
        public var description: String
    }

    public init(kind: BenchKind, level: Int, seed: UInt64) throws {
        guard kind.levels.contains(level) else {
            throw InvalidLevel(description: "\(kind.rawValue) has levels \(kind.levels.lowerBound)…\(kind.levels.upperBound), not \(level)")
        }
        self.kind = kind
        self.level = level
        self.seed = seed
        // The kind and level are mixed in so that seed 1 of each task is an unrelated draw.
        var rng = SeededRandom(seed: seed &* 1_000_003 &+ UInt64(level) &* 7919 &+ UInt64(BenchKind.allCases.firstIndex(of: kind) ?? 0))
        switch kind {
        case .trace: trace = Trace(path: Self.outline(level: level, rng: &rng), tolerance: 3)
        case .drag: drag = Self.dragTask(level: level, rng: &rng)
        case .chase: chase = Self.chaseTask(level: level, rng: &rng)
        case .scene: scene = Self.sceneTask(level: level, rng: &rng)
        case .regions: regions = Self.regionsTask(level: level, rng: &rng)
        }
    }

    /// What the window asks for, in words a person (or a planner) is given.
    public var instruction: String {
        switch kind {
        case .trace: return "Trace the grey outline on the canvas."
        case .drag: return "Drag the blue square into the centre of the red ring."
        case .chase: return "Click the moving orange dot \(chase?.hitsWanted ?? 5) times."
        case .scene: return "Trace all \(scene?.shapes.count ?? 4) grey geometric shapes on the canvas."
        case .regions: return "Click inside each of the \(regions?.targets.count ?? 3) red regions on the canvas."
        }
    }

    public var name: String { "\(kind.rawValue)-\(level)-s\(seed)" }

    // MARK: Generation

    static func f(_ v: Double) -> String { String(format: "%.2f", v) }

    /// Level 1 a circle, level 2 a five-pointed star (sharp corners), level 3 an open curve through six points.
    static func outline(level: Int, rng: inout SeededRandom) -> String {
        let c = canvas
        switch level {
        case 1:
            let r = rng.range(80, 120)
            let cx = rng.range(r + 30, c.maxX - r - 30), cy = rng.range(r + 20, c.maxY - r - 20)
            return "M \(f(cx - r)) \(f(cy)) A \(f(r)) \(f(r)) 0 1 0 \(f(cx + r)) \(f(cy)) A \(f(r)) \(f(r)) 0 1 0 \(f(cx - r)) \(f(cy)) Z"
        case 2:
            let outer = rng.range(110, 150), inner = outer * 0.45
            let cx = rng.range(outer + 20, c.maxX - outer - 20), cy = rng.range(outer + 15, c.maxY - outer - 15)
            let turn = rng.range(0, 2 * .pi / 5)
            let corners = (0..<10).map { i -> ScreenPoint in
                let a = turn + Double(i) * .pi / 5 - .pi / 2
                let r = i % 2 == 0 ? outer : inner
                return ScreenPoint(x: cx + r * cos(a), y: cy + r * sin(a))
            }
            return "M " + corners.map { "\(f($0.x)) \(f($0.y))" }.joined(separator: " L ") + " Z"
        default:
            let xs = (0..<6).map { 40 + Double($0) * 80 + rng.range(-15, 15) }
            let points = xs.map { ScreenPoint(x: $0, y: rng.range(50, c.maxY - 50)) }
            return catmullRom(points)
        }
    }

    /// A smooth open curve through `p` as cubic Béziers (Catmull-Rom, ends repeated).
    static func catmullRom(_ p: [ScreenPoint]) -> String {
        var d = "M \(f(p[0].x)) \(f(p[0].y))"
        for i in 0..<(p.count - 1) {
            let p0 = p[max(i - 1, 0)], p1 = p[i], p2 = p[i + 1], p3 = p[min(i + 2, p.count - 1)]
            let c1 = ScreenPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6)
            let c2 = ScreenPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
            d += " C \(f(c1.x)) \(f(c1.y)) \(f(c2.x)) \(f(c2.y)) \(f(p2.x)) \(f(p2.y))"
        }
        return d
    }

    /// Smaller handles at higher levels: 48, 24 and 12 points.
    static func dragTask(level: Int, rng: inout SeededRandom) -> Drag {
        let side = [48.0, 24, 12][level - 1]
        let margin = side / 2 + 20
        let c = canvas
        let start = ScreenPoint(x: rng.range(margin, 170), y: rng.range(margin, c.maxY - margin))
        let target = ScreenPoint(x: rng.range(310, c.maxX - margin), y: rng.range(margin, c.maxY - margin))
        return Drag(start: start, side: side, target: target, tolerance: 3)
    }

    /// A still dot at level 1, then 60, 180 and 400 points per second.
    static func chaseTask(level: Int, rng: inout SeededRandom) -> Chase {
        let radius = 14.0
        let speed = [0.0, 60, 180, 400][level - 1]
        let c = canvas
        let start = ScreenPoint(x: rng.range(radius + 40, c.maxX - radius - 40), y: rng.range(radius + 40, c.maxY - radius - 40))
        // Away from the axes, so the dot never runs along an edge.
        let angle = rng.range(0.2, .pi / 2 - 0.2) + Double(Int(rng.range(0, 4))) * .pi / 2
        return Chase(start: start, velocity: ScreenPoint(x: speed * cos(angle), y: speed * sin(angle)), radius: radius, hitsWanted: 5)
    }

    /// Level 1: square left, circle centre, triangle right, horizontal baseline underneath.
    /// Level 2: diamond, circle, pentagon, plus two connecting segments.
    static func sceneTask(level: Int, rng: inout SeededRandom) -> Scene {
        func rectPath(cx: Double, cy: Double, half: Double) -> String {
            "M \(f(cx - half)) \(f(cy - half)) L \(f(cx + half)) \(f(cy - half)) L \(f(cx + half)) \(f(cy + half)) L \(f(cx - half)) \(f(cy + half)) Z"
        }
        func circlePath(cx: Double, cy: Double, r: Double) -> String {
            "M \(f(cx - r)) \(f(cy)) A \(f(r)) \(f(r)) 0 1 0 \(f(cx + r)) \(f(cy)) A \(f(r)) \(f(r)) 0 1 0 \(f(cx - r)) \(f(cy)) Z"
        }
        func polyPath(cx: Double, cy: Double, r: Double, sides: Int, startAngle: Double) -> String {
            let pts = (0..<sides).map { i -> ScreenPoint in
                let a = startAngle + Double(i) * (2 * .pi / Double(sides))
                return ScreenPoint(x: cx + r * cos(a), y: cy + r * sin(a))
            }
            return "M " + pts.map { "\(f($0.x)) \(f($0.y))" }.joined(separator: " L ") + " Z"
        }
        if level == 1 {
            let sqX = rng.range(80, 108), sqY = rng.range(115, 165), sqHalf = rng.range(34, 44)
            let ciX = rng.range(228, 252), ciY = rng.range(115, 165), ciR = rng.range(36, 46)
            let trX = rng.range(372, 400), trY = rng.range(120, 170), trR = rng.range(38, 48)
            let baseY = rng.range(275, 315), baseL = rng.range(45, 70), baseR = rng.range(410, 435)
            return Scene(shapes: [
                .init(name: "square", path: rectPath(cx: sqX, cy: sqY, half: sqHalf)),
                .init(name: "circle", path: circlePath(cx: ciX, cy: ciY, r: ciR)),
                .init(name: "triangle", path: polyPath(cx: trX, cy: trY, r: trR, sides: 3, startAngle: -.pi / 2)),
                .init(name: "baseline", path: "M \(f(baseL)) \(f(baseY)) L \(f(baseR)) \(f(baseY))"),
            ], tolerance: 4)
        } else {
            let dX = rng.range(85, 110), dY = rng.range(105, 145), dR = rng.range(36, 46)
            let cX = rng.range(230, 250), cY = rng.range(95, 135), cR = rng.range(34, 44)
            let pX = rng.range(368, 395), pY = rng.range(105, 145), pR = rng.range(36, 46)
            let bY = rng.range(265, 305), bMidX = rng.range(225, 255), bMidY = rng.range(225, 255)
            return Scene(shapes: [
                .init(name: "diamond", path: polyPath(cx: dX, cy: dY, r: dR, sides: 4, startAngle: -.pi / 2)),
                .init(name: "circle", path: circlePath(cx: cX, cy: cY, r: cR)),
                .init(name: "pentagon", path: polyPath(cx: pX, cy: pY, r: pR, sides: 5, startAngle: -.pi / 2)),
                .init(name: "left-link", path: "M \(f(dX)) \(f(bY)) L \(f(bMidX)) \(f(bMidY))"),
                .init(name: "right-link", path: "M \(f(bMidX)) \(f(bMidY)) L \(f(pX)) \(f(bY))"),
            ], tolerance: 4)
        }
    }

    /// Level 1: 3 seeded convex geometric regions across the canvas.
    /// Level 2: 5 seeded regions including an L-shaped concave polygon whose bounding-box centre lies outside it.
    static func regionsTask(level: Int, rng: inout SeededRandom) -> Regions {
        func regularPoly(cx: Double, cy: Double, r: Double, sides: Int, angle: Double) -> [ScreenPoint] {
            (0..<sides).map { i in
                let a = angle + Double(i) * (2 * .pi / Double(sides))
                return ScreenPoint(x: cx + r * cos(a), y: cy + r * sin(a))
            }
        }
        if level == 1 {
            let centers: [(Double, Double, Int, String)] = [
                (rng.range(75, 120), rng.range(90, 250), 4, "left"),
                (rng.range(215, 265), rng.range(90, 250), 8, "middle"),
                (rng.range(360, 405), rng.range(90, 250), 6, "right"),
            ]
            let targets = centers.enumerated().map { idx, spec -> Regions.Target in
                let r = rng.range(26, 36)
                let rot = rng.range(0, .pi / 4)
                let poly = regularPoly(cx: spec.0, cy: spec.1, r: r, sides: spec.2, angle: rot)
                return Regions.Target(id: "r\(idx + 1)", label: spec.3, polygon: poly, seedPoint: ScreenPoint(x: spec.0, y: spec.1))
            }
            return Regions(targets: targets)
        } else {
            // Top-left: L-shaped concave polygon. Bounding box is [x, x+w] x [y, y+h], whose centre (x+w/2, y+h/2)
            // falls strictly outside the L's two arms of thickness t < min(w,h)/2.
            let lx = rng.range(45, 70), ly = rng.range(45, 65)
            let lw = 96.0, lh = 96.0, arm = 30.0
            let lPoly = [
                ScreenPoint(x: lx, y: ly),
                ScreenPoint(x: lx + arm, y: ly),
                ScreenPoint(x: lx + arm, y: ly + lh - arm),
                ScreenPoint(x: lx + lw, y: ly + lh - arm),
                ScreenPoint(x: lx + lw, y: ly + lh),
                ScreenPoint(x: lx, y: ly + lh),
            ]
            let lSeed = ScreenPoint(x: lx + arm / 2, y: ly + lh - arm / 2)
            let others: [(Double, Double, Int, String)] = [
                (rng.range(220, 260), rng.range(75, 115), 8, "top-mid"),
                (rng.range(375, 415), rng.range(75, 115), 5, "top-right"),
                (rng.range(175, 225), rng.range(245, 290), 4, "bottom-left"),
                (rng.range(355, 405), rng.range(245, 290), 6, "bottom-right"),
            ]
            var targets = [Regions.Target(id: "r1", label: "l-shape", polygon: lPoly, seedPoint: lSeed)]
            for (i, spec) in others.enumerated() {
                let r = rng.range(24, 32)
                let poly = regularPoly(cx: spec.0, cy: spec.1, r: r, sides: spec.2, angle: rng.range(0, .pi / 3))
                targets.append(Regions.Target(id: "r\(i + 2)", label: spec.3, polygon: poly, seedPoint: ScreenPoint(x: spec.0, y: spec.1)))
            }
            return Regions(targets: targets)
        }
    }
}
