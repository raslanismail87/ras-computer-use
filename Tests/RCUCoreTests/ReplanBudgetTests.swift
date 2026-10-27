import Foundation
import Testing
@testable import RCUCore

@Suite struct ReplanBudgetTests {
    static func missing() -> Step { Step(id: 2, action: .press, target: Target(role: "AXButton", label: "Missing")) }

    @Test func aRunStuckInOneStateStopsAfterTheBudget() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Next")] }
        let planner = FakePlanner((0..<10).map { _ in .success(Program(steps: [Self.missing()])) })
        let result = await TaskEngine(desktop: d, planner: planner).run(GoalRequest(app: "Fake", goal: "finish the wizard"))
        #expect(result.status == .needsHelp)
        #expect(planner.calls == 3)
    }

    @Test func roundsThatFollowProgressGetMoreRoomWithinACap() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = (1...20).map { el("e\($0)", "AXButton", "Page \($0)") } }
        d.react = { action, state in
            guard case .press(let h) = action else { return nil }
            state.elements.append(el("e\(state.elements.count + 1)", "AXStaticText", "Opened \(h.ref)"))
            return .layoutChanged
        }
        // Every plan opens a page the earlier ones did not, then names a control that never appears: each time the run
        // looks at the new page again, up to the cap.
        let planner = FakePlanner((1...20).map { i in
            .success(Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e\(i)"),
                                          expect: .exists(Target(role: "AXStaticText", label: "Opened e\(i)"))), Self.missing()]))
        })
        let result = await TaskEngine(desktop: d, planner: planner).run(GoalRequest(app: "Fake", goal: "finish the wizard"))
        #expect(result.status == .needsHelp)
        #expect(planner.calls == 1 + TaskEngine.maxContinuations)
    }

    @Test func aFixedProgramNeverReplans() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Next")] }
        let planner = FakePlanner([.success(Program(steps: [Self.missing()]))])
        _ = await TaskEngine(desktop: d, planner: planner).run(program: Program(steps: [Self.missing()]), request: GoalRequest(app: "Fake", goal: "x"))
        #expect(planner.calls == 0)
    }

    @Test func aTieThatNoVisualChoiceCanBreakIsReportedWithItsCandidates() async {
        let d = FakeDesktop()
        let s = snap([el("e1", "AXButton", "Als PNG exportieren"), el("e2", "AXButton", "PNG in die Zwischenablage kopieren")])
        let grounder = FakeGrounder()
        grounder.chooseError = ModelError.unauthorized
        do {
            _ = try await Resolver(desktop: d, grounder: grounder).resolve(Target(role: "AXButton", label: "PNG"), in: s, app: d.app)
            Issue.record("a tie must not resolve")
        } catch let ResolveError.ambiguous(text) {
            #expect(text.contains("e1") && text.contains("e2") && text.contains("name one by its ref") && text.contains("no visual choice"))
        } catch {
            Issue.record("expected the tie, got \(error)")
        }
    }
}
