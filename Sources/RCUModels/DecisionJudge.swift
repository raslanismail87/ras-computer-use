import Foundation
import RCUCore

/// Typed judgements over text and screenshots through OpenRouter's Decisions API. A request goes to `primaryModel` when
/// it carries no more images than that model takes, and to `fallbackModel` when it carries more, while the primary is
/// held back, or when the primary fails. Compared on the same requests, the primary gave no confidently wrong answer
/// where the fallback did, at the same latency and lower cost.
public final class DecisionJudge: Judge, @unchecked Sendable {
    public static let primaryModel = "nace-ai/drex-max"
    /// Its provider refuses a request with more images.
    public static let primaryMaxImages = 4
    public static let fallbackModel = "openai/gpt-6-luna-decisions"
    /// Kept back from the primary for the fallback when the deadline leaves the primary `primaryFloor` besides; the
    /// fallback answers within 0.8 s nine times in ten.
    static let fallbackReserve: TimeInterval = 1
    static let primaryFloor: TimeInterval = 1
    /// Less time than this is not worth a fallback request.
    static let fallbackFloor: TimeInterval = 0.3
    private let client: OpenRouterClient
    private let deadline: TimeInterval
    private let hedge: Bool
    private let remoteImages: Bool

    public init(client: OpenRouterClient, deadline: TimeInterval = 3, hedge: Bool = true,
                remoteImages: Bool = !DecisionScreenChecker.remoteImagesDisabled) {
        self.client = client
        self.deadline = deadline
        self.hedge = hedge
        self.remoteImages = remoteImages
    }

    static func body(state: [JudgeItem], questions: [Question]) -> [String: Any] {
        let items: [Any] = state.map { item -> Any in
            switch item {
            case .text(let t): return t
            case .jpeg(let data): return ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + data.base64EncodedString()]]
            }
        }
        var qs: [String: Any] = [:]
        for q in questions {
            switch q.kind {
            case .yesNo: qs[q.name] = ["type": "noul", "instructions": q.instructions]
            case .choice(let options): qs[q.name] = ["type": "choice", "instructions": q.instructions, "criteria": options]
            case .score(let levels): qs[q.name] = ["type": "score", "instructions": q.instructions, "criteria": levels]
            }
        }
        return ["state": items, "questions": qs]
    }

    static func parse(_ json: [String: Any], questions: [Question]) throws -> [String: Answer] {
        guard let answers = json["answers"] as? [String: Any] else { throw ModelError.invalidResponse("no answers") }
        var out: [String: Answer] = [:]
        for q in questions {
            guard let a = answers[q.name] as? [String: Any], let type = a["type"] as? String else {
                throw ModelError.invalidResponse("missing answer \(q.name)")
            }
            // Probabilities and confidence must be real probabilities; anything else is no evidence at all.
            func unit(_ v: Any?) -> Double? {
                guard let d = (v as? NSNumber)?.doubleValue, d.isFinite, (0...1).contains(d) else { return nil }
                return d
            }
            func probs() throws -> [String: Double] {
                guard let raw = a["probabilities"] as? [String: Any] else { return [:] }
                var out: [String: Double] = [:]
                for (k, v) in raw {
                    guard let d = unit(v) else { throw ModelError.invalidResponse("probability of \(k) is not in [0, 1]") }
                    out[k] = d
                }
                return out
            }
            func confidence() throws -> Double {
                guard let raw = a["confidence"] else { return 0 }
                guard let c = unit(raw) else { throw ModelError.invalidResponse("confidence is not in [0, 1]") }
                return c
            }
            switch type {
            case "noul":
                guard let p = (a["noul"] as? NSNumber)?.doubleValue, p.isFinite, p >= 0, p <= 1 else { throw ModelError.invalidResponse("bad noul") }
                out[q.name] = .yesNo(p)
            case "choice":
                guard let c = a["choice"] as? String else { throw ModelError.invalidResponse("bad choice") }
                if case .choice(let options) = q.kind, options[c] == nil { throw ModelError.invalidResponse("choice outside options") }
                out[q.name] = .choice(c, probabilities: try probs(), confidence: try confidence())
            case "score":
                guard let s = (a["score"] as? NSNumber)?.doubleValue, s.isFinite else { throw ModelError.invalidResponse("bad score") }
                out[q.name] = .score(s, probabilities: try probs(), confidence: try confidence())
            default:
                throw ModelError.invalidResponse("refusal or unknown answer type for \(q.name)")
            }
        }
        return out
    }

    public func decide(state: [JudgeItem], questions: [Question], sessionId: String) async throws -> Verdict {
        let images = state.filter { if case .jpeg = $0 { return true } else { return false } }.count
        // Every image request passes here (`ask`, visual checks, grounding), so the switch is enforced here.
        if !remoteImages, images > 0 {
            throw ModelError.unavailable("remote images are disabled by RCU_NO_REMOTE_IMAGES")
        }
        let body = Self.body(state: state, questions: questions)
        let end = Date().addingTimeInterval(deadline)
        guard images <= Self.primaryMaxImages, !client.holds(Self.primaryModel) else {
            return try await ask(Self.fallbackModel, body, questions, purpose: "judge", until: end)
        }
        let reserve = deadline - Self.fallbackReserve >= Self.primaryFloor ? Self.fallbackReserve : 0
        do {
            return try await ask(Self.primaryModel, body, questions, purpose: "judge", until: end.addingTimeInterval(-reserve))
        } catch {
            // A refused key is refused for every model, and a cancelled call wants no answer.
            if error is CancellationError || Task.isCancelled { throw error }
            if case .unauthorized? = error as? ModelError { throw error }
            guard end.timeIntervalSinceNow >= Self.fallbackFloor else { throw error }
            return try await ask(Self.fallbackModel, body, questions, purpose: "judge.fallback", until: end)
        }
    }

    private func ask(_ model: String, _ body: [String: Any], _ questions: [Question], purpose: String, until end: Date) async throws -> Verdict {
        let (json, usage) = try await client.decisions(body: body, model: model, purpose: purpose, deadline: end.timeIntervalSinceNow, hedge: hedge)
        return Verdict(answers: try Self.parse(json, questions: questions), usage: usage)
    }
}
