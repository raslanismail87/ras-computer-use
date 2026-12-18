import Foundation
import Testing
@testable import RCUCore

/// Unit tests covering RCU 4.0 Wave 2 `RCUCore` features:
/// - CIELAB + CIEDE2000 (`deltaE2000`), `tol=<dE>`, GPU-cropped `sampleColor` in `WaitHub`, and `read color` taint guard
/// - First-class persistent, live-guarded `CanvasFrame`, `draw canvas`, `r#`/`r#@seed`, `frame canvas = ...`, and `ObservationRenderer`
/// - Centripetal Catmull-Rom `spline`, `quality=smooth` physics (dwell, closure overlap, curvature decel), pressure envelopes, `tilt=`, and `rotation=`
@Suite struct Wave2CoreTests {
    /// Programmable `DesktopIO` wrapper around `FakeDesktop` for testing Wave 2 seams without touching macOS APIs.
    final class Wave2Desktop: DesktopIO, @unchecked Sendable {
        let base: FakeDesktop
        private let lock = NSLock()
        private var _sampleColorHandler: (@Sendable (UInt32, ScreenRect) -> ColorProbeResult?)?
        private var _sampleColorCalls: [(windowId: UInt32, rect: ScreenRect)] = []
        private var _captureCalls = 0
        private var _verifyBorderHandler: (@Sendable (UInt32, CanvasFrame) -> Bool)?
        private var _verifyBorderCalls = 0
        private var _detectCanvasHandler: (@Sendable (UInt32, [ScreenRect], ScreenRect?) -> CanvasFrame?)?

        init(_ base: FakeDesktop = FakeDesktop()) { self.base = base }

        var sampleColorCalls: [(windowId: UInt32, rect: ScreenRect)] { lock.withLock { _sampleColorCalls } }
        var captureCalls: Int { lock.withLock { _captureCalls } }
        var verifyBorderCalls: Int { lock.withLock { _verifyBorderCalls } }

        func setSampleColorHandler(_ handler: (@Sendable (UInt32, ScreenRect) -> ColorProbeResult?)?) {
            lock.withLock { _sampleColorHandler = handler }
        }

        func setVerifyBorderHandler(_ handler: (@Sendable (UInt32, CanvasFrame) -> Bool)?) {
            lock.withLock { _verifyBorderHandler = handler }
        }

        func setDetectCanvasHandler(_ handler: (@Sendable (UInt32, [ScreenRect], ScreenRect?) -> CanvasFrame?)?) {
            lock.withLock { _detectCanvasHandler = handler }
        }

        func frontmostApp() async -> AppRef? { await base.frontmostApp() }
        func resolveApp(_ query: String?) async throws -> AppRef { try await base.resolveApp(query) }
        func launch(_ query: String) async throws -> AppRef { try await base.launch(query) }
        func activate(_ app: AppRef) async throws { try await base.activate(app) }
        func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot { try await base.snapshot(app, options: options) }
        func menuIndex(_ app: AppRef) async throws -> [MenuCommand] { try await base.menuIndex(app) }
        func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data { try base.encodeJPEG(image, maxSide: maxSide, quality: quality) }
        func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox] { try await base.ocr(region, in: app) }
        func events(for app: AppRef) async -> AsyncStream<UIEvent> { await base.events(for: app) }
        func watchRegion(_ rect: ScreenRect) async throws -> any RegionWatch { try await base.watchRegion(rect) }
        func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference) async throws -> ActionOutcome {
            try await base.perform(action, on: app, preference: preference)
        }
        func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference, window: UInt32?) async throws -> ActionOutcome {
            try await base.perform(action, on: app, preference: preference, window: window)
        }
        func refresh(_ handle: ElementHandle, app: AppRef) async -> UIElement? { await base.refresh(handle, app: app) }
        func focusedElement(_ app: AppRef) async -> UIElement? { await base.focusedElement(app) }
        func fileExists(_ path: String) -> Bool { base.fileExists(path) }
        func fileStamp(_ path: String) -> FileStamp? { base.fileStamp(path) }
        func textStyle(_ app: AppRef, element: ElementHandle?, text: String) async throws -> TextStyle {
            try await base.textStyle(app, element: element, text: text)
        }
        func settle(_ app: AppRef) async { await base.settle(app) }

        func capture(_ target: CaptureTarget) async throws -> CapturedImage {
            lock.withLock { _captureCalls += 1 }
            return try await base.capture(target)
        }

        func sampleColor(windowId: UInt32, normalizedRect: ScreenRect) async throws -> ColorProbeResult? {
            let handler = lock.withLock { () -> (@Sendable (UInt32, ScreenRect) -> ColorProbeResult?)? in
                _sampleColorCalls.append((windowId, normalizedRect))
                return _sampleColorHandler
            }
            return handler?(windowId, normalizedRect)
        }

        func verifyCanvasBorder(windowId: UInt32, frame: CanvasFrame) async -> Bool {
            let handler = lock.withLock { () -> (@Sendable (UInt32, CanvasFrame) -> Bool)? in
                _verifyBorderCalls += 1
                return _verifyBorderHandler
            }
            return handler?(windowId, frame) ?? true
        }

        func detectCanvasFrame(windowId: UInt32, axFrames: [ScreenRect], explicitRect: ScreenRect?) async throws -> CanvasFrame? {
            let handler = lock.withLock { _detectCanvasHandler }
            return handler?(windowId, axFrames, explicitRect)
        }
    }

    // MARK: 1. CIELAB & CIEDE2000

    @Test func deltaE2000MatchesSharmaReferencePairsAndSRGBEndpoints() {
        // Identical colors must have exact 0.0 difference.
        let red = (r: 220, g: 40, b: 60)
        #expect(ColourSample.deltaE2000(red, red) == 0.0)
        #expect(Arithmetic.deltaE2000(CIELAB(L: 50, a: 2.6772, b: -79.7751), CIELAB(L: 50, a: 2.6772, b: -79.7751)) == 0.0)

        // Sharma, Wu, Dalal (2005) Table 1 pair #1: (50, 2.6772, -79.7751) vs (50, 0, -82.7485) -> ΔE2000 ≈ 2.0425.
        let p1a = CIELAB(L: 50.0, a: 2.6772, b: -79.7751)
        let p1b = CIELAB(L: 50.0, a: 0.0, b: -82.7485)
        #expect(abs(ColourSample.deltaE2000(p1a, p1b) - 2.0425) < 0.002)

        // Sharma pair #2: (50, 3.1571, -77.2803) vs (50, 0, -82.7485) -> ΔE2000 ≈ 2.8615.
        let p2a = CIELAB(L: 50.0, a: 3.1571, b: -77.2803)
        let p2b = CIELAB(L: 50.0, a: 0.0, b: -82.7485)
        #expect(abs(ColourSample.deltaE2000(p2a, p2b) - 2.8615) < 0.002)

        // sRGB white -> L* ≈ 100, a* ≈ 0, b* ≈ 0; black -> L* ≈ 0.
        let whiteLab = ColourSample.srgbToLab(r: 255, g: 255, b: 255)
        let blackLab = ColourSample.srgbToLab(r: 0, g: 0, b: 0)
        #expect(abs(whiteLab.L - 100.0) < 0.05 && abs(whiteLab.a) < 0.05 && abs(whiteLab.b) < 0.05)
        #expect(abs(blackLab.L) < 0.01)

        // Small perceptual difference vs large perceptual difference.
        let slight = ColourSample.deltaE2000((r: 58, g: 123, b: 213), (r: 62, g: 127, b: 216))
        let large = ColourSample.deltaE2000((r: 255, g: 0, b: 0), (r: 0, g: 200, b: 40))
        #expect(slight > 0.2 && slight < 4.0)
        #expect(large > 60.0)
    }

    @Test func waitHubPerceptualDeltaEAndGPUCroppedSampleColor() async throws {
        // Parse & round-trip `tol=<dE>` on both `color` and `region_color`.
        let prog = try PlanDSL.parse("""
        1 wait 10 -> color e1 "#3A7BD5" tol=8
        done: region_color e1 "#3A7BD5" tol=5.5
        """)
        #expect(prog.steps[0].expect == .colorIs(Target(ref: "e1"), "#3A7BD5 tol=8"))
        #expect(prog.doneWhen == .regionColor(Target(ref: "e1"), "#3A7BD5 tol=5.5"))
        #expect(prog.steps[0].expect?.description == "color e1 \"#3A7BD5\" tol=8")
        #expect(prog.doneWhen?.description == "region_color e1 \"#3A7BD5\" tol=5.5")

        // Set up desktop with GPU-cropped sampleColor returning a color ~14 RGB units away (fails default RGB ±10, passes ΔE2000 <= 8).
        let base = FakeDesktop()
        base.mutate { s in
            s.windows = [WindowInfo(ref: "w1", title: "Canvas", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 1000, height: 800), isMain: true, isFocused: true, windowId: 42)]
            s.elements = [UIElement(ref: "e1", role: "AXGroup", frame: ScreenRect(x: 100, y: 100, width: 200, height: 200), windowRef: "w1")]
        }
        let d = Wave2Desktop(base)
        // RGB (72, 136, 224) vs wanted #3A7BD5 = (58, 123, 213): ΔR=14, ΔG=13, ΔB=11 (> 10 RGB default), but ΔE2000 ≈ 4.5.
        let lab = ColourSample.srgbToLab(r: 72, g: 136, b: 224)
        d.setSampleColorHandler { wid, _ in
            guard wid == 42 else { return nil }
            return ColorProbeResult(hex: "#4888E0", r: 72, g: 136, b: 224, labL: lab.L, labA: lab.a, labB: lab.b, stddev: 0.4, palette: ["#4888E0"])
        }
        let hub = WaitHub(desktop: d, resolver: Resolver(desktop: d), checker: nil)

        // Default (no tol): RGB ±10 fails because ΔR=14 > 10.
        #expect(!(await hub.evaluate(.colorIs(Target(ref: "e1"), "#3A7BD5"), app: base.app)))
        // Perceptual ΔE2000 tol=8 succeeds AND uses GPU-cropped sampleColor without calling full capture!
        #expect(await hub.evaluate(.colorIs(Target(ref: "e1"), "#3A7BD5 tol=8"), app: base.app))
        #expect(await hub.evaluate(.regionColor(Target(ref: "e1"), "#3A7BD5 tol=8"), app: base.app))
        // Tight ΔE2000 tol=2 rejects the ~4.5 ΔE difference.
        #expect(!(await hub.evaluate(.colorIs(Target(ref: "e1"), "#3A7BD5 tol=2"), app: base.app)))
        #expect(d.sampleColorCalls.count == 4)
        #expect(d.captureCalls == 0, "GPU-cropped sampleColor should avoid full window capture")
    }

    @Test func readColorEntersTaintGuardAndSamplesHexIntoTaintedVar() async throws {
        // Taint guard blocks `read color` variable in control sinks (`key`, `menu`, `open`), file paths, and `{=expr}`.
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("""
            1 read color canvas@(0.5,0.5) -> {col}
            2 key {col}
            """)
        }
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("""
            1 read color e1 -> {col}
            2 menu "File › {col}"
            """)
        }
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("""
            1 read color e1 -> {col}
            done: file "/tmp/{col}.png"
            """)
        }
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("""
            1 read color e1 -> {col}
            2 type e2 "{={col}+1}"
            """)
        }

        // Data sink (`type` into a text field, or `color` check) IS allowed and executes cleanly via sampleColor.
        let parsed = try PlanDSL.parse("""
        1 read color canvas@(0.5,0.5) -> {bg}
        2 type e2 "{bg}"
        """)
        #expect(PlanDSL.taintIssues(parsed).isEmpty)
        #expect(PlanDSL.serialize(parsed.steps[0]) == "1 read color canvas@(0.5,0.5) -> {bg}")

        let base = FakeDesktop()
        base.mutate { s in
            s.windows = [WindowInfo(ref: "w1", title: "Art", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 1000, height: 800), isMain: true, isFocused: true, windowId: 77)]
            s.elements = [
                UIElement(ref: "e2", role: "AXTextField", title: "Hex", value: "", frame: ScreenRect(x: 20, y: 20, width: 120, height: 24), focused: true, actions: ["AXConfirm"], windowRef: "w1"),
            ]
        }
        let d = Wave2Desktop(base)
        let lab = ColourSample.srgbToLab(r: 0x3A, g: 0x7B, b: 0xD5)
        d.setSampleColorHandler { _, _ in
            ColorProbeResult(hex: "#3A7BD5", r: 0x3A, g: 0x7B, b: 0xD5, labL: lab.L, labA: lab.a, labB: lab.b)
        }
        let engine = TaskEngine(desktop: d, planner: nil)
        let frame = CanvasFrame(kind: .sheet, windowId: 77, windowFrame: ScreenRect(x: 0, y: 0, width: 1000, height: 800),
                                normalizedRect: ScreenRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8))
        let snap = try await base.snapshot(base.app, options: SnapshotOptions())
        engine.noteShown(snap, refs: ["w1", "e2"], canvas: frame)

        let res = await engine.run(program: parsed,
                                   request: GoalRequest(app: "App", goal: "act", delivery: .foreground, explicit: true, refsNeedObservation: true))
        #expect(res.status == .completed, "\(res.summary)")
        #expect(base.performed.contains { if case .type("#3A7BD5") = $0 { return true }; return false })
    }

    // MARK: 2. First-Class Live-Guarded CanvasFrame

    @Test func canvasFrameCoordinateMappingAndCodablePersistence() throws {
        let winFrame = ScreenRect(x: 100, y: 50, width: 1000, height: 800)
        let sheetNorm = ScreenRect(x: 0.2, y: 0.1, width: 0.6, height: 0.75) // 600×600 screen pts -> 1000×1000 units!
        let r1 = CanvasRegion(id: "r1", normalizedRect: ScreenRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
                              interiorSeed: ScreenPoint(x: 0.4, y: 0.6), clearancePx: 24, areaFraction: 0.25)
        let frame = CanvasFrame(kind: .sheet, windowId: 99, windowFrame: winFrame, normalizedRect: sheetNorm, regions: [r1])

        #expect(frame.unitsWidth == 1000)
        #expect(frame.unitsHeight == 1000)
        #expect(frame.screenRect == ScreenRect(x: 300, y: 130, width: 600, height: 600))

        let wn = frame.windowNormalized(fromCanvas: ScreenPoint(x: 0.5, y: 0.5))
        #expect(abs(wn.x - 0.5) < 1e-9 && abs(wn.y - 0.475) < 1e-9)
        let backUv = frame.canvasNormalized(fromWindowNormalized: wn)
        #expect(abs(backUv.x - 0.5) < 1e-9 && abs(backUv.y - 0.5) < 1e-9)

        let sp = frame.screenPoint(fromCanvas: ScreenPoint(x: 0.5, y: 0.5))
        #expect(abs(sp.x - 600) < 1e-9 && abs(sp.y - 430) < 1e-9)
        let backScreenUv = frame.canvasNormalized(fromScreen: sp)
        #expect(abs(backScreenUv.x - 0.5) < 1e-9 && abs(backScreenUv.y - 0.5) < 1e-9)

        // Codable round-trip through ShownStates.HandoffPayload (Wave 1 hot-reload preservation).
        let shown = TaskEngine.ShownStates()
        let app = AppRef(name: "Art", bundleId: "com.test.art", pid: 500)
        let snap = Snapshot(id: 1, app: app, windows: [WindowInfo(ref: "w1", title: "Doc", role: "AXWindow", frame: winFrame, isMain: true, isFocused: true, windowId: 99)],
                            elements: [], focusedRef: nil, truncated: false, durationMs: 1)
        shown.recordShown(snap, refs: ["w1"], canvas: frame)
        let payload = shown.exportHandoff()
        let data = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(TaskEngine.ShownStates.HandoffPayload.self, from: data)
        let restored = TaskEngine.ShownStates()
        restored.restoreHandoff(decoded)
        #expect(restored.canvas(for: app) == frame)
    }

    @Test func drawCanvasAndRegionSeedAndDeclarativeFrameAndLiveGuardRejection() async throws {
        let base = FakeDesktop()
        let winFrame = ScreenRect(x: 100, y: 50, width: 1000, height: 800)
        base.mutate { s in
            s.windows = [WindowInfo(ref: "w1", title: "Art", role: "AXWindow", frame: winFrame, isMain: true, isFocused: true, windowId: 88)]
            s.elements = []
        }
        let d = Wave2Desktop(base)
        let engine = TaskEngine(desktop: d, planner: nil)
        let r1 = CanvasRegion(id: "r1", normalizedRect: ScreenRect(x: 0.1, y: 0.2, width: 0.4, height: 0.4),
                              interiorSeed: ScreenPoint(x: 0.25, y: 0.35), clearancePx: 16, areaFraction: 0.16)
        // Canvas sheet covers (300, 130, 600, 300) -> 1000x500 canvas units!
        let sheet = CanvasFrame(kind: .sheet, windowId: 88, windowFrame: winFrame,
                                normalizedRect: ScreenRect(x: 0.2, y: 0.1, width: 0.6, height: 0.375),
                                regions: [r1])
        #expect(sheet.unitsWidth == 1000 && sheet.unitsHeight == 500)
        let snap = try await base.snapshot(base.app, options: SnapshotOptions())
        engine.noteShown(snap, refs: ["w1"], canvas: sheet)

        // 1) `draw canvas` maps directly to `box=0,0,1000,500`, `click r1@seed` hits exact interiorSeed!
        let prog = try PlanDSL.parse("""
        1 draw canvas "M 0 0 L 1000 500"
        2 click r1@seed
        3 click canvas@(0.5,0.5)
        """)
        let res = await engine.run(program: prog,
                                   request: GoalRequest(app: "App", goal: "act", delivery: .foreground, explicit: true, refsNeedObservation: true))
        #expect(res.status == .completed, "\(res.summary)")
        #expect(d.verifyBorderCalls >= 3)

        // Verify `draw canvas` mapped (0,0) -> (300,130) (inset 1 pt -> (301,131)) and (1000,500) -> (899,429).
        let drawn = base.performed.compactMap { action -> [Stroke]? in
            if case .draw(let strokes, _, _) = action { return strokes }
            return nil
        }
        let firstStroke = try #require(drawn.first?.first)
        #expect(abs((firstStroke.points.first?.x ?? 0) - 301) <= 1.5 && abs((firstStroke.points.first?.y ?? 0) - 131) <= 1.5)
        #expect(abs((firstStroke.points.last?.x ?? 0) - 899) <= 1.5 && abs((firstStroke.points.last?.y ?? 0) - 429) <= 1.5)

        // Verify `click r1@seed` landed at sheet.screenPoint(fromCanvas: (0.25, 0.35)) = (450, 235)
        // and `click canvas@(0.5,0.5)` landed at (600, 280).
        let clicks = base.performed.compactMap { action -> ScreenPoint? in
            if case .click(let pt, _, _, _) = action { return pt }
            return nil
        }
        #expect(clicks.count == 2)
        #expect(abs(clicks[0].x - 450) < 0.5 && abs(clicks[0].y - 235) < 0.5)
        #expect(abs(clicks[1].x - 600) < 0.5 && abs(clicks[1].y - 280) < 0.5)

        // 2) Live guard rejects stale canvas when `verifyCanvasBorder` returns false (panned/zoomed).
        d.setVerifyBorderHandler { _, _ in false }
        let staleProg = try PlanDSL.parse("1 click canvas@(0.5,0.5)")
        let staleRes = await engine.run(program: staleProg,
                                        request: GoalRequest(app: "App", goal: "act", delivery: .foreground, explicit: true, refsNeedObservation: true))
        #expect(staleRes.status != .succeeded && staleRes.status != .completed)
        #expect(staleRes.summary.contains("canvas frame changed (panned/zoomed/resized)"))

        // 3) Live guard also rejects stale canvas when window resizes > 2 pt.
        d.setVerifyBorderHandler { _, _ in true }
        base.mutate { s in
            s.windows[0].frame = ScreenRect(x: 100, y: 50, width: 1200, height: 800)
        }
        let resizedRes = await engine.run(program: staleProg,
                                          request: GoalRequest(app: "App", goal: "act", delivery: .foreground, explicit: true, refsNeedObservation: true))
        #expect(resizedRes.status != .succeeded && resizedRes.status != .completed)
        #expect(resizedRes.summary.contains("canvas frame changed"))

        // 4) Declarative `frame canvas = w1@(0.1,0.1,0.8,0.8)` cleanly updates the active CanvasFrame!
        let rebindProg = try PlanDSL.parse("""
        1 frame canvas = w1@(0.1,0.1,0.8,0.8)
        2 click canvas@(0.5,0.5)
        """)
        #expect(PlanDSL.serialize(rebindProg.steps[0]) == "1 frame canvas = w1@(0.1,0.1,0.8,0.8)")
        let rebindRes = await engine.run(program: rebindProg,
                                         request: GoalRequest(app: "App", goal: "act", delivery: .foreground, explicit: true, refsNeedObservation: true))
        #expect(rebindRes.status == .completed, "\(rebindRes.summary)")
        #expect(engine.lastCanvas(base.app)?.normalizedRect == ScreenRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8))
    }

    @Test func observationRendererFormatsCanvasFrameAndTopology() {
        let app = AppRef(name: "Art", bundleId: "com.test.art", pid: 1)
        let wf = ScreenRect(x: 0, y: 0, width: 1000, height: 800)
        let snap = Snapshot(id: 1, app: app, windows: [WindowInfo(ref: "w1", title: "Drawing", role: "AXWindow", frame: wf, isMain: true, isFocused: true, windowId: 12)],
                            elements: [], focusedRef: nil, truncated: false, durationMs: 1)
        let r1 = CanvasRegion(id: "r1", normalizedRect: ScreenRect(x: 0.2, y: 0.2, width: 0.3, height: 0.4),
                              interiorSeed: ScreenPoint(x: 0.35, y: 0.40), clearancePx: 22, areaFraction: 0.12)
        let g1 = CanvasGap(id: "g1", point: ScreenPoint(x: 0.5, y: 0.2), widthPx: 4, repair: "line 498 198 504 202", leaksTo: "exterior")
        let topo = CanvasTopologyResult(regions: [r1], gaps: [g1], previewEnclosed: false, previewLeaksTo: "exterior",
                                        previewAreaFraction: 0.72, previewSeed: ScreenPoint(x: 0.35, y: 0.40), previewGapIds: ["g1"])
        let sheet = CanvasFrame(kind: .sheet, windowId: 12, windowFrame: wf, normalizedRect: ScreenRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8),
                                regions: [r1], borderVisible: true)
        let rendered = ObservationRenderer.compact().rendered(snap, canvasFrame: sheet, topology: topo)
        #expect(rendered.text.contains("canvas (w1): sheet 1000x800"))
        #expect(rendered.text.contains("r1 seed=canvas@(0.35,0.40)"))
        #expect(rendered.text.contains("g1 canvas@(0.50,0.20) w=4px leaks=exterior repair=\"line 498 198 504 202\""))
        #expect(rendered.text.contains("preview_fill: enclosed=false"))
        #expect(rendered.refs.contains("canvas") && rendered.refs.contains("r1"))

        let viewport = CanvasFrame(kind: .viewport, windowId: 12, windowFrame: wf, normalizedRect: ScreenRect(x: 0, y: 0, width: 1, height: 1), borderVisible: false)
        let vpText = ObservationRenderer.compact().render(snap, canvasFrame: viewport)
        #expect(vpText.contains("[no paper border visible]"))
    }

    // MARK: 3. Stabilizer-Safe Spline & Stroke Physics

    @Test func centripetalCatmullRomSplineOpenAndClosed() throws {
        let frame = ScreenRect(x: 0, y: 0, width: 1000, height: 1000)
        let opts = StrokeGeometry.Options(viewBox: ScreenRect(x: 0, y: 0, width: 1000, height: 1000), maxSpeed: 1e6)

        // Open spline passes through every waypoint cleanly.
        let openStrokes = try StrokeGeometry.strokes("spline 100,500 300,200 700,800 900,500", in: frame, options: opts)
        let open = try #require(openStrokes.first)
        #expect(open.points.count > 10)
        #expect(open.points.first?.distance(to: ScreenPoint(x: 100, y: 500)) ?? 99 < 1e-6)
        #expect(open.points.last?.distance(to: ScreenPoint(x: 900, y: 500)) ?? 99 < 1e-6)
        for wp in [ScreenPoint(x: 300, y: 200), ScreenPoint(x: 700, y: 800)] {
            let minDist = open.points.map { $0.distance(to: wp) }.min() ?? 999
            #expect(minDist <= 0.5, "spline should pass through waypoint \(wp), minDist=\(minDist)")
        }

        // Closed spline loops back to start and sets dwellEndTicks >= 2.
        let closedStrokes = try StrokeGeometry.strokes("spline 300,300 700,300 700,700 300,700 closed=1", in: frame, options: opts)
        let closed = try #require(closedStrokes.first)
        #expect(closed.dwellEndTicks == 2)
        #expect(closed.points.first?.distance(to: ScreenPoint(x: 300, y: 300)) ?? 99 < 1e-6)
        #expect(closed.points.last?.distance(to: ScreenPoint(x: 300, y: 300)) ?? 99 < 1e-6)
    }

    @Test func smoothQualityDwellOverlapAndPressureTiltRotation() throws {
        let frame = ScreenRect(x: 0, y: 0, width: 400, height: 400)
        let smoothOpts = try StrokeGeometry.options([
            "box": "0,0,400,400",
            "quality": "smooth",
            "pressure": "swell",
            "tilt": "follow",
            "rotation": "45",
        ])
        let closed = try #require(try StrokeGeometry.strokes("M 50 50 L 350 50 L 350 350 L 50 350 Z", in: frame, options: smoothOpts).first)

        // Smooth closed Z path has dwellEndTicks == 2 and ~2.5 pt closure overlap past (50, 50) along the first edge.
        #expect(closed.dwellEndTicks == 2)
        let lastPt = try #require(closed.points.last)
        #expect(abs(lastPt.x - 52.5) < 0.25 && abs(lastPt.y - 50.0) < 0.25, "expected 2.5pt closure overlap, got \(lastPt)")

        // Swell pressure starts light, peaks near 1.0 in middle, ends light.
        let pressures = try #require(closed.pressures)
        #expect(pressures.count == closed.points.count)
        let midP = pressures[pressures.count / 2]
        #expect(pressures.first! < 0.2 && pressures.last! < 0.2 && midP > 0.9)

        // Tilt=follow produces tangent-aligned (tiltX, tiltY) on every point; rotation=45 propagates everywhere.
        let tx = try #require(closed.tiltX)
        let ty = try #require(closed.tiltY)
        let rot = try #require(closed.rotation)
        #expect(tx.count == closed.points.count && ty.count == closed.points.count && rot.count == closed.points.count)
        #expect(tx[0] > 0.3 && abs(ty[0]) < 0.05, "first edge moves +X so tilt follows +X")
        #expect(rot.allSatisfy { abs($0 - 45.0) < 1e-6 })

        // Verify fade_in, fade_out, and curve(...) pressure profiles + fixed tilt.
        let fadeInOpts = try StrokeGeometry.options(["box": "0,0,400,400", "pressure": "fade_in", "tilt": "0.2,-0.3"])
        let fadeIn = try #require(try StrokeGeometry.strokes("M 0 100 L 400 100", in: frame, options: fadeInOpts).first)
        let fp = try #require(fadeIn.pressures)
        #expect(fp.first! < 0.2 && fp.last! > 0.95 && fp[fp.count / 2] > fp.first! && fp[fp.count / 2] < fp.last!)
        #expect(fadeIn.tiltX?.allSatisfy { abs($0 - 0.2) < 1e-9 } == true)
        #expect(fadeIn.tiltY?.allSatisfy { abs($0 + 0.3) < 1e-9 } == true)

        let curveOpts = try StrokeGeometry.options(["box": "0,0,400,400", "pressure": "curve(0.1,0.9,0.4)"])
        let curved = try #require(try StrokeGeometry.strokes("M 0 100 L 400 100", in: frame, options: curveOpts).first)
        let cp = try #require(curved.pressures)
        #expect(abs(cp.first! - 0.1) < 1e-6 && abs(cp.last! - 0.4) < 1e-6 && (cp.max() ?? 0) > 0.85)
    }

    @Test func visualDiffSummaryLineFormatting() {
        let omitted = VisualDiffSummary(changedFraction: 0, changedPixels: 0, meanDeltaE: 0, omittedImage: true, cropped: false)
        #expect(omitted.summaryLine.contains("0.0%") && omitted.summaryLine.contains("[image omitted]"))

        let cropped = VisualDiffSummary(changedFraction: 0.125, changedPixels: 4200, meanDeltaE: 14.3,
                                        windowBox: ScreenRect(x: 0.2, y: 0.3, width: 0.25, height: 0.2),
                                        canvasBox: ScreenRect(x: 0.1, y: 0.1, width: 0.3, height: 0.25),
                                        omittedImage: false, cropped: true)
        #expect(cropped.summaryLine.contains("12.5%") && cropped.summaryLine.contains("4200 px") && cropped.summaryLine.contains("[cropped]"))
    }

    @Test func smoothQualityAcceleratesAtStartAndDeceleratesAtEnd() throws {
        let frame = ScreenRect(x: 0, y: 0, width: 500, height: 100)
        let opts = try StrokeGeometry.options(["box": "0,0,500,100", "quality": "smooth", "speed": "2000"])
        let stroke = try #require(try StrokeGeometry.strokes("M 20 50 L 480 50", in: frame, options: opts).first)
        #expect(stroke.points.count >= 6)
        let firstStep = stroke.points[0].distance(to: stroke.points[1])
        let midIdx = stroke.points.count / 2
        let midStep = stroke.points[midIdx - 1].distance(to: stroke.points[midIdx])
        let lastStep = stroke.points[stroke.points.count - 2].distance(to: stroke.points[stroke.points.count - 1])
        #expect(firstStep < midStep && lastStep < midStep)
    }
}
