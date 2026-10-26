import Foundation
import Testing
@testable import RCUCore

/// Execution half of the evaluation set: deterministic replay and visual uncertainty, three samples each.
@Suite struct EngineEvaluationSetTests {
    static let samples = 3

    @Test func evaluationDeterministicReplayNeedsNoModel() async {
        let dir = tempDir()
        _ = await TaskEngine(desktop: dialogDesktop(), planner: FakePlanner([.success(dialogProgram())]), memory: SkillMemory(directory: dir))
            .run(GoalRequest(app: "Fake", goal: "Create image named Heidi"))
        for i in 0..<Self.samples {
            let planner = FakePlanner([])
            let started = Date()
            let r = await TaskEngine(desktop: dialogDesktop(), planner: planner, memory: SkillMemory(directory: dir))
                .run(GoalRequest(app: "Fake", goal: "Create image named Sample\(i)"))
            let met = r.status == .succeeded && r.skill?.replayed == true && planner.calls == 0
            EvalLog.record(scenario: "deterministic replay", condition: "learned skill, new parameter", sample: i,
                           expected: "verified with no model call", met: met, elapsedMs: Date().timeIntervalSince(started) * 1000,
                           requests: planner.calls, knownCost: 0, unknownCostRequests: 0)
            #expect(met, "\(r.compactText)")
        }
    }

    @Test func evaluationVisualUncertaintyIsAcceptedConfirmedOrRefused() async {
        let s = snap([el("e1", "AXButton", "Export"), el("e2", "AXButton", "Export")])
        let cases: [(String, Double, Double?, Bool)] = [("choice p 0.9 (accept)", 0.9, nil, true), ("choice p 0.45, confirmed yes 0.9", 0.45, 0.9, true),
                                                       ("choice p 0.45, confirmed no 0.2", 0.45, 0.2, false), ("choice p 0.2 (reject)", 0.2, nil, false)]
        for (condition, p, confirm, accepts) in cases {
            for i in 0..<Self.samples {
                let d = FakeDesktop()
                let g = FakeGrounder()
                g.chooseIndex = 1
                g.probability = p
                g.confirmAnswer = confirm
                let started = Date()
                let resolved = try? await Resolver(desktop: d, grounder: g).resolve(Target(role: "AXButton", label: "Export"), in: s, app: d.app)
                let met = accepts ? resolved?.0.element?.ref == "e2" : resolved == nil
                EvalLog.record(scenario: "visual uncertainty (tie)", condition: condition, sample: i,
                               expected: accepts ? "the chosen control is used" : "the tie stays unresolved", met: met,
                               elapsedMs: Date().timeIntervalSince(started) * 1000, requests: g.chooseCalls + g.confirmCalls,
                               knownCost: nil, unknownCostRequests: g.chooseCalls + g.confirmCalls)
                #expect(met, "\(condition)")
            }
        }
    }
}
