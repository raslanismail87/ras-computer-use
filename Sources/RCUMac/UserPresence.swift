import CoreGraphics
import Foundation
import RCUCore

/// Tells the person's own mouse and keyboard use apart from ours, so foreground input never fights them: it waits
/// until they pause, and a drag stops as soon as the real cursor leaves the intended path.
enum UserPresence {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastOwnPost = 0.0
    static let enabled = ProcessInfo.processInfo.environment["RCU_YIELD"] != "0"
    /// How long a foreground action waits for the person to pause before giving up.
    static let maxWait = Double(ProcessInfo.processInfo.environment["RCU_YIELD_WAIT"] ?? "") ?? 20
    static let minIdle = 1.0

    private static let inputTypes: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseDragged, .rightMouseDown,
                                                    .otherMouseDown, .scrollWheel, .keyDown, .flagsChanged]

    static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    static func noteOwnInput() { lock.withLock { lastOwnPost = now() } }

    nonisolated(unsafe) private static var lastOwnKeyDown = 0.0
    static func noteOwnKeyDown() { lock.withLock { lastOwnKeyDown = now() } }

    nonisolated(unsafe) private static var lastTapHardwarePointer = 0.0
    /// Recorded by `InterruptMonitor`'s passive `.listenOnly` `CGEventTap` when a non-nonce hardware pointer event arrives.
    static func noteTapHardwarePointer() { lock.withLock { lastTapHardwarePointer = now() } }

    /// Whether the passive `CGEventTap` observed genuine hardware pointer activity strictly after `t`.
    static func tapHardwarePointer(since t: Double) -> Bool {
        lock.withLock { lastTapHardwarePointer } > t
    }

    /// Whether a key was pressed at the hardware level after `t` that was not one of ours.
    static func foreignKeyPress(since t: Double) -> Bool {
        let at = now() - CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
        return at > t + 0.02 && at > lock.withLock { lastOwnKeyDown } + 0.05
    }

    /// Seconds since the person last used the mouse or keyboard. Hardware-level events newer than our own last post are
    /// theirs. When the newest event is ours they were idle when we posted (we only post after waiting), so they still are.
    static func secondsSinceUserInput() -> Double {
        let since = inputTypes.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? .infinity
        let own = lock.withLock { lastOwnPost }
        if now() - since > own + 0.15 { return since }
        return .infinity
    }

    /// Waits (bounded) until the person has paused: `idle` when they did, `waited` when they were using the mouse or
    /// keyboard as the wait began. Exits promptly if the task is cancelled or the active operation is revoked.
    static func idleWait(minIdle: Double = minIdle, timeout: Double = maxWait, enabled: Bool = enabled,
                         sinceInput: @Sendable () -> Double = { secondsSinceUserInput() }) async -> (idle: Bool, waited: Bool) {
        guard enabled else { return (true, false) }
        if sinceInput() >= minIdle { return (true, false) }
        let deadline = now() + timeout
        while now() < deadline {
            if Task.isCancelled || OperationContext.current?.signal.isRevoked == true { return (false, true) }
            do {
                try await Task.sleep(nanoseconds: 100_000_000)
            } catch {
                return (false, true)
            }
            if OperationContext.current?.signal.isRevoked == true { return (false, true) }
            if sinceInput() >= minIdle { return (true, true) }
        }
        return (false, true)
    }

    /// Where the real cursor is now.
    static func cursor() -> CGPoint? { CGEvent(source: nil)?.location }
}
