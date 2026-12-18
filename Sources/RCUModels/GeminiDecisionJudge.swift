import Foundation
import RCUCore

/// Native multimodal `Judge` backed by the Google Gemini Decisions API (`POST /v1beta/decisions`, `gemini-decision-2`).
/// Evaluates 1–1,000 independent `noul` (yes/no in `[0, 1]`), `choice`, and `score` (clustering `confidence`)
/// questions over shared text and JPEG inputs in a single prefill pass with 0 output tokens.
///
/// Key `gemini-decision-2` contract details:
/// - `noul` spans the full `[0, 1]` range (no `[0.01, 0.99]` clamping).
/// - `score` `confidence` measures how tightly probability mass clusters around `score` (not `max(probabilities)`).
/// - `resolution` (`low`, `medium`, `high`, `ultra_high`) is image-only (`ultra_high` is rejected on video/PDF).
/// - The API key is sent strictly in the `x-goog-api-key` header (never in the URL, logs, or telemetry).
public final class GeminiDecisionJudge: Judge, @unchecked Sendable {
    public static let defaultModel = "gemini-decision-2"
    public static let apiVersion = "v1beta"
    public static let defaultHost = "generativelanguage.googleapis.com"
    public static let maxQuestionsPerRequest = 1_000
    public static let modelVariable = "RCU_GEMINI_DECISION_MODEL"
    public static let resolutionVariable = "RCU_GEMINI_DECISION_RESOLUTION"

    public enum ImageResolution: String, Codable, Hashable, Sendable, CaseIterable {
        case low
        case medium
        case high
        case ultraHigh = "ultra_high"

        public static func parse(_ raw: String?) -> ImageResolution? {
            guard let raw else { return nil }
            let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "_")
            return ImageResolution(rawValue: norm)
        }
    }

    public typealias HTTPTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public let model: String
    public let baseHost: String
    public let deadline: TimeInterval
    public let imageResolution: ImageResolution?
    private let apiKey: String
    private let remoteImages: Bool
    private let transport: HTTPTransport
    private let telemetry: Telemetry?

    public init(
        apiKey: String,
        model: String = GeminiDecisionJudge.defaultModel,
        baseHost: String = GeminiDecisionJudge.defaultHost,
        deadline: TimeInterval = 3.0,
        imageResolution: ImageResolution? = nil,
        remoteImages: Bool = !DecisionScreenChecker.remoteImagesDisabled,
        telemetry: Telemetry? = .shared,
        transport: HTTPTransport? = nil
    ) {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = trimmedModel.isEmpty ? Self.defaultModel : trimmedModel
        let trimmedHost = baseHost.trimmingCharacters(in: .whitespacesAndNewlines)
        self.baseHost = trimmedHost.isEmpty ? Self.defaultHost : trimmedHost
        self.deadline = max(0.05, deadline)
        self.imageResolution = imageResolution
        self.remoteImages = remoteImages
        self.telemetry = telemetry
        self.transport = transport ?? Self.defaultTransport
    }

    private static let sharedSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpShouldSetCookies = false
        return URLSession(configuration: cfg)
    }()

    private static let defaultTransport: HTTPTransport = { request in
        try await sharedSession.data(for: request)
    }

    public func endpointURL() throws -> URL {
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = baseHost
        comps.path = "/\(Self.apiVersion)/decisions"
        guard let url = comps.url else {
            throw ModelError.unavailable("failed to build Gemini Decisions API URL")
        }
        return url
    }

    /// Builds the `POST /v1beta/decisions` JSON request payload.
    public static func body(model: String, state: [JudgeItem], questions: [Question],
                            imageResolution: ImageResolution? = nil) throws -> [String: Any] {
        guard !questions.isEmpty else {
            throw ModelError.invalidResponse("decisions request requires at least one question")
        }
        guard questions.count <= maxQuestionsPerRequest else {
            throw ModelError.invalidResponse("decisions request exceeded \(maxQuestionsPerRequest) questions")
        }
        var blocks: [[String: Any]] = []
        blocks.reserveCapacity(state.count)
        for item in state {
            switch item {
            case .text(let t):
                blocks.append(["type": "text", "text": t])
            case .jpeg(let data):
                var block: [String: Any] = [
                    "type": "image",
                    "data": data.base64EncodedString(),
                    "mime_type": "image/jpeg",
                ]
                if let res = imageResolution {
                    block["resolution"] = res.rawValue
                }
                blocks.append(block)
            }
        }
        var qs: [String: Any] = [:]
        for q in questions {
            switch q.kind {
            case .yesNo:
                qs[q.name] = ["type": "noul", "instructions": q.instructions]
            case .choice(let options):
                qs[q.name] = ["type": "choice", "instructions": q.instructions, "criteria": options]
            case .score(let levels):
                qs[q.name] = ["type": "score", "instructions": q.instructions, "criteria": levels]
            }
        }
        return ["model": model, "input": blocks, "questions": qs]
    }

    /// Parses a Gemini Decisions API JSON response into typed `Answer`s and usage token counts.
    public static func parse(_ json: [String: Any], questions: [Question]) throws -> (answers: [String: Answer], inputTokens: Int, outputTokens: Int) {
        let answers = try DecisionJudge.parse(json, questions: questions)
        let usage = json["usage"] as? [String: Any]
        let inputTokens = (usage?["total_input_tokens"] as? NSNumber)?.intValue
            ?? (usage?["total_tokens"] as? NSNumber)?.intValue ?? 0
        let outputTokens = (usage?["total_output_tokens"] as? NSNumber)?.intValue ?? 0
        return (answers, max(0, inputTokens), max(0, outputTokens))
    }

    public func decide(state: [JudgeItem], questions: [Question], sessionId: String) async throws -> Verdict {
        guard !apiKey.isEmpty else {
            throw ModelError.unavailable("GEMINI_API_KEY is empty")
        }
        let imageCount = state.reduce(0) { acc, item in
            if case .jpeg = item { return acc + 1 }
            return acc
        }
        if !remoteImages, imageCount > 0 {
            throw ModelError.unavailable("remote images are disabled by RCU_NO_REMOTE_IMAGES")
        }

        let payload = try Self.body(model: model, state: state, questions: questions, imageResolution: imageResolution)
        let encoded = try JSONSerialization.data(withJSONObject: payload, options: [])
        var request = URLRequest(url: try endpointURL())
        request.httpMethod = "POST"
        request.timeoutInterval = deadline
        request.httpBody = encoded
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        let started = DispatchTime.now()
        func elapsedMs() -> Double {
            Double(DispatchTime.now().uptimeNanoseconds &- started.uptimeNanoseconds) / 1e6
        }
        func recordTelemetry(outcome: String, status: Int?, inputTokens: Int = 0, outputTokens: Int = 0) {
            telemetry?.record(Telemetry.Record(
                ts: Date(), model: model, purpose: "judge.gemini",
                latencyMs: elapsedMs(), inputTokens: inputTokens, outputTokens: outputTokens,
                cost: nil, outcome: outcome, status: status, reusedConnection: nil, attempt: 1
            ))
        }

        let data: Data
        let response: URLResponse
        do {
            try Task.checkCancellation()
            let ns = Deadline.clampedNanoseconds(ms: max(50, Int((deadline * 1000.0).rounded(.up))), maxMs: 120_000)
            let req = request
            let tx = transport
            let timeoutSec = self.deadline
            (data, response) = try await Deadline.raceThrowing(
                nanoseconds: ns,
                timeoutError: ModelError.timeout("Gemini Decisions API timed out after \(String(format: "%.2fs", timeoutSec))")
            ) {
                try await tx(req)
            }
        } catch is CancellationError {
            recordTelemetry(outcome: "cancelled", status: nil)
            throw CancellationError()
        } catch let err as ModelError {
            recordTelemetry(outcome: "timeout", status: nil)
            throw err
        } catch {
            if Task.isCancelled {
                recordTelemetry(outcome: "cancelled", status: nil)
                throw CancellationError()
            }
            let safe = Secrets.redact(String(describing: error), key: apiKey)
            recordTelemetry(outcome: "network_error", status: nil)
            throw ModelError.unavailable("Gemini Decisions API request failed: \(safe)")
        }

        guard let http = response as? HTTPURLResponse else {
            recordTelemetry(outcome: "invalid_response", status: nil)
            throw ModelError.invalidResponse("Gemini Decisions API returned a non-HTTP response")
        }
        let status = http.statusCode
        if status == 401 || status == 403 {
            recordTelemetry(outcome: "unauthorized", status: status)
            throw ModelError.unauthorized
        }
        guard (200...299).contains(status) else {
            let rawBody = String(data: data.prefix(512), encoding: .utf8) ?? ""
            let safe = Secrets.redact(rawBody, key: apiKey)
            recordTelemetry(outcome: "http_\(status)", status: status)
            throw ModelError.unavailable("Gemini Decisions API HTTP \(status): \(safe)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            recordTelemetry(outcome: "invalid_json", status: status)
            throw ModelError.invalidResponse("Gemini Decisions API returned invalid JSON")
        }
        do {
            let parsed = try Self.parse(json, questions: questions)
            let ms = elapsedMs()
            recordTelemetry(outcome: "ok", status: status, inputTokens: parsed.inputTokens, outputTokens: parsed.outputTokens)
            // Gemini Decisions API reports token counts but not dollar cost, so `costReported` remains `false`.
            let usage = ModelUsage(
                model: model, latencyMs: ms,
                inputTokens: parsed.inputTokens, outputTokens: parsed.outputTokens,
                cost: 0, costReported: false
            )
            return Verdict(answers: parsed.answers, usage: usage)
        } catch {
            recordTelemetry(outcome: "parse_error", status: status)
            throw error
        }
    }
}

/// Fast single-pass visual critic over any `Judge` (designed for `gemini-decision-2`'s parallel multi-question prefill):
/// evaluates whether a cursor micro-action landed cleanly, rates visual quality on a 0–3 rubric, and recommends
/// `keep`, a directional nudge, or `undo_and_retry` in one request with 0 output tokens.
public struct ActionCritic: Sendable {
    public enum Recommendation: String, Codable, Hashable, Sendable, CaseIterable {
        case keep
        case nudgeLeft = "nudge_left"
        case nudgeRight = "nudge_right"
        case nudgeUp = "nudge_up"
        case nudgeDown = "nudge_down"
        case undoAndRetry = "undo_and_retry"
    }

    public struct Critique: Equatable, Sendable {
        public var landedProbability: Double
        /// Expected score on the 0...3 rubric (`0` = clearly wrong/off-target, `3` = exact/clean).
        public var qualityScore: Double
        /// Clustering confidence around `qualityScore` (on `gemini-decision-2`).
        public var qualityConfidence: Double
        public var recommendation: Recommendation
        public var recommendationConfidence: Double
        public var latencyMs: Double

        public init(landedProbability: Double, qualityScore: Double, qualityConfidence: Double,
                    recommendation: Recommendation, recommendationConfidence: Double, latencyMs: Double) {
            self.landedProbability = landedProbability
            self.qualityScore = qualityScore
            self.qualityConfidence = qualityConfidence
            self.recommendation = recommendation
            self.recommendationConfidence = recommendationConfidence
            self.latencyMs = latencyMs
        }

        /// True when the action is strongly judged to have missed or degraded the target and should be undone.
        public var shouldUndo: Bool {
            if recommendation == .undoAndRetry && recommendationConfidence >= 0.65 { return true }
            return landedProbability <= 0.25 && qualityScore < 1.0 && qualityConfidence >= 0.55
        }

        /// Compact one-line summary suitable for `act(critic:)` responses.
        public func summaryLine(undone: Bool) -> String {
            let suffix = undone ? " -> auto-undid (cmd+z)" : ""
            return String(format: "critic: landed=%.2f quality=%.2f/3 (conf=%.2f) next=%@ (conf=%.2f, %.0f ms)%@",
                          landedProbability, qualityScore, qualityConfidence,
                          recommendation.rawValue, recommendationConfidence, latencyMs, suffix)
        }
    }

    public let judge: any Judge

    public init(judge: any Judge) {
        self.judge = judge
    }

    /// Evaluates an `after` (and optional `before`) foveated JPEG crop against a concise plain-language `intent`.
    public func evaluate(before: Data? = nil, after: Data, intent: String, sessionId: String) async throws -> Critique {
        var state: [JudgeItem] = [.text("Evaluate the pointer action for intent: \(intent)")]
        if let before {
            state.append(.text("Before the action:"))
            state.append(.jpeg(before))
        }
        state.append(.text(before != nil ? "After the action:" : "Current close-up around the pointer:"))
        state.append(.jpeg(after))

        let questions: [Question] = [
            .yesNo("landed", "Did the pointer action or stroke cleanly accomplish the stated intent without obvious miss or artifact?"),
            .choice("next_step", "What single follow-up best fits the current close-up?", [
                Recommendation.keep.rawValue: "Accurate and clean; keep the result and move on.",
                Recommendation.nudgeLeft.rawValue: "Close, but shifted slightly right; nudge left.",
                Recommendation.nudgeRight.rawValue: "Close, but shifted slightly left; nudge right.",
                Recommendation.nudgeUp.rawValue: "Close, but shifted slightly low; nudge up.",
                Recommendation.nudgeDown.rawValue: "Close, but shifted slightly high; nudge down.",
                Recommendation.undoAndRetry.rawValue: "Missed target, wrong shape, or unwanted artifact; undo and retry.",
            ]),
            .score("quality", "Rate the visual accuracy and cleanliness of the action relative to the intent.", [
                "Off-target, broken, or clear unwanted artifact.",
                "Partially on-target with noticeable misalignment or roughness.",
                "Good alignment and clean execution with only minor flaw.",
                "Exact, clean, and natural result matching the intent.",
            ]),
        ]

        let verdict = try await judge.decide(state: state, questions: questions, sessionId: sessionId)
        guard case .yesNo(let pLanded) = verdict.answers["landed"],
              case .choice(let rawRec, _, let recConf) = verdict.answers["next_step"],
              let rec = Recommendation(rawValue: rawRec),
              case .score(let qScore, _, let qConf) = verdict.answers["quality"] else {
            throw ModelError.invalidResponse("ActionCritic received incomplete typed answers")
        }
        return Critique(
            landedProbability: pLanded,
            qualityScore: qScore,
            qualityConfidence: qConf,
            recommendation: rec,
            recommendationConfidence: recConf,
            latencyMs: verdict.usage.latencyMs
        )
    }

    /// True when any step (including nested `if`/`ensure` branches or handlers) performs a mutating pointer action
    /// (`draw`, `drag`, `click`, `dclick`, `rclick`) that makes `cmd+z` auto-undo safe to consider.
    public static func containsMutatingPointerAction(_ program: Program) -> Bool {
        func hasMutating(_ steps: [Step]) -> Bool {
            for step in steps {
                switch step.action {
                case .draw, .drag, .click, .dclick, .rclick:
                    return true
                default:
                    if let branch = step.branchSteps, hasMutating(branch) { return true }
                }
            }
            return false
        }
        return hasMutating(program.steps) || hasMutating(program.handlers.flatMap(\.steps))
    }

    /// Shared post-`act` visual critic hook used by both `RCUBackend` and `KernelXPCServer`.
    /// Evaluates `afterJPEG` against `intent` under the active `privacy` policy and sends `cmd+z` on `target`
    /// only when `shouldUndo` holds, a mutating pointer action ran, and the enclosing `OperationContext` is live.
    public static func evaluateAfterAct(
        intent: String,
        result: GoalResult,
        program: Program,
        afterJPEG: Data?,
        appName: String?,
        delivery: DeliveryPreference,
        privacy: PrivacyPolicy,
        noRemoteImages: Bool = DecisionScreenChecker.remoteImagesDisabled,
        judge: (any Judge)?,
        desktop: any DesktopIO,
        sessionId: String
    ) async -> String {
        guard result.status == .completed || result.status == .succeeded else {
            return "critic: skipped (run \(result.status.rawValue))"
        }
        guard privacy.disclosure == .full else {
            return "critic: skipped (structural disclosure)"
        }
        guard OperationContext.current?.signal.isRevoked != true && !Task.isCancelled else {
            return "critic: skipped (cancelled)"
        }
        guard let jpeg = afterJPEG, !jpeg.isEmpty else {
            return "critic: skipped (no after image)"
        }
        guard let judge else {
            return "critic: skipped (no judge configured)"
        }
        let isLocal = judge is LocalFoundationJudge
        if !privacy.allowsRemoteInference && !isLocal {
            return "critic: skipped (local_only privacy policy)"
        }
        if noRemoteImages && !isLocal {
            return "critic: skipped (RCU_NO_REMOTE_IMAGES)"
        }
        let critique: Critique
        do {
            critique = try await ActionCritic(judge: judge).evaluate(after: jpeg, intent: intent, sessionId: sessionId)
        } catch {
            return "critic: error (\(error))"
        }
        var undone = false
        if critique.shouldUndo,
           result.pointerBounds != nil,
           containsMutatingPointerAction(program),
           OperationContext.current?.signal.isRevoked != true,
           !Task.isCancelled,
           let target = try? await desktop.resolveApp(appName) {
            _ = try? await desktop.perform(.key(KeyCombo(key: "z", modifiers: [.command])),
                                           on: target, preference: delivery, window: nil)
            undone = true
        }
        return critique.summaryLine(undone: undone)
    }
}
