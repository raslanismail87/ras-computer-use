import Foundation

/// Governs whether an operation may interrupt the user's active focus, cursor, Space, or pasteboard.
public enum AttentionPolicy: String, Codable, Sendable, Equatable, CaseIterable {
    /// Never activate another app, switch Spaces, move the physical cursor, or modify the pasteboard.
    /// Any action that cannot complete via accessibility or window-addressed background delivery fails cleanly.
    case strictBackground = "strict_background"
    /// Prefer background delivery; allow foreground fallback when background cannot apply (default).
    case backgroundFirst = "background_first"
    /// Activate the target app and deliver foreground input directly.
    case foreground

    public static let environmentVariable = "RCU_ATTENTION"

    public static func parse(_ raw: String) -> AttentionPolicy? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "strict", "strict_background", "strict-background", "background_only", "background-only":
            return .strictBackground
        case "background", "background_first", "background-first", "auto":
            return .backgroundFirst
        case "foreground", "fg":
            return .foreground
        default:
            return nil
        }
    }

    public static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> AttentionPolicy {
        guard let raw = environment[environmentVariable], let parsed = parse(raw) else { return .backgroundFirst }
        return parsed
    }

    /// Combines two policies, keeping the stricter one (`strictBackground` > `backgroundFirst` > `foreground`).
    public func mostRestrictive(with other: AttentionPolicy) -> AttentionPolicy {
        switch (self, other) {
        case (.strictBackground, _), (_, .strictBackground): return .strictBackground
        case (.backgroundFirst, _), (_, .backgroundFirst): return .backgroundFirst
        case (.foreground, .foreground): return .foreground
        }
    }
}

/// Logical-transaction ceilings for user-visible side effects (`nil` = unlimited, `0` = forbidden).
public struct AttentionBudget: Codable, Sendable, Equatable, Hashable {
    public var foregroundActivations: Int?
    public var physicalCursorMoves: Int?
    public var spaceSwitches: Int?
    public var pasteboardChanges: Int?

    public init(foregroundActivations: Int? = nil, physicalCursorMoves: Int? = nil,
                spaceSwitches: Int? = nil, pasteboardChanges: Int? = nil) {
        self.foregroundActivations = foregroundActivations.map { max(0, $0) }
        self.physicalCursorMoves = physicalCursorMoves.map { max(0, $0) }
        self.spaceSwitches = spaceSwitches.map { max(0, $0) }
        self.pasteboardChanges = pasteboardChanges.map { max(0, $0) }
    }

    public static let unlimited = AttentionBudget()
    public static let zero = AttentionBudget(foregroundActivations: 0, physicalCursorMoves: 0,
                                             spaceSwitches: 0, pasteboardChanges: 0)

    public func mostRestrictive(with other: AttentionBudget) -> AttentionBudget {
        func tighten(_ a: Int?, _ b: Int?) -> Int? {
            switch (a, b) {
            case (let x?, let y?): return min(x, y)
            case (let x?, nil): return x
            case (nil, let y?): return y
            case (nil, nil): return nil
            }
        }
        return AttentionBudget(
            foregroundActivations: tighten(foregroundActivations, other.foregroundActivations),
            physicalCursorMoves: tighten(physicalCursorMoves, other.physicalCursorMoves),
            spaceSwitches: tighten(spaceSwitches, other.spaceSwitches),
            pasteboardChanges: tighten(pasteboardChanges, other.pasteboardChanges)
        )
    }
}

public enum AttentionResource: String, Codable, Sendable, Equatable, CaseIterable {
    case foregroundActivation = "foreground_activation"
    case physicalCursorMove = "physical_cursor_move"
    case spaceSwitch = "space_switch"
    case pasteboardChange = "pasteboard_change"
}

public struct AttentionUsage: Codable, Sendable, Equatable {
    public var foregroundActivations: Int = 0
    public var physicalCursorMoves: Int = 0
    public var spaceSwitches: Int = 0
    public var pasteboardChanges: Int = 0

    public init(foregroundActivations: Int = 0, physicalCursorMoves: Int = 0,
                spaceSwitches: Int = 0, pasteboardChanges: Int = 0) {
        self.foregroundActivations = foregroundActivations
        self.physicalCursorMoves = physicalCursorMoves
        self.spaceSwitches = spaceSwitches
        self.pasteboardChanges = pasteboardChanges
    }
}

/// Thread-safe enforcement gate checked at every native side effect that can steal the user's attention.
/// Guaranteed cleanup (releasing held keys/buttons, restoring a loaned pasteboard, settling background focus)
/// intentionally bypasses this gate so cleanup always finishes even after exhaustion or revocation.
public final class AttentionGate: @unchecked Sendable {
    public let policy: AttentionPolicy
    public let budget: AttentionBudget
    private let parent: AttentionGate?
    private let lock = NSLock()
    private var _usage = AttentionUsage()

    @TaskLocal public static var current: AttentionGate?

    public init(policy: AttentionPolicy = AttentionPolicy.fromEnvironment(),
                budget: AttentionBudget? = nil,
                parent: AttentionGate? = nil) {
        let effectivePolicy = parent.map { $0.policy.mostRestrictive(with: policy) } ?? policy
        self.policy = effectivePolicy
        let base: AttentionBudget = (effectivePolicy == .strictBackground) ? .zero : .unlimited
        let localBudget = budget.map { base.mostRestrictive(with: $0) } ?? base
        self.budget = parent.map { $0.budget.mostRestrictive(with: localBudget) } ?? localBudget
        self.parent = parent
    }

    public var usage: AttentionUsage { lock.withLock { _usage } }

    /// The gate governing the current async task (explicit task-local, else `OperationContext.current?.attention`).
    public static var active: AttentionGate? {
        current ?? OperationContext.current?.attention
    }

    /// True when `count` logical transactions of `resource` can be consumed right now without exceeding the active gate's policy or budget.
    /// Does not increment counters.
    public func allows(_ resource: AttentionResource, count amount: Int = 1) -> Bool {
        let needed = max(0, amount)
        guard needed > 0 else { return true }
        let localAllowed: Bool = lock.withLock {
            if policy == .strictBackground { return false }
            guard let limit = limit(for: resource) else { return true }
            return count(for: resource) + needed <= limit
        }
        guard localAllowed else { return false }
        return parent?.allows(resource, count: needed) ?? true
    }

    /// Atomically checks and consumes `amount` logical transactions of `resource` across this gate and any parent ledger,
    /// throwing `DesktopError.refused` on denial without leaking child consumption if a parent rejects.
    public func consume(_ resource: AttentionResource, count amount: Int = 1, reason: String) throws {
        let needed = max(0, amount)
        guard needed > 0 else { return }
        let denied: String? = lock.withLock {
            if policy == .strictBackground {
                return "attention policy strict_background forbids \(resource.rawValue) (\(reason))"
            }
            if let limit = limit(for: resource), count(for: resource) + needed > limit {
                return "attention budget exhausted for \(resource.rawValue) (need \(needed), limit \(limit); \(reason))"
            }
            increment(resource, by: needed)
            return nil
        }
        if let denied {
            throw DesktopError.refused(denied)
        }
        if let parent {
            do {
                try parent.consume(resource, count: needed, reason: reason)
            } catch {
                lock.withLock { decrement(resource, by: needed) }
                throw error
            }
        }
    }

    /// Convenience boundary check for native call sites. No-op when no `AttentionGate` is active on the current task.
    public static func require(_ resource: AttentionResource, count amount: Int = 1, reason: String) throws {
        try active?.consume(resource, count: amount, reason: reason)
    }

    /// Non-throwing check for best-effort native helpers that cannot throw (e.g. `Background.setFrontProcess`).
    public static func allowsActive(_ resource: AttentionResource) -> Bool {
        active?.allows(resource) ?? true
    }

    /// Returns a gate scoped to `policy` and `budget`, strictly inheriting any tighter parent ceiling.
    public static func scoped(policy: AttentionPolicy?, budget: AttentionBudget?,
                              parent: AttentionGate? = active) -> AttentionGate {
        let requestedPolicy = policy ?? parent?.policy ?? AttentionPolicy.fromEnvironment()
        let effectivePolicy = parent.map { $0.policy.mostRestrictive(with: requestedPolicy) } ?? requestedPolicy
        let requestedBudget = budget ?? .unlimited
        let effectiveBudget = parent.map { $0.budget.mostRestrictive(with: requestedBudget) } ?? requestedBudget
        return AttentionGate(policy: effectivePolicy, budget: effectiveBudget, parent: parent)
    }

    private func limit(for resource: AttentionResource) -> Int? {
        switch resource {
        case .foregroundActivation: return budget.foregroundActivations
        case .physicalCursorMove: return budget.physicalCursorMoves
        case .spaceSwitch: return budget.spaceSwitches
        case .pasteboardChange: return budget.pasteboardChanges
        }
    }

    private func count(for resource: AttentionResource) -> Int {
        switch resource {
        case .foregroundActivation: return _usage.foregroundActivations
        case .physicalCursorMove: return _usage.physicalCursorMoves
        case .spaceSwitch: return _usage.spaceSwitches
        case .pasteboardChange: return _usage.pasteboardChanges
        }
    }

    private func increment(_ resource: AttentionResource, by amount: Int = 1) {
        switch resource {
        case .foregroundActivation: _usage.foregroundActivations += amount
        case .physicalCursorMove: _usage.physicalCursorMoves += amount
        case .spaceSwitch: _usage.spaceSwitches += amount
        case .pasteboardChange: _usage.pasteboardChanges += amount
        }
    }

    private func decrement(_ resource: AttentionResource, by amount: Int = 1) {
        switch resource {
        case .foregroundActivation: _usage.foregroundActivations = max(0, _usage.foregroundActivations - amount)
        case .physicalCursorMove: _usage.physicalCursorMoves = max(0, _usage.physicalCursorMoves - amount)
        case .spaceSwitch: _usage.spaceSwitches = max(0, _usage.spaceSwitches - amount)
        case .pasteboardChange: _usage.pasteboardChanges = max(0, _usage.pasteboardChanges - amount)
        }
    }
}
