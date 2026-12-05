import Dispatch
import Foundation
import RCUCore
import RCUServer

/// What the process does when it is asked to stop. SIGINT and SIGTERM revoke every running operation: nothing of it may
/// act any more, input in progress ends with its key and button releases, and the process exits once the operations
/// have returned (or `quiesceMs` passed). A second signal ends the process at once.
enum Lifecycle {
    /// How long a stopping process waits for its operations to end.
    static let quiesceMs = 3_000

    private static let lock = NSLock()
    nonisolated(unsafe) private static var sources: [DispatchSourceSignal] = []
    nonisolated(unsafe) private static var stopping = false
    /// A command-line run reports where it stopped and exits by itself; the server has to be ended.
    nonisolated(unsafe) private static var exitsByItself = false

    static func install() {
        lock.withLock {
            guard sources.isEmpty else { return }
            // A host that went away has closed the pipe: a write to it fails instead of killing the process mid-input.
            signal(SIGPIPE, SIG_IGN)
            for number in [SIGINT, SIGTERM] {
                // The default action would end the process at once; the dispatch source receives the signal instead.
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInitiated))
                source.setEventHandler { stop(signal: number) }
                source.resume()
                sources.append(source)
            }
        }
    }

    /// Revokes every running operation, waits (bounded) until they have ended, settles any background-focused apps,
    /// and cleans up any RCU-owned assistive attributes (VoiceOver-safe).
    /// False when input was still going out after `timeoutMs`.
    static func quiesce(reason: String, timeoutMs: Int = quiesceMs) async -> Bool {
        let quiet = await OperationRegistry.shared.stop(reason: reason, timeoutMs: timeoutMs)
        await desktop.settleAll()
        await desktop.cleanupAssistiveClients()
        return quiet
    }

    private static func stop(signal number: Int32) {
        let first: Bool = lock.withLock {
            defer { stopping = true }
            return !stopping
        }
        guard first else { exit(128 + number) }
        let name = number == SIGINT ? "SIGINT" : "SIGTERM"
        Task {
            let quiet = await quiesce(reason: "the process was asked to stop (\(name))")
            if !quiet { diagnosticLine("rcu: input had not stopped \(quiesceMs) ms after \(name)") }
            if lock.withLock({ exitsByItself }), OperationRegistry.shared.count == 0 { return }
            exit(128 + number)
        }
    }

    /// Runs command-line work as one registered operation, so a signal revokes it and the run ends with its result.
    static func operation<T: Sendable>(_ work: @Sendable () async throws -> T) async rethrows -> T {
        install()
        lock.withLock { exitsByItself = true }
        let context = OperationContext()
        defer { context.signal.revoke("finished") }
        do {
            let result = try await OperationRegistry.shared.track(context) {
                try await OperationContext.$current.withValue(context) { try await work() }
            }
            await desktop.cleanupAssistiveClients()
            return result
        } catch {
            await desktop.cleanupAssistiveClients()
            throw error
        }
    }
}
