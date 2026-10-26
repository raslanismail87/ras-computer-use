import Foundation
import RCUCore

/// A small MCP stdio server that speaks both the 2025-11-25 lifecycle (`initialize`) and the 2026-07-28 revision
/// (`server/discover`, per-request `_meta`). Tool calls run concurrently; a call still running at the soft deadline
/// continues as a job and returns its handle, so no call outlives the host's tool timeout.
public actor MCPServer {
    public static let modernVersions = ["2026-07-28"]
    public static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    public static let version = "0.1.0"

    static let instructions = """
    Controls macOS apps. Hand over whole UI tasks with `do` (one call plans, acts, waits and verifies; repeated tasks \
    replay from memory). Use `look` to read an app's state as text, `ask` for visual questions, `job` to follow long work. \
    Irreversible steps (delete, overwrite, send, buy, quit) stop with needs_confirmation until the user approves them via `allow`.
    """

    private let backend: ToolBackend
    private let transport: MessageTransport
    private let softDeadlineMs: Int
    let jobs = JobManager()
    private var inflight: [String: Task<Void, Never>] = [:]

    public init(backend: ToolBackend, transport: MessageTransport, softDeadlineMs: Int = 45_000) {
        self.backend = backend
        self.transport = transport
        self.softDeadlineMs = softDeadlineMs
    }

    /// Serves until stdin closes.
    public func run() async {
        for await data in transport.messages() { handle(data) }
        for t in inflight.values { t.cancel() }
    }

    // MARK: Dispatch

    func handle(_ data: Data) {
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            sendError(id: .null, code: -32700, message: "parse error")
            return
        }
        guard case .object = message else {
            sendError(id: .null, code: -32600, message: "invalid request (batches are not supported)")
            return
        }
        guard let method = message["method"]?.string else { return }  // a response to a request we never send
        let params = message["params"] ?? [:]
        guard let id = message["id"], id != .null else {
            notification(method, params)
            return
        }
        // 2026-07-28: a request carrying the modern `_meta` is served statelessly; its version must be one we speak.
        if method != "initialize", let meta = params["_meta"], let requested = meta["io.modelcontextprotocol/protocolVersion"]?.string {
            guard Self.modernVersions.contains(requested) else {
                sendError(id: id, code: -32022, message: "Unsupported protocol version",
                          data: ["supported": .array((Self.modernVersions + Self.legacyVersions).map { .string($0) }),
                                 "requested": .string(requested)])
                return
            }
            guard meta["io.modelcontextprotocol/clientCapabilities"]?.object != nil else {
                sendError(id: id, code: -32602, message: "missing _meta io.modelcontextprotocol/clientCapabilities")
                return
            }
        } else if method == "server/discover" {
            sendError(id: id, code: -32602, message: "server/discover needs the 2026-07-28 _meta")
            return
        }
        switch method {
        case "initialize":
            let requested = params["protocolVersion"]?.string ?? Self.legacyVersions[0]
            let chosen = Self.legacyVersions.contains(requested) ? requested : Self.legacyVersions[0]
            sendResult(id: id, [
                "protocolVersion": .string(chosen),
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": Self.serverInfo,
                "instructions": .string(Self.instructions),
            ])
        case "server/discover":
            sendResult(id: id, Self.discoverResult)
        case "ping":
            sendResult(id: id, complete([:], modern: isModern(params)))
        case "tools/list":
            var list: [String: JSONValue] = ["tools": .array(ToolCatalog.all.map(\.json))]
            if isModern(params) {
                list["ttlMs"] = .number(Double(Self.cacheTtlMs))
                list["cacheScope"] = "public"
            }
            sendResult(id: id, complete(.object(list), modern: isModern(params)))
        case "tools/call":
            let key = Self.key(id)
            let modern = isModern(params)
            inflight[key] = Task { [weak self] in
                guard let self else { return }
                let result = await self.call(params)
                await self.finishCall(key: key, id: id, result: result, modern: modern)
            }
        default:
            sendError(id: id, code: -32601, message: "method not found: \(method)")
        }
    }

    func notification(_ method: String, _ params: JSONValue) {
        switch method {
        case "notifications/cancelled":
            guard let rid = params["requestId"] else { return }
            let key = Self.key(rid)
            inflight[key]?.cancel()
            inflight[key] = nil
        default:
            break  // notifications/initialized and unknown notifications need no answer
        }
    }

    private func finishCall(key: String, id: JSONValue, result: Result<ToolResult, CallError>, modern: Bool) {
        guard inflight.removeValue(forKey: key) != nil else { return }  // cancelled: no response
        switch result {
        case .success(let r):
            var o: [String: JSONValue] = ["content": .array(r.content.map(\.json))]
            if r.isError { o["isError"] = true }
            sendResult(id: id, complete(.object(o), modern: modern))
        case .failure(let e):
            sendError(id: id, code: e.code, message: e.message)
        }
    }

    // MARK: Tools

    struct CallError: Error {
        var code: Int
        var message: String
    }

    func call(_ params: JSONValue) async -> Result<ToolResult, CallError> {
        guard let name = params["name"]?.string else { return .failure(CallError(code: -32602, message: "missing tool name")) }
        let arguments = params["arguments"]?.object ?? [:]
        let context = ToolCallContext()
        if let token = params["_meta"]?["progressToken"], token != .null {
            let counter = ProgressCounter()
            let transport = self.transport
            context.onProgress { message, fraction in
                let n = counter.next()
                var p: [String: JSONValue] = ["progressToken": token, "progress": .number(fraction.map { $0 * 100 } ?? Double(n)),
                                              "message": .string(message)]
                if fraction != nil { p["total"] = 100 }
                Self.send(["jsonrpc": "2.0", "method": "notifications/progress", "params": .object(p)], over: transport)
            }
        }
        guard ToolCatalog.named(name) != nil else { return .failure(CallError(code: -32602, message: "unknown tool: \(name)")) }
        if let problem = ToolCatalog.invalidArgument(name, arguments) {
            return .success(.text("error: invalid arguments: \(problem)", isError: true))
        }
        if name == "job" { return .success(await job(arguments)) }

        let backend = self.backend
        let work = Task { try await backend.call(name, arguments: arguments, context: context) }
        enum Race: Sendable { case done(Result<ToolResult, Error>), deadline }
        let deadlineMs = name == "paint" ? 0 : softDeadlineMs
        // First of {work done, deadline} wins. (A task group would wait for the work before returning, defeating the deadline.)
        let first: Race = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Race, Never>) in
                let once = OnceFlag()
                Task {
                    let r: Result<ToolResult, Error>
                    do { r = .success(try await work.value) } catch { r = .failure(error) }
                    if once.claim() { continuation.resume(returning: .done(r)) }
                }
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(deadlineMs) * 1_000_000)
                    if once.claim() { continuation.resume(returning: .deadline) }
                }
            }
        } onCancel: { work.cancel() }
        switch first {
        case .done(.success(let r)):
            return .success(r)
        case .done(.failure(let e)):
            return .success(.text("error: \(e)", isError: true))
        case .deadline:
            // The job keeps the complete result (every block, its error flag and outcome), so waiting on it later means
            // exactly what an inline answer would have meant.
            let id = await jobs.start(name, outcome: { jobContext in
                context.onProgress { message, fraction in jobContext.report(message, fraction: fraction) }
                let r = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                return JobOutcome(state: r.jobState, summary: r.text, payload: r)
            })
            let status = await jobs.status(id)
            return .success(.text("""
            status: running as job \(id) (still working after \(deadlineMs / 1000) s)
            progress: \(status?.progress ?? "started")
            Call `job` with job_id "\(id)" to wait for the result (up to 40 s per call) or to cancel it.
            """))
        }
    }

    func job(_ arguments: [String: JSONValue]) async -> ToolResult {
        guard let id = arguments["job_id"]?.string else {
            let list = await jobs.list()
            if list.isEmpty { return .text("no jobs") }
            return .text(list.map(Self.describe).joined(separator: "\n"))
        }
        let status: JobManager.Status?
        switch arguments["action"]?.string ?? "wait" {
        case "cancel": status = await jobs.cancel(id)
        case "status": status = await jobs.status(id)
        default: status = await jobs.wait(id, timeoutMs: min(40_000, max(0, arguments["wait_ms"]?.int ?? 40_000)))
        }
        guard let status else { return .text("unknown job \(id)", isError: true) }
        if status.state != .running, let r = status.payload as? ToolResult {
            return ToolResult([.text(Self.header(status))] + r.content, isError: r.isError, outcome: r.outcome)
        }
        return .text(Self.describe(status), isError: status.state == .failed)
    }

    static func header(_ s: JobManager.Status) -> String {
        "job \(s.id) (\(s.name)): \(s.state.rawValue) after \(Int(s.elapsedMs / 1000)) s"
    }

    static func describe(_ s: JobManager.Status) -> String {
        var lines = [header(s),
                     "progress: \(s.progress)" + (s.fraction.map { String(format: " (%.0f%%)", $0 * 100) } ?? "")]
        if let r = s.result { lines.append(r) }
        if s.state == .running { lines.append("Call `job` again to keep waiting.") }
        return lines.joined(separator: "\n")
    }

    // MARK: Messages

    static let serverInfo: JSONValue = ["name": "ras-computer-use", "title": "Ras Computer Use", "version": .string(version)]
    /// The tool list never changes during a process, so clients may cache discovery and listings for a day.
    static let cacheTtlMs = 86_400_000

    static var discoverResult: JSONValue {
        [
            "resultType": "complete",
            "supportedVersions": .array(modernVersions.map { .string($0) }),
            "capabilities": ["tools": ["listChanged": false]],
            "instructions": .string(instructions),
            "ttlMs": .number(Double(cacheTtlMs)),
            "cacheScope": "public",
            "_meta": ["io.modelcontextprotocol/serverInfo": serverInfo],
        ]
    }

    private func isModern(_ params: JSONValue) -> Bool {
        params["_meta"]?["io.modelcontextprotocol/protocolVersion"] != nil
    }

    /// Modern results carry `resultType` and the server identity; legacy results stay as the 2025-11-25 schema defines.
    private func complete(_ result: JSONValue, modern: Bool) -> JSONValue {
        guard modern, case .object(var o) = result else { return result }
        o["resultType"] = "complete"
        o["_meta"] = ["io.modelcontextprotocol/serverInfo": Self.serverInfo]
        return .object(o)
    }

    static func key(_ id: JSONValue) -> String {
        switch id {
        case .string(let s): return "s:" + s
        case .number(let n): return "n:\(n)"
        default: return "x"
        }
    }

    private func sendResult(id: JSONValue, _ result: JSONValue) {
        Self.send(["jsonrpc": "2.0", "id": id, "result": result], over: transport)
    }

    private func sendError(id: JSONValue, code: Int, message: String, data: JSONValue? = nil) {
        var error: [String: JSONValue] = ["code": .number(Double(code)), "message": .string(message)]
        if let data { error["data"] = data }
        Self.send(["jsonrpc": "2.0", "id": id, "error": .object(error)], over: transport)
    }

    static func send(_ message: JSONValue, over transport: MessageTransport) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(message) else { return }
        transport.send(data)
    }
}

final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool { lock.withLock { if claimed { return false }; claimed = true; return true } }
}

final class ProgressCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
}
