import CryptoKit
import Foundation
import RCUCore

/// A small MCP stdio server that speaks both the 2025-11-25 lifecycle (`initialize`) and the 2026-07-28 revision
/// (`server/discover`, per-request `_meta`). Tool calls run concurrently; a call still running when its hand-off is due
/// (see `HandOffPolicy`) continues as a job and returns its handle, so no call outlives the host's tool timeout.
public actor MCPServer {
    public static let modernVersions = ["2026-07-28"]
    public static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    public static let version = "0.2.0"

    static let instructions = """
    Background macOS automation (no key; cursor/front app untouched). \
    Run 0-look `act` when shortcuts, menus or semantic targets (`@btn`/`@field`/`@sheet`) are known; \
    else `look` once (persistent `e#`/`w#`/`m#` refs), batch all steps in `act` and chain from what changed. \
    Prove results with `done:` (`completed` only says steps ran); approve risks via `allow`.
    """

    private let backend: ToolBackend
    private let transport: MessageTransport
    private let policy: HandOffPolicy
    private let structured: Bool
    private let shutdownMs: Int
    private let onIdle: (@Sendable () async -> Void)?
    let jobs = JobManager()
    private var inflight: [String: Task<Void, Never>] = [:]
    private var undeliveredJobs: Set<String> = []
    private var idleHookRunning = false
    private var shuttingDown = false
    private var warmed = false

    /// `structured` false leaves `structuredContent` out of every result (for a host that mishandles it).
    public init(backend: ToolBackend, transport: MessageTransport, policy: HandOffPolicy = HandOffPolicy(), structured: Bool = true,
                shutdownMs: Int = 3_000, onIdle: (@Sendable () async -> Void)? = nil) {
        self.backend = backend
        self.transport = transport
        self.policy = policy
        self.structured = structured
        self.shutdownMs = shutdownMs
        self.onIdle = onIdle
    }

    /// Serves until stdin closes, then stops what is still running.
    public func run() async {
        let stdio = transport as? StdioTransport
        stdio?.enableDeliveryTracking()
        for await data in transport.messages() {
            handle(data)
            stdio?.acknowledgeDelivery()
        }
        await shutdown(reason: "the host closed the connection")
    }

    /// Cancels the calls in flight and the jobs, revokes the operations behind them and returns once their input has
    /// stopped (or `shutdownMs` passed), so the process can exit without leaving a key or button held.
    public func shutdown(reason: String) async {
        shuttingDown = true
        for t in inflight.values { t.cancel() }
        inflight.removeAll()
        undeliveredJobs.removeAll()
        await jobs.cancelAll()
        if !(await backend.stop(reason: reason, timeoutMs: shutdownMs)) {
            serverLog("input of a running operation had not stopped \(shutdownMs) ms after \(reason)")
        }
    }

    /// Starts background backend preparation immediately (used on hot-reloaded boot when the host has already
    /// completed the MCP handshake with the prior process image).
    public func warmUp() {
        warm()
    }

    /// True only when no tool call is inflight, no job is running or awaiting delivery, no tracked desktop operation
    /// is active, and the server is not shutting down.
    public func isQuiescent() async -> Bool {
        guard !shuttingDown, inflight.isEmpty, OperationRegistry.shared.count == 0 else { return false }
        let list = await jobs.list()
        let runningCount = list.filter { $0.state == .running }.count
        let liveIds = Set(list.map(\.id))
        undeliveredJobs.formIntersection(liveIds)
        let undeliveredCount = undeliveredJobs.count
        guard !shuttingDown, inflight.isEmpty, OperationRegistry.shared.count == 0 else { return false }
        return runningCount == 0 && undeliveredCount == 0
    }

    /// Evaluates the quiescence gate and invokes `onIdle` once when the server is completely idle.
    public func checkIdleNow() async {
        guard let onIdle, !idleHookRunning else { return }
        guard await isQuiescent() else { return }
        idleHookRunning = true
        defer { idleHookRunning = false }
        guard await isQuiescent() else { return }
        await onIdle()
    }

    private func scheduleIdleCheck() {
        guard onIdle != nil, !idleHookRunning, !shuttingDown else { return }
        Task { await self.checkIdleNow() }
    }

    /// Emits an MCP `notifications/tools/list_changed` notification to tell the host to refresh `tools/list`.
    public func notifyToolsListChanged() {
        Self.sendToolsListChanged(over: transport)
    }

    public static func sendToolsListChanged(over transport: MessageTransport) {
        Self.send(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"], over: transport)
    }

    /// Starts the backend's preparation once, in the background: the handshake and every later request are answered
    /// without waiting for it.
    private func warm() {
        guard !warmed else { return }
        warmed = true
        let backend = self.backend
        Task.detached { await backend.warmUp() }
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
                "capabilities": ["tools": ["listChanged": true]],
                "serverInfo": Self.serverInfo,
                "instructions": .string(Self.instructions),
            ])
        case "server/discover":
            sendResult(id: id, Self.discoverResult)
            warm()
        case "ping":
            sendResult(id: id, complete([:], modern: isModern(params)))
        case "tools/list":
            var list: [String: JSONValue] = ["tools": .array(ToolCatalog.all.map(\.json))]
            if isModern(params) {
                list["ttlMs"] = .number(Double(Self.cacheTtlMs))
                list["cacheScope"] = "public"
            }
            sendResult(id: id, complete(.object(list), modern: isModern(params)))
            // The stateless lifecycle sends no `initialized`; listing the tools is its sign that calls will follow.
            warm()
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
        case "notifications/initialized":
            warm()
        case "notifications/cancelled":
            guard let rid = params["requestId"] else { return }
            let key = Self.key(rid)
            inflight[key]?.cancel()
            inflight[key] = nil
            scheduleIdleCheck()
        default:
            break  // unknown notifications need no answer
        }
    }

    private func finishCall(key: String, id: JSONValue, result: Result<ToolResult, CallError>, modern: Bool) {
        guard inflight.removeValue(forKey: key) != nil else { return }  // cancelled: no response
        switch result {
        case .success(let r):
            var o: [String: JSONValue] = ["content": .array(r.content.map(\.json))]
            if structured, let s = r.structured { o["structuredContent"] = s }
            if r.isError { o["isError"] = true }
            sendResult(id: id, complete(.object(o), modern: modern))
        case .failure(let e):
            sendError(id: id, code: e.code, message: e.message)
        }
        scheduleIdleCheck()
    }

    // MARK: Tools

    struct CallError: Error {
        var code: Int
        var message: String
    }

    static func ms(from start: DispatchTime, to end: DispatchTime = .now()) -> Int {
        end.uptimeNanoseconds > start.uptimeNanoseconds ? Int((end.uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000) : 0
    }

    func call(_ params: JSONValue) async -> Result<ToolResult, CallError> {
        guard let name = params["name"]?.string else { return .failure(CallError(code: -32602, message: "missing tool name")) }
        let arguments = params["arguments"]?.object ?? [:]
        guard ToolCatalog.named(name) != nil else { return .failure(CallError(code: -32602, message: "unknown tool: \(name)")) }
        if let problem = ToolCatalog.invalidArgument(name, arguments) {
            return .success(.text("error: invalid arguments: \(problem)", isError: true))
        }
        if name == "job" { return .success(await job(arguments)) }

        let policy = self.policy
        let budget = HandOffPolicy.budgetMs(tool: name, arguments: arguments)
        let context = ToolCallContext(policy: policy, budgetMs: budget)
        var relay: ProgressRelay?
        if let token = params["_meta"]?["progressToken"], token != .null {
            let transport = self.transport
            let notifications = ProgressRelay { n, message, fraction in
                var p: [String: JSONValue] = ["progressToken": token, "progress": .number(fraction.map { $0 * 100 } ?? Double(n)),
                                              "message": .string(message)]
                if fraction != nil { p["total"] = 100 }
                Self.send(["jsonrpc": "2.0", "method": "notifications/progress", "params": .object(p)], over: transport)
            }
            context.onProgress { message, fraction in notifications.report(message, fraction) }
            relay = notifications
        }
        // Progress belongs to a request that is still open: once it is answered or cancelled no notification follows,
        // even while its work goes on as a job.
        let silence: @Sendable () -> Void = { [relay] in relay?.close() }
        defer { silence() }

        let backend = self.backend
        let work = Task { try await backend.call(name, arguments: arguments, context: context) }
        enum Race: Sendable { case done(Result<ToolResult, Error>), deadline }
        // First of {work done, hand-off due} wins. (A task group would wait for the work before returning, defeating the deadline.)
        let first: Race = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Race, Never>) in
                let once = OnceFlag()
                let timer = Task {
                    var due = policy.firstCheckMs(budgetMs: budget)
                    while true {
                        let elapsed = context.elapsedMs
                        if elapsed < due { try? await Task.sleep(nanoseconds: UInt64(due - elapsed) * 1_000_000) }
                        if Task.isCancelled { return }
                        // The budget counts from when the work got the desktop, so a call that had to wait for it is
                        // not handed off while its run is still within its own time.
                        due = context.handOffDueMs ?? policy.ceilingMs
                        if context.elapsedMs >= due { break }
                    }
                    if once.claim() { continuation.resume(returning: .deadline) }
                }
                Task {
                    let r: Result<ToolResult, Error>
                    do { r = .success(try await work.value) } catch { r = .failure(error) }
                    timer.cancel()
                    if once.claim() { continuation.resume(returning: .done(r)) }
                }
            }
        } onCancel: {
            work.cancel()
            silence()
        }
        switch first {
        case .done(.success(let r)):
            return .success(r)
        case .done(.failure(let e)):
            return .success(.text("error: \(e)", isError: true))
        case .deadline:
            // The job keeps the complete result (every block, its error flag and outcome), so waiting on it later means
            // exactly what an inline answer would have meant.
            let reached = context.lastProgress
            let id = await jobs.start(name, progress: reached?.message ?? "started", fraction: reached?.fraction, outcome: { jobContext in
                let relay = context.onProgress { message, fraction in jobContext.report(message, fraction: fraction) }
                defer { context.removeProgress(relay) }
                // A report made between the hand-off and this registration is picked up here.
                if let latest = context.lastProgress { jobContext.report(latest.message, fraction: latest.fraction) }
                let r = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                return JobOutcome(state: r.jobState, summary: r.text, payload: r)
            })
            undeliveredJobs.insert(id)
            let elapsed = context.elapsedMs
            let progress = context.lastProgress?.message ?? "started"
            let next = "Call `job` with job_id \"\(id)\" to wait for the result (up to 40 s per call) or to cancel it."
            return .success(ToolResult([.text("""
            status: running as job \(id) (still working after \(elapsed / 1000) s)
            progress: \(progress)
            \(next)
            """)], outcome: JobManager.State.running.rawValue,
            structured: ["status": "running", "job_id": .string(id), "progress": .string(progress), "elapsed_ms": .number(Double(elapsed)),
                         "next": .string(next)]))
        }
    }

    /// How long `cancel` waits for the job to stop, so its answer usually says where the work ended.
    static let cancelSettleMs = 3_000

    func job(_ arguments: [String: JSONValue]) async -> ToolResult {
        let action = arguments["action"]?.string ?? "wait"
        guard ["status", "wait", "cancel"].contains(action) else {
            return .text("error: invalid arguments: `action` must be one of status, wait, cancel (got \"\(action.prefix(40))\")", isError: true)
        }
        guard let id = arguments["job_id"]?.string else {
            if action == "cancel" { return .text("error: invalid arguments: `job_id` is required to cancel a job", isError: true) }
            let list = await jobs.list()
            if list.isEmpty { return .text("no jobs") }
            return .text(list.map(Self.describe).joined(separator: "\n"))
        }
        let status: JobManager.Status?
        switch action {
        case "cancel":
            _ = await jobs.cancel(id)
            status = await jobs.wait(id, timeoutMs: Self.cancelSettleMs)
        case "status":
            status = await jobs.status(id)
        default:
            status = await jobs.wait(id, timeoutMs: min(40_000, max(0, arguments["wait_ms"]?.int ?? 40_000)))
        }
        guard let status else {
            return .text("unknown job \(id) (a finished job is kept only until a few later results have been read)", isError: true)
        }
        var data: [String: JSONValue] = ["id": .string(status.id), "tool": .string(status.name), "state": .string(status.state.rawValue),
                                         "elapsed_ms": .number(status.elapsedMs.rounded())]
        if status.state != .running, let r = status.payload as? ToolResult {
            await jobs.delivered(id)
            undeliveredJobs.remove(id)
            var structured = r.structured
            if case .object(var o)? = structured {
                o["job"] = .object(data)
                structured = .object(o)
            }
            return ToolResult([.text(Self.header(status))] + r.content, isError: r.isError, outcome: r.outcome, structured: structured)
        }
        if status.state != .running {
            await jobs.delivered(id)
            undeliveredJobs.remove(id)
        }
        data["progress"] = .string(status.progress)
        if let r = status.result { data["result"] = .string(r) }
        return ToolResult([.text(Self.describe(status))], isError: status.state == .failed, outcome: status.state.rawValue,
                          structured: ["status": .string(status.state.rawValue), "job": .object(data)])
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
    /// Tool definitions change only across a live hot-reload (which emits `notifications/tools/list_changed`).
    static let cacheTtlMs = 86_400_000

    static var discoverResult: JSONValue {
        [
            "resultType": "complete",
            "supportedVersions": .array(modernVersions.map { .string($0) }),
            "capabilities": ["tools": ["listChanged": true]],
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

/// Sends one request's progress notifications for as long as the request is open.
final class ProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var open = true
    private let send: @Sendable (Int, String, Double?) -> Void

    init(_ send: @escaping @Sendable (Int, String, Double?) -> Void) { self.send = send }

    func report(_ message: String, _ fraction: Double?) {
        lock.withLock {
            guard open else { return }
            count += 1
            send(count, message, fraction)
        }
    }

    /// Once this returns nothing more is sent, including a notification that was being prepared on another thread:
    /// the answer that follows is the last message of its request.
    func close() { lock.withLock { open = false } }
}

extension ToolCatalog {
    /// Deterministic SHA-256 digest of the canonical tool definitions used across hot-reload to decide whether to
    /// emit `notifications/tools/list_changed`.
    public static func catalogHash(for tools: [ToolDefinition] = ToolCatalog.all) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(JSONValue.array(tools.map(\.json)))) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// True when the current tool catalog differs from a previously recorded `catalogHash`.
    public static func hasChanged(since previousHash: String?, current tools: [ToolDefinition] = ToolCatalog.all) -> Bool {
        guard let previousHash else { return false }
        return catalogHash(for: tools) != previousHash
    }
}
