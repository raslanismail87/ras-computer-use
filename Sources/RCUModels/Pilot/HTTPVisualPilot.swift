import Foundation
import RCUCore

/// Secondary `VisualPilotAdapter` for local loopback OpenAI-compatible servers (MLX, vLLM, Ollama, LM Studio).
/// Rejects non-loopback URLs at construction. Note: a loopback URL alone does not guarantee offline privacy
/// if a local forwarding proxy is running; offline privacy requires `local_engine` + trusted host/model + network isolation.
public final class LocalLoopbackPilotAdapter: VisualPilotAdapter, @unchecked Sendable {
    public let provider: PilotProviderID = .localLoopback
    public let capabilities: PilotCapabilities
    public let baseURL: URL
    public let model: String
    private let client: OpenRouterClient
    private let ceiling: PrivacyPolicy
    private let deadline: TimeInterval
    private let maxTurns: Int

    public init(baseURL: URL, model: String, supportsImages: Bool = true,
                apiKey: String = "", session: URLSession? = nil,
                ceiling: PrivacyPolicy = .full,
                deadline: TimeInterval = 10, maxTurns: Int = 6) throws {
        guard OpenRouterClient.isLoopback(baseURL) else {
            throw ModelError.unavailable("LocalLoopbackPilotAdapter requires a loopback URL (127.0.0.1, localhost, or ::1)")
        }
        self.baseURL = baseURL
        self.model = model
        self.ceiling = ceiling
        self.deadline = max(0.5, deadline)
        self.maxTurns = max(1, maxTurns)
        self.capabilities = PilotCapabilities(
            supportsStreamingWebSocket: false,
            supportsImages: supportsImages,
            supportsVideoFrames: false,
            supportsNonBlockingTools: false,
            supportsSessionResumption: false,
            supportsContextCompression: false,
            supportsMidSessionContextUpdate: true,
            supportsBackgroundThinking: false,
            supportsImplicitPrefixCaching: false,
            maxInputTokens: 32_768
        )
        self.client = OpenRouterClient(key: apiKey, base: baseURL, session: session,
                                       inceptionKey: nil, localOpenAI: true, allowWarmUp: false,
                                       disclosure: ceiling.disclosure)
    }

    public func isEligible(privacy: PrivacyPolicy) -> Bool { true }

    public func openSession(goal: String, systemInstruction: String,
                            privacy: PrivacyPolicy, attention: AttentionPolicy) async throws -> any PilotSession {
        let effective = ceiling.mostRestrictive(with: privacy)
        return HTTPPilotSession(provider: provider, capabilities: capabilities, client: client, model: model,
                                systemInstruction: systemInstruction, privacy: effective,
                                allowRemoteImages: true, deadline: deadline, maxTurns: maxTurns)
    }
}

/// Secondary `VisualPilotAdapter` routed through OpenRouter (`/api/v1/chat/completions`).
/// Blocked automatically under `PrivacyPolicy.InferencePolicy.localOnly`.
public final class OpenRouterPilotAdapter: VisualPilotAdapter, @unchecked Sendable {
    public static let defaultModel = "google/gemini-2.5-flash"

    public let provider: PilotProviderID = .openRouter
    public let capabilities: PilotCapabilities
    public let model: String
    private let client: OpenRouterClient
    private let ceiling: PrivacyPolicy
    private let allowRemoteImages: Bool
    private let deadline: TimeInterval
    private let maxTurns: Int

    public init(client: OpenRouterClient, model: String = OpenRouterPilotAdapter.defaultModel,
                allowRemoteImages: Bool = !DecisionScreenChecker.remoteImagesDisabled,
                ceiling: PrivacyPolicy = .full,
                deadline: TimeInterval = 10, maxTurns: Int = 6) {
        self.client = client
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Self.defaultModel : model
        self.ceiling = ceiling.mostRestrictive(with: PrivacyPolicy(inference: ceiling.inference, disclosure: client.disclosure))
        self.allowRemoteImages = allowRemoteImages
        self.deadline = max(0.5, deadline)
        self.maxTurns = max(1, maxTurns)
        self.capabilities = PilotCapabilities(
            supportsStreamingWebSocket: false,
            supportsImages: allowRemoteImages,
            supportsVideoFrames: false,
            supportsNonBlockingTools: false,
            supportsSessionResumption: false,
            supportsContextCompression: false,
            supportsMidSessionContextUpdate: true,
            supportsBackgroundThinking: false,
            supportsImplicitPrefixCaching: false,
            maxInputTokens: 131_072
        )
    }

    public func isEligible(privacy: PrivacyPolicy) -> Bool {
        ceiling.mostRestrictive(with: privacy).allowsRemoteInference
    }

    public func openSession(goal: String, systemInstruction: String,
                            privacy: PrivacyPolicy, attention: AttentionPolicy) async throws -> any PilotSession {
        let effective = ceiling.mostRestrictive(with: privacy)
        guard effective.allowsRemoteInference else {
            throw ModelError.unavailable("OpenRouter pilot disabled by privacy policy (\(effective.inference.rawValue))")
        }
        return HTTPPilotSession(provider: provider, capabilities: capabilities, client: client, model: model,
                                systemInstruction: systemInstruction, privacy: effective,
                                allowRemoteImages: allowRemoteImages, deadline: deadline, maxTurns: maxTurns)
    }
}

/// Rolling-history chat session shared by `LocalLoopbackPilotAdapter` and `OpenRouterPilotAdapter`.
public actor HTTPPilotSession: PilotSession {
    public nonisolated let provider: PilotProviderID
    public nonisolated let capabilities: PilotCapabilities

    private let client: OpenRouterClient
    private let model: String
    private var systemInstruction: String
    private let privacy: PrivacyPolicy
    private let allowRemoteImages: Bool
    private let deadline: TimeInterval
    private let maxTurns: Int
    private var history: [(role: String, content: String)] = []
    private var lastDisclosure: DisclosurePolicy = .full
    private var disclosureGeneration: UInt64 = 0
    private var closed = false

    init(provider: PilotProviderID, capabilities: PilotCapabilities, client: OpenRouterClient,
         model: String, systemInstruction: String, privacy: PrivacyPolicy,
         allowRemoteImages: Bool, deadline: TimeInterval, maxTurns: Int) {
        self.provider = provider
        self.capabilities = capabilities
        self.client = client
        self.model = model
        self.systemInstruction = systemInstruction
        self.privacy = privacy
        self.allowRemoteImages = allowRemoteImages
        self.deadline = deadline
        self.maxTurns = maxTurns
    }

    public var isConnected: Bool { !closed }

    public func step(bundle: ObservationBundle) async throws -> PilotResponse {
        guard !closed else { throw ModelError.unavailable("pilot session is closed") }
        let effectivePrivacy = privacy.mostRestrictive(with: bundle.privacy)
        if provider == .openRouter, !effectivePrivacy.allowsRemoteInference {
            throw ModelError.unavailable("OpenRouter pilot blocked by local_only privacy policy")
        }
        if effectivePrivacy.disclosure == .structural, lastDisclosure == .full {
            history.removeAll(keepingCapacity: false)
            disclosureGeneration &+= 1
        }
        lastDisclosure = effectivePrivacy.disclosure
        let startDisclosureGen = disclosureGeneration

        let permitImages = capabilities.supportsImages && allowRemoteImages && effectivePrivacy.disclosure == .full
        var scopedBundle = bundle
        scopedBundle.privacy = effectivePrivacy
        let safeBundle = scopedBundle.redactedForOutbound(allowImages: permitImages)
        let prompt = safeBundle.formattedPrompt()
        let snapshotHistory = history
        let sys = systemInstruction
        let encodedImages = safeBundle.images.map { (mimeType: $0.mimeType, base64: $0.data.base64EncodedString()) }
        let callDeadline = min(deadline, max(0.5, Double(safeBundle.remainingMs) / 1000.0))
        let result = try await Self.sendChat(
            client: client, model: model, provider: provider, systemInstruction: sys,
            history: snapshotHistory, prompt: prompt, images: encodedImages, deadline: callDeadline
        )

        // Retain text-only user summary + assistant reply in bounded rolling history ONLY if the session has not
        // closed or tightened disclosure while this request was in flight (R3-20).
        if !closed && disclosureGeneration == startDisclosureGen && effectivePrivacy.disclosure == lastDisclosure {
            history.append((role: "user", content: prompt))
            history.append((role: "assistant", content: result.text))
            let maxEntries = maxTurns * 2
            if history.count > maxEntries {
                history.removeFirst(history.count - maxEntries)
            }
        }

        var acc = SSEPlanAccumulator()
        _ = acc.append(result.text)
        let sealed: String
        switch acc.finish() {
        case .success(let text): sealed = text
        case .failure(let rejection):
            return .escalate(reason: rejection.description, obsSeq: safeBundle.obsSeq,
                             intentRevision: safeBundle.intentRevision, toolCallId: nil)
        }

        let usage = PilotUsage(
            model: result.usage.model,
            latencyMs: result.usage.latencyMs,
            inputTokens: result.usage.inputTokens,
            outputTokens: result.usage.outputTokens,
            cachedContentTokenCount: nil,
            cost: result.usage.cost,
            costReported: result.usage.costReported
        )
        return Self.parseTextResponse(sealed, bundle: safeBundle, usage: usage)
    }

    public func ackToolCall(id: String, name: String, outcome: [String: String]) async throws {
        // Under structural disclosure (or after tightening), do not append arbitrary outcome values into history (R3-20).
        guard !closed, lastDisclosure == .full else { return }
        let summary = outcome.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
        history.append((role: "user", content: "tool_result(\(name)): \(summary)"))
    }

    private static func sendChat(client: OpenRouterClient, model: String, provider: PilotProviderID,
                                 systemInstruction: String, history: [(role: String, content: String)],
                                 prompt: String, images: [(mimeType: String, base64: String)],
                                 deadline: TimeInterval) async throws -> OpenRouterClient.ChatResult {
        var messages: [[String: Any]] = [["role": "system", "content": systemInstruction]]
        for turn in history {
            messages.append(["role": turn.role, "content": turn.content])
        }
        if images.isEmpty {
            messages.append(["role": "user", "content": prompt])
        } else {
            var parts: [[String: Any]] = [["type": "text", "text": prompt]]
            for img in images {
                parts.append([
                    "type": "image_url",
                    "image_url": ["url": "data:\(img.mimeType);base64,\(img.base64)"],
                ])
            }
            messages.append(["role": "user", "content": parts])
        }
        return try await client.chat(
            model: model,
            messages: messages,
            maxTokens: ModelPlanner.planTokens,
            temperature: 0.0,
            reasoningEffort: nil,
            purpose: "pilot.\(provider.rawValue)",
            deadline: deadline,
            provider: .openRouter
        )
    }

    public func updateContext(systemInstruction: String) async throws {
        self.systemInstruction = systemInstruction
    }

    public func close() async {
        closed = true
        history.removeAll()
    }

    private static func parseTextResponse(_ text: String, bundle: ObservationBundle, usage: PilotUsage) -> PilotResponse {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("request_crop:") {
            let spec = String(trimmed.dropFirst("request_crop:".count)).trimmingCharacters(in: .whitespaces)
            let nums = spec.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if nums.count == 4, nums.allSatisfy(\.isFinite), nums[0] >= 0, nums[1] >= 0, nums[2] > 0, nums[3] > 0,
               nums[0] + nums[2] <= 1.0001, nums[1] + nums[3] <= 1.0001 {
                let rect = ScreenRect(x: nums[0], y: nums[1], width: min(1.0 - nums[0], nums[2]), height: min(1.0 - nums[1], nums[3]))
                return .requestCrop(windowId: nil, normalizedRect: rect, reason: "pilot requested crop",
                                    obsSeq: bundle.obsSeq, intentRevision: bundle.intentRevision, toolCallId: nil)
            }
        }
        let hasNext = trimmed.components(separatedBy: "\n")
            .contains { $0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("next:") }
        return .planChunk(dsl: trimmed, obsSeq: bundle.obsSeq, intentRevision: bundle.intentRevision,
                          isComplete: true, hasNextBoundary: hasNext, toolCallId: nil, usage: usage)
    }
}

/// Resolves the configured `VisualPilotAdapter` and routing mode while enforcing `PrivacyPolicy` and the GPT-Live exclusion.
public enum PilotFactory {
    public static let providerVariable = "RCU_PILOT_PROVIDER"
    public static let modelVariable = "RCU_PILOT_MODEL"
    public static let geminiModelVariable = "RCU_GEMINI_LIVE_MODEL"
    public static let geminiThinkingVariable = "RCU_GEMINI_THINKING_LEVEL"

    /// Reads `RCU_PILOT_MODE`, defaulting strictly to `.off` (opt-in until a 4-way ablation passes).
    public static func routingMode(environment: [String: String] = ProcessInfo.processInfo.environment,
                                   home: String = NSHomeDirectory()) -> PilotRoutingMode {
        guard let raw = Secrets.setting(PilotRoutingMode.environmentVariable, environment: environment, home: home),
              let parsed = PilotRoutingMode.parse(raw) else {
            return .off
        }
        return parsed
    }

    /// Parses a provider name, explicitly rejecting GPT-Live / OpenAI Realtime.
    public static func parseProvider(_ raw: String?) throws -> PilotProviderID {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .gemini4Live
        }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "gemini", "gemini4", "gemini_4_live", "gemini-4-live", "gemini_live", "gemini-live":
            return .gemini4Live
        case "local", "loopback", "local_loopback", "local-loopback", "mlx", "vllm", "ollama":
            return .localLoopback
        case "openrouter", "open_router", "open-router":
            return .openRouter
        case "gpt_live", "gpt-live", "gpt4o-realtime", "gpt-realtime", "openai_realtime", "openai-realtime", "openai_live", "openai-live":
            throw ModelError.unavailable("GPT-Live is excluded from ras-computer-use; use gemini_4_live, local_loopback, or openrouter")
        default:
            throw ModelError.unavailable("unknown pilot provider '\(raw)' (use gemini_4_live, local_loopback, or openrouter)")
        }
    }

    /// Constructs the configured `VisualPilotAdapter`, enforcing `privacy` (combined with `RCU_PRIVACY_CEILING`)
    /// before constructing any remote client.
    public static func makeAdapter(environment: [String: String] = ProcessInfo.processInfo.environment,
                                   home: String = NSHomeDirectory(),
                                   devRoot: String? = Secrets.devCheckoutRoot,
                                   privacy: PrivacyPolicy? = nil,
                                   webSocketConnector: any WebSocketConnector = URLSessionWebSocketConnector()) throws -> any VisualPilotAdapter {
        var merged = Secrets.loadConfig(environment: environment, home: home)
        for (k, v) in environment { merged[k] = v }
        let effectivePrivacy = (privacy ?? .full).mostRestrictive(with: PrivacyPolicy.fromEnvironment(merged))
        let requested = try parseProvider(Secrets.setting(providerVariable, environment: merged, home: home))
        let noRemoteImages = Secrets.setting("RCU_NO_REMOTE_IMAGES", environment: merged, home: home) == "1"

        if !effectivePrivacy.allowsRemoteInference && requested != .localLoopback {
            throw ModelError.unavailable("pilot provider '\(requested.rawValue)' is disabled under local_only privacy policy; use local_loopback")
        }

        switch requested {
        case .gemini4Live:
            let resolved = Secrets.resolveGemini(environment: environment, home: home, devRoot: devRoot)
            guard let key = resolved.key, !key.isEmpty else {
                throw ModelError.unavailable("GEMINI_API_KEY not found (searched: \(resolved.searched.joined(separator: ", ")))")
            }
            let model = Secrets.setting(geminiModelVariable, environment: environment, home: home) ?? GeminiLiveConfig.defaultModel
            let levelRaw = Secrets.setting(geminiThinkingVariable, environment: environment, home: home) ?? "minimal"
            guard let level = GeminiLiveConfig.ThinkingLevel.parse(levelRaw) else {
                throw ModelError.unavailable("invalid RCU_GEMINI_THINKING_LEVEL '\(levelRaw)' (use minimal, low, medium, or high)")
            }
            let cfg = GeminiLiveConfig(model: model, thinkingLevel: level, allowRemoteImages: !noRemoteImages)
            return GeminiLivePilotAdapter(apiKey: key, config: cfg, ceiling: effectivePrivacy, connector: webSocketConnector)

        case .localLoopback:
            guard let url = OpenRouterClient.resolveLocalBaseURL(environment: environment, home: home) else {
                throw ModelError.unavailable("local_loopback pilot requires RCU_LOCAL_BASE_URL or RCU_PLANNER_BASE_URL")
            }
            let model = Secrets.setting(modelVariable, environment: environment, home: home)
                ?? Secrets.setting("RCU_PLANNER_MODEL", environment: environment, home: home)
                ?? "local-model"
            return try LocalLoopbackPilotAdapter(baseURL: url, model: model, ceiling: effectivePrivacy)

        case .openRouter:
            let client = try OpenRouterClient.fromEnvironment(environment: environment, home: home, devRoot: devRoot, privacy: effectivePrivacy)
            let model = Secrets.setting(modelVariable, environment: merged, home: home) ?? OpenRouterPilotAdapter.defaultModel
            return OpenRouterPilotAdapter(client: client, model: model, allowRemoteImages: !noRemoteImages, ceiling: effectivePrivacy)
        }
    }
}
