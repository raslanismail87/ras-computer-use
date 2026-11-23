import Foundation
import Testing
@testable import RCUCore

/// A plan made from a new screen is cut short only by steps that repeat work already done on the same elements: a ref
/// numbers the snapshot it was read from, so the same ref in a later snapshot may name something else.
@Suite struct EngineRepeatTests {
    static func snapshot(_ elements: [UIElement]) -> Snapshot {
        Snapshot(id: 1, app: FakeDesktop().app, windows: [WindowInfo(ref: "w1", title: "Main", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600))],
                 elements: elements, focusedRef: nil, truncated: false, durationMs: 0)
    }

    @Test func aRefOfANewScreenIsNotTakenForTheElementAnOldOneNumberedAlike() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Next")] }
        d.react = { action, state in
            guard case .press(let h) = action, h.ref == "e1" else { return nil }
            if state.elements[0].role == "AXButton" {
                state.elements = [el("e1", "AXCheckBox", "Agree", value: "0"), el("e2", "AXTextField", "Name", value: "")]
            } else {
                state.elements[0].value = "1"
            }
            return .valueChanged
        }
        let first = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"))], next: "agree and enter the name Bob")
        let second = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1")), Step(id: 2, action: .set, target: Target(ref: "e2"), text: "Bob")],
                             doneWhen: .all([.valueEquals(Target(ref: "e1"), "1"), .valueEquals(Target(ref: "e2"), "Bob")]))
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(first), .success(second)]))
            .run(GoalRequest(app: "Fake", goal: "Go to the next page, agree and enter the name Bob"))
        #expect(r.status == .succeeded, "\(r.compactText)")
        #expect(d.performed.filter { if case .press = $0 { return true }; return false }.count == 2, "\(d.performed)")
    }

    @Test func aRefThatNamesTheElementAlreadyPressedIsARepeat() {
        let button = el("e3", "AXButton", "New")
        let pressed = Step(id: 1, action: .press, target: Target(ref: "e3"))
        let before = Self.snapshot([el("e1", "AXStaticText", "Title"), button])
        let done = [TaskEngine.comparable(pressed, target: TaskEngine.subject(Target(ref: "e3"), in: before), destination: nil)!]
        // The new snapshot numbers the same button e7.
        var moved = button
        moved.ref = "e7"
        let after = Self.snapshot([el("e1", "AXStaticText", "Title"), el("e2", "AXTextField", "Name"), el("e3", "AXButton", "Delete"), moved])
        let restart = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e7")), Step(id: 2, action: .type, text: "Hi")])
        #expect(TaskEngine.restartedPrefix(restart, completed: done, planning: after) == 1)
        let other = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e3")), Step(id: 2, action: .type, text: "Hi")])
        #expect(TaskEngine.restartedPrefix(other, completed: done, planning: after) == 0, "e3 is now another element")
        #expect(TaskEngine.restartedPrefix(other, completed: done) == 0, "a ref read in no known snapshot names nothing")
    }

    @Test func aRepeatedTailIsFoundByWhatItsRefsName() {
        let field = el("e4", "AXTextField", "Name")
        let before = Self.snapshot([field])
        let click = Step(id: 1, action: .click, target: Target(ref: "e4"))
        let done = [TaskEngine.comparable(click, target: TaskEngine.subject(Target(ref: "e4"), in: before), destination: nil)!]
        var renumbered = field
        renumbered.ref = "e9"
        let after = Self.snapshot([el("e4", "AXButton", "OK"), renumbered])
        let resumes = Program(steps: [Step(id: 1, action: .click, target: Target(ref: "e9")), Step(id: 2, action: .type, text: "Bob")])
        #expect(TaskEngine.repeatedTail(resumes, completed: done, failed: "", planning: after) == 1)
        let elsewhere = Program(steps: [Step(id: 1, action: .click, target: Target(ref: "e4")), Step(id: 2, action: .type, text: "Bob")])
        #expect(TaskEngine.repeatedTail(elsewhere, completed: done, failed: "", planning: after) == 0)
    }

    @Test func aStepALaterRoundWritesByLabelIsTheStepAnEarlierRoundWroteByRef() {
        let bold = el("e22", "AXCheckBox", "Bold", value: "1")
        let before = Self.snapshot([el("e1", "AXTextArea", "Text"), bold])
        let pressed = Step(id: 3, action: .press, target: Target(ref: "e22"))
        let done = [TaskEngine.comparable(pressed, target: TaskEngine.subject(Target(ref: "e22"), in: before), destination: nil)!]
        // The replan was shown `press @AXCheckBox"Bold"` and copies it: pressing it again would take the bold off.
        var renumbered = bold
        renumbered.ref = "e30"
        let after = Self.snapshot([el("e1", "AXTextArea", "Text"), el("e29", "AXCheckBox", "Italic", value: "0"), renumbered])
        let copied = Program(steps: [Step(id: 1, action: .press, target: Target(role: "AXCheckBox", label: "Bold")),
                                     Step(id: 2, action: .press, target: Target(role: "AXCheckBox", label: "Italic"))])
        #expect(TaskEngine.restartedPrefix(copied, completed: done, planning: after) == 1)
        // A label that finds two equally good elements names neither.
        var twin = renumbered
        twin.ref = "e31"
        twin.frame = ScreenRect(x: 300, y: 300, width: 20, height: 20)
        let tied = Self.snapshot([el("e1", "AXTextArea", "Text"), renumbered, twin])
        #expect(TaskEngine.restartedPrefix(copied, completed: done, planning: tied) == 0)
    }

    @Test func aLaterRoundIsShownThePreviousProgramByWhatItsRefsNamed() throws {
        let window = WindowInfo(ref: "w1", title: "Main", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600))
        let planned = Snapshot(id: 1, app: FakeDesktop().app, windows: [window],
                               elements: [el("e1", "AXCheckBox", "Grid", value: "0"), el("e2", "AXCheckBox", "Snap", value: "0")],
                               focusedRef: nil, truncated: false, durationMs: 0)
        let program = TaskEngine.anchored(try PlanDSL.parse("1 click e1 -> value e1 \"1\"\n2 drag e2 e1\n3 click w1@(0.5,0.5)\ndone: value e2 \"1\""), in: planned)
        let shown = PlanDSL.serialize(TaskEngine.described(program, in: planned))
        #expect(shown.contains("1 click @AXCheckBox\"Grid\" -> value @AXCheckBox\"Grid\" \"1\""), "\(shown)")
        #expect(shown.contains("2 drag @AXCheckBox\"Snap\" @AXCheckBox\"Grid\""), "\(shown)")
        #expect(shown.contains("3 click w1@(0.5,0.5)") && shown.contains("done: value @AXCheckBox\"Snap\" \"1\""), "\(shown)")
        // A later snapshot that numbers the toggles the other way round does not change what the checks named.
        let later = Snapshot(id: 2, app: FakeDesktop().app, windows: [window],
                             elements: [el("e1", "AXCheckBox", "Snap", value: "0"), el("e2", "AXCheckBox", "Grid", value: "0")],
                             focusedRef: nil, truncated: false, durationMs: 0)
        #expect(PlanDSL.serialize(TaskEngine.described(program, in: later)).contains("done: value @AXCheckBox\"Snap\" \"1\""))
    }

    @Test func aReplanIsToldTheFailedStepAndThePreviousProgramByName() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Export"), el("e2", "AXButton", "Share")] }
        let first = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"), expect: .windowAppears("Export"))])
        let planner = FakePlanner([.success(first), .success(Program(steps: [Step(id: 1, action: .escalate, text: "stop")]))])
        _ = await TaskEngine(desktop: d, planner: planner).run(GoalRequest(app: "Fake", goal: "Export the drawing"))
        let replan = planner.requests.dropFirst().first
        let previous = replan?.previous.map(PlanDSL.serialize) ?? ""
        #expect(previous.contains("press @AXButton\"Export\"") && !previous.contains("press e1"), "\(previous)")
        #expect(replan?.failure?.contains("press @AXButton\"Export\"") == true, "\(replan?.failure ?? "no failure")")
    }
}
