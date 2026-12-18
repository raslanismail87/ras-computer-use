import Foundation
@testable import RCUCore
import Testing

@Suite("Natural cursor, servo, and micro-steering")
struct NaturalCursorAndServoTests {
    private static let frame = ScreenRect(x: 0, y: 0, width: 400, height: 400)

    @Test func pressureGammaAndHandFeelOptions() throws {
        let gammaOpts = try StrokeGeometry.options([
            "box": "0,0,400,400", "pressure": "0.25", "pressure_gamma": "0.5",
        ])
        let stroke = try #require(try StrokeGeometry.strokes("M 0 100 L 200 100", in: Self.frame, options: gammaOpts).first)
        let ps = try #require(stroke.pressures)
        #expect(ps.allSatisfy { abs($0 - 0.5) < 1e-6 }, "0.25^0.5 should calibrate to 0.5")

        let steadyOpts = try StrokeGeometry.options(["box": "0,0,400,400", "quality": "smooth", "pressure": "0.6", "hand": "steady"])
        let naturalOpts = try StrokeGeometry.options(["box": "0,0,400,400", "quality": "smooth", "pressure": "0.6", "hand": "natural"])
        let sSteady = try #require(try StrokeGeometry.strokes("M 20 200 L 380 200", in: Self.frame, options: steadyOpts).first)
        let sNatural = try #require(try StrokeGeometry.strokes("M 20 200 L 380 200", in: Self.frame, options: naturalOpts).first)
        let sNatural2 = try #require(try StrokeGeometry.strokes("M 20 200 L 380 200", in: Self.frame, options: naturalOpts).first)
        // Deterministic & exact endpoints preserved while interior deviates softly within 0.55 pt.
        #expect(sNatural.points == sNatural2.points)
        #expect(sNatural.points.first == sSteady.points.first)
        #expect(sNatural.points.last == sSteady.points.last)
        let maxDev = zip(sSteady.points, sNatural.points).map { $0.distance(to: $1) }.max() ?? 0
        #expect(maxDev > 0.02 && maxDev <= 0.56)

        // Monotone Hermite curve never overshoots extrema and stays exact at knots.
        let cOpts = try StrokeGeometry.options(["box": "0,0,400,400", "pressure": "curve(0.1,1.0,0.1)", "quality": "smooth"])
        let cStroke = try #require(try StrokeGeometry.strokes("M 0 100 L 300 100", in: Self.frame, options: cOpts).first)
        let cp = try #require(cStroke.pressures)
        #expect(cp.allSatisfy { $0 >= 0.1 - 1e-9 && $0 <= 1.0 + 1e-9 })
        #expect(cp.contains(where: { abs($0 - 1.0) < 1e-6 }))

        #expect(throws: StrokeGeometry.GeometryError.self) {
            _ = try StrokeGeometry.options(["pressure_gamma": "9.0"])
        }
        #expect(throws: StrokeGeometry.GeometryError.self) {
            _ = try StrokeGeometry.options(["hand": "wild"])
        }
    }

    @Test func capturedImageFlipAndCrosshair() {
        // 4x2 image: pixel (0,0)=red, pixel (3,0)=blue.
        var px = [UInt8](repeating: 20, count: 4 * 2 * 4)
        px[0] = 250; px[1] = 0; px[2] = 0; px[3] = 255
        let bOff = 3 * 4
        px[bOff] = 0; px[bOff + 1] = 0; px[bOff + 2] = 240; px[bOff + 3] = 255
        let img = CapturedImage(width: 4, height: 2, pixels: px, origin: ScreenPoint(x: 10, y: 20), scale: 1)
        let flipped = img.flippedHorizontally()
        #expect(flipped.pixels[0] == 0 && flipped.pixels[2] == 240)
        #expect(flipped.pixels[bOff] == 250 && flipped.pixels[bOff + 2] == 0)

        let big = CapturedImage(width: 32, height: 32, pixels: [UInt8](repeating: 40, count: 32 * 32 * 4),
                                origin: ScreenPoint(x: 0, y: 0), scale: 1)
        let marked = big.drawingCrosshair(at: ScreenPoint(x: 16, y: 16))
        // Center pixel stays untouched (hollow crosshair), while arm pixel at (20, 16) picks up cyan tint.
        let centerOff = (16 * 32 + 16) * 4
        let armOff = (16 * 32 + 20) * 4
        #expect(marked.pixels[centerOff] == 40 && marked.pixels[centerOff + 1] == 40)
        #expect(marked.pixels[armOff + 1] > 180 && marked.pixels[armOff + 2] > 180)
    }

    @Test func cursorTargetParsingAndRoundTrip() throws {
        let prog = try PlanDSL.parse("""
        1 hover cursor+(12,-4)
        2 click cursor
        3 drag cursor cursor-(10, 5)
        """)
        #expect(prog.steps[0].target?.cursorOffset == ScreenPoint(x: 12, y: -4))
        #expect(prog.steps[1].target?.cursorOffset == ScreenPoint(x: 0, y: 0))
        #expect(prog.steps[2].to?.cursorOffset == ScreenPoint(x: -10, y: -5))
        #expect(prog.steps[0].target?.description == "cursor+(12,-4)")
        #expect(prog.steps[1].target?.description == "cursor")
    }

    @Test func patchTrackerAndEdgeSnapperLocateLandmarks() throws {
        let w = 64, h = 64
        func makeFrame(boxX: Int, boxY: Int, brightShift: Int = 0) -> CapturedImage {
            var px = [UInt8](repeating: UInt8(max(0, min(255, 30 + brightShift))), count: w * h * 4)
            for y in boxY..<(boxY + 7) {
                for x in boxX..<(boxX + 7) {
                    let v = UInt8(max(0, min(255, ((x + y) % 2 == 0 ? 220 : 120) + brightShift)))
                    let i = (y * w + x) * 4
                    px[i] = v; px[i + 1] = v; px[i + 2] = v; px[i + 3] = 255
                }
            }
            return CapturedImage(width: w, height: h, pixels: px, origin: ScreenPoint(x: 0, y: 0), scale: 1)
        }
        let f1 = makeFrame(boxX: 16, boxY: 20)
        let tracker = try #require(PatchTargetTracker.capture(from: f1, center: ScreenPoint(x: 19, y: 23), radiusPx: 4, minCorrelation: 0.85))
        // Moved +18, +10 with an illumination shift of +25: ZNCC still locks accurately.
        let f2 = makeFrame(boxX: 34, boxY: 30, brightShift: 25)
        let hit = try #require(tracker.detect(in: f2))
        #expect(abs(hit.center.x - 37.5) <= 1.0 && abs(hit.center.y - 33.5) <= 1.0)

        // Vertical edge at x = 40: EdgeSnapper pulls (37, 10) onto x ≈ 40.
        var edgePx = [UInt8](repeating: 20, count: w * h * 4)
        for y in 0..<h {
            for x in 40..<w {
                let i = (y * w + x) * 4
                edgePx[i] = 240; edgePx[i + 1] = 240; edgePx[i + 2] = 240; edgePx[i + 3] = 255
            }
        }
        let edgeImg = CapturedImage(width: w, height: h, pixels: edgePx, origin: ScreenPoint(x: 0, y: 0), scale: 1)
        let snap = try #require(EdgeSnapper.snap(near: ScreenPoint(x: 37, y: 10), in: edgeImg, radiusPt: 6))
        #expect(abs(snap.point.x - 40.0) <= 1.6)
    }

    @Test func microSteerPlanValidationAndCompilation() throws {
        let plan = MicroSteerPlan(verbs: [
            .moveRel(dx: 10, dy: -5),
            .strokeSeg(points: [ScreenPoint(x: 0, y: 0), ScreenPoint(x: 20, y: 15), ScreenPoint(x: 40, y: 10)], pressure: "taper"),
            .undo,
            .clickHere,
        ], intent: "sketch")
        let dsl = try plan.toPlanDSL(origin: ScreenPoint(x: 100, y: 100),
                                     windowFrame: ScreenRect(x: 0, y: 0, width: 500, height: 400),
                                     pressureGamma: 0.5)
        #expect(dsl.contains("hover cursor+(10,-5)"))
        #expect(dsl.contains("pressure_gamma=0.5"))
        #expect(dsl.contains("hand=natural"))
        #expect(dsl.contains("key cmd+z"))
        #expect(dsl.contains("click cursor"))

        let tooFar = MicroSteerPlan(verbs: [.moveRel(dx: 400, dy: 0)])
        #expect(throws: MicroSteerError.self) { try tooFar.validate() }

        let tooManyUndos = MicroSteerPlan(verbs: [.undo, .undo, .undo, .undo])
        #expect(throws: MicroSteerError.self) { try tooManyUndos.validate() }
    }
}
