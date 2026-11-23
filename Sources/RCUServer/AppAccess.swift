import Foundation
import RCUCore

/// What the tools that read an app (`look`, `ask`, a result's picture) may read: never a denied app's window.
public enum AppAccess {
    /// The tool result that refuses `app`, nil when it may be read.
    public static func refusal(_ app: AppRef, safety: SafetyGate) -> ToolResult? {
        guard safety.isDenied(app) else { return nil }
        return .text("error: \(app.name) is on the deny list; drive it through the host's own tools", isError: true)
    }
}

/// A value built on first use, and built once more when it was built without a part that has become available since
/// (an engine made before a model key existed). Calls may arrive in parallel; each sees one complete value.
public final class CompletableCache<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: Value?

    public init() {}

    public func value(isComplete: (Value) -> Bool, canComplete: () -> Bool, make: () -> Value) -> Value {
        lock.withLock {
            if let cached, isComplete(cached) || !canComplete() { return cached }
            let v = make()
            cached = v
            return v
        }
    }
}
