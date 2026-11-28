import Foundation

/// Turns path data into pointer strokes inside a frame on screen.
public enum StrokeGeometry {
    public enum Pressure: Sendable, Hashable {
        /// Plain pointer input.
        case none
        /// Pen input that starts and ends each stroke lightly.
        case taper
        /// Pen input at one pressure (0–1).
        case constant(Double)
    }

    public struct Options: Sendable, Hashable {
        /// The coordinate space of the data (nil = 0 0 100 100).
        public var viewBox: ScreenRect?
        /// False keeps proportions (uniform scale, centred in the frame); true maps the box onto the whole frame.
        public var stretch: Bool
        public var pressure: Pressure
        /// Fastest pointer travel, in points per second.
        public var maxSpeed: Double
        /// Seconds between two pointer events.
        public var eventInterval: Double
        /// Largest distance, in points, a stroke may stray from the true curve.
        public var tolerance: Double
        /// The size, in points, below which detail is not worth a pointer event: closer points merge, and a turn
        /// between shorter segments is no corner.
        public var minSpacing: Double
        /// Most points the strokes of one call may hold together.
        public var maxPoints: Int

        public init(viewBox: ScreenRect? = nil, stretch: Bool = false, pressure: Pressure = .none, maxSpeed: Double = 2400,
                    eventInterval: Double = 0.012, tolerance: Double = 0.35, minSpacing: Double = 0.4, maxPoints: Int = 200_000) {
            self.viewBox = viewBox
            self.stretch = stretch
            self.pressure = pressure
            self.maxSpeed = maxSpeed
            self.eventInterval = eventInterval
            self.tolerance = tolerance
            self.minSpacing = minSpacing
            self.maxPoints = maxPoints
        }
    }

    public struct GeometryError: Error, CustomStringConvertible, Sendable {
        public var description: String
        public init(_ description: String) { self.description = description }
    }

    /// The names `options(_:)` reads.
    public static let optionNames = ["box", "fit", "pressure", "speed"]

    /// Reads a draw step's `key=value` settings.
    public static func options(_ settings: [String: String]) throws -> Options {
        var o = Options()
        for (key, raw) in settings.sorted(by: { $0.key < $1.key }) {
            let value = raw.trimmingCharacters(in: .whitespaces).lowercased()
            switch key.lowercased() {
            case "box":
                let n = value.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map { Double($0) ?? .nan }
                guard n.count == 4, n.allSatisfy(\.isFinite), n[2] > 0, n[3] > 0 else {
                    throw GeometryError("box: expected minx,miny,width,height with a size above 0, got \"\(raw)\"")
                }
                o.viewBox = ScreenRect(x: n[0], y: n[1], width: n[2], height: n[3])
            case "fit":
                guard value == "stretch" else { throw GeometryError("fit: expected stretch, got \"\(raw)\"") }
                o.stretch = true
            case "pressure":
                if value == "taper" {
                    o.pressure = .taper
                } else if let p = Double(value), (0...1).contains(p) {
                    o.pressure = .constant(p)
                } else {
                    throw GeometryError("pressure: expected taper or a number from 0 to 1, got \"\(raw)\"")
                }
            case "speed":
                guard let s = Double(value), s.isFinite, s > 0 else {
                    throw GeometryError("speed: expected points per second above 0, got \"\(raw)\"")
                }
                o.maxSpeed = s
            default:
                throw GeometryError("unknown draw option \"\(key)\" (the options are \(optionNames.joined(separator: ", ")))")
            }
        }
        return o
    }

    /// Throws for data `strokes` would reject whatever the frame: malformed path data or point lists.
    public static func validate(_ data: String) throws {
        _ = try parse(data)
    }

    /// Parses SVG path data (or a point list) and maps it into `frame`. One stroke per subpath.
    public static func strokes(_ data: String, in frame: ScreenRect, options: Options) throws -> [Stroke] {
        let box = options.viewBox ?? ScreenRect(x: 0, y: 0, width: 100, height: 100)
        guard [options.tolerance, options.maxSpeed, options.eventInterval].allSatisfy({ $0.isFinite && $0 > 0 }), options.minSpacing >= 0 else {
            throw GeometryError("tolerance, speed and event interval must be above 0")
        }
        guard [box.x, box.y, box.width, box.height].allSatisfy(\.isFinite), box.width > 0, box.height > 0 else {
            throw GeometryError("box: needs a size above 0")
        }
        guard [frame.x, frame.y, frame.width, frame.height].allSatisfy(\.isFinite), frame.width > 0, frame.height > 0 else {
            throw GeometryError("the target has no area to draw in")
        }
        let paths = try parse(data)
        var sx = frame.width / box.width, sy = frame.height / box.height
        if !options.stretch {
            sx = min(sx, sy)
            sy = sx
        }
        let ox = frame.x + (frame.width - box.width * sx) / 2 - box.x * sx
        let oy = frame.y + (frame.height - box.height * sy) / 2 - box.y * sy
        func map(_ p: ScreenPoint) -> ScreenPoint { ScreenPoint(x: ox + p.x * sx, y: oy + p.y * sy) }

        var out: [Stroke] = []
        var total = 0
        for path in paths {
            guard total < options.maxPoints else { throw tooManyPoints(options.maxPoints) }
            var outline = Outline(start: map(path.start), pressure: path.startPressure, tolerance: options.tolerance * flattenShare,
                                  minSpacing: options.minSpacing, limit: options.maxPoints - total, maxPoints: options.maxPoints)
            for segment in path.segments {
                switch segment {
                case .line(let to, let pressure): try outline.line(to: map(to), pressure: pressure)
                case .cubic(let c1, let c2, let to): try outline.cubic(map(c1), map(c2), to: map(to))
                case .arc(let arc): try outline.arc(arc, map: map)
                }
            }
            outline.vertices[outline.vertices.count - 1].fixed = true
            let kept = simplified(outline.vertices, tolerance: options.tolerance, curveError: options.tolerance * flattenShare,
                                  minSpacing: options.minSpacing)
            let stroke = try paced(kept, options: options, limit: options.maxPoints - total)
            total += stroke.points.count
            out.append(stroke)
        }
        return out
    }

    // MARK: Pressure

    /// Pressure at both ends of a tapered stroke.
    static let taperEnd = 0.12
    /// The part of a tapered stroke's length over which pressure builds up, and again falls off.
    static let taperRamp = 0.18
    /// The peak of the shortest tapered strokes: a dab keeps a visible body.
    static let taperFloor = 0.6
    /// Tapered strokes at least this long, in points, reach full pressure.
    static let taperFullLength = 40.0

    /// Pen pressure `distance` points into a tapered stroke of `length` points: eased up from a light start, eased
    /// down to a light end.
    public static func taper(at distance: Double, of length: Double) -> Double {
        let peak = max(taperFloor, min(1, length / taperFullLength))
        guard length > 0 else { return peak }
        let u = max(0, min(1, min(distance, length - distance) / (taperRamp * length)))
        return taperEnd + (peak - taperEnd) * u * u * (3 - 2 * u)
    }

    // MARK: Sampling

    /// The share of the tolerance flattening a curve may use; leaving out points may use the rest.
    static let flattenShare = 0.85
    /// A joint whose direction turns by more than about 11° is a corner: it is never merged away.
    static let cornerCosine = 0.98

    struct Vertex {
        var p: ScreenPoint
        /// Stroke ends and corners: always emitted, exactly.
        var fixed = false
        /// Pressure given with the point (a point list's third value).
        var pressure: Double?
        /// The edge arriving here is a chord of a curve (it may stray from it by the flattening tolerance).
        var curved = false
    }

    /// One subpath as a polyline within the flattening tolerance of its curves.
    struct Outline {
        var vertices: [Vertex]
        /// Direction and length of the segment that arrives at the last vertex.
        var incoming: (dx: Double, dy: Double, length: Double)?
        let tolerance: Double
        let minSpacing: Double
        let limit: Int
        let maxPoints: Int

        init(start: ScreenPoint, pressure: Double?, tolerance: Double, minSpacing: Double, limit: Int, maxPoints: Int) {
            vertices = [Vertex(p: start, fixed: true, pressure: pressure)]
            self.tolerance = tolerance
            self.minSpacing = minSpacing
            self.limit = limit
            self.maxPoints = maxPoints
        }

        var last: ScreenPoint { vertices[vertices.count - 1].p }

        mutating func add(_ p: ScreenPoint, pressure: Double? = nil, curved: Bool = true) throws {
            guard p.x.isFinite, p.y.isFinite else { throw GeometryError("the path leaves the range of screen coordinates") }
            guard vertices.count < limit else { throw tooManyPoints(maxPoints) }
            vertices.append(Vertex(p: p, pressure: pressure, curved: curved))
        }

        /// Ends a segment that started at vertex `joint`: the joint is a corner when the path turns there and both
        /// segments are large enough to show it.
        mutating func finish(joint: Int, leaving: (Double, Double), arriving: (Double, Double)) {
            var length = 0.0
            for i in (joint + 1)..<vertices.count { length += vertices[i - 1].p.distance(to: vertices[i].p) }
            if let a = incoming, min(a.length, length) >= minSpacing {
                let na = hypot(a.dx, a.dy), nb = hypot(leaving.0, leaving.1)
                if na > 0, nb > 0, a.dx * leaving.0 + a.dy * leaving.1 < StrokeGeometry.cornerCosine * na * nb { vertices[joint].fixed = true }
            }
            incoming = (arriving.0, arriving.1, length)
        }

        mutating func line(to p: ScreenPoint, pressure: Double?) throws {
            let from = last
            guard p != from else { return }
            let joint = vertices.count - 1
            try add(p, pressure: pressure, curved: false)
            let d = (p.x - from.x, p.y - from.y)
            finish(joint: joint, leaving: d, arriving: d)
        }

        /// Adds the points of a curve given over 0…1, each step as long as the tolerance allows: no fixed subdivision,
        /// so a gentle curve costs few pointer events and a tight one as many as it needs. `strays(a, b)` bounds how
        /// far the curve leaves its chord between two parameters; `point` is the curve at one.
        mutating func follow(maxStep: Double, end: ScreenPoint, strays: (Double, Double) -> Double, point: (Double) -> ScreenPoint) throws {
            var at = 0.0
            var step = maxStep
            while at < 1 {
                // The last two steps share what is left, instead of a full step and a sliver.
                let left = 1 - at
                var next = left <= step ? 1 : at + (left < 2 * step ? left / 2 : step)
                var bound = strays(at, next)
                var tries = 0
                while bound > tolerance, tries < 40 {
                    // The bound falls with the square of the step.
                    next = at + (next - at) * max(0.1, min(0.9, 0.97 * (tolerance / bound).squareRoot()))
                    bound = strays(at, next)
                    tries += 1
                }
                try add(next == 1 ? end : point(next))
                step = max(1e-6, min(maxStep, (next - at) * min(4, 0.97 * (tolerance / max(bound, tolerance / 16)).squareRoot())))
                at = next
            }
        }

        mutating func cubic(_ c1: ScreenPoint, _ c2: ScreenPoint, to p: ScreenPoint) throws {
            let from = last
            guard c1 != from || c2 != from || p != from else { return }
            let joint = vertices.count - 1
            let curve = Cubic(p0: from, p1: c1, p2: c2, p3: p)
            try follow(maxStep: 1, end: p, strays: { curve.piece($0, $1).strays }, point: { curve.piece(0, $0).p3 })
            func direction(_ pairs: [(ScreenPoint, ScreenPoint)]) -> (Double, Double) {
                let (a, b) = pairs.first { $0.0 != $0.1 } ?? pairs[0]
                return (b.x - a.x, b.y - a.y)
            }
            finish(joint: joint, leaving: direction([(from, c1), (from, c2), (from, p)]), arriving: direction([(c2, p), (c1, p), (from, p)]))
        }

        mutating func arc(_ arc: Arc, map: (ScreenPoint) -> ScreenPoint) throws {
            let joint = vertices.count - 1
            let centre = map(arc.centre)
            func angle(_ s: Double) -> Double { arc.start + arc.sweep * s }
            // Between two angles the arc bulges away from its chord along the middle radius, by 1 − cos(half the angle)
            // of that radius: exact for a circle, and it holds for the ellipse a stretched box makes of it. Steps of at
            // most a quarter turn keep that true.
            try follow(maxStep: min(1, .pi / 2 / abs(arc.sweep)), end: map(arc.end),
                       strays: { a, b in centre.distance(to: map(arc.point(at: angle((a + b) / 2)))) * (1 - cos(abs(arc.sweep) * (b - a) / 2)) },
                       point: { map(arc.point(at: angle($0))) })
            func direction(_ angle: Double) -> (Double, Double) {
                let v = arc.velocity(at: angle)
                let a = map(ScreenPoint(x: 0, y: 0)), b = map(v)
                return (b.x - a.x, b.y - a.y)
            }
            finish(joint: joint, leaving: direction(arc.start), arriving: direction(arc.start + arc.sweep))
        }
    }

    struct Cubic {
        var p0: ScreenPoint
        var p1: ScreenPoint
        var p2: ScreenPoint
        var p3: ScreenPoint

        func split(at u: Double) -> (Cubic, Cubic) {
            func mix(_ a: ScreenPoint, _ b: ScreenPoint) -> ScreenPoint { ScreenPoint(x: a.x + (b.x - a.x) * u, y: a.y + (b.y - a.y) * u) }
            let a = mix(p0, p1), b = mix(p1, p2), c = mix(p2, p3)
            let d = mix(a, b), e = mix(b, c)
            let f = mix(d, e)
            return (Cubic(p0: p0, p1: a, p2: d, p3: f), Cubic(p0: f, p1: e, p2: c, p3: p3))
        }

        /// The part of the curve between two parameters, as a curve of its own.
        func piece(_ a: Double, _ b: Double) -> Cubic {
            let upTo = b < 1 ? split(at: b).0 : self
            return a > 0 ? upTo.split(at: a / b).1 : upTo
        }

        /// How far the curve may leave its chord. A curve lies inside the hull of its control points; when both inner
        /// ones project onto the chord it strays at most three quarters as far from it as they do.
        var strays: Double {
            let dx = p3.x - p0.x, dy = p3.y - p0.y
            let len2 = dx * dx + dy * dy
            if len2 > 1e-18 {
                let t1 = ((p1.x - p0.x) * dx + (p1.y - p0.y) * dy) / len2, t2 = ((p2.x - p0.x) * dx + (p2.y - p0.y) * dy) / len2
                if (0...1).contains(t1), (0...1).contains(t2) {
                    let d1 = abs((p1.x - p0.x) * dy - (p1.y - p0.y) * dx), d2 = abs((p2.x - p0.x) * dy - (p2.y - p0.y) * dx)
                    return 0.75 * max(d1, d2) / len2.squareRoot()
                }
            }
            return max(StrokeGeometry.distance(p1, toSegment: p0, p3), StrokeGeometry.distance(p2, toSegment: p0, p3))
        }
    }

    static func tooManyPoints(_ limit: Int) -> GeometryError {
        GeometryError("the path needs more than \(limit) points: simplify it, draw it smaller or raise speed")
    }

    public static func distance(_ p: ScreenPoint, toSegment a: ScreenPoint, _ b: ScreenPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        let t = len2 > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2)) : 0
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    /// Leaves out the points a stroke does not need: each chord reaches as far as everything it passes stays within
    /// what the tolerance has left (all of it between straight edges, the rest of it along a flattened curve). Stroke
    /// ends and corners always stay; a point with its own pressure only goes when it is closer than `minSpacing`.
    static func simplified(_ v: [Vertex], tolerance: Double, curveError: Double, minSpacing: Double) -> [Vertex] {
        guard v.count > 2 else { return v }
        func room(_ i: Int) -> Double { tolerance - (v[i].curved ? curveError : 0) }
        var out = [v[0]]
        var anchor = 0
        while anchor < v.count - 1 {
            var end = anchor + 1
            var slack = room(end)
            // The reach is bounded so that long runs of collinear points cost linear time.
            while end < v.count - 1, end - anchor < 128, !v[end].fixed,
                  v[end].pressure == nil || v[anchor].p.distance(to: v[end].p) < minSpacing {
                let reach = min(slack, room(end + 1))
                guard ((anchor + 1)...end).allSatisfy({ distance(v[$0].p, toSegment: v[anchor].p, v[end + 1].p) <= reach }) else { break }
                slack = reach
                end += 1
            }
            out.append(v[end])
            anchor = end
        }
        return out
    }

    /// The stroke with points added wherever two would lie farther apart than the pointer may travel between two
    /// events, and with its pressures. A tapered stroke also gets enough points to show its ramps.
    static func paced(_ v: [Vertex], options: Options, limit: Int) throws -> Stroke {
        var along = [0.0]
        for i in 1..<max(1, v.count) { along.append(along[i - 1] + v[i - 1].p.distance(to: v[i].p)) }
        let length = along[along.count - 1]
        let explicit = given(v, along: along)
        var taper = false
        if explicit == nil, case .taper = options.pressure { taper = true }
        func pressure(_ i: Int, _ fraction: Double) -> Double? {
            func between(_ a: Double, _ b: Double) -> Double { fraction == 1 ? b : a + (b - a) * fraction }
            if let explicit { return between(explicit[i], explicit[i + 1]) }
            switch options.pressure {
            case .none: return nil
            case .constant(let p): return p
            case .taper: return StrokeGeometry.taper(at: between(along[i], along[i + 1]), of: length)
            }
        }
        let maxStep = options.maxSpeed * options.eventInterval
        let ramp = taperRamp * length
        var points = [v[0].p]
        var pressures: [Double] = []
        if v.count == 1 {
            if let p = explicit?[0] { pressures = [p] } else if case .constant(let p) = options.pressure { pressures = [p] } else if taper { pressures = [StrokeGeometry.taper(at: 0, of: 0)] }
        } else if let first = pressure(0, 0) {
            pressures = [first]
        }
        for i in 0..<(v.count - 1) {
            let a = v[i].p, b = v[i + 1].p
            let chord = along[i + 1] - along[i]
            var cuts = [0.0]
            if taper {
                for edge in [ramp, length - ramp] where edge > along[i] + 1e-9 && edge < along[i + 1] - 1e-9 { cuts.append(edge - along[i]) }
            }
            cuts.append(chord)
            for (from, to) in zip(cuts, cuts.dropFirst()) {
                let middle = along[i] + (from + to) / 2
                let step = taper && (middle < ramp || middle > length - ramp) ? min(maxStep, max(ramp / 4, options.minSpacing)) : maxStep
                let pieces = max(1, ((to - from) / step - 1e-9).rounded(.up))
                guard pieces.isFinite, Double(points.count) + pieces <= Double(limit) else { throw tooManyPoints(options.maxPoints) }
                for k in 1...Int(pieces) {
                    let fraction = k == Int(pieces) && to == chord ? 1 : (from + (to - from) * Double(k) / pieces) / chord
                    points.append(fraction == 1 ? b : ScreenPoint(x: a.x + (b.x - a.x) * fraction, y: a.y + (b.y - a.y) * fraction))
                    if let p = pressure(i, fraction) { pressures.append(p) }
                }
            }
        }
        return Stroke(points: points, pressures: pressures.isEmpty ? nil : pressures)
    }

    /// Pressures written with the points, one per vertex: a point without one lies between its neighbours' values.
    static func given(_ v: [Vertex], along: [Double]) -> [Double]? {
        let known = v.indices.filter { v[$0].pressure != nil }
        guard let first = known.first, let last = known.last else { return nil }
        var out = [Double](repeating: 0, count: v.count)
        var next = 0
        for i in v.indices {
            if i <= first { out[i] = v[first].pressure!; continue }
            if i >= last { out[i] = v[last].pressure!; continue }
            while known[next + 1] < i { next += 1 }
            let a = known[next], b = known[next + 1]
            if i == b { out[i] = v[b].pressure!; continue }
            let span = along[b] - along[a]
            let f = span > 0 ? (along[i] - along[a]) / span : 0
            out[i] = v[a].pressure! + (v[b].pressure! - v[a].pressure!) * f
        }
        return out
    }

    // MARK: Parsing

    enum Segment {
        case line(ScreenPoint, pressure: Double?)
        case cubic(ScreenPoint, ScreenPoint, ScreenPoint)
        case arc(Arc)
    }

    /// One subpath in the data's own coordinates. Without segments it is a dot.
    struct Path {
        var start: ScreenPoint
        var startPressure: Double?
        var segments: [Segment] = []
    }

    /// An elliptical arc by its centre: the point at `angle` is the centre plus the rotated (rx·cos, ry·sin).
    struct Arc {
        var centre: ScreenPoint
        var rx: Double
        var ry: Double
        var cosRotation: Double
        var sinRotation: Double
        var start: Double
        var sweep: Double
        var end: ScreenPoint

        func point(at angle: Double) -> ScreenPoint {
            let x = rx * cos(angle), y = ry * sin(angle)
            return ScreenPoint(x: centre.x + cosRotation * x - sinRotation * y, y: centre.y + sinRotation * x + cosRotation * y)
        }

        /// The direction of travel at `angle`.
        func velocity(at angle: Double) -> ScreenPoint {
            let x = -rx * sin(angle) * (sweep < 0 ? -1 : 1), y = ry * cos(angle) * (sweep < 0 ? -1 : 1)
            return ScreenPoint(x: cosRotation * x - sinRotation * y, y: sinRotation * x + cosRotation * y)
        }

        /// SVG's endpoint form (two radii, a rotation in degrees and two flags) as a centre form. Nil when the arc ends
        /// where it starts; radii too small to reach the end point grow until they do.
        init?(from p0: ScreenPoint, to p1: ScreenPoint, rx: Double, ry: Double, rotation: Double, large: Bool, sweep clockwise: Bool) {
            guard p0 != p1, rx != 0, ry != 0 else { return nil }
            var rx = abs(rx), ry = abs(ry)
            let phi = rotation * .pi / 180
            let cosP = cos(phi), sinP = sin(phi)
            let dx = (p0.x - p1.x) / 2, dy = (p0.y - p1.y) / 2
            let x1 = cosP * dx + sinP * dy, y1 = -sinP * dx + cosP * dy
            let lambda = x1 * x1 / (rx * rx) + y1 * y1 / (ry * ry)
            if lambda > 1 {
                rx *= lambda.squareRoot()
                ry *= lambda.squareRoot()
            }
            let denominator = rx * rx * y1 * y1 + ry * ry * x1 * x1
            var k = (max(0, rx * rx * ry * ry - denominator) / denominator).squareRoot()
            if large == clockwise { k = -k }
            let cx = k * rx * y1 / ry, cy = -k * ry * x1 / rx
            centre = ScreenPoint(x: cosP * cx - sinP * cy + (p0.x + p1.x) / 2, y: sinP * cx + cosP * cy + (p0.y + p1.y) / 2)
            start = atan2((y1 - cy) / ry, (x1 - cx) / rx)
            var delta = atan2((-y1 - cy) / ry, (-x1 - cx) / rx) - start
            if clockwise, delta < 0 { delta += 2 * .pi } else if !clockwise, delta > 0 { delta -= 2 * .pi }
            sweep = delta
            self.rx = rx
            self.ry = ry
            cosRotation = cosP
            sinRotation = sinP
            end = p1
        }
    }

    static func parse(_ data: String) throws -> [Path] {
        guard let first = data.first(where: { !$0.isWhitespace }) else { throw GeometryError("the path data is empty") }
        let paths = first.isLetter ? try parsePath(data) : try parsePoints(data)
        guard !paths.isEmpty else { throw GeometryError("the path data holds no point") }
        return paths
    }

    /// "x,y x,y; x,y,p …": points joined by straight lines, `;` between strokes, an optional pressure per point.
    static func parsePoints(_ data: String) throws -> [Path] {
        var paths: [Path] = []
        for part in data.split(separator: ";") {
            // "10, 20" is one point: spaces around a comma belong to it.
            let text = part.replacingOccurrences(of: #"\s*,\s*"#, with: ",", options: .regularExpression)
            var path: Path?
            for token in text.split(whereSeparator: \.isWhitespace) {
                let n = token.split(separator: ",", omittingEmptySubsequences: false).map { Double($0) ?? .nan }
                guard n.count == 2 || n.count == 3, n[0].isFinite, n[1].isFinite else {
                    throw GeometryError("\"\(token)\" is not a point: write x,y or x,y,pressure")
                }
                if n.count == 3, !(0...1).contains(n[2]) { throw GeometryError("the pressure in \"\(token)\" must be a number from 0 to 1") }
                let p = ScreenPoint(x: n[0], y: n[1])
                if path == nil {
                    path = Path(start: p, startPressure: n.count == 3 ? n[2] : nil)
                } else {
                    path!.segments.append(.line(p, pressure: n.count == 3 ? n[2] : nil))
                }
            }
            if let path { paths.append(path) }
        }
        return paths
    }

    struct PathScanner {
        let bytes: [UInt8]
        var i = 0

        init(_ s: String) { bytes = Array(s.utf8) }

        var atEnd: Bool { i >= bytes.count }

        static func isDigit(_ c: UInt8) -> Bool { c >= 0x30 && c <= 0x39 }

        /// Skips white space and commas.
        mutating func skip() {
            while i < bytes.count, bytes[i] == 0x20 || bytes[i] == 0x2C || (bytes[i] >= 0x09 && bytes[i] <= 0x0D) { i += 1 }
        }

        mutating func startsNumber() -> Bool {
            skip()
            guard i < bytes.count else { return false }
            return Self.isDigit(bytes[i]) || bytes[i] == 0x2E || bytes[i] == 0x2B || bytes[i] == 0x2D
        }

        func found() -> String {
            guard i < bytes.count else { return "the end of the data" }
            return "\"" + String(decoding: bytes[i..<min(bytes.count, i + 12)], as: UTF8.self) + "\""
        }

        /// A number as SVG writes it: "-.5", "1.5e-3", and ".5.5" as two numbers.
        mutating func number(for command: UInt8) throws -> Double {
            skip()
            let start = i
            if i < bytes.count, bytes[i] == 0x2B || bytes[i] == 0x2D { i += 1 }
            var digits = 0
            while i < bytes.count, Self.isDigit(bytes[i]) { i += 1; digits += 1 }
            if i < bytes.count, bytes[i] == 0x2E {
                i += 1
                while i < bytes.count, Self.isDigit(bytes[i]) { i += 1; digits += 1 }
            }
            guard digits > 0 else {
                i = start
                throw GeometryError("\(Character(UnicodeScalar(command))) needs a number where the path data has \(found())")
            }
            if i < bytes.count, bytes[i] == 0x65 || bytes[i] == 0x45 {
                var j = i + 1
                if j < bytes.count, bytes[j] == 0x2B || bytes[j] == 0x2D { j += 1 }
                if j < bytes.count, Self.isDigit(bytes[j]) {
                    while j < bytes.count, Self.isDigit(bytes[j]) { j += 1 }
                    i = j
                }
            }
            let text = String(decoding: bytes[start..<i], as: UTF8.self)
            guard let value = Double(text), value.isFinite else { throw GeometryError("\(text) is not a finite number") }
            return value
        }

        /// An arc flag: one digit, 0 or 1, which may touch the number after it.
        mutating func flag() throws -> Bool {
            skip()
            guard i < bytes.count, bytes[i] == 0x30 || bytes[i] == 0x31 else {
                throw GeometryError("A needs a flag (0 or 1) where the path data has \(found())")
            }
            i += 1
            return bytes[i - 1] == 0x31
        }
    }

    /// SVG path data: M L H V C S Q T A Z, absolute and relative, with repeated argument sets.
    static func parsePath(_ data: String) throws -> [Path] {
        var scanner = PathScanner(data)
        var paths: [Path] = []
        var current = ScreenPoint(x: 0, y: 0)
        var start = current
        var open = false
        var cubicControl: ScreenPoint?
        var quadControl: ScreenPoint?

        func append(_ segment: Segment, to p: ScreenPoint) {
            if !open {
                paths.append(Path(start: current))
                start = current
                open = true
            }
            paths[paths.count - 1].segments.append(segment)
            current = p
        }

        scanner.skip()
        while !scanner.atEnd {
            var command = scanner.bytes[scanner.i]
            guard (command >= 0x41 && command <= 0x5A) || (command >= 0x61 && command <= 0x7A) else {
                throw GeometryError("expected a path command where the path data has \(scanner.found())")
            }
            scanner.i += 1
            let name = Character(UnicodeScalar(command))
            guard "MLHVCSQTAZ".contains(name.uppercased()) else { throw GeometryError("unknown path command \"\(name)\"") }
            guard !paths.isEmpty || command == 0x4D || command == 0x6D else { throw GeometryError("path data starts with M, not \(name)") }
            if command == 0x5A || command == 0x7A {
                if open, current != start { paths[paths.count - 1].segments.append(.line(start, pressure: nil)) }
                current = start
                open = false
                cubicControl = nil
                quadControl = nil
                scanner.skip()
                continue
            }
            repeat {
                let relative = command >= 0x61
                func number() throws -> Double { try scanner.number(for: command) }
                func point() throws -> ScreenPoint {
                    let x = try number(), y = try number()
                    return relative ? ScreenPoint(x: current.x + x, y: current.y + y) : ScreenPoint(x: x, y: y)
                }
                var nextCubic: ScreenPoint?
                var nextQuad: ScreenPoint?
                switch command | 0x20 {
                case 0x6D:
                    let p = try point()
                    paths.append(Path(start: p))
                    current = p
                    start = p
                    open = true
                    // Further pairs after a move are lines.
                    command = relative ? 0x6C : 0x4C
                case 0x6C:
                    let p = try point()
                    append(.line(p, pressure: nil), to: p)
                case 0x68:
                    let x = try number()
                    let p = ScreenPoint(x: relative ? current.x + x : x, y: current.y)
                    append(.line(p, pressure: nil), to: p)
                case 0x76:
                    let y = try number()
                    let p = ScreenPoint(x: current.x, y: relative ? current.y + y : y)
                    append(.line(p, pressure: nil), to: p)
                case 0x63:
                    let c1 = try point(), c2 = try point(), p = try point()
                    append(.cubic(c1, c2, p), to: p)
                    nextCubic = c2
                case 0x73:
                    let c1 = cubicControl.map { ScreenPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                    let c2 = try point(), p = try point()
                    append(.cubic(c1, c2, p), to: p)
                    nextCubic = c2
                case 0x71, 0x74:
                    let from = current
                    var q = quadControl.map { ScreenPoint(x: 2 * from.x - $0.x, y: 2 * from.y - $0.y) } ?? from
                    if command | 0x20 == 0x71 { q = try point() }
                    let p = try point()
                    // The same curve as a cubic.
                    append(.cubic(ScreenPoint(x: from.x + (q.x - from.x) * 2 / 3, y: from.y + (q.y - from.y) * 2 / 3),
                                  ScreenPoint(x: p.x + (q.x - p.x) * 2 / 3, y: p.y + (q.y - p.y) * 2 / 3), p), to: p)
                    nextQuad = q
                default:
                    let rx = try number(), ry = try number(), rotation = try number()
                    let large = try scanner.flag(), sweep = try scanner.flag()
                    let p = try point()
                    if let arc = Arc(from: current, to: p, rx: rx, ry: ry, rotation: rotation, large: large, sweep: sweep) {
                        append(.arc(arc), to: p)
                    } else if p != current {
                        append(.line(p, pressure: nil), to: p)
                    }
                }
                cubicControl = nextCubic
                quadControl = nextQuad
            } while scanner.startsNumber()
        }
        return paths
    }
}
