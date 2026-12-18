import Foundation

/// Why a running operation released the desktop and suspended into a `ResidualGoal`.
public enum SuspensionReason: String, Equatable, Hashable, Codable, Sendable, CaseIterable {
    case paused
    case needsAttention = "needs_attention"
    case needsConfirmation = "needs_confirmation"
    case savePanel = "save_panel"
    case twoFactor = "two_factor"
    case captcha
    case humanChoice = "human_choice"
}

/// One goal-level or step-level obligation tracked across suspend/resume boundaries.
public struct ResidualObligation: Equatable, Hashable, Codable, Sendable {
    public var id: String
    public var description: String
    public var instructionId: IRInstructionID?
    public var condition: Condition?
    public var verified: Bool
    public var proofId: String?

    public init(id: String, description: String, instructionId: IRInstructionID? = nil,
                condition: Condition? = nil, verified: Bool = false, proofId: String? = nil) {
        self.id = id
        self.description = description
        self.instructionId = instructionId
        self.condition = condition
        self.verified = verified
        self.proofId = proofId
    }
}

/// Snapshot of a suspended task capturing verified vs. unresolved work so resuming never replays already-verified edits.
public struct ResidualGoal: Equatable, Sendable {
    public var jobId: String
    public var app: AppIncarnation
    public var goal: String
    public var reason: SuspensionReason
    public var detail: String
    public var originalPlan: IRProgram
    /// Instructions whose effects were independently verified before suspension (never replayed on resume).
    public var verifiedInstructionIds: Set<IRInstructionID>
    /// Instructions left with `.uncertain` receipt (must be reconciled by the caller/verifier, never blindly replayed).
    public var uncertainInstructionIds: Set<IRInstructionID>
    public var obligations: [ResidualObligation]
    public var baselineGraphGen: UInt64
    public var suspendedAt: Date

    public init(jobId: String, app: AppIncarnation, goal: String, reason: SuspensionReason, detail: String,
                originalPlan: IRProgram, verifiedInstructionIds: Set<IRInstructionID> = [],
                uncertainInstructionIds: Set<IRInstructionID> = [], obligations: [ResidualObligation] = [],
                baselineGraphGen: UInt64 = 0, suspendedAt: Date = Date()) {
        self.jobId = jobId
        self.app = app
        self.goal = goal
        self.reason = reason
        self.detail = detail
        self.originalPlan = originalPlan
        self.verifiedInstructionIds = verifiedInstructionIds
        self.uncertainInstructionIds = uncertainInstructionIds
        self.obligations = obligations
        self.baselineGraphGen = baselineGraphGen
        self.suspendedAt = suspendedAt
    }

    public var unresolvedObligations: [ResidualObligation] {
        obligations.filter { !$0.verified }
    }

    public var verifiedObligations: [ResidualObligation] {
        obligations.filter(\.verified)
    }

    /// Instructions that have neither been verified nor left with an uncertain receipt, filtered recursively across
    /// compound `.ensure` and `.branch` bodies so unfinished compounds never retain already-executed child edits.
    public var remainingInstructions: [IRInstruction] {
        filterRemaining(originalPlan.instructions)
    }

    private func filterRemaining(_ list: [IRInstruction]) -> [IRInstruction] {
        var out: [IRInstruction] = []
        for var ins in list {
            if verifiedInstructionIds.contains(ins.id) || uncertainInstructionIds.contains(ins.id) {
                continue
            }
            switch ins.node {
            case .ensure(let cond, let body):
                let kept = filterRemaining(body)
                if kept.isEmpty && !body.isEmpty { continue }
                ins.node = .ensure(condition: cond, body: kept)
                out.append(ins)
            case .branch(let cond, let body):
                let kept = filterRemaining(body)
                if kept.isEmpty && !body.isEmpty { continue }
                ins.node = .branch(condition: cond, body: kept)
                out.append(ins)
            default:
                out.append(ins)
            }
        }
        return out
    }

    public var hasUncertainEdits: Bool { !uncertainInstructionIds.isEmpty }
    public var isFullySatisfied: Bool { unresolvedObligations.isEmpty && remainingInstructions.isEmpty && !hasUncertainEdits }
}

/// Single-use, expiring capability token bound to one `(jobId, ownerClientId, ownerSessionId)`.
public struct ResumeCapability: Equatable, Hashable, Codable, Sendable {
    public var token: String
    public var jobId: String
    public var ownerClientId: String
    public var ownerSessionId: String
    public var issuedAt: Date
    public var expiresAt: Date
    public var generation: UInt64

    public init(token: String, jobId: String, ownerClientId: String, ownerSessionId: String,
                issuedAt: Date, expiresAt: Date, generation: UInt64 = 1) {
        self.token = token
        self.jobId = jobId
        self.ownerClientId = ownerClientId
        self.ownerSessionId = ownerSessionId
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.generation = generation
    }
}

public enum ResumeError: Error, Equatable, Sendable, CustomStringConvertible {
    case unknownToken
    case alreadyConsumed
    case expired
    case unauthorizedClient(expected: String, got: String)
    case wrongJob(expected: String, got: String)

    public var description: String {
        switch self {
        case .unknownToken: return "unknown resume token"
        case .alreadyConsumed: return "resume token has already been used (one-use capability)"
        case .expired: return "resume token has expired; inspect the app and start a fresh run"
        case .unauthorizedClient(let e, let g): return "resume token belongs to '\(e)', not '\(g)'"
        case .wrongJob(let e, let g): return "resume token is bound to job '\(e)', not '\(g)'"
        }
    }
}

/// Thread-safe store managing suspended `ResidualGoal`s and their one-use `ResumeCapability` tokens.
public final class ResumeStore: @unchecked Sendable {
    private struct Entry {
        var goal: ResidualGoal
        var capability: ResumeCapability
        var consumed: Bool
    }

    private let lock = NSLock()
    private var byToken: [String: Entry] = [:]
    private var activeTokenByJob: [String: String] = [:]
    /// Strictly monotonic per-job generation counter (never reset on re-suspension so old transfers cannot match — R2-38).
    private var generationByJob: [String: UInt64] = [:]
    private var nonce: UInt64 = 0

    public init() {}

    /// Stores a suspended `ResidualGoal` (revoking any previous active token for the same `jobId`)
    /// and returns a fresh one-use `ResumeCapability` with a strictly incremented generation.
    @discardableResult
    public func suspend(goal: ResidualGoal, ownerClientId: String, ownerSessionId: String,
                        ttlSeconds: TimeInterval = 1_800, now: Date = Date()) -> ResumeCapability {
        lock.withLock {
            if let old = activeTokenByJob[goal.jobId], var prev = byToken[old] {
                prev.consumed = true
                byToken[old] = prev
            }
            let nextGen = (generationByJob[goal.jobId] ?? 0) &+ 1
            generationByJob[goal.jobId] = nextGen
            let cap = mintCapabilityLocked(jobId: goal.jobId, clientId: ownerClientId,
                                           sessionId: ownerSessionId, ttlSeconds: ttlSeconds,
                                           generation: nextGen, now: now)
            byToken[cap.token] = Entry(goal: goal, capability: cap, consumed: false)
            activeTokenByJob[goal.jobId] = cap.token
            return cap
        }
    }

    /// Consumes a one-use resume token after verifying job ID, owner binding, expiration, and single-use status.
    /// The caller must still run a fresh observation and create a new `OperationContext` (no `unrevoke()`).
    public func consume(token: String, jobId: String, clientId: String, sessionId: String,
                        now: Date = Date()) -> Result<ResidualGoal, ResumeError> {
        lock.withLock {
            guard var entry = byToken[token] else { return .failure(.unknownToken) }
            if entry.consumed { return .failure(.alreadyConsumed) }
            if now >= entry.capability.expiresAt {
                entry.consumed = true
                byToken[token] = entry
                if activeTokenByJob[entry.capability.jobId] == token {
                    activeTokenByJob.removeValue(forKey: entry.capability.jobId)
                }
                return .failure(.expired)
            }
            if entry.capability.jobId != jobId {
                return .failure(.wrongJob(expected: entry.capability.jobId, got: jobId))
            }
            if entry.capability.ownerClientId != clientId || entry.capability.ownerSessionId != sessionId {
                return .failure(.unauthorizedClient(
                    expected: "\(entry.capability.ownerClientId)/\(entry.capability.ownerSessionId)",
                    got: "\(clientId)/\(sessionId)"
                ))
            }
            entry.consumed = true
            byToken[token] = entry
            if activeTokenByJob[jobId] == token {
                activeTokenByJob.removeValue(forKey: jobId)
            }
            return .success(entry.goal)
        }
    }

    /// Returns the currently suspended `ResidualGoal` for `jobId` without consuming its token.
    public func peek(jobId: String) -> ResidualGoal? {
        lock.withLock {
            guard let tok = activeTokenByJob[jobId], let entry = byToken[tok], !entry.consumed else { return nil }
            return entry.goal
        }
    }

    /// Invalidates any active resume token for `jobId`.
    public func revoke(jobId: String) {
        lock.withLock {
            guard let tok = activeTokenByJob.removeValue(forKey: jobId), var entry = byToken[tok] else { return }
            entry.consumed = true
            byToken[tok] = entry
        }
    }

    /// Returns the active capability's monotonic ownership generation for `jobId`, if suspended.
    public func activeGeneration(forJobId jobId: String) -> UInt64? {
        lock.withLock {
            guard let tok = activeTokenByJob[jobId], let entry = byToken[tok], !entry.consumed else { return nil }
            return entry.capability.generation
        }
    }

    /// Atomically transfers ownership of an active suspended job using compare-and-swap on the expected owner and
    /// optional generation, invalidating the prior token and minting a fresh incremented-generation token.
    public func reassignOwner(jobId: String,
                              expectedClientId: String? = nil,
                              expectedSessionId: String? = nil,
                              expectedGeneration: UInt64? = nil,
                              toClientId: String, toSessionId: String,
                              ttlSeconds: TimeInterval = 1_800, now: Date = Date()) -> ResumeCapability? {
        lock.withLock {
            guard let oldTok = activeTokenByJob[jobId], var entry = byToken[oldTok],
                  !entry.consumed, now < entry.capability.expiresAt else { return nil }
            if let expectedClientId, entry.capability.ownerClientId != expectedClientId { return nil }
            if let expectedSessionId, entry.capability.ownerSessionId != expectedSessionId { return nil }
            if let expectedGeneration, entry.capability.generation != expectedGeneration { return nil }
            entry.consumed = true
            byToken[oldTok] = entry
            let nextGen = max(generationByJob[jobId] ?? 0, entry.capability.generation) &+ 1
            generationByJob[jobId] = nextGen
            let fresh = mintCapabilityLocked(jobId: jobId, clientId: toClientId,
                                             sessionId: toSessionId, ttlSeconds: ttlSeconds,
                                             generation: nextGen, now: now)
            byToken[fresh.token] = Entry(goal: entry.goal, capability: fresh, consumed: false)
            activeTokenByJob[jobId] = fresh.token
            return fresh
        }
    }

    private func mintCapabilityLocked(jobId: String, clientId: String, sessionId: String,
                                      ttlSeconds: TimeInterval, generation: UInt64 = 1, now: Date) -> ResumeCapability {
        nonce &+= 1
        let material = "\(UUID().uuidString)|\(UUID().uuidString)|\(DispatchTime.now().uptimeNanoseconds)|\(nonce)|\(jobId)"
        let token = "res_" + ProcedureEligibility.sha256Hex(material)
        return ResumeCapability(token: token, jobId: jobId, ownerClientId: clientId, ownerSessionId: sessionId,
                                issuedAt: now, expiresAt: now.addingTimeInterval(max(1, ttlSeconds)),
                                generation: generation)
    }
}
