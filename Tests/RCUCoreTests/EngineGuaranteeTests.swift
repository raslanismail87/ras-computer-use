import Foundation
import Testing
@testable import RCUCore

@Suite struct EngineGuaranteeTests {
    static let main = WindowInfo(ref: "w1", title: "Main", role: "AXWindow", subrole: "AXStandardWindow",
                                 frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true, isFocused: true, windowId: 1)

    static func keyUps(_ d: FakeDesktop) -> [Int] {
        d.performed.indices.filter { if case .keyUp = d.performed[$0] { return true }; return false }
    }

    // MARK: Replays

    @Test func aReplayedStepWhoseRecordedElementIsGoneDoesNotActOnWhateverNowCarriesItsRef() async throws {
        let path = NSTemporaryDirectory() + "rcu-gone-\(UUID().uuidString).csv"
        let recordedButton = el("e1", "AXButton", "Export", frame: ScreenRect(x: 10, y: 40, width: 80, height: 24))
        let recorded = snap([recordedButton], windows: [Self.main])
        var skill = Skill(id: "export", app: "com.example.fake", appVersion: "1.0", language: TaskEngine.language, template: "Export the report to {path}",
                          program: Program(template: "Export the report to {path}", steps: [
                              Step(id: 1, action: .press, target: Target(ref: "e1"), expect: .fileExists("{path}")),
                          ], doneWhen: .fileExists("{path}")),
                          fingerprints: [1: Resolver.fingerprint(of: recordedButton, in: recorded)],
                          uses: 1, successes: 1, created: Date(), lastUsed: Date())
        skill.version = SkillMemory.currentVersion
        let dir = tempDir()
        SkillMemory(directory: dir).save(skill)
        let d = FakeDesktop()
        // Today e1 is another control at the same place.
        d.mutate { $0.windows = [Self.main]; $0.elements = [el("e1", "AXButton", "Delete All", frame: ScreenRect(x: 10, y: 40, width: 80, height: 24))] }
        let r = await TaskEngine(desktop: d, planner: FakePlanner([]), memory: SkillMemory(directory: dir))
            .run(GoalRequest(app: "Fake", goal: "Export the report to \(path)", allow: [.delete]))
        #expect(!d.performed.contains { if case .press = $0 { return true }; if case .click = $0 { return true }; return false },
                "\(d.performed) \(r.compactText)")
    }

    // MARK: Done steps

    @Test func stepsRecordedAsOkWithANoteCountAsDone() {
        let records = ["ok", "ok (checked after the next key: value e1 \"x\")", "ok (not observable: no pixel watch)", "ok (no effect seen yet)",
                       "unverified: the UI changed", "target not found", "expectation not met: x; the app shows no change"]
            .enumerated().map { StepRecord(id: $0.offset + 1, description: "step \($0.offset + 1)", outcome: $0.element, mode: nil, resolvedVia: nil, ms: 0) }
        #expect(TaskEngine.performed(records).map(\.id) == [1, 2, 3, 4, 5])
    }

    // MARK: Typed values and the commit key

    /// A field that shows typed text at once and empties itself on Return (an add-item or chat field).
    static func clearingField() -> FakeDesktop {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXTextField", "New item", value: "")] }
        d.react = { action, s in
            if case .click = action { s.elements[0].focused = true; return .focusedElementChanged }
            if case .type(let t) = action { s.elements[0].value = (s.elements[0].value ?? "") + t; return .valueChanged }
            if case .key(let k) = action, k.key == "return" { s.elements[0].value = ""; return .valueChanged }
            return nil
        }
        return d
    }

    @Test func aTypedValueThatShowsAtOnceIsCheckedBeforeTheCommitKey() async {
        let d = Self.clearingField()
        let program = Program(steps: [Step(id: 1, action: .click, target: Target(ref: "e1")),
                                      Step(id: 2, action: .type, text: "milk", expect: .valueEquals(Target(ref: "e1"), "milk")),
                                      Step(id: 3, action: .key, text: "return")])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "add milk"))
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(r.steps.first { $0.id == 2 }?.outcome == "ok", "\(r.compactText)")
    }

    @Test func aCommitKeyWhosePostponedCheckMissesIsListedAsDone() async {
        let d = Self.clearingField()
        d.react = { action, s in
            if case .click = action { s.elements[0].focused = true; return .focusedElementChanged }
            return nil
        }
        let program = Program(steps: [Step(id: 1, action: .click, target: Target(ref: "e1")),
                                      Step(id: 2, action: .type, text: "milk", expect: .valueEquals(Target(ref: "e1"), "milk")),
                                      Step(id: 3, action: .key, text: "return")],
                              doneWhen: .valueEquals(Target(ref: "e1"), "milk"))
        let planner = FakePlanner([.success(program)])
        _ = await TaskEngine(desktop: d, planner: planner).run(GoalRequest(app: "Fake", goal: "add milk"))
        #expect(planner.requests.count >= 2)
        let next = planner.requests.dropFirst().first
        #expect(next?.continuation?.contains("key return") == true, "\(next?.continuation ?? next?.failure ?? "no second request")")
        #expect(next?.done.contains("key return") == true, "\(next?.done ?? [])")
    }

    // MARK: Refs act takes from look

    @Test func aNamedElementIsLookedForWhereTheWorkIs() async {
        let d = FakeDesktop()
        d.lazyWindows = ["w2"]
        d.mutate {
            $0.windows = [Self.main, WindowInfo(ref: "w2", title: "Other", role: "AXWindow", subrole: "AXStandardWindow",
                                                frame: ScreenRect(x: 900, y: 0, width: 400, height: 300), windowId: 2)]
            $0.elements = [el("e1", "AXButton", "One"), el("e2", "AXTable", "Sheet 1, 5 rows", frame: ScreenRect(x: 950, y: 50, width: 80, height: 24), window: "w2")]
        }
        let hub = WaitHub(d)
        let named = await hub.wait(.exists(Target(role: "AXTable", label: "Sheet 1, 5 rows")), app: d.app, timeoutMs: 300)
        #expect(!named.satisfied, "a table of that name in another document is not the one the program made")
        let byRef = await hub.wait(.exists(Target(ref: "e2")), app: d.app, timeoutMs: 300)
        #expect(byRef.satisfied, "\(byRef.detail ?? "")")
        // A step that acted in that other document has what it expects looked for there too.
        let whereItActed = await hub.wait(.exists(Target(role: "AXTable", label: "Sheet 1, 5 rows")), app: d.app, timeoutMs: 300, everyWindow: true)
        #expect(whereItActed.satisfied, "\(whereItActed.detail ?? "")")
        let other = Snapshot(id: 9, app: d.app, windows: d.state.windows, elements: d.state.elements, focusedRef: nil, truncated: false, durationMs: 1)
        #expect(TaskEngine.actedElsewhere(Resolver.resolved(d.state.elements[1], other, via: "ref"), in: other))
        #expect(!TaskEngine.actedElsewhere(Resolver.resolved(d.state.elements[0], other, via: "ref"), in: other))
    }

    @Test func aWindowNamedByItsRefIsGoneWhenTheWindowListSaysSo() async {
        let d = FakeDesktop()
        d.mutate {
            $0.windows = [Self.main, WindowInfo(ref: "w2", title: "Settings", role: "AXWindow", subrole: "AXDialog",
                                                frame: ScreenRect(x: 900, y: 0, width: 400, height: 300), windowId: 2)]
            $0.elements = [el("e1", "AXButton", "One"), el("e2", "AXButton", "Done", window: "w2")]
        }
        // Every read of elements is cut at its limit from here on: only the window list is whole.
        d.cutAfterInput = .truncated
        _ = try? await d.perform(.key(KeyCombo(key: "a")), on: d.app, preference: .backgroundFirst)
        let hub = WaitHub(d)
        let there = await hub.wait(.gone(Target(ref: "w2")), app: d.app, timeoutMs: 200)
        #expect(!there.satisfied)
        d.mutate { $0.windows.removeLast(); $0.elements.removeLast() }
        let gone = await hub.wait(.gone(Target(ref: "w2")), app: d.app, timeoutMs: 400)
        #expect(gone.satisfied && !gone.unobserved, "\(gone.detail ?? "")")
        #expect(WaitHub.windowRef(Target(ref: "w12")) == "w12" && WaitHub.windowRef(Target(ref: "e12")) == nil && WaitHub.windowRef(Target(role: "AXButton", label: "w1")) == nil)
    }

    @Test func actNumbersRefsOverEveryWindowAsLookDoes() async {
        let d = FakeDesktop()
        d.lazyWindows = ["w2"]
        d.mutate {
            $0.windows = [Self.main, WindowInfo(ref: "w2", title: "Other", role: "AXWindow", subrole: "AXStandardWindow",
                                                frame: ScreenRect(x: 900, y: 0, width: 400, height: 300), windowId: 2)]
            $0.elements = [el("e1", "AXButton", "One"), el("e2", "AXButton", "Two", frame: ScreenRect(x: 950, y: 50, width: 80, height: 24), window: "w2")]
        }
        let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e2"))]),
                                                               request: GoalRequest(app: "Fake", goal: "press Two"))
        #expect(d.performed.contains { if case .press(let h) = $0 { return h.ref == "e2" }; return false }, "\(r.compactText)")
        #expect(d.snapshotOptions.first?.walkAllWindows == true)
    }

    // MARK: Descriptions

    @Test func aStepDescriptionCutsLongTypedText() {
        let body = String(repeating: "lorem ipsum ", count: 4000)
        for action in [StepAction.type, .set, .select] {
            let d = PlanDSL_describe(Step(id: 1, action: action, target: Target(ref: "e3"), text: body))
            #expect(d.count < 300 && d.contains("(\(body.count) characters)"), "\(d.prefix(400))")
        }
        #expect(PlanDSL_describe(Step(id: 1, action: .type, text: "Notes")) == "type \"Notes\"")
    }

    // MARK: Handlers

    @Test func aStepWhoseFirstAttemptTookEffectIsNotRepeatedAfterItsHandler() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Sichern")] }
        d.react = { action, s in
            if case .press(let h) = action, h.ref == "e1" {
                s.windows.append(WindowInfo(ref: "w2", title: "Möchten Sie die Datei behalten?", role: "AXWindow", subrole: "AXDialog", isFocused: true))
                s.elements.append(el("e2", "AXButton", "Behalten", window: "w2"))
                return .windowCreated
            }
            if case .press(let h) = action, h.ref == "e2" {
                s.windows.removeAll { $0.ref == "w2" }
                s.elements.removeAll { $0.windowRef == "w2" }
                s.files.insert("/tmp/saved")
                return .windowDestroyed
            }
            return nil
        }
        let program = Program(steps: [Step(id: 1, action: .press, target: Target(label: "Sichern"), expect: .fileExists("/tmp/saved"), timeoutMs: 600)],
                              handlers: [Handler(when: .windowAppears("behalten"), steps: [Step(id: 1, action: .press, target: Target(label: "Behalten"))])],
                              doneWhen: .fileExists("/tmp/saved"))
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(program)])).run(GoalRequest(app: "Fake", goal: "save"))
        #expect(r.status == .succeeded, "\(r.compactText)")
        let saves = d.performed.filter { if case .press(let h) = $0 { return h.ref == "e1" }; return false }
        #expect(saves.count == 1, "\(d.performed)")
    }

    @Test func aStepWhoseExpectationStillMissesAfterItsHandlerIsNotTakenAsDone() async {
        // The dialog took the click: the screen changed, but the step did nothing.
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Bold"), el("e3", "AXButton", "Next")] }
        d.react = { action, s in
            if case .press(let h) = action, h.ref == "e1" {
                s.windows.append(WindowInfo(ref: "w2", title: "Update available", role: "AXWindow", subrole: "AXDialog", isFocused: true))
                s.elements.append(el("e2", "AXButton", "Later", window: "w2"))
                return .windowCreated
            }
            if case .press(let h) = action, h.ref == "e2" {
                s.windows.removeAll { $0.ref == "w2" }
                s.elements.removeAll { $0.windowRef == "w2" }
                return .windowDestroyed
            }
            return nil
        }
        let program = Program(steps: [Step(id: 1, action: .press, target: Target(label: "Bold"), expect: .fileExists("/tmp/rcu-styled-\(UUID().uuidString)"), timeoutMs: 600),
                                      Step(id: 2, action: .press, target: Target(label: "Next"))],
                              handlers: [Handler(when: .windowAppears("update"), steps: [Step(id: 1, action: .press, target: Target(label: "Later"))])])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "make it bold"))
        #expect(r.status != .completed, "\(r.compactText)")
        #expect(!d.performed.contains { if case .press(let h) = $0 { return h.ref == "e3" }; return false }, "\(d.performed)")
    }

    // MARK: Saved files

    @Test func entriesInAFilePanelDoNotCountAsDocumentChanges() {
        let written = Date()
        let later = written.addingTimeInterval(1)
        let contract = GoalContract(outputs: ["/tmp/a.rtf"])
        let stamp: (String) -> FileStamp? = { _ in FileStamp(modified: written, size: 1) }
        let path = Step(id: 4, action: .set, target: Target(role: "AXTextField", label: "Save As"), text: "/tmp/a.pdf")
        let format = Step(id: 5, action: .set, target: Target(role: "AXPopUpButton", label: "Format"), text: "PDF")
        #expect(TaskEngine.changedAfterSave([(path, later, true), (format, later, true)], contract: contract, stamp: stamp) == nil)
        let typing = Step(id: 6, action: .type, text: "more")
        #expect(TaskEngine.changedAfterSave([(path, later, true), (typing, later, false)], contract: contract, stamp: stamp)?.step.id == 6)
    }

    @Test func aStepInASavePanelIsMarkedAsPanelInput() async {
        let d = FakeDesktop()
        d.mutate {
            $0.elements = [el("e1", "AXSheet", "save", frame: ScreenRect(x: 100, y: 100, width: 400, height: 200)),
                           el("e2", "AXPopUpButton", "Format", value: "RTF", frame: ScreenRect(x: 150, y: 150, width: 120, height: 24)),
                           el("e3", "AXTextField", "Save As", value: "a", id: "saveAsNameTextField", frame: ScreenRect(x: 150, y: 120, width: 200, height: 24)),
                           el("e4", "AXButton", "Save", id: "OKButton", frame: ScreenRect(x: 400, y: 260, width: 80, height: 24)),
                           el("e5", "AXTextArea", "Body", value: "", frame: ScreenRect(x: 0, y: 320, width: 800, height: 200))]
            for i in 1...3 { $0.elements[i].parentRef = "e1" }
        }
        let engine = TaskEngine(desktop: d, planner: nil)
        let run = TaskEngine.Run(GoalRequest(app: "Fake", goal: "x"), app: d.app, progress: nil)
        _ = await engine.perform(Step(id: 1, action: .press, target: Target(ref: "e2")), run: run, preference: .backgroundFirst, key: 1)
        #expect(run.lastStepInPanel)
        d.mutate { $0.elements = [el("e5", "AXTextArea", "Body", value: "", frame: ScreenRect(x: 0, y: 320, width: 800, height: 200))] }
        run.stale = true
        _ = await engine.perform(Step(id: 2, action: .press, target: Target(ref: "e5")), run: run, preference: .backgroundFirst, key: 2)
        #expect(!run.lastStepInPanel)
    }

    @Test func onlyFilePanelsExemptTheirStepsFromTheDocument() {
        let doc = Self.main
        let formatCells = snap([el("e1", "AXSheet", "Format Cells", frame: ScreenRect(x: 100, y: 100, width: 400, height: 300)),
                                el("e2", "AXTextField", "Decimal places", value: "2"), el("e3", "AXButton", "OK", id: "OKButton")], windows: [doc])
        #expect(!TaskEngine.panelInFront(formatCells))
        let dialog = WindowInfo(ref: "w2", title: "Page Setup", role: "AXWindow", subrole: "AXDialog", isFocused: true)
        var behind = doc
        behind.isFocused = false
        #expect(!TaskEngine.panelInFront(snap([el("e1", "AXPopUpButton", "Paper Size", window: "w2")], windows: [behind, dialog])))
        let savePanel = snap([el("e1", "AXSheet", "save"), el("e2", "AXTextField", "Save As", id: "saveAsNameTextField")], windows: [doc])
        #expect(TaskEngine.panelInFront(savePanel))
    }

    // MARK: Paste

    @Test func aPasteWhoseTargetDidNotTakeFocusPastesNothing() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXTextField", "Name", value: ""), el("e2", "AXTextField", "Notes", value: "")]; $0.elements[0].focused = true }
        d.focusRefused = ["e2"]
        let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .paste, target: Target(ref: "e2"), text: "a\tb")]),
                                                               request: GoalRequest(app: "Fake", goal: "paste the table"))
        #expect(!d.performed.contains { if case .paste = $0 { return true }; return false }, "\(r.compactText)")
        #expect(r.summary.contains("nothing was pasted"), "\(r.compactText)")
    }

    @Test func aPageFieldWhoseFocusCannotBeConfirmedTakesThePasteAsAValue() async {
        let d = FakeDesktop()
        d.mutate {
            $0.elements = [el("e1", "AXWebArea", "Page", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600)), el("e2", "AXTextField", "Comment", value: "a")]
            $0.elements[1].parentRef = "e1"
        }
        let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .paste, target: Target(ref: "e2"), text: "bc")]),
                                                               request: GoalRequest(app: "Fake", goal: "paste the comment"))
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(d.state.elements.first { $0.ref == "e2" }?.value == "abc")
        #expect(!d.performed.contains { if case .paste = $0 { return true }; return false })
    }

    @Test func anUntargetedPasteAfterAClickThatMissedItsFieldPastesNothing() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXTextField", "Name", value: ""), el("e2", "AXTextField", "Notes", value: "")]; $0.elements[0].focused = true }
        let program = Program(steps: [Step(id: 1, action: .click, target: Target(ref: "e2")), Step(id: 2, action: .paste, text: "a\tb")])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "paste the table"))
        #expect(!d.performed.contains { if case .paste = $0 { return true }; return false }, "\(r.compactText)")
    }

    // MARK: Held keys

    @Test func aKeyHeldWhenAStepFailsIsReleasedBeforeTheReplan() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Go")] }
        let first = Program(steps: [Step(id: 1, action: .keydown, text: "shift"), Step(id: 2, action: .click, target: Target(label: "Nowhere")),
                                    Step(id: 3, action: .keyup, text: "shift")])
        let second = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"))])
        _ = await TaskEngine(desktop: d, planner: FakePlanner([.success(first), .success(second)])).run(GoalRequest(app: "Fake", goal: "go"))
        // The press follows the released key as a click, in the same queue.
        let press = d.performed.lastIndex { if case .press = $0 { return true }; if case .click = $0 { return true }; return false }
        #expect(press != nil && Self.keyUps(d).first.map { $0 < press! } == true, "\(d.performed)")
    }

    // MARK: Window targets

    @Test func inputForAWindowRefGoesToThatWindow() async {
        let d = FakeDesktop()
        let palette = WindowInfo(ref: "w2", title: "Palette", role: "AXWindow", subrole: "AXFloatingWindow",
                                 frame: ScreenRect(x: 100, y: 100, width: 300, height: 200), windowId: 2)
        d.mutate { $0.windows = [Self.main, palette] }
        _ = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .click, target: Target(ref: "w2")),
                                                                                    Step(id: 2, action: .click, target: Target(ref: "w2", relative: ScreenPoint(x: 0.5, y: 0.5)))]),
                                                           request: GoalRequest(app: "Fake", goal: "click the palette"))
        let clicks = zip(d.performed, d.windows).filter { if case .click = $0.0 { return true }; return false }.map(\.1)
        #expect(clicks == [2, 2], "\(clicks)")
    }

    @Test func aDrawingAtAPointInsideAContainerFillsTheContainer() async throws {
        let canvas = el("e5", "AXGroup", "Canvas", frame: ScreenRect(x: 100, y: 100, width: 400, height: 300))
        let s = snap([canvas], windows: [Self.main])
        let d = FakeDesktop()
        let step = Step(id: 1, action: .draw, target: Target(ref: "e5", relative: ScreenPoint(x: 0.5, y: 0.5)), text: "M 0 0 L 100 100")
        let (r, _) = try await Resolver(desktop: d, grounder: nil).resolve(step.target!, in: s, planning: s, fingerprint: nil, app: d.app)
        let strokes = try TaskEngine.drawing(step, resolved: r, in: s).strokes
        let xs = strokes.flatMap(\.points).map(\.x)
        #expect((xs.max() ?? 0) - (xs.min() ?? 0) > 200, "\(xs)")
    }

    @Test func aDrawingAtAPointInsideAContainerFoundByLookingFillsThatContainer() async throws {
        // The canvas has no element of its own; it is found as a visual mark.
        let s = snap([el("e1", "AXButton", "Brush", frame: ScreenRect(x: 10, y: 60, width: 30, height: 30))], windows: [Self.main])
        let d = FakeDesktop()
        let grounder = FakeGrounder()
        grounder.groundRect = ScreenRect(x: 200, y: 150, width: 400, height: 300)
        let step = Step(id: 1, action: .draw, target: Target(mark: "the white canvas", relative: ScreenPoint(x: 0.5, y: 0.5)), text: "M 0 0 L 100 100")
        let (r, _) = try await Resolver(desktop: d, grounder: grounder).resolve(step.target!, in: s, planning: s, fingerprint: nil, app: d.app)
        #expect(r.containerFrame == grounder.groundRect && r.containerWindow == "w1")
        let points = try TaskEngine.drawing(step, resolved: r, in: s, planning: s).strokes.flatMap(\.points)
        let xs = points.map(\.x), ys = points.map(\.y)
        #expect((xs.max() ?? 0) - (xs.min() ?? 0) > 250, "\(xs)")
        #expect(xs.allSatisfy { $0 >= 200 && $0 <= 600 } && ys.allSatisfy { $0 >= 150 && $0 <= 450 }, "\(points)")
        #expect(TaskEngine.targetWindow(step.target, resolved: r, in: s, planning: s)?.ref == "w1")
    }

    @Test func aDrawingInAWindowGoesToTheWindowThePlanNamedAfterAPaletteOpened() async throws {
        // The plan saw the document as w1; a palette that opened since is listed first, so the document is now w2.
        let planning = snap([], windows: [Self.main])
        let palette = WindowInfo(ref: "w1", title: "Brushes", role: "AXWindow", subrole: "AXFloatingWindow",
                                 frame: ScreenRect(x: 900, y: 0, width: 200, height: 150), windowId: 3)
        var document = Self.main
        document.ref = "w2"
        document.isFocused = false
        let live = snap([], id: 2, windows: [palette, document])
        let d = FakeDesktop()
        let step = Step(id: 1, action: .draw, target: Target(ref: "w1", relative: ScreenPoint(x: 0.5, y: 0.5)), text: "M 0 0 L 100 100")
        let (r, _) = try await Resolver(desktop: d, grounder: nil).resolve(step.target!, in: live, planning: planning, fingerprint: nil, app: d.app)
        let xs = try TaskEngine.drawing(step, resolved: r, in: live, planning: planning).strokes.flatMap(\.points).map(\.x)
        #expect((xs.max() ?? 0) - (xs.min() ?? 0) > 500 && (xs.max() ?? 0) <= 800, "\(xs)")
    }

    // MARK: Answers shown

    @Test func anAnswerReadFromTheScreenNeedsTheFileTheGoalOpens() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXStaticText", "Total", value: "17")] }
        let program = Program(steps: [Step(id: 1, action: .wait, amount: 10)], doneWhen: .valueEquals(Target(ref: "e1"), "42"))
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(program)]))
            .run(GoalRequest(app: "Fake", goal: "Open /tmp/rcu-report-\(UUID().uuidString).txt and tell me the total"))
        #expect(r.status != .succeeded && r.verification != .answerShown, "\(r.compactText)")
    }

    // MARK: Time budget

    @Test func theRunClockIncludesTheAppLaunch() async {
        let d = FakeDesktop()
        d.running = false
        d.launchDelayMs = 1200
        let program = Program(steps: [Step(id: 1, action: .wait, amount: 900), Step(id: 2, action: .wait, amount: 900), Step(id: 3, action: .wait, amount: 900)])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "wait", timeBudgetMs: 2000))
        #expect(r.summary.contains("ran out at step 2"), "\(r.compactText)")
    }
}
