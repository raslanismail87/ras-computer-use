import Foundation

public enum RiskClass: String, Codable, Sendable, CaseIterable {
    case delete, overwrite, send, purchase, discard, quit, system, settings
}

public struct GoalRequest: Sendable {
    public var app: String?
    public var goal: String
    public var successCriterion: String?
    public var timeBudgetMs: Int
    public var maxSteps: Int
    public var allow: Set<RiskClass>
    public var delivery: DeliveryPreference
    public var restoreFocus: Bool
    /// Values supplied by name (a table, a long text, path data). A plan refers to them as `{name}`.
    public var inputs: [String: String]
    /// The caller wrote the program itself (`act`): its steps are done as written, without the guards that
    /// second-guess a planner's choice of field or key.
    public var explicit: Bool
    /// What a caller's program reports of the app once it has run (see `AfterObservation`).
    public var after: AfterObservation
    /// A caller's refs (`e12`, `w1`) are taken only from an observation this engine handed out (a `look`, or the
    /// state an earlier run reported): a server sets it, since a ref from before it started names nothing it knows.
    public var refsNeedObservation: Bool
    /// Opt-in selector healing mode (`off` by default; `safe` permits 1 bounded heal attempt on `.notFound`).
    public var heal: HealMode
    /// Optional per-request attention policy override (tightened against any enclosing `AttentionGate`).
    public var attention: AttentionPolicy?
    /// Optional per-request logical-transaction attention budget override.
    public var attentionBudget: AttentionBudget?
    /// Effective privacy policy governing admission, planning, progress, and outbound disclosure.
    public var privacy: PrivacyPolicy

    public init(app: String?, goal: String, successCriterion: String? = nil, timeBudgetMs: Int = 45_000, maxSteps: Int = 40,
                allow: Set<RiskClass> = [], delivery: DeliveryPreference = .backgroundFirst, restoreFocus: Bool = true,
                inputs: [String: String] = [:], explicit: Bool = false, after: AfterObservation = .none,
                refsNeedObservation: Bool = false, heal: HealMode = .off,
                attention: AttentionPolicy? = nil, attentionBudget: AttentionBudget? = nil,
                privacy: PrivacyPolicy = .full) {
        self.inputs = inputs
        self.explicit = explicit
        self.after = after
        self.refsNeedObservation = refsNeedObservation
        self.heal = heal
        self.attention = attention
        self.attentionBudget = attentionBudget
        self.privacy = privacy
        self.app = app
        self.goal = goal
        self.successCriterion = successCriterion
        self.timeBudgetMs = timeBudgetMs
        self.maxSteps = maxSteps
        self.allow = allow
        self.delivery = delivery
        self.restoreFocus = restoreFocus
    }
}

/// What the result of a caller's program says about the app as the run left it.
public enum AfterObservation: String, Codable, Sendable, CaseIterable {
    /// Nothing: the caller looks for itself.
    case none
    /// What changed since the observation the caller last had of the app; the whole observation when it had none, or
    /// when the changes are too many to list.
    case changes
    /// The whole observation.
    case full
}

public enum GoalStatus: String, Codable, Sendable {
    case succeeded
    /// Every step of a caller-written program ran and its own checks held; the program named no outcome to verify.
    case completed
    case failed
    case needsConfirmation = "needs_confirmation"
    case needsHelp = "needs_help"
}

/// Typed execution/effect status of a step so control flow and ledger checks never parse display strings.
public enum EffectState: Equatable, Hashable, Sendable, Codable {
    case notIssued
    case issued
    case uncertain
    case observed(String)
    case verified(String)
    case disproven(String)

    public var tookEffect: Bool {
        switch self {
        case .observed, .verified, .uncertain: return true
        case .notIssued, .issued, .disproven: return false
        }
    }

    /// True when a step either carries explicit `.verified` proof or recorded a concrete, observable action
    /// execution (used to confirm a macro's own expanded mutating step ran inside a `done:`-verified run).
    /// Excludes plain inferred `"ok"` (`.observed("")`), `"not observable: ..."`, `.uncertain`, `.notIssued`, and `.disproven`.
    var isObservableExecutionProof: Bool {
        switch self {
        case .verified: return true
        case .observed(let detail): return !detail.isEmpty && !detail.hasPrefix("not observable:")
        default: return false
        }
    }
    /// True only when an action's intended effect was independently verified (never `.uncertain` or `.observed`).
    public var isVerifiedProof: Bool {
        if case .verified = self { return true }
        return false
    }

    /// Compatibility mapping from legacy human-readable `StepRecord.outcome` strings when an explicit `effectState`
    /// was not supplied (or when decoding older persisted records). Never promotes a plain `"ok"` or
    /// `"ok (not observable: ...)"` to `.verified` — callers must attach explicit `.verified(...)` proof (R2-20).
    public static func infer(fromOutcome outcome: String) -> EffectState {
        if outcome.hasPrefix("ok (no effect") || outcome.hasPrefix("ok (unverified") { return .uncertain }
        if outcome.hasPrefix("ok (not observable") { return .observed(outcome) }
        if outcome == "ok" { return .observed("") }
        if outcome.hasPrefix("ok (") { return .observed(outcome) }
        if outcome.hasPrefix("unverified") { return .uncertain }
        if outcome.hasPrefix("skipped:") || outcome.hasPrefix("refused:") || outcome.hasPrefix("gated") {
            return .notIssued
        }
        return .disproven(outcome)
    }
}

public struct StepRecord: Codable, Sendable {
    public var id: Int
    public var description: String
    public var outcome: String
    public var mode: DeliveryMode?
    public var resolvedVia: String?
    public var ms: Double
    public var effectState: EffectState?
    /// Exact stroke count recorded for executed `draw` steps so narratives do not count truncated DSL descriptions.
    public var strokeCount: Int?

    public init(id: Int, description: String, outcome: String, mode: DeliveryMode? = nil, resolvedVia: String? = nil,
                ms: Double, effectState: EffectState? = nil, strokeCount: Int? = nil) {
        self.id = id
        self.description = description
        self.outcome = outcome
        self.mode = mode
        self.resolvedVia = resolvedVia
        self.ms = ms
        self.effectState = effectState ?? EffectState.infer(fromOutcome: outcome)
        self.strokeCount = strokeCount
    }

    public var resolvedEffectState: EffectState {
        effectState ?? EffectState.infer(fromOutcome: outcome)
    }
}

/// Where a run's time went. The phase fields are elapsed wall-clock spans, each moment counted once (an observation
/// taken inside an action counts as observation only), so they add up to the run. Provider fields are cumulative: parallel
/// drafts and hedged requests overlap, so they can exceed the elapsed planning or judging time.
///
/// Compatibility: before October 2026 `planMs` and `judgeMs` summed the latencies of the answers used (cumulative) and
/// `engineMs` was clamped at zero; they are now elapsed spans, and the cumulative sums are `planProviderMs` and
/// `judgeProviderMs`.
public struct Timing: Codable, Sendable {
    public var totalMs: Double = 0
    public var observeMs: Double = 0
    public var planMs: Double = 0
    public var judgeMs: Double = 0
    public var actionMs: Double = 0
    public var waitMs: Double = 0
    public var planProviderMs: Double = 0
    public var judgeProviderMs: Double = 0
    public var planningCalls = 0
    public var judgeCalls = 0
    /// Logical planning rounds (a first plan, each replan); each may send several provider requests.
    public var planningRounds = 0
    /// Every provider request the run started, by terminal outcome ("ok", "timeout", "cancelled", "http 503", …).
    public var requests = 0
    public var requestOutcomes: [String: Int] = [:]
    /// Provider-reported cost of the requests that reported one; `costComplete` is false when some did not.
    public var modelCost: Double = 0
    public var costComplete = true

    public init() {}

    public mutating func add(_ usage: ModelUsage, planning: Bool) {
        if planning {
            planProviderMs += usage.latencyMs
            planningCalls += 1
        } else {
            judgeProviderMs += usage.latencyMs
            judgeCalls += 1
        }
        modelCost += usage.cost
        if !usage.costReported { costComplete = false }
    }

    /// Takes the request counts and the known cost from the operation's ledger (every attempt, not only answers used).
    public mutating func account(_ ledger: RequestLedger) {
        let attempts = ledger.attempts
        guard !attempts.isEmpty else { return }
        requests = attempts.count
        requestOutcomes = Dictionary(grouping: attempts, by: \.outcome).mapValues(\.count)
        modelCost = attempts.compactMap(\.cost).reduce(0, +)
        costComplete = attempts.allSatisfy { $0.cost != nil }
    }

    /// Time inside no phase: the engine's own work. Never clamped: a negative value would expose mis-attributed spans.
    public var engineMs: Double { totalMs - observeMs - planMs - judgeMs - actionMs - waitMs }
}

public struct SkillUse: Codable, Sendable {
    public var template: String
    public var replayed: Bool
    public var learned: Bool
}

public enum Verification: String, Codable, Sendable {
    case verified
    case unverified
    /// A question was answered from what the app shows: the steps' checks held, but nothing checked the answer itself.
    case answerShown = "answer_shown"
}

public struct ActionExecution: Codable, Sendable {
    public var lastStrokeBounds: ScreenRect?
    public var lastDrawIntendedPoints: [ScreenPoint]?
    public var executedDrawStrokeCount = 0
    public var executedOtherMutatingCount = 0
    public var lastDrawWindowId: UInt32?
    public var lastDrawAppPid: Int32?
    public var lastDrawCanvasFrame: CanvasFrame?
    public var hasUncertainReceipt = false

    public init() {}
}

public struct GoalResult: Codable, Sendable {
    public var status: GoalStatus
    public var summary: String
    public var steps: [StepRecord]
    public var timing: Timing
    public var observation: String?
    public var pending: String?
    public var skill: SkillUse?
    public var app: String?
    /// Why the goal stopped acting before it finished (cancelled or out of time); never set on success.
    public var cancellation: String?
    /// Set when all steps ran: whether checks proved the goal's outcome. `succeeded` always means verified.
    public var verification: Verification?
    /// The goal's obligations that no check proved.
    public var unresolved: [String]?
    /// `observation` is what the app shows after a caller's program (`AfterObservation`): the result is written for
    /// a caller that acts on it at once.
    public var reportsAfter: Bool?
    /// Union bounding box (screen points) of pointer actions delivered during the run.
    public var pointerBounds: ScreenRect?
    /// Union bounding box (screen points) of `.draw` / `.drag` strokes only, so `act(image: "fovea")` focuses on painted work rather than toolbar clicks.
    public var strokeBounds: ScreenRect?
    public var execution: ActionExecution?
    public var strokeResidual: StrokeResidual?
    public var lastDrawIntendedPoints: [ScreenPoint]? { execution?.lastDrawIntendedPoints }
    public var lastStrokeBounds: ScreenRect? { execution?.lastStrokeBounds }
    public var executedDrawStrokeCount: Int { execution?.executedDrawStrokeCount ?? 0 }
    public var executedOtherMutatingCount: Int { execution?.executedOtherMutatingCount ?? 0 }
    public var lastDrawWindowId: UInt32? { execution?.lastDrawWindowId }
    public var lastDrawAppPid: Int32? { execution?.lastDrawAppPid }
    public var lastDrawCanvasFrame: CanvasFrame? { execution?.lastDrawCanvasFrame }
    public var hasUncertainReceipt: Bool {
        execution?.hasUncertainReceipt == true || steps.contains { $0.resolvedEffectState == .uncertain }
    }
    /// Final pointer coordinate (screen points) delivered during the run (used for foveated crosshair overlay).
    public var lastPointerPoint: ScreenPoint?
    /// Optional single-line post-action visual critic summary when `act(critic:)` ran (including auto-undo status).
    public var criticNote: String?

    public init(status: GoalStatus, summary: String, steps: [StepRecord] = [], timing: Timing = Timing(), observation: String? = nil,
                pending: String? = nil, skill: SkillUse? = nil, app: String? = nil) {
        self.status = status
        self.summary = summary
        self.steps = steps
        self.timing = timing
        self.observation = observation
        self.pending = pending
        self.skill = skill
        self.app = app
    }

    /// The result of a caller's program that reports the app's state after it: the status with what it means, each
    /// step's outcome, the time taken and the observation, without the lines that say the same again.
    public var briefText: String {
        // `completed` and an answer read off the screen say in the run's own words what was and was not checked: a
        // `done:` line that shows only a reaction was checked and proves no outcome, and an answer that was shown is
        // not the value the program expected.
        let meaning = status == .succeeded && verification != .answerShown ? "the outcome the program names was verified" : summary
        var lines = ["status: \(status.rawValue): \(meaning)"]
        if let pending { lines.append("pending: \(pending)") }
        if let cancellation { lines.append("cancelled: \(cancellation)") }
        // A step is one line: line breaks and tabs in what it types are written as the program writes them.
        func oneLine(_ s: String) -> String { s.replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\t", with: "\\t") }
        // What the status line says in full of the step that failed is not said a second time on the step's line.
        func outcome(_ s: StepRecord) -> String {
            guard let colon = s.outcome.range(of: ": ") else { return s.outcome }
            let detail = s.outcome[colon.upperBound...]
            return detail.count >= 40 && meaning.hasSuffix(detail) ? s.outcome[..<colon.lowerBound] + " (as the status says)" : s.outcome
        }
        for s in steps { lines.append("  \(s.id). \(oneLine(s.description)) → \(oneLine(outcome(s)))\(s.mode.map { " [\($0.rawValue)]" } ?? "") \(Int(s.ms)) ms") }
        lines.append(String(format: "time: %.0f ms", timing.totalMs))
        if let observation { lines.append(observation) }
        return lines.joined(separator: "\n")
    }

    /// Compact text for agents: status, summary, step outcomes and timing in a few lines.
    public var compactText: String {
        var lines = ["status: \(status.rawValue)", "summary: \(summary)"]
        if let pending { lines.append("pending: \(pending)") }
        if let cancellation { lines.append("cancelled: \(cancellation)") }
        if let verification { lines.append("verification: \(verification.rawValue)" + (unresolved.map { " (unproven: \($0.joined(separator: "; ")))" } ?? "")) }
        if let skill { lines.append("skill: \(skill.replayed ? "replayed" : "planned") \"\(skill.template)\"\(skill.learned ? " (learned)" : "")") }
        for s in steps { lines.append("  \(s.id). \(s.description) → \(s.outcome)\(s.mode.map { " [\($0.rawValue)]" } ?? "") \(Int(s.ms)) ms") }
        lines.append(String(format: "timing: total %.0f ms (plan %.0f ms in %d round(s), judge %.0f ms, actions %.0f ms, waits %.0f ms, observe %.0f ms, engine %.0f ms); provider time plan %.0f ms ×%d, judge %.0f ms ×%d; %d request(s)%@, cost %@$%.5f",
                            timing.totalMs, timing.planMs, timing.planningRounds, timing.judgeMs, timing.actionMs, timing.waitMs,
                            timing.observeMs, timing.engineMs, timing.planProviderMs, timing.planningCalls, timing.judgeProviderMs,
                            timing.judgeCalls, timing.requests,
                            timing.requestOutcomes.filter { $0.key != "ok" }.isEmpty ? "" : " (" + timing.requestOutcomes.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", ") + ")",
                            timing.costComplete ? "" : "at least ", timing.modelCost))
        if let observation { lines.append("observation:\n\(observation)") }
        return lines.joined(separator: "\n")
    }
}

/// Locates controls visually when accessibility cannot name them (implemented with Set-of-Mark + a visual judge).
public protocol VisualGrounder: Sendable {
    func ground(_ description: String, app: AppRef, region: ScreenRect?, hints: [ScreenRect], covered: [ScreenRect]) async throws -> (rect: ScreenRect, probability: Double, usage: ModelUsage)?
    /// Picks which of several candidate rectangles matches the description (ambiguity resolution).
    func choose(_ description: String, app: AppRef, candidates: [ScreenRect]) async throws -> (index: Int, probability: Double, usage: ModelUsage)?
    /// Probability that the control at `rect` is the described one (the confirming question of an uncertain choice).
    func confirm(_ description: String, app: AppRef, rect: ScreenRect) async throws -> (pYes: Double, usage: ModelUsage)?
}

extension VisualGrounder {
    public func confirm(_ description: String, app: AppRef, rect: ScreenRect) async throws -> (pYes: Double, usage: ModelUsage)? { nil }
}

/// Answers yes/no questions about the app's current screen (used for `check` expectations).
public protocol ScreenChecker: Sendable {
    func check(_ question: String, app: AppRef, detail: Bool) async throws -> (pYes: Double, usage: ModelUsage)
    /// Several yes/no questions about the same window, answered in question order from one look at it.
    func check(_ questions: [String], app: AppRef, detail: Bool) async throws -> (pYes: [Double], usage: ModelUsage)
}

public extension ScreenChecker {
    func check(_ questions: [String], app: AppRef, detail: Bool) async throws -> (pYes: [Double], usage: ModelUsage) {
        var answers: [Double] = []
        var total: ModelUsage?
        for q in questions {
            let r = try await check(q, app: app, detail: detail)
            answers.append(r.pYes)
            guard var sum = total else { total = r.usage; continue }
            sum.latencyMs += r.usage.latencyMs
            sum.inputTokens += r.usage.inputTokens
            sum.outputTokens += r.usage.outputTokens
            sum.cost += r.usage.cost
            sum.costReported = sum.costReported && r.usage.costReported
            total = sum
        }
        return (answers, total ?? ModelUsage(model: "", latencyMs: 0))
    }
}
