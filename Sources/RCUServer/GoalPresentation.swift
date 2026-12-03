import Foundation
import RCUCore

/// How a goal's result is returned to the host: the compact text, the same facts as data, and whether a picture of
/// the app belongs with it.
public enum GoalPresentation {
    /// Said with `completed`: a caller-written program that names no outcome has none to verify.
    public static let completedNote = "every step ran and its own checks held; the program named no outcome (no `done:`), so the outcome was not checked"

    public static func note(_ r: GoalResult) -> String? { r.status == .completed ? completedNote : nil }

    public static func text(_ r: GoalResult) -> String {
        if r.reportsAfter == true { return r.briefText }
        guard let note = note(r) else { return r.compactText }
        var lines = r.compactText.components(separatedBy: "\n")
        lines.insert("note: \(note)", at: min(1, lines.count))
        return lines.joined(separator: "\n")
    }

    /// A run that stopped short gets a picture of what the app shows, so the host can see why. A run that finished
    /// (verified or not asked to verify) and one waiting for the user's approval need none.
    /// A caller's program that reports the app's state after it says in words what the app shows: its caller asks
    /// for the picture when it wants one.
    public static func wantsScreenshot(_ r: GoalResult) -> Bool { (r.status == .failed || r.status == .needsHelp) && r.reportsAfter != true }

    /// The app whose window a result's picture shows: the one the caller named, as named (a pid or a bundle id tells
    /// two apps of one name apart, and the result carries only the name), else the one the run worked in.
    public static func pictureApp(requested: String?, result: GoalResult) -> String? {
        if let requested, !requested.isEmpty { return requested }
        return result.app
    }

    /// The state a job holding this result ends in.
    public static func outcome(_ r: GoalResult) -> String {
        r.cancellation != nil ? JobManager.State.cancelled.rawValue : r.status.rawValue
    }

    public static func structured(_ r: GoalResult) -> JSONValue {
        // A number that is not finite cannot be written as JSON and would cost the whole response.
        func ms(_ value: Double) -> JSONValue { .number(value.isFinite ? value.rounded() : 0) }
        var o: [String: JSONValue] = ["status": .string(r.status.rawValue), "summary": .string(r.summary)]
        if let note = note(r) { o["note"] = .string(note) }
        if let v = r.verification { o["verification"] = .string(v.rawValue) }
        if let u = r.unresolved, !u.isEmpty { o["unresolved"] = .array(u.map { .string($0) }) }
        if let p = r.pending { o["pending"] = .string(p) }
        if let c = r.cancellation { o["cancelled"] = .string(c) }
        if let app = r.app { o["app"] = .string(app) }
        if let s = r.skill { o["skill"] = ["template": .string(s.template), "replayed": .bool(s.replayed), "learned": .bool(s.learned)] }
        o["steps"] = .array(r.steps.map { s in
            var step: [String: JSONValue] = ["id": .number(Double(s.id)), "description": .string(s.description), "outcome": .string(s.outcome),
                                             "ms": ms(s.ms)]
            if let m = s.mode { step["mode"] = .string(m.rawValue) }
            if let via = s.resolvedVia { step["resolved_via"] = .string(via) }
            return .object(step)
        })
        let t = r.timing
        var timing: [String: JSONValue] = [
            "total_ms": ms(t.totalMs), "plan_ms": ms(t.planMs), "judge_ms": ms(t.judgeMs), "action_ms": ms(t.actionMs), "wait_ms": ms(t.waitMs),
            "observe_ms": ms(t.observeMs), "engine_ms": ms(t.engineMs), "planning_rounds": .number(Double(t.planningRounds)),
            "requests": .number(Double(t.requests)), "model_cost": .number(t.modelCost.isFinite ? t.modelCost : 0), "cost_complete": .bool(t.costComplete),
        ]
        let failures = t.requestOutcomes.filter { $0.key != "ok" }
        if !failures.isEmpty { timing["request_failures"] = .object(failures.mapValues { .number(Double($0)) }) }
        o["timing"] = .object(timing)
        if let obs = r.observation { o["observation"] = .string(obs) }
        return .object(o)
    }

    /// `image` is a JPEG of the app's focused window, when one belongs with the result. A result with a picture
    /// carries no structured content (see `ToolResult.structured`).
    public static func toolResult(_ r: GoalResult, image: Data? = nil) -> ToolResult {
        var blocks: [ContentBlock] = [.text(text(r))]
        if let image { blocks.append(.image(image, mimeType: "image/jpeg")) }
        return ToolResult(blocks, isError: r.status == .failed, outcome: outcome(r), structured: structured(r))
    }

    /// A call that could not start (the desktop was not available, the call was cancelled while it waited).
    public static func notStarted(_ error: Error) -> ToolResult {
        let summary = "not started: \(error)"
        return ToolResult([.text("status: failed\nsummary: \(summary)")], isError: true, outcome: JobManager.State.failed.rawValue,
                          structured: ["status": "failed", "summary": .string(summary)])
    }
}
