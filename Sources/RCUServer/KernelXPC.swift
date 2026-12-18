import Foundation
import RCUCore

public enum RCUKernelConstants {
    public static let machServiceName = "de.raslan.rcu.xpc"
    public static let appBundleId = "de.raslan.rcu"
    public static let bridgeBundleId = "de.raslan.rcu.bridge"
    public static let protocolVersion = "2.3.0"
    /// Internal progress sentinel emitted by `RCU.app` immediately after acquiring the desktop lease, so the bridge
    /// starts the caller's execution/handoff clock only once the call actually holds the desktop (not while queued).
    public static let leaseAcquiredMarker = "\u{001F}rcu:lease-acquired"

    public static func isCompatiblePingReply(_ reply: String) -> Bool {
        reply.hasPrefix("\(protocolVersion):")
    }
}

/// Caller-side policy constraints forwarded to `RCU.app` on every XPC tool call and intersected with the kernel's
/// own ceilings so a restricted bridge process can never escalate privileges by delegating to `RCU.app`.
public struct XPCConstraints: Codable, Equatable, Sendable {
    public var privacy: PrivacyPolicy
    public var attention: AttentionPolicy
    public var noRemoteImages: Bool

    public init(privacy: PrivacyPolicy = .full,
                attention: AttentionPolicy = .backgroundFirst,
                noRemoteImages: Bool = false) {
        self.privacy = privacy
        self.attention = attention
        self.noRemoteImages = noRemoteImages
    }

    public static let strictest = XPCConstraints(
        privacy: .localEngine,
        attention: .strictBackground,
        noRemoteImages: true
    )
}

/// Race-free single-shot continuation gate: safely delivers a result whether `finish` fires before or after `install`.
private final class OnceContinuation<T: Sendable>: @unchecked Sendable {
    private enum Phase {
        case pending
        case waiting(CheckedContinuation<T, Never>)
        case resolved(T)
    }

    private let lock = NSLock()
    private var phase: Phase = .pending

    /// Installs `continuation`. If already resolved, immediately resumes it with the stored value and returns `false`.
    @discardableResult
    func install(_ continuation: CheckedContinuation<T, Never>) -> Bool {
        let early: T? = lock.withLock {
            switch phase {
            case .pending:
                phase = .waiting(continuation)
                return nil
            case .resolved(let value):
                return value
            case .waiting:
                return nil
            }
        }
        if let early {
            continuation.resume(returning: early)
            return false
        }
        return true
    }

    func finish(_ value: T) {
        let waiting: CheckedContinuation<T, Never>? = lock.withLock {
            switch phase {
            case .pending:
                phase = .resolved(value)
                return nil
            case .waiting(let cont):
                phase = .resolved(value)
                return cont
            case .resolved:
                return nil
            }
        }
        waiting?.resume(returning: value)
    }
}

/// Exported by the thin `rcu` bridge client so `RCU.app` can stream incremental tool progress updates.
@objc public protocol RCUKernelClientXPC {
    func didEmitProgress(_ message: String, forCallId callId: String)
}

/// Exported by `RCU.app` over authenticated XPC. Intentionally exposes only high-level `ToolBackend` tool calls and
/// scoped cancellation — never raw input injection or unrestricted filesystem access.
@objc public protocol RCUKernelXPC {
    func ping(reply: @escaping (String) -> Void)
    func callTool(sessionId: String, callId: String, tool: String, argumentsJSON: String,
                  constraintsJSON: String, budgetMs: Int, reply: @escaping (String) -> Void)
    func cancelCall(sessionId: String, callId: String, reason: String, reply: @escaping (Bool) -> Void)
    func cancelSession(sessionId: String, reply: @escaping (Bool) -> Void)
    func closeSession(sessionId: String, timeoutMs: Int, reply: @escaping (Bool) -> Void)
}

public enum RCUKernelXPCInterfaces {
    public static func server() -> NSXPCInterface {
        NSXPCInterface(with: RCUKernelXPC.self)
    }

    public static func client() -> NSXPCInterface {
        NSXPCInterface(with: RCUKernelClientXPC.self)
    }
}

/// JSON-serializable wire envelope mirroring `ToolResult` (including base64 image blocks and structured content).
public struct ToolResultWire: Codable, Sendable {
    public struct Block: Codable, Sendable {
        public var kind: String // "text" | "image"
        public var text: String?
        public var dataBase64: String?
        public var mimeType: String?

        public init(from block: ContentBlock) {
            switch block {
            case .text(let s):
                self.kind = "text"; self.text = s
            case .image(let data, let mime):
                self.kind = "image"; self.dataBase64 = data.base64EncodedString(); self.mimeType = mime
            }
        }

        public func toContentBlock() -> ContentBlock? {
            switch kind {
            case "text": return .text(text ?? "")
            case "image":
                guard let b64 = dataBase64, let data = Data(base64Encoded: b64) else { return nil }
                return .image(data, mimeType: mimeType ?? "image/jpeg")
            default: return nil
            }
        }
    }

    public var content: [Block]
    public var isError: Bool
    public var outcome: String?
    public var structured: JSONValue?
    public var transportError: String?

    public init(result: ToolResult) {
        self.content = result.content.map(Block.init(from:))
        self.isError = result.isError
        self.outcome = result.outcome
        self.structured = result.structured
        self.transportError = nil
    }

    public init(transportError: String) {
        self.content = [.init(from: .text("error: \(transportError)"))]
        self.isError = true
        self.outcome = "failed"
        self.structured = nil
        self.transportError = transportError
    }

    public func toToolResult() -> ToolResult {
        ToolResult(content.compactMap { $0.toContentBlock() }, isError: isError, outcome: outcome, structured: structured)
    }
}

/// `ToolBackend` adapter used by the thin `rcu mcp` / CLI bridge to forward tool calls into the running `RCU.app`
/// desktop kernel over mutually authenticated XPC. Cancelling a call cancels only its `callId`; stopping this backend
/// closes only its own `sessionId`.
public final class XPCKernelBackend: NSObject, ToolBackend, RCUKernelClientXPC, @unchecked Sendable {
    public typealias FileReader = @Sendable (String) throws -> String

    public let sessionId: String
    public let serviceName: String
    public let codeSigningRequirement: String?
    public let constraints: XPCConstraints
    private let readFile: FileReader?
    private let lock = NSLock()
    private var connection: NSXPCConnection?
    private var verifiedConnection: ObjectIdentifier?
    private var verifyingTask: (connId: ObjectIdentifier, task: Task<Bool, Never>)?
    private var stopping = false
    private var inFlightDispatches = 0
    private var lastStopUnquiesced = false
    private var progressHandlers: [String: @Sendable (String) -> Void] = [:]

    public init(serviceName: String = RCUKernelConstants.machServiceName,
                sessionId: String = "sess-" + UUID().uuidString.prefix(12).lowercased(),
                codeSigningRequirement: String? = nil,
                constraints: XPCConstraints = XPCConstraints(),
                readFile: FileReader? = nil) {
        self.serviceName = serviceName
        self.sessionId = sessionId
        self.codeSigningRequirement = codeSigningRequirement
        self.constraints = constraints
        self.readFile = readFile
        super.init()
    }

    deinit {
        let conn = lock.withLock { () -> NSXPCConnection? in
            defer { connection = nil; verifiedConnection = nil }
            return connection
        }
        conn?.invalidate()
    }

    /// Probes whether `RCU.app`'s XPC service is alive, satisfies `codeSigningRequirement`, and speaks the exact
    /// supported protocol version within `timeoutMs`. Fails closed when `codeSigningRequirement` is missing.
    public static func probe(serviceName: String = RCUKernelConstants.machServiceName,
                             timeoutMs: Int = 250,
                             codeSigningRequirement: String? = nil) async -> Bool {
        guard let req = codeSigningRequirement?.trimmingCharacters(in: .whitespacesAndNewlines), !req.isEmpty else {
            return false
        }
        let conn = NSXPCConnection(machServiceName: serviceName, options: [])
        conn.setCodeSigningRequirement(req)
        conn.remoteObjectInterface = RCUKernelXPCInterfaces.server()
        let ok = await performPing(on: conn, timeoutMs: timeoutMs, shouldResume: true)
        conn.invalidate()
        return ok
    }

    private static func performPing(on conn: NSXPCConnection, timeoutMs: Int, shouldResume: Bool) async -> Bool {
        let once = OnceContinuation<Bool>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                guard once.install(c) else { return }
                if Task.isCancelled {
                    once.finish(false)
                    return
                }
                if shouldResume {
                    conn.invalidationHandler = { once.finish(false) }
                    conn.interruptionHandler = { once.finish(false) }
                    conn.resume()
                }
                let delayMs = max(20, min(10_000, timeoutMs))
                let timer = DispatchWorkItem { once.finish(false) }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: timer)
                guard let proxy = conn.remoteObjectProxyWithErrorHandler({ _ in
                    timer.cancel()
                    once.finish(false)
                }) as? RCUKernelXPC else {
                    timer.cancel()
                    once.finish(false)
                    return
                }
                proxy.ping { reply in
                    timer.cancel()
                    once.finish(RCUKernelConstants.isCompatiblePingReply(reply))
                }
            }
        } onCancel: {
            once.finish(false)
        }
    }

    /// Centralized connection teardown under `lock`: preserves `lastStopUnquiesced` whenever any dispatched call
    /// or active progress listener is still outstanding so concurrent verification failures or interrupts cannot
    /// hide in-flight server work from `stop()` (R6-01, R7-01).
    private func clearConnectionLocked(_ connId: ObjectIdentifier) {
        guard connection.map(ObjectIdentifier.init) == connId else { return }
        if inFlightDispatches > 0 || !progressHandlers.isEmpty {
            lastStopUnquiesced = true
        }
        connection = nil
        verifiedConnection = nil
        if verifyingTask?.connId == connId {
            verifyingTask = nil
        }
    }

    private func ensureConnection(allowWhileStopping: Bool = false) throws -> NSXPCConnection {
        guard let req = codeSigningRequirement?.trimmingCharacters(in: .whitespacesAndNewlines), !req.isEmpty else {
            throw DesktopError.refused("XPC server code-signing requirement unavailable (sign the build or opt in with RCU_ALLOW_ADHOC_IPC=1)")
        }
        return try lock.withLock {
            // Fence connection creation atomically against `stop()` so in-flight calls cannot open a fresh
            // socket after shutdown; only `stop()`'s own drain path sets `allowWhileStopping: true` (R9-03).
            if !allowWhileStopping && stopping {
                throw DesktopError.refused("XPC kernel backend is stopping")
            }
            if let existing = connection { return existing }
            let conn = NSXPCConnection(machServiceName: serviceName, options: [])
            conn.setCodeSigningRequirement(req)
            conn.remoteObjectInterface = RCUKernelXPCInterfaces.server()
            conn.exportedInterface = RCUKernelXPCInterfaces.client()
            conn.exportedObject = self
            let connId = ObjectIdentifier(conn)
            let clear: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                self.lock.withLock {
                    self.clearConnectionLocked(connId)
                }
            }
            conn.invalidationHandler = clear
            conn.interruptionHandler = clear
            conn.resume()
            connection = conn
            verifiedConnection = nil
            return conn
        }
    }

    private func ensureVerifiedConnection(allowWhileStopping: Bool = false) async throws -> NSXPCConnection {
        let conn = try ensureConnection(allowWhileStopping: allowWhileStopping)
        let connId = ObjectIdentifier(conn)
        // Share a single in-progress verification task per connection so concurrent first calls cannot
        // independently time out and invalidate a connection another call already verified and used (R7-01).
        enum VerifyState {
            case verified
            case awaitTask(Task<Bool, Never>)
        }
        let state: VerifyState = lock.withLock {
            if verifiedConnection == connId { return .verified }
            if let existing = verifyingTask, existing.connId == connId { return .awaitTask(existing.task) }
            nonisolated(unsafe) let pingConn = conn
            let task = Task<Bool, Never> {
                await Self.performPing(on: pingConn, timeoutMs: 2_000, shouldResume: false)
            }
            verifyingTask = (connId, task)
            return .awaitTask(task)
        }
        if case .verified = state { return conn }
        guard case .awaitTask(let task) = state else { return conn }
        let ok = await task.value
        try Task.checkCancellation()
        guard ok else {
            let shouldInvalidate: Bool = lock.withLock {
                if verifyingTask?.connId == connId { verifyingTask = nil }
                guard verifiedConnection != connId, connection.map(ObjectIdentifier.init) == connId else { return false }
                clearConnectionLocked(connId)
                return true
            }
            if shouldInvalidate { conn.invalidate() }
            throw DesktopError.refused("RCU.app XPC service failed authentication or protocol version check (expected \(RCUKernelConstants.protocolVersion))")
        }
        lock.withLock {
            if verifyingTask?.connId == connId { verifyingTask = nil }
            if connection.map(ObjectIdentifier.init) == connId {
                verifiedConnection = connId
                // Do NOT clear `lastStopUnquiesced` on ping alone: connectivity does not prove a prior timed-out
                // session finished draining (only an explicit `closeSession` returning `true` clears it — R4-10).
            }
        }
        return conn
    }

    public func didEmitProgress(_ message: String, forCallId callId: String) {
        let handler = lock.withLock { progressHandlers[callId] }
        handler?(message)
    }

    public func call(_ tool: String, arguments: [String: JSONValue], context: ToolCallContext) async throws -> ToolResult {
        try Task.checkCancellation()
        if lock.withLock({ stopping }) {
            throw DesktopError.refused("XPC kernel backend is stopping")
        }
        // Read `program_file` safely inside the bridge process using the bridge host's own protected-file exclusion
        // list (PLUGIN_DATA / CLAUDE_PROJECT_DIR / cwd), then forward validated inline `program` text (R2-07).
        var forwardArgs = arguments
        if tool == "act", forwardArgs["program"] == nil, let path = forwardArgs["program_file"]?.string {
            guard let readFile else {
                return .text("error: `program_file` cannot be forwarded without a bridge file reader", isError: true)
            }
            let text: String
            do {
                text = try readFile(path)
            } catch {
                return .text("error: could not read `program_file`: \(error)", isError: true)
            }
            forwardArgs["program"] = .string(text)
            forwardArgs.removeValue(forKey: "program_file")
        }
        let argsData = try JSONEncoder().encode(JSONValue.object(forwardArgs))
        let argsJSON = String(decoding: argsData, as: UTF8.self)
        let constraintsData = try JSONEncoder().encode(constraints)
        let constraintsJSON = String(decoding: constraintsData, as: UTF8.self)
        let callId = UUID().uuidString.lowercased()
        let rawBudget = forwardArgs["time_budget_ms"]?.int ?? GoalArguments.defaultBudgetMs
        let budgetMs = max(100, min(GoalArguments.maxBudgetMs, rawBudget))

        let conn = try await ensureVerifiedConnection()
        try Task.checkCancellation()

        final class StartFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var fired = false
            func markOnce(_ body: () -> Void) {
                let first = lock.withLock {
                    if fired { return false }
                    fired = true
                    return true
                }
                if first { body() }
            }
        }
        let started = StartFlag()
        let sid = sessionId
        let once = OnceContinuation<Result<String, Error>>()
        final class DispatchFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var dispatched = false
            private var finished = false
            func markDispatched() { lock.withLock { dispatched = true } }
            func finishOnce() -> Bool {
                lock.withLock {
                    guard dispatched, !finished else { return false }
                    finished = true
                    return true
                }
            }
        }
        let dispatchFlag = DispatchFlag()
        defer {
            if dispatchFlag.finishOnce() {
                lock.withLock {
                    inFlightDispatches = max(0, inFlightDispatches - 1)
                    _ = progressHandlers.removeValue(forKey: callId)
                    // A cancelled or transport-failed dispatched call may still be running on the server (R6-01, R8-01).
                    lastStopUnquiesced = true
                }
            }
        }
        let outcome: Result<String, Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                guard once.install(c) else { return }
                if Task.isCancelled {
                    once.finish(.failure(CancellationError()))
                    return
                }
                guard let proxy = conn.remoteObjectProxyWithErrorHandler({ [weak self] err in
                    if dispatchFlag.finishOnce() {
                        self?.lock.withLock {
                            self?.inFlightDispatches = max(0, (self?.inFlightDispatches ?? 1) - 1)
                            _ = self?.progressHandlers.removeValue(forKey: callId)
                            self?.lastStopUnquiesced = true
                        }
                    }
                    once.finish(.failure(DesktopError.failed("RCU.app XPC error: \(err.localizedDescription)")))
                }) as? RCUKernelXPC else {
                    once.finish(.failure(DesktopError.failed("RCU.app XPC proxy unavailable")))
                    return
                }
                // Fence admission, progress registration, dispatch counting, and async XPC enqueue atomically
                // under `lock` so `stop()` can never interleave `closeSession` ahead of `callTool` (R8-01).
                let admitted: Bool = lock.withLock {
                    guard !stopping, connection === conn else { return false }
                    progressHandlers[callId] = { msg in
                        if msg == RCUKernelConstants.leaseAcquiredMarker {
                            started.markOnce { context.markStarted() }
                            return
                        }
                        context.progress(msg)
                    }
                    inFlightDispatches += 1
                    dispatchFlag.markDispatched()
                    proxy.callTool(sessionId: sid, callId: callId, tool: tool, argumentsJSON: argsJSON,
                                   constraintsJSON: constraintsJSON, budgetMs: budgetMs) { [weak self] json in
                        if dispatchFlag.finishOnce() {
                            self?.lock.withLock {
                                self?.inFlightDispatches = max(0, (self?.inFlightDispatches ?? 1) - 1)
                                _ = self?.progressHandlers.removeValue(forKey: callId)
                            }
                        }
                        once.finish(.success(json))
                    }
                    return true
                }
                if !admitted {
                    once.finish(.failure(DesktopError.refused("XPC kernel backend is stopping or connection reset")))
                }
            }
        } onCancel: { [weak self] in
            once.finish(.failure(CancellationError()))
            guard let conn = self?.lock.withLock({ self?.connection }) else { return }
            (conn.remoteObjectProxy as? RCUKernelXPC)?.cancelCall(sessionId: sid, callId: callId, reason: "cancelled") { _ in }
        }

        let replyJSON = try outcome.get()
        started.markOnce { context.markStarted() }
        let wire = try JSONDecoder().decode(ToolResultWire.self, from: Data(replyJSON.utf8))
        return wire.toToolResult()
    }

    public func stop(reason: String, timeoutMs: Int) async -> Bool {
        // Atomically fence new `call()` dispatches before checking whether a server drain is needed (R8-01).
        let (existingConn, needsDrain): (NSXPCConnection?, Bool) = lock.withLock {
            stopping = true
            return (connection, lastStopUnquiesced || inFlightDispatches > 0 || !progressHandlers.isEmpty)
        }
        let conn: NSXPCConnection
        if let existingConn {
            conn = existingConn
        } else if needsDrain {
            // Re-verify quiescence against the server after a prior timed-out stop or interrupted/in-flight dispatch;
            // fail closed if unreachable (R4-10, R7-01).
            guard let reconnected = try? await ensureVerifiedConnection(allowWhileStopping: true) else { return false }
            conn = reconnected
        } else {
            return true
        }
        let sid = sessionId
        let once = OnceContinuation<Bool>()
        let acked = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            guard once.install(c) else { return }
            let delayMs = min(5_000, max(50, timeoutMs))
            let timer = DispatchWorkItem { once.finish(false) }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: timer)
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ _ in
                timer.cancel()
                once.finish(false)
            }) as? RCUKernelXPC else {
                timer.cancel()
                once.finish(false)
                return
            }
            // Enqueue `closeSession` under `lock` so it is strictly ordered after any admitted `callTool` on `conn` (R8-01).
            lock.withLock {
                proxy.closeSession(sessionId: sid, timeoutMs: delayMs) { quiesced in
                    timer.cancel()
                    once.finish(quiesced)
                }
            }
        }
        let reportedQuiesced: Bool = lock.withLock {
            let stillOutstanding = inFlightDispatches > 0 || !progressHandlers.isEmpty
            let ok = acked && !stillOutstanding
            lastStopUnquiesced = !ok
            clearConnectionLocked(ObjectIdentifier(conn))
            return ok
        }
        conn.invalidate()
        return reportedQuiesced
    }
}
