import Foundation
import RCUCore

/// Yes/no questions about an app's window, answered by the judge from a 1024 px capture (spike 1.4 default).
public final class DecisionScreenChecker: ScreenChecker, @unchecked Sendable {
    let desktop: DesktopIO
    let judge: Judge
    let sessionId: String
    public static let remoteImagesDisabled = Secrets.setting("RCU_NO_REMOTE_IMAGES") == "1"

    public init(desktop: DesktopIO, judge: Judge, sessionId: String) {
        self.desktop = desktop
        self.judge = judge
        self.sessionId = sessionId
    }

    public func check(_ question: String, app: AppRef, detail: Bool) async throws -> (pYes: Double, usage: ModelUsage) {
        let r = try await check([question], app: app, detail: detail)
        return (r.pYes[0], r.usage)
    }

    /// Several yes/no questions about the same window: one capture and one request, the answers in question order.
    public func check(_ questions: [String], app: AppRef, detail: Bool) async throws -> (pYes: [Double], usage: ModelUsage) {
        if Self.remoteImagesDisabled && !(judge is LocalFoundationJudge) {
            throw ModelError.unavailable("visual checks disabled by RCU_NO_REMOTE_IMAGES")
        }
        guard !questions.isEmpty else { throw ModelError.invalidResponse("no question to check") }
        let image = try await desktop.capture(.window(app, windowId: nil))
        let jpeg = try desktop.encodeJPEG(image, maxSide: detail ? 1600 : 1024, quality: detail ? 0.9 : 0.8)
        return try await Self.ask(questions, about: jpeg, of: app.name, judge: judge, sessionId: sessionId)
    }

    static func ask(_ questions: [String], about jpeg: Data, of appName: String, judge: Judge, sessionId: String) async throws -> (pYes: [Double], usage: ModelUsage) {
        let asked = questions.enumerated().map { Question.yesNo("q\($0.offset + 1)", $0.element) }
        let v = try await judge.decide(state: [.text("Screenshot of the \(appName) window."), .jpeg(jpeg)], questions: asked, sessionId: sessionId)
        let answers = try asked.map { q -> Double in
            guard case .yesNo(let p) = v.answers[q.name] else { throw ModelError.invalidResponse("no yes/no answer") }
            return p
        }
        return (answers, v.usage)
    }
}

/// Set-of-Mark grounding and ambiguity resolution over an app's window.
public final class MarkGrounder: VisualGrounder, @unchecked Sendable {
    let desktop: DesktopIO
    let judge: Judge
    let sessionId: String
    let remoteImages: Bool

    public init(desktop: DesktopIO, judge: Judge, sessionId: String, remoteImages: Bool = !DecisionScreenChecker.remoteImagesDisabled) {
        self.desktop = desktop
        self.judge = judge
        self.sessionId = sessionId
        self.remoteImages = remoteImages || (judge is LocalFoundationJudge)
    }

    public func ground(_ description: String, app: AppRef, region: ScreenRect?, hints: [ScreenRect], covered: [ScreenRect]) async throws -> (rect: ScreenRect, probability: Double, usage: ModelUsage)? {
        if !remoteImages { throw ModelError.unavailable("visual grounding disabled by RCU_NO_REMOTE_IMAGES") }
        let image = try await desktop.capture(.window(app, windowId: nil))
        let candidates = MarkOverlay.candidates(in: image, region: region, axFrames: hints, covered: covered)
        guard let g = try await MarkOverlay.ground(description, image: image, candidates: candidates, crop: region, judge: judge, sessionId: sessionId) else { return nil }
        return (g.rect, g.probability, g.usage)
    }

    /// Asks whether the control at `rect` (shown close up and in context) is the described one.
    public func confirm(_ description: String, app: AppRef, rect: ScreenRect) async throws -> (pYes: Double, usage: ModelUsage)? {
        if !remoteImages { throw ModelError.unavailable("visual grounding disabled by RCU_NO_REMOTE_IMAGES") }
        let image = try await desktop.capture(.window(app, windowId: nil))
        guard let context = MarkOverlay.render(image, marks: [rect], crop: rect.insetBy(-160), maxSide: 768),
              let tile = MarkOverlay.tile(image, rect) else { return nil }
        let v = try await judge.decide(state: [.text("A control marked with a red box, in context and close up."), .jpeg(context), .jpeg(tile)],
                                       questions: [.yesNo("is", "Is the marked control exactly: \(description)?")], sessionId: sessionId)
        guard case .yesNo(let p) = v.answers["is"] else { return nil }
        return (p, v.usage)
    }

    public func choose(_ description: String, app: AppRef, candidates: [ScreenRect]) async throws -> (index: Int, probability: Double, usage: ModelUsage)? {
        if !remoteImages { throw ModelError.unavailable("visual grounding disabled by RCU_NO_REMOTE_IMAGES") }
        let image = try await desktop.capture(.window(app, windowId: nil))
        let region = candidates.dropFirst().reduce(candidates.first ?? image.frame) { $0.union($1) }.insetBy(-60)
        // The candidates are whole controls: only which one is asked, never a part of it.
        guard let g = try await MarkOverlay.ground(description, image: image, candidates: candidates, crop: region, refine: false,
                                                   judge: judge, sessionId: sessionId) else { return nil }
        return (g.mark - 1, g.probability, g.usage)
    }
}

/// Tries a local on-device `Judge` first and escalates cleanly to a cloud `Judge` on `.unavailable`,
/// timeout, error, or low-confidence answers.
public final class HybridJudge: Judge, Sendable {
    public let local: Judge
    public let remote: Judge?
    public let minConfidence: Double

    public init(local: Judge, remote: Judge?, minConfidence: Double = HealPolicy.minConfidence) {
        self.local = local
        self.remote = remote
        self.minConfidence = minConfidence
    }

    public func decide(state: [JudgeItem], questions: [Question], sessionId: String) async throws -> Verdict {
        do {
            let localVerdict = try await local.decide(state: state, questions: questions, sessionId: sessionId)
            if Self.isConfident(localVerdict, for: questions, minConfidence: minConfidence) {
                return localVerdict
            }
            if let remote {
                return try await remote.decide(state: state, questions: questions, sessionId: sessionId)
            }
            throw ModelError.unavailable("local judge confidence below \(minConfidence) and no remote judge configured")
        } catch {
            if let remote {
                return try await remote.decide(state: state, questions: questions, sessionId: sessionId)
            }
            throw error
        }
    }

    static func isConfident(_ verdict: Verdict, for questions: [Question], minConfidence: Double) -> Bool {
        for q in questions {
            guard let answer = verdict.answers[q.name] else { return false }
            switch answer {
            case .yesNo(let p):
                let certainty = max(p, 1.0 - p)
                if !certainty.isFinite || certainty < minConfidence { return false }
            case .choice(_, _, let confidence):
                if !confidence.isFinite || confidence < minConfidence { return false }
            case .score(_, _, let confidence):
                if !confidence.isFinite || confidence < minConfidence { return false }
            }
        }
        return true
    }
}

/// Central wiring for `LocalFoundationJudge` + cloud judges (`GeminiDecisionJudge` via `gemini-decision-2` and OpenRouter `DecisionJudge`):
/// - `RCU_JUDGE_PROVIDER`: `"gemini"` | `"openrouter"` | `"auto"` (default: prefer `GeminiDecisionJudge` when a Gemini key is passed, else OpenRouter `DecisionJudge`).
/// - `RCU_LOCAL_JUDGE=1`: prefers `LocalFoundationJudge` first (escalating to the cloud judge via `HybridJudge` when configured).
/// - Zero-key offline fallback: when no cloud judge is configured and `LocalFoundationJudge.isAvailable`, automatically provides `LocalFoundationJudge` as both `Judge` and `CandidateHealer`.
public enum JudgeFactory {
    public static let providerVariable = "RCU_JUDGE_PROVIDER"

    public static var preferLocalJudge: Bool {
        Secrets.setting("RCU_LOCAL_JUDGE") == "1"
    }

    /// Resolves `GEMINI_API_KEY` and `RCU_JUDGE_PROVIDER` from config/environment for production callers.
    public static func makeConfiguredJudge(remoteClient: OpenRouterClient?,
                                           environment: [String: String] = ProcessInfo.processInfo.environment) -> Judge? {
        let geminiKey = Secrets.resolveGemini(environment: environment).key
        let provider = Secrets.setting(providerVariable, environment: environment)
        let model = Secrets.setting(GeminiDecisionJudge.modelVariable, environment: environment) ?? GeminiDecisionJudge.defaultModel
        let resolution = GeminiDecisionJudge.ImageResolution.parse(Secrets.setting(GeminiDecisionJudge.resolutionVariable, environment: environment))
        return makeJudge(
            remoteClient: remoteClient,
            geminiKey: geminiKey,
            provider: provider,
            makeGemini: { GeminiDecisionJudge(apiKey: $0, model: model, imageResolution: resolution) }
        )
    }

    public static func makeJudge(
        remoteClient: OpenRouterClient?,
        preferLocal: Bool = JudgeFactory.preferLocalJudge,
        localAvailable: Bool = LocalFoundationJudge.isAvailable,
        geminiKey: String? = nil,
        provider: String? = nil,
        makeLocal: () -> Judge = { LocalFoundationJudge() },
        makeGemini: (String) -> Judge = { GeminiDecisionJudge(apiKey: $0) },
        makeRemote: (OpenRouterClient) -> Judge = { DecisionJudge(client: $0) }
    ) -> Judge? {
        let cloudClient: OpenRouterClient? = {
            guard let client = remoteClient, !client.isLocalOpenAI else { return nil }
            return client
        }()
        let cleanGemini: String? = {
            guard let k = geminiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty else { return nil }
            return k
        }()
        let pref = provider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "auto"
        let cloudJudge: Judge? = {
            switch pref {
            case "openrouter":
                return cloudClient.map(makeRemote) ?? cleanGemini.map(makeGemini)
            case "gemini":
                return cleanGemini.map(makeGemini) ?? cloudClient.map(makeRemote)
            default:
                return cleanGemini.map(makeGemini) ?? cloudClient.map(makeRemote)
            }
        }()

        if preferLocal && localAvailable {
            let local = makeLocal()
            if let cloudJudge {
                return HybridJudge(local: local, remote: cloudJudge)
            }
            return local
        }

        if let cloudJudge {
            return cloudJudge
        }

        if localAvailable {
            return makeLocal()
        }

        return nil
    }

    public static func makeHealer(
        localAvailable: Bool = LocalFoundationJudge.isAvailable,
        makeLocal: () -> CandidateHealer = { LocalFoundationJudge() }
    ) -> CandidateHealer? {
        guard localAvailable else { return nil }
        return makeLocal()
    }

    /// Best-effort ~7 ms prewarm of the on-device `FoundationModels` session when available.
    public static func prewarmIfAvailable() async {
        guard LocalFoundationJudge.isAvailable else { return }
        await LocalFoundationJudge().prewarm()
    }
}
