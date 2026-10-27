import Foundation

/// How a plan step refers to a UI element. Resolved against the live UI at execution time (late binding).
public struct Target: Codable, Hashable, Sendable, CustomStringConvertible {
    /// Snapshot reference, e.g. "e12".
    public var ref: String?
    /// Accessibility role, e.g. "AXButton".
    public var role: String?
    /// Regex matched case-insensitively against the element's names (title, description, placeholder, nearby/row label).
    public var label: String?
    public var identifier: String?
    /// Visible text found by OCR.
    public var text: String?
    /// Description of an unlabeled visual control, located with Set-of-Mark grounding.
    public var mark: String?
    /// Regex for the window title the element must be in.
    public var window: String?
    /// Absolute screen point (escape hatch).
    public var point: ScreenPoint?
    /// A point inside the element (or window) the rest of the target names, as fractions of its width and height (0–1):
    /// a place on a blank canvas or drawing area, which is no control a mark could name.
    public var relative: ScreenPoint?
    /// What a bare ref named in the snapshot its plan was made from. Set by the executor, never written in plans and
    /// ignored by equality: later snapshots number elements and windows afresh, so checks find the element again by it.
    public var anchor: Anchor?

    public enum Anchor: Codable, Hashable, Sendable {
        case element(Fingerprint)
        case window(id: UInt32?, title: String, frame: ScreenRect?)
    }

    public static func == (a: Target, b: Target) -> Bool {
        a.ref == b.ref && a.role == b.role && a.label == b.label && a.identifier == b.identifier && a.text == b.text
            && a.mark == b.mark && a.window == b.window && a.point == b.point && a.relative == b.relative
    }

    public func hash(into h: inout Hasher) {
        h.combine(ref); h.combine(role); h.combine(label); h.combine(identifier); h.combine(text)
        h.combine(mark); h.combine(window); h.combine(point); h.combine(relative)
    }

    public init(ref: String? = nil, role: String? = nil, label: String? = nil, identifier: String? = nil, text: String? = nil,
                mark: String? = nil, window: String? = nil, point: ScreenPoint? = nil, relative: ScreenPoint? = nil, anchor: Anchor? = nil) {
        self.anchor = anchor
        self.ref = ref
        self.role = role
        self.label = label
        self.identifier = identifier
        self.text = text
        self.mark = mark
        self.window = window
        self.point = point
        self.relative = relative
    }

    /// The target without its relative point: the container the point lies in.
    public var container: Target {
        var t = self
        t.relative = nil
        return t
    }

    /// The plan-language spelling, which the parser reads back to the same target.
    public var description: String {
        if let r = relative { return container.description + "@(\(PlanDSL.number(r.x)),\(PlanDSL.number(r.y)))" }
        if let ref { return ref }
        if let point { return "(\(PlanDSL.number(point.x)),\(PlanDSL.number(point.y)))" }
        if let mark { return "mark" + PlanDSL.quote(mark) }
        if let text { return "text" + PlanDSL.quote(text) }
        var s = "@" + (role ?? "")
        if let label { s += PlanDSL.quote(label) }
        if let identifier { s += "#\(identifier)" }
        if let window { s += " in " + PlanDSL.quote(window) }
        return s
    }
}

/// A condition that confirms a step (or a whole goal) succeeded. Evaluated by event-driven waits.
public indirect enum Condition: Codable, Hashable, Sendable, CustomStringConvertible {
    case windowAppears(String)
    case windowGone(String)
    case exists(Target)
    case gone(Target)
    case valueEquals(Target, String)
    case focused(Target)
    case frontmost(String)
    case regionChanged(Target?)
    case fileExists(String)
    /// The file at the path holds the text (read from disk; for text formats such as SVG, RTF, CSV or plain text).
    case fileContains(String, String)
    /// Text formatting read through accessibility: traits such as "bold", "!italic", "underline", "strikethrough".
    case styled(Target?, String, [String])
    /// The colour a control, canvas point or region shows, read from the window's pixels ("#RRGGBB").
    case colorIs(Target, String)
    /// A yes/no question about the screen, answered by the visual judge.
    case check(String)
    case all([Condition])

    public var description: String {
        let q = PlanDSL.quote
        switch self {
        case .windowAppears(let t): return "window " + q(t)
        case .windowGone(let t): return "gone window " + q(t)
        case .exists(let t): return "exists \(t)"
        case .gone(let t): return "gone \(t)"
        case .valueEquals(let t, let v): return "value \(t) " + q(v)
        case .focused(let t): return "focused \(t)"
        case .frontmost(let a): return "front " + q(a)
        case .regionChanged(let t): return "changed \(t.map(\.description) ?? "window")"
        case .fileExists(let p): return "file " + q(p)
        case .fileContains(let p, let t): return "file " + q(p) + " contains " + q(t)
        case .styled(let t, let text, let traits):
            return (["style"] + (t.map { [$0.description] } ?? []) + [q(text), traits.joined(separator: ",")]).joined(separator: " ")
        case .colorIs(let t, let hex): return "color \(t) " + q(hex)
        case .check(let c): return "check " + q(c)
        case .all(let cs): return cs.map(\.description).joined(separator: " and ")
        }
    }

    /// True when the condition can be decided without a model call.
    public var isDeterministic: Bool {
        switch self {
        case .check: return false
        case .exists(let target), .gone(let target), .colorIs(let target, _): return target.mark == nil
        case .all(let cs): return cs.allSatisfy(\.isDeterministic)
        default: return true
        }
    }
}

public enum StepAction: String, Codable, Sendable, CaseIterable {
    case press, click, dclick, rclick, type, set, select, key, menu, focus, drag, scroll, hover, wait, launch, activate, escalate
    /// Runs a verified procedure from skill memory, named by its template with the placeholders filled in.
    case call
}

public struct Step: Codable, Hashable, Sendable {
    public var id: Int
    public var action: StepAction
    public var target: Target?
    /// Second target (drag destination).
    public var to: Target?
    /// Text to type / value to set / key combo / escalation reason / app name.
    public var text: String?
    public var menu: [String]?
    public var amount: Double?
    public var expect: Condition?
    public var timeoutMs: Int?

    public init(id: Int, action: StepAction, target: Target? = nil, to: Target? = nil, text: String? = nil, menu: [String]? = nil,
                amount: Double? = nil, expect: Condition? = nil, timeoutMs: Int? = nil) {
        self.id = id
        self.action = action
        self.target = target
        self.to = to
        self.text = text
        self.menu = menu
        self.amount = amount
        self.expect = expect
        self.timeoutMs = timeoutMs
    }

    /// Replaces `{name}` placeholders with parameter values.
    public func substituting(_ params: [String: String]) -> Step {
        func sub(_ s: String?) -> String? { s.map { Program.substitute($0, params) } }
        func subT(_ t: Target?) -> Target? {
            guard var t else { return nil }
            t.label = sub(t.label); t.text = sub(t.text); t.mark = sub(t.mark); t.window = sub(t.window); t.identifier = sub(t.identifier)
            return t
        }
        var s = self
        s.target = subT(target)
        s.to = subT(to)
        s.text = sub(text)
        s.menu = menu?.map { Program.substitute($0, params) }
        s.expect = expect.map { $0.substituting(params) }
        return s
    }
}

extension Condition {
    /// The condition with `f` applied to every target in it.
    public func mapTargets(_ f: (Target) -> Target) -> Condition {
        switch self {
        case .exists(let x): return .exists(f(x))
        case .gone(let x): return .gone(f(x))
        case .valueEquals(let x, let v): return .valueEquals(f(x), v)
        case .focused(let x): return .focused(f(x))
        case .regionChanged(let x): return .regionChanged(x.map(f))
        case .styled(let x, let text, let traits): return .styled(x.map(f), text, traits)
        case .colorIs(let x, let hex): return .colorIs(f(x), hex)
        case .all(let cs): return .all(cs.map { $0.mapTargets(f) })
        case .windowAppears, .windowGone, .frontmost, .fileExists, .fileContains, .check: return self
        }
    }

    public func substituting(_ p: [String: String]) -> Condition {
        func t(_ x: Target) -> Target { Step(id: 0, action: .wait, target: x).substituting(p).target! }
        switch self {
        case .windowAppears(let s): return .windowAppears(Program.substitute(s, p))
        case .windowGone(let s): return .windowGone(Program.substitute(s, p))
        case .exists(let x): return .exists(t(x))
        case .gone(let x): return .gone(t(x))
        case .valueEquals(let x, let v): return .valueEquals(t(x), Program.substitute(v, p))
        case .focused(let x): return .focused(t(x))
        case .frontmost(let s): return .frontmost(Program.substitute(s, p))
        case .regionChanged(let x): return .regionChanged(x.map(t))
        case .fileExists(let s): return .fileExists(Program.substitute(s, p))
        case .fileContains(let s, let t): return .fileContains(Program.substitute(s, p), Program.substitute(t, p))
        case .styled(let x, let text, let traits): return .styled(x.map(t), Program.substitute(text, p), traits)
        case .colorIs(let x, let hex): return .colorIs(t(x), Program.substitute(hex, p))
        case .check(let s): return .check(Program.substitute(s, p))
        case .all(let cs): return .all(cs.map { $0.substituting(p) })
        }
    }
}

/// Runs instead of a new planning call when its condition appears (predicted interruptions such as confirmation sheets).
public struct Handler: Codable, Hashable, Sendable {
    public var when: Condition
    public var steps: [Step]

    public init(when: Condition, steps: [Step]) {
        self.when = when
        self.steps = steps
    }
}

public struct Program: Codable, Hashable, Sendable {
    public var template: String?
    public var params: [String: String]
    public var steps: [Step]
    public var handlers: [Handler]
    public var doneWhen: Condition?
    /// The work that remains once these steps ran (`next:`): the program stops where the screen will show something it
    /// has not seen yet, and the rest is planned from that screen.
    public var next: String?

    public init(template: String? = nil, params: [String: String] = [:], steps: [Step], handlers: [Handler] = [], doneWhen: Condition? = nil,
                next: String? = nil) {
        self.template = template
        self.params = params
        self.steps = steps
        self.handlers = handlers
        self.doneWhen = doneWhen
        self.next = next
    }

    /// Fills in `{name}` placeholders, then works out every `{=expression}` exactly.
    /// `{name}` is the parameter's value, `{name:name}` the last component of a path value (the file's name).
    public static func substitute(_ s: String, _ params: [String: String]) -> String {
        var out = s
        for (k, v) in params {
            out = out.replacingOccurrences(of: "{\(k):name}", with: (v as NSString).lastPathComponent)
            out = out.replacingOccurrences(of: "{\(k)}", with: v)
        }
        // A numeric parameter named inside an expression ("{=width}", "{=width*2}") stands for its value.
        let numbers = params.filter { $0.value.range(of: #"^-?\d+(\.\d+)?$"#, options: .regularExpression) != nil }
        if !numbers.isEmpty, out.contains("{="), let re = try? NSRegularExpression(pattern: #"\{=([^{}]*)\}"#) {
            for m in re.matches(in: out, range: NSRange(out.startIndex..., in: out)).reversed() {
                guard let r = Range(m.range(at: 1), in: out) else { continue }
                var expr = String(out[r])
                for (k, v) in numbers {
                    expr = expr.replacingOccurrences(of: "\\b" + NSRegularExpression.escapedPattern(for: k) + "\\b", with: v, options: .regularExpression)
                }
                out.replaceSubrange(r, with: expr)
            }
        }
        return Arithmetic.substitute(out)
    }

    /// The program with all placeholders filled in.
    public var resolved: Program {
        var p = self
        p.steps = steps.map { $0.substituting(params) }
        p.handlers = handlers.map { Handler(when: $0.when.substituting(params), steps: $0.steps.map { $0.substituting(params) }) }
        p.doneWhen = doneWhen?.substituting(params)
        p.next = next.map { Program.substitute($0, params) }
        return p
    }
}

// MARK: Model boundaries

public struct PlanRequest: Sendable {
    public var goal: String
    public var observation: String
    public var failure: String?
    public var previous: Program?
    public var sessionId: String
    /// Templates of verified procedures for this app that a plan may `call`.
    public var procedures: [String]
    /// What the goal must achieve; candidates that do not cover it are not admissible.
    public var contract: GoalContract?
    /// The visual judge failed for reasons other than the screen (a rejected key, an outage): marks and check questions
    /// cannot work in this run, so candidates that rely on them are not admissible.
    public var visualUnavailable: Bool
    /// Descriptions of the steps earlier programs of this run performed (what a replan continues after).
    public var done: [String]
    /// Where the run stands when the last program stopped at a new screen (its `next:`, or a reaction it did not foresee):
    /// the plan continues from the current observation. Not a failure.
    public var continuation: String?

    public init(goal: String, observation: String, failure: String? = nil, previous: Program? = nil, sessionId: String,
                procedures: [String] = [], contract: GoalContract? = nil, visualUnavailable: Bool = false, done: [String] = [],
                continuation: String? = nil) {
        self.visualUnavailable = visualUnavailable
        self.done = done
        self.continuation = continuation
        self.goal = goal
        self.observation = observation
        self.failure = failure
        self.previous = previous
        self.sessionId = sessionId
        self.procedures = procedures
        self.contract = contract
    }
}

public struct ModelUsage: Codable, Sendable {
    public var model: String
    public var latencyMs: Double
    public var inputTokens: Int
    public var outputTokens: Int
    /// Provider-reported cost; 0 with `costReported` false when the provider did not report one (unknown, not free).
    public var cost: Double
    public var costReported: Bool
    /// The provider request that produced this answer (its entry in the operation's `RequestLedger`).
    public var requestId: String?

    public init(model: String, latencyMs: Double, inputTokens: Int = 0, outputTokens: Int = 0, cost: Double = 0,
                costReported: Bool = true, requestId: String? = nil) {
        self.model = model
        self.latencyMs = latencyMs
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cost = cost
        self.costReported = costReported
        self.requestId = requestId
    }
}

public struct PlanResponse: Sendable {
    public var program: Program
    public var raw: String
    public var usage: [ModelUsage]

    public init(program: Program, raw: String, usage: [ModelUsage]) {
        self.program = program
        self.raw = raw
        self.usage = usage
    }
}

public protocol Planner: Sendable {
    func plan(_ request: PlanRequest) async throws -> PlanResponse
    /// Answers a question about an observation in plain text (used by `look` queries).
    func answer(question: String, observation: String, sessionId: String) async throws -> (String, ModelUsage)
}

public enum JudgeItem: Sendable {
    case text(String)
    case jpeg(Data)
}

public enum QuestionKind: Sendable, Hashable {
    case yesNo
    case choice([String: String])
    case score([String])
}

public struct Question: Sendable, Hashable {
    public var name: String
    public var instructions: String
    public var kind: QuestionKind

    public init(name: String, instructions: String, kind: QuestionKind) {
        self.name = name
        self.instructions = instructions
        self.kind = kind
    }

    public static func yesNo(_ name: String, _ instructions: String) -> Question { Question(name: name, instructions: instructions, kind: .yesNo) }
    public static func choice(_ name: String, _ instructions: String, _ options: [String: String]) -> Question {
        Question(name: name, instructions: instructions, kind: .choice(options))
    }
}

public enum Answer: Sendable, Hashable, Codable {
    /// Probability of "yes".
    case yesNo(Double)
    case choice(String, probabilities: [String: Double], confidence: Double)
    case score(Double, probabilities: [String: Double], confidence: Double)
}

public struct Verdict: Sendable {
    public var answers: [String: Answer]
    public var usage: ModelUsage

    public init(answers: [String: Answer], usage: ModelUsage) {
        self.answers = answers
        self.usage = usage
    }
}

public protocol Judge: Sendable {
    func decide(state: [JudgeItem], questions: [Question], sessionId: String) async throws -> Verdict
}

public enum ModelError: Error, CustomStringConvertible, Sendable {
    case keyMissing([String])
    case unauthorized
    case unavailable(String)
    case invalidResponse(String)
    case timeout(String)

    public var description: String {
        switch self {
        case .keyMissing(let places): return "OPENROUTER_API_KEY not found (searched: \(places.joined(separator: ", ")))"
        case .unauthorized: return "OpenRouter rejected the API key (invalid, missing or out of credits)"
        case .unavailable(let s): return "model unavailable: \(s)"
        case .invalidResponse(let s): return "invalid model response: \(s)"
        case .timeout(let s): return "model call timed out: \(s)"
        }
    }
}
