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
            let suffix = undone ? " -> auto-undid (verified)" : ""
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

    public struct EvaluationOutcome: Sendable {
        public let note: String
        public var attemptedUndo = false
        public var verifiedUndo = false
        public var replacementImage: Data?
        public var replacementDiff: VisualDiffSummary?

        public func apply(to result: inout GoalResult, engine: TaskEngine, image: inout Data?, diff: inout VisualDiffSummary?) {
            result.criticNote = note
            guard attemptedUndo else { return }
            if let pid = result.lastDrawAppPid { engine.invalidateShown(pid: pid) }
            result.observation = nil
            if result.status == .succeeded {
                result.status = .needsHelp
                result.summary = "Checks predated the undo attempt. Inspect the current state."
                result.verification = .unverified
            }
            image = replacementImage
            diff = replacementDiff
        }
    }

    public static func configuredJudge(privacy: PrivacyPolicy, noRemoteImages: Bool,
                                       remoteClient: @autoclosure () -> OpenRouterClient?) -> (any Judge)? {
        guard privacy.disclosure == .full else { return nil }
        if privacy.allowsRemoteInference && !noRemoteImages {
            return JudgeFactory.makeConfiguredJudge(remoteClient: remoteClient())
        }
        return LocalFoundationJudge.isAvailable ? LocalFoundationJudge() : nil
    }

    private static func matches(_ live: ScreenRect, _ expected: ScreenRect) -> Bool {
        abs(live.x - expected.x) <= 2 && abs(live.y - expected.y) <= 2
            && abs(live.width - expected.width) <= 2 && abs(live.height - expected.height) <= 2
    }

    public static func evaluateAfterAct(
        intent: String, result: GoalResult, capture: CriticCapture?, appName: String?,
        delivery: DeliveryPreference, privacy: PrivacyPolicy,
        noRemoteImages: Bool = DecisionScreenChecker.remoteImagesDisabled,
        judge: (any Judge)?, desktop: any DesktopIO, safety: SafetyGate, sessionId: String,
        remainingMs: @escaping @Sendable () -> Int
    ) async -> EvaluationOutcome {
        func skip(_ reason: String) -> EvaluationOutcome { .init(note: "critic: skipped (\(reason))") }
        guard result.status == .completed || result.status == .succeeded else { return skip("run \(result.status.rawValue)") }
        guard privacy.disclosure == .full else { return skip("structural disclosure") }
        guard let judge else { return skip("no judge configured") }
        if !(judge is LocalFoundationJudge) {
            guard privacy.allowsRemoteInference else { return skip("local_only privacy policy") }
            guard !noRemoteImages else { return skip("RCU_NO_REMOTE_IMAGES") }
        }
        guard let capture, !safety.isDenied(capture.app) else { return skip("no clean capture") }
        let signal = OperationContext.current?.signal
        func read<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
            try OperationContext.checkLive()
            let ms = remainingMs()
            guard ms > 0 else { throw DesktopError.failed("budget exhausted") }
            return try await Deadline.raceThrowing(nanoseconds: Deadline.clampedNanoseconds(ms: ms),
                                                   timeoutError: DesktopError.failed("budget exhausted"), body)
        }
        @Sendable func jpeg(_ frame: CapturedImage) throws -> Data {
            let bytes = try desktop.encodeJPEG(frame, maxSide: 640, quality: 0.8)
            guard !bytes.isEmpty else { throw DesktopError.failed("no clean image") }
            return bytes
        }
        let after: CapturedImage
        let critique: Critique
        let difference: (distance: Double, changedPixels: Int)?
        do {
            let target = try await read { try await desktop.resolveApp(appName) }
            guard target.pid == capture.app.pid, !safety.isDenied(target) else { return skip("app changed") }
            after = try await read(capture.fresh)
            difference = capture.before.flatMap { after.rgbDifference(from: $0, inside: result.lastStrokeBounds?.insetBy(-2)) }
            let beforeJPEG = try difference == nil ? nil : capture.before.map(jpeg)
            let afterJPEG = try jpeg(after)
            critique = try await read {
                try await ActionCritic(judge: judge).evaluate(before: beforeJPEG, after: afterJPEG, intent: intent, sessionId: sessionId)
            }
        } catch {
            if signal?.isRevoked == true || Task.isCancelled { return skip("cancelled") }
            return .init(note: "critic: error (\(error))")
        }

        let summary = critique.summaryLine(undone: false)
        func advisory(_ reason: String) -> EvaluationOutcome { .init(note: "\(summary) (advisory-only: \(reason))") }
        guard critique.shouldUndo else { return .init(note: summary) }
        guard result.executedOtherMutatingCount == 0 else { return advisory("mixed/non-draw actions") }
        guard result.executedDrawStrokeCount == 1 else { return advisory("\(result.executedDrawStrokeCount) strokes") }
        guard !result.hasUncertainReceipt else { return advisory("uncertain receipt") }
        guard let before = capture.before, let difference, difference.changedPixels > 0,
              result.lastStrokeBounds != nil else { return advisory("no measured mark change") }
        guard let signal, !signal.isRevoked, !Task.isCancelled else { return advisory("cancelled or no operation") }
        guard let id = result.lastDrawWindowId, id != 0, id == capture.windowId,
              let pid = result.lastDrawAppPid, pid == capture.app.pid, let frame = capture.windowFrame else {
            return advisory("window changed")
        }
        let target: AppRef
        do {
            target = try await read { try await desktop.resolveApp(appName) }
            guard target.pid == pid, !safety.isDenied(target) else { return advisory("app changed") }
            let undo = Step(id: 0, action: .key, text: "cmd+z")
            let menu = try await read { try await desktop.menuIndex(target) }
            guard safety.classify(.init(step: undo, app: target, menu: menu)) == nil else {
                return advisory("undo refused")
            }
            guard let header = try await read({ await desktop.windowHeaderCheck(target) }),
                  header.focusedWindowId == id, !header.hasDialogOrSheet,
                  let window = header.windows.first(where: { $0.windowId == id && $0.isFocused }),
                  window.placement == nil, !window.isDialogOrSheet,
                  let live = window.frame, matches(live, frame) else { return advisory("window changed") }
            if let canvas = result.lastDrawCanvasFrame, canvas.windowId != id || !matches(live, canvas.windowFrame) {
                return advisory("canvas window changed")
            }
        } catch {
            return advisory("target check failed")
        }
        guard !signal.isRevoked, !Task.isCancelled else { return advisory("cancelled") }
        guard remainingMs() > 0 else { return advisory("budget exhausted") }
        guard !capture.interrupted() else { return advisory("user input") }
        let validate: @Sendable () throws -> Void = {
            try signal.check()
            guard !Task.isCancelled, remainingMs() > 0, !capture.interrupted() else {
                throw DesktopError.cancelled("undo interrupted")
            }
        }
        var failure: String?
        do {
            _ = try await DeliveryHints.$rollbackGuard.withValue(validate) {
                try validate()
                return try await desktop.perform(.key(KeyCombo(key: "z", modifiers: [.command])),
                                                 on: target, preference: delivery, window: id)
            }
        } catch {
            failure = "undo_failed: \(error)"
        }
        await desktop.settle(target)
        let post = try? await read(capture.fresh)
        let replacement = post.flatMap { try? jpeg($0) }
        let verified: Bool
        if failure == nil, !capture.interrupted(), let post, let restored = post.rgbDifference(from: before),
           let movement = post.rgbDifference(from: after), movement.distance > 0 {
            verified = restored.distance < difference.distance * 0.7
        } else {
            verified = false
        }
        let note = verified ? critique.summaryLine(undone: true) : "\(summary) (\(failure ?? "undo_unverified"))"
        let diff = replacement == nil ? nil : VisualDiffSummary(
            changedFraction: 0, changedPixels: 0, meanDeltaE: 0, windowBox: capture.roi,
            cropped: capture.roi.area < 0.99, label: "fovea", measured: false
        )
        return EvaluationOutcome(note: note, attemptedUndo: true, verifiedUndo: verified,
                                 replacementImage: replacement, replacementDiff: diff)
    }
}
