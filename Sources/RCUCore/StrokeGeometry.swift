import Foundation

/// Turns path data into pointer strokes inside a frame on screen.
public enum StrokeGeometry {
    static func applySmoothEndpointSnap(_ points: inout [ScreenPoint], start: ScreenPoint?, end: ScreenPoint?,
                                        clipFrame: ScreenRect? = nil) {
        guard let first = points.first, let last = points.last, first.distance(to: last) > 4 else { return }
        func clipped(_ p: ScreenPoint) -> ScreenPoint {
            guard let f = clipFrame else { return p }
            return ScreenPoint(x: max(f.minX, min(f.maxX - 1, p.x)), y: max(f.minY, min(f.maxY - 1, p.y)))
        }
        let a = start == first ? first : (start.map(clipped) ?? first)
        let b = end == last ? last : (end.map(clipped) ?? last)
        guard a != first || b != last else { return }
        let length = zip(points, points.dropFirst()).reduce(0.0) { $0 + $1.0.distance(to: $1.1) }
        let radius = min(24, length * 0.35)
        guard radius > 0 else { return }

        let original = points
        func shift(_ indices: some Sequence<Int>, from origin: ScreenPoint, to destination: ScreenPoint) {
            guard destination != origin else { return }
            var previous = origin
            var distance = 0.0
            for i in indices {
                let p = original[i]
                distance += previous.distance(to: p)
                guard distance < radius else { break }
                previous = p
                let t = distance / radius
                let weight = 1 - t * t * (3 - 2 * t)
                points[i] = clipped(ScreenPoint(x: p.x + (destination.x - origin.x) * weight,
                                                y: p.y + (destination.y - origin.y) * weight))
            }
        }
        shift(points.indices, from: first, to: a)
        shift(points.indices.reversed(), from: last, to: b)
    }

    public enum Pressure: Sendable, Hashable {
        /// Plain pointer input.
        case none
        /// Pen input that starts and ends each stroke lightly.
        case taper
        /// Pen input that builds smoothly from a light start to full pressure.
        case fadeIn
        /// Pen input that starts at full pressure and eases down to a light end.
        case fadeOut
        /// Pen input that swells smoothly from light ends to a full peak in the middle.
        case swell
        /// Piecewise-linear pressure profile sampled over `0...1` (at least 2 values in `0...1`).
        case curve([Double])
        /// Pen input at one pressure (0–1).
        case constant(Double)
    }

    public enum Quality: String, Sendable, Hashable {
        /// Minimal points at uniform straight-line speed (preserves exact legacy point counts).
        case fast
        /// Stabilizer-safe pacing: curvature-adaptive speed, final 20 pt deceleration, closed-path overlap, and endpoint dwell.
        case smooth
    }

    public enum Tilt: Sendable, Hashable {
        /// Plain vertical / unspecified stylus tilt.
        case none
        /// Constant stylus tilt `(x, y)` in `-1...1`.
        case fixed(x: Double, y: Double)
        /// Tangent-aligned calligraphy tilt following stroke velocity.
        case follow(magnitude: Double = 0.45)
    }

    public enum HandFeel: String, Sendable, Hashable, CaseIterable {
        /// Exact deterministic geometry and pressure (default; preserves all precision and benchmark tests).
        case steady
        /// Subtle organic low-frequency perpendicular wobble (<= 0.55 pt, zero at endpoints) and gentle velocity-coupled pressure.
        case natural
        /// Looser hand-drawn sketch wobble (<= 1.2 pt, zero at endpoints) and stronger velocity-coupled pressure.
        case sketch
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

        /// Multiplier applied to `maxSpeed * eventInterval` on straight, non-tapered segments without per-point pressure
        /// (curves keep `tolerance`, corners remain exact vertices). Default `1.0` preserves strict unit-test pacing;
        /// live `draw` steps without an explicit `speed=` option may use `StrokeGeometry.fastStraightStrideMultiplier`.
        public var straightStrideMultiplier: Double

        /// Stroke pacing quality (`.fast` or stabilizer-safe `.smooth`).
        public var quality: Quality
        /// Stylus tilt mode propagated to stroke points.
        public var tilt: Tilt
        /// Optional stylus barrel rotation in degrees (`0..<360`) propagated to stroke points.
        public var rotation: Double?
        /// Optional override for final-point stabilizer dwell ticks (nil = `2` on `.smooth` or closed `Z` paths, else `0`).
        public var dwellEndTicks: Int?
        /// Optional override for closed-path overlap distance in points (nil = `2.5` on `.smooth` closed paths, else `0`).
        public var closureOverlapPt: Double?
        /// Optional brush diameter (in viewBox units) for closed-shape area filling via inset perimeter + even-odd serpentine scanlines.
        public var fill: Double?
        /// Response-curve gamma applied to emitted pressure (`p -> p^gamma`, default `1.0`). Use `< 1.0` (e.g. `0.5`) to
        /// linearize apps whose brush engine applies a quadratic size/opacity response.
        public var pressureGamma: Double
        /// Optional organic hand feel (default `.steady` = exact geometry with no wobble or velocity-pressure coupling).
        public var hand: HandFeel
        /// When true (`snap=edge`), snaps open-stroke endpoints onto the strongest nearby pixel edge (`<= 10 pt`).
        public var snapEdge: Bool

        public init(viewBox: ScreenRect? = nil, stretch: Bool = false, pressure: Pressure = .none, maxSpeed: Double = 2400,
                    eventInterval: Double = 0.012, tolerance: Double = 0.35, minSpacing: Double = 0.4, maxPoints: Int = 200_000,
                    straightStrideMultiplier: Double = 1.0, quality: Quality = .fast, tilt: Tilt = .none,
                    rotation: Double? = nil, dwellEndTicks: Int? = nil, closureOverlapPt: Double? = nil, fill: Double? = nil,
                    pressureGamma: Double = 1.0, hand: HandFeel = .steady, snapEdge: Bool = false) {
            self.viewBox = viewBox
            self.stretch = stretch
            self.pressure = pressure
            self.maxSpeed = maxSpeed
            self.eventInterval = eventInterval
            self.tolerance = tolerance
            self.minSpacing = minSpacing
            self.maxPoints = maxPoints
            self.straightStrideMultiplier = straightStrideMultiplier
            self.quality = quality
            self.tilt = tilt
            self.rotation = rotation
            self.dwellEndTicks = dwellEndTicks
            self.closureOverlapPt = closureOverlapPt
            self.fill = fill
            self.pressureGamma = pressureGamma
            self.hand = hand
            self.snapEdge = snapEdge
        }
    }

    /// Default straight-segment stride multiplier used by live `draw` when no explicit `speed=` is supplied.
    public static let fastStraightStrideMultiplier = 2.5
    /// Maximum straight-segment pointer spacing in screen points so paint engines never skip brush dabs.
    public static let maxFastStraightStepPt = 18.0

    public struct GeometryError: Error, CustomStringConvertible, Sendable {
        public var description: String
        public init(_ description: String) { self.description = description }
    }

    /// The names `options(_:)` reads.
    public static let optionNames = ["box", "fit", "pressure", "pressure_gamma", "hand", "snap", "speed", "quality", "tilt", "rotation", "dwell_end", "fill"]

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
                } else if value == "fade_in" || value == "fadein" {
                    o.pressure = .fadeIn
                } else if value == "fade_out" || value == "fadeout" {
                    o.pressure = .fadeOut
                } else if value == "swell" {
                    o.pressure = .swell
                } else if value.hasPrefix("curve("), value.hasSuffix(")") {
                    let inside = value.dropFirst(6).dropLast()
                    let vals = inside.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map { Double($0) ?? .nan }
                    guard vals.count >= 2, vals.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
                        throw GeometryError("pressure: curve(...) expects at least two numbers from 0 to 1, got \"\(raw)\"")
                    }
                    o.pressure = .curve(vals)
                } else if let p = Double(value), (0...1).contains(p) {
                    o.pressure = .constant(p)
                } else {
                    throw GeometryError("pressure: expected taper, fade_in, fade_out, swell, curve(p0,p1,...), or a number from 0 to 1, got \"\(raw)\"")
                }
            case "speed":
                guard let s = Double(value), s.isFinite, s > 0 else {
                    throw GeometryError("speed: expected points per second above 0, got \"\(raw)\"")
                }
                o.maxSpeed = s
            case "quality":
                guard let q = Quality(rawValue: value) else {
                    throw GeometryError("quality: expected fast or smooth, got \"\(raw)\"")
                }
                o.quality = q
            case "tilt":
                if value == "follow" {
                    o.tilt = .follow()
                } else {
                    let n = value.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map { Double($0) ?? .nan }
                    guard n.count == 2, n.allSatisfy({ $0.isFinite && (-1...1).contains($0) }) else {
                        throw GeometryError("tilt: expected follow or tx,ty in -1..1, got \"\(raw)\"")
                    }
                    o.tilt = .fixed(x: n[0], y: n[1])
                }
            case "rotation":
                guard let deg = Double(value), deg.isFinite else {
                    throw GeometryError("rotation: expected finite angle in degrees, got \"\(raw)\"")
                }
                let norm = ((deg.truncatingRemainder(dividingBy: 360.0)) + 360.0).truncatingRemainder(dividingBy: 360.0)
                o.rotation = norm
            case "dwell_end":
                guard let ticks = Int(value), (0...30).contains(ticks) else {
                    throw GeometryError("dwell_end: expected integer ticks in 0..30, got \"\(raw)\"")
                }
                o.dwellEndTicks = ticks
            case "fill":
                guard let w = Double(value), w.isFinite, w > 0 else {
                    throw GeometryError("fill: expected brush width above 0, got \"\(raw)\"")
                }
                o.fill = w
            case "pressure_gamma":
                guard let g = Double(value), g.isFinite, (0.15...4.0).contains(g) else {
                    throw GeometryError("pressure_gamma: expected number in 0.15..4.0, got \"\(raw)\"")
                }
                o.pressureGamma = g
            case "hand":
                guard let h = HandFeel(rawValue: value) else {
                    throw GeometryError("hand: expected steady, natural, or sketch, got \"\(raw)\"")
                }
                o.hand = h
            case "snap":
                guard value == "edge" || value == "none" else {
                    throw GeometryError("snap: expected edge or none, got \"\(raw)\"")
                }
                o.snapEdge = (value == "edge")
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

    /// The tight bounding box covering all paths/shapes/points in `data`, in the data's own units.
    public static func bounds(of data: String) -> ScreenRect? {
        guard let paths = try? parse(data), !paths.isEmpty else { return nil }
        var minX = Double.infinity, minY = Double.infinity
        var maxX = -Double.infinity, maxY = -Double.infinity
        func add(_ p: ScreenPoint) {
            minX = min(minX, p.x); minY = min(minY, p.y)
            maxX = max(maxX, p.x); maxY = max(maxY, p.y)
        }
        func addCubic(_ p0: ScreenPoint, _ p1: ScreenPoint, _ p2: ScreenPoint, _ p3: ScreenPoint) {
            add(p0); add(p3)
            func turns(_ a0: Double, _ a1: Double, _ a2: Double, _ a3: Double) -> [Double] {
                let a = -a0 + 3 * a1 - 3 * a2 + a3, b = 2 * (a0 - 2 * a1 + a2), c = a1 - a0
                guard abs(a) > 1e-12 else { return abs(b) > 1e-12 ? [-c / b] : [] }
                let d = b * b - 4 * a * c
                return d < 0 ? [] : [(-b + d.squareRoot()) / (2 * a), (-b - d.squareRoot()) / (2 * a)]
            }
            for t in turns(p0.x, p1.x, p2.x, p3.x) + turns(p0.y, p1.y, p2.y, p3.y) where t > 0 && t < 1 {
                let u = 1 - t
                let w0 = u * u * u, w1 = 3 * u * u * t, w2 = 3 * u * t * t, w3 = t * t * t
                add(ScreenPoint(x: w0 * p0.x + w1 * p1.x + w2 * p2.x + w3 * p3.x,
                                y: w0 * p0.y + w1 * p1.y + w2 * p2.y + w3 * p3.y))
            }
        }
        func addArc(_ arc: Arc) {
            add(arc.point(at: arc.start))
            add(arc.end)
            let tx = atan2(-arc.ry * arc.sinRotation, arc.rx * arc.cosRotation)
            let ty = atan2(arc.ry * arc.cosRotation, arc.rx * arc.sinRotation)
            for base in [tx, tx + .pi, ty, ty + .pi] {
                var along = (base - arc.start).truncatingRemainder(dividingBy: 2 * .pi)
                if arc.sweep > 0 {
                    if along < 0 { along += 2 * .pi }
                    if along > 0 && along < arc.sweep { add(arc.point(at: arc.start + along)) }
                } else {
                    if along > 0 { along -= 2 * .pi }
                    if along < 0 && along > arc.sweep { add(arc.point(at: arc.start + along)) }
                }
            }
        }
        for path in paths {
            var cur = path.start
            add(cur)
            for seg in path.segments {
                switch seg {
                case .line(let p, _):
                    add(p); cur = p
                case .cubic(let c1, let c2, let p):
                    addCubic(cur, c1, c2, p); cur = p
                case .arc(let arc):
                    addArc(arc); cur = arc.end
                }
            }
        }
        guard minX.isFinite, minY.isFinite else { return nil }
        return ScreenRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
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
        var closedRings: [[ScreenPoint]] = []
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
            let isClosedRing = path.closed || (kept.count >= 4 && kept[0].p.distance(to: kept[kept.count - 1].p) <= 2.5)
            if options.fill != nil, isClosedRing, kept.count >= 3 {
                var ring = kept.map(\.p)
                if ring.count >= 2, ring.first!.distance(to: ring.last!) <= 1e-4 {
                    ring.removeLast()
                }
                if ring.count >= 3 {
                    closedRings.append(ring)
                    continue
                }
            }
            let stroke = try paced(kept, closed: path.closed, options: options, limit: options.maxPoints - total)
            total += stroke.points.count
            out.append(stroke)
        }
        if let rawFill = options.fill, !closedRings.isEmpty {
            let brushScreenPt = max(1.0, rawFill * min(sx, sy))
            return try filledStrokes(rings: closedRings, brushDiameter: brushScreenPt, openStrokes: out, options: options)
        }
        return out
    }

    // MARK: Closed-Shape Inset Area Fill

    /// Compiles one or more screen-space closed polygon rings (using the even-odd rule so holes stay untouched)
    /// into zero-bloat inset perimeter strokes, acute-corner medial taper strokes, and connected serpentine
    /// (boustrophedon) interior scanline strokes paced for a round brush of `brushDiameter` screen points.
    public static func filledStrokes(
        rings rawRings: [[ScreenPoint]],
        brushDiameter rawBrush: Double,
        openStrokes: [Stroke] = [],
        options: Options
    ) throws -> [Stroke] {
        let rings: [[ScreenPoint]] = rawRings.compactMap { raw in
            var cleaned: [ScreenPoint] = []
            cleaned.reserveCapacity(raw.count)
            for pt in raw {
                if let last = cleaned.last, last.distance(to: pt) < 1e-4 { continue }
                cleaned.append(pt)
            }
            if cleaned.count >= 2, cleaned.first!.distance(to: cleaned.last!) < 1e-4 {
                cleaned.removeLast()
            }
            return cleaned.count >= 3 ? cleaned : nil
        }
        guard !rings.isEmpty else { return openStrokes }

        let brush = max(1.0, rawBrush)
        let inset = max(0.5, brush * 0.45)
        let dy = max(1.0, brush * 0.65)
        var out: [Stroke] = []
        var total = openStrokes.reduce(0) { $0 + $1.points.count }

        func appendPaced(_ pts: [ScreenPoint], pressures: [Double]? = nil, closed: Bool = false) throws {
            guard !pts.isEmpty else { return }
            guard total < options.maxPoints else { throw tooManyPoints(options.maxPoints) }
            var verts: [Vertex] = []
            verts.reserveCapacity(pts.count + (closed ? 1 : 0))
            for i in pts.indices {
                verts.append(Vertex(p: pts[i], fixed: i == 0 || i == pts.count - 1, pressure: pressures?[i], curved: false))
            }
            if closed, pts.count >= 3, pts.first!.distance(to: pts.last!) > 1e-4 {
                verts.append(Vertex(p: pts[0], fixed: true, pressure: pressures?.first, curved: false))
            }
            var fillOptions = options
            fillOptions.straightStrideMultiplier = 1.0
            fillOptions.maxSpeed = min(options.maxSpeed, maxFastStraightStepPt / max(1e-4, options.eventInterval))
            let stroke = try paced(verts, closed: closed, options: fillOptions, limit: options.maxPoints - total)
            total += stroke.points.count
            out.append(stroke)
        }

        // 1. Inset boundary pass + acute-corner medial taper spines.
        for ring in rings {
            let n = ring.count
            var insetRun: [ScreenPoint] = []
            var allKept = true
            for i in 0..<n {
                let prev = ring[(i - 1 + n) % n]
                let cur = ring[i]
                let next = ring[(i + 1) % n]
                let e1x = cur.x - prev.x, e1y = cur.y - prev.y
                let e2x = next.x - cur.x, e2y = next.y - cur.y
                let l1 = hypot(e1x, e1y), l2 = hypot(e2x, e2y)
                guard l1 > 1e-6, l2 > 1e-6 else { continue }
                let u1x = e1x / l1, u1y = e1y / l1
                let u2x = e2x / l2, u2y = e2y / l2
                // Left normals of incoming/outgoing edges; pick inward orientation via even-odd test.
                let n1x = -u1y, n1y = u1x
                let n2x = -u2y, n2y = u2x
                var bx = n1x + n2x
                var by = n1y + n2y
                let blen = hypot(bx, by)
                if blen > 1e-6 {
                    bx /= blen; by /= blen
                } else {
                    bx = n1x; by = n1y
                }
                let probeDist = min(inset * 0.5, min(l1, l2) * 0.35)
                let probePlus = ScreenPoint(x: cur.x + bx * probeDist, y: cur.y + by * probeDist)
                let probeMinus = ScreenPoint(x: cur.x - bx * probeDist, y: cur.y - by * probeDist)
                let plusIn = containsEvenOdd(probePlus, rings: rings)
                let minusIn = containsEvenOdd(probeMinus, rings: rings)
                if !plusIn && minusIn {
                    bx = -bx; by = -by
                } else if !plusIn && !minusIn {
                    allKept = false
                    if insetRun.count >= 2 { try appendPaced(insetRun, closed: false) }
                    insetRun.removeAll(keepingCapacity: true)
                    continue
                }

                let cosHalf = max(0.35, min(1.0, abs(bx * n1x + by * n1y)))
                let miter = min(inset / cosHalf, inset * 1.5)
                let candidate = ScreenPoint(x: cur.x + bx * miter, y: cur.y + by * miter)
                if containsEvenOdd(candidate, rings: rings) && minDistanceToEdges(candidate, rings: rings) >= inset * 0.65 {
                    insetRun.append(candidate)
                } else {
                    allKept = false
                    if insetRun.count >= 2 { try appendPaced(insetRun, closed: false) }
                    insetRun.removeAll(keepingCapacity: true)
                }

                // Acute interior corner (< 75 deg): emit a tapered medial spine into the tight apex,
                // sizing both reach and stylus pressure to exact local edge clearance so the round brush
                // stays strictly inside the boundary (zero outward bloat).
                let turnCos = max(-1.0, min(1.0, (-u1x) * u2x + (-u1y) * u2y))
                let interiorAngle = acos(turnCos)
                if interiorAngle < (75.0 * .pi / 180.0) {
                    let sinHalf = max(0.18, sin(interiorAngle * 0.5))
                    let dFull = min(inset / sinHalf, min(l1, l2) * 0.45)
                    let dStart = min(dFull * 0.45, inset * 0.5)
                    let tipStart = ScreenPoint(x: cur.x + bx * dStart, y: cur.y + by * dStart)
                    let tipEnd = ScreenPoint(x: cur.x + bx * dFull, y: cur.y + by * dFull)
                    if containsEvenOdd(tipStart, rings: rings), containsEvenOdd(tipEnd, rings: rings),
                       tipStart.distance(to: tipEnd) >= 0.5 {
                        let pEnd = min(1.0, max(0.15, minDistanceToEdges(tipEnd, rings: rings) / inset))
                        let pStart = min(pEnd, max(0.15, minDistanceToEdges(tipStart, rings: rings) / inset))
                        try appendPaced([tipStart, tipEnd], pressures: [pStart, pEnd], closed: false)
                    }
                }
            }
            if allKept && insetRun.count >= 3 {
                try appendPaced(insetRun, closed: true)
            } else if insetRun.count >= 2 {
                try appendPaced(insetRun, closed: false)
            }
        }

        // 2. Even-odd serpentine (boustrophedon) horizontal scanline fill.
        var minY = Double.infinity, maxY = -Double.infinity
        for ring in rings {
            for pt in ring {
                if pt.y < minY { minY = pt.y }
                if pt.y > maxY { maxY = pt.y }
            }
        }
        guard minY.isFinite, maxY.isFinite, maxY > minY else {
            return out + openStrokes
        }

        var ys: [Double] = []
        if maxY - minY < 2.0 * inset {
            ys.append(0.5 * (minY + maxY))
        } else {
            var y = minY + inset
            while y <= maxY - inset + 1e-6 {
                ys.append(y)
                y += dy
            }
            if let last = ys.last, (maxY - inset) - last > dy * 0.45 {
                ys.append(maxY - inset)
            }
        }

        var activeChain: [ScreenPoint] = []
        var activeLeft = 0.0
        var activeRight = 0.0
        var goingRight = true

        func flushChain() throws {
            if activeChain.count >= 2 {
                try appendPaced(activeChain, closed: false)
            } else if activeChain.count == 1 {
                try appendPaced(activeChain, closed: false)
            }
            activeChain.removeAll(keepingCapacity: true)
        }

        for y in ys {
            var crossings: [(x: Double, dxInset: Double)] = []
            for ring in rings {
                let n = ring.count
                for i in 0..<n {
                    let a = ring[i]
                    let b = ring[(i + 1) % n]
                    // Half-open Y test avoids double-counting shared vertices.
                    if (a.y <= y && b.y > y) || (b.y <= y && a.y > y) {
                        let t = (y - a.y) / (b.y - a.y)
                        let x = a.x + t * (b.x - a.x)
                        let edgeLen = hypot(b.x - a.x, b.y - a.y)
                        let dxInset = min(inset * 6.0, inset * edgeLen / max(1e-6, abs(b.y - a.y)))
                        crossings.append((x: x, dxInset: dxInset))
                    }
                }
            }
            crossings.sort { $0.x < $1.x }
            var spans: [(Double, Double)] = []
            var idx = 0
            while idx + 1 < crossings.count {
                let leftHit = crossings[idx], rightHit = crossings[idx + 1]
                idx += 2
                let l = leftHit.x + leftHit.dxInset
                let r = rightHit.x - rightHit.dxInset
                if r >= l + 0.2 * inset {
                    let pl = ScreenPoint(x: l, y: y), pr = ScreenPoint(x: r, y: y)
                    if containsEvenOdd(pl, rings: rings), containsEvenOdd(pr, rings: rings),
                       minDistanceToEdges(pl, rings: rings) >= inset * 0.80,
                       minDistanceToEdges(pr, rings: rings) >= inset * 0.80 {
                        spans.append((l, r))
                    }
                } else if rightHit.x > leftHit.x {
                    let mid = ScreenPoint(x: 0.5 * (leftHit.x + rightHit.x), y: y)
                    if containsEvenOdd(mid, rings: rings) && minDistanceToEdges(mid, rings: rings) >= inset * 0.85 {
                        spans.append((mid.x, mid.x))
                    }
                }
            }
            if spans.count == 1 {
                let (l, r) = spans[0]
                if !activeChain.isEmpty,
                   abs(l - activeLeft) <= 3.0 * dy,
                   abs(r - activeRight) <= 3.0 * dy,
                   l <= activeRight && r >= activeLeft {
                    if goingRight {
                        activeChain.append(ScreenPoint(x: l, y: y))
                        if r > l { activeChain.append(ScreenPoint(x: r, y: y)) }
                    } else {
                        activeChain.append(ScreenPoint(x: r, y: y))
                        if r > l { activeChain.append(ScreenPoint(x: l, y: y)) }
                    }
                    goingRight.toggle()
                    activeLeft = l
                    activeRight = r
                } else {
                    try flushChain()
                    goingRight = false
                    activeChain = r > l ? [ScreenPoint(x: l, y: y), ScreenPoint(x: r, y: y)] : [ScreenPoint(x: l, y: y)]
                    activeLeft = l
                    activeRight = r
                }
            } else {
                try flushChain()
                for (l, r) in spans {
                    if r > l {
                        try appendPaced([ScreenPoint(x: l, y: y), ScreenPoint(x: r, y: y)], closed: false)
                    } else {
                        try appendPaced([ScreenPoint(x: l, y: y)], closed: false)
                    }
                }
            }
        }
        try flushChain()
        out.append(contentsOf: openStrokes)
        return out
    }

    static func containsEvenOdd(_ pt: ScreenPoint, rings: [[ScreenPoint]]) -> Bool {
        var inside = false
        for ring in rings {
            let n = ring.count
            guard n >= 3 else { continue }
            for i in 0..<n {
                let a = ring[i]
                let b = ring[(i + 1) % n]
                if (a.y > pt.y) != (b.y > pt.y) {
                    let xCross = a.x + (pt.y - a.y) * (b.x - a.x) / (b.y - a.y)
                    if pt.x < xCross { inside.toggle() }
                }
            }
        }
        return inside
    }

    static func minDistanceToEdges(_ pt: ScreenPoint, rings: [[ScreenPoint]]) -> Double {
        var best = Double.infinity
        for ring in rings {
            let n = ring.count
            guard n >= 2 else { continue }
            for i in 0..<n {
                let d = distance(pt, toSegment: ring[i], ring[(i + 1) % n])
                if d < best { best = d }
            }
        }
        return best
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

    /// Evaluates any pressure profile at arc-length `distance` along a stroke of `length`.
    public static func pressureValue(for mode: Pressure, at distance: Double, of length: Double) -> Double? {
        let u = length > 0 ? max(0.0, min(1.0, distance / length)) : 0.5
        switch mode {
        case .none:
            return nil
        case .constant(let p):
            return p
        case .taper:
            return taper(at: distance, of: length)
        case .fadeIn:
            let s = u * u * (3 - 2 * u)
            return taperEnd + (1.0 - taperEnd) * s
        case .fadeOut:
            let s = u * u * (3 - 2 * u)
            return 1.0 - (1.0 - taperEnd) * s
        case .swell:
            return taperEnd + (1.0 - taperEnd) * sin(.pi * u)
        case .curve(let pts):
            guard pts.count >= 2 else { return pts.first ?? 1.0 }
            let scaled = u * Double(pts.count - 1)
            let lo = max(0, min(pts.count - 2, Int(scaled.rounded(.down))))
            let frac = scaled - Double(lo)
            if pts.count == 2 || frac <= 1e-12 { return pts[lo] }
            if frac >= 1.0 - 1e-12 { return pts[lo + 1] }
            // Monotone Hermite (Fritsch-Carlson) over uniform knots: C¹-smooth and never overshoots local extrema.
            func slope(at k: Int) -> Double {
                if k == 0 { return pts[1] - pts[0] }
                if k == pts.count - 1 { return pts[k] - pts[k - 1] }
                let d0 = pts[k] - pts[k - 1]
                let d1 = pts[k + 1] - pts[k]
                if d0 * d1 <= 0 { return 0 }
                return 2.0 * d0 * d1 / (d0 + d1)
            }
            let m0 = slope(at: lo), m1 = slope(at: lo + 1)
            let t2 = frac * frac, t3 = t2 * frac
            let val = (2 * t3 - 3 * t2 + 1) * pts[lo]
                + (t3 - 2 * t2 + frac) * m0
                + (-2 * t3 + 3 * t2) * pts[lo + 1]
                + (t3 - t2) * m1
            return max(0.0, min(1.0, val))
        }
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

    /// Default closure overlap (in screen points) for closed `Z` subpaths in `.smooth` quality mode.
    public static let defaultClosureOverlapPt = 2.5
    /// Distance from stroke start over which `.smooth` quality mode accelerates for a natural lead-in.
    static let smoothStartAccelLength = 14.0
    /// Distance from stroke end over which `.smooth` quality mode decelerates so stabilizers catch up.
    static let smoothEndDecelLength = 20.0
    /// Curvature gain `c` in the two-thirds power-law speed profile `v(κ) = v_max / (1 + c * |κ|)^(1/3)`.
    static let curvatureDrag = 28.0

    /// The stroke with points added wherever two would lie farther apart than the pointer may travel between two
    /// events, and with its pressures, optional stylus tilt/rotation, and stabilizer dwell.
    static func paced(_ rawVertices: [Vertex], closed: Bool = false, options: Options, limit: Int) throws -> Stroke {
        // Optional closed-path overlap (2–3 pt past start along first edge) so weighted brush stabilizers close cleanly.
        var v = rawVertices
        let overlapTarget = options.closureOverlapPt ?? (closed && options.quality == .smooth ? defaultClosureOverlapPt : 0)
        if closed, overlapTarget > 0, v.count >= 3 {
            var baseLen = 0.0
            for i in 1..<v.count { baseLen += v[i - 1].p.distance(to: v[i].p) }
            let capOverlap = min(overlapTarget, baseLen * 0.25)
            if capOverlap > 1e-3 {
                var remaining = capOverlap
                var idx = 0
                while remaining > 1e-6, idx < v.count - 1 {
                    let a = v[idx].p, b = v[idx + 1].p
                    let segLen = a.distance(to: b)
                    if segLen <= 1e-9 { idx += 1; continue }
                    if segLen <= remaining {
                        v.append(Vertex(p: b, fixed: true, pressure: v[idx + 1].pressure, curved: v[idx + 1].curved))
                        remaining -= segLen
                        idx += 1
                    } else {
                        let f = remaining / segLen
                        let pt = ScreenPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)
                        v.append(Vertex(p: pt, fixed: true, pressure: v[idx + 1].pressure, curved: v[idx + 1].curved))
                        remaining = 0
                    }
                }
            }
        }

        var along = [0.0]
        for i in 1..<max(1, v.count) { along.append(along[i - 1] + v[i - 1].p.distance(to: v[i].p)) }
        let length = along[along.count - 1]
        let explicit = given(v, along: along)
        let isTaper: Bool = {
            if explicit != nil { return false }
            if case .taper = options.pressure { return true }
            return false
        }()
        let hasDynamicEnvelope: Bool = {
            if explicit != nil { return false }
            switch options.pressure {
            case .taper, .fadeIn, .fadeOut, .swell, .curve: return true
            case .none, .constant: return false
            }
        }()
        let gamma = options.pressureGamma
        func calibrate(_ p: Double) -> Double {
            let clamped = max(0.0, min(1.0, p))
            return abs(gamma - 1.0) <= 1e-9 ? clamped : pow(clamped, gamma)
        }
        func pressure(_ i: Int, _ fraction: Double) -> Double? {
            func between(_ a: Double, _ b: Double) -> Double { fraction == 1 ? b : a + (b - a) * fraction }
            if let explicit { return calibrate(between(explicit[i], explicit[i + 1])) }
            return pressureValue(for: options.pressure, at: between(along[i], along[i + 1]), of: length).map(calibrate)
        }

        // Estimate discrete curvature κ at each vertex for smooth quality speed modulation: v(κ) = v_max / (1 + c * |κ|).
        var vertexCurvature = [Double](repeating: 0, count: v.count)
        if options.quality == .smooth, v.count >= 3 {
            for i in 1..<(v.count - 1) {
                let d1x = v[i].p.x - v[i - 1].p.x, d1y = v[i].p.y - v[i - 1].p.y
                let d2x = v[i + 1].p.x - v[i].p.x, d2y = v[i + 1].p.y - v[i].p.y
                let l1 = hypot(d1x, d1y), l2 = hypot(d2x, d2y)
                guard l1 > 1e-6, l2 > 1e-6 else { continue }
                let cosA = max(-1.0, min(1.0, (d1x * d2x + d1y * d2y) / (l1 * l2)))
                let turnAngle = acos(cosA)
                let avgSpan = max(1.0, 0.5 * (l1 + l2))
                vertexCurvature[i] = turnAngle / avgSpan
            }
        }

        let maxStep = options.maxSpeed * options.eventInterval
        let straightStep = maxStep * max(1.0, options.straightStrideMultiplier)
        let ramp = taperRamp * length
        var points = [v[0].p]
        var pressures: [Double] = []
        if v.count == 1 {
            if let p = explicit?[0] { pressures = [calibrate(p)] }
            else if let p = pressureValue(for: options.pressure, at: 0, of: 0) { pressures = [calibrate(p)] }
        } else if let first = pressure(0, 0) {
            pressures = [first]
        }
        for i in 0..<(v.count - 1) {
            let a = v[i].p, b = v[i + 1].p
            let chord = along[i + 1] - along[i]
            let isStraight = !hasDynamicEnvelope && explicit == nil && !v[i].curved && !v[i + 1].curved && options.quality == .fast
            var segMaxStep = isStraight ? straightStep : maxStep
            if options.quality == .smooth {
                // Two-thirds power law: human hand speed scales with R^(1/3) = |κ|^(-1/3) on curves.
                let kappa = max(vertexCurvature[i], vertexCurvature[i + 1])
                let vCurv = options.maxSpeed / pow(1.0 + curvatureDrag * abs(kappa), 1.0 / 3.0)
                let clampedV = max(options.maxSpeed * 0.15, vCurv)
                segMaxStep = min(segMaxStep, max(options.minSpacing, clampedV * options.eventInterval))
            }
            if hasDynamicEnvelope && !isTaper {
                // Ensure non-taper pressure envelopes (`fade_in`, `fade_out`, `swell`, `curve`) have enough samples
                // to render smoothly even under `quality=smooth` on low-curvature or short segments.
                segMaxStep = min(segMaxStep, max(options.minSpacing, length / 12.0))
            }
            var cuts = [0.0]
            if isTaper {
                for edge in [ramp, length - ramp] where edge > along[i] + 1e-9 && edge < along[i + 1] - 1e-9 { cuts.append(edge - along[i]) }
            } else if explicit == nil, length > 0 {
                switch options.pressure {
                case .swell:
                    let mid = 0.5 * length
                    if mid > along[i] + 1e-9 && mid < along[i + 1] - 1e-9 { cuts.append(mid - along[i]) }
                case .curve(let pts) where pts.count >= 3:
                    for k in 1..<(pts.count - 1) {
                        let knot = length * Double(k) / Double(pts.count - 1)
                        if knot > along[i] + 1e-9 && knot < along[i + 1] - 1e-9 { cuts.append(knot - along[i]) }
                    }
                default:
                    break
                }
            }
            if options.quality == .smooth, length > smoothStartAccelLength,
               smoothStartAccelLength > along[i] + 1e-9, smoothStartAccelLength < along[i + 1] - 1e-9 {
                cuts.append(smoothStartAccelLength - along[i])
            }
            if options.quality == .smooth, length > smoothEndDecelLength {
                let decelStart = length - smoothEndDecelLength
                if decelStart > along[i] + 1e-9 && decelStart < along[i + 1] - 1e-9 {
                    cuts.append(decelStart - along[i])
                }
            }
            cuts.append(chord)
            cuts.sort()
            for (from, to) in zip(cuts, cuts.dropFirst()) where to - from > 1e-9 {
                let middle = along[i] + (from + to) / 2
                var step = isTaper && (middle < ramp || middle > length - ramp) ? min(maxStep, max(ramp / 4, options.minSpacing)) : segMaxStep
                if options.quality == .smooth, length > 0 {
                    if middle < smoothStartAccelLength {
                        let accelFactor = 0.38 + 0.62 * (middle / smoothStartAccelLength)
                        step = min(step, max(options.minSpacing, maxStep * accelFactor))
                    }
                    let rem = max(0.0, length - middle)
                    if rem < smoothEndDecelLength {
                        let decelFactor = 0.30 + 0.70 * (rem / smoothEndDecelLength)
                        step = min(step, max(options.minSpacing, maxStep * decelFactor))
                    }
                }
                var pieces = max(1, Int(((to - from) / step - 1e-9).rounded(.up)))
                // Short standalone straight segments under fast stride (e.g. a 30–70 pt brush line) must emit
                // dab-safe intermediate drag points so paint engines never collapse a 1-hop drag into an endpoint dot.
                if options.straightStrideMultiplier > 1.0, v.count == 2, (to - from) >= 6.0 {
                    pieces = max(pieces, Int(((to - from) / maxFastStraightStepPt).rounded(.up)), 2)
                }
                guard Double(points.count) + Double(pieces) <= Double(limit) else { throw tooManyPoints(options.maxPoints) }
                for k in 1...pieces {
                    let fraction = k == pieces && to == chord ? 1 : (from + (to - from) * Double(k) / Double(pieces)) / chord
                    points.append(fraction == 1 ? b : ScreenPoint(x: a.x + (b.x - a.x) * fraction, y: a.y + (b.y - a.y) * fraction))
                    if let p = pressure(i, fraction) { pressures.append(p) }
                }
            }
        }

        // Optional organic hand feel: deterministic low-frequency perpendicular wobble (zero at endpoints)
        // plus subtle velocity-coupled pressure modulation (lighter on fast sweeps, firmer in tight slow turns).
        if options.hand != .steady, points.count >= 4 {
            let maxAmp: Double = options.hand == .sketch ? 1.2 : 0.55
            let pressureCoupling: Double = options.hand == .sketch ? 0.14 : 0.08
            let seedPhase = (points[0].x * 0.13 + points[0].y * 0.29 + points[points.count - 1].x * 0.07)
            var arc = [Double](repeating: 0, count: points.count)
            for idx in 1..<points.count {
                arc[idx] = arc[idx - 1] + points[idx - 1].distance(to: points[idx])
            }
            let totalArc = max(1e-6, arc[points.count - 1])
            let basePoints = points
            let maxExpectedStep = max(1e-3, maxStep)
            for idx in 1..<(points.count - 1) {
                let u = arc[idx] / totalArc
                let env = sin(Double.pi * u)
                let prev = basePoints[idx - 1], next = basePoints[idx + 1]
                let tx = next.x - prev.x, ty = next.y - prev.y
                let tLen = hypot(tx, ty)
                if tLen > 1e-6 {
                    let nx = -ty / tLen, ny = tx / tLen
                    let wave = 0.65 * sin(arc[idx] * 0.045 + seedPhase) + 0.35 * sin(arc[idx] * 0.115 - seedPhase * 1.7)
                    let offset = wave * env * maxAmp
                    points[idx] = ScreenPoint(x: basePoints[idx].x + nx * offset, y: basePoints[idx].y + ny * offset)
                }
                if idx < pressures.count {
                    let localStep = basePoints[idx - 1].distance(to: basePoints[idx])
                    let speedRatio = max(0.0, min(1.0, localStep / maxExpectedStep))
                    // Centered around 0.5 speedRatio: slower -> slightly firmer (+), faster -> slightly lighter (-).
                    let delta = (0.5 - speedRatio) * 2.0 * pressureCoupling * env
                    pressures[idx] = max(0.0, min(1.0, pressures[idx] + delta))
                }
            }
        }

        // Propagate stylus tilt and rotation across every emitted stroke point.
        var tiltX: [Double]?
        var tiltY: [Double]?
        switch options.tilt {
        case .none:
            break
        case .fixed(let tx, let ty):
            tiltX = Array(repeating: tx, count: points.count)
            tiltY = Array(repeating: ty, count: points.count)
        case .follow(let magnitude):
            var xs = [Double](repeating: 0, count: points.count)
            var ys = [Double](repeating: 0, count: points.count)
            var lastUnit = (x: 1.0, y: 0.0)
            for idx in points.indices {
                let prev = idx > 0 ? points[idx - 1] : points[idx]
                let next = idx + 1 < points.count ? points[idx + 1] : points[idx]
                let dx = next.x - prev.x, dy = next.y - prev.y
                let norm = hypot(dx, dy)
                if norm > 1e-6 {
                    lastUnit = (dx / norm, dy / norm)
                }
                xs[idx] = lastUnit.x * magnitude
                ys[idx] = lastUnit.y * magnitude
            }
            tiltX = xs
            tiltY = ys
        }
        let rotations: [Double]? = options.rotation.map { Array(repeating: $0, count: points.count) }
        let dwell = options.dwellEndTicks ?? ((options.quality == .smooth || closed) ? 2 : 0)

        return Stroke(points: points, pressures: pressures.isEmpty ? nil : pressures,
                      tiltX: tiltX, tiltY: tiltY, rotation: rotations, dwellEndTicks: dwell)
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
        var closed: Bool = false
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

    private static let shapeKeywords: Set<String> = [
        "rect", "circle", "ellipse", "line", "arrow", "poly", "polygon", "star", "grid", "hatch", "spline",
    ]

    static func parse(_ data: String) throws -> [Path] {
        guard data.first(where: { !$0.isWhitespace }) != nil else { throw GeometryError("the path data is empty") }
        let rawParts = data.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !rawParts.isEmpty else { throw GeometryError("the path data is empty") }
        var paths: [Path] = []
        for part in rawParts {
            let head = part.split(maxSplits: 1, whereSeparator: { $0.isWhitespace || $0 == "," }).first.map { $0.lowercased() } ?? ""
            if shapeKeywords.contains(head) {
                paths.append(contentsOf: try parseShape(part))
            } else if let first = part.first, first.isLetter {
                paths.append(contentsOf: try parsePath(part))
            } else {
                paths.append(contentsOf: try parsePoints(part))
            }
        }
        guard !paths.isEmpty else { throw GeometryError("the path data holds no point") }
        return paths
    }

    /// High-level geometric shape primitives compiled directly into `[Path]` in the active viewBox:
    /// `rect`, `circle`, `ellipse`, `line`, `arrow`, `poly`, `star`, `grid`, `hatch`.
    static func parseShape(_ text: String) throws -> [Path] {
        let tokens = text.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
        guard let kind = tokens.first?.lowercased() else { throw GeometryError("empty shape") }
        var nums: [Double] = []
        var opts: [String: Double] = [:]
        for tok in tokens.dropFirst() {
            if let eq = tok.firstIndex(of: "=") {
                let k = String(tok[..<eq]).lowercased()
                let vRaw = String(tok[tok.index(after: eq)...]).lowercased()
                if k == "closed", vRaw == "true" || vRaw == "false" {
                    opts[k] = vRaw == "true" ? 1.0 : 0.0
                } else {
                    guard let v = Double(vRaw), v.isFinite else { throw GeometryError("\(kind): bad option '\(tok)'") }
                    opts[k] = v
                }
            } else {
                guard let v = Double(tok), v.isFinite else { throw GeometryError("\(kind): expected number, got '\(tok)'") }
                nums.append(v)
            }
        }
        func requireCount(_ n: Int, usage: String) throws {
            guard nums.count == n else { throw GeometryError("\(kind): expected \(usage)") }
        }
        func closedPolygon(_ pts: [ScreenPoint]) -> Path {
            var p = Path(start: pts[0], closed: true)
            for pt in pts.dropFirst() { p.segments.append(.line(pt, pressure: nil)) }
            p.segments.append(.line(pts[0], pressure: nil))
            return p
        }
        func ellipsePath(cx: Double, cy: Double, rx: Double, ry: Double) -> Path {
            let left = ScreenPoint(x: cx - rx, y: cy)
            let right = ScreenPoint(x: cx + rx, y: cy)
            var p = Path(start: left, closed: true)
            if let top = Arc(from: left, to: right, rx: rx, ry: ry, rotation: 0, large: false, sweep: true),
               let bot = Arc(from: right, to: left, rx: rx, ry: ry, rotation: 0, large: false, sweep: true) {
                p.segments.append(.arc(top))
                p.segments.append(.arc(bot))
            }
            return p
        }

        switch kind {
        case "rect":
            try requireCount(4, usage: "rect x y w h [r=radius]")
            let (x, y, w, h) = (nums[0], nums[1], nums[2], nums[3])
            guard w > 0, h > 0 else { throw GeometryError("rect: width and height must be positive") }
            let r = min(max(0, opts["r"] ?? 0), min(w, h) / 2)
            if r <= 1e-6 {
                return [closedPolygon([
                    ScreenPoint(x: x, y: y), ScreenPoint(x: x + w, y: y),
                    ScreenPoint(x: x + w, y: y + h), ScreenPoint(x: x, y: y + h),
                ])]
            }
            let p0 = ScreenPoint(x: x + r, y: y)
            let p1 = ScreenPoint(x: x + w - r, y: y)
            let p2 = ScreenPoint(x: x + w, y: y + r)
            let p3 = ScreenPoint(x: x + w, y: y + h - r)
            let p4 = ScreenPoint(x: x + w - r, y: y + h)
            let p5 = ScreenPoint(x: x + r, y: y + h)
            let p6 = ScreenPoint(x: x, y: y + h - r)
            let p7 = ScreenPoint(x: x, y: y + r)
            var path = Path(start: p0, closed: true)
            path.segments.append(.line(p1, pressure: nil))
            if let a = Arc(from: p1, to: p2, rx: r, ry: r, rotation: 0, large: false, sweep: true) { path.segments.append(.arc(a)) }
            path.segments.append(.line(p3, pressure: nil))
            if let a = Arc(from: p3, to: p4, rx: r, ry: r, rotation: 0, large: false, sweep: true) { path.segments.append(.arc(a)) }
            path.segments.append(.line(p5, pressure: nil))
            if let a = Arc(from: p5, to: p6, rx: r, ry: r, rotation: 0, large: false, sweep: true) { path.segments.append(.arc(a)) }
            path.segments.append(.line(p7, pressure: nil))
            if let a = Arc(from: p7, to: p0, rx: r, ry: r, rotation: 0, large: false, sweep: true) { path.segments.append(.arc(a)) }
            return [path]

        case "circle":
            try requireCount(3, usage: "circle cx cy r")
            guard nums[2] > 0 else { throw GeometryError("circle: radius must be positive") }
            return [ellipsePath(cx: nums[0], cy: nums[1], rx: nums[2], ry: nums[2])]

        case "ellipse":
            try requireCount(4, usage: "ellipse cx cy rx ry")
            guard nums[2] > 0, nums[3] > 0 else { throw GeometryError("ellipse: radii must be positive") }
            return [ellipsePath(cx: nums[0], cy: nums[1], rx: nums[2], ry: nums[3])]

        case "line":
            try requireCount(4, usage: "line x1 y1 x2 y2")
            return [Path(start: ScreenPoint(x: nums[0], y: nums[1]), segments: [.line(ScreenPoint(x: nums[2], y: nums[3]), pressure: nil)])]

        case "arrow":
            try requireCount(4, usage: "arrow x1 y1 x2 y2 [head=size]")
            let a = ScreenPoint(x: nums[0], y: nums[1]), b = ScreenPoint(x: nums[2], y: nums[3])
            let dx = b.x - a.x, dy = b.y - a.y, len = hypot(dx, dy)
            guard len > 1e-6 else { throw GeometryError("arrow: start and end points must differ") }
            let head = opts["head"] ?? min(max(len * 0.22, 4), 18)
            guard head > 0 else { throw GeometryError("arrow: head size must be positive") }
            let ang = atan2(dy, dx)
            let spread = 28.0 * .pi / 180.0
            let w1 = ScreenPoint(x: b.x - head * cos(ang - spread), y: b.y - head * sin(ang - spread))
            let w2 = ScreenPoint(x: b.x - head * cos(ang + spread), y: b.y - head * sin(ang + spread))
            let shaft = Path(start: a, segments: [.line(b, pressure: nil)])
            let tip = Path(start: w1, segments: [.line(b, pressure: nil), .line(w2, pressure: nil)])
            return [shaft, tip]

        case "poly", "polygon":
            if nums.count >= 6 && nums.count.isMultiple(of: 2) && opts.isEmpty {
                // Explicit vertex list `poly x1,y1 x2,y2 x3,y3 ...` (auto-closed).
                let count = nums.count / 2
                guard count <= 256 else { throw GeometryError("\(kind): at most 256 vertices allowed") }
                let pts = (0..<count).map { ScreenPoint(x: nums[$0 * 2], y: nums[$0 * 2 + 1]) }
                return [closedPolygon(pts)]
            }
            try requireCount(4, usage: "poly cx cy r sides [rot=deg] or poly x1,y1 x2,y2 x3,y3 ...")
            let (cx, cy, r, sidesRaw) = (nums[0], nums[1], nums[2], nums[3])
            let sides = Int(sidesRaw.rounded())
            guard r > 0, (3...64).contains(sides), abs(Double(sides) - sidesRaw) < 1e-6 else {
                throw GeometryError("\(kind): r must be positive and sides an integer 3..64")
            }
            let rot = (opts["rot"] ?? -90.0) * .pi / 180.0
            let pts = (0..<sides).map { k -> ScreenPoint in
                let theta = rot + Double(k) * (2 * .pi / Double(sides))
                return ScreenPoint(x: cx + r * cos(theta), y: cy + r * sin(theta))
            }
            return [closedPolygon(pts)]

        case "star":
            try requireCount(5, usage: "star cx cy r1 r2 points [rot=deg]")
            let (cx, cy, r1, r2, ptsRaw) = (nums[0], nums[1], nums[2], nums[3], nums[4])
            let count = Int(ptsRaw.rounded())
            guard r1 > 0, r2 > 0, (3...32).contains(count), abs(Double(count) - ptsRaw) < 1e-6 else {
                throw GeometryError("star: radii must be positive and points an integer 3..32")
            }
            let rot = (opts["rot"] ?? -90.0) * .pi / 180.0
            let total = count * 2
            let pts = (0..<total).map { k -> ScreenPoint in
                let theta = rot + Double(k) * (.pi / Double(count))
                let rad = k.isMultiple(of: 2) ? r1 : r2
                return ScreenPoint(x: cx + rad * cos(theta), y: cy + rad * sin(theta))
            }
            return [closedPolygon(pts)]

        case "grid":
            try requireCount(6, usage: "grid x y w h cols rows")
            let (x, y, w, h) = (nums[0], nums[1], nums[2], nums[3])
            let cols = Int(nums[4].rounded()), rows = Int(nums[5].rounded())
            guard w > 0, h > 0, (1...50).contains(cols), (1...50).contains(rows) else {
                throw GeometryError("grid: positive w/h and cols/rows in 1..50 required")
            }
            var out: [Path] = []
            for c in 0...cols {
                let px = x + w * Double(c) / Double(cols)
                out.append(Path(start: ScreenPoint(x: px, y: y), segments: [.line(ScreenPoint(x: px, y: y + h), pressure: nil)]))
            }
            for r in 0...rows {
                let py = y + h * Double(r) / Double(rows)
                out.append(Path(start: ScreenPoint(x: x, y: py), segments: [.line(ScreenPoint(x: x + w, y: py), pressure: nil)]))
            }
            return out

        case "hatch":
            try requireCount(5, usage: "hatch x y w h step [angle=deg]")
            let (x, y, w, h, step) = (nums[0], nums[1], nums[2], nums[3], nums[4])
            guard w > 0, h > 0, step > 0 else { throw GeometryError("hatch: w, h and step must be positive") }
            let angle = (opts["angle"] ?? 45.0) * .pi / 180.0
            let dx = cos(angle), dy = sin(angle)
            let nx = -dy, ny = dx
            let corners = [
                ScreenPoint(x: x, y: y), ScreenPoint(x: x + w, y: y),
                ScreenPoint(x: x + w, y: y + h), ScreenPoint(x: x, y: y + h),
            ]
            let proj = corners.map { $0.x * nx + $0.y * ny }
            guard let lo = proj.min(), let hi = proj.max() else { return [] }
            let lineCount = Int(((hi - lo) / step).rounded(.down))
            guard lineCount <= 120 else { throw GeometryError("hatch: too many lines (\(lineCount) > 120); increase step") }
            var out: [Path] = []
            var d = lo + step
            while d < hi - 1e-6 {
                // Clip line nx*X + ny*Y = d against [x, x+w] x [y, y+h].
                var hits: [ScreenPoint] = []
                if abs(ny) > 1e-9 {
                    for ex in [x, x + w] {
                        let ey = (d - nx * ex) / ny
                        if ey >= y - 1e-6 && ey <= y + h + 1e-6 { hits.append(ScreenPoint(x: ex, y: min(max(ey, y), y + h))) }
                    }
                }
                if abs(nx) > 1e-9 {
                    for ey in [y, y + h] {
                        let ex = (d - ny * ey) / nx
                        if ex >= x - 1e-6 && ex <= x + w + 1e-6 { hits.append(ScreenPoint(x: min(max(ex, x), x + w), y: ey)) }
                    }
                }
                // Deduplicate corner hits and take the two extreme endpoints along (dx, dy).
                if hits.count >= 2 {
                    let sorted = hits.sorted { ($0.x * dx + $0.y * dy) < ($1.x * dx + $1.y * dy) }
                    if let p0 = sorted.first, let p1 = sorted.last, hypot(p1.x - p0.x, p1.y - p0.y) > 1e-4 {
                        out.append(Path(start: p0, segments: [.line(p1, pressure: nil)]))
                    }
                }
                d += step
            }
            if out.isEmpty {
                out.append(Path(start: ScreenPoint(x: x, y: y + h / 2), segments: [.line(ScreenPoint(x: x + w, y: y + h / 2), pressure: nil)]))
            }
            return out

        case "spline":
            // Centripetal Catmull-Rom (α = 0.5, cusp/loop-free): `spline x1,y1 x2,y2 x3,y3 ... [closed=1]`.
            guard nums.count >= 4, nums.count.isMultiple(of: 2) else {
                throw GeometryError("spline: expected at least 2 coordinate pairs (spline x1,y1 x2,y2 ... [closed=1])")
            }
            let rawCount = nums.count / 2
            guard rawCount <= 256 else { throw GeometryError("spline: at most 256 waypoints allowed") }
            var pts: [ScreenPoint] = []
            pts.reserveCapacity(rawCount)
            for k in 0..<rawCount {
                let pt = ScreenPoint(x: nums[k * 2], y: nums[k * 2 + 1])
                if let last = pts.last, last.distance(to: pt) < 1e-9 { continue }
                pts.append(pt)
            }
            let closedFlag = (opts["closed"] ?? 0) >= 0.5
            if closedFlag, pts.count >= 2, pts.first!.distance(to: pts.last!) < 1e-9 {
                pts.removeLast()
            }
            guard pts.count >= 2 else {
                return [Path(start: pts.first ?? ScreenPoint(x: nums[0], y: nums[1]))]
            }
            if pts.count == 2 {
                var path = Path(start: pts[0], closed: closedFlag)
                path.segments.append(.line(pts[1], pressure: nil))
                if closedFlag { path.segments.append(.line(pts[0], pressure: nil)) }
                return [path]
            }
            var path = Path(start: pts[0], closed: closedFlag)
            let n = pts.count
            let spanCount = closedFlag ? n : (n - 1)
            for i in 0..<spanCount {
                let p0: ScreenPoint
                let p1: ScreenPoint
                let p2: ScreenPoint
                let p3: ScreenPoint
                if closedFlag {
                    p0 = pts[(i - 1 + n) % n]
                    p1 = pts[i % n]
                    p2 = pts[(i + 1) % n]
                    p3 = pts[(i + 2) % n]
                } else {
                    p1 = pts[i]
                    p2 = pts[i + 1]
                    p0 = i == 0 ? ScreenPoint(x: 2 * p1.x - p2.x, y: 2 * p1.y - p2.y) : pts[i - 1]
                    p3 = i + 2 >= n ? ScreenPoint(x: 2 * p2.x - p1.x, y: 2 * p2.y - p1.y) : pts[i + 2]
                }
                let d01 = max(1e-6, p0.distance(to: p1).squareRoot())
                let d12 = max(1e-6, p1.distance(to: p2).squareRoot())
                let d23 = max(1e-6, p2.distance(to: p3).squareRoot())
                let m1x = d12 * ((p1.x - p0.x) / d01 - (p2.x - p0.x) / (d01 + d12) + (p2.x - p1.x) / d12)
                let m1y = d12 * ((p1.y - p0.y) / d01 - (p2.y - p0.y) / (d01 + d12) + (p2.y - p1.y) / d12)
                let m2x = d12 * ((p2.x - p1.x) / d12 - (p3.x - p1.x) / (d12 + d23) + (p3.x - p2.x) / d23)
                let m2y = d12 * ((p2.y - p1.y) / d12 - (p3.y - p1.y) / (d12 + d23) + (p3.y - p2.y) / d23)
                let c1 = ScreenPoint(x: p1.x + m1x / 3.0, y: p1.y + m1y / 3.0)
                let c2 = ScreenPoint(x: p2.x - m2x / 3.0, y: p2.y - m2y / 3.0)
                path.segments.append(.cubic(c1, c2, p2))
            }
            return [path]

        default:
            throw GeometryError("unknown shape '\(kind)'")
        }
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
                if open {
                    if current != start { paths[paths.count - 1].segments.append(.line(start, pressure: nil)) }
                    paths[paths.count - 1].closed = true
                }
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
