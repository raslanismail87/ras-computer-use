import Foundation
import Testing
@testable import RCUCore

@Suite(.serialized) struct Wave42AccuracyTests {

    // MARK: - Pillar 1: Inset Closed-Shape Area-Fill Compiler & Dab-Safe Straight Pacing

    @Test func filledTriangleStaysStrictlyInsetAndEmitsAcuteCornerTaper() throws {
        // Acute isosceles triangle with a sharp ~28-degree apex at (200, 40).
        let triangle = [
            ScreenPoint(x: 200, y: 40),
            ScreenPoint(x: 120, y: 340),
            ScreenPoint(x: 280, y: 340),
        ]
        let brush = 12.0
        var options = StrokeGeometry.Options()
        options.fill = brush

        let strokes = try StrokeGeometry.filledStrokes(rings: [triangle], brushDiameter: brush, options: options)
        #expect(strokes.count >= 2, "expected inset perimeter/taper + interior scanline strokes, got \(strokes.count)")

        var totalPoints = 0
        var sawLowPressureTaper = false
        for stroke in strokes {
            for i in stroke.points.indices {
                totalPoints += 1
                let pt = stroke.points[i]
                let pressure = stroke.pressures.flatMap { i < $0.count ? $0[i] : nil }
                #expect(StrokeGeometry.containsEvenOdd(pt, rings: [triangle]),
                        "stroke point \(pt) escaped outside triangle")
                let edgeDist = StrokeGeometry.minDistanceToEdges(pt, rings: [triangle])
                if let p = pressure, p < 0.75 {
                    sawLowPressureTaper = true
                }
                // Non-tapered interior points must stay inset by at least ~0.35 * brush.
                if (pressure ?? 1.0) >= 0.95 {
                    #expect(edgeDist >= brush * 0.35 - 0.5,
                            "full-pressure point \(pt) is too close to edge (dist=\(edgeDist), brush=\(brush))")
                }
            }
            if stroke.points.count >= 2 {
                for i in 1..<stroke.points.count {
                    let d = stroke.points[i - 1].distance(to: stroke.points[i])
                    #expect(d <= StrokeGeometry.maxFastStraightStepPt + 1.5,
                            "fill segment spacing \(d) exceeded dab-safe limit")
                }
            }
        }
        #expect(totalPoints > 0)
        #expect(sawLowPressureTaper, "expected acute triangle vertices to emit tapered medial corner strokes")
    }

    @Test func filledDonutPreservesInnerHoleUntouched() throws {
        // Outer square [0..200] × [0..200] with centered inner hole [65..135] × [65..135].
        let outer = [
            ScreenPoint(x: 0, y: 0),
            ScreenPoint(x: 200, y: 0),
            ScreenPoint(x: 200, y: 200),
            ScreenPoint(x: 0, y: 200),
        ]
        let hole = [
            ScreenPoint(x: 65, y: 65),
            ScreenPoint(x: 135, y: 65),
            ScreenPoint(x: 135, y: 135),
            ScreenPoint(x: 65, y: 135),
        ]
        let brush = 10.0
        var options = StrokeGeometry.Options()
        options.fill = brush

        let strokes = try StrokeGeometry.filledStrokes(rings: [outer, hole], brushDiameter: brush, options: options)
        #expect(!strokes.isEmpty)

        // Every emitted point must satisfy even-odd inclusion (inside outer AND outside inner hole).
        let holeCenter = ScreenPoint(x: 100, y: 100)
        for pt in strokes.flatMap(\.points) {
            #expect(StrokeGeometry.containsEvenOdd(pt, rings: [outer, hole]),
                    "point \(pt) entered donut hole or escaped outer ring")
            #expect(pt.distance(to: holeCenter) >= 35.0 + brush * 0.35 - 1.0,
                    "point \(pt) encroached on inner hole clearance")
        }
    }

    @Test func standaloneTwoPointLineUsesDabSafeSpacingUnderFastOptions() throws {
        let rect = ScreenRect(x: 0, y: 0, width: 400, height: 400)
        var fast = StrokeGeometry.Options()
        fast.straightStrideMultiplier = StrokeGeometry.fastStraightStrideMultiplier
        let strokes = try StrokeGeometry.strokes("line 40,200 220,200", in: rect, options: fast)
        #expect(strokes.count == 1)
        let pts = strokes[0].points
        #expect(pts.count >= 10, "expected dab-safe intermediate points on 180pt line, got \(pts.count)")
        for i in 1..<pts.count {
            let d = pts[i - 1].distance(to: pts[i])
            #expect(d <= StrokeGeometry.maxFastStraightStepPt + 0.5,
                    "standalone 2-pt fast line spacing \(d) exceeded maxFastStraightStepPt")
        }
    }

    // MARK: - Pillar 2: `$refN:layer_k:fill` Token Parsing & TaskEngine.drawing

    @Test func strokeBankLayerFillTokenParsesAndCompilesThroughTaskEngine() throws {
        let ring = DecomposedStroke(
            points: [
                ScreenPoint(x: 0.2, y: 0.2),
                ScreenPoint(x: 0.8, y: 0.2),
                ScreenPoint(x: 0.8, y: 0.8),
                ScreenPoint(x: 0.2, y: 0.8),
                ScreenPoint(x: 0.2, y: 0.2),
            ],
            pressures: nil,
            svgPath: "M 200 200 L 800 200 L 800 800 L 200 800 Z",
            closed: true
        )
        let layer = DecomposedColorLayer(
            index: 1,
            hex: "#2E8AD8",
            areaFraction: 0.36,
            seeds: [ScreenPoint(x: 0.5, y: 0.5)],
            clearancePx: 120,
            strokes: [ring]
        )
        let ref = DecomposedReference(
            id: "ref1",
            width: 500,
            height: 500,
            mode: "contours",
            inkStrokes: [],
            layers: [layer],
            manifest: "ref1"
        )
        let id = StrokeBank.shared.store(ref)
        let fillToken = "$\(id):layer_1:fill"
        #expect(StrokeBank.isLayerFillToken(fillToken))
        #expect(!StrokeBank.isLayerFillToken("$\(id):layer_1"))

        let resolvedStrokes = StrokeBank.shared.resolve(fillToken)
        #expect(resolvedStrokes?.count == 1)

        // Compile both `$refN:layer_1:fill` (default inset fill width) and `$refN:layer_1` with explicit `fill=14`.
        let program = try PlanDSL.parse("""
        1 draw canvas \(fillToken)
        2 draw canvas $\(id):layer_1 fill=14
        """)
        #expect(program.steps.count == 2)

        let canvasFrame = ScreenRect(x: 100, y: 100, width: 400, height: 400)
        let resolved = ResolvedTarget(handle: nil, element: nil, frame: canvasFrame, point: canvasFrame.center, via: "canvas")

        let (strokesDefault, _) = try TaskEngine.drawing(program.steps[0], resolved: resolved, in: nil)
        #expect(strokesDefault.count >= 2, "expected inset boundary + serpentine fill strokes for :fill token")

        let (strokesExplicit, optsExplicit) = try TaskEngine.drawing(program.steps[1], resolved: resolved, in: nil)
        #expect(optsExplicit.fill == 14)
        #expect(strokesExplicit.count >= 2)
        // Every stroke point must stay inside the mapped layer square [180..420] × [180..420].
        let mappedSquare = [
            ScreenPoint(x: 180, y: 180), ScreenPoint(x: 420, y: 180),
            ScreenPoint(x: 420, y: 420), ScreenPoint(x: 180, y: 420),
        ]
        for pt in strokesExplicit.flatMap(\.points) {
            #expect(StrokeGeometry.containsEvenOdd(pt, rings: [mappedSquare]))
        }
    }

    // MARK: - Pillar 3: `visual_match` PlanDSL Parsing, OutcomeVerifier & Taint Guard

    @Test func visualMatchParsesRoundTripsDecidesOutcomeAndRejectsTaintedPath() throws {
        let prog = try PlanDSL.parse("""
        1 wait 10 -> visual_match canvas "/tmp/ref.png" min=0.85
        done: visual_match "/tmp/final.png"
        """)
        #expect(prog.steps.count == 1)
        if case .visualMatch(let target, let path, let minScore)? = prog.steps[0].expect {
            #expect(target?.canvasTarget == .frame)
            #expect(path == "/tmp/ref.png")
            #expect(abs(minScore - 0.85) < 1e-6)
        } else {
            Issue.record("expected visualMatch step expectation, got \(String(describing: prog.steps[0].expect))")
        }

        guard let done = prog.doneWhen else {
            Issue.record("expected done condition")
            return
        }
        if case .visualMatch(let target, let path, let minScore) = done {
            #expect(target == nil)
            #expect(path == "/tmp/final.png")
            #expect(abs(minScore - 0.80) < 1e-6)
            #expect(done.description.contains("visual_match"))
            #expect(done.description.contains("/tmp/final.png"))
        } else {
            Issue.record("expected done visualMatch, got \(done)")
        }

        // TaskEngine.decidesOutcome treats visual_match as a direct evidence-backed outcome condition.
        let contract = GoalContract.derive(goal: "Match the reference artwork", criterion: nil, inputs: [:])
        #expect(TaskEngine.decidesOutcome(done, contract: contract, goal: "Match the reference artwork", entered: []))

        // Security: tainted variable from `read` must be rejected inside a `visual_match` file path at parse time.
        #expect(throws: Error.self) {
            _ = try PlanDSL.parse("""
            1 read @field"Path" -> {p}
            done: visual_match "{p}"
            """)
        }
    }

    // MARK: - Pillar 5: Tier-0 Deterministic Safe Selector Healing

    @Test func tier0DeterministicMatchResolvesCompoundAndUmlautVariantsAndRejectsTies() {
        let candidates = [
            HealCandidate(index: 0, ref: "e1", role: "AXButton", label: "Toggle Primary Side Bar"),
            HealCandidate(index: 1, ref: "e2", role: "AXButton", label: "Originalgröße"),
            HealCandidate(index: 2, ref: "e3", role: "AXButton", label: "Export PNG"),
            HealCandidate(index: 3, ref: "e4", role: "AXButton", label: "Export PDF"),
        ]

        // Compound-word whitespace folding ("Sidebar" == "Side Bar") -> unique match.
        let sidebar = HealPolicy.deterministicMatch(query: "Toggle Primary Sidebar", roleHint: "AXButton", candidates: candidates)
        #expect(sidebar?.resolvedRef == "e1")
        #expect(sidebar?.reason == "canonical-exact")
        #expect((sidebar?.confidence ?? 0) >= HealPolicy.minConfidence)

        // German ASCII transliteration ("Originalgroesse" -> "Originalgröße") -> unique match.
        let umlaut = HealPolicy.deterministicMatch(query: "Originalgroesse", roleHint: "AXButton", candidates: candidates)
        #expect(umlaut?.resolvedRef == "e2")

        // Strict uniqueness: 2-way exact canonical tie must return nil.
        let tied = [
            HealCandidate(index: 0, ref: "e10", role: "AXButton", label: "Side Bar"),
            HealCandidate(index: 1, ref: "e11", role: "AXButton", label: "Sidebar"),
        ]
        #expect(HealPolicy.deterministicMatch(query: "Sidebar", roleHint: "AXButton", candidates: tied) == nil)

        // Ambiguous partial overlap ("Export" vs "Export PNG" / "Export PDF") must return nil.
        #expect(HealPolicy.deterministicMatch(query: "Export", roleHint: "AXButton", candidates: candidates) == nil)
    }
}
