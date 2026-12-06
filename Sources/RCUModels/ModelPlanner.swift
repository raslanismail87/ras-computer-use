import Foundation
import RCUCore
import Synchronization

/// Plans goals with a fast chat model in the compact line DSL.
public final class ModelPlanner: Planner, @unchecked Sendable {
    /// Claude Haiku 5.5 through OpenRouter, without reasoning, for plans and replans alike: of the fast models compared
    /// on the same live tasks it verified the most goals in the fewest planning rounds. Reasoning produced no more valid
    /// programs and took two to five times as long.
    public static let defaultModel = "anthropic/claude-haiku-5.5"
    /// The planner model: `RCU_PLANNER_MODEL` when set (env or `config.toml`), else the default.
    public static let model = resolveModel(ProcessInfo.processInfo.environment, home: NSHomeDirectory())

    static func resolveModel(_ environment: [String: String], home: String? = nil) -> String {
        let chosen: String
        if let home {
            chosen = Secrets.setting("RCU_PLANNER_MODEL", environment: environment, home: home) ?? ""
        } else {
            chosen = environment["RCU_PLANNER_MODEL"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        return chosen.isEmpty ? defaultModel : OpenRouterClient.routedModel(chosen, .openRouter)
    }

    private let client: OpenRouterClient
    private let model: String
    private let deadline: TimeInterval
    private let reasoningEffort: String
    private let samples: Int
    private let replanEffort: String
    private let routing: PlannerRouting
    private let hedgeAfterMs: Double?
    /// The other route joins a slow round at the first hedge (the default); false leaves it for when the first one fails.
    private let earlyFallback: Bool
    private let realtime: Bool

    /// Plans are `samples` parallel drafts ranked by `PlanScore` (the same latency as one: a fast model is cheap but
    /// inconsistent). Replans after a failure run at `replanEffort`. `deadline` is the ceiling of one ordinary planning
    /// call; `hedgeAfterMs` nil derives the hedge delay from the route's recent latency. `realtime` asks the direct API
    /// to favour the time to the first answer token.
    public init(client: OpenRouterClient, deadline: TimeInterval = ModelPlanner.defaultDeadline, reasoningEffort: String = "none", samples: Int = 3,
                replanEffort: String = "none", routing: PlannerRouting = .automatic, hedgeAfterMs: Double? = nil,
                earlyFallback: Bool = true, model: String = ModelPlanner.model, realtime: Bool = false) {
        self.client = client
        self.model = model
        self.earlyFallback = earlyFallback
        self.hedgeAfterMs = hedgeAfterMs
        self.deadline = deadline
        self.reasoningEffort = reasoningEffort
        self.samples = max(1, samples)
        self.replanEffort = replanEffort
        self.routing = routing
        self.realtime = realtime
    }

    /// Everything the planner can be told (every rule pack and example); one request gets the part that fits it.
    static let system = PlannerPrompt.everything

    /// The ceiling of one planning call. A healthy call without reasoning answers within about two seconds, so one still
    /// out after this long is stalled, not working. Calls that reason get twice as long.
    public static let defaultDeadline: TimeInterval = 5
    static let reasoningDeadlineFactor = 2.0
    /// Output room of an ordinary program, of one that may carry data (path data, table rows), and what reasoning adds.
    static let planTokens = 800
    static let dataTokens = 6000
    static let reasoningTokens = 2200
    /// A truncated answer is asked again with this many times the room, up to the cap: twice from an ordinary start.
    static let roomGrowth = 4
    static let maxRoomTokens = 12_800
    /// Output a healthy call writes per second, at the least.
    static let tokensPerSecond = 500.0
    /// Bytes of goal text to one token of a program that repeats it (fewer than English takes, so other scripts fit).
    static let goalBytesPerToken = 3
    static let minGraceMs = 250.0
    static let maxGraceMs = 500.0
    static let graceShare = 0.25
    public static let defaultHedgeAfterMs = 1500.0
    static let hedgeFactor = 1.8
    static let hedgeRangeMs = 700.0...2500.0
    static let maxHedges = 3
    /// A request with less time than this left is not sent: it could not answer.
    static let minCallSeconds = 0.3
    /// Kept back from the run's remaining time for selecting among the drafts and returning.
    static let reserveMs = 100.0

    // MARK: Routes

    struct Lanes: Equatable {
        var primary: ChatProvider
        var secondary: ChatProvider?
        var drafts: Int
    }

    private var configured: [ChatProvider] {
        switch routing {
        case .openRouter: return [.openRouter]
        case .inception: return [.inception]
        // Until latencies say otherwise the direct API goes first (unless a local OpenAI endpoint is explicitly configured).
        case .automatic: return !client.isLocalOpenAI && client.hasInceptionFallback && OpenRouterClient.isMercury(model) ? [.inception, .openRouter] : [.openRouter]
        }
    }

    /// Where this round's drafts go. A held route gets none: once its hold ran out one small request tests it beside
    /// the round. Only when no route is known to work does a single draft go to the one whose hold ends first, and
    /// nothing follows it there while the route stays held.
    func lanes() -> Lanes {
        let usable = configured.filter { client.standing($0, model: model) == .usable }
        guard !usable.isEmpty else {
            func wait(_ route: ChatProvider) -> Date {
                if case .held(_, let until) = client.standing(route, model: model) { return until }
                return .distantPast
            }
            return Lanes(primary: configured.min { wait($0) < wait($1) } ?? configured[0], secondary: nil, drafts: 1)
        }
        for route in configured where !usable.contains(route) { client.probe(route, model: model) }
        let order = client.ranked(usable, model: model)
        return Lanes(primary: order[0], secondary: order.dropFirst().first, drafts: samples)
    }

    func hedgeDelayMs(_ route: ChatProvider, request: PlanRequest) -> Double {
        if let hedgeAfterMs { return hedgeAfterMs }
        let delay = client.medianLatencyMs(route, model: model).map { min(max($0 * Self.hedgeFactor, Self.hedgeRangeMs.lowerBound), Self.hedgeRangeMs.upperBound) }
            ?? Self.defaultHedgeAfterMs
        // A long answer is not a slow route: a goal that spells out its data is given the time to write it back.
        return delay + Double(Self.carried(request)) / Self.tokensPerSecond * 1000
    }

    // MARK: Budget

    /// What the run has left for this planning call, counted from when the call began.
    struct Budget: Sendable {
        let started = DispatchTime.now()
        let remainingMs: Int?

        var elapsedMs: Double { Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e6 }
        var leftMs: Double? { remainingMs.map { Double($0) - elapsedMs - ModelPlanner.reserveMs } }

        /// The deadline for a request sent now with the given ceiling, nil when too little time is left to send one.
        func seconds(_ ceiling: TimeInterval) -> TimeInterval? {
            let seconds = leftMs.map { min(ceiling, $0 / 1000) } ?? ceiling
            return seconds >= ModelPlanner.minCallSeconds ? seconds : nil
        }

        /// Whether a request sent `ms` from now could still answer.
        func allows(afterMs ms: Double) -> Bool {
            leftMs.map { $0 - ms >= ModelPlanner.minCallSeconds * 1000 } ?? true
        }
    }

    /// What a program has to repeat of a goal that spells its data out (a text to type, rows to enter), in tokens,
    /// beyond what the room of an ordinary program already holds.
    static func carried(_ request: PlanRequest) -> Int {
        max(0, request.goal.utf8.count / goalBytesPerToken - planTokens / 4)
    }

    /// Room for the answer. It costs no time, so it is granted freely: on a word in the goal, on inputs, and by the
    /// length of the goal itself.
    static func room(_ request: PlanRequest, effort: String) -> Int {
        min(maxRoomTokens, (PlannerPrompt.Features(request).carriesData ? dataTokens : planTokens) + carried(request)
            + (effort == "none" ? 0 : reasoningTokens))
    }

    /// The ceiling of a call with `room` for its answer. The request's first call gets what healthy calls take, and
    /// longer only to repeat what the goal spells out: the room it was granted says nothing about how much it will
    /// write. A call asked again because its answer was cut off has shown that it writes more, and gets the time to
    /// fill its room.
    func ceiling(_ request: PlanRequest, effort: String, room: Int) -> TimeInterval {
        let writing = room > Self.room(request, effort: effort) ? room - Self.planTokens : Self.carried(request)
        return deadline * (effort == "none" ? 1 : Self.reasoningDeadlineFactor) + Double(writing) / Self.tokensPerSecond
    }

    // MARK: Planning

    public func plan(_ request: PlanRequest) async throws -> PlanResponse {
        let budget = Budget(remainingMs: request.remainingMs)
        let rateLimitWait = RateLimitWait()
        let lanes = lanes()
        let effort = request.failure == nil ? reasoningEffort : replanEffort
        let hedgeMs = hedgeDelayMs(lanes.primary, request: request)
        // Latency varies widely between identical requests, and requests sent together tend to queue together: while no
        // usable draft has arrived, a fresh request goes out every `hedgeMs`, first on the other route, and only ever
        // on a route in good standing. A draft with nothing against it ends the round at once; one with a flaw waits a
        // short grace for a better sibling. A draft that cannot run is not asked again while its siblings may still
        // answer in their usual time: it is sent back with what was wrong once every draft is back, or at the next
        // hedge when some are still out by then.
        enum Arrival: Sendable { case draft(Draft), grace, hedge }
        let (drafts, accepted) = await withTaskGroup(of: Arrival.self) { group -> ([Draft], Draft?) in
            defer { group.cancelAll() }
            var launched = 0
            func usable(_ route: ChatProvider) -> Bool { client.standing(route, model: model) == .usable }
            func launch(_ provider: ChatProvider, route: Int = 0, repair: Repair? = nil) {
                launched += 1
                let failover = configured.contains { $0 != provider && usable($0) }
                group.addTask { [self] in
                    .draft(await draft(request, effort: effort, route: route, provider: provider, failover: failover, repair: repair, budget: budget,
                                       rateLimitWait: rateLimitWait))
                }
            }
            func after(_ ms: Double, _ arrival: Arrival) {
                group.addTask {
                    try? await Task.sleep(nanoseconds: UInt64(ms * 1e6))
                    return arrival
                }
            }
            for _ in 0..<lanes.drafts { launch(lanes.primary) }
            if budget.allows(afterMs: hedgeMs) { after(hedgeMs, .hedge) }
            var back: [Draft] = []
            // The route the round's drafts are on: the first one, or the one the round moved to.
            var carrier = lanes.primary
            var carrying: Set<ChatProvider> = [lanes.primary]
            var tried: Set<ChatProvider> = [lanes.primary]
            var corrected: Set<UUID> = []
            var hedges = 0
            var graceStarted = false
            // Sends every returned draft that cannot run back to the model, once each, with what was wrong.
            func correct() -> Int {
                var sent = 0
                for failed in back where failed.repair != nil && corrected.insert(failed.id).inserted {
                    guard let route = [failed.provider, carrier].first(where: usable) else { continue }
                    launch(route, repair: failed.repair)
                    sent += 1
                }
                return sent
            }
            while let arrival = await group.next() {
                switch arrival {
                case .grace:
                    return (back, nil)
                case .hedge:
                    // A cancelled round launches nothing (its sleeping timer also ends early).
                    guard !Task.isCancelled, !graceStarted, hedges < Self.maxHedges, budget.allows(afterMs: 0) else { continue }
                    hedges += 1
                    // A route held since the round began (no such model there, a rate limit that is still running)
                    // takes no hedge, and with no route in good standing none is sent.
                    let other = earlyFallback ? configured.first { $0 != carrier && usable($0) } : nil
                    if correct() > 0 {
                        // The corrections are this hedge's requests on their route; a route not tried yet still joins.
                        if let other, tried.insert(other).inserted { launch(other) }
                    } else if let other, hedges % 2 == 1 || !usable(carrier) {
                        tried.insert(other)
                        launch(other)
                    } else if usable(carrier) {
                        launch(carrier, route: hedges)
                    }
                    if budget.allows(afterMs: hedgeMs) { after(hedgeMs, .hedge) }
                case .draft(let draft):
                    back.append(draft)
                    if let a = draft.assessment, a.admissible {
                        if a.isClean { return (back, draft) }
                        if !graceStarted {
                            graceStarted = true
                            let grace = min(max(Self.minGraceMs, min(budget.elapsedMs, hedgeMs) * Self.graceShare), Self.maxGraceMs)
                            after(budget.leftMs.map { min(grace, max(0, $0)) } ?? grace, .grace)
                        }
                    } else if draft.error != nil, !Task.isCancelled, !usable(draft.provider),
                              let second = configured.first(where: { $0 != draft.provider && usable($0) }), carrying.insert(second).inserted {
                        // The route answered that it cannot serve the model (or the key, or more requests right now):
                        // the round moves to the other route, with every draft.
                        carrier = second
                        tried.insert(second)
                        for _ in 0..<lanes.drafts { launch(second) }
                    }
                    guard back.count == launched else { continue }
                    if back.contains(where: { $0.assessment?.admissible ?? false }) || Task.isCancelled { return (back, nil) }
                    // Every draft is back and none can run: the corrections go out beside a fresh draft on a route
                    // not tried yet. A corrected draft that still cannot run is not sent back again.
                    _ = correct()
                    if let fresh = configured.first(where: { !tried.contains($0) && usable($0) }) {
                        tried.insert(fresh)
                        launch(fresh)
                    }
                    if back.count == launched { return (back, nil) }
                }
            }
            return (back, nil)
        }
        return try conclude(drafts, accepted: accepted, request: request)
    }

    /// Picks the round's program and records in the operation's request ledger what became of every other answer.
    private func conclude(_ drafts: [Draft], accepted: Draft?, request: PlanRequest) throws -> PlanResponse {
        let parsed = drafts.filter { $0.program != nil }
        let (best, assessments) = PlanScore.select(parsed.compactMap(\.program), goal: request.goal, observation: request.observation,
                                                   contract: request.contract, visualUnavailable: request.visualUnavailable,
                                                   done: request.done, inputs: request.inputs)
        let chosen = accepted ?? best.flatMap { b in parsed.first { $0.program == b } }
        let ledger = OperationContext.current?.requests
        for draft in parsed where draft.id != chosen?.id {
            for u in draft.usage { ledger?.mark(u.requestId, fate: draft.assessment?.admissible == true ? "discarded" : "rejected") }
        }
        Self.logSelection(assessments, chosen: chosen?.program.map { PlanScore.identifier($0) }, failed: drafts.count - parsed.count)
        guard let chosen, let program = chosen.program else {
            // With nothing to assess the round failed in transit: the first such failure says why.
            if parsed.isEmpty, !drafts.contains(where: { $0.unparsed }), let error = drafts.compactMap(\.error).first { throw error }
            if parsed.isEmpty { throw ModelError.invalidResponse("no draft parsed as a program") }
            let reasons = Set(assessments.flatMap(\.reasons)).sorted().joined(separator: ", ")
            throw ModelError.invalidResponse("no admissible plan among \(parsed.count) draft(s) (\(reasons))")
        }
        return PlanResponse(program: program, raw: chosen.raw, usage: drafts.flatMap(\.usage))
    }

    /// Content-free selection diagnostics on stderr (RCU_DEBUG_SELECTION=1): candidate ids, reason codes, score parts.
    static func logSelection(_ assessments: [PlanScore.Assessment], chosen: String?, failed: Int) {
        guard ProcessInfo.processInfo.environment["RCU_DEBUG_SELECTION"] == "1" else { return }
        var lines = ["selection: \(assessments.count) parsed, \(failed) failed, chosen \(chosen ?? "none")"]
        for a in assessments {
            let parts = a.components.sorted { $0.key < $1.key }.map { "\($0.key)=\(Int($0.value))" }.joined(separator: " ")
            lines.append("  \(a.id) \(a.admissible ? "admissible" : "rejected [\(a.reasons.joined(separator: ","))]") score \(a.score) (\(parts))")
        }
        Diagnostics.write((lines.joined(separator: "\n") + "\n"))
    }

    /// What a draft leaves out of the goal, in words the planner can act on (sent back to it, never logged). Empty
    /// exactly when `PlanScore.assess` admits the program.
    static func missing(_ program: Program, request: PlanRequest) -> [String] {
        PlanScore.gaps(program, goal: request.goal, observation: request.observation, contract: request.contract,
                       visualUnavailable: request.visualUnavailable, done: request.done, inputs: request.inputs).map(words)
    }

    static func words(_ gap: PlanScore.Gap) -> String {
        switch gap {
        case .output(let path): return "save or export to \(path) (type the full path)"
        case .name(let name): return "\"\(name)\""
        case .colour(let hex): return hex
        case .size(let size):
            return size.joined(separator: "×") + " (enter both numbers, or drag or draw across exactly that size on screen: a draw with box=0,0,W,H set to its target's own w×h has one unit to the point, and its data must stay inside the box)"
        case .number(let number, let unit): return "\(number) \(unit) (enter the number)"
        case .savesBeforeChange(let step):
            return "save after the last change: the procedure called in step \(step) saves the file, and later steps change the document without saving again (call procedures that save only at the end, or do the steps yourself)"
        case .format(let traits):
            return "proof of the formatting on the text itself: add style T \"the text\" \(traits.joined(separator: ",")) to done: (a button showing on, or the number in a size field, proves nothing; where the app reports no text styles, ask check \"…\" naming them)"
        case .guessedWindow(let menu):
            return "\"\(menu)\" opens a window you have not seen: make it the last step without guessing that window's title, and end with next: <what remains>"
        case .insertsInsteadOfReplacing(let step):
            return "the goal replaces the whole text, but step \(step) only inserts beside it: write all of it with one set T \"line 1\\nline 2\" (or select all first), then format"
        case .newDocument:
            return "a new document: the goal asks for one, so make it first (the app's New command or cmd+n, then a blank template if it asks) instead of writing into a document already open"
        case .uncommittedCell(let step):
            return "step \(step) leaves the cell it types into uncommitted: a cell holds its text only once Return or Tab committed it, so end that typed text with \\n"
        case .unknownRef(let ref):
            return "\(ref) is not in the observation: use only refs it shows, and escalate when what the goal acts on is not on screen"
        case .visualUnavailable:
            return "no visual grounding (it is unavailable now): name every control by its ref or label instead of mark\"…\", and check outcomes with value, contains, exists, style, color or file instead of check questions"
        }
    }

    // MARK: Drafts

    /// One answer of the model to a planning request, whatever became of it.
    struct Draft: Sendable {
        let id = UUID()
        var provider: ChatProvider
        var raw = ""
        var program: Program?
        var assessment: PlanScore.Assessment?
        /// What to send back so the model corrects this answer (it did not parse, or leaves out part of the goal).
        var repair: Repair?
        var error: Error?
        var usage: [ModelUsage] = []

        var unparsed: Bool { program == nil && repair != nil }
    }

    struct Repair: Sendable {
        var answer: String
        var correction: String
    }

    /// The one rate-limit wait a planning round may take: drafts sent together are limited together, and resending
    /// all of them the moment the limit ends would renew it.
    final class RateLimitWait: Sendable {
        private let taken = Mutex(false)
        func claim() -> Bool { taken.withLock { was in defer { was = true }; return !was } }
    }

    /// Sleeps until the route's rate limit ends when no other route can take the draft, the run has a budget and that
    /// budget still allows a call afterwards, and no other draft of the round has claimed `wait`. True when it waited
    /// the limit out (false when cancelled meanwhile).
    func waitOutRateLimit(_ provider: ChatProvider, failover: Bool, budget: Budget, wait: RateLimitWait? = nil) async -> Bool {
        guard !failover, budget.remainingMs != nil, case .held(429, let until) = client.standing(provider, model: model) else { return false }
        let ms = max(0, until.timeIntervalSinceNow * 1000)
        guard budget.allows(afterMs: ms), wait?.claim() ?? true else { return false }
        do { try await Task.sleep(nanoseconds: UInt64(ms * 1e6)) } catch { return false }
        return true
    }

    func draft(_ request: PlanRequest, effort: String, route: Int = 0, provider: ChatProvider, failover: Bool = false,
               repair: Repair? = nil, budget: Budget = Budget(remainingMs: nil), rateLimitWait: RateLimitWait? = nil) async -> Draft {
        var messages: [[String: Any]] = [["role": "system", "content": PlannerPrompt.system(for: request)],
                                         ["role": "user", "content": PlannerPrompt.user(for: request)]]
        if let repair {
            messages.append(["role": "assistant", "content": repair.answer])
            messages.append(["role": "user", "content": repair.correction])
        }
        var out = Draft(provider: provider)
        var room = Self.room(request, effort: effort)
        let debug = ProcessInfo.processInfo.environment["RCU_DEBUG_DRAFTS"] == "1"
        var waited = false
        while true {
            // A draft sent to a route still under a rate limit (no route was usable) waits it out first.
            if !waited, await waitOutRateLimit(provider, failover: failover, budget: budget, wait: rateLimitWait) { waited = true }
            if Task.isCancelled {
                out.error = CancellationError()
                return out
            }
            guard let seconds = budget.seconds(ceiling(request, effort: effort, room: room)) else {
                out.error = ModelError.timeout("no time left to plan")
                return out
            }
            let r: OpenRouterClient.ChatResult
            do {
                r = try await client.chat(model: model, messages: messages, maxTokens: room, temperature: 0.5, reasoningEffort: effort,
                                          purpose: request.failure == nil ? "plan" : "replan", deadline: seconds, route: route,
                                          provider: provider, failover: failover, realtime: realtime)
            } catch {
                // A rate limit longer than one call may wait is waited out once within what the run has left.
                if !waited, !(error is CancellationError), await waitOutRateLimit(provider, failover: failover, budget: budget, wait: rateLimitWait) {
                    waited = true
                    continue
                }
                out.error = error
                return out
            }
            out.usage.append(r.usage)
            if debug { Diagnostics.write("--- draft (\(provider)\(repair == nil ? "" : ", corrected"))\n\(r.text)\n") }
            if r.finishReason == "length" {
                // The answer ran out of room, not out of ideas: the same request gets more of it, up to the cap.
                OperationContext.current?.requests.mark(r.usage.requestId, fate: "rejected")
                guard room < Self.maxRoomTokens else {
                    out.error = ModelError.invalidResponse("plan truncated (finish_reason length)")
                    return out
                }
                room = min(room * Self.roomGrowth, Self.maxRoomTokens)
                continue
            }
            out.raw = r.text
            do {
                let program = try PlanDSL.parse(r.text)
                let assessment = PlanScore.assess(program, goal: request.goal, observation: request.observation, contract: request.contract,
                                                  visualUnavailable: request.visualUnavailable, done: request.done, inputs: request.inputs)
                out.program = program
                out.assessment = assessment
                if !assessment.admissible {
                    let gaps = assessment.gaps.map(Self.words)
                    if debug { Diagnostics.write("--- gaps: \(gaps.joined(separator: "; "))\n") }
                    OperationContext.current?.requests.mark(r.usage.requestId, fate: "rejected")
                    // A corrected answer that still leaves part of the goal out is not corrected again.
                    if repair == nil {
                        out.repair = Repair(answer: r.text, correction: "That program never does part of the goal: \(gaps.joined(separator: "; ")). Return a complete program only.")
                    }
                }
            } catch {
                OperationContext.current?.requests.mark(r.usage.requestId, fate: "rejected")
                if repair == nil {
                    out.repair = Repair(answer: r.text, correction: "That program did not parse: \(error). Return the corrected program only.")
                } else {
                    out.error = ModelError.invalidResponse("plan did not parse after a retry")
                }
            }
            return out
        }
    }

    // MARK: Answers

    public func answer(question: String, observation: String, sessionId: String) async throws -> (String, ModelUsage) {
        let lanes = lanes()
        do {
            return try await answer(question: question, observation: observation, sessionId: sessionId, provider: lanes.primary, failover: lanes.secondary != nil)
        } catch {
            guard let second = lanes.secondary, !Task.isCancelled, !(error is CancellationError), (error as? URLError)?.code != .cancelled else { throw error }
            return try await answer(question: question, observation: observation, sessionId: sessionId, provider: second, failover: false)
        }
    }

    private func answer(question: String, observation: String, sessionId: String, provider: ChatProvider, failover: Bool) async throws -> (String, ModelUsage) {
        let messages: [[String: Any]] = [
            ["role": "system", "content": "Answer the question about the macOS app described by the observation. Be brief and factual; say \"unknown\" if the observation does not show it."],
            ["role": "user", "content": "<observation>\n\(observation)\n</observation>\n<question>\(question)</question>"],
        ]
        let r = try await client.chat(model: model, messages: messages, maxTokens: 400, temperature: 0.5, reasoningEffort: "none",
                                      purpose: "answer", deadline: deadline, sessionId: sessionId, provider: provider, failover: failover, realtime: realtime)
        return (r.text.trimmingCharacters(in: .whitespacesAndNewlines), r.usage)
    }
}
