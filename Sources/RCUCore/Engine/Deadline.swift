import Foundation

/// A hard upper bound for async work. The work is cancelled when time runs out and the caller returns at once,
/// so a wait that ignores cancellation (a capture stream that never delivers) cannot hold a run past its budget.
enum Deadline {
    static func race<T: Sendable>(ms: Int, _ work: @escaping @Sendable () async -> T, fallback: @escaping @Sendable () -> T) async -> T {
        let task = Task { await work() }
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
                Task {
                    let r = await task.value
                    timer.cancel()
                    if once.claim() { c.resume(returning: r) }
                }
            }
        } onCancel: { task.cancel() }
    }

    final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool { lock.withLock { if claimed { return false }; claimed = true; return true } }
    }

    final class Note: @unchecked Sendable {
        private let lock = NSLock()
        private var text: String?
        var value: String? { lock.withLock { text } }
        func set(_ t: String) { lock.withLock { text = t } }
    }
}
