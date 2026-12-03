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
    /// The same result as data (`structuredContent`). Hosts that read it show it instead of the text blocks, and some
    /// then drop every other block, so it holds everything the text says and is never set on a result with a picture.
    public var structured: JSONValue?

    public init(_ content: [ContentBlock], isError: Bool = false, outcome: String? = nil, structured: JSONValue? = nil) {
        self.content = content
        self.isError = isError
        self.outcome = outcome
        self.structured = content.contains { if case .image = $0 { return true }; return false } ? nil : structured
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

/// Progress reporting for one tool call, when its work really began, and when the server stops waiting for it.
public final class ToolCallContext: @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [Int: @Sendable (String, Double?) -> Void] = [:]
    private var nextHandler = 0
    private var last: (message: String, fraction: Double?)?
    private var started: DispatchTime?
    private let arrival = DispatchTime.now()
    private let handOff: (policy: HandOffPolicy, budgetMs: Int?)?

    /// A call nobody hands off (the command line, a test).
    public init() { handOff = nil }

    /// A call the server answers with a job handle when it is still working at the policy's due time.
    init(policy: HandOffPolicy, budgetMs: Int?) { handOff = (policy, budgetMs) }

    /// Returns a handle for `removeProgress`.
    @discardableResult
    public func onProgress(_ handler: @escaping @Sendable (String, Double?) -> Void) -> Int {
        lock.withLock {
            nextHandler += 1
            handlers[nextHandler] = handler
            return nextHandler
        }
    }

    public func removeProgress(_ handle: Int) { lock.withLock { handlers[handle] = nil } }

    public func progress(_ message: String, fraction: Double? = nil) {
        let hs: [@Sendable (String, Double?) -> Void] = lock.withLock {
            last = (message, fraction)
            return handlers.sorted { $0.key < $1.key }.map(\.value)
        }
        for h in hs { h(message, fraction) }
    }

    /// The latest progress report, if the work made one.
    public var lastProgress: (message: String, fraction: Double?)? { lock.withLock { last } }

    /// The backend calls this when the call's work has the desktop: its time budget counts from here, not from the
    /// moment the request arrived (it may have waited for another call to finish).
    public func markStarted() { lock.withLock { if started == nil { started = .now() } } }

    /// Milliseconds since the call arrived.
    var elapsedMs: Int { MCPServer.ms(from: arrival) }

    /// Milliseconds after its arrival at which the call, if still working, is handed off (nil: it never is).
    var handOffDueMs: Int? {
        guard let handOff else { return nil }
        let startedMs = lock.withLock { started }.map { MCPServer.ms(from: arrival, to: $0) }
        return handOff.policy.dueMs(budgetMs: handOff.budgetMs, startedMs: startedMs)
    }

    /// How long work that only adds to a finished result (its picture) may still take, at most `cap`
    /// (see `HandOffPolicy.allowanceMs`). A call nobody hands off gets the cap.
    public func allowanceMs(cap: Int) -> Int {
        guard let handOff, let due = handOffDueMs else { return cap }
        return handOff.policy.allowanceMs(cap: cap, untilHandOff: due - elapsedMs)
    }
}

/// Executes the tools; implemented by the `rcu` executable with the engine, desktop and models.
public protocol ToolBackend: Sendable {
    func call(_ tool: String, arguments: [String: JSONValue], context: ToolCallContext) async throws -> ToolResult
    /// Prepares what the first call needs (keys, connections to the model routes). Runs in the background once the
    /// host has connected; it must not write to stdout, and its failure must not affect the server.
    func warmUp() async
    /// Revokes every running operation and waits until its input has stopped. False when input was still going out
    /// after `timeoutMs`.
    func stop(reason: String, timeoutMs: Int) async -> Bool
}

extension ToolBackend {
    public func warmUp() async {}
    public func stop(reason: String, timeoutMs: Int) async -> Bool { true }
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
    static let appProperty: JSONValue = ["type": "string", "description": "App name (as shown, in any of the system's languages), bundle id or pid. Default: the frontmost app."]
    static let allowProperty: JSONValue = [
        "type": "array",
        "items": ["type": "string", "enum": ["delete", "overwrite", "send", "purchase", "discard", "quit", "system", "settings"]],
        "description": "Irreversible action classes the user has explicitly approved for this call. Without them such steps stop and ask.",
    ]
    static let inputsProperty: JSONValue = [
        "type": "object",
        "additionalProperties": ["type": "string"],
        "description": "Named values (a table as tab-separated rows, a long text, path data). Refer to one as {name}; names are letters, digits and _.",
    ]
    static let budgetProperty: JSONValue = [
        "type": "integer", "minimum": 1000, "maximum": .number(Double(GoalArguments.maxBudgetMs)),
        "description": .string("Time the run may take, in milliseconds (default \(GoalArguments.defaultBudgetMs))."),
    ]

    public static let all: [ToolDefinition] = [
        ToolDefinition(
            name: "do", title: "Do a task in a Mac app",
            description: """
            Hand a whole task to the server's own small planning model: it observes, plans, acts and checks inside ONE \
            call (it needs a model key; `rcu doctor` says whether one is set). You plan better than it does and you \
            know what the user wants: prefer `look` and `act`, and keep `do` for a short, self-contained routine task \
            whose steps you do not care about. Put the entire task in `goal` with every value it needs; pass bulk data \
            (table rows, long text) in `inputs` and name it in the goal as {name}. Repeated tasks with the same wording \
            replay from memory without model calls. Returns status, the steps taken and timing: `succeeded` means the \
            checks its plan wrote held (`verification: answer_shown` for a question: the answer is what the app shows, \
            read from the screen and not checked), not that you have seen the result: confirm what matters with `look`. \
            `needs_help` with `verification: unverified` means the steps ran but nothing proved the outcome; \
            `needs_confirmation` means an irreversible step (delete, overwrite, send, buy) needs the user's approval \
            via `allow`. A call still working after about 55 s returns a job id for `job`.
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "goal": ["type": "string", "description": "The complete task in natural language, including file names and values."],
                    "app": appProperty,
                    "success_criterion": ["type": "string", "description": "Optional extra condition that must hold at the end."],
                    "inputs": inputsProperty,
                    "allow": allowProperty,
                    "foreground": ["type": "boolean", "description": "Send pointer and key input as real input from the start: the app comes to the front and the real pointer and keyboard are used. Accessibility actions (presses, value writes, text inserted into AppKit fields) are still used where they apply. For an app that ignores background input; without it, input that shows no effect stays in the background."],
                    "time_budget_ms": budgetProperty,
                    "max_steps": ["type": "integer", "minimum": 1, "maximum": .number(Double(GoalArguments.maxSteps)),
                                  "description": .string("Most steps the run may execute (default \(GoalArguments.defaultDoSteps)).")],
                ],
                "required": ["goal"],
                "additionalProperties": false,
            ],
            readOnly: false, alwaysLoad: true),
        ToolDefinition(
            name: "look", title: "Look at a Mac app",
            description: """
            Read a macOS app's windows and controls as compact text, in milliseconds, without screenshots or model \
            calls: one line per control with its ref (e12), role, label, value and state; windows are w1, w2. The \
            window in use, dialogs and panels are listed with their controls, the app's other documents by their \
            titles (`all_windows: true` lists those too). `find: "text"` returns only the lines that show the text \
            (a label, a value, a role), with where they are, and the menu commands that show it: the quick way to a \
            control in a crowded window. A ref \
            keeps naming the same element for the whole session, so use refs in `act` and go on using them: every \
            `act` result reports what changed, and you rarely need to look twice at one app. `menu: true` adds the \
            app's menu commands by the names it shows (for `menu` steps). `image: true` adds a JPEG of the focused \
            window (it works for windows in the background), for what text cannot tell: a canvas, a colour, a layout. \
            `query` has a small model answer a question from the text instead (it needs a model key).
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "app": appProperty,
                    "query": ["type": "string", "description": "A question answered from the observation text (one fast model call)."],
                    "image": ["type": "boolean", "description": "Also return a JPEG of the app's focused window."],
                    "menu": ["type": "boolean", "description": "Include the app's menu commands."],
                    "focused_only": ["type": "boolean", "description": "Only the focused window."],
                    "all_windows": ["type": "boolean", "description": "List the controls of every window, including documents that are not in use."],
                    "find": ["type": "string", "description": "Return only the lines (and menu commands) that show this text, each under the lines that say where it is. No model call."],
                    "budget": ["type": "integer", "minimum": 200, "maximum": 20000, "description": "Token budget for the text (default 3000)."],
                ],
                "additionalProperties": false,
            ],
            readOnly: true, alwaysLoad: true),
        ToolDefinition(
            name: "ask", title: "Ask about what a Mac app shows",
            description: """
            Have a small vision model answer typed questions about what an app's focused window visibly shows (yes/no, \
            choose one option, or a score on a scale), from one screenshot in about a second (it needs a model key). \
            All questions go in one call. It can be wrong about fine detail: for text, values and formatting use \
            `look`, and to see for yourself use `look` with `image: true`.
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
            name: "act", title: "Run a program of UI steps",
            description: actDescription,
            inputSchema: [
                "type": "object",
                "properties": [
                    "program": ["type": "string", "description": "The program, one step per line. Give this or `program_file`."],
                    "program_file": ["type": "string",
                                     "description": "Path of a text file holding the program, for one too large to inline (a drawing with thousands of points). It must be a regular file you own."],
                    "app": appProperty,
                    "inputs": inputsProperty,
                    "allow": allowProperty,
                    "foreground": ["type": "boolean", "description": "Send pointer and key input as real input from the start: the app comes to the front and the real pointer and keyboard are used. Accessibility actions (presses, value writes, text inserted into AppKit fields) are still used where they apply. For an app that ignores background input; without it, input that shows no effect stays in the background."],
                    "time_budget_ms": budgetProperty,
                    "max_steps": ["type": "integer", "minimum": 1, "maximum": .number(Double(GoalArguments.maxSteps)),
                                  "description": .string("Most steps the run may execute (default \(GoalArguments.defaultActSteps)); a draw or paste is one step whatever its size.")],
                    "image": ["type": "boolean", "description": "Attach a JPEG of the app's focused window after the run."],
                    "observe": ["type": "string", "enum": ["changes", "full", "none"],
                                "description": "What the result says of the app after the run: `changes` since your last observation (default), the `full` observation, or `none`."],
                ],
                "additionalProperties": false,
            ],
            readOnly: false, alwaysLoad: true),
        ToolDefinition(
            name: "job", title: "Follow a long-running job",
            description: "Check, wait for (up to 40 s per call) or cancel a job returned by `do` or `act`; without an id, list jobs. A finished job returns the call's own result, with the job state first.",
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

    /// The plan language as a host needs it to write a program: every act, target and expectation, with one drawing and
    /// one bulk-entry example. docs/plan-language.md is the full reference; the two must say the same.
    static let actDescription = """
    Run steps you write in a macOS app, in ONE call, and get back what changed. No planning model: you decide, and \
    the server carries each step out against the live UI (it finds the target again, checks the window and the field \
    that has the keyboard, waits for the app) and stops at the first step that fails. Write as many steps as you can \
    foresee. The result gives each step's outcome and then the changes in the app since your last observation of it \
    (`~` changed, `+` new under unmarked lines that say where, `-` gone; a new window or dialog is shown whole), so \
    act again from the result without looking: refs stay valid from one call to the next. `observe: "full"` returns \
    the whole observation instead, `"none"` nothing. Steps pace themselves (a key or text waits until the app has \
    reacted to the input before it); give a step an expectation where the next one needs what it opens, and keep \
    `wait` for what the app does in its own time. Prefer `act` over `do`: you see what every call did and you know \
    what the user wants.

    One step per line: `[<n>] <act> <args> [-> <expectation>]` (the number is optional; the expectation stays on its \
    step's line, and the step waits for it and fails when it does not come). An optional last line `done: \
    <expectation> [and <expectation> …]` names the outcome to verify. Lines starting with # are comments. The whole \
    program is rejected before anything runs when a line is none of these (nor an `on …` handler, below), names an \
    unknown act, or has an expectation that does not parse.

    Acts (T is a target):
    press T · click T · dclick T · rclick T · hover T · focus T
    type [T] "text" (\\t and \\n inside the text are the real Tab and Return keys: next cell, commit and next row)
    paste [T] "text" (one paste for any amount of text; tab-separated columns and line-separated rows fill a table \
    from the selected cell; the pasteboard is put back afterwards)
    set T "value" · select [T] "text" · key <combo> (cmd+s, shift+tab, return) · keydown <key> · keyup <key> (hold a \
    key or modifier across steps)
    menu "File › Export…" (by the names the app shows; `look` with menu: true lists them) · drag T T · \
    scroll T <dy> [<dx>] · wait <ms> · launch "app" · activate
    draw T "<data>" [box=minx,miny,width,height] [fit=stretch] [pressure=taper|<0..1>] [speed=<points per second>]
    click, dclick, rclick, drag, scroll and draw take `with <mods>`: `click e5 with shift`, `drag e3 e9 with option+cmd`.
    escalate "reason" (stop and ask the user) · call "learned procedure" · a line `on <expectation> : <act> <args>` is \
    a handler that runs when the expectation becomes true during the run (a dialog appears).

    Targets: e12 (a ref from `look` or from a result) · w1 (a window; a click goes to its centre) · @AXButton"Save" \
    (role and label) · @"label" · @AXTable (a role alone) · text"visible text" · mark"description" (an unlabeled \
    control, found visually; needs a model key) · e42@(0.3,0.6) or w1@(0.5,0.5) (a point as fractions of the element \
    or window) · (x,y) (screen points).

    Expectations: window "title" · gone window "title" · exists T · gone T · value T "text" · contains T "text" (T or \
    anything inside it, such as a table's cells or a list's rows, shows the text) · focused T · changed [T] (the \
    pixels of T; without T anything the app shows or reports as changed, a reaction and no proof) · file "path" \
    [contains "text"] · \
    front "app" · style [T] "text" bold,!italic · color T "#RRGGBB" · check "visual question" (needs a model key). \
    "{=12*3}" is computed exactly. A target by role or label is looked for in the window in use, its dialogs and \
    panels; name something in another document by its ref (`contains w2 "text"`).

    draw makes strokes inside T (an element, or a window ref such as w1), all in one input batch. <data> is SVG path \
    data (M L H V C S Q T A Z, absolute and relative; each subpath is one stroke) or a point list "x,y x,y …; x,y …" \
    (";" starts a new stroke; an optional third number per point is pen pressure 0-1). Coordinates live in a box \
    (default 0 0 100 100) that is mapped into T's frame keeping proportions and centred; fit=stretch maps it onto the \
    whole frame. pressure draws as a pen (taper = light at both ends; default is the plain pointer). speed is the \
    fastest pointer travel (default 2400). Choose the tool and colour with the app's own controls first:
    1 press @AXButton"Brush"
    2 draw e7 "M 20 80 C 20 20 80 20 80 80 Z M 40 55 L 60 55" pressure=taper

    Tables: select the first cell, then paste the rows (columns separated by tabs, rows by line breaks):
    1 click e31
    2 paste "{rows}"
    done: contains @AXTable "Pears"
    with inputs {"rows": "Item\\tQty\\nApples\\t3\\nPears\\t5"}. Values passed in `inputs` are used as {name}; put \
    large data there instead of inside the program.

    Save and open panels: once the panel is there, type the full path; the server enters the folder and the name \
    through the panel (this step brings the app to the front for a moment). In an open panel that opens the file. \
    In a save panel, `press @AXButton"Save"` is the panel's default button whatever the app calls it:
    1 key cmd+s -> exists @AXSheet
    2 type "/Users/me/Documents/report.rtf"
    3 press @AXButton"Save" -> gone @AXSheet within 10s
    done: file "/Users/me/Documents/report.rtf"

    Result: `completed` means every step ran and its own checks held, and no outcome was proven: the program names \
    none (no `done:`), or one that shows only a reaction (`changed`, a window that went). Judge it from the changes \
    reported. `succeeded` means the `done:` outcome was verified; \
    `needs_confirmation`, `needs_help` and `failed` are as for `do`. Pointer and keyboard input reach windows in the \
    background without moving the cursor or taking focus. Input that shows no effect stays in the background and is \
    not sent again; a step whose expectation fails while the app shows no change, or typed or pasted text its \
    readable field did not show after the first key, is sent once more as real input. A call still working after \
    about 55 s returns a job id for `job`.
    """

    public static func named(_ name: String) -> ToolDefinition? { all.first { $0.name == name } }

    /// Checks arguments against the tool's schema before anything uses them (clients may ignore the schema): unknown
    /// and missing arguments, types, integer bounds, enumerated values. Returns a message for the first problem.
    public static func invalidArgument(_ tool: String, _ arguments: [String: JSONValue]) -> String? {
        guard let schema = named(tool)?.inputSchema, let props = schema["properties"]?.object else { return nil }
        for (key, value) in arguments.sorted(by: { $0.key < $1.key }) {
            guard let property = props[key] else {
                return "unknown argument `\(key)` (\(tool) takes \(props.keys.sorted().map { "`\($0)`" }.joined(separator: ", ")))"
            }
            if let problem = invalid(value, property, name: "`\(key)`") { return problem }
        }
        for key in (schema["required"]?.array ?? []).compactMap(\.string) where arguments[key] == nil {
            return "`\(key)` is required"
        }
        return nil
    }

    private static func invalid(_ value: JSONValue, _ schema: JSONValue, name: String) -> String? {
        switch schema["type"]?.string {
        case "integer":
            guard case .number(let n) = value, n.isFinite, n.rounded() == n, abs(n) <= 9.0e15 else {
                return "\(name) must be a whole number (got \(value.debugText))"
            }
            if let lo = schema["minimum"]?.number, n < lo { return "\(name) must be at least \(Int(lo)) (got \(Int(n)))" }
            if let hi = schema["maximum"]?.number, n > hi { return "\(name) must be at most \(Int(hi)) (got \(Int(n)))" }
        case "boolean":
            if value.bool == nil { return "\(name) must be true or false (got \(value.debugText))" }
        case "string":
            guard let s = value.string else { return "\(name) must be a string (got \(value.debugText))" }
            if let allowed = schema["enum"]?.array?.compactMap(\.string), !allowed.contains(s) {
                return "\(name) must be one of \(allowed.joined(separator: ", ")) (got \(value.debugText))"
            }
        case "array":
            guard let items = value.array else { return "\(name) must be an array (got \(value.debugText))" }
            if let hi = schema["maxItems"]?.number, Double(items.count) > hi { return "\(name) takes at most \(Int(hi)) items (got \(items.count))" }
            if let item = schema["items"], item["type"]?.string != "object" {
                for (i, v) in items.enumerated() { if let problem = invalid(v, item, name: "\(name) item \(i + 1)") { return problem } }
            }
        case "object":
            guard let members = value.object else { return "\(name) must be an object (got \(value.debugText))" }
            if let member = schema["additionalProperties"], member.object != nil {
                for (k, v) in members.sorted(by: { $0.key < $1.key }) { if let problem = invalid(v, member, name: "\(name).\(k)") { return problem } }
            }
        default:
            break
        }
        return nil
    }
}
