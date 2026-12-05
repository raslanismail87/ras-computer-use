import Foundation
import RCUCore
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(FoundationModels)
import FoundationModels
#endif

/// On-device Apple `FoundationModels` (`SystemLanguageModel.default`) judge and safe selector healer.
/// Weak-linked against macOS 27.0+ (`#if canImport(FoundationModels)` + `@available(macOS 27.0, *)`)
/// so older macOS SDKs and runtimes compile cleanly and degrade to `.unavailable` / `nil`.
public final class LocalFoundationJudge: Judge, CandidateHealer, Sendable {
    public static let modelName = "apple/foundation-models-local"
    /// Cold first-call healing deadline (macOS 27 `LanguageModelSession` cold start is ~1.5–1.8 s).
    public static let coldHealDeadlineMs = 2_800

    private final class WarmTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var warmed = false
        var isWarm: Bool { lock.withLock { warmed } }
        func markWarm() { lock.withLock { warmed = true } }
    }

    public let deadlineSeconds: TimeInterval
    public let minConfidence: Double
    private let warmTracker = WarmTracker()

    public init(deadlineSeconds: TimeInterval = 4.0, minConfidence: Double = HealPolicy.minConfidence) {
        self.deadlineSeconds = deadlineSeconds
        self.minConfidence = minConfidence
    }

    /// True when the macOS 27+ on-device `SystemLanguageModel.default` is available on this machine.
    public static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 27.0, *) {
            return SystemLanguageModel.default.isAvailable
        }
        #endif
        return false
    }

    /// True when the on-device model is available and advertises `.vision` capability for image attachments.
    public static var supportsVision: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 27.0, *) {
            let model = SystemLanguageModel.default
            return model.isAvailable && model.capabilities.contains(.vision)
        }
        #endif
        return false
    }

    /// Prewarms the on-device `LanguageModelSession` (~7 ms) so the first judgement or heal is warm.
    public func prewarm() async {
        #if canImport(FoundationModels)
        if #available(macOS 27.0, *) {
            guard SystemLanguageModel.default.isAvailable else { return }
            let session = LanguageModelSession(model: SystemLanguageModel.default)
            session.prewarm()
        }
        #endif
    }

    // MARK: - Judge

    public func decide(state: [JudgeItem], questions: [Question], sessionId: String) async throws -> Verdict {
        guard !questions.isEmpty else {
            throw ModelError.invalidResponse("no question to decide")
        }
        #if canImport(FoundationModels)
        if #available(macOS 27.0, *) {
            return try await decideOnMacOS27(state: state, questions: questions)
        }
        #endif
        throw ModelError.unavailable("local FoundationModels requires macOS 27.0 or newer")
    }

    // MARK: - CandidateHealer

    public func pickCandidate(
        query: String,
        roleHint: String?,
        candidates: [HealCandidate],
        deadlineMs: Int
    ) async -> HealResult? {
        guard !candidates.isEmpty, deadlineMs > 0 else { return nil }
        #if canImport(FoundationModels)
        if #available(macOS 27.0, *) {
            return await pickCandidateOnMacOS27(
                query: query,
                roleHint: roleHint,
                candidates: candidates,
                deadlineMs: deadlineMs
            )
        }
        #endif
        return nil
    }
}

#if canImport(FoundationModels)

@available(macOS 27.0, *)
@Generable(description: "Yes/no judgement with calibrated confidence in [0, 1].")
private struct LocalYesNoOutput: Sendable {
    @Guide(description: "True if the answer is yes, false if the answer is no.")
    var yes: Bool

    @Guide(description: "Calibrated confidence from 0.0 to 1.0 that the answer is correct.", .range(0.0...1.0))
    var confidence: Double
}

@available(macOS 27.0, *)
@Generable(description: "Single choice selection from the listed option keys with calibrated confidence.")
private struct LocalChoiceOutput: Sendable {
    @Guide(description: "The exact option key from the provided list, or NONE if uncertain.")
    var choice: String

    @Guide(description: "Calibrated confidence from 0.0 to 1.0 that the chosen key is correct.", .range(0.0...1.0))
    var confidence: Double
}

@available(macOS 27.0, *)
@Generable(description: "Numeric score in [0, 1] with calibrated confidence.")
private struct LocalScoreOutput: Sendable {
    @Guide(description: "Score from 0.0 to 1.0 matching the rubric.", .range(0.0...1.0))
    var score: Double

    @Guide(description: "Calibrated confidence from 0.0 to 1.0.", .range(0.0...1.0))
    var confidence: Double
}

@available(macOS 27.0, *)
@Generable(description: "Single safe UI candidate selection for a missed selector.")
private struct LocalHealOutput: Sendable {
    @Guide(description: "0-based index of the single matching candidate, or -1 if uncertain or none match.")
    var candidateIndex: Int

    @Guide(description: "Calibrated confidence from 0.0 to 1.0 that this candidate is the exact intended control.", .range(0.0...1.0))
    var confidence: Double

    @Guide(description: "Brief explanation of why this candidate matches the query.")
    var reason: String
}

@available(macOS 27.0, *)
private extension LocalFoundationJudge {
    static let judgeInstructions = """
        You are a strict, calibrated macOS UI verification and visual grounding judge.
        Answer only from the provided text and images. Never guess: if the evidence is unclear or ambiguous,
        report a low confidence below 0.50.
        """

    static let healInstructions = """
        You are a conservative macOS UI selector healer.
        Pick the single 0-based candidate index that unmistakably matches the requested control query
        (allowing minor wording differences, localization, or punctuation).
        If no candidate clearly matches or multiple candidates are ambiguous, return candidateIndex = -1
        with low confidence.
        """

    func decideOnMacOS27(state: [JudgeItem], questions: [Question]) async throws -> Verdict {
        let model = SystemLanguageModel.default
        guard model.isAvailable else {
            throw ModelError.unavailable("SystemLanguageModel.default is not available")
        }

        let hasImages = state.contains {
            if case .jpeg = $0 { return true }
            return false
        }
        if hasImages && !model.capabilities.contains(.vision) {
            throw ModelError.unavailable("local FoundationModels does not support .vision on this device")
        }

        let clock = ContinuousClock()
        let start = clock.now
        let baseParts = try buildPromptParts(from: state)
        let deadlineNs = max(1, Int64(deadlineSeconds * 1_000_000_000))

        return try await runWithDeadline(nanoseconds: deadlineNs) {
            var answers: [String: Answer] = [:]
            var totalInput = 0
            var totalOutput = 0
            let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 128)

            for question in questions {
                let session = LanguageModelSession(model: model, instructions: Self.judgeInstructions)
                let questionPrompt = Prompt(baseParts + [Prompt(Self.formatQuestion(question))])

                switch question.kind {
                case .yesNo:
                    let resp = try await session.respond(to: questionPrompt, generating: LocalYesNoOutput.self, options: options)
                    totalInput += resp.usage.input.totalTokenCount
                    totalOutput += resp.usage.output.totalTokenCount
                    let conf = Self.clampUnit(resp.content.confidence)
                    guard conf >= self.minConfidence else {
                        throw ModelError.unavailable("local judge uncertain on yes/no '\(question.name)' (confidence \(String(format: "%.2f", conf)))")
                    }
                    let pYes = resp.content.yes ? conf : (1.0 - conf)
                    answers[question.name] = .yesNo(pYes)

                case .choice(let choices):
                    let resp = try await session.respond(to: questionPrompt, generating: LocalChoiceOutput.self, options: options)
                    totalInput += resp.usage.input.totalTokenCount
                    totalOutput += resp.usage.output.totalTokenCount
                    let conf = Self.clampUnit(resp.content.confidence)
                    let chosen = resp.content.choice.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard choices[chosen] != nil, conf >= self.minConfidence else {
                        throw ModelError.unavailable("local judge uncertain on choice '\(question.name)' (got '\(chosen)', confidence \(String(format: "%.2f", conf)))")
                    }
                    answers[question.name] = .choice(chosen, probabilities: [chosen: conf], confidence: conf)

                case .score:
                    let resp = try await session.respond(to: questionPrompt, generating: LocalScoreOutput.self, options: options)
                    totalInput += resp.usage.input.totalTokenCount
                    totalOutput += resp.usage.output.totalTokenCount
                    let conf = Self.clampUnit(resp.content.confidence)
                    guard conf >= self.minConfidence else {
                        throw ModelError.unavailable("local judge uncertain on score '\(question.name)' (confidence \(String(format: "%.2f", conf)))")
                    }
                    let score = Self.clampUnit(resp.content.score)
                    answers[question.name] = .score(score, probabilities: [:], confidence: conf)
                }
            }

            let elapsed = start.duration(to: clock.now)
            let latencyMs = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
            let usage = ModelUsage(
                model: Self.modelName,
                latencyMs: latencyMs,
                inputTokens: totalInput,
                outputTokens: totalOutput,
                cost: 0,
                costReported: true
            )
            return Verdict(answers: answers, usage: usage)
        }
    }

    func pickCandidateOnMacOS27(
        query: String,
        roleHint: String?,
        candidates: [HealCandidate],
        deadlineMs: Int
    ) async -> HealResult? {
        let model = SystemLanguageModel.default
        guard model.isAvailable else { return nil }

        let promptText = Self.formatHealPrompt(query: query, roleHint: roleHint, candidates: candidates)
        let effectiveDeadlineMs = warmTracker.isWarm ? deadlineMs : max(deadlineMs, Self.coldHealDeadlineMs)
        let deadlineNs = Int64(effectiveDeadlineMs) * 1_000_000

        do {
            let output: LocalHealOutput = try await runWithDeadline(nanoseconds: deadlineNs) {
                let session = LanguageModelSession(model: model, instructions: Self.healInstructions)
                let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 128)
                let resp = try await session.respond(to: promptText, generating: LocalHealOutput.self, options: options)
                return resp.content
            }
            warmTracker.markWarm()

            let idx = output.candidateIndex
            let conf = Self.clampUnit(output.confidence)
            guard (0..<candidates.count).contains(idx), conf >= max(minConfidence, HealPolicy.minConfidence) else {
                return nil
            }
            let picked = candidates[idx]
            let reason = output.reason.trimmingCharacters(in: .whitespacesAndNewlines)
            let result = HealResult(
                candidateIndex: idx,
                originalQuery: query,
                resolvedRef: picked.ref,
                resolvedLabel: picked.label,
                confidence: conf,
                reason: reason.isEmpty ? "matched '\(picked.label)'" : reason
            )
            return HealPolicy.accepts(result, candidateCount: candidates.count) ? result : nil
        } catch {
            return nil
        }
    }

    func buildPromptParts(from state: [JudgeItem]) throws -> [Prompt] {
        var parts: [Prompt] = []
        parts.reserveCapacity(state.count)
        for item in state {
            switch item {
            case .text(let text):
                parts.append(Prompt(text))
            case .jpeg(let data):
                guard let cgImage = Self.decodeCGImage(from: data) else {
                    throw ModelError.invalidResponse("failed to decode JPEG image for local judge")
                }
                parts.append(Prompt(Attachment(cgImage)))
            }
        }
        return parts
    }

    static func decodeCGImage(from data: Data) -> CGImage? {
        #if canImport(ImageIO) && canImport(CoreGraphics)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
        #else
        return nil
        #endif
    }

    static func formatQuestion(_ question: Question) -> String {
        switch question.kind {
        case .yesNo:
            return "Question (\(question.name)): \(question.instructions)\nRespond with yes/no and calibrated confidence."
        case .choice(let options):
            let lines = options.keys.sorted().map { key in
                "- \(key): \(options[key] ?? "")"
            }.joined(separator: "\n")
            return """
                Question (\(question.name)): \(question.instructions)
                Valid option keys:
                \(lines)
                Respond with the single matching option key (or NONE if uncertain) and calibrated confidence.
                """
        case .score(let levels):
            let rubric = levels.enumerated().map { "\($0.offset): \($0.element)" }.joined(separator: "\n")
            return """
                Question (\(question.name)): \(question.instructions)
                Rubric:
                \(rubric)
                Respond with a score in [0.0, 1.0] and calibrated confidence.
                """
        }
    }

    static func formatHealPrompt(query: String, roleHint: String?, candidates: [HealCandidate]) -> String {
        let roleLine = roleHint.map { "Expected role: \($0)\n" } ?? ""
        let list = candidates.map { c in
            var parts = ["[\(c.index)] ref=\(c.ref) role=\(c.role) label=\"\(c.label)\""]
            if let id = c.identifier, !id.isEmpty { parts.append("id=\"\(id)\"") }
            if let container = c.container, !container.isEmpty { parts.append("in=\"\(container)\"") }
            return parts.joined(separator: " ")
        }.joined(separator: "\n")
        return """
            Requested control query: "\(query)"
            \(roleLine)Safe candidates:
            \(list)
            Return the 0-based index of the single matching candidate, or -1 if uncertain.
            """
    }

    static func clampUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(1.0, max(0.0, value))
    }

    func runWithDeadline<T: Sendable>(
        nanoseconds: Int64,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(1, nanoseconds)))
                throw ModelError.timeout("local FoundationModels judge exceeded deadline")
            }
            guard let first = try await group.next() else {
                throw ModelError.timeout("local FoundationModels judge produced no result")
            }
            group.cancelAll()
            return first
        }
    }
}

#endif
