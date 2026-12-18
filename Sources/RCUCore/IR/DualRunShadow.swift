import Foundation

/// Non-mutating parity checker comparing a legacy `Program` against its `IRCompiler` -> `IRAdmitter` lowering.
/// Only one executor ever touches the desktop; this helper verifies step count, action sequence, branch IDs,
/// taint sets, and admission parity in memory.
public enum DualRunShadow {
    public struct ParityReport: Equatable, Sendable {
        public var matches: Bool
        public var mismatches: [String]
        public var admitted: AdmittedPlan?
        public var legacyStepCount: Int
        public var irInstructionCount: Int

        public init(matches: Bool, mismatches: [String], admitted: AdmittedPlan?,
                    legacyStepCount: Int, irInstructionCount: Int) {
            self.matches = matches
            self.mismatches = mismatches
            self.admitted = admitted
            self.legacyStepCount = legacyStepCount
            self.irInstructionCount = irInstructionCount
        }
    }

    public static func compare(_ program: Program, source: Program? = nil,
                               privacy: PrivacyPolicy = .full,
                               attention: AttentionPolicy = .backgroundFirst) -> ParityReport {
        let ir = IRCompiler.compile(program)
        let legacySteps = PlanDSL.allSteps(program)
        let irIns = ir.allInstructions
        var mismatches: [String] = []

        if legacySteps.count != irIns.count {
            mismatches.append("step count mismatch: legacy=\(legacySteps.count), ir=\(irIns.count)")
        } else {
            for (i, (step, ins)) in zip(legacySteps, irIns).enumerated() {
                if step.id != ins.sourceStepId {
                    mismatches.append("index \(i): step id mismatch legacy=\(step.id) ir=\(ins.sourceStepId)")
                }
                if step.action != ins.node.legacyAction {
                    mismatches.append("index \(i): action mismatch legacy=\(step.action.rawValue) ir=\(ins.node.legacyAction.rawValue)")
                }
            }
        }

        // Every compiled instruction ID must be unique (even across inline `if`/`ensure` branches and handlers).
        var seenIds: Set<IRInstructionID> = []
        for ins in irIns where !seenIds.insert(ins.id).inserted {
            mismatches.append("duplicate IR instruction id: \(ins.id)")
        }

        // Declared tainted variable sinks (`read` and `scan`) must match exactly.
        let legacyTainted = Set(legacySteps.compactMap {
            ($0.action == .read || $0.action == .scan) ? IRCompiler.cleanVarName($0.text) : nil
        }.filter { !$0.isEmpty })
        let irTainted = ir.taintedVariables
        if legacyTainted != irTainted {
            mismatches.append("tainted variable mismatch: legacy=\(legacyTainted.sorted()) ir=\(irTainted.sorted())")
        }

        // Check admission parity against PlanDSL static checks (excluding policy-only rules).
        let legacyIssues = Set(PlanDSL.stepIssues(program) + PlanDSL.taintIssues(program))
        let admissionResult = IRAdmitter.admit(program, source: source, privacy: privacy, attention: attention)
        let admitted: AdmittedPlan?
        switch admissionResult {
        case .success(let plan):
            admitted = plan
            if !legacyIssues.isEmpty {
                mismatches.append("IRAdmitter accepted program with legacy issues: \(legacyIssues.sorted())")
            }
        case .failure(let err):
            admitted = nil
            if legacyIssues.isEmpty && privacy == .full && attention == .backgroundFirst {
                mismatches.append("IRAdmitter rejected program with no legacy issues: \(err.issues)")
            }
            for issue in legacyIssues where !err.issues.contains(issue) {
                mismatches.append("IRAdmitter missed legacy issue: \(issue)")
            }
        }

        return ParityReport(
            matches: mismatches.isEmpty,
            mismatches: mismatches,
            admitted: admitted,
            legacyStepCount: legacySteps.count,
            irInstructionCount: irIns.count
        )
    }
}
