import Foundation

package enum InputInterruption: String, Sendable {
    case externalInput = "external_input"
    case monitorLost = "monitor_lost"
}

/// One operation's permission to change the desktop. Revoking it (cancellation, an expired deadline) refuses every later
/// mutation of that operation, including native work that is already queued; only releases of held keys and buttons
/// still go out. Mutations in progress are counted so ownership is handed on only once they have stopped.
public final class OperationSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var reason: String?
    private var inputInterruption: InputInterruption?
    private var active = 0
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var revocationWaiters: [UUID: @Sendable () -> Void] = [:]

    public init() {}

    public var isRevoked: Bool { lock.withLock { reason != nil } }
    public var revocationReason: String? { lock.withLock { reason } }
    package var interruption: InputInterruption? { lock.withLock { inputInterruption } }
    public var activeMutations: Int { lock.withLock { active } }

    public func revoke(_ why: String) {
        revoke(why, interruption: nil)
    }

    package func revoke(_ why: String, interruption: InputInterruption?) {
        let callbacks: [@Sendable () -> Void] = lock.withLock {
            if reason == nil {
                reason = why
                inputInterruption = interruption
            }
            defer { revocationWaiters.removeAll() }
            return Array(revocationWaiters.values)
        }
        for cb in callbacks { cb() }
    }

    /// Registers a callback invoked immediately if already revoked, or once when `revoke(_:)` fires.
    /// Returns a token for `removeRevocationWaiter(_:)`, or `nil` when invoked immediately.
    @discardableResult
    public func addRevocationWaiter(_ callback: @escaping @Sendable () -> Void) -> UUID? {
        let id = UUID()
        let alreadyRevoked: Bool = lock.withLock {
            if reason != nil { return true }
            revocationWaiters[id] = callback
            return false
        }
        if alreadyRevoked {
            callback()
            return nil
        }
        return id
    }

    public func removeRevocationWaiter(_ id: UUID?) {
        guard let id else { return }
        _ = lock.withLock { revocationWaiters.removeValue(forKey: id) }
    }

    public func check() throws {
        if let r = revocationReason { throw DesktopError.cancelled(r) }
    }

    public func mutation<T>(_ body: () throws -> T) throws -> T {
        try begin()
        defer { end() }
        return try body()
    }

    public func mutation<T>(_ body: () async throws -> T) async throws -> T {
        try begin()
        defer { end() }
        return try await body()
    }

    public func post(_ event: () -> Void) throws {
        try lock.withLock {
            if let reason { throw DesktopError.cancelled(reason) }
            event()
        }
    }

    public func begin() throws {
        try lock.withLock {
            if let reason { throw DesktopError.cancelled(reason) }
            active += 1
        }
    }

    public func end() {
        let ready: [CheckedContinuation<Bool, Never>] = lock.withLock {
            active = max(0, active - 1)
            guard active == 0 else { return [] }
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        for w in ready { w.resume(returning: true) }
    }

    /// Waits until no mutation of this operation runs; false when one is still running after `timeoutMs`.
    public func quiesced(timeoutMs: Int) async -> Bool {
        let id = UUID()
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            let idle: Bool = lock.withLock {
                if active == 0 { return true }
                waiters[id] = c
                return false
            }
            if idle { c.resume(returning: true); return }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeoutMs)) * 1_000_000)
                let pending = self.lock.withLock { self.waiters.removeValue(forKey: id) }
                pending?.resume(returning: false)
            }
        }
    }
}

/// The identity and mutation permission of one tool call or goal, visible to native code through a task local.
public final class OperationContext: Sendable {
    public let id: String
    public let signal: OperationSignal
    package let deadlineUptime: Double?

    @TaskLocal public static var current: OperationContext?

    public init(id: String = UUID().uuidString, signal: OperationSignal = OperationSignal(), deadlineUptime: Double? = nil) {
        self.id = id
        self.signal = signal
        self.deadlineUptime = deadlineUptime
    }
    /// Throws `cancelled` when the current operation may no longer act (also when its Swift task was cancelled).
    public static func checkLive() throws {
        if let deadline = current?.deadlineUptime, ProcessInfo.processInfo.systemUptime >= deadline {
            current?.signal.revoke("turn deadline")
        }
        try current?.signal.check()
        if Task.isCancelled {
            current?.signal.revoke("cancelled")
            throw DesktopError.cancelled("cancelled")
        }
    }
}

/// Optional cross-process exclusion hook layered under `DesktopLease`.
/// Released strictly *after* the current operation's in-flight mutations have quiesced.
public protocol SystemDesktopLock: Sendable {
    func acquire(operationId: String, signal: OperationSignal) async throws
    func release(operationId: String) async
}

/// Exclusive permission to drive the desktop. A cancelled waiter leaves the queue and never acquires it; a holder hands
/// it on only after its native work has stopped, so a caller that already got a timeout cannot overlap the next one.
public actor DesktopLease {
    private var holder: String?
    private var draining: (id: String, since: Date)?
    private var queue: [(id: String, c: CheckedContinuation<Bool, Never>)] = []
    private let systemLock: (any SystemDesktopLock)?
    public let quiesceMs: Int
    public let unavailableAfterMs: Int

    public init(quiesceMs: Int = 10_000, unavailableAfterMs: Int = 15_000,
                systemLock: (any SystemDesktopLock)? = nil) {
        self.quiesceMs = quiesceMs
        self.unavailableAfterMs = unavailableAfterMs
        self.systemLock = systemLock
    }

    public var currentHolder: String? { holder }
    public var waiting: Int { queue.count }

    /// Runs `work` as the only operation allowed to act. Cancellation revokes the context's permission at once; the
    /// lease itself is released only when its native mutations have stopped.
    public func run<T: Sendable>(_ ctx: OperationContext, _ work: @Sendable () async throws -> T) async throws -> T {
        try await acquire(ctx)
        let result: Result<T, Error>
        do {
            let value = try await withTaskCancellationHandler {
                try await OperationContext.$current.withValue(ctx) { try await work() }
            } onCancel: {
                ctx.signal.revoke("cancelled")
            }
            result = .success(value)
        } catch {
            result = .failure(error)
        }
        await release(ctx)
        return try result.get()
    }

    public func acquire(_ ctx: OperationContext) async throws {
        try ctx.signal.check()
        if let d = draining, Date().timeIntervalSince(d.since) * 1000 > Double(unavailableAfterMs) {
            throw DesktopError.timeout("the desktop is unavailable: input of an earlier operation (\(d.id)) has not stopped")
        }
        if holder == nil && draining == nil {
            try Task.checkCancellation()
            holder = ctx.id
            try await acquireSystemLockOrRollback(ctx)
            return
        }
        let token = ctx.signal.addRevocationWaiter { [weak self, id = ctx.id] in
            Task { await self?.withdraw(id) }
        }
        defer { ctx.signal.removeRevocationWaiter(token) }
        let granted = await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled || ctx.signal.isRevoked { c.resume(returning: false) }
                else { queue.append((ctx.id, c)) }
            }
        } onCancel: {
            Task { await self.withdraw(ctx.id) }
        }
        guard granted else {
            try ctx.signal.check()
            ctx.signal.revoke("cancelled while waiting for the desktop")
            throw CancellationError()
        }
        if Task.isCancelled || ctx.signal.isRevoked {
            holder = nil
            handOn()
            try ctx.signal.check()
            ctx.signal.revoke("cancelled")
            throw CancellationError()
        }
        try await acquireSystemLockOrRollback(ctx)
    }

    private func acquireSystemLockOrRollback(_ ctx: OperationContext) async throws {
        guard let systemLock else { return }
        do {
            try await systemLock.acquire(operationId: ctx.id, signal: ctx.signal)
        } catch {
            if holder == ctx.id {
                holder = nil
                handOn()
            }
            throw error
        }
    }

    private func withdraw(_ id: String) {
        guard let i = queue.firstIndex(where: { $0.id == id }) else { return }
        queue.remove(at: i).c.resume(returning: false)
    }

    /// Idempotent: only the holder releases, and the next waiter starts after the holder's mutations have stopped.
    public func release(_ ctx: OperationContext) async {
        guard holder == ctx.id else { return }
        holder = nil
        draining = (ctx.id, Date())
        // A finished operation never acts again, even if a stalled part of it resumes later.
        ctx.signal.revoke("finished")
        while !(await ctx.signal.quiesced(timeoutMs: quiesceMs)) {}
        if let systemLock {
            await systemLock.release(operationId: ctx.id)
        }
        draining = nil
        handOn()
    }

    private func handOn() {
        guard holder == nil, draining == nil, !queue.isEmpty else { return }
        let next = queue.removeFirst()
        holder = next.id
        next.c.resume(returning: true)
    }
}
