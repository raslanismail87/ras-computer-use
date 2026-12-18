import Foundation

/// Execution mode shared across every verified IR procedure (master plan §8.2).
public enum ExecutionMode: String, Equatable, Hashable, Codable, Sendable, CaseIterable {
    /// Engine executes every step automatically.
    case act
    /// Stage spotlights each live target and `WaitHub` waits for the human to produce the verified effect.
    case coach
    /// Engine runs routine `.agent` steps, pauses at `.human` / `.humanChoice` boundaries, and resumes after verification.
    case mixedInitiative = "mixed_initiative"
}

/// Who owns the interaction for a single step in dual-mode / mixed-initiative playback.
public enum StepInitiative: String, Equatable, Hashable, Codable, Sendable {
    case agent
    case human
    case humanChoice = "human_choice"
}

/// One semantic step annotated for `act`, `coach`, or `mixedInitiative` execution.
public struct CoachStepSpec: Equatable, Sendable {
    public var instruction: IRInstruction
    public var initiative: StepInitiative
    public var prompt: String
    public var spotlightFrame: ScreenRect?
    public var verificationCondition: Condition?
    /// When true, clicking "Next" records `.acknowledgedOnly` (never `.verified`!) when no proof yet holds.
    public var allowAckWithoutProof: Bool

    public init(instruction: IRInstruction, initiative: StepInitiative = .agent, prompt: String,
                spotlightFrame: ScreenRect? = nil, verificationCondition: Condition? = nil,
                allowAckWithoutProof: Bool = false) {
        self.instruction = instruction
        self.initiative = initiative
        self.prompt = prompt
        self.spotlightFrame = spotlightFrame
        self.verificationCondition = verificationCondition ?? instruction.expect
        self.allowAckWithoutProof = allowAckWithoutProof
    }
}

/// Result of evaluating a single coached step.
/// Strictly distinguishes independent verified proof (`.verified`) from a human clicking "Next" (`.acknowledgedOnly`).
public enum CoachStepOutcome: Equatable, Sendable {
    case skippedAlreadyVerified(IRInstructionID)
    case verified(instructionId: IRInstructionID, proof: String)
    case acknowledgedOnly(instructionId: IRInstructionID, note: String)
    case pendingHuman(instructionId: IRInstructionID, prompt: String, frame: ScreenRect?)
    case unreadable(instructionId: IRInstructionID, reason: String)

    public var isVerified: Bool {
        if case .verified = self { return true }
        if case .skippedAlreadyVerified = self { return true }
        return false
    }
}

/// Split returned by `CoachRunner.splitMixedInitiative(...)`.
public struct MixedInitiativeSplit: Equatable, Sendable {
    public var agentPrefix: [CoachStepSpec]
    public var handoffStep: CoachStepSpec?
    public var residual: ResidualGoal?
}

/// Coordinates dual-mode (`act` / `coach`) spotlighting, human-effect verification, and mixed-initiative handoff.
public final class CoachRunner: Sendable {
    private let stage: StageHub?

    public init(stage: StageHub? = nil) {
        self.stage = stage
    }

    /// Emits a spotlight beacon (`StageEvent.needsAttention`) for `spec` without mutating the target app.
    public func spotlight(_ spec: CoachStepSpec, opGen: UInt64) {
        stage?.emit(.needsAttention(opGen: opGen, frame: spec.spotlightFrame))
    }

    /// Evaluates whether the human satisfied `spec`.
    /// Never returns `.verified` merely because `humanClickedNext == true`; requires a `.true` deterministic verdict.
    public func verifyHumanStep(_ spec: CoachStepSpec, app: AppRef, waits: WaitHub,
                                verifiedIds: Set<IRInstructionID> = [],
                                humanClickedNext: Bool = false) async -> CoachStepOutcome {
        let id = spec.instruction.id
        if verifiedIds.contains(id) {
            return .skippedAlreadyVerified(id)
        }
        guard let cond = spec.verificationCondition else {
            if humanClickedNext {
                return .acknowledgedOnly(instructionId: id, note: "no verification condition; human acknowledged only")
            }
            return .pendingHuman(instructionId: id, prompt: spec.prompt, frame: spec.spotlightFrame)
        }

        let verdict = await waits.evaluateVerdict(cond, app: app)
        switch verdict {
        case .true:
            return .verified(instructionId: id, proof: "coach:\(cond)")
        case .unknown(let why):
            return .unreadable(instructionId: id, reason: why)
        case .false:
            if humanClickedNext && spec.allowAckWithoutProof {
                return .acknowledgedOnly(instructionId: id, note: "human clicked Next before \(cond) was verified")
            }
            return .pendingHuman(instructionId: id, prompt: spec.prompt, frame: spec.spotlightFrame)
        }
    }

    /// Partitions `steps` at the first unverified human-owned step, producing a `ResidualGoal` so the engine can
    /// execute `agentPrefix`, release the desktop, wait for the human, and resume without replaying verified steps.
    public func splitMixedInitiative(jobId: String, app: AppIncarnation, goal: String,
                                     plan: IRProgram, steps: [CoachStepSpec],
                                     verifiedIds: Set<IRInstructionID> = [],
                                     baselineGraphGen: UInt64 = 0,
                                     now: Date = Date()) -> MixedInitiativeSplit {
        var prefix: [CoachStepSpec] = []
        var handoff: CoachStepSpec?
        for spec in steps {
            if verifiedIds.contains(spec.instruction.id) { continue }
            if spec.initiative == .agent {
                prefix.append(spec)
            } else {
                handoff = spec
                break
            }
        }
        guard let handoff else {
            return MixedInitiativeSplit(agentPrefix: prefix, handoffStep: nil, residual: nil)
        }
        let reason: SuspensionReason = (handoff.initiative == .humanChoice) ? .humanChoice : .needsAttention
        let obligations = steps.map { s in
            ResidualObligation(id: s.instruction.id.description, description: s.prompt,
                               instructionId: s.instruction.id, condition: s.verificationCondition,
                               verified: verifiedIds.contains(s.instruction.id))
        }
        let residual = ResidualGoal(
            jobId: jobId, app: app, goal: goal, reason: reason, detail: handoff.prompt,
            originalPlan: plan, verifiedInstructionIds: verifiedIds,
            obligations: obligations, baselineGraphGen: baselineGraphGen, suspendedAt: now
        )
        return MixedInitiativeSplit(agentPrefix: prefix, handoffStep: handoff, residual: residual)
    }
}
