import Foundation
import Testing
@testable import RCUModels
@testable import RCUCore

@Suite(.serialized) struct ClientTests {
    let key = "sk-or-v1-TESTKEY0123456789abcdef"
    let inceptionKey = "sk_TESTINCEPTION0123456789abcdef"
    let telemetry = Telemetry(logDirectory: nil)

    func client(fallback: Bool = false) -> OpenRouterClient {
        OpenRouterClient(key: key, base: URL(string: "https://stub.local")!, session: StubProtocol.session(),
                         telemetry: telemetry, sessionId: "test", inceptionKey: fallback ? inceptionKey : nil,
                         inceptionBase: URL(string: "https://inception.stub.local")!)
    }

    static let okChat = #"{"choices":[{"message":{"content":"1 key return"},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":3,"cost":0.00001}}"#
    static let okPlan = #"{"choices":[{"message":{"content":"1 press e1 -> window \"Done\"\ndone: window \"Done\""},"finish_reason":"stop"}],"usage":{}}"#

    func requestBody(_ req: URLRequest) throws -> [String: Any] {
        let data = req.httpBodyStream.map { stream -> Data in
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            return data
        } ?? req.httpBody ?? Data()
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func theKeyCheckTellsAnAcceptedKeyFromARejectedOne() async {
        StubProtocol.reset([.http(200, #"{"data":{"label":"k","usage":1.5,"limit":10,"limit_remaining":8.5}}"#)])
        #expect(await client().keyStatus() == .accepted(remainingCredit: 8.5))
        #expect(StubProtocol.requests.first?.url?.path == "/api/v1/key" && StubProtocol.requests.first?.httpMethod == "GET")

        StubProtocol.reset([.http(200, #"{"data":{"label":"k","usage":0,"limit":null,"limit_remaining":null}}"#)])
        #expect(await client().keyStatus() == .accepted(remainingCredit: nil))

        StubProtocol.reset([.http(401, #"{"error":{"message":"User not found.","code":401}}"#)])
        #expect(await client().keyStatus() == .rejected(status: 401))
    }

    @Test func retriesOnceOn529ThenSucceeds() async throws {
        StubProtocol.reset([.http(529, "{}"), .http(200, Self.okChat)])
        let r = try await client().chat(model: "m", messages: [], maxTokens: 10, temperature: 0.5, reasoningEffort: "none", purpose: "t", deadline: 5)
        #expect(r.text == "1 key return")
        #expect(StubProtocol.count == 2)
    }

    @Test func aRateLimitIsWaitedOutAsTheProviderAsksWithinTheDeadline() async throws {
        StubProtocol.reset([.httpHeaders(429, #"{"error":{"code":429,"message":"Rate limit reached"}}"#, ["Retry-After": "0.4"]), .http(200, Self.okChat)])
        let started = Date()
        let r = try await client().chat(model: "m", messages: [], maxTokens: 10, temperature: 0.5, reasoningEffort: "none", purpose: "t", deadline: 5)
        #expect(r.text == "1 key return" && StubProtocol.count == 2)
        #expect(Date().timeIntervalSince(started) >= 0.35)

        StubProtocol.reset([.httpHeaders(429, #"{"error":{"code":429,"message":"Rate limit reached"}}"#, ["Retry-After": "60"]), .http(200, Self.okChat)])
        let quick = Date()
        await #expect(throws: ModelError.self) {
            _ = try await client().chat(model: "m", messages: [], maxTokens: 10, temperature: 0.5, reasoningEffort: "none", purpose: "t", deadline: 3)
        }
        #expect(Date().timeIntervalSince(quick) < 3 && StubProtocol.count == 1, "a wait past the deadline is not started")
    }

    @Test func overloadedTwiceFailsAfterExactlyOneRetry() async {
        StubProtocol.reset([.http(529, "{}"), .http(529, "{}"), .http(200, Self.okChat)])
        await #expect(throws: ModelError.self) {
            _ = try await client().chat(model: "m", messages: [], maxTokens: 10, temperature: 0.5, reasoningEffort: nil, purpose: "t", deadline: 5)
        }
        #expect(StubProtocol.count == 2)
    }

    @Test func badRequestIsNotRetried() async {
        StubProtocol.reset([.http(400, #"{"error":{"message":"bad"}}"#), .http(200, Self.okChat)])
        await #expect(throws: ModelError.self) {
            _ = try await client().chat(model: "m", messages: [], maxTokens: 10, temperature: 0.5, reasoningEffort: nil, purpose: "t", deadline: 5)
        }
        #expect(StubProtocol.count == 1)
    }

    @Test func unauthorizedNeverEchoesTheKey() async {
        StubProtocol.reset([.http(401, #"{"error":{"message":"key sk-or-v1-TESTKEY0123456789abcdef invalid"}}"#)])
        do {
            _ = try await client().chat(model: "m", messages: [], maxTokens: 10, temperature: 0.5, reasoningEffort: nil, purpose: "t", deadline: 5)
            Issue.record("expected failure")
        } catch {
            #expect("\(error)".contains("rejected"))
            #expect(!"\(error)".contains(key))
        }
        let logged = String(data: try! JSONEncoder().encode(telemetry.snapshot()), encoding: .utf8)!
        #expect(!logged.contains(key))
    }

    @Test func transportErrorRetriesOnce() async throws {
        StubProtocol.reset([.failure(.networkConnectionLost), .http(200, Self.okChat)])
        let r = try await client().chat(model: "m", messages: [], maxTokens: 10, temperature: 0.5, reasoningEffort: nil, purpose: "t", deadline: 5)
        #expect(r.usage.outputTokens == 3)
        #expect(StubProtocol.count == 2)
    }

    @Test func requestCarriesSessionAndReasoningSettings() async throws {
        StubProtocol.reset([.http(200, Self.okChat)])
        _ = try await client().chat(model: "inception/mercury-2.5", messages: [["role": "user", "content": "x"]], maxTokens: 800,
                                    temperature: 0.5, reasoningEffort: "none", purpose: "plan", deadline: 5)
        let req = StubProtocol.requests[0]
        let body = try requestBody(req)
        #expect(body["session_id"] as? String == "test")
        #expect((body["reasoning"] as? [String: Any])?["effort"] as? String == "none")
        #expect(body["max_tokens"] as? Int == 800)
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)")
    }

    @Test(arguments: ["none", "low"])
    func directRequestUsesInceptionContract(effort: String) async throws {
        StubProtocol.reset([.http(200, Self.okChat)])
        let client = client(fallback: true)
        #expect(client.hasInceptionFallback)
        _ = try await client.chat(model: MercuryPlanner.model, messages: [["role": "user", "content": "x"]],
                                  maxTokens: 800, temperature: 0.5, reasoningEffort: effort, purpose: "plan", deadline: 5,
                                  provider: .inception)
        let req = try #require(StubProtocol.requests.first)
        let body = try requestBody(req)
        #expect(req.url?.absoluteString == "https://inception.stub.local/v1/chat/completions")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer \(inceptionKey)")
        #expect(body["model"] as? String == "mercury-2.5")
        #expect(body["reasoning_effort"] as? String == (effort == "none" ? "instant" : effort))
        #expect(body["max_completion_tokens"] as? Int == 800)
        for field in ["max_tokens", "session_id", "provider", "usage", "reasoning"] {
            #expect(body[field] == nil)
        }
        #expect(telemetry.snapshot().map(\.purpose) == ["plan.inception"])
    }

    @Test func directRequestWithoutCredentialDoesNotSend() async {
        StubProtocol.reset([.http(200, Self.okChat)])
        let client = client()
        #expect(!client.hasInceptionFallback)
        await #expect(throws: ModelError.self) {
            _ = try await client.chat(model: MercuryPlanner.model, messages: [], maxTokens: 10, temperature: 0.5,
                                      reasoningEffort: nil, purpose: "answer", deadline: 5, provider: .inception)
        }
        #expect(StubProtocol.count == 0)
    }

    @Test func providerErrorInsideHTTP200IsRedactedAndNotRecordedAsSuccess() async throws {
        let errorBody = try JSONSerialization.data(withJSONObject: [
            "id": "gen-provider-failure", "error": ["code": 400, "message": "Provider rejected credentials \(key) \(inceptionKey)"]
        ])
        StubProtocol.reset([.http(200, String(decoding: errorBody, as: UTF8.self))])
        do {
            _ = try await client(fallback: true).chat(model: MercuryPlanner.model, messages: [], maxTokens: 10, temperature: 0.5,
                                                    reasoningEffort: nil, purpose: "plan", deadline: 5)
            Issue.record("expected provider error")
        } catch {
            let description = String(describing: error)
            #expect(description.contains("Provider rejected credentials"))
            #expect(description.contains("gen-provider-failure"))
            #expect(!description.contains(key))
            #expect(!description.contains(inceptionKey))
        }
        #expect(StubProtocol.count == 1)
        let records = telemetry.snapshot()
        #expect(records.count == 1)
        #expect(records.allSatisfy { $0.outcome != "ok" })
        let logged = String(decoding: try JSONEncoder().encode(records), as: UTF8.self)
        #expect(!logged.contains(key))
        #expect(!logged.contains(inceptionKey))
    }

    @Test func retryableProviderErrorInsideHTTP200RetriesOnce() async throws {
        let error = #"{"id":"gen-overload","error":{"code":529,"message":"Provider overloaded"}}"#
        StubProtocol.reset([.http(200, error), .http(200, Self.okChat)])
        let result = try await client().chat(model: MercuryPlanner.model, messages: [], maxTokens: 10, temperature: 0.5,
                                            reasoningEffort: nil, purpose: "plan", deadline: 5)
        #expect(result.text == "1 key return")
        #expect(StubProtocol.count == 2)
        #expect(telemetry.snapshot().filter { $0.outcome == "ok" }.count == 1)
    }

    @Test(arguments: [
        #"{"choices":[]}"#,
        #"{"choices":[{"message":{}}]}"#,
        #"{"choices":[{"message":{"content":""}}]}"#,
        #"{"choices":[{"message":{"content":"  \n  "}}]}"#
    ])
    func emptyChatResponsesAreNotRecordedAsSuccess(body: String) async {
        StubProtocol.reset([.http(200, body)])
        await #expect(throws: ModelError.self) {
            _ = try await client().chat(model: MercuryPlanner.model, messages: [], maxTokens: 10, temperature: 0.5,
                                       reasoningEffort: nil, purpose: "plan", deadline: 5)
        }
        #expect(StubProtocol.count == 1)
        #expect(telemetry.snapshot().count == 1)
        #expect(telemetry.snapshot().allSatisfy { $0.outcome != "ok" })
    }

    @Test func mercuryFallsBackAfterPrimaryTimeout() async throws {
        StubProtocol.reset([.failure(.timedOut), .http(200, Self.okPlan)])
        let result = try await MercuryPlanner(client: client(fallback: true), samples: 1)
            .plan(PlanRequest(goal: "g", observation: "o", sessionId: "s"))
        #expect(result.program.steps.count == 1)
        #expect(StubProtocol.requests.map { $0.url?.host } == ["stub.local", "inception.stub.local"])
        #expect(telemetry.snapshot().map(\.purpose) == ["plan", "plan.inception"])
    }

    @Test func mercuryFallsBackAfterHTTP200ProviderError() async throws {
        StubProtocol.reset([.http(200, #"{"error":{"code":400,"message":"Provider failed"}}"#), .http(200, Self.okPlan)])
        let result = try await MercuryPlanner(client: client(fallback: true), samples: 1)
            .plan(PlanRequest(goal: "g", observation: "o", sessionId: "s"))
        #expect(result.program.steps.count == 1)
        #expect(StubProtocol.requests.map { $0.url?.host } == ["stub.local", "inception.stub.local"])
    }

    @Test func mercuryFallsBackAfterPrimaryPlanRepairFails() async throws {
        let invalid = #"{"choices":[{"message":{"content":"1 frobnicate e1"},"finish_reason":"stop"}],"usage":{}}"#
        StubProtocol.reset([.http(200, invalid), .http(200, invalid), .http(200, Self.okPlan)])
        let result = try await MercuryPlanner(client: client(fallback: true), samples: 1)
            .plan(PlanRequest(goal: "g", observation: "o", sessionId: "s"))
        #expect(result.program.steps.count == 1)
        #expect(StubProtocol.requests.map { $0.url?.host } == ["stub.local", "stub.local", "inception.stub.local"])
    }

    @Test func mercuryAnswerFallsBackAfterPrimaryTimeout() async throws {
        StubProtocol.reset([.failure(.timedOut), .http(200, Self.okChat)])
        let result = try await MercuryPlanner(client: client(fallback: true), samples: 1)
            .answer(question: "q", observation: "o", sessionId: "s")
        #expect(result.0 == "1 key return")
        #expect(StubProtocol.requests.map { $0.url?.host } == ["stub.local", "inception.stub.local"])
        #expect(telemetry.snapshot().map(\.purpose) == ["answer", "answer.inception"])
    }

    @Test func healthyPrimaryDoesNotUseFallback() async throws {
        StubProtocol.reset([.http(200, Self.okPlan)])
        _ = try await MercuryPlanner(client: client(fallback: true), samples: 1)
            .plan(PlanRequest(goal: "g", observation: "o", sessionId: "s"))
        #expect(StubProtocol.requests.map { $0.url?.host } == ["stub.local"])
    }

    @Test func explicitOpenRouterRouteDisablesFallback() async {
        StubProtocol.reset([.failure(.timedOut), .http(200, Self.okPlan)])
        await #expect(throws: ModelError.self) {
            _ = try await MercuryPlanner(client: client(fallback: true), samples: 1, routing: .openRouter)
                .plan(PlanRequest(goal: "g", observation: "o", sessionId: "s"))
        }
        #expect(StubProtocol.requests.map { $0.url?.host } == ["stub.local"])
    }

    @Test func explicitInceptionRouteSkipsOpenRouter() async throws {
        StubProtocol.reset([.http(200, Self.okPlan)])
        _ = try await MercuryPlanner(client: client(fallback: true), samples: 1, routing: .inception)
            .plan(PlanRequest(goal: "g", observation: "o", sessionId: "s"))
        #expect(StubProtocol.requests.map { $0.url?.host } == ["inception.stub.local"])
    }

    @Test func theDirectProviderTakesEveryDraftWhenItIsTheRoute() async throws {
        StubProtocol.reset([.http(200, Self.okPlan)])
        _ = try await MercuryPlanner(client: client(fallback: true), samples: 3, routing: .inception)
            .plan(PlanRequest(goal: "g", observation: "o", sessionId: "s"))
        #expect(StubProtocol.requests.map { $0.url?.host } == Array(repeating: "inception.stub.local", count: 3))
    }

    @Test func aRejectedKeyMovesEveryDraftToTheDirectProvider() async throws {
        let unauthorized = #"{"error":{"code":401,"message":"User not found."}}"#
        StubProtocol.reset([], hosts: ["stub.local": [.http(401, unauthorized)], "inception.stub.local": [.http(200, Self.okPlan)]])
        _ = try await MercuryPlanner(client: client(fallback: true), samples: 3)
            .plan(PlanRequest(goal: "g", observation: "o", sessionId: "s"))
        #expect(StubProtocol.requests.filter { $0.url?.host == "inception.stub.local" }.count == 3)
    }

    @Test func callerCancellationDoesNotUseFallback() async {
        let (started, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        StubProtocol.reset([.pending, .http(200, Self.okPlan)], onRequest: { continuation.yield(()) })
        let planner = MercuryPlanner(client: client(fallback: true), deadline: 2, samples: 1)
        let task = Task { try await planner.plan(PlanRequest(goal: "g", observation: "o", sessionId: "s")) }
        var events = started.makeAsyncIterator()
        _ = await events.next()
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("expected cancellation")
        } catch {
            #expect(error is CancellationError || (error as? URLError)?.code == .cancelled)
        }
        #expect(StubProtocol.requests.map { $0.url?.host } == ["stub.local"])
    }

    @Test func aRejectedKeyIsNotAskedAgainUntilTheHoldExpires() async throws {
        let clock = TestClock()
        let client = OpenRouterClient(key: key, base: URL(string: "https://stub.local")!, session: StubProtocol.session(),
                                      telemetry: telemetry, sessionId: "test", inceptionKey: inceptionKey,
                                      inceptionBase: URL(string: "https://inception.stub.local")!, now: { clock.now })
        let unauthorized = #"{"error":{"code":401,"message":"User not found."}}"#
        StubProtocol.reset([.http(401, unauthorized), .http(200, Self.okPlan), .http(200, Self.okPlan), .http(200, Self.okPlan)])
        let planner = MercuryPlanner(client: client, samples: 1)
        let request = PlanRequest(goal: "g", observation: "o", sessionId: "s")
        _ = try await planner.plan(request)
        #expect(client.openRouterRejected)
        _ = try await planner.plan(request)
        #expect(StubProtocol.requests.map { $0.url?.host } == ["stub.local", "inception.stub.local", "inception.stub.local"])

        clock.advance(OpenRouterClient.rejectionHoldSeconds + 1)
        #expect(!client.openRouterRejected)
        _ = try await planner.plan(request)
        #expect(StubProtocol.requests.last?.url?.host == "stub.local")
        #expect(!client.openRouterRejected)
    }

    @Test func lunaFailsAtOnceWhileTheKeyIsRejected() async {
        StubProtocol.reset([.http(401, #"{"error":{"code":401,"message":"User not found."}}"#)])
        let judge = LunaJudge(client: client(fallback: true), hedge: false)
        for _ in 0..<2 {
            await #expect(throws: ModelError.self) {
                _ = try await judge.decide(state: [.text("screen")], questions: [.yesNo("open", "A dialog is open.")], sessionId: "s")
            }
        }
        #expect(StubProtocol.count == 1)
    }

    @Test func aSlowPrimaryIsJoinedByTheDirectProviderAtTheFirstHedge() async throws {
        StubProtocol.reset([.pending, .pending, .pending, .http(200, Self.okPlan)])
        let started = Date()
        let r = try await MercuryPlanner(client: client(fallback: true), deadline: 5, samples: 3, hedgeAfterMs: 150)
            .plan(PlanRequest(goal: "g", observation: "o", sessionId: "s"))
        #expect(r.program.steps.count == 1)
        #expect(StubProtocol.requests.map { $0.url?.host } == ["stub.local", "stub.local", "stub.local", "inception.stub.local"])
        #expect(Date().timeIntervalSince(started) < 2, "the round ends with the direct draft, not at the primary's deadline")
    }

    @Test func aHealthyPrimaryNeverCallsTheDirectProvider() async throws {
        StubProtocol.reset([.http(200, Self.okPlan), .http(200, Self.okPlan), .http(200, Self.okPlan)])
        _ = try await MercuryPlanner(client: client(fallback: true), deadline: 5, samples: 3, hedgeAfterMs: 2000)
            .plan(PlanRequest(goal: "g", observation: "o", sessionId: "s"))
        #expect(!StubProtocol.requests.contains { $0.url?.host == "inception.stub.local" })
    }

    @Test func aCancelledRoundLaunchesNoFallbackOrHedge() async {
        StubProtocol.reset([.pending, .pending, .pending, .http(200, Self.okPlan)])
        let planner = MercuryPlanner(client: client(fallback: true), deadline: 5, samples: 3, hedgeAfterMs: 300)
        let task = Task { try await planner.plan(PlanRequest(goal: "g", observation: "o", sessionId: "s")) }
        try? await Task.sleep(nanoseconds: 60_000_000)
        task.cancel()
        _ = try? await task.value
        try? await Task.sleep(nanoseconds: 400_000_000)
        #expect(StubProtocol.count == 3, "only the three drafts that were already out")
    }

    @Test func lunaNeverUsesInceptionFallback() async {
        StubProtocol.reset([.failure(.timedOut), .http(200, Self.okChat)])
        let judge = LunaJudge(client: client(fallback: true), hedge: false)
        await #expect(throws: ModelError.self) {
            _ = try await judge.decide(state: [.text("screen")], questions: [.yesNo("open", "A dialog is open.")], sessionId: "s")
        }
        #expect(StubProtocol.requests.map { $0.url?.host } == ["stub.local"])
        #expect(StubProtocol.requests.first?.url?.path == "/api/alpha/decisions")
    }

    @Test func truncatedPlanIsRejected() async {
        StubProtocol.reset([.http(200, #"{"choices":[{"message":{"content":"1 menu \"A"},"finish_reason":"length"}],"usage":{}}"#)])
        let planner = MercuryPlanner(client: client(), samples: 1)
        await #expect(throws: ModelError.self) {
            _ = try await planner.plan(PlanRequest(goal: "g", observation: "o", sessionId: "s"))
        }
    }

    @Test func invalidPlanIsReaskedOnceThenAccepted() async throws {
        let bad = #"{"choices":[{"message":{"content":"1 frobnicate e1"},"finish_reason":"stop"}],"usage":{}}"#
        let good = #"{"choices":[{"message":{"content":"1 press e1 -> window \"Done\"\ndone: window \"Done\""},"finish_reason":"stop"}],"usage":{}}"#
        StubProtocol.reset([.http(200, bad), .http(200, good)])
        let r = try await MercuryPlanner(client: client(), samples: 1).plan(PlanRequest(goal: "g", observation: "o", sessionId: "s"))
        #expect(r.program.steps.count == 1 && r.usage.count == 2)
    }

    @Test func aDraftThatMissesPartOfTheGoalIsReaskedWithTheGap() async throws {
        let partial = #"{"choices":[{"message":{"content":"1 press e1\ndone: file \"/tmp/o.txt\""},"finish_reason":"stop"}],"usage":{}}"#
        let complete = #"{"choices":[{"message":{"content":"1 key cmd+s\n2 type \"/tmp/o.txt\"\ndone: file \"/tmp/o.txt\""},"finish_reason":"stop"}],"usage":{}}"#
        StubProtocol.reset([.http(200, partial), .http(200, complete)])
        let r = try await MercuryPlanner(client: client(), samples: 1).plan(PlanRequest(goal: "Save the notes to /tmp/o.txt", observation: "o", sessionId: "s"))
        #expect(r.program.steps.count == 2 && r.usage.count == 2)
        StubProtocol.reset([.http(200, partial), .http(200, partial)])
        await #expect(throws: ModelError.self) {
            try await MercuryPlanner(client: client(), samples: 1).plan(PlanRequest(goal: "Save the notes to /tmp/o.txt", observation: "o", sessionId: "s"))
        }
    }

    @Test func everyStartedRequestIsAccountedOnce() async throws {
        let ctx = OperationContext()
        StubProtocol.reset([.http(529, "{}"), .http(200, Self.okChat)])
        _ = try await OperationContext.$current.withValue(ctx) {
            try await client().chat(model: "m", messages: [], maxTokens: 10, temperature: 0.5, reasoningEffort: "none", purpose: "t", deadline: 5)
        }
        #expect(ctx.requests.attempts.map(\.outcome) == ["http 529", "ok"])
        #expect(ctx.requests.attempts.map(\.cost) == [nil, 0.00001])
        var t = Timing()
        t.account(ctx.requests)
        #expect(t.requests == 2 && !t.costComplete && t.modelCost == 0.00001)
    }

    @Test func accountingNeverHoldsKeysOrContent() async throws {
        let ctx = OperationContext()
        let marker = "CONTENT-MARKER-7f3a"
        StubProtocol.reset([.http(503, #"{"error":{"message":"bad \#(marker)"}}"#), .http(200, Self.okChat)])
        _ = try await OperationContext.$current.withValue(ctx) {
            try await client().chat(model: "m", messages: [["role": "user", "content": "secret \(marker)"]], maxTokens: 10, temperature: 0.5,
                                    reasoningEffort: "none", purpose: "t", deadline: 5)
        }
        let enc = JSONEncoder()
        let logged = String(decoding: try enc.encode(telemetry.snapshot()), as: UTF8.self) + String(decoding: try enc.encode(ctx.requests.attempts), as: UTF8.self)
        #expect(!logged.contains(marker) && !logged.contains(key) && !logged.contains("TESTKEY"))
    }

    @Test func draftsThatLoseOrNeverAnswerStayInTheLedger() async throws {
        let ctx = OperationContext()
        // One draft answers, one answers too and loses, one never answers and is cancelled when the round ends.
        StubProtocol.reset([.http(200, Self.okPlan), .http(200, Self.okPlan), .pending])
        _ = try await OperationContext.$current.withValue(ctx) {
            try await MercuryPlanner(client: client(), samples: 3, routing: .openRouter).plan(PlanRequest(goal: "g", observation: "o", sessionId: "s"))
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        let attempts = ctx.requests.attempts
        #expect(attempts.count == 3, "\(attempts)")
        #expect(attempts.filter { $0.outcome == "ok" }.count == 2)
        #expect(attempts.filter { $0.outcome == "cancelled" }.count == 1)
        #expect(attempts.filter { $0.fate == "discarded" }.count == 1)
        #expect(attempts.allSatisfy { $0.round == 0 })
    }

    @Test func aFallbackThatNeverStartsIsNotCounted() async throws {
        let ctx = OperationContext()
        StubProtocol.reset([.http(503, "{}"), .http(503, "{}")])
        await #expect(throws: ModelError.self) {
            try await OperationContext.$current.withValue(ctx) {
                try await MercuryPlanner(client: client(fallback: false), samples: 1).plan(PlanRequest(goal: "g", observation: "o", sessionId: "s"))
            }
        }
        #expect(ctx.requests.attempts.map(\.outcome) == ["http 503", "http 503"])
        #expect(!ctx.requests.attempts.contains { $0.purpose.contains("inception") })
    }

    @Test func lunaRequestAndAnswers() async throws {
        let reply = #"{"answers":{"open":{"type":"noul","noul":0.93},"which":{"type":"choice","choice":"ok","probabilities":{"ok":0.8,"cancel":0.2},"confidence":0.6}},"usage":{"input_tokens":1600}}"#
        StubProtocol.reset([.http(200, reply)])
        let judge = LunaJudge(client: client(), hedge: false)
        let v = try await judge.decide(state: [.text("Screenshot"), .jpeg(Data([0xFF, 0xD8, 0xFF]))],
                                       questions: [.yesNo("open", "A dialog is open."), .choice("which", "Default button?", ["ok": "OK", "cancel": "Cancel"])],
                                       sessionId: "s")
        #expect(v.answers["open"] == .yesNo(0.93))
        if case .choice(let c, let p, _) = v.answers["which"] { #expect(c == "ok" && p["ok"] == 0.8) } else { Issue.record("no choice") }
        #expect(StubProtocol.count == 1)
        let body = LunaJudge.body(state: [.text("t"), .jpeg(Data([1, 2]))], questions: [.yesNo("q", "x")])
        let state = body["state"] as! [Any]
        #expect(state[0] as? String == "t")
        let image = (state[1] as! [String: Any])
        #expect(image["type"] as? String == "image_url")
        #expect(((image["image_url"] as! [String: Any])["url"] as! String).hasPrefix("data:image/jpeg;base64,"))
        #expect(((body["questions"] as! [String: Any])["q"] as! [String: Any])["type"] as? String == "noul")
    }

    @Test func lunaRejectsChoiceOutsideOptions() {
        let json: [String: Any] = ["answers": ["which": ["type": "choice", "choice": "maybe", "probabilities": [:], "confidence": 1]]]
        #expect(throws: ModelError.self) { try LunaJudge.parse(json, questions: [.choice("which", "x", ["ok": "OK"])]) }
    }
}

@Test func lunaAnswersWithImpossibleProbabilitiesAreRejected() {
    let q = [Question.choice("mark", "Which?", ["1": "one", "2": "two"])]
    func answer(_ probs: [String: Any], confidence: Any = 0.5) -> [String: Any] {
        ["answers": ["mark": ["type": "choice", "choice": "1", "probabilities": probs, "confidence": confidence]]]
    }
    #expect(throws: ModelError.self) { try LunaJudge.parse(answer(["1": 2.0, "2": 0.1]), questions: q) }
    #expect(throws: ModelError.self) { try LunaJudge.parse(answer(["1": 0.9], confidence: -3.0), questions: q) }
    #expect(throws: ModelError.self) { try LunaJudge.parse(answer(["1": Double.nan]), questions: q) }
    #expect((try? LunaJudge.parse(answer(["1": 0.9, "2": 0.1]), questions: q)) != nil)
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
}
