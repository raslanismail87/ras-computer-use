import Foundation
import RCUCore

/// Runs `work` and gives up after `ms`. The system's capture service can stop answering in the middle of a request
/// (its completion is then never called); a step must fail or go on without pixels, never hang on it. Work that never
/// returns stays detached; its timer is always cancelled once `work` settles or the caller is cancelled.
func bounded<T: Sendable>(ms: Int, _ what: String, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    try await boundedImpl(ms: ms, what, cancelWorkOnTimeout: true, orRelease: { _ in }, work)
}

/// `bounded`, for work that starts something that runs on (a capture stream): a value the work produces after the
/// bound has passed is handed to `release`, since nobody else will ever stop it.
func bounded<T: Sendable>(
    ms: Int,
    _ what: String,
    orRelease release: @escaping @Sendable (T) async -> Void,
    _ work: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await boundedImpl(ms: ms, what, cancelWorkOnTimeout: false, orRelease: release, work)
}

private func boundedImpl<T: Sendable>(
    ms: Int,
    _ what: String,
    cancelWorkOnTimeout: Bool,
    orRelease release: @escaping @Sendable (T) async -> Void,
    _ work: @escaping @Sendable () async throws -> T
) async throws -> T {
    let once = FirstOnly()
    let tasks = BoundedTasks()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
            let timer = Task {
                do {
                    try await Task.sleep(nanoseconds: UInt64(max(1, ms)) * 1_000_000)
                } catch {
                    return
                }
                if once.take() {
                    if cancelWorkOnTimeout { tasks.cancelWork() }
                    c.resume(throwing: DesktopError.timeout("\(what) did not answer within \(ms) ms"))
                }
            }
            let worker = Task {
                do {
                    let value = try await work()
                    timer.cancel()
                    if once.take() {
                        c.resume(returning: value)
                    } else {
                        await release(value)
                    }
                } catch {
                    timer.cancel()
                    if once.take() { c.resume(throwing: error) }
                }
            }
            tasks.register(worker: worker, timer: timer, onEarlyCancel: {
                if once.take() { c.resume(throwing: CancellationError()) }
            })
        }
    } onCancel: {
        tasks.cancelAll(cancelWork: cancelWorkOnTimeout)
    }
}

/// Lets exactly one of several finishers through.
final class FirstOnly: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    func take() -> Bool { lock.withLock { if taken { return false }; taken = true; return true } }
}

private final class BoundedTasks: @unchecked Sendable {
    private let lock = NSLock()
    private var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var onCancel: (@Sendable () -> Void)?
    private var cancelled = false

    func register(worker: Task<Void, Never>, timer: Task<Void, Never>, onEarlyCancel: @escaping @Sendable () -> Void) {
        let alreadyCancelled: Bool = lock.withLock {
            self.worker = worker
            self.timer = timer
            self.onCancel = onEarlyCancel
            return cancelled
        }
        if alreadyCancelled {
            worker.cancel()
            timer.cancel()
            onEarlyCancel()
        }
    }

    func cancelWork() {
        let w = lock.withLock { worker }
        w?.cancel()
    }

    func cancelAll(cancelWork: Bool) {
        let (w, t, cb): (Task<Void, Never>?, Task<Void, Never>?, (@Sendable () -> Void)?) = lock.withLock {
            cancelled = true
            defer { onCancel = nil }
            return (worker, timer, onCancel)
        }
        if cancelWork { w?.cancel() }
        t?.cancel()
        cb?()
    }
}
