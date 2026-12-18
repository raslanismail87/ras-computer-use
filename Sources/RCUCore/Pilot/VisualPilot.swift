import Foundation

/// Supported Tier-2 stateful visual pilot providers (GPT-Live is explicitly excluded).
public enum PilotProviderID: String, Equatable, Hashable, Codable, Sendable, CaseIterable {
    case gemini4Live = "gemini_4_live"
    case localLoopback = "local_loopback"
    case openRouter = "openrouter"
}

/// Capability advertisement for a `VisualPilotAdapter`.
/// Note: a persistent socket never guarantees KV cache reuse, so `guaranteesKVCacheReuse` is always `false`.
public struct PilotCapabilities: Equatable, Hashable, Codable, Sendable {
    public var supportsStreamingWebSocket: Bool
    public var supportsImages: Bool
    public var supportsVideoFrames: Bool
    public var supportsNonBlockingTools: Bool
    public var supportsSessionResumption: Bool
    public var supportsContextCompression: Bool
    public var supportsMidSessionContextUpdate: Bool
    public var supportsBackgroundThinking: Bool
    /// Server *may* report implicit prefix cache hits in usage metadata; never guaranteed.
    public var supportsImplicitPrefixCaching: Bool
    public var maxInputTokens: Int

    public var guaranteesKVCacheReuse: Bool { false }

    public init(supportsStreamingWebSocket: Bool = false,
                supportsImages: Bool = false,
                supportsVideoFrames: Bool = false,
                supportsNonBlockingTools: Bool = false,
                supportsSessionResumption: Bool = false,
                supportsContextCompression: Bool = false,
                supportsMidSessionContextUpdate: Bool = false,
                supportsBackgroundThinking: Bool = false,
                supportsImplicitPrefixCaching: Bool = false,
                maxInputTokens: Int = 32_768) {
        self.supportsStreamingWebSocket = supportsStreamingWebSocket
        self.supportsImages = supportsImages
        self.supportsVideoFrames = supportsVideoFrames
        self.supportsNonBlockingTools = supportsNonBlockingTools
        self.supportsSessionResumption = supportsSessionResumption
        self.supportsContextCompression = supportsContextCompression
        self.supportsMidSessionContextUpdate = supportsMidSessionContextUpdate
        self.supportsBackgroundThinking = supportsBackgroundThinking
        self.supportsImplicitPrefixCaching = supportsImplicitPrefixCaching
        self.maxInputTokens = max(1024, maxInputTokens)
    }

    public static let gemini4Live = PilotCapabilities(
        supportsStreamingWebSocket: true,
        supportsImages: true,
        supportsVideoFrames: true,
        supportsNonBlockingTools: true,
        supportsSessionResumption: true,
        supportsContextCompression: true,
        supportsMidSessionContextUpdate: true,
        supportsBackgroundThinking: true,
        supportsImplicitPrefixCaching: true,
        maxInputTokens: 131_072
    )
}

/// Opt-in routing policy for the stateful visual pilot (master plan §7.3).
/// Starts strictly `.off` / `.explicit`; `.autoColdVisual` unlocks only with a passing 4-way ablation gate.
public enum PilotRoutingMode: String, Equatable, Hashable, Codable, Sendable, CaseIterable {
    case off
    case explicit
    case autoColdVisual = "auto_cold_visual"

    public static let environmentVariable = "RCU_PILOT_MODE"

    public static func parse(_ raw: String) -> PilotRoutingMode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "off", "0", "false", "disabled": return .off
        case "explicit", "opt_in", "opt-in", "on", "1", "true": return .explicit
        case "auto", "auto_cold_visual", "auto-cold-visual": return .autoColdVisual
        default: return nil
        }
    }
}

/// Separate resource ceilings enforced on every admitted pilot chunk (master plan §7.3).
public struct PilotChunkBounds: Equatable, Hashable, Codable, Sendable {
    public var maxExpandedSteps: Int
    public var maxNativeMutations: Int
    public var maxElapsedMs: Int
    public var maxCompoundIterations: Int
    public var maxDisclosedImages: Int

    public init(maxExpandedSteps: Int = 15,
                maxNativeMutations: Int = 40,
                maxElapsedMs: Int = 15_000,
                maxCompoundIterations: Int = 24,
                maxDisclosedImages: Int = 2) {
        self.maxExpandedSteps = max(1, maxExpandedSteps)
        self.maxNativeMutations = max(1, maxNativeMutations)
        self.maxElapsedMs = max(500, maxElapsedMs)
        self.maxCompoundIterations = max(1, maxCompoundIterations)
        self.maxDisclosedImages = max(0, maxDisclosedImages)
    }

    public static let `default` = PilotChunkBounds()
}

/// Usage metadata reported by a pilot turn. `cachedContentTokenCount` is only set when explicitly reported by the provider.
public struct PilotUsage: Codable, Equatable, Hashable, Sendable {
    public var model: String
    public var latencyMs: Double
    public var inputTokens: Int
    public var outputTokens: Int
    public var cachedContentTokenCount: Int?
    public var cost: Double
    public var costReported: Bool

    public init(model: String, latencyMs: Double, inputTokens: Int = 0, outputTokens: Int = 0,
                cachedContentTokenCount: Int? = nil, cost: Double = 0, costReported: Bool = false) {
        self.model = model
        self.latencyMs = latencyMs
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedContentTokenCount = cachedContentTokenCount
        self.cost = cost
        self.costReported = costReported
    }

    public var asModelUsage: ModelUsage {
        ModelUsage(model: model, latencyMs: latencyMs, inputTokens: inputTokens, outputTokens: outputTokens,
                   cost: cost, costReported: costReported)
    }
}

/// Typed output produced by one stateful pilot turn.
public enum PilotResponse: Equatable, Sendable {
    /// A candidate `PlanDSL` chunk. Executable ONLY when `isComplete || hasNextBoundary`.
    case planChunk(dsl: String, obsSeq: UInt64, intentRevision: UInt64,
                   isComplete: Bool, hasNextBoundary: Bool,
                   toolCallId: String?, usage: PilotUsage)
    /// The pilot asks for a targeted high-resolution crop (read-only) before emitting actions.
    case requestCrop(windowId: UInt32?, normalizedRect: ScreenRect, reason: String,
                     obsSeq: UInt64, intentRevision: UInt64, toolCallId: String?)
    /// The pilot hands control back to the Tier-1 strategist or human.
    case escalate(reason: String, obsSeq: UInt64, intentRevision: UInt64, toolCallId: String?)
    /// The pilot believes the goal is satisfied (still subject to deterministic verification / `GoalContract`!).
    case done(summary: String, obsSeq: UInt64, intentRevision: UInt64, toolCallId: String?, usage: PilotUsage)
}

/// One stateful session opened against a `VisualPilotAdapter`.
/// Callers must call `close()` promptly when the task ends or disconnects (no idle upstream sockets).
public protocol PilotSession: Sendable {
    var provider: PilotProviderID { get }
    var capabilities: PilotCapabilities { get }
    var isConnected: Bool { get async }

    func step(bundle: ObservationBundle) async throws -> PilotResponse
    func ackToolCall(id: String, name: String, outcome: [String: String]) async throws
    func updateContext(systemInstruction: String) async throws
    func close() async
}

/// Factory/adapter for a single pilot backend (Gemini 4 Live, local loopback, OpenRouter).
public protocol VisualPilotAdapter: Sendable {
    var provider: PilotProviderID { get }
    var capabilities: PilotCapabilities { get }

    func isEligible(privacy: PrivacyPolicy) -> Bool
    func openSession(goal: String, systemInstruction: String,
                     privacy: PrivacyPolicy, attention: AttentionPolicy) async throws -> any PilotSession
}
