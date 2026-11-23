/// Maps a visual judgement to what the engine does next. This single function sets the speed/reliability trade-off of
/// every visual reaction (design D14; bands from spike 1.4, where the only uncertain correct answer was 0.52). A judge
/// can also be confidently wrong about fine detail (p 0.97 that unbolded text was bold, at full resolution), so goals are
/// verified with deterministic conditions first and visual checks only decide what nothing structured can read.
public enum ReactionVerdict: Sendable, Equatable {
    /// Treat the answer as true and continue.
    case accept
    /// Ask again once with more visual detail (a crop around the target at full resolution).
    case recheck
    /// Treat the answer as false: replan or escalate.
    case reject
}

public enum ReactionPolicy {
    public static let acceptAbove = 0.85
    public static let recheckAbove = 0.5

    /// - Parameters:
    ///   - pYes: probability that the checked condition holds.
    ///   - attempt: 1 for the first judgement, 2 for the detailed re-check.
    ///   - gatesIrreversible: the check would allow an irreversible step to proceed.
    public static func verdict(pYes: Double, attempt: Int, gatesIrreversible: Bool) -> ReactionVerdict {
        if gatesIrreversible { return .reject }
        if pYes >= acceptAbove { return .accept }
        if pYes >= recheckAbove { return attempt == 1 ? .recheck : .accept }
        return .reject
    }
}

/// Acceptance of a visual target choice (a mark or one of several matching controls) before anything is clicked or cached.
/// A probability that is missing, out of range or not finite is no evidence; an answer in the band between accepting and
/// rejecting gets one confirming question about the chosen control.
public enum GroundingPolicy {
    public static let acceptAbove = 0.6
    public static let confirmAbove = 0.3
    /// The confirming question must say yes this clearly.
    public static let confirmAccept = 0.7

    public enum Verdict: Sendable, Equatable { case accept, confirm, reject }

    public static func verdict(_ p: Double) -> Verdict {
        guard p.isFinite, (0...1).contains(p) else { return .reject }
        if p >= acceptAbove { return .accept }
        if p >= confirmAbove { return .confirm }
        return .reject
    }
}
