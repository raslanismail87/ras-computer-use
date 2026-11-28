import Testing
@testable import RCUCore

/// Runs that click the same control round after round, and controls scrolled out of their window (a settings pane taller
/// than its window lists its lower buttons below the window's edge).
@Suite struct CirclingAndOutOfViewTests {
    func pane() -> FakeDesktop {
        let d = FakeDesktop()
        d.mutate {
            $0.elements = [el("e1", "AXButton", "Sharing", frame: ScreenRect(x: 100, y: 900, width: 300, height: 40)),
                           el("e2", "AXRow", "Screen Saver", frame: ScreenRect(x: 10, y: 100, width: 200, height: 24)),
                           el("e3", "AXStaticText", "Clock", value: "0", frame: ScreenRect(x: 10, y: 10, width: 60, height: 20))]
        }
        return d
    }

    @Test func aControlOutsideItsWindowIsPressedNotClickedWhereThePointerWouldMiss() async {
        let d = pane()
        let program = Program(steps: [Step(id: 1, action: .click, target: Target(ref: "e1"))])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(d.performed.contains { if case .press = $0 { return true }; return false })
        #expect(!d.performed.contains { if case .click = $0 { return true }; return false })
    }

    @Test func pointerInputAtAControlOutsideItsWindowAsksForScrolling() async {
        let d = pane()
        let program = Program(steps: [Step(id: 1, action: .dclick, target: Target(ref: "e1"))])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(r.status != .completed && r.summary.contains("scroll it into view first"), "\(r.compactText)")
        #expect(!d.performed.contains { if case .click = $0 { return true }; return false })
    }

    @Test func clickingTheSameControlRoundAfterRoundStopsAsStuck() async {
        let d = pane()
        // Every click changes something that is not the goal (a clock), so no two screens look alike.
        d.react = { action, state in
            guard case .click = action else { return nil }
            state.elements[2].value = String((Int(state.elements[2].value ?? "0") ?? 0) + 1)
            return .valueChanged
        }
        let again = Program(steps: [Step(id: 1, action: .click, target: Target(role: "AXRow", label: "Screen Saver"))], next: "open the screen saver options")
        let planner = FakePlanner(Array(repeating: .success(again), count: 20))
        let r = await TaskEngine(desktop: d, planner: planner).run(GoalRequest(app: "Fake", goal: "Start the screen saver after three hours"))
        #expect(r.status == .needsHelp, "\(r.compactText)")
        let clicks = d.performed.filter { if case .click = $0 { return true }; return false }.count
        #expect(clicks <= 5, "clicks: \(clicks)")
        #expect(planner.requests.last?.continuation?.contains("reach it another way") == true)
    }

    @Test func circlingCountsRepeatedClicksAndPressesOnly() {
        #expect(TaskEngine.circling(["click @\"A\"", "click @\"B\"", "click @\"A\""]) == nil)
        #expect(TaskEngine.circling(["click @\"A\"", "click @\"B\"", "click @\"A\"", "click @\"A\""]) == 3)
        #expect(TaskEngine.circling(["scroll @\"List\" 3", "scroll @\"List\" 3", "scroll @\"List\" 3"]) == nil)
        #expect(TaskEngine.circling(["key down", "key down", "key down"]) == nil)
        #expect(TaskEngine.circling(["press @\"Next\"", "press @\"Next\"", "press @\"Next\""]) == 3)
    }
}
