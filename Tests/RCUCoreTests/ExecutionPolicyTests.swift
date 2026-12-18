import Foundation
import Testing
@testable import RCUCore

@Suite struct ExecutionPolicyTests {
    @Test func deterministicReplayNeedsNoModel() async {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        for _ in 0..<2 {
            _ = await TaskEngine(desktop: dialogDesktop(), planner: FakePlanner([.success(dialogProgram())]), memory: SkillMemory(directory: dir))
                .run(GoalRequest(app: "Fake", goal: "Create document named Example"))
        }
        let planner = FakePlanner([])
        let result = await TaskEngine(desktop: dialogDesktop(), planner: planner, memory: SkillMemory(directory: dir))
            .run(GoalRequest(app: "Fake", goal: "Create document named Sample"))
        #expect(result.status == .succeeded, "\(result.compactText)")
        #expect(result.skill?.replayed == true)
        #expect(planner.calls == 0)
    }

    @Test func visualUncertaintyIsAcceptedConfirmedOrRefused() async {
        let snapshot = snap([el("e1", "AXButton", "Export"), el("e2", "AXButton", "Export")])
        let cases: [(Double, Double?, Bool)] = [(0.9, nil, true), (0.45, 0.9, true),
                                               (0.45, 0.2, false), (0.2, nil, false)]
        for (probability, confirmation, accepts) in cases {
            let desktop = FakeDesktop()
            let grounder = FakeGrounder()
            grounder.chooseIndex = 1
            grounder.probability = probability
            grounder.confirmAnswer = confirmation
            let resolved = try? await Resolver(desktop: desktop, grounder: grounder)
                .resolve(Target(role: "AXButton", label: "Export"), in: snapshot, app: desktop.app)
            #expect(accepts ? resolved?.0.element?.ref == "e2" : resolved == nil)
        }
    }
}
