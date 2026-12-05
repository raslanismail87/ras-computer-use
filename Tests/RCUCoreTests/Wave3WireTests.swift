import Foundation
import Testing
@testable import RCUCore

private final class StubHealer: CandidateHealer, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(query: String, roleHint: String?, candidates: [HealCandidate])] = []
    private let pick: @Sendable (String, String?, [HealCandidate]) -> HealResult?

    init(pick: @escaping @Sendable (String, String?, [HealCandidate]) -> HealResult?) {
        self.pick = pick
    }

    var calls: [(query: String, roleHint: String?, candidates: [HealCandidate])] {
        lock.withLock { _calls }
    }

    func pickCandidate(query: String, roleHint: String?, candidates: [HealCandidate], deadlineMs: Int) async -> HealResult? {
        lock.withLock { _calls.append((query, roleHint, candidates)) }
        return pick(query, roleHint, candidates)
    }
}

@Suite(.serialized) struct Wave3WireTests {

    // MARK: - Bet 3: PlanDSL `$ref` Stroke Bank Wiring

    @Test func planDSLAcceptsStrokeBankTokensAndRejectsSeedsInDraw() throws {
        let p = try PlanDSL.parse("""
        1 draw canvas $ref1:ink
        2 draw canvas $ref1:ink[0..15] fit=stretch pressure=0.6
        3 draw w1 $ref2:layer_1
        """)
        #expect(p.steps.count == 3)
        #expect(p.steps[0].action == .draw && p.steps[0].text == "$ref1:ink")
        #expect(p.steps[1].text == "$ref1:ink[0..15]" && p.steps[1].options?["fit"] == "stretch")
        #expect(p.steps[2].text == "$ref2:layer_1")

        // Round-trip serialization preserves `$ref` syntax.
        let serialized = PlanDSL.serialize(p)
        let reparsed = try PlanDSL.parse(serialized)
        #expect(reparsed.steps.map(\.text) == p.steps.map(\.text))

        // Seed tokens and malformed tokens are refused at parse time.
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("1 draw canvas $ref1:layer_1:seeds")
        }
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("1 draw canvas $bad_token")
        }
    }

    @Test func stepExecutorResolvesStrokeBankIntoClampedScreenStrokes() async throws {
        StrokeBank.shared.removeAll()
        defer { StrokeBank.shared.removeAll() }

        let stroke = DecomposedStroke(
            points: [ScreenPoint(x: 0.1, y: 0.2), ScreenPoint(x: 0.9, y: 0.8)],
            pressures: [0.4, 0.9],
            svgPath: "M 100 200 C 367 400 633 600 900 800",
            closed: false
        )
        let ref = DecomposedReference(
            id: "",
            width: 400,
            height: 400,
            mode: "lineart",
            inkStrokes: [stroke],
            layers: []
        )
        let id = StrokeBank.shared.store(ref)

        let desktop = FakeDesktop()
        desktop.state.windows = [
            WindowInfo(ref: "w1", title: "Canvas", role: "AXWindow",
                       frame: ScreenRect(x: 100, y: 50, width: 400, height: 400),
                       isMain: true, isFocused: true, windowId: 77)
        ]

        let engine = TaskEngine(desktop: desktop, planner: nil)
        let program = try PlanDSL.parse("1 draw w1 $\(id):ink")
        let result = await engine.run(program: program, request: GoalRequest(app: desktop.app.name, goal: "act", explicit: true))

        #expect(result.status == .completed)
        let drawn = desktop.performed.compactMap { act -> [Stroke]? in
            if case .draw(let strokes, _, _) = act { return strokes }
            return nil
        }.first
        let strokes = try #require(drawn)
        #expect(strokes.count == 1)
        #expect(strokes[0].points.count == 2)
        #expect(strokes[0].pressures == [0.4, 0.9])
        // Every point must lie strictly inside window frame (100..500, 50..450).
        for pt in strokes[0].points {
            #expect(pt.x >= 100 && pt.x <= 500)
            #expect(pt.y >= 50 && pt.y <= 450)
        }
    }

    // MARK: - Bet 4: Opt-In `act(heal: "safe")` Selector Healing

    @Test func safeHealRecoversNotFoundOnceAndLogsAuditWhileDefaultOffNeverHeals() async throws {
        let win = WindowInfo(ref: "w1", title: "Doc", role: "AXWindow",
                             frame: ScreenRect(x: 0, y: 0, width: 600, height: 400),
                             isMain: true, isFocused: true, windowId: 88)
        let safeBtn = UIElement(ref: "e1", role: "AXButton", title: "Apply Filter",
                                frame: ScreenRect(x: 20, y: 20, width: 100, height: 30),
                                enabled: true, actions: ["AXPress"], windowRef: "w1")
        let dangerBtn = UIElement(ref: "e2", role: "AXButton", title: "Delete All",
                                  frame: ScreenRect(x: 140, y: 20, width: 100, height: 30),
                                  enabled: true, actions: ["AXPress"], windowRef: "w1")

        // 1. Default heal == .off: healer is NEVER invoked.
        let desktopOff = FakeDesktop()
        desktopOff.state.windows = [win]
        desktopOff.state.elements = [safeBtn, dangerBtn]
        let healerOff = StubHealer { _, _, cands in
            HealResult(candidateIndex: 0, originalQuery: "Filters", resolvedRef: cands[0].ref, resolvedLabel: cands[0].label, confidence: 0.95, reason: "match")
        }
        let engineOff = TaskEngine(desktop: desktopOff, planner: nil, healer: healerOff)
        let prog = try PlanDSL.parse(#"1 press @AXButton"Filters""#)
        let resOff = await engineOff.run(program: prog, request: GoalRequest(app: desktopOff.app.name, goal: "act", explicit: true, heal: .off))
        #expect(resOff.status == .needsHelp)
        #expect(healerOff.calls.isEmpty, "heal: .off must never invoke CandidateHealer")

        // 2. Opt-in heal == .safe: healer sees ONLY safeBtn (dangerBtn stripped), heals once, logs "healed: ...".
        let desktopSafe = FakeDesktop()
        desktopSafe.state.windows = [win]
        desktopSafe.state.elements = [safeBtn, dangerBtn]
        let healerSafe = StubHealer { query, _, cands in
            guard let idx = cands.firstIndex(where: { $0.label == "Apply Filter" }) else { return nil }
            return HealResult(candidateIndex: idx, originalQuery: query, resolvedRef: cands[idx].ref, resolvedLabel: cands[idx].label, confidence: 0.92, reason: "renamed button")
        }
        let engineSafe = TaskEngine(desktop: desktopSafe, planner: nil, healer: healerSafe)
        let resSafe = await engineSafe.run(program: prog, request: GoalRequest(app: desktopSafe.app.name, goal: "act", explicit: true, heal: .safe))
        #expect(resSafe.status == .completed)
        #expect(healerSafe.calls.count == 1)
        let offeredLabels = healerSafe.calls[0].candidates.map(\.label)
        #expect(offeredLabels.contains("Apply Filter"))
        #expect(!offeredLabels.contains("Delete All"), "destructive controls must be stripped before healer sees them")
        #expect(resSafe.steps.first?.resolvedVia == "healed")
        #expect(resSafe.steps.first?.outcome.contains("healed:") == true)
    }

    // MARK: - Bet 5: `export def` Parsing & Verified-Only `AppAtlas` Promotion

    @Test func exportDefCapturesMacrosAndPromotesOnlyOnVerifiedSucceededRuns() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rcu-wave3-wire-atlas-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let atlas = AppAtlas(directory: tmpDir.path)

        let programText = """
        export def pick_tool(name)
        press @AXButton"{name}"
        end
        use pick_tool("Brush")
        """
        let unverifiedProg = try PlanDSL.parse(programText)
        #expect(unverifiedProg.steps.count == 1)
        #expect(unverifiedProg.exportedMacros.count == 1)
        #expect(unverifiedProg.exportedMacros[0].name == "pick_tool")
        #expect(unverifiedProg.exportedMacros[0].params == ["name"])

        let win = WindowInfo(ref: "w1", title: "Canvas", role: "AXWindow",
                             frame: ScreenRect(x: 0, y: 0, width: 600, height: 400),
                             isMain: true, isFocused: true, windowId: 99)
        let brush = UIElement(ref: "e1", role: "AXButton", title: "Brush",
                              frame: ScreenRect(x: 10, y: 10, width: 60, height: 30),
                              enabled: true, actions: ["AXPress"], windowRef: "w1")
        let label = UIElement(ref: "e2", role: "AXStaticText", title: "Status", value: "Brush active",
                              frame: ScreenRect(x: 100, y: 10, width: 120, height: 30),
                              enabled: true, actions: [], windowRef: "w1")

        // 1. Unverified (`completed`, no `done:`) -> MUST NOT promote to AppAtlas!
        let desktop1 = FakeDesktop()
        desktop1.state.windows = [win]
        desktop1.state.elements = [brush, label]
        let engine1 = TaskEngine(desktop: desktop1, planner: nil, atlas: atlas)
        let res1 = await engine1.run(program: unverifiedProg, request: GoalRequest(app: desktop1.app.name, goal: "act", explicit: true))
        #expect(res1.status == .completed)
        #expect(atlas.macros(for: desktop1.app.bundleId!).isEmpty, "unverified runs must never promote export def macros")

        // 2. Verified (`succeeded` with real `done:`) -> promotes into AppAtlas & appears in `advertise(...)`!
        let verifiedProg = try PlanDSL.parse(programText + "\ndone: value e2 \"Brush active\"")
        let desktop2 = FakeDesktop()
        desktop2.state.windows = [win]
        desktop2.state.elements = [brush, label]
        let engine2 = TaskEngine(desktop: desktop2, planner: nil, atlas: atlas)
        let res2 = await engine2.run(program: verifiedProg, request: GoalRequest(app: desktop2.app.name, goal: "act", explicit: true))
        #expect(res2.status == .succeeded)
        let stored = atlas.macros(for: desktop2.app.bundleId!)
        #expect(stored.contains { $0.name == "pick_tool" && $0.params == ["name"] })
        let hint = try #require(atlas.advertise(for: desktop2.app.bundleId!))
        #expect(hint.contains("pick_tool(name)"))
    }
}
