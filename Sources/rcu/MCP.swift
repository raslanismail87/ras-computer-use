import ArgumentParser
import Foundation
import RCUCore
import RCUMac
import RCUModels
import RCUServer

struct MCP: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mcp", abstract: "Run as an MCP stdio server (used by Claude Code and Codex).")

    func run() async throws {
        PrivateCopy.relaunch()
        Lifecycle.install()
        let env = ProcessInfo.processInfo.environment
        serverLog("ready (pid \(ProcessInfo.processInfo.processIdentifier))")
        await MCPServer(backend: RCUBackend(), transport: StdioTransport(),
                        policy: HandOffPolicy(ceilingMs: HandOffPolicy.ceilingMs(environment: env), graceMs: TaskEngine.budgetGraceMs),
                        structured: env["RCU_STRUCTURED"] != "0", shutdownMs: Lifecycle.quiesceMs).run()
    }
}

final class RCUBackend: ToolBackend, @unchecked Sendable {
    private let engines = CompletableCache<TaskEngine>()
    /// The tools that drive the UI hold the desktop one at a time; a cancelled call never starts and a finished one cannot act.
    private let ui = DesktopLease()

    /// Runs UI-driving work as the one operation that holds the desktop. The operation is registered, so a shutdown
    /// revokes it; the call's time budget counts from the moment it has the desktop.
    private func exclusive<T: Sendable>(_ context: ToolCallContext, _ work: @Sendable () async throws -> T) async throws -> T {
        if await ui.currentHolder != nil { context.progress("waiting for another call to finish with the desktop") }
        let operation = OperationContext()
        return try await OperationRegistry.shared.track(operation) {
            try await ui.run(operation) {
                context.markStarted()
                return try await work()
            }
        }
    }

    /// Created on first use so the server answers the handshake immediately, and once more on the first call after a
    /// model key became available to an engine made without one.
    private var engine: TaskEngine {
        engines.value(isComplete: { $0.planner != nil }, canComplete: { (try? Models.client()) != nil }, make: EngineFactory.make)
    }

    /// Does ahead of the first call what that call would otherwise wait for: the keys are resolved (through Secrets;
    /// warnings go to stderr), the model client exists with its connection opening, and the system services the
    /// first observation uses are loaded.
    func warmUp() async {
        let start = DispatchTime.now()
        _ = engine
        _ = Permissions.report()
        _ = await desktop.frontmostApp()
        await desktop.prepare()
        serverLog(String(format: "warm in %.0f ms", ms(since: start)))
        // Only a launch by a localized name needs the installed apps' names: they are read last, at low priority.
        await Task.detached(priority: .utility) { AppIndex.prepare() }.value
    }

    func stop(reason: String, timeoutMs: Int) async -> Bool {
        await Lifecycle.quiesce(reason: reason, timeoutMs: timeoutMs)
    }

    func call(_ tool: String, arguments a: [String: JSONValue], context: ToolCallContext) async throws -> ToolResult {
        switch tool {
        case "do": return await doGoal(a, context)
        case "look": return try await look(a)
        case "ask": return try await ask(a)
        case "act": return await act(a, context)
        default: throw DesktopError.unsupported("unknown tool \(tool)")
        }
    }

    private func doGoal(_ a: [String: JSONValue], _ context: ToolCallContext) async -> ToolResult {
        let request: GoalRequest
        do { request = try GoalArguments.goal(a) } catch { return .text("error: invalid arguments: \(error)", isError: true) }
        let engine = self.engine
        Models.keepWarm()
        let result: GoalResult
        do {
            result = try await exclusive(context) { await engine.run(request) { context.progress($0) } }
        } catch {
            return GoalPresentation.notStarted(error)
        }
        return await present(result, app: request.app, image: false, context)
    }

    private func act(_ a: [String: JSONValue], _ context: ToolCallContext) async -> ToolResult {
        let call: GoalArguments.Act
        do { call = try GoalArguments.act(a, read: Models.readFile) } catch { return .text("error: invalid arguments: \(error)", isError: true) }
        let engine = self.engine
        let result: GoalResult
        do {
            result = try await exclusive(context) { await engine.run(program: call.program, request: call.request) { context.progress($0) } }
        } catch {
            return GoalPresentation.notStarted(error)
        }
        return await present(result, app: call.request.app, image: call.image, context)
    }

    /// The longest a result waits for its picture.
    static let pictureMs = 4_000

    /// The result as text and data. A run that stopped short gets a picture of the app's focused window so the host can
    /// see why; a caller may ask for that picture after any run. The picture is taken in the time the call has left
    /// before its hand-off: a run that ended at its hard stop is answered without one rather than turned into a job.
    private func present(_ result: GoalResult, app: String?, image: Bool, _ context: ToolCallContext) async -> ToolResult {
        guard image || GoalPresentation.wantsScreenshot(result) else { return GoalPresentation.toolResult(result) }
        let name = GoalPresentation.pictureApp(requested: app, result: result)
        let allowance = context.allowanceMs(cap: Self.pictureMs)
        guard allowance > 0 else { return GoalPresentation.toolResult(result) }
        let safety = engine.safety
        let jpeg: Data?? = await bounded(ms: allowance) {
            guard let target = try? await desktop.resolveApp(name), AppAccess.refusal(target, safety: safety) == nil else { return nil }
            return try? await self.windowJPEG(target)
        }
        return GoalPresentation.toolResult(result, image: jpeg ?? nil)
    }

    private func look(_ a: [String: JSONValue]) async throws -> ToolResult {
        let target = try await desktop.resolveApp(a["app"]?.string)
        if let refusal = AppAccess.refusal(target, safety: engine.safety) { return refusal }
        let everyWindow = a["focused_only"]?.bool != true
        let options = SnapshotOptions(allWindows: everyWindow, walkAllWindows: a["all_windows"]?.bool == true)
        var snap = try await desktop.snapshot(target, options: options)
        // An app busy with what it was just asked (a dialog opening) may not answer at once: it is asked once more.
        if snap.unanswered, snap.windows.isEmpty, let again = try? await desktop.snapshot(target, options: options) { snap = again }
        // As a run reads the app, so that what is recorded here compares with what a run reports.
        snap = engine.shownForm(snap)
        var blocks: [ContentBlock] = []
        if let query = a["query"]?.string, !query.isEmpty {
            let client = try Models.client()
            Models.keepWarm()
            let full = ObservationRenderer(tokenBudget: 6000).render(snap, menu: try await desktop.menuIndex(target), language: TaskEngine.language)
            let (answer, _) = try await ModelPlanner(client: client).answer(question: query, observation: full, sessionId: client.sessionId)
            blocks.append(.text("app: \(target.name)\nanswer: \(answer)"))
        } else if let needle = a["find"]?.string, !needle.trimmingCharacters(in: .whitespaces).isEmpty {
            // The caller is shown the lines that match: their refs are its to use, and the next `act` reports changes
            // against the app as it is now.
            let menu = (try? await desktop.menuIndex(target)) ?? []
            let found = ObservationRenderer().rendered(snap, finding: needle, menu: menu, language: TaskEngine.language)
            blocks.append(.text(found.text))
            engine.noteShown(snap, refs: found.refs, options: options)
        } else {
            let menu = a["menu"]?.bool == true ? try await desktop.menuIndex(target) : []
            let seen = ObservationRenderer(tokenBudget: a["budget"]?.int ?? 3000).rendered(snap, menu: menu, language: TaskEngine.language)
            blocks.append(.text(seen.text))
            // What the caller sees here is what its refs name and what the next `act` reports changes against.
            engine.noteShown(snap, refs: seen.refs, options: options)
        }
        if a["image"]?.bool == true {
            let focused = (snap.windows.first(where: \.isFocused) ?? snap.windows.first)?.windowId
            do {
                blocks.append(.image(try await windowJPEG(target, windowId: focused), mimeType: "image/jpeg"))
            } catch {
                // What was read is still worth having: an app without a window has nothing to picture.
                blocks.append(.text("(no picture: \(error))"))
            }
        }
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
        if DecisionScreenChecker.remoteImagesDisabled {
            return .text("error: remote images are disabled by RCU_NO_REMOTE_IMAGES; use `look` to read the app as text", isError: true)
        }
        let target = try await desktop.resolveApp(a["app"]?.string)
        if let refusal = AppAccess.refusal(target, safety: engine.safety) { return refusal }
        let client = try Models.client()
        Models.keepWarm()
        let jpeg = try await windowJPEG(target, maxSide: 1024)
        let verdict = try await DecisionJudge(client: client).decide(state: [.text("Screenshot of the \(target.name) window."), .jpeg(jpeg)],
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

    /// A JPEG of the app's window (the focused one unless `windowId` names another), at most about 1.2 megapixels.
    private func windowJPEG(_ app: AppRef, windowId: UInt32? = nil, maxSide: Int? = nil) async throws -> Data {
        let id: UInt32?
        if let windowId { id = windowId } else { id = await focusedWindowId(app) }
        let cap = try await desktop.capture(.window(app, windowId: id))
        let scale = min(1, (1_200_000 / Double(max(1, cap.width * cap.height))).squareRoot())
        let side = maxSide ?? Int(Double(max(cap.width, cap.height)) * scale)
        return try desktop.encodeJPEG(cap, maxSide: side, quality: 0.8)
    }
}
