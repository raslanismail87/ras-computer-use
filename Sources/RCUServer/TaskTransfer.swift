import Foundation
import RCUCore

/// Single-use, expiring, recipient-bound capability token authorizing transfer of a task from one client
/// (e.g. Claude Code) to another (e.g. Codex or the native `RCU.app` HUD) without privilege escalation.
public struct TaskTransferCapability: Equatable, Codable, Sendable {
    public var token: String
    public var jobId: String
    public var fromClientId: String
    public var fromSessionId: String
    public var toClientId: String
    public var maxPrivacy: PrivacyPolicy
    public var maxAttention: AttentionPolicy
    public var issuedAt: Date
    public var expiresAt: Date
    public var sourceGeneration: UInt64?

    public init(token: String, jobId: String, fromClientId: String, fromSessionId: String,
                toClientId: String, maxPrivacy: PrivacyPolicy, maxAttention: AttentionPolicy,
                issuedAt: Date, expiresAt: Date, sourceGeneration: UInt64? = nil) {
        self.token = token
        self.jobId = jobId
        self.fromClientId = fromClientId
        self.fromSessionId = fromSessionId
        self.toClientId = toClientId
        self.maxPrivacy = maxPrivacy
        self.maxAttention = maxAttention
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.sourceGeneration = sourceGeneration
    }
}

public enum TaskTransferError: Error, Equatable, Sendable, CustomStringConvertible {
    case unknownToken
    case alreadyConsumed
    case expired
    case unauthorizedRecipient(expected: String, got: String)
    case staleOwner

    public var description: String {
        switch self {
        case .unknownToken: return "unknown task transfer token"
        case .alreadyConsumed: return "task transfer token has already been used"
        case .expired: return "task transfer token has expired"
        case .unauthorizedRecipient(let e, let g): return "task transfer token is scoped to client '\(e)', not '\(g)'"
        case .staleOwner: return "task ownership changed before this transfer was claimed"
        }
    }
}

public struct TaskTransferResult: Equatable, Sendable {
    public var jobId: String
    public var fromClientId: String
    public var toClientId: String
    public var toSessionId: String
    public var effectivePrivacy: PrivacyPolicy
    public var effectiveAttention: AttentionPolicy
    /// Fresh single-use resume capability if the transferred job was suspended in `ResumeStore`
    /// (the prior owner's resume token is automatically invalidated).
    public var resumeCapability: ResumeCapability?
}

/// Manages explicit, scoped, single-use multi-client task transfers (master plan §8.4).
public final class TaskTransferRegistry: @unchecked Sendable {
    private struct Entry {
        var capability: TaskTransferCapability
        var consumed: Bool
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var nonce: UInt64 = 0

    public init() {}

    /// Issues a scoped transfer token. Ceilings can only tighten relative to the issuer's session policy.
    public func issue(jobId: String, fromClientId: String, fromSessionId: String,
                      toClientId: String,
                      fromPrivacy: PrivacyPolicy, fromAttention: AttentionPolicy,
                      requestedPrivacy: PrivacyPolicy = .full,
                      requestedAttention: AttentionPolicy = .foreground,
                      ttlSeconds: TimeInterval = 300,
                      sourceGeneration: UInt64? = nil,
                      now: Date = Date()) -> TaskTransferCapability {
        let maxPrivacy = fromPrivacy.mostRestrictive(with: requestedPrivacy)
        let maxAttention = fromAttention.mostRestrictive(with: requestedAttention)
        return lock.withLock {
            nonce &+= 1
            let raw = "\(UUID().uuidString)|\(UUID().uuidString)|\(DispatchTime.now().uptimeNanoseconds)|\(nonce)|\(jobId)|\(toClientId)"
            let token = "xfr_" + ProcedureEligibility.sha256Hex(raw)
            let cap = TaskTransferCapability(
                token: token, jobId: jobId, fromClientId: fromClientId, fromSessionId: fromSessionId,
                toClientId: toClientId, maxPrivacy: maxPrivacy, maxAttention: maxAttention,
                issuedAt: now, expiresAt: now.addingTimeInterval(max(1, ttlSeconds)),
                sourceGeneration: sourceGeneration
            )
            entries[token] = Entry(capability: cap, consumed: false)
            return cap
        }
    }

    /// Claims a transfer token as `(byClientId, bySessionId)`. Fails on wrong recipient, replay, or expiration.
    /// When `resumeStore` is provided and holds an active suspended `ResidualGoal` for `jobId`, ownership is
    /// atomically transferred and the previous owner's resume token is revoked.
    public func claim(token: String, byClientId: String, bySessionId: String,
                      recipientPrivacy: PrivacyPolicy = .full,
                      recipientAttention: AttentionPolicy = .backgroundFirst,
                      resumeStore: ResumeStore? = nil,
                      now: Date = Date()) -> Result<TaskTransferResult, TaskTransferError> {
        let outcome: Result<TaskTransferCapability, TaskTransferError> = lock.withLock {
            guard var entry = entries[token] else { return .failure(.unknownToken) }
            if entry.consumed { return .failure(.alreadyConsumed) }
            if now >= entry.capability.expiresAt {
                entry.consumed = true
                entries[token] = entry
                return .failure(.expired)
            }
            if entry.capability.toClientId != byClientId {
                return .failure(.unauthorizedRecipient(expected: entry.capability.toClientId, got: byClientId))
            }
            entry.consumed = true
            entries[token] = entry
            return .success(entry.capability)
        }

        switch outcome {
        case .failure(let err):
            return .failure(err)
        case .success(let cap):
            let effectivePrivacy = cap.maxPrivacy.mostRestrictive(with: recipientPrivacy)
            let effectiveAttention = cap.maxAttention.mostRestrictive(with: recipientAttention)
            var newResume: ResumeCapability?
            // Require a successful CAS whenever the capability carries a source generation OR a suspended job exists,
            // so a pinned transfer whose job was consumed concurrently before `peek` fails with `.staleOwner` (R3-27).
            if cap.sourceGeneration != nil || resumeStore?.peek(jobId: cap.jobId) != nil {
                guard let resumeStore,
                      let expectedGen = cap.sourceGeneration,
                      let reassigned = resumeStore.reassignOwner(
                    jobId: cap.jobId,
                    expectedClientId: cap.fromClientId,
                    expectedSessionId: cap.fromSessionId,
                    expectedGeneration: expectedGen,
                    toClientId: byClientId,
                    toSessionId: bySessionId,
                    now: now
                ) else {
                    return .failure(.staleOwner)
                }
                newResume = reassigned
            }
            // Invalidate all sibling transfers for the same job so an older transfer cannot supersede the new owner.
            revokeAll(forJobId: cap.jobId)
            return .success(TaskTransferResult(
                jobId: cap.jobId, fromClientId: cap.fromClientId,
                toClientId: byClientId, toSessionId: bySessionId,
                effectivePrivacy: effectivePrivacy, effectiveAttention: effectiveAttention,
                resumeCapability: newResume
            ))
        }
    }

    public func revoke(token: String) {
        lock.withLock {
            if var e = entries[token] { e.consumed = true; entries[token] = e }
        }
    }

    public func revokeAll(forJobId jobId: String) {
        lock.withLock {
            for (k, var v) in entries where v.capability.jobId == jobId {
                v.consumed = true
                entries[k] = v
            }
        }
    }
}
