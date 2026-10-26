import Foundation
import RCUCore

public enum ContentBlock: Sendable, Equatable {
    case text(String)
    case image(Data, mimeType: String)

    var json: JSONValue {
        switch self {
        case .text(let t): return ["type": "text", "text": .string(t)]
        case .image(let d, let mime): return ["type": "image", "data": .string(d.base64EncodedString()), "mimeType": .string(mime)]
        }
    }
}

public struct ToolResult: Sendable, Equatable {
    public var content: [ContentBlock]
    public var isError: Bool
    /// The domain outcome behind the result (a goal's status such as "needs_confirmation"), kept when a call becomes a job.
    public var outcome: String?

    public init(_ content: [ContentBlock], isError: Bool = false, outcome: String? = nil) {
        self.content = content
        self.isError = isError
        self.outcome = outcome
    }

    /// The job state a finished call corresponds to.
    var jobState: JobManager.State {
        if let outcome, let s = JobManager.State(rawValue: outcome), s != .running { return s }
        return isError ? .failed : .succeeded
    }

    public static func text(_ s: String, isError: Bool = false) -> ToolResult { ToolResult([.text(s)], isError: isError) }

    /// The text blocks joined (what a job keeps when a call outlives its deadline).
    public var text: String {
        content.compactMap { if case .text(let t) = $0 { return t }; return nil }.joined(separator: "\n")
    }
}

/// Progress reporting and cancellation for one tool call.
public final class ToolCallContext: @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [@Sendable (String, Double?) -> Void] = []

    public init() {}

    public func onProgress(_ handler: @escaping @Sendable (String, Double?) -> Void) { lock.withLock { handlers.append(handler) } }

    public func progress(_ message: String, fraction: Double? = nil) {
        let hs = lock.withLock { handlers }
        for h in hs { h(message, fraction) }
    }
}

/// Executes the tools; implemented by the `rcu` executable with the engine, desktop and models.
public protocol ToolBackend: Sendable {
    func call(_ tool: String, arguments: [String: JSONValue], context: ToolCallContext) async throws -> ToolResult
}

public struct ToolDefinition: Sendable {
    public var name: String
    public var title: String
    public var description: String
    public var inputSchema: JSONValue
    public var readOnly: Bool
    public var alwaysLoad: Bool

    var json: JSONValue {
        var annotations: [String: JSONValue] = ["title": .string(title), "readOnlyHint": .bool(readOnly)]
        if !readOnly { annotations["destructiveHint"] = false; annotations["openWorldHint"] = false }
        var o: [String: JSONValue] = ["name": .string(name), "title": .string(title), "description": .string(description),
                                      "inputSchema": inputSchema, "annotations": .object(annotations)]
        if alwaysLoad { o["_meta"] = ["anthropic/alwaysLoad": true] }
        return .object(o)
    }
}

public enum ToolCatalog {
    static let appProperty: JSONValue = ["type": "string", "description": "App name, bundle id or pid. Default: the frontmost app."]
    static let allowProperty: JSONValue = [
        "type": "array",
        "items": ["type": "string", "enum": ["delete", "overwrite", "send", "purchase", "discard", "quit", "system", "settings"]],
        "description": "Irreversible action classes the user has explicitly approved for this call. Without them such steps stop and ask.",
    ]

    public static let all: [ToolDefinition] = [
        ToolDefinition(
            name: "do", title: "Do a task in a Mac app",
            description: """
            Carry out a whole task in a macOS app and verify it, in ONE call: planning, clicking, typing, menus, dialogs, \
            waiting and checking all happen inside. Put the entire task in `goal` (e.g. "Create a new document, type the \
            title, make it bold and save it as RTF to ~/Desktop/a.rtf") instead of single clicks. Works in the background \
            where possible. Repeated tasks replay from memory without model calls. Returns status, the steps taken and \
            timing: `succeeded` means the outcome was verified (`verification: answer_shown` for a question: the answer is what the \
            app shows, read from the screen and not checked); `needs_help` with `verification: unverified` means the steps \
            ran but nothing proved the outcome; `needs_confirmation` means an irreversible step (delete, overwrite, send, buy) \
            needs the user's approval via `allow`. Calls running longer than ~45 s return a job id for `job`.
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "goal": ["type": "string", "description": "The complete task in natural language, including file names and values."],
                    "app": appProperty,
                    "success_criterion": ["type": "string", "description": "Optional extra condition that must hold at the end."],
                    "allow": allowProperty,
                    "foreground": ["type": "boolean", "description": "Use foreground input instead of background-first delivery."],
                    "time_budget_ms": ["type": "integer", "minimum": 1000, "maximum": 600_000],
                ],
                "required": ["goal"],
                "additionalProperties": false,
            ],
            readOnly: false, alwaysLoad: true),
        ToolDefinition(
            name: "look", title: "Look at a Mac app",
            description: """
            Read a macOS app's current state as compact text (windows, controls with labels and values, optionally its \
            menu commands) in milliseconds, without screenshots or model calls. Pass `query` to get a short answer \
            extracted from that text, or `image: true` for a JPEG of the window. Use it before `do` only when you need \
            information; `do` observes by itself.
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "app": appProperty,
                    "query": ["type": "string", "description": "A question answered from the observation text (one fast model call)."],
                    "image": ["type": "boolean", "description": "Also return a JPEG of the app window."],
                    "menu": ["type": "boolean", "description": "Include the app's menu commands."],
                    "focused_only": ["type": "boolean", "description": "Only the focused window."],
                    "budget": ["type": "integer", "minimum": 200, "maximum": 20000, "description": "Token budget for the text (default 3000)."],
                ],
                "additionalProperties": false,
            ],
            readOnly: true, alwaysLoad: true),
        ToolDefinition(
            name: "ask", title: "Ask about what a Mac app shows",
            description: """
            Answer typed questions about what an app's window visibly shows (yes/no, choose one option, or a score on a \
            scale), from one screenshot in about a second. All questions go in one call. Use it for visual facts that \
            text cannot give (colours, drawings, layout); prefer `look` for text and values.
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "app": appProperty,
                    "questions": [
                        "type": "array", "minItems": 1, "maxItems": 12,
                        "items": [
                            "type": "object",
                            "properties": [
                                "kind": ["type": "string", "enum": ["yes_no", "choice", "score"]],
                                "question": ["type": "string"],
                                "options": ["type": "array", "items": ["type": "string"],
                                            "description": "Options for choice; ordered levels (low to high) for score."],
                            ],
                            "required": ["kind", "question"],
                            "additionalProperties": false,
                        ],
                    ],
                ],
                "required": ["questions"],
                "additionalProperties": false,
            ],
            readOnly: true, alwaysLoad: true),
        ToolDefinition(
            name: "act", title: "Run exact UI steps",
            description: """
            Escape hatch: run an exact, guarded batch of UI steps written in the plan language, without planning. One step \
            per line, e.g. `1 menu "File › New"`, `2 type "Hello"`, `3 press @AXButton"Save"`, `4 key cmd+s`, \
            `5 drag (100,200) (300,400)`, with optional `-> <expectation>`. Prefer `do` for tasks.
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "program": ["type": "string", "description": "Steps in the plan language, one per line."],
                    "app": appProperty,
                    "allow": allowProperty,
                    "foreground": ["type": "boolean"],
                ],
                "required": ["program"],
                "additionalProperties": false,
            ],
            readOnly: false, alwaysLoad: false),
        ToolDefinition(
            name: "paint", title: "Paint an image in a painting app",
            description: """
            Reproduce a reference image in a painting app (Krita) on named layers using only brush and pen strokes, \
            verified against the reference. Runs as a job: returns a job id at once; follow it with `job`.
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "reference": ["type": "string", "description": "Absolute path of the reference image."],
                    "app": ["type": "string", "description": "Painting app (default Krita)."],
                    "save_to": ["type": "string", "description": "Optional path of the .kra file to save at the end."],
                ],
                "required": ["reference"],
                "additionalProperties": false,
            ],
            readOnly: false, alwaysLoad: false),
        ToolDefinition(
            name: "job", title: "Follow a long-running job",
            description: "Check, wait for (up to 40 s per call) or cancel a job returned by `do` or `paint`; without an id, list jobs. A finished job returns the call's own result, with the job state first.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "job_id": ["type": "string"],
                    "action": ["type": "string", "enum": ["status", "wait", "cancel"], "description": "Default: wait."],
                    "wait_ms": ["type": "integer", "minimum": 0, "maximum": 40000],
                ],
                "additionalProperties": false,
            ],
            readOnly: false, alwaysLoad: true),
    ]

    public static func named(_ name: String) -> ToolDefinition? { all.first { $0.name == name } }

    /// Checks arguments against the tool's declared property types and bounds before anything uses them (clients may
    /// ignore the schema). Returns a message for the first invalid argument.
    public static func invalidArgument(_ tool: String, _ arguments: [String: JSONValue]) -> String? {
        guard let props = named(tool)?.inputSchema["properties"]?.object else { return nil }
        for (key, value) in arguments.sorted(by: { $0.key < $1.key }) {
            guard let schema = props[key], let type = schema["type"]?.string else { continue }
            switch type {
            case "integer":
                guard case .number(let n) = value, n.isFinite, n.rounded() == n, abs(n) <= 9.0e15 else {
                    return "`\(key)` must be a whole number (got \(value.debugText))"
                }
                if let lo = schema["minimum"]?.number, n < lo { return "`\(key)` must be at least \(Int(lo)) (got \(Int(n)))" }
                if let hi = schema["maximum"]?.number, n > hi { return "`\(key)` must be at most \(Int(hi)) (got \(Int(n)))" }
            case "boolean":
                if value.bool == nil { return "`\(key)` must be true or false (got \(value.debugText))" }
            case "string":
                if value.string == nil { return "`\(key)` must be a string (got \(value.debugText))" }
            case "array":
                if value.array == nil { return "`\(key)` must be an array (got \(value.debugText))" }
            default:
                break
            }
        }
        return nil
    }
}
