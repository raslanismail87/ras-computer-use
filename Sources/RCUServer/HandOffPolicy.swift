import Foundation

/// When a call that is still working is answered with a job handle instead of its result.
///
/// A run that uses its whole time budget ends by itself `graceMs` after the budget at the latest, so the call is held
/// that long plus a margin: the host gets the result, not a job it must ask about again. The budget counts from the
/// moment the call's work has the desktop. No call is held longer than `ceilingMs` after it arrived, which has to stay
/// below the shortest tool timeout of the hosts.
public struct HandOffPolicy: Sendable, Equatable {
    public static let defaultCeilingMs = 55_000

    public var ceilingMs: Int
    /// How long after its budget the engine stops a run at the latest (`TaskEngine.budgetGraceMs`).
    public var graceMs: Int
    /// What a finished run may still spend on its answer before the hand-off: the result's picture is taken in it.
    public var marginMs: Int
    /// The part of the margin kept for delivering the answer itself.
    public var answerMs: Int

    public init(ceilingMs: Int = HandOffPolicy.defaultCeilingMs, graceMs: Int = 3_000, marginMs: Int = 1_000, answerMs: Int = 250) {
        self.ceilingMs = max(1, ceilingMs)
        self.graceMs = max(0, graceMs)
        self.marginMs = max(0, marginMs)
        self.answerMs = max(0, answerMs)
    }

    /// The ceiling a host set with `RCU_HANDOFF_MS` (kept between 5 s and 10 min), or the default.
    public static func ceilingMs(environment: [String: String]) -> Int {
        guard let value = environment["RCU_HANDOFF_MS"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) else { return defaultCeilingMs }
        return min(600_000, max(5_000, value))
    }

    /// The time budget of a call's own work, for the tools that have one.
    public static func budgetMs(tool: String, arguments: [String: JSONValue]) -> Int? {
        guard tool == "do" || tool == "act" else { return nil }
        return arguments["time_budget_ms"]?.int ?? GoalArguments.defaultBudgetMs
    }

    /// Milliseconds after arrival at which the call, if still working, is handed off. `startedMs` is when its work
    /// got the desktop (nil while it waits for it).
    public func dueMs(budgetMs: Int?, startedMs: Int?) -> Int {
        guard let budgetMs, let startedMs else { return ceilingMs }
        return min(ceilingMs, startedMs + budgetMs + graceMs + marginMs)
    }

    /// How long work that only adds to a finished result (its picture) may take when the call is handed off in
    /// `untilHandOff` ms, at most `cap`. A call about to be handed off gets what is left once the answer's own time
    /// is set aside, down to nothing: it is answered with the result it has instead of becoming a job for the
    /// addition. Work that already continues as a job (nothing is left) gets the cap.
    public func allowanceMs(cap: Int, untilHandOff: Int) -> Int {
        untilHandOff <= 0 ? cap : max(0, min(cap, untilHandOff - answerMs))
    }

    /// The first moment worth checking: when work that began at arrival is due.
    public func firstCheckMs(budgetMs: Int?) -> Int { dueMs(budgetMs: budgetMs, startedMs: budgetMs == nil ? nil : 0) }
}

/// The value of `work` if it arrives within `ms`, else nil: the caller is not kept waiting for late work, which is
/// cancelled and whose value is dropped.
public func bounded<T: Sendable>(ms: Int, _ work: @escaping @Sendable () async -> T) async -> T? {
    let task = Task { await work() }
    return await withTaskCancellationHandler {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let once = OnceFlag()
            let timer = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, ms)) * 1_000_000)
                guard !Task.isCancelled, once.claim() else { return }
                task.cancel()
                continuation.resume(returning: nil)
            }
            Task {
                let value = await task.value
                timer.cancel()
                if once.claim() { continuation.resume(returning: value) }
            }
        }
    } onCancel: {
        task.cancel()
    }
}
