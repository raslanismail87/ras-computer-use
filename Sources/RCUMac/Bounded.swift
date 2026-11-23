import Foundation
import RCUCore

/// Runs `work` and gives up after `ms`. The system's capture service can stop answering in the middle of a request
/// (its completion is then never called); a step must fail or go on without pixels, never hang on it. Work that never
/// returns stays suspended; its result is ignored.
func bounded<T: Sendable>(ms: Int, _ what: String, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    let once = FirstOnly()
    return try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
        Task {
            do {
                let value = try await work()
                if once.take() { c.resume(returning: value) }
            } catch {
                if once.take() { c.resume(throwing: error) }
            }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(max(1, ms)) * 1_000_000)
            if once.take() { c.resume(throwing: DesktopError.timeout("\(what) did not answer within \(ms) ms")) }
        }
    }
}

/// Lets exactly one of several finishers through.
final class FirstOnly: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    func take() -> Bool { lock.withLock { if taken { return false }; taken = true; return true } }
}
