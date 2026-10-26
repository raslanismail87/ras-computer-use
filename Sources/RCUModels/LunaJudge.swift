import Foundation
import RCUCore

/// Typed visual judgements with GPT-6 Luna Decisions on OpenRouter (spike 1.4: ~0.55 s p50 at 1024 px).
public final class LunaJudge: Judge, @unchecked Sendable {
    public static let model = "openai/gpt-6-luna-decisions"
    private let client: OpenRouterClient
    private let deadline: TimeInterval
    private let hedge: Bool

    public init(client: OpenRouterClient, deadline: TimeInterval = 3, hedge: Bool = true) {
        self.client = client
        self.deadline = deadline
        self.hedge = hedge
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
        let (json, usage) = try await client.decisions(body: Self.body(state: state, questions: questions), model: Self.model,
                                                       purpose: "judge", deadline: deadline, hedge: hedge)
        return Verdict(answers: try Self.parse(json, questions: questions), usage: usage)
    }
}
