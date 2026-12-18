import Foundation
import Testing
@testable import RCUCore

@Suite struct V22KernelAndVerbsTests {
    private func makeSnapshot(elements: [UIElement], truncated: Bool = false, unanswered: Bool = false) -> Snapshot {
        let app = AppRef(name: "Fake", bundleId: "com.example.fake", pid: 4242, version: "1.0", toolkit: "appkit")
        let win = WindowInfo(ref: "w1", title: "Main", role: "AXWindow",
                             frame: ScreenRect(x: 0, y: 0, width: 800, height: 600),
                             isMain: true, isFocused: true, windowId: 101)
        return Snapshot(id: 1, app: app, windows: [win], elements: elements,
                        focusedRef: elements.first(where: \.focused)?.ref,
                        truncated: truncated, unanswered: unanswered, durationMs: 0.1)
    }

    // MARK: - PlanDSL parsing, round-trip & IRCompiler / IRAdmitter

    @Test func compoundVerbsParseAndRoundTrip() throws {
        let dsl = """
        1 ensure exists @AXWindow"Prefs" within 2000ms : key cmd+comma
        2 fill @AXTextField"Name" = "Ada", @AXCheckBox"Active" = "true", e9@(0.5,0.5) = "ok, fine"
        3 scan @AXTable limit 25 -> {rows}
        4 adjust @AXSlider"Volume" to 75 tolerance 2 max 8
        """
        let program = try PlanDSL.parse(dsl)
        #expect(program.steps.count == 4)
        #expect(program.steps[0].action == .ensure)
        #expect(program.steps[0].timeoutMs == 2000)
        #expect(program.steps[1].action == .fill)
        #expect(program.steps[1].fillEntries?.count == 3)
        #expect(program.steps[1].fillEntries?[2].value == "ok, fine")
        #expect(program.steps[2].action == .scan)
        #expect(program.steps[2].options?["limit"] == "25")
        #expect(program.steps[2].text == "rows")
        #expect(program.steps[3].action == .adjust)
        #expect(program.steps[3].amount == 75)
        #expect(program.steps[3].options?["tolerance"] == "2")
        #expect(program.steps[3].options?["max"] == "8")

        let serialized = PlanDSL.serialize(program)
        let reparsed = try PlanDSL.parse(serialized)
        #expect(reparsed == program)
    }

    @Test func irAdmitterRejectsTaintedScanInControlSinksAndAllowsFill() throws {
        let safe = try PlanDSL.parse("""
        1 scan @AXTable -> {rows}
        2 fill @AXTextField"Out" = "{rows}"
        """)
        let safeResult = IRAdmitter.admit(safe)
        guard case .success(let admitted) = safeResult else {
            Issue.record("expected safe scan -> fill plan to be admitted")
            return
        }
        #expect(admitted.program.taintedVariables == ["rows"])
        if case .fill(let entries) = admitted.program.instructions[1].node {
            #expect(entries[0].value.origin == .taintedUI("rows"))
        } else {
            Issue.record("expected fill IR node")
        }

        // Tainted scan variable flowing into `key` or `open` must be rejected by both PlanDSL and IRAdmitter.
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("""
            1 scan @AXTable -> {rows}
            2 key {rows}
            """)
        }
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("""
            1 scan @AXTable -> {rows}
            2 open "{rows}"
            """)
        }

        let rawUnsafe = Program(steps: [
            Step(id: 1, action: .scan, target: Target(role: "AXTable"), text: "rows"),
            Step(id: 2, action: .openFile, text: "{rows}"),
        ])
        if case .failure(let err) = IRAdmitter.admit(rawUnsafe) {
            #expect(err.issues.contains { $0.contains("rows") })
        } else {
            Issue.record("expected IRAdmitter to reject tainted openFile")
        }
    }

    @Test func irAdmitterRejectsMalformedCompoundVerbsAndPolicyViolations() {
        let badEnsure = Program(steps: [
            Step(id: 1, action: .ensure, guardCondition: .check("looks open"),
                 branchSteps: [Step(id: 1, action: .press, target: Target(label: "Open"))]),
        ])
        if case .success = IRAdmitter.admit(badEnsure) { Issue.record("non-deterministic ensure must fail") }

        let badFill = Program(steps: [Step(id: 1, action: .fill, fillEntries: [])])
        if case .success = IRAdmitter.admit(badFill) { Issue.record("empty fill must fail") }

        let badScan = Program(steps: [
            Step(id: 1, action: .scan, target: Target(role: "AXTable"), text: "rows", options: ["limit": "999"]),
        ])
        if case .success = IRAdmitter.admit(badScan) { Issue.record("scan limit > 500 must fail") }

        let badAdjust = Program(steps: [
            Step(id: 1, action: .adjust, target: Target(role: "AXSlider"), amount: 10, options: ["tolerance": "0", "max": "100"]),
        ])
        if case .success = IRAdmitter.admit(badAdjust) { Issue.record("invalid adjust bounds must fail") }

        let fgActivate = Program(steps: [Step(id: 1, action: .activate)])
        if case .success = IRAdmitter.admit(fgActivate, attention: .strictBackground) {
            Issue.record("activate must fail under strict_background")
        }

        let visualCheck = Program(steps: [], doneWhen: .check("saved"))
        if case .success = IRAdmitter.admit(visualCheck, privacy: .structural) {
            Issue.record("visual check must fail under structural disclosure")
        }
    }

    // MARK: - IRSimulator, ExecutionMachine & DualRunShadow

    @Test func irSimulatorScoresAndRanksWithoutMutatingDesktop() throws {
        let desktop = FakeDesktop()
        let elements = [
            UIElement(ref: "e1", role: "AXButton", title: "Save", frame: ScreenRect(x: 10, y: 10, width: 80, height: 24), windowRef: "w1"),
            UIElement(ref: "e2", role: "AXButton", title: "Dup", frame: ScreenRect(x: 100, y: 10, width: 80, height: 24), windowRef: "w1"),
            UIElement(ref: "e3", role: "AXButton", title: "Dup", frame: ScreenRect(x: 190, y: 10, width: 80, height: 24), windowRef: "w1"),
        ]
        let snap = makeSnapshot(elements: elements)
        let truncated = makeSnapshot(elements: [], truncated: true)

        let good = try IRAdmitter.admit(try PlanDSL.parse("1 press @AXButton\"Save\" -> gone @AXButton\"Save\"\ndone: gone @AXButton\"Save\"")).get()
        let ambig = try IRAdmitter.admit(try PlanDSL.parse("1 press @AXButton\"Dup\"")).get()
        let missing = try IRAdmitter.admit(try PlanDSL.parse("1 press @AXButton\"Ghost\"")).get()

        let rGood = IRSimulator.simulate(good, against: snap)
        let rAmbig = IRSimulator.simulate(ambig, against: snap)
        let rMissing = IRSimulator.simulate(missing, against: snap)
        let rTrunc = IRSimulator.simulate(missing, against: truncated)

        #expect(rGood.uniqueCount == 1 && rGood.verificationStrength == 1.0)
        #expect(rAmbig.ambiguousCount == 1)
        #expect(rMissing.missingCount == 1)
        #expect(rTrunc.missingCount == 0 && rTrunc.unobservedCount == 1)

        let ranked = IRSimulator.rank([missing, ambig, good], against: snap)
        #expect(ranked.map(\.plan.canonicalHash) == [good.canonicalHash, ambig.canonicalHash, missing.canonicalHash])
        #expect(desktop.performed.isEmpty)
        #expect(desktop.snapshotCount == 0)
    }

    @Test func executionMachineEnforcesValidLifecycleTransitions() throws {
        var machine = ExecutionMachine(maxTraceEntries: 4)
        #expect(machine.state == .idle)
        #expect(throws: ExecutionMachine.IllegalTransition.self) {
            try machine.transition(to: .completed(.succeeded))
        }
        #expect(machine.state == .idle)

        try machine.transition(to: .observing)
        try machine.transition(to: .compiling)
        try machine.transition(to: .admitting)
        try machine.transition(to: .executing(stepId: 1))
        try machine.transition(to: .paused("user"))
        #expect(throws: ExecutionMachine.IllegalTransition.self) {
            try machine.transition(to: .executing(stepId: 2))
        }
        try machine.transition(to: .observing)
        try machine.transition(to: .verifying)
        try machine.transition(to: .completed(.succeeded))
        #expect(machine.state.isTerminal)
        #expect(machine.trace.count == 4)
    }

    @Test func dualRunShadowConfirmsParityAcrossRepresentativePrograms() throws {
        let samples = [
            "1 press @AXButton\"OK\"",
            "1 if exists @AXSheet : press @AXButton\"Cancel\" ; key escape",
            "1 ensure exists @AXWindow\"Prefs\" : key cmd+comma\n2 fill @AXTextField\"A\" = \"1\", @AXTextField\"B\" = \"2\"",
            "1 scan @AXTable limit 10 -> {rows}\n2 adjust @AXSlider\"V\" to 50 tolerance 1 max 5",
            "1 key a\n2 press @AXButton\"Submit\"\non exists @AXSheet : press @AXButton\"OK\"",
        ]
        for text in samples {
            let p = try PlanDSL.parse(text)
            let report = DualRunShadow.compare(p)
            #expect(report.matches, "parity failed for \(text): \(report.mismatches)")
            #expect(report.admitted != nil)
        }
    }

    // MARK: - Compound verb execution

    @Test func ensureSkipsOnTrueStopsOnUnknownAndExecutesOnFalse() async throws {
        let desktop = FakeDesktop()
        desktop.reactionDelayMs = 0
        desktop.state.elements = [
            UIElement(ref: "e1", role: "AXButton", title: "Ready", frame: ScreenRect(x: 10, y: 10, width: 60, height: 24), windowRef: "w1"),
        ]
        let engine = TaskEngine(desktop: desktop, planner: nil)
        let req = GoalRequest(app: "Fake", goal: "test ensure", explicit: true)

        // 1) Already true -> skip with 0 mutations.
        let pTrue = try PlanDSL.parse("1 ensure exists @AXButton\"Ready\" : key a")
        let resTrue = await engine.run(program: pTrue, request: req)
        #expect(resTrue.status == .completed)
        #expect(desktop.performed.isEmpty)
        #expect(resTrue.steps.last?.effectState == .notIssued)

        // 2) Unknown (unanswered snapshot) -> fail without mutating (TaskEngine surfaces unrecoverable failure as .needsHelp).
        desktop.alwaysCut = .unanswered
        let pUnknown = try PlanDSL.parse("1 ensure exists @AXButton\"Missing\" : key a")
        let resUnknown = await engine.run(program: pUnknown, request: req)
        #expect(resUnknown.status == .needsHelp)
        #expect(resUnknown.summary.contains("cannot ensure"))
        #expect(desktop.performed.isEmpty)

        // 3) False -> execute branch and verify.
        desktop.alwaysCut = nil
        desktop.react = { action, state in
            if case .press = action {
                state.elements.append(UIElement(ref: "e2", role: "AXStaticText", title: "Done!",
                                                frame: ScreenRect(x: 10, y: 50, width: 80, height: 20), windowRef: "w1"))
                return .layoutChanged
            }
            return nil
        }
        let pFalse = try PlanDSL.parse("1 ensure exists @AXStaticText\"Done!\" within 1000ms : press @AXButton\"Ready\"")
        let resFalse = await engine.run(program: pFalse, request: req)
        #expect(resFalse.status == .completed)
        #expect(desktop.performed.count == 1)
        if case .verified? = resFalse.steps.last?.effectState {
            // expected
        } else {
            Issue.record("expected .verified effectState, got \(String(describing: resFalse.steps.last?.effectState))")
        }
    }

    @Test func fillSetsTextAndTogglesCheckboxOnlyWhenNeeded() async throws {
        let desktop = FakeDesktop()
        desktop.reactionDelayMs = 0
        desktop.state.elements = [
            UIElement(ref: "e1", role: "AXTextField", title: "Name", value: "",
                      frame: ScreenRect(x: 10, y: 10, width: 200, height: 24), actions: ["AXConfirm"], windowRef: "w1"),
            UIElement(ref: "e2", role: "AXCheckBox", title: "OffBox", value: "0",
                      frame: ScreenRect(x: 10, y: 40, width: 20, height: 20), actions: ["AXPress"], windowRef: "w1"),
            UIElement(ref: "e3", role: "AXCheckBox", title: "OnBox", value: "1",
                      frame: ScreenRect(x: 10, y: 70, width: 20, height: 20), actions: ["AXPress"], windowRef: "w1"),
        ]
        final class ToggleLog: @unchecked Sendable {
            let lock = NSLock()
            var refs: [String] = []
        }
        let toggled = ToggleLog()
        desktop.react = { action, state in
            if case .press(let h) = action, let i = state.elements.firstIndex(where: { $0.ref == h.ref }) {
                toggled.lock.withLock { toggled.refs.append(h.ref) }
                state.elements[i].value = (state.elements[i].value == "1") ? "0" : "1"
                return .valueChanged
            }
            return nil
        }
        let engine = TaskEngine(desktop: desktop, planner: nil)
        let prog = try PlanDSL.parse(#"1 fill @AXTextField"Name" = "Grace", @AXCheckBox"OffBox" = "true", @AXCheckBox"OnBox" = "on""#)
        let res = await engine.run(program: prog, request: GoalRequest(app: "Fake", goal: "fill form", explicit: true))
        #expect(res.status == .completed)
        #expect(desktop.state.elements.first(where: { $0.ref == "e1" })?.value == "Grace")
        #expect(desktop.state.elements.first(where: { $0.ref == "e2" })?.value == "1")
        #expect(desktop.state.elements.first(where: { $0.ref == "e3" })?.value == "1")
        // OnBox (e3) was already on so only OffBox (e2) should have been toggled (whether delivered via press or click).
        let hits = toggled.lock.withLock { toggled.refs }
        #expect(hits == ["e2"])
    }

    @Test func scanReportsCompleteAndIncompleteCoverageIntoTaintedVar() async throws {
        func runScan(hiddenRows: Int?, limit: Int?, truncated: Bool = false) async throws -> String {
            let desktop = FakeDesktop()
            desktop.reactionDelayMs = 0
            var table = UIElement(ref: "e1", role: "AXTable", title: "Items",
                                  frame: ScreenRect(x: 0, y: 0, width: 400, height: 200), windowRef: "w1")
            table.hiddenRows = hiddenRows
            var r1 = UIElement(ref: "e2", role: "AXRow", title: "Alpha",
                               frame: ScreenRect(x: 0, y: 0, width: 400, height: 24), parentRef: "e1", windowRef: "w1")
            r1.row = 0
            var r2 = UIElement(ref: "e3", role: "AXRow", title: "Beta",
                               frame: ScreenRect(x: 0, y: 24, width: 400, height: 24), parentRef: "e1", windowRef: "w1")
            r2.row = 1
            let out = UIElement(ref: "e4", role: "AXTextField", title: "Out", value: "",
                                frame: ScreenRect(x: 0, y: 220, width: 400, height: 24), windowRef: "w1")
            desktop.state.elements = [table, r1, r2, out]
            if truncated { desktop.alwaysCut = .truncated }
            let engine = TaskEngine(desktop: desktop, planner: nil)
            let limStr = limit.map { " limit \($0)" } ?? ""
            let prog = try PlanDSL.parse("""
            1 scan @AXTable\(limStr) -> {rows}
            2 set @AXTextField"Out" "{rows}"
            """)
            let res = await engine.run(program: prog, request: GoalRequest(app: "Fake", goal: "scan", explicit: true))
            #expect(res.status == .completed)
            #expect(res.steps.first?.effectState == .notIssued)
            return desktop.state.elements.first(where: { $0.ref == "e4" })?.value ?? ""
        }

        let fullJSON = try await runScan(hiddenRows: nil, limit: nil)
        #expect(fullJSON.contains(#""complete":true"#))
        #expect(fullJSON.contains(#""total":2"#))

        let virtJSON = try await runScan(hiddenRows: 15, limit: nil)
        #expect(virtJSON.contains(#""complete":false"#))
        #expect(virtJSON.contains("virtualized (15 hidden rows)"))
        #expect(virtJSON.contains(#""total":17"#))

        let limJSON = try await runScan(hiddenRows: nil, limit: 1)
        #expect(limJSON.contains(#""complete":false"#))
        #expect(limJSON.contains("limit reached (1 of 2)"))

        let truncJSON = try await runScan(hiddenRows: nil, limit: nil, truncated: true)
        #expect(truncJSON.contains(#""complete":false"#))
        #expect(truncJSON.contains("snapshot truncated"))
    }

    @Test func adjustConvergesSkipsWithinToleranceAndAbortsWhenStuck() async throws {
        // 1) Already within tolerance -> 0 mutations.
        let d1 = FakeDesktop()
        d1.reactionDelayMs = 0
        var s1 = UIElement(ref: "e1", role: "AXSlider", title: "Vol", value: "50",
                           frame: ScreenRect(x: 0, y: 0, width: 200, height: 20), windowRef: "w1")
        s1.minValue = 0; s1.maxValue = 100
        d1.state.elements = [s1]
        let e1 = TaskEngine(desktop: d1, planner: nil)
        let r1 = await e1.run(program: try PlanDSL.parse("1 adjust @AXSlider\"Vol\" to 50.5 tolerance 1 max 5"),
                              request: GoalRequest(app: "Fake", goal: "adjust", explicit: true))
        #expect(r1.status == .completed)
        #expect(d1.performed.isEmpty)

        // 2) Settable slider converges in 1 step.
        let d2 = FakeDesktop()
        d2.reactionDelayMs = 0
        var s2 = UIElement(ref: "e1", role: "AXSlider", title: "Vol", value: "10",
                           frame: ScreenRect(x: 0, y: 0, width: 200, height: 20), windowRef: "w1")
        s2.minValue = 0; s2.maxValue = 100
        d2.state.elements = [s2]
        let e2 = TaskEngine(desktop: d2, planner: nil)
        let r2 = await e2.run(program: try PlanDSL.parse("1 adjust @AXSlider\"Vol\" to 80 tolerance 1 max 5"),
                              request: GoalRequest(app: "Fake", goal: "adjust", explicit: true))
        #expect(r2.status == .completed)
        #expect(d2.state.elements[0].value == "80")
        let sets2 = d2.performed.filter { if case .setValue = $0 { return true }; return false }
        #expect(sets2.count == 1)

        // 3) Stuck slider aborts cleanly within max steps (no infinite loop).
        let d3 = FakeDesktop()
        d3.reactionDelayMs = 0
        d3.frozenValueRefs.insert("e1")
        var s3 = UIElement(ref: "e1", role: "AXSlider", title: "Vol", value: "10",
                           frame: ScreenRect(x: 0, y: 0, width: 200, height: 20), windowRef: "w1")
        s3.minValue = 0; s3.maxValue = 100
        d3.state.elements = [s3]
        let e3 = TaskEngine(desktop: d3, planner: nil)
        let r3 = await e3.run(program: try PlanDSL.parse("1 adjust @AXSlider\"Vol\" to 80 tolerance 1 max 4"),
                              request: GoalRequest(app: "Fake", goal: "adjust", explicit: true))
        #expect(r3.status == .needsHelp)
        #expect(r3.summary.contains("step 1 failed"))
        let sets3 = d3.performed.filter { if case .setValue = $0 { return true }; return false }
        #expect(sets3.count <= 4)
        if case .disproven? = r3.steps.last?.effectState {
            // expected
        } else {
            Issue.record("expected .disproven effectState for stuck slider, got \(String(describing: r3.steps.last?.effectState))")
        }
    }

    // MARK: - look(need:) compact projections

    @Test func observationRendererNeedProjectionsFilterSections() {
        #expect(ObservationRenderer.parseNeed("windows") == .windows)
        #expect(ObservationRenderer.parseNeed("controls, text") == [.controls, .text])
        #expect(ObservationRenderer.parseNeed("all") == .all)
        #expect(ObservationRenderer.parseNeed("") == nil)
        #expect(ObservationRenderer.parseNeed("bogus") == nil)

        let snap = makeSnapshot(elements: [
            UIElement(ref: "e1", role: "AXButton", title: "Save",
                      frame: ScreenRect(x: 10, y: 10, width: 80, height: 24), windowRef: "w1"),
            UIElement(ref: "e2", role: "AXStaticText", title: "Hello World",
                      frame: ScreenRect(x: 10, y: 40, width: 120, height: 20), windowRef: "w1"),
        ])
        let menu = [MenuCommand(path: ["File", "Save"], enabled: true, shortcut: "cmd+s", checked: false, alternate: false)]
        let renderer = ObservationRenderer.compact()

        let winOnly = renderer.rendered(snap, menu: menu, need: .windows)
        #expect(winOnly.text.contains("window w1"))
        #expect(!winOnly.text.contains("Save"))
        #expect(!winOnly.text.contains("Hello World"))
        #expect(winOnly.refs == ["w1"])

        let controlsOnly = renderer.rendered(snap, menu: menu, need: .controls)
        #expect(controlsOnly.text.contains("Save"))
        #expect(!controlsOnly.text.contains("Hello World"))

        let textOnly = renderer.rendered(snap, menu: menu, need: .text)
        #expect(textOnly.text.contains("Hello World"))
        #expect(!textOnly.text.contains("e1"))

        let menuOnly = renderer.rendered(snap, menu: menu, need: .menu)
        #expect(menuOnly.text.contains("File"))
        #expect(!menuOnly.text.contains("Hello World"))
        #expect(!menuOnly.text.contains("window w1"))
    }

    @Test func remediationRegressionsAttentionLedgerTaintScanAndParity() async throws {
        // P1-03 / R2-47: scoped AttentionGate shares its parent's ledger across sibling children.
        let parent = AttentionGate(policy: .backgroundFirst, budget: AttentionBudget(foregroundActivations: 1))
        let childA = AttentionGate.scoped(policy: .foreground, budget: AttentionBudget(foregroundActivations: 5), parent: parent)
        let childB = AttentionGate.scoped(policy: .foreground, budget: AttentionBudget(foregroundActivations: 5), parent: parent)
        try childA.consume(.foregroundActivation, reason: "first")
        #expect(parent.usage.foregroundActivations == 1)
        #expect(throws: (any Error).self) {
            try childB.consume(.foregroundActivation, reason: "sibling exceeds parent")
        }
        #expect(childB.usage.foregroundActivations == 0)

        // R2-27: trailing-only `.app` stripping must never corrupt `com.apple.Terminal`.
        let gate = SafetyGate()
        #expect(gate.isDenied(name: "com.apple.Terminal"))
        #expect(gate.isDenied(name: "Terminal.app"))
        #expect(gate.isDenied(name: "com.apple.keychainaccess"))
        #expect(!gate.isDenied(name: "com.apple.TextEdit"))

        // R2-02: CRLF grapheme cluster and Unicode newlines are caught as tainted navigation.
        #expect(TextEntryController.containsTaintedNavigation("hello\r\nworld"))
        #expect(TextEntryController.containsTaintedNavigation("a\tb"))
        #expect(!TextEntryController.containsTaintedNavigation("plain text"))

        // R2-46: advertised inline `ensure C : S` parses cleanly.
        let parsedEnsure = try PlanDSL.parse("1 ensure exists e1 : click e1")
        #expect(parsedEnsure.steps.first?.action == .ensure)

        // P0-05: ObservationBundle under structural disclosure strips raw semanticDiff and lastFeedback.
        let bundle = ObservationBundle(
            obsSeq: 1, baselineGen: 1, intentRevision: 1,
            app: AppRef(name: "Notes", bundleId: "com.apple.Notes", pid: 42),
            goal: "summarize", semanticDiff: "TOP SECRET CONTENT",
            privacy: .structural, lastFeedback: "secret feedback"
        )
        let safe = bundle.redactedForOutbound()
        #expect(!safe.semanticDiff.contains("TOP SECRET"))
        #expect(safe.lastFeedback?.contains("secret feedback") != true)

        // P2-01: scan exceeding WaitHub.shownValueLimit still outputs valid JSON with complete=false.
        let desktop = FakeDesktop()
        desktop.reactionDelayMs = 0
        var elements: [UIElement] = [
            UIElement(ref: "e1", role: "AXTable", title: "Big", frame: ScreenRect(x: 0, y: 0, width: 400, height: 400), windowRef: "w1"),
        ]
        let longText = String(repeating: "X", count: 1_000)
        for i in 0..<30 {
            var r = UIElement(ref: "r\(i)", role: "AXRow", title: "Row\(i)-\(longText)",
                              frame: ScreenRect(x: 0, y: Double(i * 20), width: 400, height: 20),
                              parentRef: "e1", windowRef: "w1")
            r.row = i
            elements.append(r)
        }
        elements.append(UIElement(ref: "out", role: "AXTextField", title: "Out", value: "",
                                  frame: ScreenRect(x: 0, y: 420, width: 400, height: 24), windowRef: "w1"))
        desktop.state.elements = elements
        let engine = TaskEngine(desktop: desktop, planner: nil)
        let scanProg = try PlanDSL.parse("""
        1 scan @AXTable limit 50 -> {rows}
        2 set @AXTextField"Out" "{rows}"
        """)
        let scanRes = await engine.run(program: scanProg, request: GoalRequest(app: "Fake", goal: "scan", explicit: true))
        #expect(scanRes.status == .completed)
        let jsonStr = desktop.state.elements.first(where: { $0.ref == "out" })?.value ?? ""
        let parsed = try JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [String: Any]
        #expect(parsed?["complete"] as? Bool == false)
        #expect((parsed?["reason"] as? String)?.contains("budget") == true)

        // P0-09 & P2-03: caller input containing `{secret}` is not re-scanned as tainted placeholder;
        // assembled `..` inside a file panel is rejected.
        let srcStep = Step(id: 1, action: .type, text: "{user}")
        let resolvedStep = Step(id: 1, action: .type, text: "{secret}")
        let applied = try TaskEngine.applyingTainted(resolvedStep, tainted: ["secret": "LEAKED"],
                                                     inPanel: false, sourceStep: srcStep,
                                                     inputs: ["user": "{secret}"])
        #expect(applied.text == "{secret}")
        #expect(throws: (any Error).self) {
            _ = try TaskEngine.applyingTainted(Step(id: 1, action: .type, text: "{a}{b}"),
                                               tainted: ["a": ".", "b": "."], inPanel: true)
        }

        // P0-09: tainted fill value with newline is refused when setValue falls back to native typing.
        let d2 = FakeDesktop()
        d2.reactionDelayMs = 0
        d2.state.elements = [
            UIElement(ref: "src", role: "AXStaticText", title: "Src", value: "hello\nworld",
                      frame: ScreenRect(x: 0, y: 0, width: 100, height: 20), windowRef: "w1"),
            UIElement(ref: "dst", role: "AXTextField", title: "Dst", value: "",
                      frame: ScreenRect(x: 0, y: 30, width: 100, height: 20), windowRef: "w1"),
        ]
        d2.frozenValueRefs.insert("dst")
        let e2 = TaskEngine(desktop: d2, planner: nil)
        let fillProg = try PlanDSL.parse("""
        1 read @AXStaticText"Src" -> {v}
        2 fill @AXTextField"Dst" = "{v}"
        """)
        let fillRes = await e2.run(program: fillProg, request: GoalRequest(app: "Fake", goal: "fill", explicit: true))
        #expect(fillRes.status != .completed && fillRes.status != .succeeded)
        #expect(!d2.performed.contains { if case .type = $0 { return true }; return false })
        #expect(!d2.performed.contains { if case .key = $0 { return true }; return false })

        // P0-06: recording maxElements: 0 in ShownStates does not prevent entry snapshot from walking elements.
        let d3 = FakeDesktop()
        d3.reactionDelayMs = 0
        d3.state.elements = [
            UIElement(ref: "e1", role: "AXButton", title: "Delete", frame: ScreenRect(x: 10, y: 10, width: 80, height: 24), windowRef: "w1"),
        ]
        let e3 = TaskEngine(desktop: d3, planner: nil)
        e3.noteShown(Snapshot(id: 1, app: d3.app, windows: d3.state.windows, elements: [],
                              focusedRef: nil, truncated: false, durationMs: 0),
                     refs: ["w1"], options: SnapshotOptions(allWindows: true, maxElements: 0, maxDepth: 0))
        let clickRes = await e3.run(program: try PlanDSL.parse("1 press @AXButton\"Delete\""),
                                    request: GoalRequest(app: "Fake", goal: "delete", explicit: true))
        #expect(clickRes.status == .needsConfirmation)

        // P1-19 / R2-20: EffectState.infer never treats "ok", "ok (not observable: ...)", or "ok (no effect seen yet)" as .verified.
        #expect(EffectState.infer(fromOutcome: "ok (no effect seen yet)") == .uncertain)
        #expect(!EffectState.infer(fromOutcome: "ok").isVerifiedProof)
        #expect(!EffectState.infer(fromOutcome: "ok (not observable: canvas)").isVerifiedProof)
        #expect(!EffectState.uncertain.isVerifiedProof)
        #expect(EffectState.verified("proof").isVerifiedProof)

        // P2-18: DualRunShadow reports mismatch when IRAdmitter rejects a program with no legacy issues.
        let badEnsure = Program(steps: [
            Step(id: 1, action: .ensure, guardCondition: .regionChanged(nil),
                 branchSteps: [Step(id: 2, action: .wait, amount: 10)]),
        ])
        let parity = DualRunShadow.compare(badEnsure)
        #expect(!parity.matches)
    }
}
