import Foundation
import Testing
@testable import RCUModels
@testable import RCUCore

/// Planning half of the evaluation set: declared fixtures with expected outcomes, three samples each, under the
/// routing conditions they name. Latencies are the stubs' (no network), so elapsed times compare policies, not providers.
/// Part of `ClientTests`, whose serialized suite owns the shared HTTP stub.
extension ClientTests {
    static let evalSamples = 3
    static let evalGoal = "In TextEdit, save the document as /tmp/eval/out.txt"
    static let incomplete = #"{"choices":[{"message":{"content":"1 key cmd+s\ndone: file \"/tmp/eval/out.txt\""},"finish_reason":"stop"}],"usage":{"cost":0.0002}}"#
    static let complete = #"{"choices":[{"message":{"content":"1 key cmd+s -> exists @AXTextField\"Save As\"\n2 set @AXTextField\"Save As\" \"/tmp/eval/out.txt\"\n3 key return -> file \"/tmp/eval/out.txt\"\ndone: file \"/tmp/eval/out.txt\""},"finish_reason":"stop"}],"usage":{"cost":0.0002}}"#

    func evalClient() -> OpenRouterClient { client(fallback: true) }

    func measure(_ scenario: String, _ condition: String, expected: String, sample: Int, planner: MercuryPlanner,
                 check: (Program) -> Bool) async {
        let ctx = OperationContext(signal: OperationSignal())
        let started = Date()
        let result = try? await OperationContext.$current.withValue(ctx) {
            try await planner.plan(PlanRequest(goal: Self.evalGoal, observation: "app: TextEdit", sessionId: "eval",
                                               contract: GoalContract.derive(goal: Self.evalGoal, criterion: nil)))
        }
        let ms = Date().timeIntervalSince(started) * 1000
        let attempts = ctx.requests.attempts
        let known = attempts.compactMap(\.cost)
        let met = result.map { check($0.program) } ?? false
        EvalLog.record(scenario: scenario, condition: condition, sample: sample, expected: expected, met: met, elapsedMs: ms,
                       requests: attempts.count, knownCost: known.isEmpty ? nil : known.reduce(0, +),
                       unknownCostRequests: attempts.count - known.count)
        #expect(met, "\(scenario) / \(condition): \(expected)")
    }

    static func savesToOutput(_ p: Program) -> Bool { PlanScore.covers(PlanScore.executedText(p, observation: ""), "/tmp/eval/out.txt") }

    @Test func evaluationIncompletePlansAreRejectedAndReasked() async {
        for i in 0..<Self.evalSamples {
            StubProtocol.reset([.http(200, Self.incomplete), .http(200, Self.complete)])
            await measure("incomplete-plan rejection", "1 draft, re-ask once", expected: "the admitted plan saves to the output path", sample: i,
                          planner: MercuryPlanner(client: evalClient(), samples: 1, routing: .openRouter), check: Self.savesToOutput)
        }
    }

    @Test func evaluationPrimaryOutageFallsBackAndThenGoesDirect() async {
        for i in 0..<Self.evalSamples {
            let c = evalClient()
            let planner = MercuryPlanner(client: c, samples: 1)
            StubProtocol.reset([.http(401, #"{"error":{"code":401,"message":"User not found."}}"#), .http(200, Self.complete), .http(200, Self.complete)])
            await measure("primary outage (401)", "first round", expected: "a plan from the direct provider", sample: i, planner: planner, check: Self.savesToOutput)
            await measure("primary outage (401)", "next round (key held off)", expected: "straight to the direct provider", sample: i, planner: planner, check: Self.savesToOutput)
        }
    }

    @Test func evaluationSlowPrimaryUnderBothRoutingPolicies() async {
        for early in [true, false] {
            for i in 0..<Self.evalSamples {
                // Every OpenRouter request stays unanswered (the last reply repeats); the direct provider answers at once.
                StubProtocol.reset([], hosts: ["stub.local": [.pending], "inception.stub.local": [.http(200, Self.complete)]])
                await measure("slow primary (no answer)", early ? "direct provider joins at the first hedge" : "fallback after the primary fails",
                              expected: "a plan within the deadline", sample: i,
                              planner: MercuryPlanner(client: evalClient(), deadline: 1.2, samples: 3, hedgeAfterMs: 200, earlyFallback: early),
                              check: Self.savesToOutput)
            }
        }
    }
}
