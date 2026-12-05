import Foundation
import Testing
@testable import RCUCore

@Suite struct Wave43DragScrollTests {
    private func parseIssue(_ text: String) -> String? {
        do { _ = try PlanDSL.parse(text); return nil } catch { return "\(error)" }
    }

    @Test func hoverParsesOptionalDwellAndRoundTrips() throws {
        let p = try PlanDSL.parse("""
            1 hover e5
            2 hover e5 600
            3 hover e5 0
            4 hover m3 150
            5 hover e5 600ms
            6 hover e5 1.5s
            7 hover e5 10000 -> exists @AXPopover within 2s
            """)
        #expect(p.steps.count == 7)
        #expect(p.steps[0].action == .hover && p.steps[0].target == Target(ref: "e5") && p.steps[0].amount == nil)
        #expect(p.steps[1].amount == 600)
        #expect(p.steps[2].amount == 0)
        #expect(p.steps[3].target == Target(ref: "m3") && p.steps[3].amount == 150)
        #expect(p.steps[4].amount == 600)
        #expect(p.steps[5].amount == 1500)
        #expect(p.steps[6].amount == 10_000 && p.steps[6].expect == .exists(Target(role: "AXPopover")) && p.steps[6].timeoutMs == 2_000)

        #expect(PlanDSL.serialize(p.steps[0]) == "1 hover e5")
        #expect(PlanDSL.serialize(p.steps[1]) == "2 hover e5 600")
        #expect(PlanDSL.serialize(p.steps[2]) == "3 hover e5 0")
        #expect(PlanDSL.serialize(p.steps[3]) == "4 hover m3 150")
        #expect(PlanDSL.serialize(p.steps[6]) == "7 hover e5 10000 -> exists @AXPopover within 2000ms")

        let reparsed = try PlanDSL.parse(PlanDSL.serialize(p))
        #expect(reparsed == p)
    }

    @Test(arguments: [
        ("1 hover e5 -50", "hover takes a time from 0 to 10000 ms"),
        ("1 hover e5 -1ms", "hover takes a time from 0 to 10000 ms"),
        ("1 hover e5 10001", "hover takes a time from 0 to 10000 ms"),
        ("1 hover e5 15s", "hover takes a time from 0 to 10000 ms"),
        ("1 hover e5 nan", "hover takes a time from 0 to 10000 ms"),
        ("1 hover e5 inf", "hover takes a time from 0 to 10000 ms"),
        ("1 hover e5 with shift", "unexpected with"),
        ("1 hover e5 600 with shift", "unexpected with"),
        ("1 hover e5 600 extra", "unexpected extra"),
    ])
    func hoverRejectsNegativeOverflowAndTrailingTokens(_ text: String, _ expectedReason: String) {
        let issue = parseIssue(text)
        #expect(issue?.contains(expectedReason) == true, "got: \(issue ?? "accepted")")
    }

    @Test func storedHoverStepsEnforceAdmissionBounds() {
        let valid = Program(steps: [
            Step(id: 1, action: .hover, target: Target(ref: "e5")),
            Step(id: 2, action: .hover, target: Target(ref: "e5"), amount: 0),
            Step(id: 3, action: .hover, target: Target(ref: "e5"), amount: 10_000),
        ])
        #expect(PlanDSL.stepIssues(valid).isEmpty)

        for bad in [-1.0, 10_001.0, .nan, .infinity, -.infinity] {
            let p = Program(steps: [Step(id: 1, action: .hover, target: Target(ref: "e5"), amount: bad)])
            #expect(PlanDSL.stepIssues(p).first?.contains("step 1: hover takes a time from 0 to 10000 ms") == true,
                    "expected rejection for \(bad)")
        }
    }

    @Test func hoverDwellMsDefaultsAndClamps() {
        #expect(TaskEngine.hoverDwellMs(Step(id: 1, action: .hover, target: Target(ref: "e5"))) == 300)
        #expect(TaskEngine.hoverDwellMs(Step(id: 1, action: .hover, target: Target(ref: "e5"), amount: 0)) == 0)
        #expect(TaskEngine.hoverDwellMs(Step(id: 1, action: .hover, target: Target(ref: "e5"), amount: 600)) == 600)
        #expect(TaskEngine.hoverDwellMs(Step(id: 1, action: .hover, target: Target(ref: "e5"), amount: 10_000)) == 10_000)
        #expect(TaskEngine.hoverDwellMs(Step(id: 1, action: .hover, target: Target(ref: "e5"), amount: 50_000)) == 10_000)
        #expect(TaskEngine.hoverDwellMs(Step(id: 1, action: .hover, target: Target(ref: "e5"), amount: -50)) == 0)
        #expect(TaskEngine.hoverDwellMs(Step(id: 1, action: .hover, target: Target(ref: "e5"), amount: .nan)) == 300)
        #expect(TaskEngine.hoverDwellMs(Step(id: 1, action: .hover, target: Target(ref: "e5"), amount: .infinity)) == 300)
    }

    @Test func hoverDwellWakesImmediatelyOnSignalRevocation() async {
        let ctx = OperationContext()
        let start = DispatchTime.now()
        let revoker = Task {
            try? await Task.sleep(nanoseconds: 30_000_000)
            ctx.signal.revoke("deadline")
        }
        await #expect(throws: DesktopError.self) {
            try await OperationContext.$current.withValue(ctx) {
                try await TaskEngine.sleepCancellable(ms: 10_000)
            }
        }
        revoker.cancel()
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        #expect(elapsedMs < 1_000, "revoked sleep took \(elapsedMs) ms")
    }

    @Test func hoverStepExecutesWithExplicitAndZeroDwell() async throws {
        let desktop = FakeDesktop()
        desktop.mutate { s in
            s.elements = [el("e1", "AXButton", "Info")]
        }
        let engine = TaskEngine(desktop: desktop, planner: FakePlanner([]), memory: SkillMemory(directory: tempDir()))

        // Explicit 0 ms dwell executes immediately without sleeping.
        let pZero = try PlanDSL.parse("1 hover e1 0")
        let t0 = DispatchTime.now()
        let rZero = await engine.run(program: pZero, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        let msZero = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
        #expect(rZero.status == .completed, "\(rZero.compactText)")
        #expect(desktop.performed.contains { if case .hover(_, dwellMs: 0) = $0 { return true }; return false })
        #expect(msZero < 1_000, "hover e1 0 took \(msZero) ms")

        // Explicit 60 ms dwell waits for the requested dwell before completing.
        let pDwell = try PlanDSL.parse("1 hover e1 60")
        let t1 = DispatchTime.now()
        let rDwell = await engine.run(program: pDwell, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        let msDwell = Double(DispatchTime.now().uptimeNanoseconds - t1.uptimeNanoseconds) / 1e6
        #expect(rDwell.status == .completed, "\(rDwell.compactText)")
        #expect(msDwell >= 45, "hover e1 60 finished too early at \(msDwell) ms")
    }
}
