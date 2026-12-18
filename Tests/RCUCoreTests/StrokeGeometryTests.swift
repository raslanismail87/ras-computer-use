import Foundation
import Testing
@testable import RCUCore

extension PlanLanguageSuite {
    @Suite struct StrokeGeometryTests {
        /// The default box as the frame: data coordinates are screen points.
        static let unit = ScreenRect(x: 0, y: 0, width: 100, height: 100)
        /// No speed limit worth the name: only the points the shape needs.
        static let shape = StrokeGeometry.Options(maxSpeed: 1e9)

        static func points(_ data: String, in frame: ScreenRect = unit, _ options: StrokeGeometry.Options = shape) throws -> [[ScreenPoint]] {
            try StrokeGeometry.strokes(data, in: frame, options: options).map(\.points)
        }

        static func p(_ x: Double, _ y: Double) -> ScreenPoint { ScreenPoint(x: x, y: y) }

        static func distance(_ q: ScreenPoint, to line: [ScreenPoint]) -> Double {
            zip(line, line.dropFirst()).map { StrokeGeometry.distance(q, toSegment: $0, $1) }.min() ?? q.distance(to: line[0])
        }

        static func close(_ a: [ScreenPoint], _ b: [ScreenPoint], within eps: Double = 1e-9) -> Bool {
            a.count == b.count && zip(a, b).allSatisfy { $0.distance(to: $1) <= eps }
        }

        static func close(_ a: [Double]?, _ b: [Double]) -> Bool {
            a?.count == b.count && zip(a ?? [], b).allSatisfy { abs($0 - $1) <= 1e-9 }
        }

        static func cubic(_ c: [ScreenPoint], _ t: Double) -> ScreenPoint {
            let u = 1 - t
            let w = [u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t]
            return p(zip(w, c).map { $0 * $1.x }.reduce(0, +), zip(w, c).map { $0 * $1.y }.reduce(0, +))
        }

        static func message(_ data: String, _ options: StrokeGeometry.Options = shape) -> String? {
            do { _ = try StrokeGeometry.strokes(data, in: unit, options: options); return nil } catch { return "\(error)" }
        }

        // MARK: Options

        @Test func optionsReadBoxFitPressureAndSpeed() throws {
            let o = try StrokeGeometry.options(["box": "0,0,24,24", "fit": "stretch", "pressure": "taper", "speed": "900"])
            #expect(o.viewBox == ScreenRect(x: 0, y: 0, width: 24, height: 24) && o.stretch && o.pressure == .taper && o.maxSpeed == 900)
            #expect(try StrokeGeometry.options(["pressure": "0.4"]).pressure == .constant(0.4))
            #expect(try StrokeGeometry.options(["box": "-10 -10 20 20"]).viewBox == ScreenRect(x: -10, y: -10, width: 20, height: 20))
            let plain = try StrokeGeometry.options([:])
            #expect(plain.viewBox == nil && !plain.stretch && plain.pressure == .none && plain.maxSpeed == 2400)
        }

        @Test(arguments: [("box", "0,0,24"), ("box", "0,0,0,24"), ("box", "a,b,c,d"), ("fit", "cover"), ("pressure", "1.5"), ("pressure", "hard"),
                          ("speed", "0"), ("speed", "fast"), ("speed", "inf"), ("colour", "red")])
        func malformedOptionsAreRejectedByName(_ key: String, _ value: String) {
            do {
                _ = try StrokeGeometry.options([key: value])
                Issue.record("\(key)=\(value) was accepted")
            } catch {
                #expect("\(error)".contains(key), "\(error)")
            }
        }

        // MARK: Mapping

        @Test func theBoxKeepsItsProportionsCentredUnlessStretched() throws {
            let frame = ScreenRect(x: 10, y: 20, width: 200, height: 100)
            #expect(try Self.points("M0 0 L100 100", in: frame) == [[Self.p(60, 20), Self.p(160, 120)]])
            var o = Self.shape
            o.stretch = true
            #expect(try Self.points("M0 0 L100 100", in: frame, o) == [[Self.p(10, 20), Self.p(210, 120)]])
            o.viewBox = ScreenRect(x: 10, y: 10, width: 20, height: 40)
            #expect(try Self.points("M10 10 L30 50", in: frame, o) == [[Self.p(10, 20), Self.p(210, 120)]])
            o.stretch = false
            #expect(try Self.points("M10 10 L30 50", in: frame, o) == [[Self.p(85, 20), Self.p(135, 120)]])
        }

        // MARK: Commands

        @Test func linesInEveryFormAbsoluteAndRelative() throws {
            #expect(try Self.points("M10 10 L20 10 H30 V20 l5 5 h-15 v-5") == [[Self.p(10, 10), Self.p(30, 10), Self.p(30, 20), Self.p(35, 25), Self.p(20, 25), Self.p(20, 20)]])
            #expect(try Self.points("M0 0 10 0 10 10") == [[Self.p(0, 0), Self.p(10, 0), Self.p(10, 10)]], "pairs after M are lines")
            #expect(try Self.points("m5 5 10 0 0 10") == [[Self.p(5, 5), Self.p(15, 5), Self.p(15, 15)]], "pairs after m are relative lines")
            #expect(try Self.points("M0 0H10 20V5 9") == [[Self.p(0, 0), Self.p(20, 0), Self.p(20, 9)]], "repeated H and V extend the same line")
        }

        @Test func numbersAsSvgWritesThem() throws {
            #expect(try Self.points("M1.5e1-.5.5.5") == [[Self.p(15, -0.5), Self.p(0.5, 0.5)]])
            #expect(try Self.points("M 1.5e-3,0 L+1E1 2.") == [[Self.p(0.0015, 0), Self.p(10, 2)]])
        }

        @Test func closingReturnsToTheStartAndTheNextSubpathBeginsThere() throws {
            #expect(try Self.points("M10 10 L50 10 L50 50 Z") == [[Self.p(10, 10), Self.p(50, 10), Self.p(50, 50), Self.p(10, 10)]])
            #expect(try Self.points("M10 10 L50 10 L50 50 z l0 30") == [[Self.p(10, 10), Self.p(50, 10), Self.p(50, 50), Self.p(10, 10)], [Self.p(10, 10), Self.p(10, 40)]])
            #expect(try Self.points("M10 10 L50 10 M20 20 L20 60").count == 2, "each M starts a stroke")
        }

        @Test func aSubpathWithOnePointIsADot() throws {
            #expect(try Self.points("M 10 10") == [[Self.p(10, 10)]])
            #expect(try Self.points("M10 10 Z") == [[Self.p(10, 10)]])
            #expect(try Self.points("M10 10 L10 10") == [[Self.p(10, 10)]])
            #expect(try Self.points("M 10 10 M 20 20 L 30 30") == [[Self.p(10, 10)], [Self.p(20, 20), Self.p(30, 30)]])
            #expect(try Self.points("40,40") == [[Self.p(40, 40)]])
        }

        @Test func cubicsAndTheirSmoothContinuation() throws {
            let frame = ScreenRect(x: 0, y: 0, width: 400, height: 400)
            let line = try #require(try Self.points("M0 50 C 0 0 50 0 50 50 S 100 100 100 50", in: frame).first)
            #expect(line.first == Self.p(0, 200) && line.last == Self.p(400, 200))
            // S mirrors the previous second control point: the second curve runs through (75, 87.5).
            #expect(Self.distance(Self.p(300, 350), to: line) <= 0.35)
            #expect(Self.distance(Self.p(100, 50), to: line) <= 0.35, "the first curve's middle")
            let relative = try #require(try Self.points("M0 50 c 0 -50 50 -50 50 0 s 50 50 50 0", in: frame).first)
            #expect(Self.close(relative, line))
            // Without a cubic before it, S starts straight from the current point.
            let alone = try #require(try Self.points("M0 0 S 100 0 100 100", in: frame).first)
            let control = [Self.p(0, 0), Self.p(0, 0), Self.p(400, 0), Self.p(400, 400)]
            #expect(Self.distance(Self.cubic(control, 0.5), to: alone) <= 0.35)
        }

        @Test func quadraticsAndTheirSmoothContinuation() throws {
            let frame = ScreenRect(x: 0, y: 0, width: 200, height: 200)
            var o = Self.shape
            o.viewBox = ScreenRect(x: 0, y: -100, width: 200, height: 200)
            let line = try #require(try Self.points("M0 0 Q 50 100 100 0 T 200 0", in: frame, o).first)
            #expect(line.first == Self.p(0, 100) && line.last == Self.p(200, 100))
            #expect(Self.distance(Self.p(50, 150), to: line) <= 0.35, "the first curve peaks at (50, 50)")
            #expect(Self.distance(Self.p(150, 50), to: line) <= 0.35, "T mirrors the control point: the second peaks at (150, -50)")
            let relative = try #require(try Self.points("M0 0 q 50 100 100 0 t 100 0", in: frame, o).first)
            #expect(Self.close(relative, line))
        }

        @Test func arcsLieOnTheirCircle() throws {
            let frame = ScreenRect(x: 0, y: 0, width: 400, height: 400)
            let circle = try #require(try Self.points("M 90 50 A 40 40 0 1 1 10 50 A 40 40 0 1 1 90 50", in: frame).first)
            let centre = Self.p(200, 200)
            #expect(circle.count > 16)
            #expect(circle.allSatisfy { abs($0.distance(to: centre) - 160) < 1e-6 })
            // No chord cuts deeper into the circle than the tolerance.
            for (a, b) in zip(circle, circle.dropFirst()) {
                #expect(160 - Self.p((a.x + b.x) / 2, (a.y + b.y) / 2).distance(to: centre) <= 0.35)
            }
            #expect(circle.first == Self.p(360, 200) && circle.last == Self.p(360, 200))
            #expect(circle.contains { $0.distance(to: Self.p(40, 200)) < 1e-9 }, "the joint of the two arcs")
        }

        @Test func arcFlagsChooseTheSideAndTheSize() throws {
            let root = 40 * 0.5.squareRoot()
            // Sweep 1 turns towards positive angles: from (90,50) down to (50,90) around (50,50).
            let turning = try #require(try Self.points("M 90 50 A 40 40 0 0 1 50 90").first)
            #expect(Self.distance(Self.p(50 + root, 50 + root), to: turning) <= 0.35)
            // Sweep 0 takes the other small arc, around (90,90).
            let other = try #require(try Self.points("M 90 50 A 40 40 0 0 0 50 90").first)
            #expect(Self.distance(Self.p(90 - root, 90 - root), to: other) <= 0.35)
            // The large arc goes the long way round its centre.
            let large = try #require(try Self.points("M 90 50 A 40 40 0 1 1 50 90").first)
            #expect(Self.distance(Self.p(90 + root, 90 + root), to: large) <= 0.35)
            // Relative end point, flags packed against the numbers.
            let packed = try #require(try Self.points("M90 50a40 40 0 01-40 40").first)
            #expect(Self.close(packed, turning))
        }

        @Test func radiiTooSmallGrowAndRotatedEllipsesKeepTheirEnds() throws {
            let half = try #require(try Self.points("M0 50 A 1 1 0 0 1 100 50").first)
            #expect(half.allSatisfy { abs($0.distance(to: Self.p(50, 50)) - 50) < 1e-6 })
            #expect(Self.distance(Self.p(50, 0), to: half) <= 0.35)

            let from = Self.p(20, 60), to = Self.p(80, 30)
            let arc = try #require(StrokeGeometry.Arc(from: from, to: to, rx: 40, ry: 20, rotation: 30, large: false, sweep: true))
            #expect(arc.point(at: arc.start).distance(to: from) < 1e-9)
            #expect(arc.point(at: arc.start + arc.sweep).distance(to: to) < 1e-9)
            #expect(arc.sweep > 0 && arc.sweep < .pi)
            // Every emitted point satisfies the rotated ellipse's equation.
            let line = try #require(try Self.points("M20 60 A 40 20 30 0 1 80 30").first)
            let c = cos(Double.pi / 6), s = sin(Double.pi / 6)
            for q in line {
                let dx = q.x - arc.centre.x, dy = q.y - arc.centre.y
                let u = (c * dx + s * dy) / arc.rx, v = (-s * dx + c * dy) / arc.ry
                #expect(abs(u * u + v * v - 1) < 1e-9)
            }
            #expect(arc.rx > 40 && abs(arc.rx / arc.ry - 2) < 1e-9, "radii too small for the distance grow in proportion")
            #expect(try Self.points("M0 0 A 0 10 0 0 1 30 40") == [[Self.p(0, 0), Self.p(30, 40)]], "a zero radius is a straight line")
        }

        // MARK: Sampling

        @Test(arguments: [0.35, 0.1, 1.5])
        func aFlattenedCurveStaysWithinTheTolerance(_ tolerance: Double) throws {
            let frame = ScreenRect(x: 0, y: 0, width: 800, height: 800)
            var o = Self.shape
            o.tolerance = tolerance
            let control = [Self.p(10, 90), Self.p(10, -40), Self.p(90, 140), Self.p(90, 10)]
            let line = try #require(try Self.points("M 10 90 C 10 -40 90 140 90 10", in: frame, o).first)
            var worst = 0.0
            for i in 0...1000 {
                let q = Self.cubic(control, Double(i) / 1000)
                worst = max(worst, Self.distance(Self.p(q.x * 8, q.y * 8), to: line))
            }
            #expect(worst <= tolerance + 1e-9, "strays \(worst)")
            // Adaptive, not dense: a looser tolerance needs clearly fewer points.
            var loose = o
            loose.tolerance = tolerance * 4
            let fewer = try #require(try Self.points("M 10 90 C 10 -40 90 140 90 10", in: frame, loose).first)
            #expect(fewer.count < line.count && line.count < Int(1400 / (8 * tolerance).squareRoot()))
        }

        @Test func aStretchedArcStaysWithinTheToleranceOfItsEllipse() throws {
            var o = Self.shape
            o.stretch = true
            let frame = ScreenRect(x: 0, y: 0, width: 900, height: 300)
            let line = try #require(try Self.points("M 90 50 A 40 40 0 1 1 10 50 A 40 40 0 1 1 90 50", in: frame, o).first)
            var worst = 0.0
            for i in 0..<720 {
                let a = Double(i) / 720 * 2 * .pi
                worst = max(worst, Self.distance(Self.p(450 + 360 * cos(a), 150 + 120 * sin(a)), to: line))
            }
            #expect(worst <= 0.35 + 1e-9, "strays \(worst)")
        }

        @Test func pointsAreNeverFartherApartThanTheSpeedAllows() throws {
            let frame = ScreenRect(x: 0, y: 0, width: 1000, height: 1000)
            let straight = try #require(try Self.points("M0 50 L100 50", in: frame, StrokeGeometry.Options()).first)
            #expect(straight.count == 36, "1000 points at 28.8 per event are 35 steps")
            #expect(zip(straight, straight.dropFirst()).allSatisfy { abs($0.distance(to: $1) - 1000.0 / 35) < 1e-9 })
            let slow = try #require(try Self.points("M0 50 L100 50", in: frame, StrokeGeometry.Options(maxSpeed: 600)).first)
            #expect(slow.count == 140)
            for data in ["M 10 90 C 10 -40 90 140 90 10", "M 90 50 A 40 40 0 1 1 10 50", "M0 0 L100 0 L100 100 Z", "0,0 100,100; 5,90 95,10"] {
                for stroke in try Self.points(data, in: frame, StrokeGeometry.Options(maxSpeed: 1200)) {
                    #expect(zip(stroke, stroke.dropFirst()).allSatisfy { $0.distance(to: $1) <= 1200 * 0.012 + 1e-9 }, "\(data)")
                }
            }
        }

        @Test func aStraightSegmentGetsOnlyThePointsTheSpeedNeeds() throws {
            #expect(try Self.points("M10 10 L30 10", in: Self.unit, StrokeGeometry.Options()) == [[Self.p(10, 10), Self.p(30, 10)]])
            #expect(try Self.points("M10 10 L70 10", in: Self.unit, StrokeGeometry.Options()).first?.count == 4, "60 points need three steps of 20")
        }

        @Test func cornersAreAlwaysPointsOfTheStroke() throws {
            let frame = ScreenRect(x: 0, y: 0, width: 1000, height: 1000)
            let square = try #require(try Self.points("M10 10 L50 10 L50 50 L10 50 Z", in: frame, StrokeGeometry.Options()).first)
            for corner in [Self.p(100, 100), Self.p(500, 100), Self.p(500, 500), Self.p(100, 500)] { #expect(square.contains(corner)) }
            // A cusp between two curves, and a corner a hair past a curve's dense end.
            let cusp = try #require(try Self.points("M0 50 Q 25 0 50 50 Q 75 0 100 50", in: frame, StrokeGeometry.Options()).first)
            #expect(cusp.contains(Self.p(500, 500)))
            let hook = try #require(try Self.points("M0 0 C 30 0 50 20 50 50 L 50.5 49.5 L 100 49.5", in: Self.unit).first)
            #expect(hook.contains(Self.p(50, 50)) && hook.contains(Self.p(50.5, 49.5)))
        }

        @Test func pointsTheShapeDoesNotNeedAreLeftOut() throws {
            // Fifty points along one straight line are a line.
            let dense = (0...50).map { "\(Double($0) * 0.4),10" }.joined(separator: " ")
            #expect(try Self.points(dense) == [[Self.p(0, 10), Self.p(20, 10)]])
            // A polygon of 360 sides is a circle within the tolerance, drawn with far fewer points; none strays.
            let ring = (0...360).map { i -> ScreenPoint in
                let a = Double(i) * .pi / 180
                return Self.p(50 + 40 * cos(a), 50 + 40 * sin(a))
            }
            let line = try #require(try Self.points(ring.map { "\($0.x),\($0.y)" }.joined(separator: " ")).first)
            #expect(line.count < 60 && line.count > 12)
            #expect(ring.allSatisfy { Self.distance($0, to: line) <= 0.35 + 1e-9 })
            // Near-duplicates collapse; a detour larger than the tolerance stays.
            #expect(try Self.points("M0 0 L50 0 L50.01 0.01 L100 0") == [[Self.p(0, 0), Self.p(100, 0)]])
            #expect(try Self.points("M0 0 L50 3 L100 0").first?.count == 3)
        }

        // MARK: Pressure

        @Test func plainStrokesCarryNoPressureAndConstantOnesOneValue() throws {
            let frame = ScreenRect(x: 0, y: 0, width: 500, height: 500)
            #expect(try StrokeGeometry.strokes("M0 0 L100 100", in: frame, options: StrokeGeometry.Options()).allSatisfy { $0.pressures == nil })
            let pen = try #require(try StrokeGeometry.strokes("M0 0 L100 100", in: frame, options: StrokeGeometry.Options(pressure: .constant(0.7))).first)
            #expect(pen.pressures?.count == pen.points.count && pen.pressures?.allSatisfy { $0 == 0.7 } == true)
            #expect(try StrokeGeometry.strokes("M5 5", in: frame, options: StrokeGeometry.Options(pressure: .constant(0.7))).first?.pressures == [0.7])
        }

        @Test func aTaperedStrokeStartsAndEndsLightAndEasesToFullPressure() throws {
            let frame = ScreenRect(x: 0, y: 0, width: 500, height: 500)
            let stroke = try #require(try StrokeGeometry.strokes("M0 50 L100 50", in: frame, options: StrokeGeometry.Options(pressure: .taper)).first)
            let pressures = try #require(stroke.pressures)
            #expect(pressures.count == stroke.points.count)
            #expect(abs(pressures[0] - 0.12) < 1e-9 && abs(pressures[pressures.count - 1] - 0.12) < 1e-9)
            #expect(pressures.max() == 1)
            for (point, pressure) in zip(stroke.points, pressures) {
                let d = min(point.x, 500 - point.x)
                if d >= 90 - 1e-9 { #expect(abs(pressure - 1) < 1e-9, "full pressure between the ramps") }
                if d < 89 { #expect(pressure < 1) }
            }
            // Monotonic up, then down, with at least four steps on each ramp.
            let peak = try #require(pressures.firstIndex(of: 1))
            #expect(peak >= 4 && zip(pressures[...peak], pressures[1...peak]).allSatisfy { $0 < $1 })
            let fall = try #require(pressures.lastIndex(of: 1))
            #expect(pressures.count - 1 - fall >= 4 && zip(pressures[fall...], pressures[(fall + 1)...]).allSatisfy { $0 > $1 })
            // Eased, not linear: halfway up the ramp is halfway in pressure, a quarter up is well below a quarter.
            #expect(abs(StrokeGeometry.taper(at: 45, of: 500) - 0.56) < 1e-9)
            #expect(StrokeGeometry.taper(at: 22.5, of: 500) < 0.12 + 0.88 * 0.2)
        }

        @Test func shortTaperedStrokesKeepAVisibleBody() throws {
            let short = try #require(try StrokeGeometry.strokes("M10 10 L20 10", in: Self.unit, options: StrokeGeometry.Options(pressure: .taper)).first)
            let pressures = try #require(short.pressures)
            #expect(pressures.max() == 0.6, "a 10-point dab peaks at the floor")
            #expect(abs(pressures[0] - 0.12) < 1e-9 && short.points.count >= 5)
            #expect(short.points.first == Self.p(10, 10) && short.points.last == Self.p(20, 10))
            let medium = try #require(try StrokeGeometry.strokes("M10 10 L42 10", in: Self.unit, options: StrokeGeometry.Options(pressure: .taper)).first)
            #expect(medium.pressures?.max() == 0.8, "32 of the 40 points a full-pressure stroke needs")
            #expect(try StrokeGeometry.strokes("M10 10", in: Self.unit, options: StrokeGeometry.Options(pressure: .taper)).first?.pressures == [0.6])
        }

        // MARK: Point lists

        @Test func pointListsSplitIntoStrokesAndCarryTheirPressures() throws {
            let frame = ScreenRect(x: 0, y: 0, width: 1000, height: 1000)
            let strokes = try StrokeGeometry.strokes("10,10 20,10; 30,30,0.2 40,30,0.8 ;", in: frame, options: StrokeGeometry.Options(pressure: .taper))
            #expect(strokes.count == 2)
            #expect(strokes[0].points.first == Self.p(100, 100) && strokes[0].points.last == Self.p(200, 100))
            #expect(abs((strokes[0].pressures?.first ?? 0) - 0.12) < 1e-9, "a stroke without its own pressures follows the option")
            // The second stroke's 100 points need four steps: its own pressures win and are interpolated along it.
            #expect(strokes[1].points.count == 5)
            #expect(Self.close(strokes[1].pressures, [0.2, 0.35, 0.5, 0.65, 0.8]))
            #expect(try Self.points("10, 20 30 ,40\n50,20") == [[Self.p(10, 20), Self.p(30, 40), Self.p(50, 20)]], "spaces around commas, any white space between points")
            #expect(try Self.points("-5,3 5,-3") == [[Self.p(-5, 3), Self.p(5, -3)]], "a leading sign is no path command")
        }

        @Test func aPointWithoutPressureLiesBetweenItsNeighbours() throws {
            let stroke = try #require(try StrokeGeometry.strokes("0,0,0.2 50,50 100,0,1", in: Self.unit, options: Self.shape).first)
            #expect(stroke.points == [Self.p(0, 0), Self.p(50, 50), Self.p(100, 0)])
            #expect(Self.close(stroke.pressures, [0.2, 0.6, 1]))
            let leading = try #require(try StrokeGeometry.strokes("0,0 50,50,0.5 100,0", in: Self.unit, options: Self.shape).first)
            #expect(leading.pressures == [0.5, 0.5, 0.5], "the nearest given pressure extends to the ends")
            // Points that carry a pressure are data, not detail: they stay where a plain line would lose them.
            #expect(try StrokeGeometry.strokes("0,0,0.1 50,0,0.9 100,0,0.1", in: Self.unit, options: Self.shape).first?.pressures == [0.1, 0.9, 0.1])
        }

        // MARK: Guard rails

        @Test(arguments: ["", "   \n", "L 10 10", "M 10", "M 10 10 X 5 5", "M 10 10 L 5", "M 1e999 0", "M0 0 A 10 10 0 2 0 5 5", "M0 0 Z 5 5",
                          "M0 0 L 5 5 #", "10 20", "10,20,3", "10,20,-0.1", "10,x", "1,2,3,4", "nan,1", ";;", "M inf 0"])
        func malformedDataIsRejected(_ data: String) {
            #expect(throws: StrokeGeometry.GeometryError.self) { try StrokeGeometry.strokes(data, in: Self.unit, options: Self.shape) }
            #expect(throws: StrokeGeometry.GeometryError.self) { try StrokeGeometry.validate(data) }
        }

        @Test func errorsSayWhatIsWrong() {
            #expect(Self.message("")?.contains("empty") == true)
            #expect(Self.message("L 10 10")?.contains("starts with M") == true)
            #expect(Self.message("M 10 10 X 5")?.contains("\"X\"") == true)
            #expect(Self.message("M 1e999 0")?.contains("finite") == true)
            #expect(Self.message("10,20,3")?.contains("pressure") == true)
            #expect(Self.message("M 10 10 L 5")?.contains("L needs a number") == true)
        }

        @Test func thePointCapIsEnforcedWithAClearError() throws {
            var o = StrokeGeometry.Options(maxSpeed: 0.01)
            #expect(Self.message("M0 0 L100 100", o)?.contains("200000") == true, "141 points of travel in steps of 0.00012")
            o = StrokeGeometry.Options(maxPoints: 30)
            #expect(Self.message("M0 0 L100 0 L0 1 L100 2 L0 3 L100 4 L0 5 L100 6 L0 7 L100 8 L0 9 L100 10", o)?.contains("30") == true)
            #expect(Self.message((0..<60).map { "M\($0) 0" }.joined(), o) != nil, "dots count too")
            #expect(try StrokeGeometry.strokes("M0 0 L100 0", in: Self.unit, options: o).first?.points.count == 5)
        }

        @Test func aFrameOrOptionWithoutSizeIsRejected() {
            #expect(throws: StrokeGeometry.GeometryError.self) { try StrokeGeometry.strokes("M0 0 L1 1", in: ScreenRect(x: 0, y: 0, width: 0, height: 10), options: Self.shape) }
            #expect(throws: StrokeGeometry.GeometryError.self) { try StrokeGeometry.strokes("M0 0 L1 1", in: Self.unit, options: StrokeGeometry.Options(tolerance: 0)) }
            #expect(throws: StrokeGeometry.GeometryError.self) { try StrokeGeometry.strokes("M0 0 L1 1", in: Self.unit, options: StrokeGeometry.Options(viewBox: ScreenRect(x: 0, y: 0, width: 0, height: 5))) }
            #expect(throws: Never.self) { try StrokeGeometry.validate("M0 0 C 1 1 2 2 3 3 Z") }
        }

        @Test func explicitSpeedUsesProvidedRefreshEventInterval() throws {
            let canvas = ScreenRect(x: 0, y: 0, width: 1000, height: 1000)
            let resolved = ResolvedTarget(handle: nil, element: nil, frame: canvas, point: canvas.center, via: "test")
            let pacedStep = Step(id: 1, action: .draw, text: "M 0 0 L 1000 0", options: ["speed": "1200"])
            let fast = try TaskEngine.drawing(pacedStep, resolved: resolved, in: nil, eventInterval: 0.0085)
            let slow = try TaskEngine.drawing(pacedStep, resolved: resolved, in: nil, eventInterval: 0.017)
            #expect(abs(fast.options.eventInterval - 0.0085) < 1e-9)
            #expect(abs(slow.options.eventInterval - 0.017) < 1e-9)
            #expect(fast.strokes[0].points.count > slow.strokes[0].points.count)
            #expect(fast.strokes[0].points.first == slow.strokes[0].points.first)
            #expect(fast.strokes[0].points.last == slow.strokes[0].points.last)

            let defaultStep = Step(id: 2, action: .draw, text: "M 0 0 L 1000 0")
            let unpaced = try TaskEngine.drawing(defaultStep, resolved: resolved, in: nil, eventInterval: 0.0085)
            #expect(unpaced.options.eventInterval == StrokeGeometry.Options().eventInterval)
        }

        @Test func smoothDynamicPressureEnvelopesHitPeakKnots() throws {
            let curveOpts = StrokeGeometry.Options(pressure: .curve([0.05, 1.0, 0.05]), maxSpeed: 2400, quality: .smooth)
            let curveStroke = try #require(StrokeGeometry.strokes("M 0 50 L 100 50", in: Self.unit, options: curveOpts).first)
            let curvePressures = try #require(curveStroke.pressures)
            #expect(curvePressures.count >= 13)
            #expect(curvePressures.contains(where: { abs($0 - 1.0) < 1e-6 }), "curve peak must be sampled directly")
            #expect(abs((curvePressures.first ?? 0) - 0.05) < 1e-6)
            #expect(abs((curvePressures.last ?? 0) - 0.05) < 1e-6)

            let swellOpts = StrokeGeometry.Options(pressure: .swell, maxSpeed: 2400, quality: .smooth)
            let swellStroke = try #require(StrokeGeometry.strokes("M 0 50 L 100 50", in: Self.unit, options: swellOpts).first)
            let swellPressures = try #require(swellStroke.pressures)
            #expect(swellPressures.count >= 13)
            #expect(swellPressures.contains(where: { abs($0 - 1.0) < 1e-6 }), "swell peak must be sampled directly")
        }
    }
}
