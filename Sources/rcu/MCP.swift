import ArgumentParser
import Foundation
import RCUCore
import RCUMac
import RCUModels
import RCUServer

struct MCP: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mcp", abstract: "Run as an MCP stdio server (used by Claude Code and Codex).")

    func run() async throws {
        serverLog("ready (pid \(ProcessInfo.processInfo.processIdentifier))")
        await MCPServer(backend: RCUBackend(), transport: StdioTransport()).run()
    }
}

final class RCUBackend: ToolBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _engine: TaskEngine?
    /// The tools that drive the UI hold the desktop one at a time; a cancelled call never starts and a finished one cannot act.
    private let ui = DesktopLease()

    private func exclusive<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        try await ui.run(OperationContext(), work)
    }

    /// Created on first use so the server answers the handshake immediately.
    private var engine: TaskEngine {
        lock.withLock {
            if let e = _engine { return e }
            let e = EngineFactory.make()
            _engine = e
            return e
        }
    }

    func call(_ tool: String, arguments a: [String: JSONValue], context: ToolCallContext) async throws -> ToolResult {
        switch tool {
        case "do": return try await doGoal(a, context)
        case "look": return try await look(a)
        case "ask": return try await ask(a)
        case "act": return try await act(a, context)
        default: throw DesktopError.unsupported("unknown tool \(tool)")
        }
    }

    private func allow(_ a: [String: JSONValue]) throws -> Set<RiskClass> {
        try Set((a["allow"]?.array ?? []).compactMap(\.string).map { s in
            guard let r = RiskClass(rawValue: s) else { throw DesktopError.failed("unknown risk class \(s)") }
            return r
        })
    }

    private func doGoal(_ a: [String: JSONValue], _ context: ToolCallContext) async throws -> ToolResult {
        guard let goal = a["goal"]?.string, !goal.isEmpty else { return .text("`goal` is required", isError: true) }
        let request = GoalRequest(app: a["app"]?.string, goal: goal, successCriterion: a["success_criterion"]?.string,
                                  timeBudgetMs: a["time_budget_ms"]?.int ?? 45_000, allow: try allow(a),
                                  delivery: a["foreground"]?.bool == true ? .foreground : .backgroundFirst)
        let engine = self.engine
        let result: GoalResult
        do {
            result = try await exclusive { await engine.run(request) { context.progress($0) } }
        } catch {
            return .text("status: failed\nsummary: not started: \(error)", isError: true)
        }
        return await goalResult(result, app: a["app"]?.string)
    }

    private func act(_ a: [String: JSONValue], _ context: ToolCallContext) async throws -> ToolResult {
        guard let text = a["program"]?.string else { return .text("`program` is required", isError: true) }
        let program: Program
        do { program = try PlanDSL.parse(text) } catch { return .text("the program does not parse: \(error)", isError: true) }
        let request = GoalRequest(app: a["app"]?.string, goal: program.template ?? "act", allow: try allow(a),
                                  delivery: a["foreground"]?.bool == true ? .foreground : .backgroundFirst)
        let engine = self.engine
        let result: GoalResult
        do {
            result = try await exclusive { await engine.run(program: program, request: request) { context.progress($0) } }
        } catch {
            return .text("status: failed\nsummary: not started: \(error)", isError: true)
        }
        return await goalResult(result, app: a["app"]?.string)
    }

    /// Compact text; a failed or stuck goal also gets a picture of the app so the host can see why.
    private func goalResult(_ result: GoalResult, app: String?) async -> ToolResult {
        var blocks: [ContentBlock] = [.text(result.compactText)]
        if result.status == .failed || result.status == .needsHelp,
           let target = try? await desktop.resolveApp(app ?? result.app), let jpeg = try? await windowJPEG(target) {
            blocks.append(.image(jpeg, mimeType: "image/jpeg"))
        }
        return ToolResult(blocks, isError: result.status == .failed,
                          outcome: result.cancellation != nil ? JobManager.State.cancelled.rawValue : result.status.rawValue)
    }

    private func look(_ a: [String: JSONValue]) async throws -> ToolResult {
        let target = try await desktop.resolveApp(a["app"]?.string)
        let snap = try await desktop.snapshot(target, options: SnapshotOptions(allWindows: a["focused_only"]?.bool != true))
        let menu = a["menu"]?.bool == true ? try await desktop.menuIndex(target) : []
        let text = ObservationRenderer(tokenBudget: a["budget"]?.int ?? 3000).render(snap, menu: menu, language: TaskEngine.language)
        var blocks: [ContentBlock] = []
        if let query = a["query"]?.string, !query.isEmpty {
            let client = try Models.client()
            let full = ObservationRenderer(tokenBudget: 6000).render(snap, menu: try await desktop.menuIndex(target), language: TaskEngine.language)
            let (answer, _) = try await MercuryPlanner(client: client).answer(question: query, observation: full, sessionId: client.sessionId)
            blocks.append(.text("app: \(target.name)\nanswer: \(answer)"))
        } else {
            blocks.append(.text(text))
        }
        if a["image"]?.bool == true { blocks.append(.image(try await windowJPEG(target, windowId: snap.windows.first?.windowId), mimeType: "image/jpeg")) }
        return ToolResult(blocks)
    }

    private func ask(_ a: [String: JSONValue]) async throws -> ToolResult {
        let items = a["questions"]?.array ?? []
        guard !items.isEmpty else { return .text("give at least one question", isError: true) }
        var questions: [Question] = []
        for (i, item) in items.enumerated() {
            guard let q = item["question"]?.string else { return .text("question \(i + 1) has no text", isError: true) }
            let options = (item["options"]?.array ?? []).compactMap(\.string)
            switch item["kind"]?.string ?? "yes_no" {
            case "choice":
                guard options.count >= 2 else { return .text("choice question \(i + 1) needs at least two options", isError: true) }
                questions.append(.choice("q\(i + 1)", q, Dictionary(options.map { ($0, $0) }, uniquingKeysWith: { a, _ in a })))
            case "score":
                guard options.count >= 2 else { return .text("score question \(i + 1) needs at least two ordered levels", isError: true) }
                questions.append(Question(name: "q\(i + 1)", instructions: q, kind: .score(options)))
            default:
                questions.append(.yesNo("q\(i + 1)", q))
            }
        }
        let target = try await desktop.resolveApp(a["app"]?.string)
        let jpeg = try await windowJPEG(target, maxSide: 1024)
        let client = try Models.client()
        let verdict = try await LunaJudge(client: client).decide(state: [.text("Screenshot of the \(target.name) window."), .jpeg(jpeg)],
                                                                 questions: questions, sessionId: client.sessionId)
        var lines: [String] = []
        for q in questions {
            switch verdict.answers[q.name] {
            case .yesNo(let p): lines.append("\(q.instructions) → \(p >= 0.5 ? "yes" : "no") (p(yes)=\(String(format: "%.2f", p)))")
            case .choice(let c, let probs, _): lines.append("\(q.instructions) → \(c) (p=\(String(format: "%.2f", probs[c] ?? 0)))")
            case .score(let s, _, let conf): lines.append("\(q.instructions) → \(String(format: "%.2f", s)) (confidence \(String(format: "%.2f", conf)))")
            case nil: lines.append("\(q.instructions) → no answer")
            }
        }
        lines.append("(visual answers can be wrong about fine detail; prefer `look` for text, values and formatting)")
        return .text(lines.joined(separator: "\n"))
    }

    /// A JPEG of the app window, at most about 1.2 megapixels.
    private func windowJPEG(_ app: AppRef, windowId: UInt32? = nil, maxSide: Int? = nil) async throws -> Data {
        let cap = try await desktop.capture(.window(app, windowId: windowId))
        let scale = min(1, (1_200_000 / Double(max(1, cap.width * cap.height))).squareRoot())
        let side = maxSide ?? Int(Double(max(cap.width, cap.height)) * scale)
        return try desktop.encodeJPEG(cap, maxSide: side, quality: 0.8)
    }
}
