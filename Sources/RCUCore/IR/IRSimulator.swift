import Foundation

/// Mutation-free static/symbolic evaluator that scores admitted plans against a snapshot
/// (never invoking `DesktopIO`) so bad or ambiguous plans can be discarded before touching the desktop.
public enum IRSimulator {
    public enum TargetResolution: Equatable, Hashable, Sendable {
        case notApplicable
        case unique
        case ambiguous(Int)
        case missing
        case unobserved(String)
    }

    public struct InstructionReport: Equatable, Sendable {
        public var id: IRInstructionID
        public var sourceStepId: Int
        public var effect: IREffectKind
        public var resolution: TargetResolution
        public var attentionCost: Int
        public var disclosureRisk: Int
        public var hasDeterministicCheck: Bool

        public init(id: IRInstructionID, sourceStepId: Int, effect: IREffectKind,
                    resolution: TargetResolution, attentionCost: Int, disclosureRisk: Int,
                    hasDeterministicCheck: Bool) {
            self.id = id
            self.sourceStepId = sourceStepId
            self.effect = effect
            self.resolution = resolution
            self.attentionCost = attentionCost
            self.disclosureRisk = disclosureRisk
            self.hasDeterministicCheck = hasDeterministicCheck
        }
    }

    public struct SimulationReport: Equatable, Sendable {
        public var canonicalHash: String
        public var instructions: [InstructionReport]
        public var uniqueCount: Int
        public var ambiguousCount: Int
        public var missingCount: Int
        public var unobservedCount: Int
        public var estimatedAttentionCost: Int
        public var disclosureRisk: Int
        /// Fraction in `0...1` of mutating instructions guarded by a deterministic `expect` or enclosing `doneWhen`.
        public var verificationStrength: Double
        /// Composite score (higher is better) used by `rank(_:against:)`.
        public var score: Double

        public init(canonicalHash: String, instructions: [InstructionReport],
                    uniqueCount: Int, ambiguousCount: Int, missingCount: Int, unobservedCount: Int,
                    estimatedAttentionCost: Int, disclosureRisk: Int,
                    verificationStrength: Double, score: Double) {
            self.canonicalHash = canonicalHash
            self.instructions = instructions
            self.uniqueCount = uniqueCount
            self.ambiguousCount = ambiguousCount
            self.missingCount = missingCount
            self.unobservedCount = unobservedCount
            self.estimatedAttentionCost = estimatedAttentionCost
            self.disclosureRisk = disclosureRisk
            self.verificationStrength = verificationStrength
            self.score = score
        }
    }

    /// Evaluates an `AdmittedPlan` against `snapshot` without issuing any desktop action or wait.
    public static func simulate(_ admitted: AdmittedPlan, against snapshot: Snapshot?,
                                policy: AttentionPolicy = .backgroundFirst) -> SimulationReport {
        let ir = admitted.program
        let hasDeterministicDone = ir.doneWhen?.isDeterministic == true
        var reports: [InstructionReport] = []
        var uniqueCount = 0
        var ambiguousCount = 0
        var missingCount = 0
        var unobservedCount = 0
        var totalAttention = 0
        var totalDisclosure = 0
        var mutatingTotal = 0
        var mutatingVerified = 0

        for ins in ir.allInstructions {
            let targets = targetsOf(ins.node)
            let res: TargetResolution
            if targets.isEmpty {
                res = .notApplicable
            } else {
                res = worstResolution(targets.map { resolveTarget($0, in: snapshot) })
            }
            switch res {
            case .notApplicable: break
            case .unique: uniqueCount += 1
            case .ambiguous: ambiguousCount += 1
            case .missing: missingCount += 1
            case .unobserved: unobservedCount += 1
            }

            let attn = attentionCost(of: ins.node, policy: policy)
            let disc = disclosureRisk(of: ins)
            totalAttention += attn
            totalDisclosure += disc

            let checked: Bool
            if case .ensure(let cond, _) = ins.node, cond?.isDeterministic == true {
                checked = true
            } else {
                checked = ins.expect?.isDeterministic == true
            }
            if ins.effect.isMutating {
                mutatingTotal += 1
                if checked { mutatingVerified += 1 }
            }

            reports.append(InstructionReport(
                id: ins.id,
                sourceStepId: ins.sourceStepId,
                effect: ins.effect,
                resolution: res,
                attentionCost: attn,
                disclosureRisk: disc,
                hasDeterministicCheck: checked
            ))
        }

        let strength: Double
        if mutatingTotal == 0 {
            strength = 1.0
        } else {
            let perStep = Double(mutatingVerified) / Double(mutatingTotal)
            strength = hasDeterministicDone ? min(1.0, perStep * 0.7 + 0.3) : perStep * 0.7
        }

        // Strongly reward uniquely bound targets and deterministic verification; strongly penalize missing/ambiguous targets.
        let score = Double(uniqueCount) * 10.0
            - Double(missingCount) * 40.0
            - Double(ambiguousCount) * 25.0
            - Double(unobservedCount) * 4.0
            - Double(totalAttention) * 5.0
            - Double(totalDisclosure) * 3.0
            + strength * 20.0
            - Double(reports.count) * 0.5

        return SimulationReport(
            canonicalHash: admitted.canonicalHash,
            instructions: reports,
            uniqueCount: uniqueCount,
            ambiguousCount: ambiguousCount,
            missingCount: missingCount,
            unobservedCount: unobservedCount,
            estimatedAttentionCost: totalAttention,
            disclosureRisk: totalDisclosure,
            verificationStrength: strength,
            score: score
        )
    }

    /// Returns candidate plans sorted from best to worst simulation score (tie-breaking by input order).
    public static func rank(_ candidates: [AdmittedPlan], against snapshot: Snapshot?,
                            policy: AttentionPolicy = .backgroundFirst) -> [(plan: AdmittedPlan, report: SimulationReport)] {
        candidates.enumerated()
            .map { idx, plan in (idx: idx, plan: plan, report: simulate(plan, against: snapshot, policy: policy)) }
            .sorted { lhs, rhs in
                if lhs.report.score != rhs.report.score { return lhs.report.score > rhs.report.score }
                return lhs.idx < rhs.idx
            }
            .map { ($0.plan, $0.report) }
    }

    private static func targetsOf(_ node: IRNode) -> [Target] {
        switch node {
        case .press(let t): return [t].compactMap { $0 }
        case .pointer(_, let t, let to, _, _, _, _): return [t, to].compactMap { $0 }
        case .enterText(_, let t, _): return [t].compactMap { $0 }
        case .navigate(let kind, let t):
            if case .scrollTo(let c) = kind { return [t, c].compactMap { $0 } }
            return [t].compactMap { $0 }
        case .scroll(let t, _, _, _): return [t].compactMap { $0 }
        case .fill(let entries): return entries.map(\.target)
        case .scan(let t, _, _): return [t].compactMap { $0 }
        case .adjust(let t, _): return [t].compactMap { $0 }
        case .read(_, let t, _): return [t].compactMap { $0 }
        case .choose, .key, .ensure, .branch, .invoke, .verify, .wait, .handoff:
            return []
        }
    }

    private static func resolveTarget(_ target: Target, in snapshot: Snapshot?) -> TargetResolution {
        if target.point != nil || target.canvasTarget != nil {
            return snapshot == nil ? .unobserved("no snapshot") : .unique
        }
        guard let snapshot else { return .unobserved("no snapshot") }
        if target.mark != nil {
            return .unobserved("visual grounding required")
        }
        if let ref = target.ref, ref.hasPrefix("w"), target.role == nil, target.label == nil, target.identifier == nil {
            if snapshot.window(ref) != nil { return .unique }
            if snapshot.unanswered { return .unobserved("snapshot unanswered") }
            return .missing
        }
        let matches = Resolver.candidates(for: target, in: snapshot)
        if matches.count == 1 { return .unique }
        if matches.count > 1 { return .ambiguous(matches.count) }
        if snapshot.unanswered { return .unobserved("snapshot unanswered") }
        if snapshot.truncated { return .unobserved("snapshot truncated") }
        return .missing
    }

    private static func worstResolution(_ list: [TargetResolution]) -> TargetResolution {
        var worst: TargetResolution = .unique
        func rank(_ r: TargetResolution) -> Int {
            switch r {
            case .notApplicable: return 0
            case .unique: return 1
            case .unobserved: return 2
            case .ambiguous: return 3
            case .missing: return 4
            }
        }
        for item in list where rank(item) > rank(worst) { worst = item }
        return worst
    }

    private static func attentionCost(of node: IRNode, policy: AttentionPolicy) -> Int {
        let fgMultiplier = (policy == .strictBackground) ? 3 : 1
        switch node {
        case .navigate(let kind, _):
            switch kind {
            case .activate, .launch, .openFile: return 2 * fgMultiplier
            default: return 0
            }
        case .pointer(let kind, _, _, _, _, _, _):
            return (kind == .drag || kind == .draw) ? fgMultiplier : 0
        case .enterText(let kind, _, _):
            return kind == .paste ? fgMultiplier : 0
        default:
            return 0
        }
    }

    private static func disclosureRisk(of ins: IRInstruction) -> Int {
        var risk = 0
        if let e = ins.expect, !e.isDeterministic { risk += 2 }
        switch ins.node {
        case .enterText(_, _, let v), .invoke(let v), .handoff(let v):
            if v.origin.isTainted { risk += 2 } else if v.disclosure == .structural { risk += 1 }
        case .fill(let entries):
            for e in entries {
                if e.value.origin.isTainted { risk += 2 } else if e.value.disclosure == .structural { risk += 1 }
            }
        case .scan, .read:
            risk += 1
        default:
            break
        }
        return risk
    }
}
