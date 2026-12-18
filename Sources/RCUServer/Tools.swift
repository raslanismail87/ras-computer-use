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
    static let appProperty: JSONValue = ["type": "string"]
    static let allowProperty: JSONValue = [
        "type": "array",
        "items": ["type": "string", "enum": ["delete", "overwrite", "send", "purchase", "discard", "quit", "system", "settings"]],
    ]
    static let inputsProperty: JSONValue = [
        "type": "object",
        "additionalProperties": ["type": "string"],
    ]
    static let budgetProperty: JSONValue = [
        "type": "integer", "minimum": 1000, "maximum": .number(Double(GoalArguments.maxBudgetMs)),
    ]
    static let foregroundProperty: JSONValue = [
        "type": "boolean",
    ]
    static let attentionProperty: JSONValue = [
        "type": "string", "enum": ["strict_background", "background_first", "foreground"],
    ]

    public static let all: [ToolDefinition] = [
        ToolDefinition(
            name: "do", title: "Do a task in a Mac app",
            description: "Delegate a short task to the internal planner (needs model key/local URL). Prefer look+act.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "goal": ["type": "string"],
                    "app": appProperty,
                    "success_criterion": ["type": "string"],
                    "inputs": inputsProperty,
                    "allow": allowProperty,
                    "foreground": foregroundProperty,
                    "attention": attentionProperty,
                    "time_budget_ms": budgetProperty,
                    "max_steps": ["type": "integer", "minimum": 1, "maximum": .number(Double(GoalArguments.maxSteps))],
                ],
                "required": ["goal"],
                "additionalProperties": false,
            ],
            readOnly: false, alwaysLoad: false),
        ToolDefinition(
            name: "look", title: "Look at a Mac app",
            description: "Inspect app UI/refs (e#, w#, m#); zero-key. Supports canvas, zoom, probe, topology, compare. Chain act diffs instead of re-looking.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "app": appProperty,
                    "query": ["type": "string"],
                    "image": ["type": "boolean"],
                    "menu": ["type": "boolean"],
                    "focused_only": ["type": "boolean"],
                    "all_windows": ["type": "boolean"],
                    "find": ["type": "string"],
                    "need": ["type": "string"],
                    "budget": ["type": "integer", "minimum": 200, "maximum": 20000],
                    "region": ["type": "string", "description": "[canvas:]x,y,w,h"],
                    "overlay": ["type": "string", "enum": ["none", "grid", "marks", "grid+marks", "canvas", "canvas+grid"]],
                    "under": ["type": "string"],
                    "canvas_rect": ["type": "string"],
                    "zoom": ["type": "integer", "enum": [2, 4]],
                    "compare": ["type": "string"],
                    "probe": ["type": "array", "maxItems": 32, "items": ["type": "string"]],
                    "topology": [
                        "oneOf": [
                            ["type": "boolean"],
                            [
                                "type": "object",
                                "properties": [
                                    "gap_px": ["type": "integer", "minimum": 1, "maximum": 64],
                                    "preview_fill": ["type": "string"],
                                ],
                                "additionalProperties": false,
                            ],
                        ],
                    ],
                ],
                "additionalProperties": false,
            ],
            readOnly: true, alwaysLoad: true),
        ToolDefinition(
            name: "ask", title: "Ask about what a Mac app shows",
            description: "Answer visual yes_no/choice/score questions on focused window (returns JPEG if no vision model).",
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
                                "options": ["type": "array", "items": ["type": "string"]],
                            ],
                            "required": ["kind", "question"],
                            "additionalProperties": false,
                        ],
                    ],
                ],
                "required": ["questions"],
                "additionalProperties": false,
            ],
            readOnly: true, alwaysLoad: false),
        ToolDefinition(
            name: "act", title: "Run a program of UI steps",
            description: actDescription,
            inputSchema: [
                "type": "object",
                "properties": [
                    "program": ["type": "string"],
                    "program_file": ["type": "string"],
                    "app": appProperty,
                    "inputs": inputsProperty,
                    "allow": allowProperty,
                    "foreground": foregroundProperty,
                    "attention": attentionProperty,
                    "time_budget_ms": budgetProperty,
                    "max_steps": ["type": "integer", "minimum": 1, "maximum": .number(Double(GoalArguments.maxSteps))],
                    "image": [
                        "oneOf": [
                            ["type": "boolean"],
                            ["type": "string", "enum": ["none", "full", "diff", "canvas", "roi"]],
                        ],
                    ],
                    "image_roi": ["type": "string", "description": "[canvas:]x,y,w,h"],
                    "observe": ["type": "string", "enum": ["changes", "full", "none"]],
                    "heal": ["type": "string", "enum": ["off", "safe"]],
                ],
                "additionalProperties": false,
            ],
            readOnly: false, alwaysLoad: true),
        ToolDefinition(
            name: "decompose_image", title: "Decompose reference image",
            description: "Decompose a local image into $ref strokes and color layers for draw.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "path": ["type": "string"],
                    "mode": ["type": "string", "enum": ["lineart", "contours"]],
                    "max_colors": ["type": "integer", "minimum": 1, "maximum": 16],
                    "max_strokes": ["type": "integer", "minimum": 1, "maximum": 500],
                    "min_area": ["type": "number", "minimum": .number(0.0001), "maximum": .number(0.5)],
                ],
                "required": ["path"],
                "additionalProperties": false,
            ],
            readOnly: true, alwaysLoad: false),
        ToolDefinition(
            name: "job", title: "Follow a long-running job",
            description: "Check, wait (<=40 s) or cancel a do/act job; omit job_id to list jobs.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "job_id": ["type": "string"],
                    "action": ["type": "string", "enum": ["status", "wait", "cancel"]],
                    "wait_ms": ["type": "integer", "minimum": 0, "maximum": 40000],
                ],
                "additionalProperties": false,
            ],
            readOnly: false, alwaysLoad: false),
    ]

    /// Dense PlanDSL 4.0 inline BNF kept compact for always-loaded MCP tool budgets.
    /// docs/plan-language.md is the full specification; the two must match.
    static let actDescription = """
    Run UI programs in one call (background-first). Returns status+diff (`+`/`~`/`-`).
    Grammar (step numbers optional; spaces around `:`/`;`; `#` comments):
    SUB:=ACT [`->` COND [`within` DUR]]; STEP:=[n](SUB | `if` COND `:` SUB(`;` SUB){0,5})
    DECL:=`template:` t | `param` k `=` v | `on` COND `:` SUB(`;` SUB)* | `done:` COND
    LOOP:=`repeat` N|a..b [`step` s] [`as` {i}] (`:` S;S|end) | `foreach` {k,..} `in` {rows}|[...] (`:` S;S|end) | [`export`] `def` f(a,..) ... `end` · `use` f(v,..)
    Acts (T=target; `|` <=4 fallbacks):
    press|click|dclick|rclick|hover|focus T (`hover T [ms]`; `with cmd+shift+option+ctrl+fn`)
    type|paste|set|select [T] "text" (\\t=Tab, \\n=Return; paste restores pasteboard; set=popups/sliders)
    key|keydown|keyup <combo> · menu "A › B" [| "C › D"] · drag T T · scroll [T] dy [dx] (dy<0 down, dy>0 up) · scroll_to T [in C] [within DUR]
    wait <ms> · launch "App" · app "App" · activate · read T -> {var} · read color T -> {v} · ensure C : S · fill T="v",.. · scan T -> {v} · adjust T to N · call "skill" · escalate "reason"
    draw T "<svg|pts|shapes>"|$refN:ink|$refN:layer_k:fill [box=x,y,w,h] [fit=stretch] [fill=w] [pressure=taper|curve(...)|0..1] [quality=smooth] [speed=pps] (rect|circle|ellipse|line|arrow|poly|star|grid|hatch|spline)
    Targets: e12 · w1 · m1 · canvas · r1@seed · @btn|@field|@chk|@sheet|@Role"label"#id · @"label" · text"OCR" · mark"desc" · T@(0.5,0.5) · (x,y); scopes: `inside`, near|right_of|left_of|below|above, `#1`/`#-1`, `[B2]`, `in "Win"`.
    Conds (`and`/`or`/`!`): exists|gone|focused T · window|gone window "re" · value|contains T "s" · ocr_contains [T] "s" · style [T] "s" bold,!italic,24pt · color|region_color T "#RRGGBB" [tol=dE] · visual_match [T] "p" [min=s] · file "p" [contains "s"] · front "App" · changed [T] · check "q?" · `{=expr}`.
    Save: `key cmd+s -> exists @sheet`, `type "/abs/path.ext"`, `press @btn"Save" -> gone @sheet within 10s`, `done: file "/abs/path.ext"`.
    `succeeded`=`done:` proven; `completed`=steps ran.
    """

    /// A normalized `0..1` region crop, optionally bound to the active `CanvasFrame` (`"canvas:x,y,w,h"`).
    public struct RegionSpec: Sendable, Equatable {
        public var rect: ScreenRect
        public var inCanvas: Bool

        public init(rect: ScreenRect, inCanvas: Bool = false) {
            self.rect = rect
            self.inCanvas = inCanvas
        }
    }

    /// Parses a normalized `"x,y,w,h"` crop string with values in `0...1` and positive width/height.
    public static func parseNormalizedRegion(_ raw: String) -> ScreenRect? {
        let parts = raw.split(whereSeparator: { $0 == "," || $0.isWhitespace }).compactMap { Double($0) }
        guard parts.count == 4, parts.allSatisfy(\.isFinite) else { return nil }
        let (x, y, w, h) = (parts[0], parts[1], parts[2], parts[3])
        guard x >= 0, x <= 1, y >= 0, y <= 1, w > 0, h > 0, x + w <= 1.001, y + h <= 1.001 else { return nil }
        return ScreenRect(x: x, y: y, width: min(w, 1 - x), height: min(h, 1 - y))
    }

    /// Parses `"x,y,w,h"` or `"canvas:x,y,w,h"` with normalized `0...1` bounds and positive width/height.
    public static func parseRegionSpec(_ raw: String) -> RegionSpec? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("canvas:") {
            let rest = String(trimmed.dropFirst("canvas:".count))
            guard let rect = parseNormalizedRegion(rest) else { return nil }
            return RegionSpec(rect: rect, inCanvas: true)
        }
        guard let rect = parseNormalizedRegion(trimmed) else { return nil }
        return RegionSpec(rect: rect, inCanvas: false)
    }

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
        if tool == "look" {
            if let need = arguments["need"]?.string, ObservationRenderer.parseNeed(need) == nil {
                return "`need` must be a comma-separated list of controls, text, windows, menu, all (got \"\(need.prefix(40))\")"
            }
            if let region = arguments["region"]?.string, parseRegionSpec(region) == nil {
                return "`region` must be normalized \"[canvas:]x,y,w,h\" in 0..1 with positive width and height (got \"\(region.prefix(40))\")"
            }
            if let canvasRect = arguments["canvas_rect"]?.string,
               canvasRect.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "auto",
               parseNormalizedRegion(canvasRect) == nil {
                return "`canvas_rect` must be normalized \"x,y,w,h\" in 0..1 with positive width and height, or \"auto\" (got \"\(canvasRect.prefix(40))\")"
            }
            if let probes = arguments["probe"]?.array {
                for (i, item) in probes.enumerated() {
                    if let s = item.string, GoalArguments.parseProbeSpec(s) == nil {
                        return "`probe` item \(i + 1) must be \"canvas@(x,y[,w,h])\" or \"w1@(x,y[,w,h])\" in 0..1 (got \"\(s.prefix(40))\")"
                    }
                }
            }
            if let preview = arguments["topology"]?["preview_fill"]?.string, GoalArguments.parseProbeSpec(preview) == nil {
                return "`topology`.preview_fill must be \"canvas@(x,y)\" or \"w1@(x,y)\" in 0..1 (got \"\(preview.prefix(40))\")"
            }
        }
        if tool == "act", let roi = arguments["image_roi"]?.string, parseRegionSpec(roi) == nil {
            return "`image_roi` must be normalized \"[canvas:]x,y,w,h\" in 0..1 with positive width and height (got \"\(roi.prefix(40))\")"
        }
        for key in (schema["required"]?.array ?? []).compactMap(\.string) where arguments[key] == nil {
            return "`\(key)` is required"
        }
        return nil
    }

    private static func matchesRuntimeType(_ value: JSONValue, schemaType: String?) -> Bool {
        switch (value, schemaType) {
        case (.bool, "boolean"), (.string, "string"), (.number, "integer"), (.number, "number"),
             (.array, "array"), (.object, "object"):
            return true
        default:
            return false
        }
    }

    private static func invalid(_ value: JSONValue, _ schema: JSONValue, name: String) -> String? {
        if let variants = schema["oneOf"]?.array ?? schema["anyOf"]?.array {
            var matchedTypeProblem: String?
            var fallbackProblems: [String] = []
            for variant in variants {
                if let problem = invalid(value, variant, name: name) {
                    if matchedTypeProblem == nil, matchesRuntimeType(value, schemaType: variant["type"]?.string) {
                        matchedTypeProblem = problem
                    }
                    fallbackProblems.append(problem)
                } else {
                    return nil
                }
            }
            return matchedTypeProblem ?? fallbackProblems.last ?? "\(name) has invalid value (got \(value.debugText))"
        }
        switch schema["type"]?.string {
        case "integer":
            guard case .number(let n) = value, n.isFinite, n.rounded() == n, abs(n) <= 9.0e15 else {
                return "\(name) must be a whole number (got \(value.debugText))"
            }
            if let allowed = schema["enum"]?.array?.compactMap(\.int), !allowed.contains(Int(n)) {
                return "\(name) must be one of \(allowed.map(String.init).joined(separator: ", ")) (got \(Int(n)))"
            }
            if let lo = schema["minimum"]?.number, n < lo { return "\(name) must be at least \(Int(lo)) (got \(Int(n)))" }
            if let hi = schema["maximum"]?.number, n > hi { return "\(name) must be at most \(Int(hi)) (got \(Int(n)))" }
        case "number":
            guard case .number(let n) = value, n.isFinite else {
                return "\(name) must be a finite number (got \(value.debugText))"
            }
            if let lo = schema["minimum"]?.number, n < lo { return "\(name) must be at least \(lo) (got \(n))" }
            if let hi = schema["maximum"]?.number, n > hi { return "\(name) must be at most \(hi) (got \(n))" }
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
            if let props = schema["properties"]?.object {
                let forbidExtra = schema["additionalProperties"]?.bool == false
                for (k, v) in members.sorted(by: { $0.key < $1.key }) {
                    if let prop = props[k] {
                        if let problem = invalid(v, prop, name: "\(name).\(k)") { return problem }
                    } else if forbidExtra {
                        return "unknown argument `\(k)` in \(name) (takes \(props.keys.sorted().map { "`\($0)`" }.joined(separator: ", ")))"
                    }
                }
            } else if let member = schema["additionalProperties"], member.object != nil {
                for (k, v) in members.sorted(by: { $0.key < $1.key }) { if let problem = invalid(v, member, name: "\(name).\(k)") { return problem } }
            }
        default:
            break
        }
        return nil
    }
}
