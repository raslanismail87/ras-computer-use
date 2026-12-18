import Foundation
@testable import RCUCore
import Testing

@Suite struct ActionCriticExecutionTests {
    @Test func lastNativeStrokeAndMixedActions() async throws {
        let desktop = FakeDesktop()
        desktop.mutate { $0.windows[0].windowId = 78 }
        let engine = TaskEngine(desktop: desktop, planner: nil)
        let program = try PlanDSL.parse("""
        1 click w1@(0.1,0.1)
        2 draw w1 "M 50 50 L 100 100 M 500 300 L 600 400" box=0,0,800,600
        3 key escape
        """)
        let result = await engine.run(program: program, request: GoalRequest(app: "Fake", goal: "act", delivery: .foreground, explicit: true))
        #expect(result.status == .completed, "\(result.summary)")
        #expect(result.executedDrawStrokeCount == 2)
        #expect(result.executedOtherMutatingCount == 2)
        #expect(result.lastDrawWindowId == 78)
        #expect(result.lastDrawAppPid == desktop.app.pid)
        #expect(!result.hasUncertainReceipt)
        let bounds = try #require(result.lastStrokeBounds)
        let union = try #require(result.strokeBounds)
        #expect(bounds.minX >= 499 && bounds.minY >= 299)
        #expect(union.minX <= 51 && union.minY <= 51)
        #expect(bounds.maxX == union.maxX && bounds.maxY == union.maxY)
        let decoded = try JSONDecoder().decode(GoalResult.self, from: JSONEncoder().encode(result))
        #expect(decoded.lastStrokeBounds == bounds && decoded.executedDrawStrokeCount == 2)
    }

    @Test func skippedDrawAndDragAreNotDrawEvidence() async throws {
        let desktop = FakeDesktop()
        desktop.mutate { $0.windows[0].windowId = 78 }
        let program = try PlanDSL.parse("""
        1 if exists @AXButton"Missing" : draw w1 "M 50 50 L 100 100"
        2 drag w1@(0.3,0.3) w1@(0.6,0.6)
        """)
        let result = await TaskEngine(desktop: desktop, planner: nil).run(
            program: program, request: GoalRequest(app: "Fake", goal: "act", delivery: .foreground, explicit: true))
        #expect(result.status == .completed, "\(result.summary)")
        #expect(result.executedDrawStrokeCount == 0 && result.lastDrawWindowId == nil)
        #expect(result.executedOtherMutatingCount == 1)
        #expect(result.lastStrokeBounds != nil && result.lastStrokeBounds == result.strokeBounds)
    }

    @Test func uncertaintySurvivesLaterStep() async throws {
        let desktop = FakeDesktop()
        desktop.mutate { $0.windows[0].windowId = 78 }
        desktop.backgroundUncertain = ["draw"]
        let program = try PlanDSL.parse("""
        1 draw w1 "M 10 10 L 100 100"
        2 hover w1@(0.8,0.8) 0
        """)
        let result = await TaskEngine(desktop: desktop, planner: nil).run(
            program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(result.status == .completed, "\(result.summary)")
        #expect(result.execution?.hasUncertainReceipt == true)
        #expect(result.executedOtherMutatingCount == 0)
    }
}
