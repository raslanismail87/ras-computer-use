import Foundation
import RCUCore

/// The operations of this process that may be driving the desktop, so that a shutdown (a signal, the host closing
/// stdin) can revoke them all and let them end before the process exits.
public final class OperationRegistry: @unchecked Sendable {
    public static let shared = OperationRegistry()

    private let lock = NSLock()
    private var live: [String: OperationContext] = [:]
    private var stopped: String?
    private var idleWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    public init() {}

    /// Operations that have not returned yet.
    public var count: Int { lock.withLock { live.count } }

    /// Runs `work` as a registered operation. One that starts after `stop` is revoked before it can act.
    public func track<T>(_ ctx: OperationContext, _ work: () async throws -> T) async rethrows -> T {
        let reason: String? = lock.withLock {
            live[ctx.id] = ctx
            return stopped
        }
        if let reason { ctx.signal.revoke(reason) }
        defer {
            let waiting: [CheckedContinuation<Void, Never>] = lock.withLock {
                live[ctx.id] = nil
                guard live.isEmpty else { return [] }
                defer { idleWaiters.removeAll() }
                return Array(idleWaiters.values)
            }
            for w in waiting { w.resume() }
        }
        return try await work()
    }

    /// Revokes every registered operation: nothing of them may act any more, except to release held keys and buttons.
    public func revokeAll(_ reason: String) {
        let contexts: [OperationContext] = lock.withLock {
            stopped = reason
            return Array(live.values)
        }
        for c in contexts { c.signal.revoke(reason) }
    }

    /// Waits until every operation has returned, at most `timeoutMs`.
    private func idle(timeoutMs: Int) async {
        let key = UUID()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let none: Bool = lock.withLock {
                if live.isEmpty { return true }
                idleWaiters[key] = c
                return false
            }
            if none { c.resume(); return }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeoutMs)) * 1_000_000)
                self.lock.withLock { self.idleWaiters.removeValue(forKey: key) }?.resume()
            }
        }
    }

    /// Revokes every operation and gives them `timeoutMs` to return: an operation that ends by itself has sent its
    /// releases and cleaned up. False when one that is still running then has input in progress.
    public func stop(reason: String, timeoutMs: Int) async -> Bool {
        revokeAll(reason)
        await idle(timeoutMs: timeoutMs)
        return lock.withLock { Array(live.values) }.allSatisfy { $0.signal.activeMutations == 0 }
    }
}
