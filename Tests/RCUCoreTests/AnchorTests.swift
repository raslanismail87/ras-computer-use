import Foundation
import Testing
@testable import RCUCore

@Suite struct AnchorTests {
    static let window = WindowInfo(ref: "w1", title: "Board", role: "AXWindow", frame: ScreenRect(x: 0, y: 30, width: 1000, height: 840),
                                   isMain: true, isFocused: true, windowId: 7)
    static let canvas = ScreenRect(x: 0, y: 70, width: 1000, height: 800)

    static func toggles(_ first: (String, String), _ second: (String, String), id: UInt64) -> Snapshot {
        snap([el("e1", "AXCheckBox", first.0, value: first.1, frame: ScreenRect(x: first.0 == "Grid" ? 10 : 50, y: 40, width: 30, height: 30)),
              el("e2", "AXCheckBox", second.0, value: second.1, frame: ScreenRect(x: second.0 == "Grid" ? 10 : 50, y: 40, width: 30, height: 30))],
             id: id, windows: [window])
    }

    @Test func aCheckFollowsItsElementWhenTheUIRenumbers() throws {
        let planned = Self.toggles(("Grid", "0"), ("Snap", "0"), id: 1)
        let p = TaskEngine.anchored(Program(steps: [], doneWhen: .valueEquals(Target(ref: "e1"), "1")), in: planned)
        let done = try #require(p.doneWhen)
        // The list re-rendered in another order: e1 is now Snap, which shows the wanted value but is not the checked element.
        #expect(!WaitHub.evaluateElements(done, Self.toggles(("Snap", "1"), ("Grid", "0"), id: 2)))
        #expect(WaitHub.evaluateElements(done, Self.toggles(("Snap", "0"), ("Grid", "1"), id: 3)))
        #expect(done == .valueEquals(Target(ref: "e1"), "1"), "anchors do not change what a check is")
    }

    @Test func tiedDuplicatesInAnUnchangedUIKeepTheirRef() throws {
        let s = snap([el("e1", "AXImage", frame: Self.canvas), el("e2", "AXImage", frame: Self.canvas)], id: 1, windows: [Self.window])
        let p = TaskEngine.anchored(Program(steps: [], doneWhen: .exists(Target(ref: "e2"))), in: s)
        var same = s
        same.id = 2
        #expect(WaitHub.evaluateElements(try #require(p.doneWhen), same))
    }

    @Test func aRenamedControlIsFoundInPlace() throws {
        let before = snap([el("e1", "AXButton", "Play", frame: ScreenRect(x: 10, y: 40, width: 30, height: 30))], id: 1, windows: [Self.window])
        let p = TaskEngine.anchored(Program(steps: [], doneWhen: .exists(Target(ref: "e1"))), in: before)
        let after = snap([el("e1", "AXButton", "Pause", frame: ScreenRect(x: 10, y: 40, width: 30, height: 30))], id: 2, windows: [Self.window])
        #expect(WaitHub.evaluateElements(try #require(p.doneWhen), after))
        let moved = snap([el("e1", "AXButton", "Pause", frame: ScreenRect(x: 300, y: 40, width: 30, height: 30))], id: 3, windows: [Self.window])
        #expect(!WaitHub.evaluateElements(try #require(p.doneWhen), moved))
    }

    static func planned() -> Snapshot {
        snap([el("e40", "AXImage", frame: canvas),
              el("e46", "AXGroup", "Shapes", frame: ScreenRect(x: 400, y: 80, width: 300, height: 40)),
              el("e47", "AXCheckBox", "Rectangle", frame: ScreenRect(x: 420, y: 85, width: 30, height: 30))], id: 1, windows: [window])
    }

    /// After the first click the page re-renders: a hint appears first and the canvas becomes two nested images.
    static func rerendered(_ elements: inout [UIElement]) {
        elements = [el("e40", "AXGroup", "Hint", frame: ScreenRect(x: 800, y: 800, width: 100, height: 30)),
                    el("e41", "AXImage", frame: canvas), el("e42", "AXImage", frame: canvas),
                    el("e46", "AXGroup", "Shapes", frame: ScreenRect(x: 400, y: 80, width: 300, height: 40)),
                    el("e47", "AXCheckBox", "Rectangle", frame: ScreenRect(x: 420, y: 85, width: 30, height: 30))]
        elements[2].parentRef = "e41"
    }

    @Test func aCanvasPointFollowsItsContainerAcrossSnapshots() throws {
        var s = Self.planned()
        Self.rerendered(&s.elements)
        s.id = 2
        let t = Target(ref: "e40", relative: ScreenPoint(x: 0.25, y: 0.5))
        let r = try Resolver.relative(Resolver.rebound(t, in: s, planning: Self.planned()), in: s)
        #expect(r.point == ScreenPoint(x: 250, y: 470))
        var gone = s
        gone.elements.removeAll { $0.role == "AXImage" }
        #expect(throws: ResolveError.self) { try Resolver.rebound(t, in: gone, planning: Self.planned()) }
    }

    @Test func aWindowPointFollowsItsWindowWhenADialogTakesItsRef() throws {
        var s = Self.planned()
        s.id = 2
        s.windows = [WindowInfo(ref: "w1", title: "", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 400, y: 300, width: 400, height: 300),
                                isFocused: true, windowId: 9),
                     WindowInfo(ref: "w2", title: "Board", role: "AXWindow", frame: Self.window.frame, isMain: true, windowId: 7)]
        let t = try Resolver.rebound(Target(ref: "w1", relative: ScreenPoint(x: 0.1, y: 0.5)), in: s, planning: Self.planned())
        #expect(t.ref == "w2")
    }

    @Test func aStepAfterAnUnreadableToggleContinuesOnTheRerenderedCanvas() async {
        let d = FakeDesktop()
        let s = Self.planned()
        d.mutate { $0.windows = s.windows; $0.elements = s.elements }
        d.react = { action, state in
            guard case .click = action, state.elements.first?.role == "AXImage" else { return nil }
            Self.rerendered(&state.elements)
            return .layoutChanged
        }
        let program = Program(steps: [
            Step(id: 1, action: .click, target: Target(ref: "e47"), expect: .valueEquals(Target(ref: "e47"), "1")),
            Step(id: 2, action: .drag, target: Target(ref: "e40", relative: ScreenPoint(x: 0.3, y: 0.3)),
                 to: Target(ref: "e40", relative: ScreenPoint(x: 0.6, y: 0.6))),
        ])
        _ = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "draw"))
        guard case .drag(let pts, _, _, _)? = d.performed.first(where: { if case .drag = $0 { return true }; return false }) else {
            Issue.record("the drag never ran"); return
        }
        #expect(pts.first == ScreenPoint(x: 300, y: 310) && pts.last == ScreenPoint(x: 600, y: 550))
    }

    static func drawing(canvasRef: String) -> FakeDesktop {
        let d = FakeDesktop()
        var elements = Self.planned().elements
        if canvasRef != "e40" {
            Self.rerendered(&elements)
            elements.removeAll { $0.ref == "e42" }
        }
        d.mutate { $0.windows = [Self.window]; $0.elements = elements }
        d.react = { action, state in
            guard case .key(let k) = action, k.description.contains("s") else { return nil }
            state.write(NSTemporaryDirectory() + "rcu-anchor-stroke.png")
            return .valueChanged
        }
        return d
    }

    @Test func aRememberedStrokeFindsItsCanvasByFingerprintNotByItsOldRef() async throws {
        let dir = tempDir()
        let path = NSTemporaryDirectory() + "rcu-anchor-stroke.png"
        try? FileManager.default.removeItem(atPath: path)
        let program = Program(template: "Drag across the canvas and save it to {path}", params: ["path": path], steps: [
            Step(id: 1, action: .drag, target: Target(ref: "e40", relative: ScreenPoint(x: 0.3, y: 0.3)),
                 to: Target(ref: "e40", relative: ScreenPoint(x: 0.6, y: 0.6))),
            Step(id: 2, action: .key, text: "cmd+s", expect: .fileExists("{path}")),
        ], doneWhen: .fileExists("{path}"))
        let first = await TaskEngine(desktop: Self.drawing(canvasRef: "e40"), planner: FakePlanner([.success(program)]), memory: SkillMemory(directory: dir))
            .run(GoalRequest(app: "Fake", goal: "Drag across the canvas and save it to \(path)"))
        #expect(first.status == .succeeded, "\(first.compactText)")

        // The same view another day: a hint came first, so e40 is the hint and the canvas is e41.
        let d = Self.drawing(canvasRef: "e41")
        let planner = FakePlanner([])
        let second = await TaskEngine(desktop: d, planner: planner, memory: SkillMemory(directory: dir))
            .run(GoalRequest(app: "Fake", goal: "Drag across the canvas and save it to \(path)"))
        #expect(second.skill?.replayed == true && planner.calls == 0, "\(second.compactText)")
        guard case .drag(let pts, _, _, _)? = d.performed.first(where: { if case .drag = $0 { return true }; return false }) else {
            Issue.record("the replay drew nothing"); return
        }
        #expect(pts.first == ScreenPoint(x: 300, y: 310) && pts.last == ScreenPoint(x: 600, y: 550))
    }

    @Test func aReplayWaitsForThePanelItsNextStepNeeds() async throws {
        let path = NSTemporaryDirectory() + "rcu-replay-\(UUID().uuidString).csv"
        let button = el("e1", "AXButton", "Export", frame: ScreenRect(x: 10, y: 40, width: 80, height: 24))
        let field = el("e2", "AXTextField", "Name", id: "saveName", frame: ScreenRect(x: 200, y: 200, width: 200, height: 24))
        let save = el("e3", "AXButton", "Save", frame: ScreenRect(x: 420, y: 200, width: 60, height: 24))
        let recorded = snap([button, field, save], windows: [Self.window])
        // The step that opened the panel had a wrong expectation when it was learned, so it was dropped.
        let program = Program(template: "Export the report to {path}", steps: [
            Step(id: 1, action: .press, target: Target(ref: "e1")),
            Step(id: 2, action: .set, target: Target(ref: "e2"), text: "{path}"),
            Step(id: 3, action: .press, target: Target(ref: "e3"), expect: .fileExists("{path}")),
        ], doneWhen: .fileExists("{path}"))
        var skill = Skill(id: "export", app: "com.example.fake", appVersion: "1.0", language: TaskEngine.language, template: "Export the report to {path}",
                          program: program, fingerprints: [1: Resolver.fingerprint(of: button, in: recorded), 2: Resolver.fingerprint(of: field, in: recorded),
                                                           3: Resolver.fingerprint(of: save, in: recorded)],
                          uses: 1, successes: 1, created: Date(), lastUsed: Date())
        skill.version = SkillMemory.currentVersion
        let dir = tempDir()
        SkillMemory(directory: dir).save(skill)

        let d = FakeDesktop()
        d.reactionDelayMs = 400
        d.mutate { $0.windows = [Self.window]; $0.elements = [button] }
        d.react = { action, state in
            guard case .press(let h) = action else { return nil }
            if h.ref == state.elements.first(where: { $0.title == "Export" })?.ref, state.elements.count == 1 {
                state.elements += [field, save]
                return .windowCreated
            }
            if h.ref == state.elements.first(where: { $0.title == "Save" })?.ref, let name = state.elements.first(where: { $0.title == "Name" })?.value {
                state.write(name)
                return .valueChanged
            }
            return nil
        }
        let planner = FakePlanner([])
        let r = await TaskEngine(desktop: d, planner: planner, memory: SkillMemory(directory: dir))
            .run(GoalRequest(app: "Fake", goal: "Export the report to \(path)"))
        #expect(r.status == .succeeded && r.skill?.replayed == true && planner.calls == 0, "\(r.compactText)")
    }

    @Test func stepsReplayedBeforeAGuardFailedKeepTheirIdentityInTheNewSkill() async throws {
        let path = NSTemporaryDirectory() + "rcu-relearn-\(UUID().uuidString).csv"
        let button = el("e1", "AXButton", "Export", frame: ScreenRect(x: 10, y: 40, width: 80, height: 24))
        let field = el("e2", "AXTextField", "Name", id: "saveName", frame: ScreenRect(x: 200, y: 200, width: 200, height: 24))
        let save = el("e3", "AXButton", "Save", frame: ScreenRect(x: 420, y: 200, width: 60, height: 24))
        let gone = el("e9", "AXButton", "Old Save", frame: ScreenRect(x: 600, y: 600, width: 60, height: 24))
        let recorded = snap([button, field, save, gone], windows: [Self.window])
        var skill = Skill(id: "export", app: "com.example.fake", appVersion: "1.0", language: TaskEngine.language, template: "Export the report to {path}",
                          program: Program(template: "Export the report to {path}", steps: [
                              Step(id: 1, action: .press, target: Target(ref: "e1"), expect: .exists(Target(ref: "e2"))),
                              Step(id: 2, action: .press, target: Target(ref: "e9"), expect: .fileExists("{path}")),
                          ], doneWhen: .fileExists("{path}")),
                          fingerprints: [1: Resolver.fingerprint(of: button, in: recorded), 2: Resolver.fingerprint(of: gone, in: recorded)],
                          uses: 1, successes: 1, created: Date(), lastUsed: Date())
        skill.version = SkillMemory.currentVersion
        let dir = tempDir()
        SkillMemory(directory: dir).save(skill)

        let d = FakeDesktop()
        d.mutate { $0.windows = [Self.window]; $0.elements = [button] }
        d.react = { action, state in
            if case .press(let h) = action, h.ref == "e1", state.elements.count == 1 { state.elements += [field, save]; return .windowCreated }
            if case .press(let h) = action, h.ref == "e3", let name = state.elements.first(where: { $0.ref == "e2" })?.value { state.write(name); return .valueChanged }
            return nil
        }
        let finish = Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e2"), text: path),
                                     Step(id: 2, action: .press, target: Target(ref: "e3"), expect: .fileExists(path))], doneWhen: .fileExists(path))
        let memory = SkillMemory(directory: dir)
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(finish)]), memory: memory)
            .run(GoalRequest(app: "Fake", goal: "Export the report to \(path)"))
        #expect(r.status == .succeeded && r.skill?.learned == true, "\(r.compactText)")
        let learned = try #require(memory.list(app: "com.example.fake").first { $0.id != "export" })
        #expect(learned.program.steps.first?.target?.ref == "e1")
        #expect(learned.fingerprints[1]?.names.contains("Export") == true, "the replayed first step is remembered by its element")
    }

    @Test func anEnglishLabelFindsALocalizedPanelFieldByItsIdentifier() {
        #expect(Resolver.identifierWords("saveAsNameTextField") == "save as name text field")
        #expect(Resolver.identifierWords("OKButton") == "ok button")
        #expect(Resolver.identifierWords("_NS:8") == nil && Resolver.identifierWords("where") == nil)
        let s = snap([el("e1", "AXTextField", "Tag-Editor", frame: ScreenRect(x: 795, y: 475, width: 232, height: 27)),
                      el("e2", "AXTextField", "Sichern unter:", id: "saveAsNameTextField", frame: ScreenRect(x: 795, y: 439, width: 232, height: 26))])
        let guessed = Resolver.candidates(for: Target(role: "AXTextField", label: "Speichern unter|Save As"), in: s)
        #expect(guessed.map(\.element.ref) == ["e2"])
        #expect(Resolver.candidates(for: Target(role: "AXButton", label: "Speichern|Save"), in: s).isEmpty,
                "a Save button is not the panel's name field")
        // A shown name still beats an identifier.
        let shown = snap([el("e1", "AXButton", "Save As", frame: ScreenRect(x: 10, y: 10, width: 80, height: 24)),
                          el("e2", "AXButton", "Sichern", id: "saveAsButton", frame: ScreenRect(x: 100, y: 10, width: 80, height: 24))])
        #expect(Resolver.candidates(for: Target(role: "AXButton", label: "Save As"), in: shown).first?.element.ref == "e1")
    }
}
