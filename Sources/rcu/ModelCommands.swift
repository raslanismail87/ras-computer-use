import ArgumentParser
import Foundation
import RCUCore
import RCUMac
import RCUModels

enum Models {
    nonisolated(unsafe) private static var cached: OpenRouterClient?

    static func client() throws -> OpenRouterClient {
        if let cached { return cached }
        let c = try OpenRouterClient.fromEnvironment()
        cached = c
        return c
    }

    static func planner() throws -> MercuryPlanner { MercuryPlanner(client: try client()) }
    static func judge() throws -> LunaJudge { LunaJudge(client: try client()) }
}

struct Setup: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Install OPENROUTER_API_KEY into the per-user config (for hosts that do not forward env vars).")
    @Option(help: "A .env file containing OPENROUTER_API_KEY.") var from: String

    func run() async throws {
        let dest = try Secrets.installUserEnv(from: from)
        print("installed OPENROUTER_API_KEY into \(dest) (mode 600)")
    }
}

struct Ask: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Ask typed questions about an app's window (one Luna request).")
    @Option var app: String?
    @Option(name: .customLong("yes"), help: "A yes/no question (repeatable).") var yesNo: [String] = []
    @Option(help: "A choice question 'question|opt1,opt2,…' (repeatable).") var choice: [String] = []
    @Option var maxSide = 1024

    func run() async throws {
        let target = try await desktop.resolveApp(app)
        let t0 = DispatchTime.now()
        let cap = try await desktop.capture(.window(target, windowId: nil))
        let jpeg = try desktop.encodeJPEG(cap, maxSide: maxSide, quality: 0.8)
        let captureMs = ms(since: t0)
        var questions: [Question] = []
        for (i, q) in yesNo.enumerated() { questions.append(.yesNo("q\(i + 1)", q)) }
        for (i, c) in choice.enumerated() {
            let parts = c.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { throw ValidationError("choice must be 'question|a,b,c'") }
            let opts = Dictionary(uniqueKeysWithValues: parts[1].split(separator: ",").map { (String($0).trimmingCharacters(in: .whitespaces), String($0).trimmingCharacters(in: .whitespaces)) })
            questions.append(.choice("c\(i + 1)", parts[0], opts))
        }
        guard !questions.isEmpty else { throw ValidationError("give at least one --yes or --choice") }
        let verdict = try await Models.judge().decide(state: [.text("Screenshot of the \(target.name) window."), .jpeg(jpeg)],
                                                      questions: questions, sessionId: try Models.client().sessionId)
        for q in questions {
            switch verdict.answers[q.name] {
            case .yesNo(let p): print("\(q.instructions) → \(p >= 0.5 ? "yes" : "no") (p(yes)=\(String(format: "%.2f", p)))")
            case .choice(let c, let probs, _): print("\(q.instructions) → \(c) (p=\(String(format: "%.2f", probs[c] ?? 0)))")
            case .score(let s, _, _): print("\(q.instructions) → \(s)")
            case nil: print("\(q.instructions) → no answer")
            }
        }
        print(String(format: "(capture+encode %.0f ms, one Luna request %.0f ms, %d input tokens, %d questions)", captureMs,
                     verdict.usage.latencyMs, verdict.usage.inputTokens, questions.count))
    }
}

struct DevPlan: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "plan", abstract: "Plan a goal for an app with Mercury (no execution).")
    @Option var app: String?
    @Option(help: "Mercury reasoning effort (none, low, medium, high).") var effort = "none"
    @Option(help: "Plan the same goal N times to compare plans.") var runs = 1
    @Option(help: "Mercury route: auto (OpenRouter with optional Inception fallback), openrouter, or inception.") var mercuryRoute = "auto"
    @Argument var goal: String

    func run() async throws {
        guard let routing = MercuryRouting(rawValue: mercuryRoute) else { throw ValidationError("unknown Mercury route: \(mercuryRoute)") }
        let target = try await desktop.resolveApp(app)
        let snap = try await desktop.snapshot(target, options: SnapshotOptions())
        let menu = try await desktop.menuIndex(target)
        let observation = ObservationRenderer().render(snap, menu: menu)
        let client = try Models.client()
        let planner = MercuryPlanner(client: client, deadline: 20, reasoningEffort: effort, routing: routing)
        let procedures = EngineFactory.make().procedures(for: target)
        if !procedures.isEmpty { print("procedures: \(procedures.joined(separator: " | "))") }
        for i in 1...max(1, runs) {
            let t0 = DispatchTime.now()
            let r = try await planner.plan(PlanRequest(goal: goal, observation: observation, sessionId: client.sessionId, procedures: procedures))
            if runs > 1 { print("--- run \(i)") }
            print(PlanDSL.serialize(r.program))
            print(String(format: "(%d steps, %.0f ms total, %d planning call(s), %d output tokens)", r.program.steps.count, ms(since: t0),
                         r.usage.count, r.usage.map(\.outputTokens).reduce(0, +)))
        }
    }
}

struct DevModels: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "models", abstract: "Check model reachability and connection reuse.")
    @Option(help: "Mercury route: auto, openrouter, or inception.") var mercuryRoute = "auto"
    @Flag(help: "Check Mercury without requiring a healthy Luna endpoint.") var mercuryOnly = false

    func run() async throws {
        guard let routing = MercuryRouting(rawValue: mercuryRoute) else { throw ValidationError("unknown Mercury route: \(mercuryRoute)") }
        let client = try Models.client()
        let judge = LunaJudge(client: client, hedge: false)
        for i in (mercuryOnly ? [] : [1, 2, 3]) {
            let v = try await judge.decide(state: [.text("The sky is blue on a clear day.")], questions: [.yesNo("q", "The statement is true.")],
                                           sessionId: client.sessionId)
            try await Task.sleep(nanoseconds: 1_500_000_000)
            let rec = Telemetry.shared.snapshot().last
            print("luna call \(i): \(String(format: "%.0f", v.usage.latencyMs)) ms, reused connection: \(rec?.reusedConnection.map(String.init) ?? "unknown")")
        }
        let started = DispatchTime.now()
        let (text, usage) = try await MercuryPlanner(client: client, routing: routing).answer(question: "What is 2+3?", observation: "calculator", sessionId: client.sessionId)
        let route = Telemetry.shared.snapshot().last?.purpose.hasSuffix(".inception") == true ? "inception" : "openrouter"
        print("mercury (\(route)): \"\(text)\" in \(String(format: "%.0f", ms(since: started))) ms total (successful request \(String(format: "%.0f", usage.latencyMs)) ms)")
    }
}

struct DevGround: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ground", abstract: "Locate an unlabeled control with Set-of-Mark + Luna.")
    @Option var app: String?
    @Option var describe: String
    @Option(help: "x,y,w,h region to search (default: whole window)") var region: String?
    @Option var out: String?

    func run() async throws {
        let target = try await desktop.resolveApp(app)
        let snap = try await desktop.snapshot(target, options: SnapshotOptions(allWindows: false))
        let cap = try await desktop.capture(.window(target, windowId: snap.windows.first?.windowId))
        let area = try region.map(parseRect)
        let axFrames = snap.elements.filter { $0.label == nil && $0.frame != nil }.compactMap(\.frame)
        let t0 = DispatchTime.now()
        let covered = snap.elements.filter { $0.label != nil && $0.isInteractive }.compactMap(\.frame)
        let candidates = MarkOverlay.candidates(in: cap, region: area, axFrames: axFrames, covered: covered)
        if let out, let data = MarkOverlay.render(cap, marks: candidates, crop: area) { try data.write(to: URL(fileURLWithPath: out)) }
        guard let g = try await MarkOverlay.ground(describe, image: cap, candidates: candidates, crop: area, judge: Models.judge(),
                                                   sessionId: try Models.client().sessionId) else {
            print("no mark chosen among \(candidates.count) candidates"); return
        }
        print(String(format: "mark %d of %d → %@ centre (%.0f, %.0f), p=%.2f, %.0f ms total", g.mark, g.candidates, g.rect.compact,
                     g.rect.center.x, g.rect.center.y, g.probability, ms(since: t0)))
    }
}
