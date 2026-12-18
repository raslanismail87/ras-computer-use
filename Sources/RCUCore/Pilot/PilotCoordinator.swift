import Foundation

/// Early-rejection / boundary-gating accumulator for streaming SSE or WebSocket pilot text.
/// SSE transport is strictly for early rejection and read-only prefetch hints:
/// this accumulator NEVER releases an executable plan until a complete candidate or explicit `next:` boundary.
public struct SSEPlanAccumulator: Sendable {
    public enum FeedEvent: Equatable, Sendable {
        case buffering
        case rejectedEarly(String)
        case prefetchHint(target: String)
        case nextBoundaryReady(String)
    }

    public let maxBytes: Int
    private(set) public var buffer: String = ""
    private(set) public var rejectedReason: String?
    private var sawNextBoundary = false

    public init(maxBytes: Int = 32_768) {
        self.maxBytes = max(256, maxBytes)
    }

    public mutating func reset() {
        buffer = ""
        rejectedReason = nil
        sawNextBoundary = false
        sealedPrefix = nil
    }

    private var sealedPrefix: String?

    /// Appends a streaming text delta. Only returns `.rejectedEarly`, `.prefetchHint`, or `.nextBoundaryReady`
    /// once complete newline-terminated lines pass through; never yields an unsealed executable step.
    public mutating func append(_ delta: String) -> FeedEvent {
        if let reason = rejectedReason { return .rejectedEarly(reason) }
        buffer.append(delta)
        if buffer.utf8.count > maxBytes {
            rejectedReason = "streaming draft exceeded \(maxBytes) bytes"
            return .rejectedEarly(rejectedReason!)
        }

        // Inspect newly completed lines for early rejection (malformed directives/denied apps) or `next:` boundary.
        var lastHint: String?
        let lines = buffer.components(separatedBy: "\n")
        // Exclude the trailing incomplete line unless the stream ended with `\n`.
        let completeCount = buffer.hasSuffix("\n") ? lines.count : max(0, lines.count - 1)
        for i in 0..<completeCount {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") || line.hasPrefix("```") { continue }
            let lower = line.lowercased()
            if lower.hasPrefix("next:") {
                let rest = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if rest.isEmpty {
                    rejectedReason = "empty next: boundary in streaming draft"
                    return .rejectedEarly(rejectedReason!)
                }
                if !sawNextBoundary {
                    sawNextBoundary = true
                    sealedPrefix = lines[0...i].joined(separator: "\n")
                }
                return .nextBoundaryReady(sealedPrefix ?? lines[0...i].joined(separator: "\n"))
            }
            if lower.hasPrefix("launch ") || lower.hasPrefix("app ") || lower.contains(" launch ") {
                if let quoted = Self.firstQuoted(in: line), SafetyGate().isDenied(name: quoted) {
                    rejectedReason = "early rejection: denied app '\(quoted)'"
                    return .rejectedEarly(rejectedReason!)
                }
            }
            if let at = line.range(of: "@AX") {
                let token = String(line[at.lowerBound...].prefix { !$0.isWhitespace })
                lastHint = token
            }
        }
        if let lastHint { return .prefetchHint(target: lastHint) }
        return .buffering
    }

    /// Seals the buffer at end-of-stream and returns the completed draft (or the first sealed `next:` prefix if one
    /// was already emitted so trailing tokens cannot bypass bounded execution — R2-36).
    public func finish() -> Result<String, PilotRejection> {
        if let reason = rejectedReason { return .failure(.rejectedEarly(reason)) }
        let source = sealedPrefix ?? buffer
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.incompleteDraft("empty pilot response")) }
        return .success(trimmed)
    }

    public var hasNextBoundary: Bool { sawNextBoundary }

    private static func firstQuoted(in line: String) -> String? {
        guard let start = line.firstIndex(of: "\"") else { return nil }
        let after = line.index(after: start)
        guard let end = line[after...].firstIndex(of: "\"") else { return nil }
        return String(line[after..<end])
    }
}

/// Circuit breaker governing escalation from the Tier-2 visual pilot back to the Tier-1 strategist/human.
/// Trips immediately on any `SafetyGate` block or `needs_attention` boundary, and on `>= 2` consecutive recoveries.
public struct PilotCircuitBreaker: Equatable, Sendable {
    public let maxConsecutiveRecoveries: Int
    public private(set) var consecutiveRecoveries: Int = 0
    public private(set) var trippedReason: String?

    public init(maxConsecutiveRecoveries: Int = 2) {
        self.maxConsecutiveRecoveries = max(1, maxConsecutiveRecoveries)
    }

    public var isTripped: Bool { trippedReason != nil }

    public mutating func recordSuccess() {
        if !isTripped { consecutiveRecoveries = 0 }
    }

    @discardableResult
    public mutating func recordRecovery(reason: String) -> Bool {
        if isTripped { return true }
        consecutiveRecoveries += 1
        if consecutiveRecoveries >= maxConsecutiveRecoveries {
            trippedReason = "circuit breaker: \(consecutiveRecoveries) consecutive recoveries (last: \(reason))"
            return true
        }
        return false
    }

    /// Always trips immediately — a `SafetyGate` block is never a reason to route around the gate.
    public mutating func recordSafetyBlock(reason: String) {
        trippedReason = "circuit breaker: SafetyGate block (\(reason))"
    }

    /// Always trips immediately so the strategist/human handles `needs_attention`.
    public mutating func recordNeedsAttention(reason: String) {
        trippedReason = "circuit breaker: needs_attention (\(reason))"
    }

    public mutating func reset() {
        consecutiveRecoveries = 0
        trippedReason = nil
    }
}

/// Reasons `PilotCoordinator` may reject a candidate pilot chunk without executing it.
public enum PilotRejection: Error, Equatable, Sendable, CustomStringConvertible {
    case circuitBreakerTripped(String)
    case staleObservation(expectedAtLeast: UInt64, got: UInt64)
    case staleIntentRevision(expected: UInt64, got: UInt64)
    case incompleteDraft(String)
    case rejectedEarly(String)
    case parseFailed([String])
    case exceedsBounds(String)
    case admissionFailed([String])

    public var description: String {
        switch self {
        case .circuitBreakerTripped(let r): return r
        case .staleObservation(let exp, let got): return "stale pilot response: obs_seq \(got) != \(exp)"
        case .staleIntentRevision(let exp, let got): return "stale pilot response: intent_rev \(got) != \(exp)"
        case .incompleteDraft(let r): return "incomplete draft (no complete candidate or next: boundary): \(r)"
        case .rejectedEarly(let r): return r
        case .parseFailed(let issues): return "parse failed: " + issues.joined(separator: "; ")
        case .exceedsBounds(let r): return "chunk exceeds bounds: \(r)"
        case .admissionFailed(let issues): return "admission failed: " + issues.joined(separator: "; ")
        }
    }
}

/// Witness representing a validated, sequence-checked, bounded pilot chunk ready for deterministic execution.
public struct PilotAdmittedChunk: Equatable, Sendable {
    public let plan: AdmittedPlan
    public let obsSeq: UInt64
    public let intentRevision: UInt64
    public let hasNextBoundary: Bool
    public let usage: PilotUsage
    public let expandedStepCount: Int
    public let estimatedMutations: Int
    public let estimatedCompoundIterations: Int
}

/// Coordinates sequence/intent stamping, circuit breaking, chunk-bound enforcement, and whole-chunk admission
/// for a stateful `VisualPilot`. Only complete, non-stale, admitted chunks leave `admitChunk(...)`.
public struct PilotCoordinator: Sendable {
    public var bounds: PilotChunkBounds
    public var circuitBreaker: PilotCircuitBreaker
    public private(set) var latestObsSeq: UInt64 = 0
    public private(set) var intentRevision: UInt64 = 1

    public init(bounds: PilotChunkBounds = .default, maxConsecutiveRecoveries: Int = 2) {
        self.bounds = bounds
        self.circuitBreaker = PilotCircuitBreaker(maxConsecutiveRecoveries: maxConsecutiveRecoveries)
    }

    @discardableResult
    public mutating func nextObservationSeq() -> UInt64 {
        latestObsSeq &+= 1
        return latestObsSeq
    }

    @discardableResult
    public mutating func bumpIntentRevision() -> UInt64 {
        intentRevision &+= 1
        return intentRevision
    }

    func validateStamp(obsSeq: UInt64, intentRevision gotIntent: UInt64) throws(PilotRejection) {
        if let reason = circuitBreaker.trippedReason { throw .circuitBreakerTripped(reason) }
        guard obsSeq == latestObsSeq else {
            throw .staleObservation(expectedAtLeast: latestObsSeq, got: obsSeq)
        }
        guard gotIntent == intentRevision else {
            throw .staleIntentRevision(expected: intentRevision, got: gotIntent)
        }
    }

    /// Admits a raw `PlanDSL` chunk emitted by a pilot against sequence/intent, completeness, chunk bounds,
    /// `PlanDSL.parse`, and `IRAdmitter`. Never executes or mutates the desktop.
    public func admitChunk(dsl: String, obsSeq: UInt64, intentRevision gotIntent: UInt64,
                           isComplete: Bool, hasNextBoundary: Bool,
                           usage: PilotUsage,
                           inputs: [String: String] = [:],
                           privacy: PrivacyPolicy = .full,
                           attention: AttentionPolicy = .backgroundFirst) -> Result<PilotAdmittedChunk, PilotRejection> {
        do { try validateStamp(obsSeq: obsSeq, intentRevision: gotIntent) }
        catch { return .failure(error) }
        guard isComplete || hasNextBoundary else {
            return .failure(.incompleteDraft("streaming chunk cannot be executed prior to completion or next:"))
        }

        let cleaned = Self.stripCodeFences(dsl)
        if !isComplete {
            // Reject any executable content appearing after the `next:` boundary line in an incomplete streaming draft (R2-36).
            var seenNext = false
            for rawLine in cleaned.components(separatedBy: "\n") {
                let t = rawLine.trimmingCharacters(in: .whitespaces)
                if t.isEmpty || t.hasPrefix("#") || t.hasPrefix("//") || t.hasPrefix("```") { continue }
                if seenNext {
                    return .failure(.incompleteDraft("streaming chunk contains trailing content after next:"))
                }
                if t.lowercased().hasPrefix("next:") {
                    seenNext = true
                }
            }
        }
        let program: Program
        do {
            program = try PlanDSL.parse(PlanDSL.numbered(cleaned), inputs: inputs)
        } catch let err as PlanDSL.ParseError {
            return .failure(.parseFailed(err.issues))
        } catch {
            return .failure(.parseFailed(["\(error)"]))
        }

        // Enforce separate bounds on expanded steps, native mutations, and compound iterations.
        let resolved = program.resolved(with: inputs)
        let parsedHasNext = program.next != nil
        guard isComplete || parsedHasNext else {
            return .failure(.incompleteDraft("streaming chunk lacks a parsed next: boundary"))
        }
        let all = PlanDSL.allSteps(resolved)
        if all.count > bounds.maxExpandedSteps {
            return .failure(.exceedsBounds("\(all.count) expanded steps > limit \(bounds.maxExpandedSteps)"))
        }
        let mutations = Self.estimateNativeMutations(all)
        if mutations > bounds.maxNativeMutations {
            return .failure(.exceedsBounds("\(mutations) estimated native mutations > limit \(bounds.maxNativeMutations)"))
        }
        let iterations = Self.estimateCompoundIterations(all)
        if iterations > bounds.maxCompoundIterations {
            return .failure(.exceedsBounds("\(iterations) compound iterations > limit \(bounds.maxCompoundIterations)"))
        }

        switch IRAdmitter.admit(resolved, source: program, privacy: privacy, attention: attention) {
        case .success(let admitted):
            return .success(PilotAdmittedChunk(
                plan: admitted,
                obsSeq: obsSeq,
                intentRevision: gotIntent,
                hasNextBoundary: parsedHasNext,
                usage: usage,
                expandedStepCount: all.count,
                estimatedMutations: mutations,
                estimatedCompoundIterations: iterations
            ))
        case .failure(let err):
            return .failure(.admissionFailed(err.issues))
        }
    }

    private static func stripCodeFences(_ raw: String) -> String {
        raw.components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func estimateNativeMutations(_ steps: [Step]) -> Int {
        var count = 0
        for s in steps {
            switch s.action {
            case .read, .scan, .wait, .hover, .frame, .escalate, .conditional, .ensure:
                break
            case .draw:
                count += (try? StrokeGeometry.parse(s.text ?? "").count) ?? 1
            case .fill:
                count += max(1, s.fillEntries?.count ?? 0)
            case .adjust:
                count += s.options?["max"].flatMap(Int.init) ?? AdjustBounds.defaultMaxSteps
            default:
                count += 1
            }
        }
        return count
    }

    private static func estimateCompoundIterations(_ steps: [Step]) -> Int {
        var count = 0
        for s in steps {
            switch s.action {
            case .adjust:
                count += s.options?["max"].flatMap(Int.init) ?? AdjustBounds.defaultMaxSteps
            case .fill:
                count += s.fillEntries?.count ?? 0
            default:
                break
            }
        }
        return count
    }
}

/// Promotion gate for enabling `PilotRoutingMode.autoColdVisual` after a 4-way ablation (master plan §7.3).
public enum AblationPromotionGate {
    public enum Arm: String, CaseIterable, Codable, Sendable, Hashable {
        case baselineDo = "do"
        case doSSEAdaptive = "do_sse_adaptive"
        case statefulTextPilot = "stateful_text_pilot"
        case statefulMultimodalPilot = "stateful_multimodal_pilot"
    }

    public struct ArmMetrics: Equatable, Codable, Sendable {
        public var arm: Arm
        public var tasksCompletedPerHour: Double
        public var verifiedSuccessRate: Double
        public var p50AdmitLatencyMs: Double
        public var p95AdmitLatencyMs: Double

        public init(arm: Arm, tasksCompletedPerHour: Double, verifiedSuccessRate: Double,
                    p50AdmitLatencyMs: Double, p95AdmitLatencyMs: Double) {
            self.arm = arm
            self.tasksCompletedPerHour = tasksCompletedPerHour
            self.verifiedSuccessRate = verifiedSuccessRate
            self.p50AdmitLatencyMs = p50AdmitLatencyMs
            self.p95AdmitLatencyMs = p95AdmitLatencyMs
        }
    }

    public struct Verdict: Equatable, Sendable {
        public var promote: Bool
        public var reasons: [String]
        public var speedupRatio: Double
    }

    public static let minSpeedupRatio: Double = 5.0
    public static let maxP50LatencyMs: Double = 800.0
    public static let maxP95LatencyMs: Double = 1800.0

    public static func evaluate(_ arms: [ArmMetrics]) -> Verdict {
        let byArm = Dictionary(arms.map { ($0.arm, $0) }, uniquingKeysWith: { _, latest in latest })
        var reasons: [String] = []
        for required in Arm.allCases where byArm[required] == nil {
            reasons.append("missing ablation arm '\(required.rawValue)'")
        }
        guard let base = byArm[.baselineDo], let candidate = byArm[.statefulMultimodalPilot] else {
            return Verdict(promote: false, reasons: reasons, speedupRatio: 0)
        }
        let ratio = base.tasksCompletedPerHour > 0 ? (candidate.tasksCompletedPerHour / base.tasksCompletedPerHour) : 0
        if ratio < minSpeedupRatio {
            reasons.append(String(format: "net throughput ratio %.2fx < %.1fx", ratio, minSpeedupRatio))
        }
        if candidate.verifiedSuccessRate < base.verifiedSuccessRate {
            reasons.append(String(format: "verified success %.3f < baseline %.3f", candidate.verifiedSuccessRate, base.verifiedSuccessRate))
        }
        if candidate.p50AdmitLatencyMs > maxP50LatencyMs {
            reasons.append(String(format: "p50 latency %.0f ms > %.0f ms", candidate.p50AdmitLatencyMs, maxP50LatencyMs))
        }
        if candidate.p95AdmitLatencyMs > maxP95LatencyMs {
            reasons.append(String(format: "p95 latency %.0f ms > %.0f ms", candidate.p95AdmitLatencyMs, maxP95LatencyMs))
        }
        return Verdict(promote: reasons.isEmpty, reasons: reasons, speedupRatio: ratio)
    }
}
