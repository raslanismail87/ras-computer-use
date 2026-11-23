import Foundation
import Testing
@testable import RCUModels
@testable import RCUCore

@Suite struct RouteHealthTests {
    let clock = TestClock()
    func health(file: URL? = nil) -> RouteHealth { RouteHealth(file: file, now: { [clock] in clock.now }) }

    @Test func answersThatWillRepeatHoldTheRouteForAsLongAsTheyLast() {
        let h = health()
        #expect(h.standing(.openRouter, model: "m") == .usable)
        h.refused(.openRouter, model: "m", status: 404)
        #expect(h.standing(.openRouter, model: "m") == .held(status: 404, until: clock.now.addingTimeInterval(RouteHealth.missingModelHoldSeconds)))
        #expect(h.standing(.openRouter, model: "other") == .usable, "another model on the route is not affected")
        #expect(h.standing(.inception, model: "m") == .usable)

        h.refused(.inception, model: "m", status: 401)
        #expect(h.standing(.inception, model: "other") == .held(status: 401, until: clock.now.addingTimeInterval(RouteHealth.keyHoldSeconds)),
                "a refused key holds the route for every model")

        clock.advance(RouteHealth.keyHoldSeconds + 1)
        #expect(h.standing(.inception, model: "m") == .due(status: 401), "time alone does not make a refused key work")
        #expect(h.standing(.openRouter, model: "m") != .usable)
        clock.advance(RouteHealth.missingModelHoldSeconds)
        #expect(h.standing(.openRouter, model: "m") == .due(status: 404))
        h.succeeded(.openRouter, model: "m", latencyMs: nil)
        #expect(h.standing(.openRouter, model: "m") == .usable)
    }

    @Test func oneRejectedRequestIsNotARouteFailureButTwoDifferentOnesInARowAre() {
        let h = health()
        #expect(!h.refused(.openRouter, model: "m", status: 400, request: 1))
        #expect(!h.refused(.openRouter, model: "m", status: 400, request: 1), "copies of one request (the drafts of a round) are one finding")
        #expect(h.standing(.openRouter, model: "m") == .usable)
        h.succeeded(.openRouter, model: "m", latencyMs: 500)
        #expect(!h.refused(.openRouter, model: "m", status: 400, request: 2), "an answer in between starts the count again")
        #expect(h.refused(.openRouter, model: "m", status: 400, request: 3))
        #expect(h.standing(.openRouter, model: "m") == .held(status: 400, until: clock.now.addingTimeInterval(RouteHealth.badRequestHoldSeconds)))
    }

    @Test func aRateLimitEndsWithItsTimeAndNeedsNoTest() {
        let h = health()
        h.refused(.inception, model: "m", status: 429, retryAfter: 7)
        #expect(h.standing(.inception, model: "m") == .held(status: 429, until: clock.now.addingTimeInterval(7)))
        #expect(h.claimProbe(.inception, model: "m") == nil)
        clock.advance(8)
        #expect(h.standing(.inception, model: "m") == .usable)
        h.refused(.inception, model: "m", status: 429, retryAfter: 100_000)
        #expect(h.standing(.inception, model: "m") == .held(status: 429, until: clock.now.addingTimeInterval(RouteHealth.rateLimitSeconds.upperBound)))
    }

    @Test func aHoldThatRanOutIsTestedByOneRequestAtATime() {
        let h = health()
        h.refused(.openRouter, model: "m", status: 404)
        #expect(h.claimProbe(.openRouter, model: "m") == nil, "a running hold is not tested")
        clock.advance(RouteHealth.missingModelHoldSeconds + 1)
        let claim = h.claimProbe(.openRouter, model: "m")
        #expect(claim != nil)
        #expect(h.claimProbe(.openRouter, model: "m") == nil, "the test is already out")
        // The test ended without a verdict (a timeout): the route waits a little and is tested again.
        h.probeEnded(claim!)
        #expect(h.standing(.openRouter, model: "m") == .held(status: 404, until: clock.now.addingTimeInterval(RouteHealth.probeRetrySeconds)))
        clock.advance(RouteHealth.probeRetrySeconds + 1)
        let second = h.claimProbe(.openRouter, model: "m")
        #expect(second != nil)
        h.refused(.openRouter, model: "m", status: 404)
        h.probeEnded(second!)
        #expect(h.standing(.openRouter, model: "m") == .held(status: 404, until: clock.now.addingTimeInterval(RouteHealth.missingModelHoldSeconds)),
                "the same answer renews the full hold")
    }

    @Test func anAnswerOtherThanARefusedKeyShowsTheKeyIsAccepted() throws {
        for status in [404, 400, 429, 503] {
            let h = health()
            h.refused(.openRouter, model: "judge", status: 402)
            clock.advance(RouteHealth.keyHoldSeconds + 1)
            // The planner's test of the route claims the key's hold and asks for its own model.
            let claim = try #require(h.claimProbe(.openRouter, model: "planner"))
            #expect(claim.model == RouteHealth.wholeRoute)
            h.refused(.openRouter, model: "planner", status: status)
            h.probeEnded(claim)
            #expect(h.standing(.openRouter, model: "judge") == .usable, "HTTP \(status) came from behind the key check")
            #expect(h.claimProbe(.openRouter, model: "judge") == nil)
        }
        let h = health()
        h.refused(.openRouter, model: "judge", status: 402)
        clock.advance(RouteHealth.keyHoldSeconds + 1)
        let claim = try #require(h.claimProbe(.openRouter, model: "planner"))
        h.refused(.openRouter, model: "planner", status: 404)
        h.probeEnded(claim)
        #expect(h.standing(.openRouter, model: "planner") == .held(status: 404, until: clock.now.addingTimeInterval(RouteHealth.missingModelHoldSeconds)),
                "what the route lacks is the model, and only that is held")

        // The key refused again renews its hold; a test that got no answer at all leaves it in doubt.
        for answered in [true, false] {
            let h = health()
            h.refused(.openRouter, model: "judge", status: 401)
            clock.advance(RouteHealth.keyHoldSeconds + 1)
            let claim = try #require(h.claimProbe(.openRouter, model: "planner"))
            if answered { h.refused(.openRouter, model: "planner", status: 402) }
            h.probeEnded(claim)
            let seconds = answered ? RouteHealth.keyHoldSeconds : RouteHealth.probeRetrySeconds
            #expect(h.standing(.openRouter, model: "judge") == .held(status: answered ? 402 : 401, until: clock.now.addingTimeInterval(seconds)))
        }
    }

    @Test func theFasterRouteGoesFirstOnlyOnceMeasuredAndClearlyFaster() {
        let h = health()
        let both: [ChatProvider] = [.inception, .openRouter]
        func ranked() -> [ChatProvider] { h.ranked(both) { _ in "m" } }
        #expect(ranked() == both, "unmeasured routes keep the configured order")
        for ms in [900.0, 950, 1000] { h.succeeded(.inception, model: "m", latencyMs: ms) }
        for ms in [400.0, 420] { h.succeeded(.openRouter, model: "m", latencyMs: ms) }
        #expect(ranked() == both, "two samples are no median yet")
        h.succeeded(.openRouter, model: "m", latencyMs: 440)
        #expect(ranked() == [.openRouter, .inception])
        #expect(h.median(.openRouter, model: "m") == 420)

        let close = health()
        for ms in [900.0, 950, 1000] { close.succeeded(.inception, model: "m", latencyMs: ms) }
        for ms in [850.0, 900, 940] { close.succeeded(.openRouter, model: "m", latencyMs: ms) }
        #expect(close.ranked(both) { _ in "m" } == both, "close medians do not reorder the routes")

        h.stumbled(.openRouter, model: "m")
        #expect(ranked() == both, "a route that just timed out goes last")
        clock.advance(RouteHealth.demotionSeconds + 1)
        #expect(ranked() == [.openRouter, .inception])
    }

    @Test func holdsAndLatenciesReachTheNextProcessAndHoldNothingOfARequest() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-routes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("routes.json")
        let first = health(file: file)
        for ms in [600.0, 650, 700] { first.succeeded(.inception, model: "mercury", latencyMs: ms) }
        first.refused(.openRouter, model: "inception/mercury", status: 404)
        first.flush()

        let stored = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let holds = try #require(stored["holds"] as? [[String: Any]])
        #expect(holds.count == 1 && Set(holds[0].keys) == ["route", "model", "status", "until"])
        #expect(holds[0]["route"] as? String == "openrouter" && holds[0]["status"] as? Int == 404)
        let latencies = try #require(stored["latencies"] as? [[String: Any]])
        #expect(latencies.allSatisfy { Set($0.keys) == ["route", "model", "ms"] })

        let second = health(file: file)
        #expect(second.standing(.openRouter, model: "inception/mercury") != .usable)
        #expect(second.median(.inception, model: "mercury") == 650)

        // A second process clears its own finding without dropping what it never touched.
        second.refused(.inception, model: "mercury", status: 429, retryAfter: 30)
        second.flush()
        first.succeeded(.openRouter, model: "inception/mercury", latencyMs: nil)
        first.flush()
        let third = health(file: file)
        #expect(third.standing(.openRouter, model: "inception/mercury") == .usable)
        #expect(third.standing(.inception, model: "mercury") != .usable)

        // A hold whose date lies impossibly far ahead (another clock) is trusted no longer than the longest hold.
        let far = clock.now.addingTimeInterval(10 * 86_400)
        let odd = RouteHealth.Stored(holds: [.init(route: .openRouter, model: "x", status: 404, until: far)], latencies: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(odd).write(to: file)
        if case .held(_, let until) = health(file: file).standing(.openRouter, model: "x") {
            #expect(until <= clock.now.addingTimeInterval(RouteHealth.missingModelHoldSeconds))
        } else {
            Issue.record("the stored hold was not read")
        }
    }
}

extension ClientTests {
    static let notFound = #"{"error":{"code":404,"message":"No endpoints found for inception/mercury."}}"#
    var planRequest: PlanRequest { PlanRequest(goal: "g", observation: "o", sessionId: "s") }

    @Test func aRouteWithoutTheModelIsHeldAndTheRoundMovesAtOnce() async throws {
        let client = client(fallback: true)
        let planner = ModelPlanner(client: client, samples: 3, model: mercuryTestModel)
        StubProtocol.reset([], hosts: [Self.directHost: [.http(404, Self.notFound)], Self.openRouterHost: [.http(200, Self.uncheckedPlan)]])
        let started = Date()
        _ = try await planner.plan(planRequest)
        #expect(Date().timeIntervalSince(started) < 1.2, "no hedge delay and no deadline is waited out")
        #expect(sent(to: Self.openRouterHost) == 3, "every draft moves, so selection still has candidates")
        if case .held(let status, _) = client.standing(.inception, model: mercuryTestModel) { #expect(status == 404) } else { Issue.record("not held") }

        // The next round starts on the working route: no request reaches the held one.
        StubProtocol.reset([], hosts: [Self.directHost: [.http(404, Self.notFound)], Self.openRouterHost: [.http(200, Self.uncheckedPlan)]])
        _ = try await planner.plan(planRequest)
        #expect(hosts == Array(repeating: Self.openRouterHost, count: 3))
    }

    @Test func aHeldRouteIsTestedBesideTheRoundWithOneSmallRequest() async throws {
        let clock = TestClock()
        let client = client(fallback: true, clock: clock)
        let planner = ModelPlanner(client: client, samples: 3, model: mercuryTestModel)
        StubProtocol.reset([], hosts: [Self.directHost: [.http(404, Self.notFound)], Self.openRouterHost: [.http(200, Self.uncheckedPlan)]])
        _ = try await planner.plan(planRequest)

        clock.advance(RouteHealth.missingModelHoldSeconds + 1)
        StubProtocol.reset([], hosts: [Self.directHost: [.http(404, Self.notFound)], Self.openRouterHost: [.http(200, Self.uncheckedPlan)]])
        _ = try await planner.plan(planRequest)
        await client.probeSettled()
        #expect(sent(to: Self.directHost) == 1 && sent(to: Self.openRouterHost) == 3)
        let probe = try #require(StubProtocol.requests.first { $0.url?.host == Self.directHost })
        let body = try requestBody(probe)
        #expect((body["messages"] as? [[String: Any]])?.count == 1 && body["max_completion_tokens"] as? Int == 16, "the test carries nothing of the plan")
        #expect(telemetry.snapshot().contains { $0.purpose == "probe.inception" })
        #expect(client.standing(.inception, model: mercuryTestModel) != .usable, "the same answer keeps the route held")

        // Once the test is answered, the route carries rounds again.
        clock.advance(RouteHealth.missingModelHoldSeconds + 1)
        StubProtocol.reset([], hosts: [Self.directHost: [.http(200, Self.uncheckedPlan)], Self.openRouterHost: [.http(200, Self.uncheckedPlan)]])
        _ = try await planner.plan(planRequest)
        await client.probeSettled()
        #expect(sent(to: Self.directHost) == 1)
        #expect(client.standing(.inception, model: mercuryTestModel) == .usable)
        StubProtocol.reset([], hosts: [Self.directHost: [.http(200, Self.uncheckedPlan)], Self.openRouterHost: [.http(200, Self.uncheckedPlan)]])
        _ = try await planner.plan(planRequest)
        #expect(hosts == Array(repeating: Self.directHost, count: 3))
    }

    @Test func aKeyHoldEndsWhenTheRouteAnswersAnythingButARefusedKey() async throws {
        // An old key refusal is on file. Since then the credit was topped up; the planner's model has no endpoint here.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-routes-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let clock = TestClock()
        let first = client(fallback: true, telemetry: Telemetry(logDirectory: dir), clock: clock)
        let judgeReply = #"{"answers":{"open":{"type":"noul","noul":0.9}},"usage":{}}"#
        func judge(_ client: OpenRouterClient) async throws -> Verdict {
            try await DecisionJudge(client: client, hedge: false).decide(state: [.text("screen")], questions: [.yesNo("open", "A dialog is open.")], sessionId: "s")
        }
        StubProtocol.reset([], hosts: [Self.openRouterHost: [.http(402, #"{"error":{"code":402,"message":"Insufficient credits"}}"#)]])
        await #expect(throws: ModelError.self) { try await judge(first) }
        first.health.flush()

        clock.advance(3 * 3600)
        let second = client(fallback: true, telemetry: Telemetry(logDirectory: dir), clock: clock)
        #expect(second.openRouterRejected, "the hold ran out, but nothing has shown yet that the key works")
        StubProtocol.reset([], hosts: [Self.openRouterHost: [.http(404, Self.notFound), .http(200, judgeReply)], Self.directHost: [.http(200, Self.okPlan)]])
        _ = try await ModelPlanner(client: second, samples: 3, model: mercuryTestModel).plan(planRequest)
        await second.probeSettled()
        #expect(sent(to: Self.openRouterHost) == 1, "one small request tested the route")
        #expect(!second.openRouterRejected, "no such model is an answer the key was accepted for")
        if case .held(let status, _) = second.standing(.openRouter, model: mercuryTestModel) { #expect(status == 404) } else { Issue.record("the model is not held") }
        #expect(try await judge(second).answers["open"] == .yesNo(0.9), "the judge's request is sent and answered")
        #expect(sent(to: Self.openRouterHost) == 2)
    }

    @Test func aHoldFoundByOneProcessSparesTheNextOneTheDiscovery() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-routes-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let marker = "GOAL-MARKER-91c2"
        let first = client(fallback: true, telemetry: Telemetry(logDirectory: dir))
        StubProtocol.reset([], hosts: [Self.directHost: [.http(404, Self.notFound)], Self.openRouterHost: [.http(200, Self.uncheckedPlan)]])
        _ = try await ModelPlanner(client: first, samples: 3, model: mercuryTestModel).plan(PlanRequest(goal: marker, observation: "o", sessionId: "s"))
        first.health.flush()
        let stored = try String(contentsOfFile: dir + "/routes.json", encoding: .utf8)
        #expect(stored.contains("\"status\":404") && !stored.contains(marker) && !stored.contains(key) && !stored.contains(inceptionKey))

        let second = client(fallback: true, telemetry: Telemetry(logDirectory: dir))
        StubProtocol.reset([], hosts: [Self.directHost: [.http(404, Self.notFound)], Self.openRouterHost: [.http(200, Self.uncheckedPlan)]])
        _ = try await ModelPlanner(client: second, samples: 3, model: mercuryTestModel).plan(planRequest)
        #expect(sent(to: Self.directHost) == 0)
    }

    @Test func withNoRouteKnownToWorkOneDraftTestsTheRoute() async throws {
        let clock = TestClock()
        let client = client(clock: clock)
        let planner = ModelPlanner(client: client, samples: 3, model: mercuryTestModel)
        StubProtocol.reset([], hosts: [Self.openRouterHost: [.http(404, Self.notFound)]])
        await #expect(throws: ModelError.self) { try await planner.plan(planRequest) }
        #expect(StubProtocol.count == 3)
        await #expect(throws: ModelError.self) { try await planner.plan(planRequest) }
        #expect(StubProtocol.count == 4, "one draft, not a round of three, goes to a route that just said it has no such model")
        #expect(ModelPlanner(client: client, samples: 3, model: mercuryTestModel).lanes() == .init(primary: .openRouter, secondary: nil, drafts: 1))

        // When that one draft stalls, nothing follows it to the held route.
        StubProtocol.reset([], hosts: [Self.openRouterHost: [.pending]])
        await #expect(throws: ModelError.self) { try await ModelPlanner(client: client, deadline: 0.6, samples: 3, hedgeAfterMs: 100, model: mercuryTestModel).plan(planRequest) }
        #expect(StubProtocol.count == 1)
    }

    @Test func aRateLimitMovesTheRoundInsteadOfWaiting() async throws {
        let limited = #"{"error":{"code":429,"message":"Rate limit reached"}}"#
        StubProtocol.reset([], hosts: [Self.directHost: [.httpHeaders(429, limited, ["Retry-After": "2"])], Self.openRouterHost: [.http(200, Self.uncheckedPlan)]])
        let started = Date()
        _ = try await ModelPlanner(client: client(fallback: true), samples: 2, model: mercuryTestModel).plan(planRequest)
        #expect(Date().timeIntervalSince(started) < 1.5, "the other route answers while the limit lasts")
        #expect(sent(to: Self.directHost) == 2, "a limited request is not repeated on the same route")
        #expect(sent(to: Self.openRouterHost) == 2)
    }

    @Test func theRouteWithTheBetterMedianCarriesTheRound() async throws {
        let client = client(fallback: true)
        let planner = ModelPlanner(client: client, samples: 1, model: mercuryTestModel)
        #expect(planner.lanes() == .init(primary: .inception, secondary: .openRouter, drafts: 1))
        for ms in [300.0, 320, 340] { client.health.succeeded(.openRouter, model: OpenRouterClient.routedModel(mercuryTestModel, .openRouter), latencyMs: ms) }
        for ms in [800.0, 820, 840] { client.health.succeeded(.inception, model: OpenRouterClient.routedModel(mercuryTestModel, .inception), latencyMs: ms) }
        #expect(planner.lanes() == .init(primary: .openRouter, secondary: .inception, drafts: 1))
        StubProtocol.reset([.http(200, Self.okPlan)])
        _ = try await planner.plan(planRequest)
        #expect(hosts == [Self.openRouterHost])
    }

    @Test func onlyAMercuryPlannerTakesTheDirectRoute() throws {
        #expect(OpenRouterClient.isMercury("inception/mercury-3") && OpenRouterClient.isMercury("mercury-2"))
        #expect(!OpenRouterClient.isMercury("anthropic/claude-haiku-5.5") && !OpenRouterClient.isMercury("gpt-6-luna"))
        #expect(OpenRouterClient.routedModel("gpt-6-luna", .openRouter) == "gpt-6-luna", "no inception/ prefix for another model")
        let both = OpenRouterClient(key: "sk-or-v1-TESTKEY0123456789abcdef", sessionId: "t", inceptionKey: "sk_TESTINCEPTION0123456789abcdef")
        #expect(ModelPlanner(client: both, model: "anthropic/claude-haiku-5.5").lanes().primary == .openRouter)
        #expect(ModelPlanner(client: both, model: "anthropic/claude-haiku-5.5").lanes().secondary == nil)
        // Reasoning models take no temperature: a request that requires its parameters would find no provider.
        let body = try OpenRouterClient.chatBody(model: "anthropic/claude-haiku-5.5", messages: [], maxTokens: 10, temperature: 0.3,
                                                 reasoningEffort: "none", provider: .openRouter, sessionId: "t")
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["temperature"] == nil && (json["reasoning"] as? [String: String])?["effort"] == "none")
        let mercury = try OpenRouterClient.chatBody(model: "inception/mercury-3", messages: [], maxTokens: 10, temperature: 0.3,
                                                    reasoningEffort: "none", provider: .openRouter, sessionId: "t")
        #expect((try JSONSerialization.jsonObject(with: mercury) as? [String: Any])?["temperature"] as? Double == 0.3)
    }

    @Test func aModelIsNamedAsEachRouteListsIt() {
        #expect(OpenRouterClient.routedModel("inception/mercury-3", .inception) == "mercury-3")
        #expect(OpenRouterClient.routedModel("mercury-3", .openRouter) == "inception/mercury-3")
        #expect(OpenRouterClient.routedModel("openai/gpt-6-luna-decisions", .openRouter) == "openai/gpt-6-luna-decisions")
        #expect(ModelPlanner.resolveModel(["RCU_PLANNER_MODEL": " mercury-2 "]) == "inception/mercury-2")
        #expect(ModelPlanner.resolveModel(["RCU_PLANNER_MODEL": "inception/mercury-2.5"]) == "inception/mercury-2.5")
        #expect(ModelPlanner.resolveModel([:]) == ModelPlanner.defaultModel)
    }

    @Test func theJudgeHedgesFromItsFirstCallAndWithinItsDeadline() async throws {
        let client = client()
        #expect(client.hedgeDelay() == OpenRouterClient.seedHedgeDelayMs)
        // The first request stalls; the duplicate goes out at the seed delay and answers.
        let reply = #"{"answers":{"open":{"type":"noul","noul":0.9}},"usage":{}}"#
        StubProtocol.reset([.pending, .http(200, reply)])
        let started = Date()
        let v = try await DecisionJudge(client: client, deadline: 3).decide(state: [.text("screen")], questions: [.yesNo("open", "A dialog is open.")], sessionId: "s")
        #expect(v.answers["open"] == .yesNo(0.9) && StubProtocol.count == 2)
        #expect(Date().timeIntervalSince(started) < 2.5)
        // A deadline shorter than the hedge delay leaves no room for a duplicate.
        StubProtocol.reset([.pending, .http(200, reply)])
        await #expect(throws: ModelError.self) {
            _ = try await DecisionJudge(client: client, deadline: 0.5).decide(state: [.text("screen")], questions: [.yesNo("open", "A dialog is open.")], sessionId: "s")
        }
        #expect(StubProtocol.count == 1)
    }
}
