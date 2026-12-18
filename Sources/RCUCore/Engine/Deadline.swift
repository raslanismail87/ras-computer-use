import Foundation

/// A hard upper bound for async work. The work is cancelled when time runs out and the caller returns at once,
/// so a wait that ignores cancellation (a capture stream that never delivers) cannot hold a run past its budget.
public enum Deadline {
    public static func clampedNanoseconds(ms: Int, maxMs: Int = 86_400_000) -> UInt64 {
        let clamped = max(0, min(ms, maxMs))
        let (ns, overflow) = UInt64(clamped).multipliedReportingOverflow(by: 1_000_000)
        return overflow ? .max : ns
    }

    public static func race<T: Sendable>(ms: Int, _ work: @escaping @Sendable () async -> T, fallback: @escaping @Sendable () -> T) async -> T {
        let task = Task { await work() }
        let cancelBox = TaskBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<T, Never>) in
                let once = Once()
                let timer = Task {
                    try? await Task.sleep(nanoseconds: clampedNanoseconds(ms: ms))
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

    /// Runs throwing async work with a hard upper bound of `nanoseconds`. Unlike `withThrowingTaskGroup`, returns
    /// immediately on deadline expiry OR task cancellation (including before continuation installation) even if `work`
    /// ignores cooperative cancellation, cancelling the task and invoking optional `onTimeout` at most once (R2-34, R3-24).
    public static func raceThrowing<T: Sendable>(
        nanoseconds: UInt64,
        timeoutError: @autoclosure @escaping @Sendable () -> Error,
        onTimeout: (@Sendable () -> Void)? = nil,
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        if Task.isCancelled {
            onTimeout?()
            throw CancellationError()
        }
        let task = Task { try await work() }
        let state = RaceState<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
                let timer = Task {
                    try? await Task.sleep(nanoseconds: max(1, nanoseconds))
                    if !Task.isCancelled, state.resolve(.failure(timeoutError())) {
                        task.cancel()
                        onTimeout?()
                    }
                }
                state.install(c, timer: timer)
                Task {
                    let result = await task.result
                    state.resolve(result)
                }
            }
        } onCancel: {
            task.cancel()
            if state.resolve(.failure(CancellationError())) {
                onTimeout?()
            }
        }
    }

    private final class RaceState<T: Sendable>: @unchecked Sendable {
        private enum Phase {
            case pending
            case waiting(CheckedContinuation<T, Error>)
            case resolved(Result<T, Error>)
        }
        private let lock = NSLock()
        private var phase: Phase = .pending
        private var timer: Task<Void, Never>?

        func install(_ continuation: CheckedContinuation<T, Error>, timer newTimer: Task<Void, Never>) {
            let immediate: Result<T, Error>? = lock.withLock {
                switch phase {
                case .pending:
                    phase = .waiting(continuation)
                    timer = newTimer
                    return nil
                case .resolved(let result):
                    return result
                case .waiting:
                    return nil
                }
            }
            if let immediate {
                newTimer.cancel()
                continuation.resume(with: immediate)
            }
        }

        @discardableResult
        func resolve(_ result: Result<T, Error>) -> Bool {
            let (won, cont, oldTimer): (Bool, CheckedContinuation<T, Error>?, Task<Void, Never>?) = lock.withLock {
                switch phase {
                case .pending:
                    phase = .resolved(result)
                    let t = timer
                    timer = nil
                    return (true, nil, t)
                case .waiting(let c):
                    phase = .resolved(result)
                    let t = timer
                    timer = nil
                    return (true, c, t)
                case .resolved:
                    return (false, nil, nil)
                }
            }
            oldTimer?.cancel()
            cont?.resume(with: result)
            return won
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
