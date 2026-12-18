import Foundation

/// Rejection emitted by `IRAdmitter` when a program fails static validation, taint, invariant, or policy checks.
public struct IRAdmissionError: Error, Equatable, Sendable, CustomStringConvertible {
    public var issues: [String]

    public init(issues: [String]) {
        self.issues = issues
    }

    public var description: String { issues.joined(separator: "; ") }
}

/// Witness type produced solely by `IRAdmitter.admit(...)`.
/// Carries the compiled `IRProgram`, its source `Program`, estimated logical attention cost, and canonical digest.
public struct AdmittedPlan: Sendable, Equatable {
    public let program: IRProgram
    public let source: Program
    public let estimatedAttentionCost: Int
    public let canonicalHash: String

    fileprivate init(program: IRProgram, source: Program, estimatedAttentionCost: Int, canonicalHash: String) {
        self.program = program
        self.source = source
        self.estimatedAttentionCost = estimatedAttentionCost
        self.canonicalHash = canonicalHash
    }
}

/// Static admission gate sitting between compilation (`IRCompiler`) and execution/simulation.
public enum IRAdmitter {
    private static let varNameRegex = #"^[A-Za-z_][A-Za-z0-9_]*$"#

    /// Compiles and validates `resolved` (and optional `source` template metadata) against PlanDSL validation,
    /// taint rules, node-level compound-verb invariants, `PrivacyPolicy`, and `AttentionPolicy`.
    public static func admit(_ resolved: Program, source: Program? = nil,
                             privacy: PrivacyPolicy = .full,
                             attention: AttentionPolicy = .backgroundFirst) -> Result<AdmittedPlan, IRAdmissionError> {
        let ir = IRCompiler.compile(resolved)
        var issues: [String] = []

        // Reuse PlanDSL's authoritative step validation (paths, keys, held modifiers, numeric bounds) and taint rules.
        issues.append(contentsOf: PlanDSL.stepIssues(resolved))
        for issue in PlanDSL.taintIssues(resolved) where !issues.contains(issue) {
            issues.append(issue)
        }
        if let source {
            for issue in PlanDSL.taintIssues(source) where !issues.contains(issue) {
                issues.append(issue)
            }
        }

        // Validate structural invariants over the typed IR graph.
        validateInstructions(ir.instructions, insideBranch: false, issues: &issues)
        for handler in ir.handlers {
            validateInstructions(handler.instructions, insideBranch: false, issues: &issues)
        }

        // Static attention-policy check: `activate` explicitly forces foreground focus.
        if attention == .strictBackground {
            for ins in ir.allInstructions {
                if case .navigate(let kind, _) = ins.node, case .activate = kind {
                    issues.append("step \(ins.sourceStepId): activate is forbidden under strict_background attention policy")
                }
            }
        }

        // Static privacy-policy check: under `structural` disclosure, reject free-form visual LLM `check "..."`
        // assertions that would require transmitting full rendered screenshots to a remote verifier.
        if privacy.disclosure == .structural {
            func checkVisual(_ c: Condition?, label: String) {
                guard let c else { return }
                switch c {
                case .check:
                    issues.append("\(label): visual check(...) is not permitted under structural disclosure policy")
                case .all(let cs), .any(let cs):
                    for sub in cs { checkVisual(sub, label: label) }
                case .not(let inner):
                    checkVisual(inner, label: label)
                default:
                    break
                }
            }
            for ins in ir.allInstructions {
                checkVisual(ins.expect, label: "step \(ins.sourceStepId)")
                switch ins.node {
                case .ensure(let cond, _), .branch(let cond, _):
                    checkVisual(cond, label: "step \(ins.sourceStepId)")
                case .verify(let cond):
                    checkVisual(cond, label: "step \(ins.sourceStepId)")
                default:
                    break
                }
            }
            checkVisual(ir.doneWhen, label: "done:")
        }

        var unique: [String] = []
        var seen: Set<String> = []
        for issue in issues where seen.insert(issue).inserted { unique.append(issue) }
        if !unique.isEmpty {
            return .failure(IRAdmissionError(issues: unique))
        }

        let attentionCost = estimateAttentionCost(ir)
        let hash = canonicalDigest(ir)
        return .success(AdmittedPlan(program: ir, source: source ?? resolved,
                                     estimatedAttentionCost: attentionCost, canonicalHash: hash))
    }

    private static func validateInstructions(_ list: [IRInstruction], insideBranch: Bool, issues: inout [String]) {
        for ins in list {
            let label = "step \(ins.sourceStepId)"
            switch ins.node {
            case .ensure(let cond, let body):
                if insideBranch {
                    issues.append("\(label): nested 'ensure' is not allowed")
                }
                guard let cond else {
                    issues.append("\(label): ensure requires a condition")
                    break
                }
                if !cond.isDeterministic {
                    issues.append("\(label): ensure condition must be deterministic")
                }
                if containsRegionChanged(cond) {
                    issues.append("\(label): ensure condition cannot use region_changed (requires a pre-action baseline)")
                }
                if body.isEmpty || body.count > PlanDSL.maxBranchSteps {
                    issues.append("\(label): ensure takes 1 to \(PlanDSL.maxBranchSteps) steps")
                }
                validateInstructions(body, insideBranch: true, issues: &issues)
            case .branch(let cond, let body):
                if insideBranch {
                    issues.append("\(label): nested 'if' is not allowed")
                }
                if let cond, !cond.isDeterministic {
                    issues.append("\(label): if condition must be deterministic")
                }
                if body.isEmpty || body.count > PlanDSL.maxBranchSteps {
                    issues.append("\(label): if takes 1 to \(PlanDSL.maxBranchSteps) steps")
                }
                validateInstructions(body, insideBranch: true, issues: &issues)
            case .fill(let entries):
                if entries.isEmpty || entries.count > IRCompiler.maxFillEntries {
                    issues.append("\(label): fill requires 1 to \(IRCompiler.maxFillEntries) field assignments")
                }
            case .scan(let target, let limit, let variable):
                if target == nil {
                    issues.append("\(label): scan requires a target")
                }
                if !(1...IRCompiler.maxScanLimit).contains(limit) {
                    issues.append("\(label): scan limit must be between 1 and \(IRCompiler.maxScanLimit) (got \(limit))")
                }
                if variable.range(of: varNameRegex, options: .regularExpression) == nil {
                    issues.append("\(label): scan destination variable '\(variable)' must be letters, digits and _")
                }
            case .adjust(let target, let bounds):
                if target == nil {
                    issues.append("\(label): adjust requires a target")
                }
                if !bounds.targetValue.isFinite {
                    issues.append("\(label): adjust target value must be a finite number")
                }
                if !bounds.tolerance.isFinite || bounds.tolerance <= 0 {
                    issues.append("\(label): adjust tolerance must be greater than 0")
                }
                if !(1...AdjustBounds.maxAllowedSteps).contains(bounds.maxSteps) {
                    issues.append("\(label): adjust max steps must be between 1 and \(AdjustBounds.maxAllowedSteps) (got \(bounds.maxSteps))")
                }
            default:
                break
            }
        }
    }

    public static func containsRegionChanged(_ c: Condition) -> Bool {
        switch c {
        case .regionChanged: return true
        case .all(let cs), .any(let cs): return cs.contains(where: containsRegionChanged)
        case .not(let inner): return containsRegionChanged(inner)
        default: return false
        }
    }

    static func estimateAttentionCost(_ ir: IRProgram) -> Int {
        var cost = 0
        for ins in ir.allInstructions {
            switch ins.node {
            case .navigate(let kind, _):
                switch kind {
                case .activate, .launch, .openFile: cost += 2
                default: break
                }
            case .pointer(let kind, _, _, _, _, _, _):
                if kind == .drag || kind == .draw { cost += 1 }
            case .enterText(let kind, _, _):
                if kind == .paste { cost += 1 }
            default:
                break
            }
        }
        return cost
    }

    private static func canonicalDigest(_ ir: IRProgram) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(ir) else {
            return ProcedureEligibility.sha256Hex("\(ir.instructions.count)|\(ir.handlers.count)")
        }
        return ProcedureEligibility.sha256Hex(data)
    }
}
