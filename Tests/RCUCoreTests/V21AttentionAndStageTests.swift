import Foundation
import Testing
@testable import RCUCore

@Suite struct V21AttentionAndStageTests {
    @Test func attentionPolicyCombinesAndParses() {
        #expect(AttentionPolicy.parse("strict_background") == .strictBackground)
        #expect(AttentionPolicy.parse("background_first") == .backgroundFirst)
        #expect(AttentionPolicy.parse("foreground") == .foreground)
        #expect(AttentionPolicy.parse("nope") == nil)

        #expect(AttentionPolicy.foreground.mostRestrictive(with: .backgroundFirst) == .backgroundFirst)
        #expect(AttentionPolicy.backgroundFirst.mostRestrictive(with: .strictBackground) == .strictBackground)
        #expect(AttentionPolicy.strictBackground.mostRestrictive(with: .foreground) == .strictBackground)
    }

    @Test func attentionGateEnforcesStrictBackgroundAndBudgets() throws {
        let strict = AttentionGate(policy: .strictBackground)
        for res in AttentionResource.allCases {
            #expect(!strict.allows(res))
            #expect(throws: (any Error).self) {
                try strict.consume(res, reason: "test")
            }
        }

        let limited = AttentionGate(policy: .backgroundFirst, budget: AttentionBudget(foregroundActivations: 1, pasteboardChanges: 0))
        #expect(limited.allows(.foregroundActivation))
        try limited.consume(.foregroundActivation, reason: "first")
        #expect(!limited.allows(.foregroundActivation))
        #expect(throws: (any Error).self) {
            try limited.consume(.foregroundActivation, reason: "second")
        }
        #expect(limited.usage.foregroundActivations == 1)
        #expect(throws: (any Error).self) {
            try limited.consume(.pasteboardChange, reason: "blocked")
        }
    }

    @Test func attentionGateScopedCannotLoosenParentCeiling() {
        let parent = AttentionGate(policy: .strictBackground, budget: AttentionBudget(foregroundActivations: 0))
        let child = AttentionGate.scoped(policy: .foreground, budget: AttentionBudget(foregroundActivations: 5), parent: parent)
        #expect(child.policy == .strictBackground)
        #expect(child.budget.foregroundActivations == 0)

        let parentBudgeted = AttentionGate(policy: .backgroundFirst, budget: AttentionBudget(physicalCursorMoves: 2))
        let childBudgeted = AttentionGate.scoped(policy: .foreground, budget: AttentionBudget(physicalCursorMoves: 10), parent: parentBudgeted)
        #expect(childBudgeted.policy == .backgroundFirst)
        #expect(childBudgeted.budget.physicalCursorMoves == 2)
    }

    @Test func stageModeDefaultsOffInCIAndBench() {
        #expect(StageMode.fromEnvironment([:]) == .auto)
        #expect(StageMode.fromEnvironment(["CI": "1"]) == .off)
        #expect(StageMode.fromEnvironment(["RCU_BENCH": "1"]) == .off)
        #expect(StageMode.fromEnvironment(["CI": "1", StageMode.environmentVariable: "on"]) == .on)
        #expect(StageMode.fromEnvironment([StageMode.environmentVariable: "off"]) == .off)
    }

    @Test func stageHubRedactsMenuBadgeUnderStructuralDisclosure() {
        final class SpySink: StageSink, @unchecked Sendable {
            let lock = NSLock()
            var events: [StageEvent] = []
            func handle(_ event: StageEvent) { lock.withLock { events.append(event) } }
            func prepareForegroundGesture(_ envelope: ScreenRect) async {}
            func finishForegroundGesture() {}
        }
        let hub = StageHub()
        let spy = SpySink()
        hub.setSink(spy)

        let g1 = hub.allocateGeneration()
        let g2 = hub.allocateGeneration()
        #expect(g2 > g1)

        hub.setDisclosure(.full)
        hub.emitMenuAction(opGen: g1, path: ["File", "Export…"], windowId: 7)
        hub.setDisclosure(.structural)
        hub.emitMenuAction(opGen: g2, path: ["File", "Export Secret.pdf"], windowId: 7)

        let captured = spy.lock.withLock { spy.events }
        #expect(captured.count == 2)
        if case .menuAction(_, let label1, _) = captured[0] { #expect(label1 == "File › Export…") } else { Issue.record("expected menuAction") }
        if case .menuAction(_, let label2, _) = captured[1] { #expect(label2 == "Menu action") } else { Issue.record("expected redacted menuAction") }
    }
}
