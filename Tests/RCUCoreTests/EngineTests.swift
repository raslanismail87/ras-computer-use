import Foundation
import Testing
@testable import RCUCore

func tempDir() -> String {
    let d = NSTemporaryDirectory() + "rcu-test-" + UUID().uuidString
    try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
    return d
}

/// A dialog app: pressing "Open" shows a sheet with a Name field and a Create button; Create closes it and writes a file.
func dialogDesktop() -> FakeDesktop {
    let d = FakeDesktop()
    d.mutate { s in
        s.elements = [el("e1", "AXButton", "Öffnen", id: "open")]
        s.menu = [MenuCommand(path: ["Datei", "Neu …"], shortcut: "cmd+n")]
    }
    d.react = { action, s in
        let opens: Bool = {
            if case .press(let h) = action { return h.ref == "e1" }
            if case .menu = action { return true }
            return false
        }()
        if opens {
            s.windows.append(WindowInfo(ref: "w2", title: "Neues Dokument", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 100, y: 100, width: 300, height: 200), isFocused: true))
            s.elements += [el("e2", "AXTextField", "Name", value: "", window: "w2"), el("e3", "AXButton", "Erstellen", window: "w2")]
            return .windowCreated
        }
        if case .press(let h) = action, h.ref == "e3" {
            s.windows.removeAll { $0.ref == "w2" }
            s.elements.removeAll { $0.windowRef == "w2" }
            s.files.insert("/tmp/out.rtf")
            return .windowDestroyed
        }
        return nil
    }
    return d
}

func dialogProgram() -> Program {
    Program(template: "create document named {name}", params: ["name": "Example"], steps: [
        Step(id: 1, action: .press, target: Target(label: "Öffnen|Open"), expect: .windowAppears("Neues Dokument|New Document")),
        Step(id: 2, action: .set, target: Target(role: "AXTextField", label: "Name"), text: "{name}",
             expect: .valueEquals(Target(role: "AXTextField", label: "Name"), "{name}")),
        Step(id: 3, action: .press, target: Target(role: "AXButton", label: "Erstellen|Create"), expect: .windowGone("Neues Dokument")),
    ], doneWhen: .fileExists("/tmp/out.rtf"))
}

@Suite struct EngineTests {
    @Test func multiStepGoalSucceedsInOneCallWithOnePlan() async {
        let d = dialogDesktop()
        let planner = FakePlanner([.success(dialogProgram())])
        let engine = TaskEngine(desktop: d, planner: planner, memory: SkillMemory(directory: tempDir()))
        let r = await engine.run(GoalRequest(app: "Fake", goal: "Create document named Example"))
        #expect(r.status == .succeeded, "\(r.compactText)")
        #expect(r.steps.count == 3 && r.steps.allSatisfy { $0.outcome == "ok" })
        #expect(planner.calls == 1 && r.timing.planningCalls == 1)
        #expect(r.skill?.learned == true)
    }

    @Test func plansWithoutACompletionCheckAreUnverifiedAndNotLearned() async {
        let d = dialogDesktop()
        var program = dialogProgram()
        program.doneWhen = nil
        let memory = SkillMemory(directory: tempDir())
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(program)]), memory: memory)
            .run(GoalRequest(app: "Fake", goal: "Create document named Example"))
        #expect(r.status == .needsHelp && r.verification == .unverified)
        #expect(r.summary.contains("unverified"))
        #expect(r.skill?.learned != true && memory.list().isEmpty)
    }

    @Test func ocrTextGoesToTheSmallestControlContainingIt() {
        var big = el("e1", "AXGroup", frame: ScreenRect(x: 0, y: 0, width: 400, height: 100), actions: ["AXPress"])
        big.title = "Toolbar"
        let slider = el("e2", "AXIncrementor", "Pinsel-Voreinstellungen", frame: ScreenRect(x: 200, y: 10, width: 200, height: 30))
        var s = snap([big, slider])
        TaskEngine.attachVisibleText([TextBox(text: "Größe: 40,00 px", frame: ScreenRect(x: 250, y: 18, width: 96, height: 13), confidence: 0.5),
                                      TextBox(text: "noise", frame: ScreenRect(x: 900, y: 900, width: 10, height: 10), confidence: 0.5)], to: &s)
        #expect(s.elements[1].visibleText == "Größe: 40,00 px" && s.elements[0].visibleText == nil)
        #expect(Resolver.candidates(for: Target(label: "Größe.*|Size.*"), in: s).first?.element.ref == "e2")
        #expect(ObservationRenderer().render(s).contains("text\"Größe: 40,00 px\""))
    }

    @Test func warmReplayNeedsNoModelCallAndAdaptsParameters() async {
        let dir = tempDir()
        let d = dialogDesktop()
        let first = await TaskEngine(desktop: d, planner: FakePlanner([.success(dialogProgram())]), memory: SkillMemory(directory: dir))
            .run(GoalRequest(app: "Fake", goal: "Create document named Example"))
        #expect(first.status == .succeeded)
        // A single verified run produces a candidate; a second independent verified run promotes it to verified.
        let second = await TaskEngine(desktop: dialogDesktop(), planner: FakePlanner([.success(dialogProgram())]), memory: SkillMemory(directory: dir))
            .run(GoalRequest(app: "Fake", goal: "Create document named Example"))
        #expect(second.status == .succeeded && second.skill?.replayed != true)
        let d3 = dialogDesktop()
        let planner3 = FakePlanner([])
        let third = await TaskEngine(desktop: d3, planner: planner3, memory: SkillMemory(directory: dir))
            .run(GoalRequest(app: "Fake", goal: "Create document named Peter"))
        #expect(third.status == .succeeded, "\(third.compactText)")
        #expect(planner3.calls == 0 && third.timing.planningCalls == 0)
        #expect(third.skill?.replayed == true)
        let typed = d3.performed.compactMap { a -> String? in if case .setValue(_, let v) = a { return v }; return nil }
        #expect(typed == ["Peter"])
    }

    @Test func replayOverheadIsSmallAgainstResponsiveApp() async {
        let dir = tempDir()
        for _ in 0..<2 {
            _ = await TaskEngine(desktop: dialogDesktop(), planner: FakePlanner([.success(dialogProgram())]), memory: SkillMemory(directory: dir))
                .run(GoalRequest(app: "Fake", goal: "Create document named Example"))
        }
        let d = dialogDesktop()
        d.reactionDelayMs = 0
        let r = await TaskEngine(desktop: d, planner: FakePlanner([]), memory: SkillMemory(directory: dir))
            .run(GoalRequest(app: "Fake", goal: "Create document named Anna"))
        #expect(r.status == .succeeded)
        #expect(r.timing.engineMs <= 50, "engine overhead \(r.timing.engineMs) ms")
    }

    @Test func guardFailureInvalidatesSkillAndRelearns() async {
        let dir = tempDir()
        for _ in 0..<2 {
            _ = await TaskEngine(desktop: dialogDesktop(), planner: FakePlanner([.success(dialogProgram())]), memory: SkillMemory(directory: dir))
                .run(GoalRequest(app: "Fake", goal: "Create document named Example"))
        }
        // The app's button was renamed: the stored skill cannot bind its first step.
        let d = dialogDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Importieren", id: "import")] }
        d.react = { action, s in
            if case .press(let h) = action, h.ref == "e1" {
                s.windows.append(WindowInfo(ref: "w2", title: "Neues Dokument", role: "AXWindow", subrole: "AXDialog", isFocused: true))
                s.elements += [el("e2", "AXTextField", "Name", value: "", window: "w2"), el("e3", "AXButton", "Erstellen", window: "w2")]
                return .windowCreated
            }
            if case .press(let h) = action, h.ref == "e3" {
                s.windows.removeAll { $0.ref == "w2" }
                s.elements.removeAll { $0.windowRef == "w2" }
                s.files.insert("/tmp/out.rtf")
                return .windowDestroyed
            }
            return nil
        }
        var relearned = dialogProgram()
        relearned.steps[0].target = Target(label: "Importieren")
        let planner = FakePlanner([.success(relearned)])
        let memory = SkillMemory(directory: dir)
        let r = await TaskEngine(desktop: d, planner: planner, memory: memory).run(GoalRequest(app: "Fake", goal: "Create document named Max"))
        #expect(r.status == .succeeded, "\(r.compactText)")
        #expect(planner.calls == 1)
        #expect(r.skill?.learned == true)
        #expect(memory.list().count == 1 && memory.list()[0].program.steps[0].target?.label == "Importieren")
    }

    @Test func predictedInterruptionIsHandledWithoutPlanning() async {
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
        let planner = FakePlanner([.success(program)])
        let r = await TaskEngine(desktop: d, planner: planner).run(GoalRequest(app: "Fake", goal: "save"))
        #expect(r.status == .succeeded, "\(r.compactText)")
        #expect(planner.calls == 1)
    }

    @Test func failedStepTriggersReplanThenNeedsHelpAfterRepeatedFailure() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Go")] }
        let stuck = Program(steps: [Step(id: 1, action: .press, target: Target(label: "Go"), expect: .windowAppears("Never"), timeoutMs: 150)])
        let planner = FakePlanner([.success(stuck), .success(stuck), .success(stuck)])
        let r = await TaskEngine(desktop: d, planner: planner).run(GoalRequest(app: "Fake", goal: "go"))
        #expect(r.status == .needsHelp)
        #expect(planner.calls == 3)
        #expect(planner.requests[1].failure?.contains("Step 1") == true)
        #expect(r.observation?.contains("Go") == true)
    }

    @Test func replanThatRestartsTheGoalSkipsCompletedSteps() {
        let newDoc = Step(id: 1, action: .menu, menu: ["Ablage", "Neu"])
        let typing = Step(id: 2, action: .type, text: "{t}")
        let save = Step(id: 3, action: .key, text: "cmd+s")
        let done = [newDoc, typing].map { PlanDSL_describe(Program(params: ["t": "Hi"], steps: [$0]).resolved.steps[0]) }
        #expect(TaskEngine.restartedPrefix(Program(params: ["t": "Hi"], steps: [newDoc, typing, save]), completed: done) == 2)
        #expect(TaskEngine.restartedPrefix(Program(params: ["t": "Other"], steps: [newDoc, typing, save]), completed: done) == 1)
        #expect(TaskEngine.restartedPrefix(Program(steps: [save]), completed: done) == 0)
        #expect(TaskEngine.restartedPrefix(Program(params: ["t": "Hi"], steps: [newDoc, typing]), completed: done) == 0)
    }

    @Test func replanThatRepeatsTheLastStepsSkipsThem() {
        let add = Step(id: 1, action: .menu, menu: ["Datei", "Neu", "Item hinzufügen"])
        let edit = Step(id: 2, action: .dclick, target: Target(ref: "e9"))
        let name = Step(id: 3, action: .type, text: "Notes")
        let d = { (s: Step) in PlanDSL_describe(s) }
        let completed = [d(Step(id: 1, action: .menu, menu: ["Datei", "Neu"])), d(add)]
        #expect(TaskEngine.repeatedTail(Program(steps: [add, edit, name]), completed: completed, failed: d(Step(id: 3, action: .key, text: "cmd+a"))) == 1)
        #expect(TaskEngine.repeatedTail(Program(steps: [add, edit]), completed: completed, failed: d(add)) == 0, "retrying the failed step is kept")
        #expect(TaskEngine.repeatedTail(Program(steps: [add]), completed: completed, failed: d(name)) == 0, "never the whole program")
        #expect(TaskEngine.repeatedTail(Program(steps: [edit, name]), completed: completed, failed: d(name)) == 0)
    }

    @Test func wrongExpectationAfterAVisibleEffectSettlesAndIsNotRedone() async {
        let d = FakeDesktop()
        d.mutate { $0.menu = [MenuCommand(path: ["Ablage", "Neu"])] }
        d.react = { action, state in
            switch action {
            case .menu:
                state.windows.append(WindowInfo(ref: "w\(state.windows.count + 1)", title: "Ohne Titel", role: "AXWindow", isMain: true, isFocused: true))
                state.elements = [UIElement(ref: "e1", role: "AXTextArea", value: "", focused: true)]
                return .windowCreated
            case .type(let t):
                state.elements[0].value = (state.elements[0].value ?? "") + t
                return .valueChanged
            default: return nil
            }
        }
        let newDoc = Step(id: 1, action: .menu, menu: ["Ablage", "Neu"])
        let first = Program(steps: [Step(id: 1, action: .menu, menu: ["Ablage", "Neu"], expect: .exists(Target(role: "AXTextField")))])
        let restart = Program(steps: [newDoc, Step(id: 2, action: .type, text: "Hi")],
                              doneWhen: .valueEquals(Target(role: "AXTextArea"), "Hi"))
        let planner = FakePlanner([.success(first), .success(restart)])
        let memory = SkillMemory(directory: tempDir())
        let r = await TaskEngine(desktop: d, planner: planner, memory: memory).run(GoalRequest(app: "Fake", goal: "new doc with Hi"))
        #expect(r.status == .succeeded, "\(r.compactText)")
        // The skill replays everything that took effect: the first pass's menu (its wrong expectation dropped) and the typing.
        let learned = memory.list().first?.program.steps ?? []
        #expect(learned.map(\.action) == [.menu, .type] && learned[0].expect == nil && learned.map(\.id) == [1, 2])
        #expect(d.performed.filter { if case .menu = $0 { return true }; return false }.count == 1)
        #expect(d.state.windows.count == 2)
        // The reaction it did not foresee is where the run looks again, not a failure.
        #expect(planner.requests[1].failure == nil && planner.requests[1].continuation?.contains("the UI changed") == true)
        #expect(r.timing.totalMs < 2500)
    }

    @Test func aProgramThatStopsAtANewScreenContinuesFromWhatItShows() async {
        let d = FakeDesktop()
        d.mutate { $0.menu = [MenuCommand(path: ["Ablage", "Neu"])] }
        d.react = { action, state in
            switch action {
            case .menu:
                state.windows.append(WindowInfo(ref: "w2", title: "Ohne Titel", role: "AXWindow", isMain: true, isFocused: true))
                state.elements = [UIElement(ref: "e1", role: "AXTextArea", value: "", focused: true)]
                return .windowCreated
            case .type(let t):
                state.elements[0].value = (state.elements[0].value ?? "") + t
                return .valueChanged
            default: return nil
            }
        }
        let opens = Program(template: "new doc with {text}", params: ["text": "Hi"], steps: [Step(id: 1, action: .menu, menu: ["Ablage", "Neu"])],
                            next: "type {text} into the new document")
        let types = Program(steps: [Step(id: 1, action: .type, target: Target(ref: "e1"), text: "Hi")], doneWhen: .valueEquals(Target(ref: "e1"), "Hi"))
        let planner = FakePlanner([.success(opens), .success(types)])
        let memory = SkillMemory(directory: tempDir())
        let r = await TaskEngine(desktop: d, planner: planner, memory: memory).run(GoalRequest(app: "Fake", goal: "new doc with Hi"))
        #expect(r.status == .succeeded && r.verification == .verified, "\(r.compactText)")
        #expect(planner.calls == 2 && planner.requests[1].failure == nil)
        #expect(planner.requests[1].continuation?.contains("Still to do: type Hi into the new document") == true)
        #expect(planner.requests[1].observation.contains("Ohne Titel"), "the second plan is made from the new window")
        // The skill holds the whole task, so a repeat runs without any plan.
        let learned = memory.list().first?.program
        #expect(learned?.steps.map(\.action) == [.menu, .type] && learned?.next == nil)
    }

    @Test func aGuessedButtonInADialogThatOpenedLeadsToALookNotAFailedReplan() async {
        let d = FakeDesktop()
        d.mutate { $0.menu = [MenuCommand(path: ["Datei", "Neu"])] }
        d.react = { action, state in
            switch action {
            case .menu:
                state.windows.append(WindowInfo(ref: "w2", title: "Neues Dokument", role: "AXWindow", frame: ScreenRect(x: 100, y: 100, width: 300, height: 200),
                                                isFocused: true))
                state.elements = [el("e5", "AXButton", "Anlegen", window: "w2", actions: ["AXPress"])]
                return .windowCreated
            case .press:
                state.windows.removeLast()
                state.elements = [el("e9", "AXImage", "Bild")]
                return .windowDestroyed
            default: return nil
            }
        }
        let guess = Program(steps: [Step(id: 1, action: .menu, menu: ["Datei", "Neu"]), Step(id: 2, action: .press, target: Target(role: "AXButton", label: "OK|Erstellen"))],
                            doneWhen: .exists(Target(role: "AXImage", label: "Bild")))
        let seen = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e5"))], doneWhen: .exists(Target(role: "AXImage", label: "Bild")))
        let planner = FakePlanner([.success(guess), .success(seen)])
        // An image that exists shows only where the run got: the screen confirms the result.
        let r = await TaskEngine(desktop: d, planner: planner, checker: FakeChecker([0.95])).run(GoalRequest(app: "Fake", goal: "Create a new image"))
        #expect(r.status == .succeeded, "\(r.compactText)")
        #expect(planner.calls == 2 && planner.requests[1].failure == nil && planner.requests[1].continuation?.contains("OK|Erstellen") == true)
        #expect(planner.requests[1].observation.contains("Anlegen"), "the second plan sees the dialog's real button")
    }

    @Test func roundsThatLeaveTheScreenUnchangedStopAsStuck() async {
        let d = FakeDesktop()
        let idle = Program(steps: [Step(id: 1, action: .key, text: "escape")], next: "look again")
        let planner = FakePlanner(Array(repeating: .success(idle), count: 20))
        let r = await TaskEngine(desktop: d, planner: planner).run(GoalRequest(app: "Fake", goal: "do something"))
        #expect(r.status == .needsHelp, "\(r.compactText)")
        #expect(planner.calls == 3, "the first plan, then one round per allowed stuck replan: \(planner.calls)")
    }

    @Test func wrongExpectationBeforeAGroundedStepContinuesWithoutReplanning() async {
        let d = FakeDesktop()
        d.mutate { $0.menu = [MenuCommand(path: ["Ablage", "Neu"])] }
        d.react = { action, state in
            switch action {
            case .menu:
                state.windows.append(WindowInfo(ref: "w2", title: "Ohne Titel", role: "AXWindow", isMain: true, isFocused: true))
                state.elements = [UIElement(ref: "e1", role: "AXTextArea", value: "", focused: true, windowRef: "w2")]
                return .windowCreated
            case .type(let t):
                state.elements[0].value = (state.elements[0].value ?? "") + t
                return .valueChanged
            default: return nil
            }
        }
        let program = Program(steps: [Step(id: 1, action: .menu, menu: ["Ablage", "Neu"], expect: .windowAppears("report.txt")),
                                      Step(id: 2, action: .type, target: Target(role: "AXTextArea"), text: "Hi")],
                              doneWhen: .valueEquals(Target(role: "AXTextArea"), "Hi"))
        let planner = FakePlanner([.success(program)])
        let r = await TaskEngine(desktop: d, planner: planner).run(GoalRequest(app: "Fake", goal: "new doc with Hi"))
        #expect(r.status == .succeeded, "\(r.compactText)")
        #expect(planner.requests.count == 1)
        #expect(d.state.elements.first?.value == "Hi")
    }

    @Test func learnedTemplatesComeFromTheGoalText() {
        let goal = "Create a new document, type the text 'Quarterly report' then a new line and 'Revenue grew by 12 percent.', and save it to /tmp/first.rtf"
        let params = ["first_line": "Quarterly report", "second_line": "Revenue grew by 12 percent.", "path": "/tmp/first.rtf", "font": "Helvetica"]
        let learned = SkillMemory.learnTemplate(goal: goal, params: params)
        #expect(learned?.template == "Create a new document, type the text '{first_line}' then a new line and '{second_line}', and save it to {path}")
        #expect(learned?.fixed == ["font": "Helvetica"])
        let other = "Create a new document, type the text 'Q3 plan' then a new line and 'Costs fell.', and save it to /tmp/second.rtf"
        #expect(SkillMemory.extract(template: learned!.template, goal: other) == ["first_line": "Q3 plan", "second_line": "Costs fell.", "path": "/tmp/second.rtf"])
        let square = SkillMemory.learnTemplate(goal: "Create a new image that is 200 pixels wide and 200 pixels high",
                                               params: ["height": "200", "width": "200"], order: ["width", "height"])
        #expect(square?.template == "Create a new image that is {width} pixels wide and {height} pixels high")
        // A value that only occurs inside a longer word is not a parameter of the goal.
        #expect(SkillMemory.learnTemplate(goal: "Open report12", params: ["n": "12"])?.fixed == ["n": "12"])
    }

    @Test func userBusyStopsWithoutReplanning() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Go")] }
        d.busy = true
        let program = Program(steps: [Step(id: 1, action: .key, text: "cmd+n")], doneWhen: .exists(Target(label: "Go")))
        let planner = FakePlanner([.success(program), .success(program)])
        let r = await TaskEngine(desktop: d, planner: planner).run(GoalRequest(app: "Fake", goal: "go"))
        #expect(r.status == .needsHelp && r.summary.contains("using the Mac"))
        #expect(planner.calls == 1)
    }

    @Test func timeBudgetIsEnforced() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Go")] }
        let slow = Program(steps: [Step(id: 1, action: .press, target: Target(label: "Go"), expect: .windowAppears("Never"), timeoutMs: 5000)])
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(slow), .success(slow)]), maxReplans: 0)
            .run(GoalRequest(app: "Fake", goal: "go", timeBudgetMs: 300))
        #expect(r.status != .succeeded)
        #expect(r.timing.totalMs < 1500)
    }

    @Test func plannerOutageReturnsNeedsHelpWithoutActing() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Go")] }
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.failure(ModelError.unavailable("down"))])).run(GoalRequest(app: "Fake", goal: "go"))
        #expect(r.status == .needsHelp)
        #expect(d.performed.isEmpty)
        #expect(r.observation != nil)
    }

    @Test func judgeOutageFailsVerificationGracefully() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Go")] }
        let p = Program(steps: [Step(id: 1, action: .press, target: Target(label: "Go"))], doneWhen: .check("Is the result visible?"))
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(p)]), checker: FakeChecker([], error: ModelError.unavailable("judge down")),
                                 maxReplans: 0).run(GoalRequest(app: "Fake", goal: "go"))
        #expect(r.status == .failed)
        #expect(r.summary.contains("unavailable"))
    }

    @Test func irreversibleStepsAreGatedUnlessAllowed() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Ersetzen")] }
        let p = Program(steps: [Step(id: 1, action: .press, target: Target(label: "Ersetzen"))])
        let gated = await TaskEngine(desktop: d, planner: FakePlanner([.success(p)])).run(GoalRequest(app: "Fake", goal: "save over"))
        #expect(gated.status == .needsConfirmation)
        #expect(gated.pending?.contains("overwrite") == true)
        #expect(d.performed.isEmpty)
        let allowed = await TaskEngine(desktop: d, planner: FakePlanner([.success(p)])).run(GoalRequest(app: "Fake", goal: "save over", allow: [.overwrite]))
        // Allowed, it runs; with no completion check its outcome stays unverified.
        #expect(allowed.status == .needsHelp && allowed.verification == .unverified)
        #expect(d.performed.count == 1)
    }

    @Test func ignoredValueWriteFallsBackToTyping() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXIncrementor", "Breite:", value: "1500")] }
        d.react = { action, state in
            if case .type(let t) = action { state.elements[0].value = t; return .valueChanged }
            return nil
        }
        let p = Program(steps: [Step(id: 1, action: .set, target: Target(role: "AXIncrementor", label: "Breite"), text: "1060")])
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(p)])).run(GoalRequest(app: "Fake", goal: "width"))
        #expect(r.verification == .unverified && r.steps.allSatisfy { $0.outcome == "ok" }, "\(r.compactText)")
        let names = d.performed.map(FakeDesktop.name)
        // Cmd+A, the typing, then Tab to commit the number (a spin box applies it when focus leaves).
        #expect(names == ["setValue", "focus", "key", "type", "key"])
    }

    @Test func aSetWhoseValueDoesNotTakeFails() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXIncrementor", "Höhe:", value: "200")] }
        let p = Program(steps: [Step(id: 1, action: .set, target: Target(role: "AXIncrementor", label: "Höhe"), text: "600")])
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(p)]), maxReplans: 0).run(GoalRequest(app: "Fake", goal: "height"))
        #expect(r.status != .succeeded)
        #expect(r.summary.contains("shows \"200\""), "\(r.summary)")
    }
}

@Test func planScorePrefersShortProgramsWithoutSelfComputedValues() throws {
    let goal = "In Calculator, compute 1234 × 5678 − 91 and tell me the result."
    let observation = "e36 AXStaticText value=\"0\""
    let typed = try PlanDSL.parse("""
        1 press e16 -> changed e36
        2 type "1234*5678-91="
        done: changed e36
        """)
    let guessed = try PlanDSL.parse("""
        1 press e16
        2 type "1234*5678-91="
        done: value e36 "7009652"
        """)
    let pressed = try PlanDSL.parse((1...12).map { "\($0) press e2\($0 % 10)" }.joined(separator: "\n") + "\ndone: changed e36")
    #expect(PlanScore.best([pressed, guessed, typed], goal: goal, observation: observation) == typed)
    #expect(PlanScore.score(guessed, goal: goal, observation: observation) > PlanScore.score(typed, goal: goal, observation: observation) + 9)
    let echoed = try PlanDSL.parse("1 type \"1234\" -> value e36 \"1.234\"\ndone: value e36 \"1.234\"")
    #expect(PlanScore.score(echoed, goal: goal, observation: observation) == 1)
}

@Test func planScorePenalizesTypingIntoNonTextElements() throws {
    let observation = """
        window w1 "Rechner" focused main
              e13 AXScrollArea "Bearbeitungsfeld" @1450,606 210×42
              e20 AXTextField "Name" @10,10 100×20
        """
    let atArea = try PlanDSL.parse("1 type e13 \"12+3=\"\ndone: changed e34")
    let toWindow = try PlanDSL.parse("1 type \"12+3=\"\ndone: changed e34")
    let intoField = try PlanDSL.parse("1 type e20 \"Bob\"\ndone: value e20 \"Bob\"")
    #expect(PlanScore.score(atArea, goal: "g", observation: observation) == PlanScore.score(toWindow, goal: "g", observation: observation) + 5)
    #expect(PlanScore.score(intoField, goal: "g", observation: observation) == 1)
}

@Test func planScorePrefersDraftsThatCoverEveryGoalName() throws {
    let obs = "app: Editor (com.example.editor)\n  e1 AXGroup \"Draft\" @0,0 10×10\n  e2 AXGroup \"Notes\" @0,10 10×10"
    let goal = "Rename the item named Draft to Archive and the item named Notes to Inbox."
    let partial = try PlanDSL.parse("1 call \"Rename the item named Draft to Archive\"\ndone: exists @\"Archive\"")
    let full = try PlanDSL.parse("1 call \"Rename the item named Draft to Archive\"\n2 call \"Rename the item named Notes to Inbox\"\ndone: exists @\"Archive\" and exists @\"Inbox\"")
    #expect(PlanScore.uncovered(partial, goal: goal, observation: obs) == ["notes"])
    #expect(PlanScore.uncovered(full, goal: goal, observation: obs).isEmpty)
    #expect(PlanScore.best([partial, full], goal: goal, observation: obs) == full)
}

@Test func callStepsParseAndRoundTrip() throws {
    let p = try PlanDSL.parse("1 call \"Rename the item named A to B\"")
    #expect(p.steps[0].action == .call && p.steps[0].text == "Rename the item named A to B")
    #expect(PlanDSL.serialize(p).contains("1 call \"Rename the item named A to B\""))
}

@Test func aCallRunsTheStoredProcedureWithItsParameters() async throws {
    let d = FakeDesktop()
    d.mutate { $0.elements = [UIElement(ref: "e1", role: "AXTextArea", value: "", focused: true, windowRef: "w1")] }
    d.react = { action, state in
        if case .type(let t) = action { state.elements[0].value = (state.elements[0].value ?? "") + t; return .valueChanged }
        return nil
    }
    let memory = SkillMemory(directory: tempDir())
    let procedure = try PlanDSL.parse("template: Write {text} into the note\n1 type @AXTextArea \"{text}\"\ndone: value @AXTextArea \"{text}\"")
    memory.save(Skill(id: "s1", app: "com.example.fake", appVersion: nil, language: nil, template: "Write {text} into the note",
                      program: procedure, fingerprints: [:], uses: 2, successes: 2, created: Date(), lastUsed: Date()))
    let plan = try PlanDSL.parse("1 call \"Write Hello into the note\"\ndone: value @AXTextArea \"Hello\"")
    let planner = FakePlanner([.success(plan)])
    let r = await TaskEngine(desktop: d, planner: planner, memory: memory).run(GoalRequest(app: "Fake", goal: "Put Hello in the note"))
    #expect(r.status == .succeeded, "\(r.compactText)")
    #expect(d.state.elements[0].value == "Hello")
    #expect(planner.requests.first?.procedures.contains("Write {text} into the note") == true)
}

@Test func skillTemplatesMatchGoalsAsOtherHostsWordThem() {
    let template = "In TextEdit, create a new document with two lines: \"{first}\" and \"{second}\" Make only the first line bold, then save it as rich text (RTF) to {path}."
    let variants = [
        "In TextEdit, create a new document with two lines: \"Quarterly report\" and \"Revenue grew 12% in Q3.\" Make only the first line bold, then save it as rich text (RTF) to /tmp/report/report.rtf.",
        "Create a new document with two lines: \"Quarterly report\" and \"Revenue grew 12% in Q3.\" Make only the first line bold, then save it as rich text (RTF) to /tmp/report/report.rtf",
        "In TextEdit, create a new document with two lines:  “Quarterly report” and “Revenue grew 12% in Q3.” Make only the first line bold, then save it as rich text (RTF) to /tmp/report/report.rtf. ",
    ]
    for v in variants {
        let p = SkillMemory.extract(template: template, goal: v)
        #expect(p?["first"] == "Quarterly report", "\(v)")
        #expect(p?["second"] == "Revenue grew 12% in Q3.", "\(v)")
        #expect(p?["path"] == "/tmp/report/report.rtf", "\(v)")
    }
    let reworded = "Create a new document with exactly two lines: \"Quarterly report\" and \"Revenue grew 12% in Q3.\" Make only the first line bold, then save it as rich text (RTF) to /tmp/report/report.rtf."
    #expect(SkillMemory.extract(template: template, goal: reworded)?["second"] == "Revenue grew 12% in Q3.")
    #expect(SkillMemory.extract(template: template, goal: "In TextEdit, make the first line italic") == nil)
    let negated = "Create a new document with two lines: \"A\" and \"B\" Make not only the first line bold, then save it as rich text (RTF) to /tmp/x.rtf."
    #expect(SkillMemory.extract(template: template, goal: negated) == nil)
}

@Test func aQuotedPlaceholderAlsoMatchesTheValueWithoutItsQuotes() {
    // Planners drop the quotes when they restate a goal as a procedure call.
    let template = "In Editor, type \"{label}\" and save the document as {format} to {path}."
    let call = "In Editor, type Idea and save the document as HTML to /tmp/document/idea.html."
    #expect(SkillMemory.extract(template: template, goal: call) == ["label": "Idea", "format": "HTML", "path": "/tmp/document/idea.html"])
    #expect(SkillMemory.extract(template: template, goal: call.replacingOccurrences(of: "Idea", with: "\"Idea\""))?["label"] == "Idea")
}

@Test func progressNotesNameTheElementsEarlierStepsActedOn() {
    let fp = Fingerprint(role: "AXTextField", names: ["Breite"], identifier: nil, windowTitle: "Neues Dokument", relativeFrame: nil, item: nil)
    let done = TaskEngine.readable([(Step(id: 1, action: .set, target: Target(ref: "e657"), text: "{w}"), 7, false),
                                    (Step(id: 2, action: .menu, menu: ["Datei", "Neu"]), 8, false)],
                                   fingerprints: [7: fp], params: ["w": "400"])
    #expect(done == [#"set @AXTextField"Breite" "400""#, #"menu "Datei › Neu""#])
}
