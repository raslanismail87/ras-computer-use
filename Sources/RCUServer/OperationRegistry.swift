import Foundation
import RCUCore

/// The operations of this process that may be driving the desktop, so that a shutdown (a signal, the host closing
/// stdin) can revoke them all and let them end before the process exits.
public final class OperationRegistry: @unchecked Sendable {
    public static let shared = OperationRegistry()

    private struct Entry {
        let context: OperationContext
        let scope: String?
        let callId: String?
    }

    private static let maxTombstones = 4_096

    private let lock = NSLock()
    private var live: [String: Entry] = [:]
    private var stopped: String?
    private var closedScopes: Set<String> = []
    private var closedScopeOrder: [String] = []
    private var revokedCallIds: Set<String> = []
    private var revokedCallOrder: [String] = []
    private var idleWaiters: [UUID: (scope: String?, continuation: CheckedContinuation<Void, Never>)] = [:]
    private var idleCallbacks: [UUID: (scope: String, handler: @Sendable () -> Void)] = [:]

    public init() {}

    /// Operations that have not returned yet.
    public var count: Int { lock.withLock { live.count } }

    /// Collision-free length-prefixed composite call identifier (immune to embedded `::` or `|` delimiters).
    public static func makeCallKey(clientId: String, sessionId: String, callId: String) -> String {
        "\(clientId.utf8.count):\(clientId)|\(sessionId.utf8.count):\(sessionId)|\(callId.utf8.count):\(callId)"
    }

    /// Synchronously reserves an operation at admission time (before spawning unstructured async work).
    /// Atomically rejects duplicate live operation IDs or call IDs so a repeated caller ID can never overwrite a live
    /// entry. Returns a denial reason and immediately revokes `ctx.signal` on rejection.
    @discardableResult
    public func reserve(_ ctx: OperationContext, scope: String? = nil, callId: String? = nil) -> String? {
        let reason: String? = lock.withLock {
            if let stopped { return stopped }
            if let scope, closedScopes.contains(scope) { return "session closed" }
            if let callId, revokedCallIds.remove(callId) != nil { return "cancelled" }
            if live[ctx.id] != nil { return "duplicate operation id" }
            if let callId, live.values.contains(where: { $0.callId == callId }) { return "duplicate call id" }
            live[ctx.id] = Entry(context: ctx, scope: scope, callId: callId)
            return nil
        }
        if let reason {
            ctx.signal.revoke(reason)
        }
        return reason
    }

    /// Removes a previously reserved operation only if the entry matches `ctx` identity, and wakes ready idle waiters.
    public func release(_ ctx: OperationContext) {
        let (waiting, callbacks): ([CheckedContinuation<Void, Never>], [@Sendable () -> Void]) = lock.withLock {
            guard live[ctx.id]?.context === ctx else { return ([], []) }
            live.removeValue(forKey: ctx.id)
            return (drainReadyWaitersLocked(), drainReadyCallbacksLocked())
        }
        for w in waiting { w.resume() }
        for cb in callbacks { cb() }
    }

    /// Removes a previously reserved operation and wakes any idle waiters whose filter is now satisfied.
    public func release(id: String) {
        let (waiting, callbacks): ([CheckedContinuation<Void, Never>], [@Sendable () -> Void]) = lock.withLock {
            guard live.removeValue(forKey: id) != nil else { return ([], []) }
            return (drainReadyWaitersLocked(), drainReadyCallbacksLocked())
        }
        for w in waiting { w.resume() }
        for cb in callbacks { cb() }
    }

    /// Runs `work` as a registered operation (optionally tagged with `scope` for scoped revocation that does not
    /// poison the entire registry). One that starts after `stop` or on a permanently closed scope is revoked immediately.
    public func track<T>(_ ctx: OperationContext, scope: String? = nil, callId: String? = nil,
                         _ work: () async throws -> T) async rethrows -> T {
        let (reason, ownsEntry): (String?, Bool) = lock.withLock {
            if live[ctx.id] != nil {
                if let stopped { return (stopped, false) }
                if let scope, closedScopes.contains(scope) { return ("session closed", false) }
                return (nil, false)
            }
            live[ctx.id] = Entry(context: ctx, scope: scope, callId: callId)
            if let stopped { return (stopped, true) }
            if let scope, closedScopes.contains(scope) { return ("session closed", true) }
            if let callId, revokedCallIds.remove(callId) != nil { return ("cancelled", true) }
            return (nil, true)
        }
        if let reason { ctx.signal.revoke(reason) }
        defer {
            if ownsEntry { release(ctx) }
        }
        return try await work()
    }

    /// Revokes only registered operations tagged with `scope` without setting the process-wide `stopped` flag.
    /// Pass `permanent: true` when closing a session incarnation so late `reserve`/`track` calls on `scope` are rejected.
    public func revoke(scope: String, reason: String, permanent: Bool = false) {
        let contexts: [OperationContext] = lock.withLock {
            if permanent { recordClosedScopeLocked(scope) }
            return live.values.compactMap { $0.scope == scope ? $0.context : nil }
        }
        for c in contexts { c.signal.revoke(reason) }
    }

    /// Revokes a single call by `callId`. If the call has not yet reached `reserve`, records a tombstone so a racing
    /// admission is rejected immediately upon arrival.
    @discardableResult
    public func revoke(callId: String, reason: String) -> Bool {
        let contexts: [OperationContext] = lock.withLock {
            let matching = live.values.compactMap { $0.callId == callId ? $0.context : nil }
            if matching.isEmpty {
                recordRevokedCallLocked(callId)
            }
            return matching
        }
        for c in contexts { c.signal.revoke(reason) }
        return !contexts.isEmpty
    }

    /// Revokes every registered operation: nothing of them may act any more, except to release held keys and buttons.
    public func revokeAll(_ reason: String) {
        let contexts: [OperationContext] = lock.withLock {
            stopped = reason
            return live.values.map(\.context)
        }
        for c in contexts { c.signal.revoke(reason) }
    }

    /// Invokes `handler` once (outside the registry lock) as soon as `scope` has no live operations, or immediately
    /// if `scope` is already idle. Never leaks a continuation or fires before completion (R6-08).
    public func onScopeIdle(_ scope: String, _ handler: @escaping @Sendable () -> Void) {
        let immediate: Bool = lock.withLock {
            if isIdleLocked(scope: scope) { return true }
            idleCallbacks[UUID()] = (scope, handler)
            return false
        }
        if immediate { handler() }
    }

    /// Waits until every operation matching `scope` has returned (and released any desktop lease), or `timeoutMs`.
    public func waitForScopeIdle(_ scope: String, timeoutMs: Int) async -> Bool {
        await idle(scope: scope, timeoutMs: timeoutMs)
        return lock.withLock {
            !live.values.contains { $0.scope == scope }
        }
    }

    /// Waits until every operation has returned, at most `timeoutMs`.
    private func idle(scope: String? = nil, timeoutMs: Int) async {
        let key = UUID()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let none: Bool = lock.withLock {
                if isIdleLocked(scope: scope) { return true }
                idleWaiters[key] = (scope, c)
                return false
            }
            if none { c.resume(); return }
            let ns = Deadline.clampedNanoseconds(ms: timeoutMs)
            Task {
                try? await Task.sleep(nanoseconds: ns)
                self.lock.withLock { self.idleWaiters.removeValue(forKey: key)?.continuation }?.resume()
            }
        }
    }

    /// Revokes every operation and gives them `timeoutMs` to return: an operation that ends by itself has sent its
    /// releases and cleaned up. False when one that is still running then has input in progress.
    public func stop(reason: String, timeoutMs: Int) async -> Bool {
        revokeAll(reason)
        await idle(scope: nil, timeoutMs: timeoutMs)
        return lock.withLock { live.values.map(\.context) }.allSatisfy { $0.signal.activeMutations == 0 }
    }

    private func isIdleLocked(scope: String?) -> Bool {
        guard let scope else { return live.isEmpty }
        return !live.values.contains { $0.scope == scope }
    }

    private func drainReadyWaitersLocked() -> [CheckedContinuation<Void, Never>] {
        var ready: [CheckedContinuation<Void, Never>] = []
        var removeKeys: [UUID] = []
        for (k, waiter) in idleWaiters {
            if isIdleLocked(scope: waiter.scope) {
                ready.append(waiter.continuation)
                removeKeys.append(k)
            }
        }
        for k in removeKeys { idleWaiters.removeValue(forKey: k) }
        return ready
    }

    private func drainReadyCallbacksLocked() -> [@Sendable () -> Void] {
        guard !idleCallbacks.isEmpty else { return [] }
        var ready: [@Sendable () -> Void] = []
        var removeKeys: [UUID] = []
        for (k, entry) in idleCallbacks {
            if isIdleLocked(scope: entry.scope) {
                ready.append(entry.handler)
                removeKeys.append(k)
            }
        }
        for k in removeKeys { idleCallbacks.removeValue(forKey: k) }
        return ready
    }

    private func recordClosedScopeLocked(_ scope: String) {
        if closedScopes.insert(scope).inserted {
            closedScopeOrder.append(scope)
            if closedScopeOrder.count > Self.maxTombstones {
                let oldest = closedScopeOrder.removeFirst()
                closedScopes.remove(oldest)
            }
        }
    }

    private func recordRevokedCallLocked(_ callId: String) {
        if revokedCallIds.insert(callId).inserted {
            revokedCallOrder.append(callId)
            if revokedCallOrder.count > Self.maxTombstones {
                let oldest = revokedCallOrder.removeFirst()
                revokedCallIds.remove(oldest)
            }
        }
    }
}
