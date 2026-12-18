import Foundation

/// User-defined deterministic invariant watched over time with zero continuous inference (master plan §8.5).
/// Always carries an explicit scope (`app`), explicit expiration (`expiresAt`), and **no autonomous mutation authority**.
public struct InvariantSpec: Equatable, Sendable {
    public var id: String
    public var name: String
    public var app: AppIncarnation
    public var condition: Condition
    public var expiresAt: Date
    /// Optional suggested remediation PlanDSL. Never executed automatically; requires explicit one-use approval.
    public var suggestedFixDSL: String?

    public init(id: String = UUID().uuidString, name: String, app: AppIncarnation,
                condition: Condition, expiresAt: Date, suggestedFixDSL: String? = nil) {
        self.id = id
        self.name = name
        self.app = app
        self.condition = condition
        self.expiresAt = expiresAt
        self.suggestedFixDSL = suggestedFixDSL
    }

    public func isExpired(at now: Date = Date()) -> Bool { now >= expiresAt }
}

/// Evaluation alert produced by `InvariantWatcher`.
public struct InvariantAlert: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case satisfied
        case violated
        case unreadable(String)
        case expired
    }

    public var invariantId: String
    public var name: String
    public var status: Status
    public var observedAt: Date
    public var suggestedFixDSL: String?
    /// One-use token required to release `suggestedFixDSL` for explicit execution (nil when not violated or no fix).
    public var approvalToken: String?
}

public enum InvariantError: Error, Equatable, Sendable, CustomStringConvertible {
    case nonDeterministicCondition
    case alreadyExpired

    public var description: String {
        switch self {
        case .nonDeterministicCondition:
            return "continuous invariants require deterministic conditions (zero continuous inference)"
        case .alreadyExpired:
            return "invariant expiration timestamp must be in the future"
        }
    }
}

/// Evaluates deterministic user invariants without invoking any model or performing any autonomous UI mutation.
public final class InvariantWatcher: @unchecked Sendable {
    private struct PendingApproval {
        var invariantId: String
        var registrationGen: UInt64
        var appPid: Int32
        var appBundleId: String?
        var expiresAt: Date
        var dsl: String
        var consumed: Bool
    }

    private struct RegisteredSpec {
        var spec: InvariantSpec
        var generation: UInt64
    }

    private let lock = NSLock()
    private var specs: [String: RegisteredSpec] = [:]
    private var approvals: [String: PendingApproval] = [:]
    private var nextRegistrationGen: UInt64 = 0
    private var nonce: UInt64 = 0

    public init() {}

    public func register(_ spec: InvariantSpec, now: Date = Date()) throws {
        guard spec.condition.isDeterministic else { throw InvariantError.nonDeterministicCondition }
        guard !spec.isExpired(at: now) else { throw InvariantError.alreadyExpired }
        lock.withLock {
            nextRegistrationGen &+= 1
            specs[spec.id] = RegisteredSpec(spec: spec, generation: nextRegistrationGen)
            invalidateApprovalsLocked(forInvariantId: spec.id)
        }
    }

    private func invalidateApprovalsLocked(forInvariantId id: String) {
        approvals = approvals.filter { $0.value.invariantId != id }
    }

    public func unregister(id: String) {
        lock.withLock {
            _ = specs.removeValue(forKey: id)
            invalidateApprovalsLocked(forInvariantId: id)
        }
    }

    public func activeSpecs(at now: Date = Date()) -> [InvariantSpec] {
        lock.withLock {
            let expired = specs.values.filter { $0.spec.isExpired(at: now) }.map(\.spec.id)
            for id in expired {
                specs.removeValue(forKey: id)
                invalidateApprovalsLocked(forInvariantId: id)
            }
            return specs.values.map(\.spec).sorted { $0.name < $1.name }
        }
    }

    /// Evaluates one invariant deterministically via `WaitHub.evaluateVerdict` (zero inference, zero mutation).
    /// Rechecks expiration after suspension using `clock` (or live `Date()` when neither `now` nor `clock` is supplied — R3-27).
    public func evaluateOnce(id: String, app: AppRef, waits: WaitHub, now: Date? = nil,
                             clock: (@Sendable () -> Date)? = nil) async -> InvariantAlert? {
        let currentTime: () -> Date = clock ?? (now.map { fixed in { fixed } } ?? { Date() })
        let startNow = currentTime()
        let reg: RegisteredSpec? = lock.withLock { specs[id] }
        guard let reg else { return nil }
        let spec = reg.spec
        guard spec.app.pid == app.pid, spec.app.bundleId == app.bundleId else { return nil }
        if spec.isExpired(at: startNow) {
            unregister(id: id)
            return InvariantAlert(invariantId: spec.id, name: spec.name, status: .expired,
                                  observedAt: startNow, suggestedFixDSL: nil, approvalToken: nil)
        }

        let verdict = await waits.evaluateVerdict(spec.condition, app: app)
        let afterNow = currentTime()
        switch verdict {
        case .true:
            lock.withLock {
                if specs[id]?.generation == reg.generation {
                    invalidateApprovalsLocked(forInvariantId: spec.id)
                }
            }
            return InvariantAlert(invariantId: spec.id, name: spec.name, status: .satisfied,
                                  observedAt: afterNow, suggestedFixDSL: nil, approvalToken: nil)
        case .unknown(let why):
            return InvariantAlert(invariantId: spec.id, name: spec.name, status: .unreadable(why),
                                  observedAt: afterNow, suggestedFixDSL: nil, approvalToken: nil)
        case .false:
            let token: String? = spec.suggestedFixDSL.flatMap { dsl in
                lock.withLock {
                    // Recheck registration generation and post-await expiry so an unregistered, replaced, or
                    // expired invariant cannot publish a stale approval token (R2-39, R3-27).
                    guard let current = specs[id],
                          current.generation == reg.generation,
                          !current.spec.isExpired(at: afterNow),
                          current.spec.app.pid == app.pid,
                          current.spec.app.bundleId == app.bundleId else { return nil }
                    invalidateApprovalsLocked(forInvariantId: spec.id)
                    nonce &+= 1
                    let tok = "inv_" + ProcedureEligibility.sha256Hex("\(UUID().uuidString)|\(nonce)|\(spec.id)")
                    approvals[tok] = PendingApproval(invariantId: spec.id, registrationGen: reg.generation,
                                                     appPid: app.pid, appBundleId: app.bundleId,
                                                     expiresAt: current.spec.expiresAt, dsl: dsl, consumed: false)
                    return tok
                }
            }
            guard token != nil || spec.suggestedFixDSL == nil else { return nil }
            return InvariantAlert(invariantId: spec.id, name: spec.name, status: .violated,
                                  observedAt: afterNow, suggestedFixDSL: spec.suggestedFixDSL, approvalToken: token)
        }
    }

    public func evaluateAll(app: AppRef, waits: WaitHub, now: Date? = nil,
                            clock: (@Sendable () -> Date)? = nil) async -> [InvariantAlert] {
        let ids = lock.withLock {
            specs.values.filter { $0.spec.app.pid == app.pid && $0.spec.app.bundleId == app.bundleId }.map(\.spec.id)
        }
        var out: [InvariantAlert] = []
        for id in ids {
            if let alert = await evaluateOnce(id: id, app: app, waits: waits, now: now, clock: clock) {
                out.append(alert)
            }
        }
        return out
    }

    /// Consumes a one-use approval token emitted on a violation alert, requiring a matching registration generation,
    /// expiry, and bound app incarnation before returning the suggested `PlanDSL` (R2-39, R3-27).
    public func consumeApproval(token: String, invariantId: String, app: AppRef, now: Date = Date()) -> String? {
        lock.withLock {
            guard var entry = approvals[token], !entry.consumed, entry.invariantId == invariantId else { return nil }
            guard let current = specs[invariantId], current.generation == entry.registrationGen else {
                approvals.removeValue(forKey: token)
                return nil
            }
            guard now < entry.expiresAt, !current.spec.isExpired(at: now) else {
                approvals.removeValue(forKey: token)
                return nil
            }
            guard app.pid == entry.appPid && app.bundleId == entry.appBundleId else {
                return nil
            }
            entry.consumed = true
            approvals[token] = entry
            return entry.dsl
        }
    }
}
