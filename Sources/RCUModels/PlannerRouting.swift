public enum ChatProvider: String, Sendable, Hashable, Codable {
    case openRouter = "openrouter"
    case inception
}

/// `automatic` uses every configured route: the one with the better recent median first, the other as its hedge, and
/// neither while it is held after an answer that asking again would not change.
public enum PlannerRouting: String, Sendable {
    case automatic = "auto"
    case openRouter = "openrouter"
    case inception = "inception"
}
