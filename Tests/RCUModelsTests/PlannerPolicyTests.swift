import Foundation
import Testing
@testable import RCUModels
@testable import RCUCore

extension ClientTests {
    static let saveGoal = "In TextEdit, save the document as /tmp/output.txt"
    static let incompleteSavePlan = #"{"choices":[{"message":{"content":"1 key cmd+s\ndone: file \"/tmp/output.txt\""},"finish_reason":"stop"}],"usage":{"cost":0.0002}}"#
    static let completeSavePlan = #"{"choices":[{"message":{"content":"1 key cmd+s -> exists @AXTextField\"Save As\"\n2 set @AXTextField\"Save As\" \"/tmp/output.txt\"\n3 key return -> file \"/tmp/output.txt\"\ndone: file \"/tmp/output.txt\""},"finish_reason":"stop"}],"usage":{"cost":0.0002}}"#

    func expectSavingPlan(from planner: ModelPlanner) async throws {
        let result = try await planner.plan(PlanRequest(goal: Self.saveGoal, observation: "app: TextEdit", sessionId: "test",
                                                       contract: GoalContract.derive(goal: Self.saveGoal, criterion: nil)))
        #expect(PlanScore.covers(PlanScore.executedText(result.program, observation: ""), "/tmp/output.txt"))
    }

    @Test func incompletePlansAreRejectedAndReasked() async throws {
        StubProtocol.reset([.http(200, Self.incompleteSavePlan), .http(200, Self.completeSavePlan)])
        try await expectSavingPlan(from: ModelPlanner(client: client(fallback: true), samples: 1, routing: .openRouter, model: mercuryTestModel))
        #expect(StubProtocol.requests.count == 2)
    }

    @Test func aRouteThatRejectsTheKeyIsLeftAloneAfterwards() async throws {
        let planner = ModelPlanner(client: client(fallback: true), samples: 1, model: mercuryTestModel)
        StubProtocol.reset([.http(401, #"{"error":{"code":401,"message":"User not found."}}"#),
                            .http(200, Self.completeSavePlan), .http(200, Self.completeSavePlan)])
        try await expectSavingPlan(from: planner)
        try await expectSavingPlan(from: planner)
        #expect(hosts == [Self.directHost, Self.openRouterHost, Self.openRouterHost])
    }

    @Test func aSlowRouteUnderBothHedgingPolicies() async throws {
        for early in [true, false] {
            StubProtocol.reset([], hosts: [Self.directHost: [.pending], Self.openRouterHost: [.http(200, Self.completeSavePlan)]])
            try await expectSavingPlan(from: ModelPlanner(client: client(fallback: true), deadline: 1.2, samples: 3,
                                                           hedgeAfterMs: 200, earlyFallback: early))
        }
    }

    // MARK: Early accept, corrections and deadlines

    @Test func aDraftWithNothingAgainstItEndsTheRoundAtOnce() async throws {
        StubProtocol.reset([.http(200, Self.okPlan), .delayed(600, 200, Self.okPlan), .delayed(600, 200, Self.okPlan)])
        let started = Date()
        let r = try await ModelPlanner(client: client(), samples: 3, model: mercuryTestModel).plan(planRequest)
        #expect(r.program.doneWhen != nil)
        #expect(Date().timeIntervalSince(started) < 0.2, "no grace wait for the two drafts still out")
    }

    @Test func aDraftWithAFlawWaitsBrieflyForABetterSibling() async throws {
        StubProtocol.reset([.http(200, Self.uncheckedPlan), .delayed(120, 200, Self.okPlan), .pending])
        let r = try await ModelPlanner(client: client(), samples: 3, model: mercuryTestModel).plan(planRequest)
        #expect(r.program.doneWhen != nil, "the checked plan that arrived within the grace wins")
        #expect(r.usage.count == 2)
    }

    @Test func aDraftIsNotAskedAgainWhileASiblingIsStillOut() async throws {
        StubProtocol.reset([.http(200, Self.unparsedPlan), .delayed(150, 200, Self.okPlan)])
        let r = try await ModelPlanner(client: client(), samples: 2, model: mercuryTestModel).plan(planRequest)
        #expect(r.program.steps.count == 1)
        #expect(StubProtocol.count == 2, "the sibling's answer made the correction unnecessary")
    }

    @Test func draftsThatCannotRunAreCorrectedOnceEveryDraftIsBack() async throws {
        StubProtocol.reset([.http(200, Self.incompleteSavePlan), .http(200, Self.unparsedPlan), .http(200, Self.completeSavePlan), .http(200, Self.completeSavePlan)])
        try await expectSavingPlan(from: ModelPlanner(client: client(), samples: 2, model: mercuryTestModel))
        #expect(StubProtocol.count == 4)
        let corrections = try StubProtocol.requests.suffix(2).map { try #require(try requestBody($0)["messages"] as? [[String: Any]]) }
        #expect(corrections.allSatisfy { $0.count == 4 }, "each correction carries the draft and what was wrong with it")
        let said = corrections.compactMap { $0.last?["content"] as? String }.sorted()
        #expect(said.count == 2 && said[0].contains("did not parse") && said[1].contains("/tmp/output.txt"))

        // One correction per draft: a second failure ends the round.
        StubProtocol.reset([.http(200, Self.unparsedPlan), .http(200, Self.unparsedPlan), .http(200, Self.okPlan)])
        await #expect(throws: ModelError.self) { try await ModelPlanner(client: client(), samples: 1, model: mercuryTestModel).plan(planRequest) }
        #expect(StubProtocol.count == 2)
    }

    @Test func everyCallEndsWithinWhatTheRunHasLeft() async throws {
        StubProtocol.reset([], hosts: [Self.directHost: [.pending], Self.openRouterHost: [.pending]])
        var request = planRequest
        request.remainingMs = 700
        let started = Date()
        await #expect(throws: ModelError.self) { try await ModelPlanner(client: client(fallback: true), samples: 3, hedgeAfterMs: 250, model: mercuryTestModel).plan(request) }
        #expect(Date().timeIntervalSince(started) < 1.2, "not the ceiling of a call, which is seconds away")
        #expect(StubProtocol.count == 4, "three drafts and the one hedge that still had time to answer")

        StubProtocol.reset([.http(200, Self.okPlan)])
        request.remainingMs = 150
        await #expect(throws: ModelError.self) { try await ModelPlanner(client: client(), samples: 3, model: mercuryTestModel).plan(request) }
        #expect(StubProtocol.count == 0, "a request that could not answer in time is not sent")
    }

    @Test func draftsThatCannotRunAreSentBackAtTheHedgeWhenASiblingStalls() async throws {
        // Two drafts are back at once and cannot run; the third never answers. Its ceiling is seconds away.
        StubProtocol.reset([.http(200, Self.unparsedPlan), .http(200, Self.unparsedPlan), .pending, .http(200, Self.okPlan), .http(200, Self.okPlan)])
        let started = Date()
        let r = try await ModelPlanner(client: client(), samples: 3, hedgeAfterMs: 150, model: mercuryTestModel).plan(planRequest)
        #expect(r.program.doneWhen != nil)
        #expect(Date().timeIntervalSince(started) < 1.5, "the corrections left at the hedge, not when the stalled call gave up")
        #expect(StubProtocol.count == 5, "the corrections are the hedge's requests on a route that has no other")
        let corrections = try StubProtocol.requests.suffix(2).map { try #require(try requestBody($0)["messages"] as? [[String: Any]]) }
        #expect(corrections.allSatisfy { $0.count == 4 && ($0.last?["content"] as? String)?.contains("did not parse") == true })

        // With a second route, its fresh draft still joins at that hedge.
        StubProtocol.reset([], hosts: [Self.directHost: [.http(200, Self.unparsedPlan), .http(200, Self.unparsedPlan), .pending],
                                       Self.openRouterHost: [.http(200, Self.okPlan)]])
        _ = try await ModelPlanner(client: client(fallback: true), samples: 3, hedgeAfterMs: 150, model: mercuryTestModel).plan(planRequest)
        #expect(sent(to: Self.directHost) == 5 && sent(to: Self.openRouterHost) == 1)
    }

    @Test func aRouteHeldDuringTheRoundTakesNoHedge() async throws {
        let limited = #"{"error":{"code":429,"message":"Rate limit reached"}}"#
        for closed in [StubProtocol.Reply.http(404, Self.notFound), .httpHeaders(429, limited, ["Retry-After": "30"])] {
            // The first route closes under the round, which moves to a second one that is slow: every hedge stays there.
            StubProtocol.reset([], hosts: [Self.directHost: [closed], Self.openRouterHost: [.pending]])
            let planner = ModelPlanner(client: client(fallback: true), deadline: 1.2, samples: 3, hedgeAfterMs: 100, model: mercuryTestModel)
            await #expect(throws: ModelError.self) { try await planner.plan(planRequest) }
            #expect(sent(to: Self.directHost) == 3, "the drafts that found the route closed, and nothing after them")
            #expect(sent(to: Self.openRouterHost) == 3 + ModelPlanner.maxHedges)
        }
    }

    @Test func aStalledCallEndsAtACeilingThatMatchesHealthyCalls() {
        let planner = ModelPlanner(client: client(), model: mercuryTestModel)
        func request(_ goal: String, inputs: [String] = []) -> PlanRequest { PlanRequest(goal: goal, observation: "o", sessionId: "s", inputs: inputs) }
        func ceiling(_ request: PlanRequest, effort: String = "none") -> TimeInterval {
            planner.ceiling(request, effort: effort, room: ModelPlanner.room(request, effort: effort))
        }
        #expect(ModelPlanner.defaultDeadline <= 6)
        // Room is granted on a word in the goal or on inputs (a program that names an input is short); the time a
        // stalled call may hold up a round is not, and neither is the wait before a hedge.
        let ordinary = ["Make the title bold", "Delete the third row", "Open the pen settings", "Draw a five-pointed star on the canvas"].map { request($0) }
            + [request("Fill the table", inputs: ["rows = a\tb… (900 lines)"])]
        for r in ordinary {
            #expect(ceiling(r) == ModelPlanner.defaultDeadline, "\(r.goal)")
            #expect(ceiling(r, effort: "low") <= 10, "a call that reasons gets more, not 20 s")
            #expect(planner.hedgeDelayMs(.openRouter, request: r) == ModelPlanner.defaultHedgeAfterMs, "\(r.goal)")
        }
        #expect(ordinary.dropFirst().allSatisfy { ModelPlanner.room($0, effort: "none") == ModelPlanner.dataTokens })
        // Only a goal that spells out what the program must repeat (here some 4,000 tokens) buys the time to write it.
        let long = request("Type this text: " + String(repeating: "lorem ipsum dolor sit amet ", count: 600))
        #expect(ceiling(long) >= ModelPlanner.defaultDeadline + 4000 / ModelPlanner.tokensPerSecond)
        #expect(planner.hedgeDelayMs(.openRouter, request: long) >= ModelPlanner.defaultHedgeAfterMs + 4000 / ModelPlanner.tokensPerSecond * 1000)
        // An answer that was cut off has shown that it writes more: asked again, it gets the time to fill its room.
        let request = PlanRequest(goal: "Make the title bold", observation: "o", sessionId: "s")
        let grown = ModelPlanner.room(request, effort: "none") * ModelPlanner.roomGrowth
        #expect(planner.ceiling(request, effort: "none", room: grown)
                == ModelPlanner.defaultDeadline + Double(grown - ModelPlanner.planTokens) / ModelPlanner.tokensPerSecond)
    }

    @Test func roomForTheAnswerFollowsWhatTheProgramMustCarry() async throws {
        func room(_ request: PlanRequest) async throws -> Int? {
            StubProtocol.reset([.http(200, Self.okPlan)])
            _ = try? await ModelPlanner(client: client(), samples: 1, model: mercuryTestModel).plan(request)
            return try requestBody(try #require(StubProtocol.requests.first))["max_tokens"] as? Int
        }
        #expect(try await room(planRequest) == ModelPlanner.planTokens)
        #expect(try await room(PlanRequest(goal: "Draw a five-pointed star on the canvas", observation: "o", sessionId: "s")) == ModelPlanner.dataTokens)
        #expect(try await room(PlanRequest(goal: "Fill the table with the quarterly figures", observation: "o", sessionId: "s")) == ModelPlanner.dataTokens)
        #expect(try await room(PlanRequest(goal: "g", observation: "o", sessionId: "s", inputs: ["rows = Item\tQty…"])) == ModelPlanner.dataTokens)
        // A goal that spells out a long text needs the room to repeat it, whatever words it uses: 16,000 characters
        // are some 4,000 tokens.
        let long = PlanRequest(goal: "Type this text: " + String(repeating: "lorem ipsum dolor sit amet ", count: 600), observation: "o", sessionId: "s")
        #expect(try #require(try await room(long)) >= 4000 + ModelPlanner.planTokens)
        let endless = PlanRequest(goal: String(repeating: "x", count: 200_000), observation: "o", sessionId: "s")
        #expect(ModelPlanner.room(endless, effort: "low") == ModelPlanner.maxRoomTokens)
        // Reasoning tokens count against the room, so a call that reasons gets more of it.
        var replan = planRequest
        replan.failure = "step 2 failed"
        #expect(try await room(replan) == ModelPlanner.planTokens)
        #expect(ModelPlanner.room(replan, effort: "low") == ModelPlanner.planTokens + ModelPlanner.reasoningTokens)
    }

    @Test func whatIsSentBackToTheModelIsExactlyWhatAdmissionRejects() throws {
        // The goal names "Logo" and a path that contains "logo": the draft types the path only.
        let goal = "Name the layer \"Logo\" and export it to /tmp/out/logo.png"
        let draft = try PlanDSL.parse("1 menu \"File › Export…\"\n2 type \"/tmp/out/logo.png\"\n3 key return\ndone: file \"/tmp/out/logo.png\"")
        let request = PlanRequest(goal: goal, observation: "app: Editor", sessionId: "s")
        let assessment = PlanScore.assess(draft, goal: goal, observation: "app: Editor")
        #expect(assessment.reasons == ["missing-name"])
        #expect(ModelPlanner.missing(draft, request: request) == ["\"Logo\""])
        let complete = try PlanDSL.parse("1 type \"Logo\"\n2 menu \"File › Export…\"\n3 type \"/tmp/out/logo.png\"\n4 key return\ndone: file \"/tmp/out/logo.png\"")
        #expect(PlanScore.assess(complete, goal: goal, observation: "app: Editor").admissible)
        #expect(ModelPlanner.missing(complete, request: request).isEmpty)

        // A figure in the wrong size comes back with how a size is drawn, not only with the numbers.
        let canvas = "app: Sketch\nwindow w1 \"Untitled\" @0,0 1000×700\n  e9 AXGroup \"Canvas\" @100,50 800×400"
        let sized = PlanRequest(goal: "Draw a 400x200 rectangle on the canvas", observation: canvas, sessionId: "s")
        let small = try PlanDSL.parse("1 draw e9 \"M 10 10 H 90 V 50 H 10 Z\" -> changed e9\ndone: check \"Is there a rectangle?\"")
        let said = ModelPlanner.missing(small, request: sized)
        #expect(said.count == 1 && said[0].hasPrefix("400×200") && said[0].contains("box=0,0,W,H"))
        let exact = Program(steps: [Step(id: 1, action: .draw, target: Target(ref: "e9"), text: "M 200 100 H 600 V 300 H 200 Z", options: ["box": "0,0,800,400"])],
                            doneWhen: .check("Is there a rectangle?"))
        #expect(ModelPlanner.missing(exact, request: sized).isEmpty)
    }
}
