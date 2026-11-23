import Foundation
import Synchronization
import Testing
@testable import RCUModels
@testable import RCUCore

extension ClientTests {
    static let judgeReply = #"{"answers":{"open":{"type":"noul","noul":0.9}},"usage":{}}"#

    @Test func theJudgeSendsNoImageWhileRemoteImagesAreDisabled() async throws {
        StubProtocol.reset([.http(200, Self.judgeReply)])
        let judge = DecisionJudge(client: client(), hedge: false, remoteImages: false)
        do {
            _ = try await judge.decide(state: [.text("Screenshot."), .jpeg(Data([0xFF, 0xD8]))], questions: [.yesNo("open", "A dialog is open.")], sessionId: "s")
            Issue.record("expected the judge to refuse")
        } catch ModelError.unavailable(let why) {
            #expect(why.contains("RCU_NO_REMOTE_IMAGES"))
        }
        #expect(StubProtocol.count == 0, "nothing was sent")
        let verdict = try await judge.decide(state: [.text("A dialog titled Save.")], questions: [.yesNo("open", "A dialog is open.")], sessionId: "s")
        #expect(verdict.answers["open"] == .yesNo(0.9), "a question about text alone still goes out")
    }

    @Test func aRequestRefusedWithForbiddenLeavesTheKeyAndOtherModelsAlone() async throws {
        let flagged = #"{"error":{"code":403,"message":"Input was flagged","metadata":{"reasons":["x"]}}}"#
        StubProtocol.reset([], hosts: [Self.openRouterHost: [.http(403, flagged)]])
        let client = client()
        let judge = DecisionJudge(client: client, hedge: false, remoteImages: true)
        do {
            _ = try await judge.decide(state: [.text("screen")], questions: [.yesNo("open", "A dialog is open.")], sessionId: "s")
            Issue.record("expected a refusal")
        } catch ModelError.unavailable(let why) {
            #expect(why.contains("flagged"), "the provider's own reason is reported")
        }
        #expect(!client.openRouterRejected, "one forbidden request says nothing about the key")
        #expect(client.standing(.openRouter, model: mercuryTestModel) == .usable)

        StubProtocol.reset([], hosts: [Self.openRouterHost: [.http(200, Self.okPlan)]])
        _ = try await ModelPlanner(client: client, samples: 1, routing: .openRouter, model: mercuryTestModel).plan(PlanRequest(goal: "g", observation: "o", sessionId: "s"))
        #expect(StubProtocol.count == 1, "the planner's request is sent")
    }

    @Test func aRateLimitLongerThanOneCallIsWaitedOutWithinTheRunsBudget() async throws {
        let limited = #"{"error":{"code":429,"message":"Rate limit reached"}}"#
        StubProtocol.reset([], hosts: [Self.openRouterHost: [.httpHeaders(429, limited, ["Retry-After": "1.5"]), .http(200, Self.okPlan)]])
        let planner = ModelPlanner(client: client(), deadline: 2, samples: 1, routing: .openRouter, hedgeAfterMs: 10_000, model: mercuryTestModel)
        let started = Date()
        let r = try await planner.plan(PlanRequest(goal: "g", observation: "o", sessionId: "s", remainingMs: 20_000))
        #expect(!r.program.steps.isEmpty)
        #expect(Date().timeIntervalSince(started) >= 1.4, "the limit was waited out")
        #expect(StubProtocol.count == 2)

        // Without the time for it, the limit ends the round as before.
        StubProtocol.reset([], hosts: [Self.openRouterHost: [.httpHeaders(429, limited, ["Retry-After": "30"]), .http(200, Self.okPlan)]])
        let quick = Date()
        await #expect(throws: ModelError.self) {
            _ = try await ModelPlanner(client: client(), deadline: 2, samples: 1, routing: .openRouter, model: mercuryTestModel)
                .plan(PlanRequest(goal: "g", observation: "o", sessionId: "s", remainingMs: 10_000))
        }
        #expect(Date().timeIntervalSince(quick) < 2 && StubProtocol.count == 1)
    }

    @Test func onlyOneDraftOfARoundWaitsOutARateLimitAndResends() async throws {
        let limited = #"{"error":{"code":429,"message":"Rate limit reached"}}"#
        let started = Date()
        let late = Mutex(0)
        StubProtocol.reset([], hosts: [Self.openRouterHost: [.httpHeaders(429, limited, ["Retry-After": "1.5"]),
                                                             .httpHeaders(429, limited, ["Retry-After": "1.5"]),
                                                             .httpHeaders(429, limited, ["Retry-After": "1.5"]), .http(200, Self.okPlan)]],
                           onRequest: { if Date().timeIntervalSince(started) > 1 { late.withLock { $0 += 1 } } })
        let planner = ModelPlanner(client: client(), deadline: 2, routing: .openRouter, hedgeAfterMs: 10_000, model: mercuryTestModel)
        let r = try await planner.plan(PlanRequest(goal: "g", observation: "o", sessionId: "s", remainingMs: 20_000))
        #expect(!r.program.steps.isEmpty)
        #expect(late.withLock { $0 } == 1, "one request goes out when the limit ends, not one per draft")
    }
}

extension RouteHealthTests {
    @Test func aForbiddenRequestOnOpenRouterIsHeldLikeARejectedRequestNotARefusedKey() {
        let h = health()
        #expect(!h.refused(.openRouter, model: "judge", status: 403, request: 1))
        #expect(h.standing(.openRouter, model: "planner") == .usable, "the key is not held")
        #expect(h.standing(.openRouter, model: "judge") == .usable)
        #expect(h.refused(.openRouter, model: "judge", status: 403, request: 2))
        #expect(h.standing(.openRouter, model: "judge") == .held(status: 403, until: clock.now.addingTimeInterval(RouteHealth.badRequestHoldSeconds)))
        #expect(h.standing(.openRouter, model: "planner") == .usable, "only the refused model is held")

        h.refused(.inception, model: "m", status: 403)
        #expect(h.standing(.inception, model: "other") != .usable, "the direct API's 403 still means its key")
    }

    @Test func aKeyHoldOnFileIsTestedAtOnceByTheNextProcess() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-health-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("routes.json")
        let first = health(file: file)
        first.refused(.openRouter, model: "planner", status: 404)
        first.refused(.openRouter, model: "judge", status: 401)
        first.flush()

        let next = health(file: file)
        #expect(next.standing(.openRouter, model: "judge") == .due(status: 401), "on file, but this process's key is untested")
        let claim = try #require(next.claimProbe(.openRouter, model: "judge"))
        #expect(claim.model == RouteHealth.wholeRoute)
        #expect(next.claimProbe(.openRouter, model: "judge") == nil, "one request tests it; the others wait for its answer")
        next.succeeded(.openRouter, model: "judge", latencyMs: nil)
        next.probeEnded(claim)
        #expect(next.standing(.openRouter, model: "judge") == .usable)
        #expect(next.standing(.openRouter, model: "planner") == .held(status: 404, until: clock.now.addingTimeInterval(RouteHealth.missingModelHoldSeconds)),
                "a model's own hold still spares the next process the discovery")
    }
}
