import Foundation

/// A hard upper bound for async work. The work is cancelled when time runs out and the caller returns at once,
/// so a wait that ignores cancellation (a capture stream that never delivers) cannot hold a run past its budget.
public enum Deadline {
    public static func race<T: Sendable>(ms: Int, _ work: @escaping @Sendable () async -> T, fallback: @escaping @Sendable () -> T) async -> T {
        let task = Task { await work() }
        let cancelBox = TaskBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<T, Never>) in
                let once = Once()
                let timer = Task {
                    try? await Task.sleep(nanoseconds: UInt64(max(0, ms)) * 1_000_000)
                    if !Task.isCancelled, once.claim() {
                        task.cancel()
                        c.resume(returning: fallback())
                    }
                }
                cancelBox.setTimer(timer)
                Task {
                    let r = await task.value
                    timer.cancel()
                    if once.claim() { c.resume(returning: r) }
                }
            }
        } onCancel: {
            task.cancel()
            cancelBox.cancelTimer()
        }
    }

    /// Runs throwing async work bounded by `nanoseconds`. Always cancels the losing child task via `defer`
    /// so structured concurrency never waits past the deadline on a wedged operation.
    public static func raceThrowing<T: Sendable>(
        nanoseconds: UInt64,
        timeoutError: @autoclosure @escaping @Sendable () -> Error,
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            defer { group.cancelAll() }
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: max(1, nanoseconds))
                throw timeoutError()
            }
            guard let first = try await group.next() else {
                throw timeoutError()
            }
            return first
        }
    }

    private final class TaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var timer: Task<Void, Never>?
        private var cancelled = false

        func setTimer(_ t: Task<Void, Never>) {
            let shouldCancel: Bool = lock.withLock {
                if cancelled { return true }
                timer = t
                return false
            }
            if shouldCancel { t.cancel() }
        }

        func cancelTimer() {
            let t: Task<Void, Never>? = lock.withLock {
                cancelled = true
                defer { timer = nil }
                return timer
            }
            t?.cancel()
        }
    }

    public final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        public init() {}
        public func claim() -> Bool { lock.withLock { if claimed { return false }; claimed = true; return true } }
    }

    final class Note: @unchecked Sendable {
        private let lock = NSLock()
        private var text: String?
        var value: String? { lock.withLock { text } }
        func set(_ t: String) { lock.withLock { text = t } }
    }
}
