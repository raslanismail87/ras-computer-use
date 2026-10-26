public enum MercuryProvider: Sendable, Equatable {
    case openRouter
    case inception
}

public enum MercuryRouting: String, Sendable {
    case automatic = "auto"
    case openRouter = "openrouter"
    case inception = "inception"
}
