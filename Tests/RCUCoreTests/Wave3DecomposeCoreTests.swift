import Foundation
import Testing
@testable import RCUCore

@Suite struct Wave3DecomposeCoreTests {

    // MARK: - CurveFitter: RDP, Corner Split, Philip Schneider Cubic Fitting

    @Test func rdpSimplifyReducesCollinearPointsAndPreservesCorners() {
        var pts: [ScreenPoint] = []
        for i in 0...20 {
            pts.append(ScreenPoint(x: Double(i) * 5.0, y: 0.0))
        }
        for i in 1...20 {
            pts.append(ScreenPoint(x: 100.0, y: Double(i) * 5.0))
        }

        let simplified = CurveFitter.rdpSimplify(pts, epsilon: 0.5)
        #expect(simplified.count == 3)
        #expect(simplified[0] == ScreenPoint(x: 0, y: 0))
        #expect(simplified[1] == ScreenPoint(x: 100, y: 0))
        #expect(simplified[2] == ScreenPoint(x: 100, y: 100))
    }

    @Test func splitAtCornersSplitsSharp90DegreeLShape() {
        var pts: [ScreenPoint] = []
        for i in 0...10 {
            pts.append(ScreenPoint(x: Double(i) * 10.0, y: 0.0))
        }
        for i in 1...10 {
            pts.append(ScreenPoint(x: 100.0, y: Double(i) * 10.0))
        }

        let pieces = CurveFitter.splitAtCorners(pts, angleThresholdDeg: 45)
        #expect(pieces.count == 2)
        #expect(pieces[0].first == ScreenPoint(x: 0, y: 0))
        #expect(pieces[0].last == ScreenPoint(x: 100, y: 0))
        #expect(pieces[1].first == ScreenPoint(x: 100, y: 0))
        #expect(pieces[1].last == ScreenPoint(x: 100, y: 100))
    }

    @Test func fitCubicBeziersFitsQuarterCircleWithin1_5Px() {
        let radius = 100.0
        let sampleCount = 40
        let pts = (0...sampleCount).map { i -> ScreenPoint in
            let theta = (Double(i) / Double(sampleCount)) * (.pi / 2.0)
            return ScreenPoint(x: cos(theta) * radius, y: sin(theta) * radius)
        }

        let segments = CurveFitter.fitCubicBeziers(pts, tolerance: 1.2)
        #expect(!segments.isEmpty)
        #expect(segments.count <= 3)

        // Verify every original sample point lies within <= 1.5 px of the fitted curve.
        let maxErr = maxDistanceToFittedCurve(points: pts, segments: segments)
        #expect(maxErr <= 1.5)

        let svg = CurveFitter.svgPath(from: segments, closed: false, precision: 2)
        #expect(svg.hasPrefix("M "))
        #expect(svg.contains(" C "))
    }

    @Test func fitCubicBeziersFitsSCurveWithin1_5Px() {
        let sampleCount = 60
        let pts = (0...sampleCount).map { i -> ScreenPoint in
            let t = Double(i) / Double(sampleCount)
            let x = t * 200.0
            let y = 100.0 + 60.0 * sin(t * 2.0 * .pi)
            return ScreenPoint(x: x, y: y)
        }

        let segments = CurveFitter.fitCubicBeziers(pts, tolerance: 1.2)
        #expect(segments.count >= 2)
        #expect(segments.count <= 8)

        let maxErr = maxDistanceToFittedCurve(points: pts, segments: segments)
        #expect(maxErr <= 1.5)
    }

    @Test func orderNearestEndpointMinimizesTravelAndConvertsToStrokesWithPressure() {
        let sFar = DecomposedStroke(
            points: [ScreenPoint(x: 0.9, y: 0.9), ScreenPoint(x: 0.8, y: 0.8)],
            pressures: [0.3, 0.9],
            svgPath: "M 900 900 C 867 867 833 833 800 800",
            closed: false
        )
        let sNear = DecomposedStroke(
            points: [ScreenPoint(x: 0.1, y: 0.1), ScreenPoint(x: 0.4, y: 0.4)],
            pressures: [0.2, 0.8],
            svgPath: "M 100 100 C 200 200 300 300 400 400",
            closed: false
        )
        let sMid = DecomposedStroke(
            points: [ScreenPoint(x: 0.75, y: 0.75), ScreenPoint(x: 0.45, y: 0.45)],
            pressures: [0.95, 0.25],
            svgPath: "M 750 750 C 650 650 550 550 450 450",
            closed: false
        )

        let ordered = CurveFitter.orderNearestEndpoint([sFar, sNear, sMid])
        #expect(ordered.count == 3)
        // Starts with sNear (closest to 0,0), then sMid reversed (0.45 -> 0.75), then sFar reversed (0.8 -> 0.9).
        #expect(ordered[0].points.first == ScreenPoint(x: 0.1, y: 0.1))
        #expect(ordered[1].points.first == ScreenPoint(x: 0.45, y: 0.45))
        #expect(ordered[1].pressures == [0.25, 0.95])
        #expect(ordered[1].svgPath.hasPrefix("M 450 450 C "))
        #expect(ordered[2].points.first == ScreenPoint(x: 0.8, y: 0.8))

        let frame = ScreenRect(x: 100, y: 50, width: 400, height: 200)
        let strokes = CurveFitter.toStrokes(ordered, in: frame)
        #expect(strokes.count == 3)
        #expect(abs(strokes[0].points[0].x - 140.0) < 1e-6)
        #expect(abs(strokes[0].points[0].y - 70.0) < 1e-6)
        #expect(strokes[0].pressures == [0.2, 0.8])
    }

    // MARK: - StrokeBank: Store, Resolve, Seeds, Validation & Eviction

    @Test func strokeBankResolvesTokensSlicesSeedsAndRefusesInvalidTokens() {
        let bank = StrokeBank(maxEntries: 8)
        let ink = (0..<4).map { i in
            DecomposedStroke(
                points: [ScreenPoint(x: 0.1 * Double(i), y: 0.1), ScreenPoint(x: 0.1 * Double(i) + 0.05, y: 0.2)],
                pressures: [0.5, 0.8],
                svgPath: "M \(i * 100) 100 C \(i * 100 + 15) 133 \(i * 100 + 35) 166 \(i * 100 + 50) 200",
                closed: false
            )
        }
        let layer1Stroke = DecomposedStroke(
            points: [ScreenPoint(x: 0.2, y: 0.2), ScreenPoint(x: 0.8, y: 0.2), ScreenPoint(x: 0.8, y: 0.8), ScreenPoint(x: 0.2, y: 0.2)],
            pressures: nil,
            svgPath: "M 200 200 C 400 200 600 200 800 200 Z",
            closed: true
        )
        let layer1 = DecomposedColorLayer(
            index: 1,
            hex: "#87CEEB",
            areaFraction: 0.42,
            seeds: [ScreenPoint(x: 0.5, y: 0.5)],
            clearancePx: 32,
            strokes: [layer1Stroke]
        )
        let ref = DecomposedReference(
            id: "",
            width: 800,
            height: 600,
            mode: "lineart",
            inkStrokes: ink,
            layers: [layer1]
        )

        let id = bank.store(ref)
        #expect(id == "ref1")

        let stored = bank.get(id)
        #expect(stored != nil)
        #expect(stored?.manifest.contains("$ref1:ink") == true)
        #expect(stored?.manifest.contains("#87CEEB") == true)
        #expect(stored?.manifest.contains("$ref1:layer_1:seeds") == true)

        // Full ink, sliced ink, layer_1, and seeds.
        #expect(bank.resolve("$ref1:ink")?.count == 4)
        #expect(bank.resolve("$ref1:ink[0..1]")?.count == 2)
        #expect(bank.resolve("$ref1:ink[2..3]")?.count == 2)
        #expect(bank.resolve("$ref1:ink[1]")?.count == 1)
        #expect(bank.resolve("$ref1:layer_1")?.count == 1)
        #expect(bank.resolve("$ref1:layer_1[0..0]")?.count == 1)
        #expect(bank.seeds(for: "$ref1:layer_1:seeds") == [ScreenPoint(x: 0.5, y: 0.5)])

        // Seeds token must NOT resolve as strokes, and stroke tokens must NOT resolve as seeds.
        #expect(bank.resolve("$ref1:layer_1:seeds") == nil)
        #expect(bank.seeds(for: "$ref1:layer_1") == nil)
        #expect(bank.seeds(for: "$ref1:ink") == nil)

        // Invalid / malformed / command-injection tokens must be refused.
        #expect(bank.resolve("ref1:ink") == nil)
        #expect(bank.resolve("$ref1:ink; click w1") == nil)
        #expect(bank.resolve("$ref1:ink[-1..2]") == nil)
        #expect(bank.resolve("$ref1:ink[3..1]") == nil)
        #expect(bank.resolve("$ref1:ink[10..12]") == nil)
        #expect(bank.resolve("$ref1:layer_99") == nil)
        #expect(bank.resolve("$ref999:ink") == nil)
        #expect(bank.resolve("") == nil)
    }

    @Test func strokeBankEvictsOldestEntriesAboveCapacity() {
        let bank = StrokeBank(maxEntries: 8)
        let dummy = DecomposedReference(
            id: "",
            width: 100,
            height: 100,
            mode: "lineart",
            inkStrokes: [DecomposedStroke(points: [ScreenPoint(x: 0, y: 0), ScreenPoint(x: 1, y: 1)])],
            layers: []
        )

        var ids: [String] = []
        for _ in 0..<10 {
            ids.append(bank.store(dummy))
        }
        #expect(ids == ["ref1", "ref2", "ref3", "ref4", "ref5", "ref6", "ref7", "ref8", "ref9", "ref10"])
        #expect(bank.count == 8)

        // Oldest 2 (ref1, ref2) evicted; ref3..ref10 remain.
        #expect(bank.resolve("$ref1:ink") == nil)
        #expect(bank.resolve("$ref2:ink") == nil)
        #expect(bank.resolve("$ref3:ink")?.count == 1)
        #expect(bank.resolve("$ref10:ink")?.count == 1)
    }

    // MARK: - Helper

    private func maxDistanceToFittedCurve(points: [ScreenPoint], segments: [CubicSegment]) -> Double {
        var samples: [ScreenPoint] = []
        let stepsPerSeg = 40
        for seg in segments {
            for i in 0...stepsPerSeg {
                samples.append(seg.evaluate(at: Double(i) / Double(stepsPerSeg)))
            }
        }
        var maxErr = 0.0
        for p in points {
            var best = Double.infinity
            for s in samples {
                let d = p.distance(to: s)
                if d < best { best = d }
            }
            if best > maxErr { maxErr = best }
        }
        return maxErr
    }
}
