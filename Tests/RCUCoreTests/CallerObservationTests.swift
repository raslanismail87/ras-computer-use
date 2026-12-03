import Foundation
import Testing
@testable import RCUCore

/// A caller's program reports what the app shows after it, and its refs name what the caller was last shown.
@Suite struct ShownRefTests {
    static let app = AppRef(name: "Fake", bundleId: "com.example.fake", pid: 1)

    @Test func aRefNoObservationShowedIsRefused() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "One"), el("e2", "AXButton", "Two")] }
        let engine = TaskEngine(desktop: d, planner: nil)
        let snap = try! await d.snapshot(d.app, options: SnapshotOptions())
        // The caller was shown one line of the app (a search): the other ref is not its to use.
        engine.noteShown(snap, refs: ["w1", "e1"])
        let request = GoalRequest(app: "Fake", goal: "act", explicit: true, after: .changes, refsNeedObservation: true)
        let unseen = await engine.run(program: Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e2"))]), request: request)
        #expect(unseen.status == .needsHelp && unseen.summary.contains("no observation of Fake in this session has shown you"), "\(unseen.summary)")
        #expect(d.performed.isEmpty, "nothing is pressed on trust")
        // The refusal shows the app, and what it shows is the caller's from then on.
        #expect(unseen.observation?.contains("e2 AXButton \"Two\"") == true, "\(unseen.observation ?? "")")
        let seen = await engine.run(program: Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e2"))]), request: request)
        #expect(seen.status == .completed, "\(seen.summary)")
    }

    @Test func whatWasShownOutlivesTheEngineThatShowedIt() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "One")] }
        let shown = TaskEngine.ShownStates()
        let first = TaskEngine(desktop: d, planner: nil, shown: shown)
        first.noteLooked(try! await d.snapshot(d.app, options: SnapshotOptions()))
        // A server replaces its engine once a model key is there.
        let second = TaskEngine(desktop: d, planner: nil, shown: shown)
        #expect(second.lastShown(d.app) != nil)
        let r = await second.run(program: Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"))]),
                                 request: GoalRequest(app: "Fake", goal: "act", explicit: true, after: .changes, refsNeedObservation: true))
        #expect(r.status == .completed, "\(r.summary)")
    }

    @Test func anAppThatDidNotAnswerShowedNothing() async {
        let d = FakeDesktop()
        let engine = TaskEngine(desktop: d, planner: nil)
        engine.noteShown(Snapshot(id: 1, app: d.app, windows: [], elements: [], focusedRef: nil, truncated: true, unanswered: true, durationMs: 1), refs: [])
        #expect(engine.lastShown(d.app) == nil)
    }

    @Test func theAppIsReadAgainAsItWasShown() async {
        let d = FakeDesktop()
        let main = WindowInfo(ref: "w1", title: "A", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true, isFocused: true, windowId: 1)
        let other = WindowInfo(ref: "w2", title: "B", role: "AXWindow", subrole: "AXStandardWindow", frame: ScreenRect(x: 900, y: 0, width: 400, height: 300), windowId: 2)
        d.mutate {
            $0.windows = [main, other]
            $0.elements = [el("e1", "AXButton", "One"), el("e2", "AXButton", "Two", window: "w2")]
        }
        let engine = TaskEngine(desktop: d, planner: nil)
        // A look at the focused window alone: the other window was there all along and is no news afterwards.
        let options = SnapshotOptions(allWindows: false)
        engine.noteLooked(try! await d.snapshot(d.app, options: options), options: options)
        let r = await engine.run(program: Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"))]),
                                 request: GoalRequest(app: "Fake", goal: "act", explicit: true, after: .changes, refsNeedObservation: true))
        #expect(r.observation?.contains("w2") == false && r.observation?.contains("no change in what the app shows") == true, "\(r.observation ?? "")")
    }
}

@Suite struct CallerObservationTests {
    static func counter(_ d: FakeDesktop) {
        d.mutate { $0.elements = [el("e1", "AXButton", "Add"), el("e2", "AXButton", "Reset"), el("e3", "AXStaticText", "Total", value: "1")] }
        d.react = { action, state in
            guard case .press(let h) = action, let i = state.elements.firstIndex(where: { $0.role == "AXStaticText" }) else { return nil }
            let pressed = state.elements.first { $0.ref == h.ref }?.title
            state.elements[i].value = pressed == "Reset" ? "0" : String((Int(state.elements[i].value ?? "") ?? 0) + 1)
            return .valueChanged
        }
    }

    static func press(_ ref: String, after: AfterObservation = .changes, needsObservation: Bool = false) -> (Program, GoalRequest) {
        (Program(steps: [Step(id: 1, action: .press, target: Target(ref: ref))]),
         GoalRequest(app: "Fake", goal: "act", explicit: true, after: after, refsNeedObservation: needsObservation))
    }

    static func pressed(_ d: FakeDesktop) -> [String] {
        d.performed.compactMap { if case .press(let h) = $0 { return h.ref }; return nil }
    }

    @Test func theResultTellsWhatChangedSinceTheCallerLastLooked() async throws {
        let d = FakeDesktop()
        Self.counter(d)
        let engine = TaskEngine(desktop: d, planner: nil)
        engine.noteLooked(try await d.snapshot(d.app, options: SnapshotOptions()))
        let (program, request) = Self.press("e1")
        let r = await engine.run(program: program, request: request)
        #expect(r.status == .completed && r.reportsAfter == true, "\(r.compactText)")
        #expect(r.observation == "changes since your last observation of Fake:\n~ e3 AXStaticText \"Total\" value=\"2\" (was value=\"1\")", "\(r.observation ?? "")")
        // What was reported is what the caller has seen: the next run compares with it.
        #expect(engine.lastShown(d.app)?.element("e3")?.value == "2")
        let again = await engine.run(program: program, request: request)
        #expect(again.observation?.hasSuffix("~ e3 AXStaticText \"Total\" value=\"3\" (was value=\"2\")") == true, "\(again.observation ?? "")")
        #expect(again.timing.totalMs >= again.timing.observeMs + again.timing.waitMs)
    }

    @Test func aCallerThatHasSeenNothingIsShownTheWholeApp() async {
        let d = FakeDesktop()
        Self.counter(d)
        let engine = TaskEngine(desktop: d, planner: nil)
        let (program, request) = Self.press("e1")
        let r = await engine.run(program: program, request: request)
        #expect(r.observation?.hasPrefix("app: Fake") == true && r.observation?.contains("e3 AXStaticText \"Total\" value=\"2\"") == true, "\(r.observation ?? "")")
        #expect(engine.lastShown(d.app) != nil)
    }

    @Test func theWholeObservationIsGivenWhenAskedFor() async throws {
        let d = FakeDesktop()
        Self.counter(d)
        let engine = TaskEngine(desktop: d, planner: nil)
        engine.noteLooked(try await d.snapshot(d.app, options: SnapshotOptions()))
        let (program, request) = Self.press("e1", after: .full)
        let r = await engine.run(program: program, request: request)
        #expect(r.observation?.hasPrefix("app: Fake") == true && r.observation?.contains("e1 AXButton \"Add\"") == true, "\(r.observation ?? "")")
    }

    @Test func aRunThatReportsNothingLeavesWhatTheCallerHasSeen() async throws {
        let d = FakeDesktop()
        Self.counter(d)
        let engine = TaskEngine(desktop: d, planner: nil)
        let seen = try await d.snapshot(d.app, options: SnapshotOptions())
        engine.noteLooked(seen)
        let (program, request) = Self.press("e1", after: .none)
        let r = await engine.run(program: program, request: request)
        #expect(r.status == .completed && r.observation == nil && r.reportsAfter == nil)
        #expect(engine.lastShown(d.app)?.id == seen.id)
    }

    @Test func aFailedStepIsReportedWithWhatTheAppShowsThen() async throws {
        let d = FakeDesktop()
        Self.counter(d)
        let engine = TaskEngine(desktop: d, planner: nil)
        engine.noteLooked(try await d.snapshot(d.app, options: SnapshotOptions()))
        let program = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1")), Step(id: 2, action: .press, target: Target(ref: "e77"))])
        let r = await engine.run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true, after: .changes))
        #expect(r.status == .needsHelp && r.summary.contains("step 2 failed"), "\(r.compactText)")
        #expect(r.observation?.contains("~ e3 AXStaticText \"Total\" value=\"2\"") == true, "\(r.observation ?? "")")
    }

    /// The app numbers its elements anew between the caller's look and its program: the ref the caller wrote names
    /// what it named when the caller saw it.
    @Test func aRefNamesWhatItNamedWhenTheCallerSawIt() async throws {
        let d = FakeDesktop()
        Self.counter(d)
        let engine = TaskEngine(desktop: d, planner: nil)
        engine.noteLooked(try await d.snapshot(d.app, options: SnapshotOptions()))
        d.mutate { state in
            // "Reset" now carries e1 and "Add" e2, each where it was.
            state.elements[0].ref = "e2"
            state.elements[1].ref = "e1"
        }
        let (program, request) = Self.press("e1")
        let r = await engine.run(program: program, request: request)
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(Self.pressed(d) == ["e2"], "the element that is Add now, not what carries Add's old ref")
    }

    @Test func aTableIsStillThatTableWhenItsNameCountsOtherRowsNow() async throws {
        // A table's name can count what it holds, and its size follows: under its ref it stays the table the caller saw.
        let d = FakeDesktop()
        var table = el("e1", "AXTable", "Table 1, 22 rows, 7 columns", frame: ScreenRect(x: 40, y: 80, width: 860, height: 590))
        table.childCount = 1
        var cell = el("e2", "AXStaticText", nil, value: "Figs", frame: ScreenRect(x: 44, y: 120, width: 120, height: 20))
        cell.parentRef = "e1"
        let trim = el("e3", "AXButton", "Trim", frame: ScreenRect(x: 40, y: 20, width: 80, height: 24))
        d.mutate { $0.elements = [table, cell, trim] }
        d.react = { action, state in
            guard case .press(let h) = action, h.ref == "e3" else { return nil }
            state.elements[0].title = "Table 1, 5 rows, 3 columns"
            state.elements[0].frame = ScreenRect(x: 40, y: 80, width: 370, height: 165)
            return .valueChanged
        }
        let engine = TaskEngine(desktop: d, planner: nil)
        engine.noteLooked(try await d.snapshot(d.app, options: SnapshotOptions()))
        let program = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e3"))], doneWhen: .contains(Target(ref: "e1"), "Figs"))
        let r = await engine.run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true, after: .changes, refsNeedObservation: true))
        #expect(r.status == .succeeded, "\(r.compactText)")
        #expect(r.observation?.contains("~ e1 AXTable \"Table 1, 5 rows, 3 columns\"") == true, "\(r.observation ?? "")")
        // A row is a view the app reuses: one that shows another name under the same ref is not the row that was seen.
        let then = Snapshot(id: 1, app: d.app, windows: [], elements: [el("e9", "AXRow", "a.txt")], focusedRef: nil, truncated: false, durationMs: 1)
        let now = Snapshot(id: 2, app: d.app, windows: [], elements: [el("e9", "AXRow", "k.txt")], focusedRef: nil, truncated: false, durationMs: 1)
        #expect(Resolver.locate(.element(Resolver.fingerprint(of: then.elements[0], in: then)), ref: "e9", in: now) == nil)
    }

    @Test func aRefWhoseElementIsGoneIsNotGivenToWhatCarriesItNow() async throws {
        let d = FakeDesktop()
        Self.counter(d)
        let engine = TaskEngine(desktop: d, planner: nil)
        engine.noteLooked(try await d.snapshot(d.app, options: SnapshotOptions()))
        d.mutate { state in
            state.elements[0] = el("e1", "AXButton", "Delete all", frame: ScreenRect(x: 400, y: 300, width: 90, height: 24))
        }
        let (program, request) = Self.press("e1")
        let r = await engine.run(program: program, request: request)
        #expect(r.status == .needsHelp && r.summary.contains("no element matches e1"), "\(r.compactText)")
        #expect(Self.pressed(d).isEmpty)
    }

    @Test func aRefFromNoObservationOfThisEngineIsRefused() async {
        let d = FakeDesktop()
        Self.counter(d)
        let engine = TaskEngine(desktop: d, planner: nil)
        let (program, request) = Self.press("e1", needsObservation: true)
        let r = await engine.run(program: program, request: request)
        #expect(r.status == .needsHelp && r.summary.contains("the program names e1") && r.summary.contains("has not been looked at"), "\(r.summary)")
        #expect(d.performed.isEmpty)
        // The refusal shows the app, so the refs it lists can be used at once.
        #expect(r.observation?.hasPrefix("app: Fake") == true)
        let second = await engine.run(program: program, request: request)
        #expect(second.status == .completed && Self.pressed(d) == ["e1"], "\(second.compactText)")
    }

    @Test func aTargetNamedByRoleAndLabelNeedsNoObservation() async {
        let d = FakeDesktop()
        Self.counter(d)
        let program = Program(steps: [Step(id: 1, action: .press, target: Target(role: "AXButton", label: "Add"))])
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true, after: .changes, refsNeedObservation: true))
        #expect(r.status == .completed && Self.pressed(d) == ["e1"], "\(r.compactText)")
    }

    @Test func theRefsAProgramNamesAreFoundWhereverTheyStand() {
        let program = Program(steps: [Step(id: 1, action: .click, target: Target(ref: "e4")),
                                      Step(id: 2, action: .drag, target: Target(ref: "e5", relative: ScreenPoint(x: 0.5, y: 0.5)), to: Target(ref: "w2")),
                                      Step(id: 3, action: .press, target: Target(role: "AXButton", label: "Save"), expect: .exists(Target(ref: "e9")))],
                              handlers: [Handler(when: .windowAppears("Replace"), steps: [Step(id: 1, action: .press, target: Target(ref: "e11"))])],
                              doneWhen: .valueEquals(Target(ref: "e4"), "x"))
        #expect(TaskEngine.bareRefs(program) == ["e4", "e5", "w2", "e9", "e11"])
    }

    /// An element that kept its ref, role and name is the same element after its window was resized, however far it moved.
    @Test func anElementThatKeptItsRefAndNameIsFoundWhereItMovedTo() async throws {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Save", frame: ScreenRect(x: 20, y: 20, width: 80, height: 24)), el("e2", "AXButton", "Cancel")] }
        let engine = TaskEngine(desktop: d, planner: nil)
        engine.noteLooked(try await d.snapshot(d.app, options: SnapshotOptions()))
        d.mutate { $0.elements[0].frame = ScreenRect(x: 700, y: 560, width: 80, height: 24) }
        let (program, request) = Self.press("e1")
        let r = await engine.run(program: program, request: request)
        #expect(r.status == .completed && Self.pressed(d) == ["e1"], "\(r.compactText)")
    }
}
