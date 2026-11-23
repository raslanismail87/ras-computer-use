import Foundation
import Testing
@testable import RCUCore

/// A program the caller wrote (`act`): carried out as written, reported for what it is, and cleaned up after.
@Suite struct CallerProgramTests {
    static func canvas(_ d: FakeDesktop) {
        d.mutate {
            $0.windows = [WindowInfo(ref: "w1", title: "Drawing", role: "AXWindow", frame: ScreenRect(x: 100, y: 50, width: 800, height: 600), isMain: true, isFocused: true)]
            $0.elements = [el("e1", "AXGroup", "Canvas", frame: ScreenRect(x: 200, y: 100, width: 400, height: 300)), el("e2", "AXButton", "Pencil")]
        }
    }

    static func strokes(_ d: FakeDesktop) -> [Stroke] {
        d.performed.flatMap { action -> [Stroke] in
            if case .draw(let strokes, _, _) = action { return strokes }
            return []
        }
    }

    @Test func aProgramThatNamesNoOutcomeEndsCompletedNotSucceeded() async {
        let d = FakeDesktop()
        Self.canvas(d)
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e2"))]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(r.verification == .unverified)
    }

    /// "Next" changes the page, but not into the window the step expects; "Done" is still there to press.
    static func wizard(_ d: FakeDesktop) {
        d.mutate { $0.elements = [el("e1", "AXButton", "Next"), el("e2", "AXButton", "Done"), el("e3", "AXStaticText", "Page", value: "1")] }
        d.react = { action, state in
            guard case .press(let h) = action, h.ref == "e1" else { return nil }
            state.elements[2].value = "2"
            return .valueChanged
        }
    }

    static func presses(_ d: FakeDesktop, _ ref: String) -> Int {
        d.performed.filter { if case .press(let h) = $0 { return h.ref == ref }; return false }.count
    }

    @Test func aStepWhoseExpectationFailsStopsTheProgramEvenWhenTheAppReacted() async {
        let d = FakeDesktop()
        Self.wizard(d)
        let program = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"), expect: .windowAppears("Step 2"), timeoutMs: 300),
                                      Step(id: 2, action: .press, target: Target(ref: "e2"))])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(r.status == .needsHelp, "\(r.compactText)")
        #expect(r.summary.contains("step 1 failed"), "\(r.summary)")
        #expect(Self.presses(d, "e2") == 0)
    }

    @Test func aStepWhoseExpectationFailsStopsTheProgramBeforeItsCompletionCheck() async {
        let d = FakeDesktop()
        Self.wizard(d)
        let program = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"), expect: .windowAppears("Step 2"), timeoutMs: 300)],
                              doneWhen: .valueEquals(Target(ref: "e3"), "2"))
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(r.status == .needsHelp, "\(r.compactText)")
    }

    @Test func aHandlerStepWhoseExpectationFailsStopsTheProgram() async {
        let d = FakeDesktop()
        Self.wizard(d)
        d.mutate { $0.windows.append(WindowInfo(ref: "w2", title: "Notice", role: "AXWindow", frame: ScreenRect(x: 300, y: 300, width: 200, height: 100))) }
        let handler = Handler(when: .windowAppears("Notice"),
                              steps: [Step(id: 1, action: .press, target: Target(ref: "e1"), expect: .windowAppears("Step 2"), timeoutMs: 300),
                                      Step(id: 2, action: .press, target: Target(ref: "e2"))])
        let program = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e2"))], handlers: [handler])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(r.status == .needsHelp, "\(r.compactText)")
        #expect(Self.presses(d, "e2") == 0)
    }

    @Test func aProgramWithAProvenOutcomeSucceeds() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXCheckBox", "Bold", value: "0")] }
        d.react = { action, state in
            guard case .press = action else { return nil }
            state.elements[0].value = "1"
            return .valueChanged
        }
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"))], doneWhen: .valueEquals(Target(ref: "e1"), "1")),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(r.status == .succeeded, "\(r.compactText)")
    }

    @Test func aDrawingIsMappedIntoItsTargetAndNeverLeavesIt() async {
        let d = FakeDesktop()
        Self.canvas(d)
        // The figure's box is 0…100; the last point lies far outside it.
        let step = Step(id: 1, action: .draw, target: Target(ref: "e1"), text: "0,0 100,100 400,50")
        let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [step]), request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        let points = Self.strokes(d).flatMap(\.points)
        // The three corners are there; a hand moving at its speed limit puts more samples on the long way between them.
        #expect(points.count >= 3, "\(r.compactText)")
        let frame = ScreenRect(x: 200, y: 100, width: 400, height: 300)
        #expect(points.allSatisfy { $0.x >= frame.x && $0.x <= frame.x + frame.width && $0.y >= frame.y && $0.y <= frame.y + frame.height }, "\(points)")
        // The box keeps its proportions inside the 400 × 300 canvas: 100 units are 300 points, centred.
        #expect(abs((points.first?.x ?? 0) - 250) < 1.5 && abs((points.first?.y ?? 0) - 100) < 1.5, "\(points)")
    }

    @Test func aDrawingWithoutATargetIsRefused() async {
        let d = FakeDesktop()
        Self.canvas(d)
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .draw, text: "0,0 10,10")]), request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(Self.strokes(d).isEmpty && r.status != .completed && r.status != .succeeded, "\(r.compactText)")
    }

    @Test func pastedTextGoesOutAsOnePaste() async {
        let d = FakeDesktop()
        var area = el("e1", "AXTextArea", "Text", value: "")
        area.focused = true
        d.mutate { $0.elements = [area] }
        let table = "Item\tQty\nApples\t3\nPears\t5"
        _ = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .paste, text: table)]), request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        let pasted = d.performed.compactMap { action -> String? in
            if case .paste(let text) = action { return text }
            return nil
        }
        #expect(pasted == [table])
        #expect(!d.performed.contains { if case .type = $0 { return true }; return false })
    }

    @Test func aKeyStillHeldWhenTheProgramStopsEarlyIsLetGo() async {
        let d = FakeDesktop()
        Self.canvas(d)
        // The step between the hold and its release fails: the release in the program is never reached.
        let program = Program(steps: [Step(id: 1, action: .keydown, text: "shift"), Step(id: 2, action: .click, target: Target(ref: "e404")),
                                      Step(id: 3, action: .keyup, text: "shift")])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        let keys = d.performed.compactMap { action -> String? in
            switch action {
            case .keyDown(let k): return "down \(k)"
            case .keyUp(let k): return "up \(k)"
            default: return nil
            }
        }
        #expect(keys == ["down shift", "up shift"], "\(keys) \(r.compactText)")
        #expect(r.status != .completed && r.status != .succeeded)
    }

    @Test func aHoldWithoutItsReleaseIsNotRun() async {
        let d = FakeDesktop()
        Self.canvas(d)
        let program = Program(steps: [Step(id: 1, action: .keydown, text: "shift"), Step(id: 2, action: .press, target: Target(ref: "e2"))])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(d.performed.isEmpty && r.status != .completed, "\(r.compactText)")
    }

    @Test func theAppIsHandedBackHoweverTheRunEnds() async {
        let ok = FakeDesktop()
        Self.canvas(ok)
        _ = await TaskEngine(desktop: ok, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e2"))]), request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(ok.settled == 1)
        let failing = FakeDesktop()
        Self.canvas(failing)
        let r = await TaskEngine(desktop: failing, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e404"))]), request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(failing.settled == 1 && r.status != .completed, "\(r.compactText)")
    }

    @Test func aLongProgramsStepsAreKeyedPastItsHandlers() throws {
        #expect(TaskEngine.stepKey(1) == 1 && TaskEngine.stepKey(999) == 999)
        // Handler h's steps take the keys (h + 1) * 1000 + id; a program may number its own steps up to the parser's limit.
        let handlerKeys = Set((0..<50).flatMap { h in (1...999).map { (h + 1) * 1000 + $0 } })
        let long = Set((1_000...PlanDSL.maxStepNumber).map(TaskEngine.stepKey))
        #expect(long.count == PlanDSL.maxStepNumber - 999 && long.isDisjoint(with: handlerKeys) && (long.max() ?? 0) < 100_000)
        let program = try PlanDSL.parse((1...2_000).map { "\($0) press e2" }.joined(separator: "\n"))
        #expect(program.steps.count == 2_000)
    }

    @Test func aKeyTheProgramReleasedItselfIsNotReleasedAgain() async {
        let d = FakeDesktop()
        Self.canvas(d)
        let program = Program(steps: [Step(id: 1, action: .keydown, text: "option"), Step(id: 2, action: .press, target: Target(ref: "e2")),
                                      Step(id: 3, action: .keyup, text: "option")])
        _ = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(d.performed.filter { if case .keyUp = $0 { return true }; return false }.count == 1)
    }

    @Test func aStepBudgetThatRunsOutEndsTheRunInsteadOfPlanningAgain() async {
        let d = FakeDesktop()
        Self.canvas(d)
        let steps = (1...6).map { Step(id: $0, action: .press, target: Target(ref: "e2")) }
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: steps), request: GoalRequest(app: "Fake", goal: "act", maxSteps: 3, explicit: true))
        #expect(d.performed.filter { if case .press = $0 { return true }; return false }.count == 3)
        #expect(r.status == .needsHelp, "\(r.compactText)")
    }

    @Test func aNamedInputIsShownToThePlannerByNameAndBeginningOnly() {
        let rows = (["Item\tQty\tPrice"] + (1...119).map { "Thing \($0)\t\($0)\t\($0).50" }).joined(separator: "\n")
        let preview = TaskEngine.inputPreview("rows", rows)
        #expect(preview.hasPrefix("rows = Item\\tQty\\tPrice…"))
        #expect(preview.hasSuffix("(120 lines)") && preview.count < 60)
        #expect(TaskEngine.inputPreview("title", "Quarterly report") == "title = Quarterly report (16 characters)")
    }
}

/// What the safety gate and the skill memory are told by the engine.
@Suite struct EngineBookkeepingTests {
    @Test func linesTypedIntoATextAreaOfADialogAreNotTakenForReturn() async {
        func dialog(_ role: String) -> FakeDesktop {
            let d = FakeDesktop()
            d.mutate { s in
                s.windows = [WindowInfo(ref: "w1", title: "Feedback", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 100, y: 100, width: 500, height: 400), isFocused: true, windowId: 2)]
                s.elements = [el("e1", role, "Description", value: "", frame: ScreenRect(x: 120, y: 140, width: 460, height: 200)),
                              el("e2", "AXButton", "Cancel", frame: ScreenRect(x: 380, y: 450, width: 80, height: 24)),
                              el("e3", "AXButton", "Submit", frame: ScreenRect(x: 480, y: 450, width: 80, height: 24))]
            }
            return d
        }
        let program = Program(steps: [Step(id: 1, action: .type, target: Target(ref: "e1"), text: "Line one\nLine two")])
        let area = dialog("AXTextArea")
        let typed = await TaskEngine(desktop: area, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "describe the problem"))
        #expect(typed.status != .needsConfirmation && !area.performed.isEmpty)
        let field = dialog("AXTextField")
        let gated = await TaskEngine(desktop: field, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "describe the problem"))
        #expect(gated.status == .needsConfirmation && field.performed.isEmpty)
    }

    @Test func aReplayThatFailsVerificationIsNotReplayedFirstAgain() async {
        let path = "/tmp/rcu-skill-memory/report.rtf", goal = "Save the report to \(path)"
        let memory = SkillMemory(directory: tempDir())
        memory.save(SkillMemoryTests.skill(goal, program: Program(steps: [Step(id: 1, action: .press, target: Target(label: "Save"))], doneWhen: .fileExists(path))))
        let silent = FakeDesktop()
        silent.mutate { $0.elements = [el("e1", "AXButton", "Save")] }
        let failed = await TaskEngine(desktop: silent, planner: nil, memory: memory).run(GoalRequest(app: "Fake", goal: goal))
        #expect(failed.status != .succeeded && failed.skill != nil)
        #expect(memory.match(goal: goal, app: silent.app, language: nil) == nil && memory.list().first?.demoted == true)
    }
}
