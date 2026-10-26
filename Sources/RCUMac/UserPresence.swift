import CoreGraphics
import Foundation
import RCUCore

/// Tells the person's own mouse and keyboard use apart from ours, so foreground input never fights them: it waits
/// until they pause, and a drag stops as soon as the real cursor leaves the path being drawn.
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

    static func waitUntilIdle(minIdle: Double = minIdle, timeout: Double = maxWait) async -> Bool {
        guard enabled else { return true }
        let deadline = now() + timeout
        repeat {
            if secondsSinceUserInput() >= minIdle { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        } while now() < deadline
        return false
    }

    /// Where the real cursor is now.
    static func cursor() -> CGPoint? { CGEvent(source: nil)?.location }
}
