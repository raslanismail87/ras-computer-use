import Foundation
import Testing
@testable import RCUCore

/// Synthetic desktop with fine-grained instrumentation for RCU 3.0 engine speed optimizations & safety fences.
private final class SpeedProbeDesktop: DesktopIO, @unchecked Sendable {
    private let lock = NSLock()
    let app = AppRef(name: "ProbeApp", bundleId: "com.example.probe", pid: 7001, toolkit: "appkit")
    var windows: [WindowInfo] = [
        WindowInfo(ref: "w1", title: "Doc", role: "AXWindow", subrole: "AXStandardWindow",
                   frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true, isFocused: true, windowId: 101)
    ]
    var elements: [UIElement] = []
    var menu: [MenuCommand] = []
    var topMenus: [String] = []
    var allowRefresh = true
    var useWindowHeaderCheck = false
    var fullWalkCount = 0
    var forcedWalkCount = 0
    var windowListCount = 0
    var headerCheckCount = 0
    var refreshCount = 0
    var focusedReadCount = 0
    var menuIndexCount = 0
    var topMenuCount = 0
    var visualSceneCount = 0
    var snapshotOptions: [SnapshotOptions] = []
    var performed: [PrimitiveAction] = []
    var onPerform: (@Sendable (PrimitiveAction, SpeedProbeDesktop) -> ActionOutcome?)?
    var customWindowHeaderCheck: (@Sendable (SpeedProbeDesktop) -> WindowHeaderCheck?)?
    var postPerformDelayNs: UInt64 = 0
    private var snapshotCounter: UInt64 = 0
    private var continuations: [AsyncStream<UIEvent>.Continuation] = []

    func emit(_ kind: UIEventKind) {
        let cs = lock.withLock { continuations }
        for c in cs { c.yield(UIEvent(kind: kind)) }
    }

    func mutate(_ body: (SpeedProbeDesktop) -> Void) { lock.withLock { body(self) } }

    func frontmostApp() async -> AppRef? { app }
    func resolveApp(_ query: String?) async throws -> AppRef { app }
    func launch(_ query: String) async throws -> AppRef { app }
    func activate(_ app: AppRef) async throws {}

    func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot {
        lock.withLock {
            snapshotCounter += 1
            snapshotOptions.append(options)
            if options.maxElements == 0 {
                windowListCount += 1
                return Snapshot(id: snapshotCounter, app: app, windows: windows, elements: [], focusedRef: nil, truncated: false, durationMs: 0.2)
            }
            fullWalkCount += 1
            if TaskEngine.requiresFullAXWalk { forcedWalkCount += 1 }
            return Snapshot(id: snapshotCounter, app: app, windows: windows, elements: elements,
                            focusedRef: elements.first(where: \.focused)?.ref, truncated: false, durationMs: 1.0)
        }
    }

    func windowHeaderCheck(_ app: AppRef) async -> WindowHeaderCheck? {
        let custom = lock.withLock { () -> (@Sendable (SpeedProbeDesktop) -> WindowHeaderCheck?)? in
            guard useWindowHeaderCheck else { return nil }
            headerCheckCount += 1
            return customWindowHeaderCheck
        }
        if let custom { return custom(self) }
        return lock.withLock {
            guard useWindowHeaderCheck else { return nil }
            let entries = windows.map { w in
                WindowHeaderCheck.WindowEntry(
                    windowId: w.windowId,
                    frame: w.frame,
                    isFocused: w.isFocused,
                    isMain: w.isMain,
                    isDialogOrSheet: w.role == "AXSheet" || w.subrole == "AXDialog" || w.subrole == "AXSystemDialog",
                    placement: w.placement
                )
            }
            let hasDialog = entries.contains(where: \.isDialogOrSheet)
                || elements.contains(where: { $0.role == "AXSheet" })
            return WindowHeaderCheck(
                windows: entries,
                hasDialogOrSheet: hasDialog,
                focusedWindowId: windows.first(where: \.isFocused)?.windowId,
                mainWindowId: windows.first(where: \.isMain)?.windowId
            )
        }
    }

    func menuIndex(_ app: AppRef) async throws -> [MenuCommand] {
        lock.withLock { menuIndexCount += 1; return menu }
    }

    func menuTopLevelTitles(_ app: AppRef) async throws -> [String] {
        lock.withLock {
            topMenuCount += 1
            if !topMenus.isEmpty { return topMenus }
            var out: [String] = []
            for c in menu { if let f = c.path.first, !out.contains(f) { out.append(f) } }
            return out
        }
    }

    func refresh(_ handle: ElementHandle, app: AppRef) async -> UIElement? {
        lock.withLock {
            refreshCount += 1
            guard allowRefresh else { return nil }
            return elements.first(where: { $0.ref == handle.ref })
        }
    }

    func focusedElement(_ app: AppRef) async -> UIElement? {
        lock.withLock {
            focusedReadCount += 1
            return elements.first(where: \.focused)
        }
    }

    func visualScene(_ app: AppRef, windowId: UInt32?, normalizedRect: ScreenRect?) async throws -> VisualScene {
        lock.withLock { visualSceneCount += 1 }
        return VisualScene()
    }

    func capture(_ target: CaptureTarget) async throws -> CapturedImage {
        CapturedImage(width: 4, height: 4, pixels: [UInt8](repeating: 255, count: 64), origin: ScreenPoint(x: 0, y: 0), scale: 1)
    }
    func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data { Data([0xFF, 0xD8]) }
    func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox] { [] }
    func events(for app: AppRef) async -> AsyncStream<UIEvent> {
        let (s, c) = AsyncStream<UIEvent>.makeStream()
        lock.withLock { continuations.append(c) }
        return s
    }
    func watchRegion(_ rect: ScreenRect) async throws -> any RegionWatch { FakeWatch() }
    func watchRegion(_ rect: ScreenRect, app: AppRef?) async throws -> any RegionWatch { FakeWatch() }
    func watchRegion(_ rect: ScreenRect, app: AppRef?, window: UInt32?) async throws -> any RegionWatch { FakeWatch() }

    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference) async throws -> ActionOutcome {
        let (cb, delayNs) = lock.withLock { performed.append(action); return (onPerform, postPerformDelayNs) }
        if let custom = cb?(action, self) {
            if delayNs > 0 { try? await Task.sleep(nanoseconds: delayNs) }
            return custom
        }
        switch action {
        case .press:
            return ActionOutcome(mode: .accessibility, durationMs: 0.1)
        case .setValue(let h, let v):
            lock.withLock {
                if let i = elements.firstIndex(where: { $0.ref == h.ref }) { elements[i].value = v }
            }
            emit(.valueChanged)
            return ActionOutcome(mode: .accessibility, honored: true, durationMs: 0.1)
        case .menu:
            return ActionOutcome(mode: .accessibility, durationMs: 0.1)
        default:
            return ActionOutcome(mode: .background, durationMs: 0.1)
        }
    }
    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference, window: UInt32?) async throws -> ActionOutcome {
        try await perform(action, on: app, preference: preference)
    }
    func fileExists(_ path: String) -> Bool { false }
    func fileStamp(_ path: String) -> FileStamp? { nil }
    func fileText(_ path: String) -> String? { nil }
}

private func elapsedMs(_ start: DispatchTime) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
}

@Suite struct RCU3EngineSpeedTests {
    @Test func targetScopedSnapshotAvoidsPerStepFullWalksWhileVerifyingLiveTargets() async throws {
        let d = SpeedProbeDesktop()
        d.elements = [
            el("e1", "AXButton", "One", frame: ScreenRect(x: 20, y: 40, width: 60, height: 30)),
            el("e2", "AXButton", "Two", frame: ScreenRect(x: 90, y: 40, width: 60, height: 30)),
            el("e3", "AXStaticText", "Readout", value: "0", frame: ScreenRect(x: 20, y: 10, width: 200, height: 24)),
        ]
        // Emitting valueChanged (non-structural) must NOT force full tree walks on subsequent steps.
        d.onPerform = { action, desktop in
            if case .press = action { desktop.emit(.valueChanged) }
            return ActionOutcome(mode: .accessibility, durationMs: 0.1)
        }
        let engine = TaskEngine(desktop: d, planner: nil)
        let steps = (1...10).map { i in
            Step(id: i, action: .press, target: Target(role: "AXButton", label: i.isMultiple(of: 2) ? "Two" : "One"))
        }
        let r = await engine.run(program: Program(steps: steps),
                                 request: GoalRequest(app: "ProbeApp", goal: "act", explicit: true, after: .none))
        #expect(r.status == .completed, "\(r.compactText)")
        // Only 1 initial full walk for all 10 presses; steps 2..10 use O(1) window-list + refresh!
        #expect(d.fullWalkCount == 1, "expected 1 full walk across 10 presses, got \(d.fullWalkCount)")
        #expect(d.refreshCount >= 9, "every subsequent step must live-verify via refresh (got \(d.refreshCount))")
        #expect(d.windowListCount >= 9, "every subsequent step must run Fence 1 window-list check (got \(d.windowListCount))")
    }

    @Test func targetScopedSnapshotFallsBackOnLabelChangeToProtectSafetyGate() async {
        let d = SpeedProbeDesktop()
        d.elements = [
            el("e1", "AXButton", "Next", frame: ScreenRect(x: 20, y: 40, width: 60, height: 30)),
            el("e2", "AXButton", "Apply", frame: ScreenRect(x: 90, y: 40, width: 60, height: 30)),
        ]
        // After step 1, e2's live label mutates to "Delete" without a structural event: Fence 2 must catch it!
        d.onPerform = { action, desktop in
            if case .press(let h) = action, h.ref == "e1" {
                desktop.mutate { $0.elements[1].title = "Delete" }
            }
            return ActionOutcome(mode: .accessibility, durationMs: 0.1)
        }
        let engine = TaskEngine(desktop: d, planner: nil)
        let snap = try! await d.snapshot(d.app, options: SnapshotOptions())
        engine.noteShown(snap, refs: ["w1", "e1", "e2"])
        let program = Program(steps: [
            Step(id: 1, action: .press, target: Target(ref: "e1")),
            Step(id: 2, action: .press, target: Target(ref: "e2")),
        ])
        let r = await engine.run(program: program,
                                 request: GoalRequest(app: "ProbeApp", goal: "act", explicit: true, after: .none, refsNeedObservation: true))
        // Must NEVER press a control whose live label changed to "Delete" (either refused as moved/missing ref or gated)!
        #expect(r.status == .needsConfirmation || r.status == .needsHelp, "\(r.compactText)")
        let pressedE2 = d.performed.contains { if case .press(let h) = $0 { return h.ref == "e2" }; return false }
        #expect(!pressedE2, "SafetyGate / identity fence must block pressing mutated Delete button")
    }

    @Test func keyBatchAvoidsFullWalksWhileStillCheckingFocusOnMutatingKeys() async {
        let d = SpeedProbeDesktop()
        var field = el("e1", "AXTextArea", "Editor", value: "hello", frame: ScreenRect(x: 10, y: 10, width: 500, height: 400))
        field.focused = true
        d.elements = [field]
        d.onPerform = { _, desktop in
            desktop.emit(.selectionChanged)
            return ActionOutcome(mode: .background, durationMs: 0.1)
        }
        let engine = TaskEngine(desktop: d, planner: nil)
        let steps = (1...8).map { Step(id: $0, action: .key, text: "right") }
            + [Step(id: 9, action: .key, text: "backspace"), Step(id: 10, action: .key, text: "return")]
        let r = await engine.run(program: Program(steps: steps),
                                 request: GoalRequest(app: "ProbeApp", goal: "act", explicit: true, after: .none))
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(d.fullWalkCount == 1, "10-key batch should take 1 full walk, got \(d.fullWalkCount)")
        // Catch #5: backspace & return MUST live-check focusedElement!
        #expect(d.focusedReadCount >= 2, "mutating/confirm keys must always re-check live focus (got \(d.focusedReadCount))")
    }

    @Test func waitHubQuietCreditsAlreadyElapsedSilenceAfterEvent() async {
        let d = SpeedProbeDesktop()
        let hub = WaitHub(desktop: d, resolver: Resolver(desktop: d), checker: nil)
        await hub.listen(d.app)
        let mark = hub.events(d.app)
        d.emit(.valueChanged)
        // Ensure the listener task has observed the event and stamped `lastEventTime` before measuring silence.
        #expect(await hub.reaction(d.app, since: mark, timeoutMs: 500))
        // Wait 50 ms so the app has ALREADY been silent for >30 ms before `quiet` is called.
        try? await Task.sleep(nanoseconds: 50_000_000)
        let t0 = DispatchTime.now()
        let waited = await hub.quiet(d.app, since: mark, quietMs: 30, minMs: 15, firstEventMs: 200, maxMs: 400)
        #expect(waited < 5 && elapsedMs(t0) < 15, "already-quiet app should return immediately, waited \(waited) ms")

        // Explicit pacing (`since: nil`) MUST NOT be shortened by prior event timestamps!
        let t1 = DispatchTime.now()
        let paced = await hub.quiet(d.app, since: nil, quietMs: 40, minMs: 40, firstEventMs: 40, maxMs: 40)
        #expect(paced >= 32 && elapsedMs(t1) >= 32, "explicit pacing floor must hold, got \(paced) ms")
    }

    @Test func valueTookProbesRefreshFirstForSynchronousAppKitSet() async {
        let d = SpeedProbeDesktop()
        var field = el("e1", "AXTextField", "Title", value: "", frame: ScreenRect(x: 10, y: 10, width: 200, height: 24))
        field.focused = true
        d.elements = [field]
        let engine = TaskEngine(desktop: d, planner: nil)
        let steps = (1...8).map { Step(id: $0, action: .set, target: Target(role: "AXTextField", label: "Title"), text: "v\($0)") }
        let t0 = DispatchTime.now()
        let r = await engine.run(program: Program(steps: steps),
                                 request: GoalRequest(app: "ProbeApp", goal: "act", explicit: true, after: .none))
        let wall = elapsedMs(t0)
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(r.timing.waitMs == 0, "probe-first AppKit set should pay zero waitMs, got \(r.timing.waitMs)")
        #expect(wall < 300, "8 synchronous AppKit set steps should finish fast without 8x quiet waits, took \(Int(wall)) ms")
        #expect(d.fullWalkCount == 1, "should not re-walk full tree across 8 sets (got \(d.fullWalkCount))")
    }

    @Test func menuStepsUseTopLevelTitlesAndDoNotFalsePaceLocalizedViewMenu() async {
        let d = SpeedProbeDesktop()
        d.topMenus = ["TextEdit", "Ablage", "Bearbeiten", "Format", "Darstellung", "Fenster", "Hilfe"]
        d.menu = [
            MenuCommand(path: ["TextEdit", "Über TextEdit"]),
            MenuCommand(path: ["Ablage", "Sichern …"], shortcut: "cmd+s"),
            MenuCommand(path: ["Darstellung", "Vergrößern"]),
        ]
        let engine = TaskEngine(desktop: d, planner: nil)
        let t0 = DispatchTime.now()
        let r = await engine.run(
            program: Program(steps: [
                Step(id: 1, action: .menu, menu: ["View", "Zoom In"]),
                Step(id: 2, action: .menu, menu: ["View", "Zoom In"]),
            ]),
            request: GoalRequest(app: "ProbeApp", goal: "act", explicit: true, after: .none))
        let wall = elapsedMs(t0)
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(d.menuIndexCount == 0, ".menu steps must use O(1) menuTopLevelTitles instead of full menuIndex")
        #expect(d.topMenuCount == 1, "top-level menu titles should be cached per structural epoch")
        #expect(r.timing.waitMs == 0, "non-document View menu on German OS must not pay commandPacingMs (waitMs=\(r.timing.waitMs))")
        #expect(wall < 230, "non-document View menu on German OS must finish below commandPacingMs (took \(Int(wall)) ms)")

        // Document menu ("Ablage › Sichern …" and English "File › Save") MUST still be classified as document commands!
        #expect(TaskEngine.isDocumentCommand(Step(id: 1, action: .menu, menu: ["Ablage", "Sichern …"]), menu: [], topLevelTitles: d.topMenus))
        #expect(TaskEngine.isDocumentCommand(Step(id: 1, action: .menu, menu: ["File", "Save"]), menu: [], topLevelTitles: d.topMenus))
        #expect(!TaskEngine.isDocumentCommand(Step(id: 1, action: .menu, menu: ["View", "Zoom In"]), menu: [], topLevelTitles: d.topMenus))
    }

    @Test func ambiguousSelectorInExplicitActFailsFastWithoutVisualOrRetryStall() async {
        let d = SpeedProbeDesktop()
        d.elements = [
            el("e1", "AXCheckBox", "Lock Docker", frame: ScreenRect(x: 10, y: 10, width: 20, height: 20)),
            el("e2", "AXCheckBox", "Lock Docker", frame: ScreenRect(x: 10, y: 40, width: 20, height: 20)),
        ]
        let grounder = FakeGrounder()
        let engine = TaskEngine(desktop: d, planner: nil, grounder: grounder)
        let t0 = DispatchTime.now()
        let r = await engine.run(
            program: Program(steps: [Step(id: 1, action: .press, target: Target(role: "AXCheckBox", label: "Lock Docker"))]),
            request: GoalRequest(app: "ProbeApp", goal: "act", explicit: true, after: .none))
        let wall = elapsedMs(t0)
        #expect(r.status == .needsHelp && r.summary.contains("several elements match"), "\(r.compactText)")
        #expect(r.timing.waitMs == 0 && r.timing.judgeMs == 0, "ambiguous selector in explicit act must pay 0 wait/judge ms (wait=\(r.timing.waitMs), judge=\(r.timing.judgeMs))")
        #expect(wall < 300, "ambiguous selector in explicit act must fail fast without 800 ms settle or grounder (took \(Int(wall)) ms)")
        #expect(d.fullWalkCount == 1, "must not re-walk tree on .ambiguous (got \(d.fullWalkCount))")
        #expect(d.visualSceneCount == 0, "accessible .ambiguous must not invoke visualScene")
    }

    @Test func explicitActAlignsEntrySnapshotOptionsWithShownLookOptions() async throws {
        let d = SpeedProbeDesktop()
        d.elements = [el("e1", "AXButton", "Go", frame: ScreenRect(x: 10, y: 10, width: 50, height: 24))]
        let engine = TaskEngine(desktop: d, planner: nil)
        let lookOpts = SnapshotOptions(allWindows: true, walkAllWindows: false)
        let seen = try await d.snapshot(d.app, options: lookOpts)
        engine.noteShown(seen, refs: ["w1", "e1"], options: lookOpts)
        d.mutate { $0.snapshotOptions.removeAll() }

        let r = await engine.run(
            program: Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"))]),
            request: GoalRequest(app: "ProbeApp", goal: "act", explicit: true, after: .changes, refsNeedObservation: true))
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(d.snapshotOptions.first?.walkAllWindows == false, "act entry must match prior look's walkAllWindows=false so fastRefresh hits")
    }

    @Test func shownStatesRefusalSkipsEntryWalkBeforeObserveAfter() async {
        let d = SpeedProbeDesktop()
        d.elements = [el("e1", "AXButton", "Go")]
        let engine = TaskEngine(desktop: d, planner: nil)
        let r = await engine.run(
            program: Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"))]),
            request: GoalRequest(app: "ProbeApp", goal: "act", explicit: true, after: .changes, refsNeedObservation: true))
        #expect(r.status == .needsHelp && r.summary.contains("has not been looked at"))
        #expect(r.observation?.contains("e1") == true, "refusal still shows the app via observeAfter")
        #expect(d.fullWalkCount == 1, "refusal should take only 1 snapshot (in observeAfter), not 2 (got \(d.fullWalkCount))")
    }

    @Test func windowHeaderCheckAndLayoutChangedKeepFinderStyleKeyBatchAtOneWalk() async {
        let d = SpeedProbeDesktop()
        d.useWindowHeaderCheck = true
        var outline = el("e1", "AXOutline", "Files", frame: ScreenRect(x: 10, y: 10, width: 700, height: 500))
        outline.focused = true
        d.elements = [outline]
        // Simulate Finder outline firing AXLayoutChanged on every arrow key; yield briefly so WaitHub's listener
        // receives `.layoutChanged` before the next step enters `targetScopedSnapshot`.
        d.postPerformDelayNs = 5_000_000
        d.onPerform = { _, desktop in
            desktop.emit(.layoutChanged)
            return ActionOutcome(mode: .background, durationMs: 0.1)
        }
        let engine = TaskEngine(desktop: d, planner: nil)
        let steps = (1...10).map { Step(id: $0, action: .key, text: "down") }
        let r = await engine.run(program: Program(steps: steps),
                                 request: GoalRequest(app: "ProbeApp", goal: "act", explicit: true, after: .none))
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(d.fullWalkCount == 1, "layoutChanged must not force per-key full walks (got \(d.fullWalkCount))")
        #expect(d.windowListCount == 0, "Fence 1 must use lightweight windowHeaderCheck instead of maxElements:0 snapshot")
        #expect(d.headerCheckCount >= 9, "each subsequent key must verify live WindowHeaderCheck (got \(d.headerCheckCount))")
    }

    @Test func drawOnBareWindowRefReusesFence1AndPassesNilPacingOnDefaultSpeed() async {
        let d = SpeedProbeDesktop()
        d.useWindowHeaderCheck = true
        let engine = TaskEngine(desktop: d, planner: nil)
        let defaultSteps = (1...5).map { i in
            Step(id: i, action: .draw, target: Target(ref: "w1"), text: "line 0.1,0.1 0.9,0.9")
        }
        let customStep = Step(id: 6, action: .draw, target: Target(ref: "w1"), text: "line 0.1,0.1 0.9,0.9", options: ["speed": "500"])
        let r = await engine.run(program: Program(steps: defaultSteps + [customStep]),
                                 request: GoalRequest(app: "ProbeApp", goal: "act", explicit: true, after: .none))
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(d.fullWalkCount == 1, "bare window ref draw batch must stay at 1 full walk (got \(d.fullWalkCount))")
        #expect(d.headerCheckCount >= 5, "each subsequent stroke must run windowHeaderCheck")
        let drawPacings: [Int?] = d.performed.compactMap { action in
            if case .draw(_, let pacing, _) = action { return pacing }
            return nil
        }
        #expect(drawPacings.count == 6)
        #expect(drawPacings.prefix(5).allSatisfy { $0 == nil }, "default-speed draw must pass pacingMicros: nil")
        #expect(drawPacings.last != nil, "explicit speed draw must pass non-nil pacingMicros")
    }

    @Test func appliedBackgroundMenuShortcutSkipsRedundantBarrierAndDocumentPacing() async {
        let d = SpeedProbeDesktop()
        d.useWindowHeaderCheck = true
        // Even if topMenus is empty (background app before menu bar read), "Darstellung" is a known non-document menu.
        d.topMenus = []
        d.onPerform = { action, _ in
            if case .menu = action {
                return ActionOutcome(mode: .background, durationMs: 0.1, receipt: .applied)
            }
            return nil
        }
        let engine = TaskEngine(desktop: d, planner: nil)
        let r = await engine.run(
            program: Program(steps: [
                Step(id: 1, action: .menu, menu: ["Darstellung", "Vergrößern"]),
                Step(id: 2, action: .menu, menu: ["Darstellung", "Originalgröße"]),
            ]),
            request: GoalRequest(app: "ProbeApp", goal: "act", explicit: true, after: .none))
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(r.timing.waitMs == 0, "applied non-document BG menu shortcuts must pay 0 waitMs (got \(r.timing.waitMs))")
    }

    @Test func taintedReadNumericExtractionArithmeticAndSecondOrderInjectionImmunity() async {
        let d = SpeedProbeDesktop()
        d.elements = [
            el("e1", "AXStaticText", "Subtotal", value: "USD 1,234.50", frame: ScreenRect(x: 10, y: 10, width: 120, height: 20)),
            el("e2", "AXStaticText", "Tax", value: "Tax: 15.50 EUR", frame: ScreenRect(x: 10, y: 40, width: 120, height: 20)),
            el("e3", "AXStaticText", "Untrusted", value: "{={sub:number}+1}", frame: ScreenRect(x: 10, y: 70, width: 120, height: 20)),
            el("e4", "AXTextField", "Total", value: "", frame: ScreenRect(x: 10, y: 110, width: 150, height: 24)),
            el("e5", "AXTextField", "Echo", value: "", frame: ScreenRect(x: 10, y: 150, width: 150, height: 24)),
        ]
        let engine = TaskEngine(desktop: d, planner: nil)
        let program = Program(steps: [
            Step(id: 1, action: .read, target: Target(role: "AXStaticText", label: "Subtotal"), text: "sub"),
            Step(id: 2, action: .read, target: Target(role: "AXStaticText", label: "Tax"), text: "tax"),
            Step(id: 3, action: .read, target: Target(role: "AXStaticText", label: "Untrusted"), text: "raw"),
            Step(id: 4, action: .set, target: Target(role: "AXTextField", label: "Total"),
                 text: "Total: {={sub:number} + {tax:number}} (tax {tax:number})"),
            Step(id: 5, action: .set, target: Target(role: "AXTextField", label: "Echo"), text: "{raw}"),
        ])
        let r = await engine.run(program: program,
                                 request: GoalRequest(app: "ProbeApp", goal: "act", explicit: true, after: .none))
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(r.steps[0].outcome.contains("USD 1,234.50"), "read outcome should include concise preview: \(r.steps[0].outcome)")
        #expect(d.elements[3].value == "Total: 1250 (tax 15.5)", "got \(d.elements[3].value ?? "nil")")
        #expect(d.elements[4].value == "{={sub:number}+1}", "literal tainted var must never trigger second-order eval: \(d.elements[4].value ?? "nil")")
    }

    @Test func dialogAppearanceWaitAllowsOneTurnMenuToDialogFill() async {
        let d = SpeedProbeDesktop()
        d.topMenus = ["ProbeApp", "File", "Tools"]
        d.onPerform = { action, desktop in
            if case .menu = action {
                // Dialog mounts 140 ms after menu command (beyond old 80 ms firstEventMs).
                Task {
                    try? await Task.sleep(nanoseconds: 140_000_000)
                    desktop.mutate {
                        $0.windows.append(WindowInfo(ref: "w2", title: "Adjust Size", role: "AXWindow", subrole: "AXDialog",
                                                     frame: ScreenRect(x: 100, y: 100, width: 300, height: 200), isFocused: true, windowId: 202))
                        $0.elements.append(el("e9", "AXButton", "Apply", frame: ScreenRect(x: 200, y: 240, width: 80, height: 24), window: "w2"))
                    }
                    desktop.emit(.windowCreated)
                }
                return ActionOutcome(mode: .accessibility, durationMs: 0.1)
            }
            return ActionOutcome(mode: .accessibility, durationMs: 0.1)
        }
        let engine = TaskEngine(desktop: d, planner: nil)
        let program = Program(steps: [
            Step(id: 1, action: .menu, menu: ["Tools", "Adjust Size…"]),
            Step(id: 2, action: .press, target: Target(role: "AXButton", label: "Apply")),
        ])
        let r = await engine.run(program: program,
                                 request: GoalRequest(app: "ProbeApp", goal: "act", explicit: true, after: .none))
        #expect(r.status == .completed, "event-driven dialog wait should let step 2 find Apply in 1 turn: \(r.compactText)")
    }

    @Test func directTemplateCallWithInputsReplaysSkillZeroLLM() async throws {
        let dir = NSTemporaryDirectory() + "rcu3-skill-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let memory = SkillMemory(directory: dir)
        let d = SpeedProbeDesktop()
        var field = el("e1", "AXTextField", "Amount", value: "", frame: ScreenRect(x: 20, y: 20, width: 120, height: 24))
        field.focused = true
        d.elements = [field]
        let savedProgram = Program(
            template: "Set amount to {amount}",
            steps: [Step(id: 1, action: .set, target: Target(role: "AXTextField", label: "Amount"), text: "{amount}")],
            doneWhen: .valueEquals(Target(role: "AXTextField", label: "Amount"), "{amount}")
        )
        var skill = Skill(id: "s1", app: d.app.bundleId!, appVersion: nil, language: TaskEngine.language,
                          template: "Set amount to {amount}", program: savedProgram, fingerprints: [:],
                          uses: 1, successes: 1, created: Date(), lastUsed: Date())
        skill.version = SkillMemory.currentVersion
        memory.save(skill)

        let engine = TaskEngine(desktop: d, planner: nil, memory: memory)
        let r = await engine.run(
            program: Program(steps: [Step(id: 1, action: .call, text: "Set amount to {amount}")]),
            request: GoalRequest(app: "ProbeApp", goal: "act", inputs: ["amount": "99"], explicit: true, after: .none, refsNeedObservation: true))
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(d.elements[0].value == "99", "direct template + inputs call should replay skill and set amount to 99")
    }

    @Test func multiWindowBackgroundHeaderCheckToleratesInactiveFocusAndOffSpaceSecondaryWindows() async throws {
        // Simulates Finder / TextEdit / Krita in background:
        // - w1 (active main/focused, windowId 101)
        // - w2 (unwalked secondary doc on another Space -> `.otherSpace` in snapshot, `.hidden` in live header)
        // - w3 (Desktop-style window with `windowId: nil`, reordered in live header)
        // - Live header reports `focusedWindowId: nil` (`isFocused: false` on all entries) as inactive background apps do.
        func makeDesktop() -> SpeedProbeDesktop {
            let d = SpeedProbeDesktop()
            d.useWindowHeaderCheck = true
            d.postPerformDelayNs = 3_000_000
            let w1 = WindowInfo(ref: "w1", title: "Main", role: "AXWindow", subrole: "AXStandardWindow",
                                frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true, isFocused: true, windowId: 101)
            var w2 = WindowInfo(ref: "w2", title: "OtherSpace", role: "AXWindow", subrole: "AXStandardWindow",
                                frame: ScreenRect(x: 50, y: 50, width: 600, height: 400), isMain: false, isFocused: false, windowId: 102)
            w2.walked = false
            w2.placement = .otherSpace
            let w2Frame = w2.frame
            let w3 = WindowInfo(ref: "w3", title: "Desktop", role: "AXScrollArea", subrole: "AXDesktop",
                                frame: ScreenRect(x: 0, y: 0, width: 1728, height: 1117), isMain: false, isFocused: false, windowId: nil)
            d.windows = [w1, w2, w3]
            var list = el("e1", "AXOutline", "Files", frame: ScreenRect(x: 10, y: 40, width: 700, height: 500), window: "w1")
            list.focused = true
            d.elements = [list]
            d.customWindowHeaderCheck = { _ in
                WindowHeaderCheck(
                    windows: [
                        // Intentionally reordered + inactive focus (`isFocused: false`) + `.hidden` on off-Space w2.
                        WindowHeaderCheck.WindowEntry(windowId: nil, frame: w3.frame, isFocused: false, isMain: false,
                                                      isDialogOrSheet: false, placement: nil),
                        WindowHeaderCheck.WindowEntry(windowId: 101, frame: w1.frame, isFocused: false, isMain: true,
                                                      isDialogOrSheet: false, placement: nil),
                        WindowHeaderCheck.WindowEntry(windowId: 102, frame: w2Frame, isFocused: false, isMain: false,
                                                      isDialogOrSheet: false, placement: .hidden),
                    ],
                    hasDialogOrSheet: false,
                    focusedWindowId: nil,
                    mainWindowId: 101
                )
            }
            d.onPerform = { _, desktop in
                desktop.emit(.layoutChanged)
                return ActionOutcome(mode: .background, durationMs: 0.1)
            }
            return d
        }

        // 1) Finder-style 6-step key batch stays at 1 full walk.
        let keyDesktop = makeDesktop()
        let keyEngine = TaskEngine(desktop: keyDesktop, planner: nil)
        let keySteps = (1...6).map { Step(id: $0, action: .key, text: "down") }
        let keyRes = await keyEngine.run(program: Program(steps: keySteps),
                                         request: GoalRequest(app: "ProbeApp", goal: "act", explicit: true, after: .none))
        #expect(keyRes.status == .completed, "\(keyRes.compactText)")
        #expect(keyDesktop.fullWalkCount == 1, "expected 1 full walk across 6 background keys, got \(keyDesktop.fullWalkCount)")
        #expect(keyDesktop.headerCheckCount >= 5, "expected windowHeaderCheck on steps 2..6, got \(keyDesktop.headerCheckCount)")

        // 2) Krita/TextEdit-style 5-step `draw w1` batch stays at 1 full walk.
        let drawDesktop = makeDesktop()
        let drawEngine = TaskEngine(desktop: drawDesktop, planner: nil)
        let drawSteps = (1...5).map { i in
            Step(id: i, action: .draw, target: Target(ref: "w1"), text: "M 20 20 L 60 60")
        }
        let drawRes = await drawEngine.run(program: Program(steps: drawSteps),
                                           request: GoalRequest(app: "ProbeApp", goal: "act", explicit: true, after: .none))
        #expect(drawRes.status == .completed, "\(drawRes.compactText)")
        #expect(drawDesktop.fullWalkCount == 1, "expected 1 full walk across 5 bare-window draw steps, got \(drawDesktop.fullWalkCount)")
        #expect(drawDesktop.headerCheckCount >= 4, "expected windowHeaderCheck on steps 2..5, got \(drawDesktop.headerCheckCount)")
    }

    @Test func headerCheckSafetyFenceFallsBackOnNewOnScreenWindowDialogResizeOrFocusSwitch() async throws {
        enum MutationKind: String, CaseIterable {
            case newOnScreenWindow, dialogAppeared, resizedActiveWindow, focusSwitched
        }
        for kind in MutationKind.allCases {
            let d = SpeedProbeDesktop()
            d.useWindowHeaderCheck = true
            d.postPerformDelayNs = 3_000_000
            let w1 = WindowInfo(ref: "w1", title: "Main", role: "AXWindow", subrole: "AXStandardWindow",
                                frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true, isFocused: true, windowId: 101)
            var w2 = WindowInfo(ref: "w2", title: "Secondary", role: "AXWindow", subrole: "AXStandardWindow",
                                frame: ScreenRect(x: 20, y: 20, width: 600, height: 400), isMain: false, isFocused: false, windowId: 102)
            w2.walked = false
            let w2Frame = w2.frame
            d.windows = [w1, w2]
            d.elements = [el("e1", "AXButton", "Next", frame: ScreenRect(x: 10, y: 10, width: 80, height: 24), window: "w1")]
            d.onPerform = { _, desktop in
                desktop.emit(.layoutChanged)
                return ActionOutcome(mode: .accessibility, durationMs: 0.1)
            }
            d.customWindowHeaderCheck = { _ in
                switch kind {
                case .newOnScreenWindow:
                    return WindowHeaderCheck(
                        windows: [
                            WindowHeaderCheck.WindowEntry(windowId: 101, frame: w1.frame, isFocused: true, isMain: true, isDialogOrSheet: false, placement: nil),
                            WindowHeaderCheck.WindowEntry(windowId: 102, frame: w2Frame, isFocused: false, isMain: false, isDialogOrSheet: false, placement: nil),
                            WindowHeaderCheck.WindowEntry(windowId: 999, frame: ScreenRect(x: 50, y: 50, width: 300, height: 200), isFocused: false, isMain: false, isDialogOrSheet: false, placement: nil),
                        ],
                        hasDialogOrSheet: false, focusedWindowId: 101, mainWindowId: 101
                    )
                case .dialogAppeared:
                    return WindowHeaderCheck(
                        windows: [
                            WindowHeaderCheck.WindowEntry(windowId: 101, frame: w1.frame, isFocused: true, isMain: true, isDialogOrSheet: false, placement: nil),
                            WindowHeaderCheck.WindowEntry(windowId: 102, frame: w2Frame, isFocused: false, isMain: false, isDialogOrSheet: false, placement: nil),
                        ],
                        hasDialogOrSheet: true, focusedWindowId: 101, mainWindowId: 101
                    )
                case .resizedActiveWindow:
                    return WindowHeaderCheck(
                        windows: [
                            WindowHeaderCheck.WindowEntry(windowId: 101, frame: ScreenRect(x: 0, y: 0, width: 840, height: 600), isFocused: true, isMain: true, isDialogOrSheet: false, placement: nil),
                            WindowHeaderCheck.WindowEntry(windowId: 102, frame: w2Frame, isFocused: false, isMain: false, isDialogOrSheet: false, placement: nil),
                        ],
                        hasDialogOrSheet: false, focusedWindowId: 101, mainWindowId: 101
                    )
                case .focusSwitched:
                    return WindowHeaderCheck(
                        windows: [
                            WindowHeaderCheck.WindowEntry(windowId: 101, frame: w1.frame, isFocused: false, isMain: true, isDialogOrSheet: false, placement: nil),
                            WindowHeaderCheck.WindowEntry(windowId: 102, frame: w2Frame, isFocused: true, isMain: false, isDialogOrSheet: false, placement: nil),
                        ],
                        hasDialogOrSheet: false, focusedWindowId: 102, mainWindowId: 101
                    )
                }
            }
            let engine = TaskEngine(desktop: d, planner: nil)
            let steps = [
                Step(id: 1, action: .press, target: Target(ref: "e1")),
                Step(id: 2, action: .press, target: Target(ref: "e1")),
            ]
            let r = await engine.run(program: Program(steps: steps),
                                     request: GoalRequest(app: "ProbeApp", goal: "act", explicit: true, after: .none))
            #expect(r.status == .completed, "\(kind.rawValue): \(r.compactText)")
            #expect(d.fullWalkCount == 2, "expected safety fallback to full walk on \(kind.rawValue), got fullWalkCount=\(d.fullWalkCount)")
        }
    }
}

@Suite struct Wave3SnapshotTests {
    private func activatedDesktop() -> SpeedProbeDesktop {
        let d = SpeedProbeDesktop()
        d.useWindowHeaderCheck = true
        d.postPerformDelayNs = 3_000_000
        d.windows[0].isFocused = false
        d.elements = [el("e5", "AXButton", "Apply", frame: .init(x: 50, y: 80, width: 50, height: 24), window: "w1")]
        d.onPerform = { action, desktop in
            if case .hover = action {
                desktop.mutate {
                    $0.windows[0].frame = .init(x: 10, y: 20, width: 600, height: 400)
                    $0.windows[0].isFocused = true
                    if $0.elements.count == 1 { $0.elements.append(el("e6", "AXStaticText", "Activated")) }
                }
                desktop.emit(.focusedWindowChanged)
            }
            return ActionOutcome(mode: .foreground, durationMs: 1)
        }
        return d
    }

    private let hovers = "1 hover w1@(0.4,0.45) 0\n2 hover w1@(0.5,0.5) 0"

    @Test func geometrySnapshotUsesLiveFrameThenWalksForSemanticClick() async throws {
        let d = activatedDesktop()
        let engine = TaskEngine(desktop: d, planner: nil)
        let result = await engine.run(program: try PlanDSL.parse(hovers + "\n3 hover w1@(0.5,0.6) 0\n4 click e5"),
                                      request: GoalRequest(app: d.app.name, goal: "act", explicit: true, after: .none))
        #expect(result.status == .completed, "\(result.compactText)")
        #expect(d.headerCheckCount == 2)
        #expect(d.forcedWalkCount == 1)
        #expect(d.fullWalkCount == 2)
        #expect(d.performed.contains { if case .hover(let p, _) = $0 { return p == .init(x: 310, y: 220) }; return false })
        #expect(engine.shown.last(d.app) == nil)
    }

    @Test func geometrySnapshotRetainsSafetyChecksAtTranslatedPoints() async throws {
        let d = activatedDesktop()
        d.elements = [el("e5", "AXButton", "Delete", frame: .init(x: 295, y: 195, width: 10, height: 10), window: "w1")]
        let program = Program(steps: [
            Step(id: 1, action: .hover, target: Target(ref: "w1", relative: .init(x: 0.4, y: 0.45)), amount: 0),
            Step(id: 2, action: .click, target: Target(point: .init(x: 310, y: 220)))
        ])
        let result = await TaskEngine(desktop: d, planner: nil).run(program: program,
            request: GoalRequest(app: d.app.name, goal: "act", explicit: true, after: .none))
        #expect(result.status == .needsConfirmation, "\(result.compactText)")
        #expect(d.fullWalkCount == 1)
        #expect(d.performed.count == 1)
    }

    @Test func geometrySnapshotNeverBecomesShownState() async throws {
        let d = activatedDesktop()
        let engine = TaskEngine(desktop: d, planner: nil)
        let result = await engine.run(program: try PlanDSL.parse(hovers),
                                      request: GoalRequest(app: d.app.name, goal: "act", explicit: true, after: .full))
        #expect(result.status == .completed, "\(result.compactText)")
        #expect(d.headerCheckCount == 1)
        #expect(d.fullWalkCount == 2)
        let shown = try #require(engine.shown.last(d.app)?.snapshot)
        #expect(shown.id == 2)
        #expect(!shown.truncated && shown.element("e6")?.title == "Activated")
    }

    @Test(arguments: ["unknown", "dialog", "sheet", "new", "hidden", "missing", "noFrame", "noID"])
    func geometrySnapshotRejectsUnprovenHeaders(_ kind: String) async throws {
        let d = activatedDesktop()
        d.customWindowHeaderCheck = { desktop in
            if kind == "unknown" { return nil }
            var entries = [WindowHeaderCheck.WindowEntry(windowId: 101, frame: desktop.windows[0].frame)]
            switch kind {
            case "sheet": entries[0].isDialogOrSheet = true
            case "new": entries.append(.init(windowId: 999))
            case "hidden": entries[0].placement = .hidden
            case "missing": entries = []
            case "noFrame": entries[0].frame = nil
            case "noID": entries.append(.init())
            default: break
            }
            return WindowHeaderCheck(windows: entries, hasDialogOrSheet: kind == "dialog")
        }
        let result = await TaskEngine(desktop: d, planner: nil).run(program: try PlanDSL.parse(hovers),
            request: GoalRequest(app: d.app.name, goal: "act", explicit: true, after: .none))
        #expect(result.status == .completed, "\(result.compactText)")
        #expect(d.headerCheckCount == 1 && d.fullWalkCount == 2 && d.forcedWalkCount == 1)
    }

    @Test(arguments: ["uncertain", "alreadyOpen", "appeared"])
    func popupNeverReopensWithoutProofOfRejection(_ kind: String) async {
        let d = SpeedProbeDesktop()
        d.elements = [el("e1", "AXPopUpButton", "Size", value: "Small", frame: .init(x: 10, y: 10, width: 100, height: 24), actions: ["AXPress"])]
        if kind == "alreadyOpen" { d.elements.append(el("e2", "AXMenu", nil)) }
        d.onPerform = { _, desktop in
            if kind == "appeared" { desktop.mutate { $0.elements.append(el("e2", "AXPopover", nil)) } }
            return ActionOutcome(mode: .accessibility, honored: false, durationMs: 1, receipt: kind == "uncertain" ? .uncertain : nil)
        }
        let result = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "Large")]),
            request: GoalRequest(app: d.app.name, goal: "act", explicit: true, after: .none))
        #expect(result.status != .completed)
        #expect(d.performed.count == (kind == "alreadyOpen" ? 0 : 1))
    }

    @Test(arguments: ["45 px", "4.5 px", "4,5 px"])
    func textEntryVerifiesUncertainDecimalCommit(_ committed: String) async {
        let d = SpeedProbeDesktop()
        d.elements = [el("e5", "AXTextField", "Width", value: "16 px", frame: .init(x: 20, y: 50, width: 80, height: 24))]
        d.onPerform = { action, desktop in
            if case .setValue = action {
                desktop.mutate { $0.elements[0].value = committed }
                desktop.emit(.valueChanged)
                return ActionOutcome(mode: .accessibility, honored: false, durationMs: 1, receipt: .uncertain)
            }
            return nil
        }
        let result = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e5"), text: "4.5")]),
            request: GoalRequest(app: d.app.name, goal: "act", explicit: true, after: .none))
        #expect(d.performed.count == 1)
        if committed == "45 px" {
            #expect(result.status != .completed)
            #expect(result.compactText.contains("numeric mismatch: requested 4.5, field committed 45"))
        } else {
            #expect(result.status == .completed, "\(result.compactText)")
        }
    }

    @Test func textEntryInfersLocaleForIntegersAndPreservesUnitReadback() throws {
        for unit in ["", " px", "%", " pt", "°"] {
            #expect(TextEntryController.localizeNumericValue("4.5", fieldValue: "16" + unit, role: "AXTextField", localeDecimalSeparator: ",") == "4,5")
            try TextEntryController.verifyDecimalCommit(4.5, shown: "4,5" + unit)
        }
    }
}
