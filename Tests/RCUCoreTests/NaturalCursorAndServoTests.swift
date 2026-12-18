import Foundation
@testable import RCUCore
import Testing

@Suite("Natural cursor, servo, and micro-steering")
struct NaturalCursorAndServoTests {
    private static let frame = ScreenRect(x: 0, y: 0, width: 400, height: 400)

    @Test func clickTargetSizeIsScopedToResolvedElement() async {
        let desktop = FakeDesktop()
        let frame = ScreenRect(x: 100, y: 80, width: 40, height: 12)
        desktop.mutate { $0.elements = [el("e1", "AXButton", "Brush", frame: frame)] }
        let sizes = Box<[Double?]>([])
        desktop.onPerform = { action in
            if case .click = action { sizes.update { $0.append(DeliveryHints.targetSize) } }
        }
        let program = Program(steps: [
            Step(id: 1, action: .click, target: Target(ref: "e1")),
            Step(id: 2, action: .click, target: Target(point: frame.center)),
        ])
        let request = GoalRequest(app: "Fake", goal: "act", delivery: .foreground, explicit: true)
        let result = await TaskEngine(desktop: desktop, planner: nil).run(program: program, request: request)
        #expect(sizes.value == [12, nil], "\(result.compactText)")
    }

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
        #expect(dsl.contains("hover cursor+(10,-5) 0"))
        #expect(dsl.contains("pressure_gamma=0.5"))
        #expect(dsl.contains("hand=natural"))
        #expect(dsl.contains("key cmd+z"))
        #expect(dsl.contains("click cursor"))

        let tooFar = MicroSteerPlan(verbs: [.moveRel(dx: 400, dy: 0)])
        #expect(throws: MicroSteerError.self) { try tooFar.validate() }

        let tooManyUndos = MicroSteerPlan(verbs: [.undo, .undo, .undo, .undo])
        #expect(throws: MicroSteerError.self) { try tooManyUndos.validate() }
    }

    @Test func snapEdgeOptionParsing() throws {
        #expect(try StrokeGeometry.options(["snap": "edge"]).snapEdge == true)
        #expect(try StrokeGeometry.options(["snap": "none"]).snapEdge == false)
        #expect(try StrokeGeometry.options([:]).snapEdge == false)
        #expect(throws: StrokeGeometry.GeometryError.self) {
            _ = try StrokeGeometry.options(["snap": "grid"])
        }
    }

    private final class ScriptedPilotSession: PilotSession, @unchecked Sendable {
        let provider: PilotProviderID = .gemini4Live
        let capabilities = PilotCapabilities(supportsImages: true)
        var isConnected: Bool { true }
        private let lock = NSLock()
        private var responses: [(UInt64, UInt64) -> PilotResponse]
        init(_ responses: [(UInt64, UInt64) -> PilotResponse]) { self.responses = responses }
        func step(bundle: ObservationBundle) async throws -> PilotResponse {
            lock.withLock {
                guard !responses.isEmpty else {
                    return .done(summary: "exhausted", obsSeq: bundle.obsSeq, intentRevision: bundle.intentRevision, toolCallId: nil, usage: PilotUsage(model: "test", latencyMs: 1))
                }
                return responses.removeFirst()(bundle.obsSeq, bundle.intentRevision)
            }
        }
        func ackToolCall(id: String, name: String, outcome: [String: String]) async throws {}
        func updateContext(systemInstruction: String) async throws {}
        func close() async {}
    }

    private final class CounterBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _value = 0
        var value: Int { lock.withLock { _value } }
        @discardableResult func increment() -> Int { lock.withLock { _value += 1; return _value } }
    }

    private static let testApp = AppRef(name: "Canvas", bundleId: "com.example.canvas", pid: 42)
    private static let usage = PilotUsage(model: "test", latencyMs: 5)

    @Test func microSteerRunnerNeverUndoesHoverAndLabelsUnverifiedDone() async {
        let undos = CounterBox()
        let crops = CounterBox()
        let execs = CounterBox()
        let session = ScriptedPilotSession([
            { s, r in .requestCrop(windowId: nil, normalizedRect: ScreenRect(x: 0.2, y: 0.2, width: 0.3, height: 0.3), reason: "zoom", obsSeq: s, intentRevision: r, toolCallId: "c1") },
            { s, r in .planChunk(dsl: "1 hover cursor+(5,0) 0", obsSeq: s, intentRevision: r, isComplete: true, hasNextBoundary: false, toolCallId: "c2", usage: Self.usage) },
            { s, r in .planChunk(dsl: "1 hover cursor+(2,0) 0", obsSeq: s, intentRevision: r, isComplete: true, hasNextBoundary: false, toolCallId: "c3", usage: Self.usage) },
            { s, r in .done(summary: "aligned", obsSeq: s, intentRevision: r, toolCallId: "c4", usage: Self.usage) },
        ])
        let runner = MicroSteerRunner(maxTurns: 6)
        let outcome = await runner.run(
            goal: "align", app: Self.testApp, session: session,
            observe: { seq, rev, fb, crop in
                if crop != nil { crops.increment() }
                return ObservationBundle(obsSeq: seq, baselineGen: seq, intentRevision: rev, app: Self.testApp, goal: "align", semanticDiff: "", lastFeedback: fb)
            },
            execute: { _, _ in
                _ = execs.increment()
                return .init(succeeded: true, summary: "ok", afterJPEG: Data([0xFF, 0xD8]))
            },
            critique: { _, _ in
                if execs.value == 1 {
                    return .init(shouldUndo: true, summary: "off by 3pt", recommendation: "undo_and_retry")
                }
                return .init(shouldUndo: false, summary: "clean", recommendation: "keep")
            },
            undo: { undos.increment() }
        )
        #expect(outcome.reason == .done)
        #expect(crops.value == 1)
        #expect(!outcome.verified)
        #expect(outcome.summary.contains("unverified"))
        #expect(undos.value == 0)
        #expect(outcome.undoCount == 0)
        #expect(outcome.turns.count == 4)
        #expect(outcome.turns[1].undone == false)
        #expect(outcome.turns[2].undone == false)
    }

    @Test func microSteerRunnerHaltsOnSafetyBlockAndCapsConsecutiveUndos() async {
        let safetySession = ScriptedPilotSession([
            { s, r in .planChunk(dsl: "1 click cursor", obsSeq: s, intentRevision: r, isComplete: true, hasNextBoundary: false, toolCallId: "s1", usage: Self.usage) },
        ])
        let safetyOut = await MicroSteerRunner(maxTurns: 4).run(
            goal: "test", app: Self.testApp, session: safetySession,
            observe: { s, r, _, _ in ObservationBundle(obsSeq: s, baselineGen: s, intentRevision: r, app: Self.testApp, goal: "test", semanticDiff: "") },
            execute: { _, _ in .init(succeeded: false, safetyBlocked: true, summary: "needs confirmation") },
            undo: {}
        )
        #expect(safetyOut.reason == .circuitBreaker)

        let undos = CounterBox()
        let repeatSession = ScriptedPilotSession((0..<4).map { i in
            { (s: UInt64, r: UInt64) in .planChunk(dsl: Self.draw, obsSeq: s, intentRevision: r, isComplete: true, hasNextBoundary: false, toolCallId: "u\(i)", usage: Self.usage) }
        })
        let capOut = await MicroSteerRunner(maxTurns: 4, bounds: MicroSteerBounds(maxConsecutiveUndos: 2)).run(
            goal: "test", app: Self.testApp, session: repeatSession,
            observe: { s, r, _, _ in ObservationBundle(obsSeq: s, baselineGen: s, intentRevision: r, app: Self.testApp, goal: "test", semanticDiff: "") },
            execute: { _, _ in .init(succeeded: true, summary: "ok", afterJPEG: Data([1]), executedDrawStrokeCount: 1) },
            critique: { _, _ in .init(shouldUndo: true, summary: "bad", recommendation: "undo_and_retry") },
            undo: { undos.increment() }
        )
        #expect(capOut.reason == .maxTurns)
        #expect(undos.value == 2)
        #expect(capOut.undoCount == 2)
        #expect(capOut.turns.map(\.undone) == [true, true, false, false])
    }

    private static let draw = #"draw canvas "M 1 1 L 5 5""#
    private static let observe: @Sendable (UInt64, UInt64, String?, ScreenRect?) -> ObservationBundle = { s, r, feedback, _ in
        ObservationBundle(obsSeq: s, baselineGen: s, intentRevision: r, app: testApp, goal: "test",
                          semanticDiff: "", lastFeedback: feedback)
    }

    private static func chunk(_ dsl: String) -> (UInt64, UInt64) -> PilotResponse {
        { s, r in .planChunk(dsl: dsl, obsSeq: s, intentRevision: r, isComplete: true,
                              hasNextBoundary: false, toolCallId: nil, usage: usage) }
    }

    @Test func microSteerUsesInsetCanvasCoordinates() throws {
        let canvas = ScreenRect(x: 55, y: 80, width: 260, height: 190)
        let plan = MicroSteerPlan(verbs: [.strokeSeg(points: [.init(x: 0, y: 0), .init(x: 10, y: 20)])])
        let dsl = try plan.toPlanDSL(origin: .init(x: 100, y: 100), windowFrame: Self.frame, canvasFrame: canvas)
        #expect(dsl.contains("spline 45,20 55,40"))
        #expect(dsl.contains("box=0,0,260,190"))
    }

    @Test(arguments: [
        "hover cursor+(999,0) 0", "hover cursor+(180,180) 0", "open \"/tmp/synthetic.txt\"",
        "key cmd+s", "key cmd+z\nkey cmd+z", "wait 1\nwait 1\nwait 1",
        #"draw canvas "M 1 1 L 5 5 M 6 6 L 7 7""#, #"draw canvas "arrow 1 1 9 9""#,
        #"draw canvas "M 1 1 L 2 2 L 3 3""#, #"draw canvas "rect 1 1 8 8" fill=1"#
    ])
    func microSteerRejectsBeforeExecution(_ dsl: String) async {
        let runner = MicroSteerRunner(maxTurns: 1, bounds: .init(maxVerbsPerTurn: 2, maxSegmentPoints: 2, maxConsecutiveUndos: 1),
                                      chunkBounds: .init(maxNativeMutations: 1))
        let outcome = await runner.run(goal: "test", app: Self.testApp,
                                       session: ScriptedPilotSession([Self.chunk(dsl)]), observe: Self.observe,
                                       execute: { _, _ in
                                           Issue.record("executed rejected program")
                                           return .init(succeeded: true, summary: "unexpected")
                                       })
        #expect(outcome.turns.map(\.status) == ["rejected"])
    }

    @Test func microSteerAdmittedSourceAndUndoStreak() async throws {
        let bounds = MicroSteerBounds(maxConsecutiveUndos: 1)
        let program = try PlanDSL.parse("1 wait 1\n2 key cmd+z")
        #expect(throws: MicroSteerError.tooManyConsecutiveUndos(2, limit: 1)) {
            try MicroSteerPlan.validateAdmittedProgram(program, bounds: bounds, priorConsecutiveUndos: 1)
        }

        let session = ScriptedPilotSession([Self.chunk("param stroke = \"M 1 1 L 5 5\"\ndraw canvas \"{stroke}\""),
                                            Self.chunk("key cmd+z"), Self.chunk("key cmd+z")])
        let result = await MicroSteerRunner(maxTurns: 3, bounds: bounds).run(
            goal: "test", app: Self.testApp, session: session,
            observe: { s, r, fb, crop in
                var bundle = Self.observe(s, r, fb, crop)
                bundle.images = [.init(kind: .keyframe, data: Data([1]), windowId: 7)]
                return bundle
            },
            execute: { program, _ in
                if program.steps.first?.action == .draw {
                    #expect(program.params["stroke"] == "M 1 1 L 5 5")
                    #expect(program.steps.first?.text == "{stroke}")
                    return .init(succeeded: true, summary: "ok", executedDrawStrokeCount: 1, lastDrawWindowId: 7)
                }
                #expect(program.steps.map(\.action) == [.key])
                #expect(program.steps.first?.text == "cmd+z")
                return .init(succeeded: true, summary: "ok", executedOtherMutatingCount: 1)
            })
        #expect(result.turns.map(\.status) == ["ok", "ok", "rejected"])
    }

    @Test func microSteerRequiresObservedWindowAndBoundCanvas() throws {
        let window = WindowInfo(ref: "w7", title: "", role: "AXWindow", frame: Self.frame, isFocused: true, windowId: 7)
        let canvas = CanvasFrame(kind: .explicit, windowId: 7, windowFrame: Self.frame,
                                 normalizedRect: .init(x: 0.1, y: 0.2, width: 0.6, height: 0.5))
        let draw = try PlanDSL.parse("1 " + Self.draw)
        try MicroSteerPlan.validateObservation(draw, window: window, canvas: canvas)
        #expect(throws: MicroSteerError.self) {
            try MicroSteerPlan.validateObservation(draw, window: window, canvas: nil)
        }
        var stale = canvas
        stale.windowId = 8
        #expect(throws: MicroSteerError.self) {
            try MicroSteerPlan.validateObservation(draw, window: window, canvas: stale)
        }
        let bound = try PlanDSL.parse("1 frame canvas = w7@(0.1,0.2,0.6,0.5)\n2 " + Self.draw)
        try MicroSteerPlan.validateObservation(bound, window: window, canvas: nil)
        let unseen = try PlanDSL.parse("1 click e8")
        #expect(throws: MicroSteerError.self) {
            try MicroSteerPlan.validateObservation(unseen, window: window, canvas: canvas)
        }
    }

    @Test func microSteerCountsExpandedPathsAndValidatesResolvedParameters() throws {
        var coordinator = PilotCoordinator()
        let seq = coordinator.nextObservationSeq()
        let admitted = try coordinator.admitChunk(
            dsl: "param path = \"arrow 1 1 9 9; M 0 0 L 1 2\"\ndraw canvas \"{path}\"",
            obsSeq: seq, intentRevision: coordinator.intentRevision, isComplete: true,
            hasNextBoundary: false, usage: Self.usage
        ).get()
        #expect(admitted.estimatedMutations == 3)
        #expect(throws: MicroSteerError.self) {
            try MicroSteerPlan.validateAdmittedProgram(admitted.plan.source, bounds: .init(maxSegmentPoints: 2))
        }
    }

    @Test(arguments: [0, 1, 2])
    func microSteerDisallowsMixedMultiStrokeAndUncertainUndo(_ scenario: Int) async {
        let result = await MicroSteerRunner(maxTurns: 1).run(
            goal: "test", app: Self.testApp, session: ScriptedPilotSession([Self.chunk(Self.draw)]), observe: Self.observe,
            execute: { _, _ in
                .init(succeeded: true, summary: "ok", afterJPEG: Data([1]), executedDrawStrokeCount: scenario == 0 ? 2 : 1,
                      executedOtherMutatingCount: scenario == 1 ? 1 : 0, hasUncertainReceipt: scenario == 2)
            },
            critique: { _, _ in .init(shouldUndo: true, summary: "miss", recommendation: "retry") },
            undo: { Issue.record("unsafe undo") })
        #expect(result.undoCount == 0)
        #expect(result.turns.map(\.undone) == [false])
    }

    @Test func microSteerUndoFailureIsReportedAndRecovered() async {
        let attempts = CounterBox()
        let result = await MicroSteerRunner(maxTurns: 2, bounds: .init(maxConsecutiveUndos: 1)).run(
            goal: "test", app: Self.testApp, session: ScriptedPilotSession([Self.chunk(Self.draw), Self.chunk(Self.draw)]),
            observe: { s, r, fb, crop in
                if s == 2 { #expect(fb?.contains("undo_failed") == true) }
                return Self.observe(s, r, fb, crop)
            },
            execute: { _, allowed in
                #expect(allowed)
                return .init(succeeded: true, summary: "ok", afterJPEG: Data([1]), executedDrawStrokeCount: 1)
            },
            critique: { _, _ in .init(shouldUndo: true, summary: "miss", recommendation: "retry") },
            undo: {
                if attempts.increment() == 1 { throw DesktopError.failed("undo refused") }
            })
        #expect(result.turns.map(\.status) == ["undo_failed", "undone"])
        #expect(result.turns.map(\.undone) == [false, true])
        #expect(result.undoCount == 1)
    }

    @Test(arguments: [true, false])
    func microSteerCountsOnlyVerifiedSharedRollback(_ verified: Bool) async {
        let result = await MicroSteerRunner(maxTurns: 1).run(
            goal: "test", app: Self.testApp, session: ScriptedPilotSession([Self.chunk(Self.draw)]), observe: Self.observe,
            execute: { _, _ in
                .init(succeeded: true, summary: "ok", executedDrawStrokeCount: 1, criticNote: verified ? "verified" : "undo_unverified",
                      attemptedUndo: true, verifiedUndo: verified)
            }, undo: { Issue.record("duplicate undo") })
        #expect(result.turns.map(\.undone) == [verified])
        #expect(result.undoCount == (verified ? 1 : 0))
        #expect(result.turns.first?.status == (verified ? "undone" : "undo_failed"))
    }

    @Test(arguments: [0, 1, 2, 3])
    func microSteerRejectsStaleFinishAndCrop(_ scenario: Int) async {
        let session = ScriptedPilotSession([
            { s, r in
                let seq = scenario.isMultiple(of: 2) ? s - 1 : s
                let rev = scenario.isMultiple(of: 2) ? r : r + 1
                if scenario < 2 {
                    return .done(summary: "stale", obsSeq: seq, intentRevision: rev, toolCallId: nil, usage: Self.usage)
                }
                return .requestCrop(windowId: nil, normalizedRect: Self.frame, reason: "stale", obsSeq: seq,
                                    intentRevision: rev, toolCallId: nil)
            },
        ])
        let result = await MicroSteerRunner(maxTurns: 2).run(
            goal: "test", app: Self.testApp, session: session,
            observe: { s, r, fb, crop in
                #expect(crop == nil)
                if s == 2 { #expect(fb?.contains("stale") == true) }
                return Self.observe(s, r, fb, crop)
            },
            execute: { _, _ in throw DesktopError.failed("unexpected") },
            verifyDone: { summary, _ in
                #expect(summary == "exhausted")
                return (true, "confirmed")
            })
        #expect(result.verified)
        #expect(result.turns.map(\.status) == ["rejected", "done"])
    }

    @Test func microSteerRejectedVerificationTripsBreaker() async {
        let result = await MicroSteerRunner(maxTurns: 3).run(
            goal: "test", app: Self.testApp, session: ScriptedPilotSession([]), observe: Self.observe,
            execute: { _, _ in throw DesktopError.failed("unexpected") },
            verifyDone: { _, _ in (false, "goal not visible") })
        #expect(!result.verified)
        #expect(result.reason == .circuitBreaker)
        #expect(result.turns.map(\.status) == ["unverified", "unverified"])
        #expect(result.summary.contains("goal not visible"))
    }
}
