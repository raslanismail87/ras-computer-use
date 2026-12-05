import Foundation

/// Spatial relationship between a candidate control and a nearby anchor element.
public enum SpatialRelation: String, Codable, Hashable, Sendable, CaseIterable {
    case near
    case rightOf = "right_of"
    case leftOf = "left_of"
    case below
    case above
}

/// Structural, spatial, ordinal or table-cell narrowing applied to a `Target`.
public indirect enum TargetScope: Codable, Hashable, Sendable {
    case inside(Target)
    case spatial(SpatialRelation, Target)
    case ordinal(Int)
    case cell(row: String?, col: String?)
}

/// Native target bound to the active live-guarded `CanvasFrame` (`canvas`, `canvas@(u,v)`, `r#`, or `r#@seed`).
public enum CanvasTarget: Codable, Hashable, Sendable {
    /// The active `CanvasFrame` itself (`canvas`, or `canvas@(u,v)` when paired with `Target.relative`).
    case frame
    /// A detected region inside the active `CanvasFrame` (`r1` or `r1@seed`).
    case region(id: String, useSeed: Bool)
}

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
    /// useful when a location has no separate accessibility element.
    public var relative: ScreenPoint?
    /// What a bare ref named in the snapshot its plan was made from. Set by the executor, never written in plans and
    /// ignored by equality: later snapshots number elements and windows afresh, so checks find the element again by it.
    public var anchor: Anchor?
    /// Optional structural, spatial, ordinal or table-cell scope narrowing candidate resolution.
    public var scope: TargetScope?
    /// Ordered alternative targets tried only when earlier targets fail with `notFound` (never masking ambiguity/blocks).
    public var fallbacks: [Target]
    /// Native canvas-frame target (`canvas`, `canvas@(u,v)`, `r#`, `r#@seed`), resolved live against `CanvasFrame`.
    public var canvasTarget: CanvasTarget?

    public enum Anchor: Codable, Hashable, Sendable {
        case element(Fingerprint)
        case window(id: UInt32?, title: String, frame: ScreenRect?)
        case visualMark(VisualMark)
    }

    private enum CodingKeys: String, CodingKey {
        case ref, role, label, identifier, text, mark, window, point, relative, anchor, scope, fallbacks, canvasTarget
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ref = try c.decodeIfPresent(String.self, forKey: .ref)
        self.role = try c.decodeIfPresent(String.self, forKey: .role)
        self.label = try c.decodeIfPresent(String.self, forKey: .label)
        self.identifier = try c.decodeIfPresent(String.self, forKey: .identifier)
        self.text = try c.decodeIfPresent(String.self, forKey: .text)
        self.mark = try c.decodeIfPresent(String.self, forKey: .mark)
        self.window = try c.decodeIfPresent(String.self, forKey: .window)
        self.point = try c.decodeIfPresent(ScreenPoint.self, forKey: .point)
        self.relative = try c.decodeIfPresent(ScreenPoint.self, forKey: .relative)
        self.anchor = try c.decodeIfPresent(Anchor.self, forKey: .anchor)
        self.scope = try c.decodeIfPresent(TargetScope.self, forKey: .scope)
        self.fallbacks = try c.decodeIfPresent([Target].self, forKey: .fallbacks) ?? []
        self.canvasTarget = try c.decodeIfPresent(CanvasTarget.self, forKey: .canvasTarget)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(ref, forKey: .ref)
        try c.encodeIfPresent(role, forKey: .role)
        try c.encodeIfPresent(label, forKey: .label)
        try c.encodeIfPresent(identifier, forKey: .identifier)
        try c.encodeIfPresent(text, forKey: .text)
        try c.encodeIfPresent(mark, forKey: .mark)
        try c.encodeIfPresent(window, forKey: .window)
        try c.encodeIfPresent(point, forKey: .point)
        try c.encodeIfPresent(relative, forKey: .relative)
        try c.encodeIfPresent(anchor, forKey: .anchor)
        try c.encodeIfPresent(scope, forKey: .scope)
        if !fallbacks.isEmpty { try c.encode(fallbacks, forKey: .fallbacks) }
        try c.encodeIfPresent(canvasTarget, forKey: .canvasTarget)
    }

    public static func == (a: Target, b: Target) -> Bool {
        a.ref == b.ref && a.role == b.role && a.label == b.label && a.identifier == b.identifier && a.text == b.text
            && a.mark == b.mark && a.window == b.window && a.point == b.point && a.relative == b.relative
            && a.scope == b.scope && a.fallbacks == b.fallbacks && a.canvasTarget == b.canvasTarget
    }

    public func hash(into h: inout Hasher) {
        h.combine(ref); h.combine(role); h.combine(label); h.combine(identifier); h.combine(text)
        h.combine(mark); h.combine(window); h.combine(point); h.combine(relative)
        h.combine(scope); h.combine(fallbacks); h.combine(canvasTarget)
    }

    public init(ref: String? = nil, role: String? = nil, label: String? = nil, identifier: String? = nil, text: String? = nil,
                mark: String? = nil, window: String? = nil, point: ScreenPoint? = nil, relative: ScreenPoint? = nil,
                anchor: Anchor? = nil, scope: TargetScope? = nil, fallbacks: [Target] = [],
                canvasTarget: CanvasTarget? = nil) {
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
        self.scope = scope
        self.fallbacks = fallbacks
        self.canvasTarget = canvasTarget
    }

    /// The target without its relative point: the container the point lies in.
    public var container: Target {
        var t = self
        t.relative = nil
        return t
    }

    /// True when neither this target nor any fallback/scope requires a visual-model `mark"..."` query.
    var hasNoVisualQuery: Bool {
        guard mark == nil else { return false }
        if let scope {
            switch scope {
            case .inside(let inner), .spatial(_, let inner):
                if !inner.hasNoVisualQuery { return false }
            case .ordinal, .cell:
                break
            }
        }
        return fallbacks.allSatisfy(\.hasNoVisualQuery)
    }

    /// Substitutes `{name}` placeholders across this target, its scope and its fallbacks.
    public func substituting(_ params: [String: String], data: [String: String] = [:]) -> Target {
        func sub(_ s: String?) -> String? { s.map { Program.substitute($0, params, data: data) } }
        var t = self
        t.label = sub(t.label)
        t.text = sub(t.text)
        t.mark = sub(t.mark)
        t.window = sub(t.window)
        t.identifier = sub(t.identifier)
        if let scope = t.scope {
            switch scope {
            case .inside(let inner):
                t.scope = .inside(inner.substituting(params, data: data))
            case .spatial(let rel, let anchorTarget):
                t.scope = .spatial(rel, anchorTarget.substituting(params, data: data))
            case .ordinal(let n):
                t.scope = .ordinal(n)
            case .cell(let row, let col):
                t.scope = .cell(row: sub(row), col: sub(col))
            }
        }
        if !t.fallbacks.isEmpty {
            t.fallbacks = t.fallbacks.map { $0.substituting(params, data: data) }
        }
        return t
    }

    /// The plan-language spelling, which the parser reads back to the same target.
    public var description: String {
        var s: String
        if let point {
            s = "(\(PlanDSL.number(point.x)),\(PlanDSL.number(point.y)))"
        } else if let canvasTarget {
            switch canvasTarget {
            case .frame: s = "canvas"
            case .region(let id, let useSeed): s = useSeed ? "\(id)@seed" : id
            }
        } else if let ref {
            s = ref
        } else if let mark {
            s = "mark" + PlanDSL.quote(mark)
        } else if let text {
            s = "text" + PlanDSL.quote(text)
        } else {
            s = "@" + (role ?? "")
            if let label { s += PlanDSL.quote(label) }
            if let identifier { s += "#\(identifier)" }
        }
        let relSuffix = (point == nil ? relative : nil).map { "@(\(PlanDSL.number($0.x)),\(PlanDSL.number($0.y)))" } ?? ""
        if case .cell(let row, let col)? = scope {
            var parts: [String] = []
            if let row { parts.append("row=" + PlanDSL.quote(row)) }
            if let col { parts.append("col=" + PlanDSL.quote(col)) }
            s += "[" + parts.joined(separator: ", ") + "]" + relSuffix
        } else {
            s += relSuffix
            if let scope {
                switch scope {
                case .inside(let inner):
                    s += " inside \(inner)"
                case .spatial(let rel, let anchorTarget):
                    s += " \(rel.rawValue) \(anchorTarget)"
                case .ordinal(let n):
                    s += " #\(n)"
                case .cell:
                    break
                }
            }
        }
        // The point comes before the window: `@AXImage"Canvas"@(0.5,0.5) in "Doc"`.
        if let window, ref == nil, point == nil, canvasTarget == nil { s += " in " + PlanDSL.quote(window) }
        if !fallbacks.isEmpty {
            s = ([s] + fallbacks.map(\.description)).joined(separator: " | ")
        }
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
    /// The target, or anything inside it (a table's cells, a list's rows), shows the text.
    case contains(Target, String)
    case focused(Target)
    case frontmost(String)
    case regionChanged(Target?)
    case fileExists(String)
    /// The file at the path holds the text (read from disk; for text formats such as SVG, RTF, CSV or plain text).
    case fileContains(String, String)
    /// Text formatting read through accessibility: traits such as "bold", "!italic", "underline", "strikethrough".
    case styled(Target?, String, [String])
    /// The colour a control or region shows, read from the window's pixels ("#RRGGBB").
    case colorIs(Target, String)
    /// A yes/no question about the screen, answered by the visual judge.
    case check(String)
    case all([Condition])
    /// Disjunction of conditions (`A or B`).
    case any([Condition])
    /// Negation of a deterministic condition (`!exists T`, `!ocr_contains ...`).
    case not(Condition)
    /// Local Vision OCR inside the target (or focused window when nil) contains the given text.
    case ocrContains(Target?, String)
    /// Average sRGB color of a target region matches `#RRGGBB`.
    case regionColor(Target, String)
    /// Live target crop (or active canvas/window when nil) structurally matches a local reference image (`score >= minScore`).
    case visualMatch(Target?, String, Double)

    public var description: String {
        let q = PlanDSL.quote
        switch self {
        case .windowAppears(let t): return "window " + q(t)
        case .windowGone(let t): return "gone window " + q(t)
        case .exists(let t): return "exists \(t)"
        case .gone(let t): return "gone \(t)"
        case .valueEquals(let t, let v): return "value \(t) " + q(v)
        case .contains(let t, let v): return "contains \(t) " + q(v)
        case .focused(let t): return "focused \(t)"
        case .frontmost(let a): return "front " + q(a)
        case .regionChanged(let t): return "changed \(t.map(\.description) ?? "window")"
        case .fileExists(let p): return "file " + q(p)
        case .fileContains(let p, let t): return "file " + q(p) + " contains " + q(t)
        case .styled(let t, let text, let traits):
            return (["style"] + (t.map { [$0.description] } ?? []) + [q(text), traits.joined(separator: ",")]).joined(separator: " ")
        case .colorIs(let t, let spec):
            if let parsed = ColourSample.parseSpec(spec), let tol = parsed.deltaE {
                return "color \(t) " + q(parsed.hex) + " tol=\(PlanDSL.number(tol))"
            }
            return "color \(t) " + q(spec)
        case .check(let c): return "check " + q(c)
        case .all(let cs): return cs.map(\.description).joined(separator: " and ")
        case .any(let cs): return cs.map(\.description).joined(separator: " or ")
        case .not(let c): return "!\(c.description)"
        case .ocrContains(let t, let text):
            return (["ocr_contains"] + (t.map { [$0.description] } ?? []) + [q(text)]).joined(separator: " ")
        case .regionColor(let t, let spec):
            if let parsed = ColourSample.parseSpec(spec), let tol = parsed.deltaE {
                return "region_color \(t) " + q(parsed.hex) + " tol=\(PlanDSL.number(tol))"
            }
            return "region_color \(t) " + q(spec)
        case .visualMatch(let t, let path, let minScore):
            return (["visual_match"] + (t.map { [$0.description] } ?? []) + [q(path), "min=\(PlanDSL.number(minScore))"]).joined(separator: " ")
        }
    }

    /// True when the condition can be decided without a model call.
    public var isDeterministic: Bool {
        switch self {
        case .check: return false
        case .exists(let target), .gone(let target), .colorIs(let target, _), .contains(let target, _),
             .regionColor(let target, _):
            return target.hasNoVisualQuery
        case .ocrContains(let target, _), .visualMatch(let target, _, _):
            return target?.hasNoVisualQuery ?? true
        case .all(let cs), .any(let cs):
            return cs.allSatisfy(\.isDeterministic)
        case .not(let c):
            if case .regionChanged = c { return false }
            return c.isDeterministic
        default: return true
        }
    }
}

public enum StepAction: String, Codable, Sendable, CaseIterable {
    case press, click, dclick, rclick, type, set, select, key, menu, focus, drag, scroll, hover, wait, launch, activate, escalate
    /// Runs a verified procedure from skill memory, named by its template with the placeholders filled in.
    case call
    /// Strokes inside the target: SVG path data or a point list, mapped into the target's frame.
    case draw
    /// Inserts text with one paste (bulk text, or tab-separated rows into a table).
    case paste
    /// Holds a key down until `keyup` (a modifier during clicks and drags, a shuttle key).
    case keydown, keyup
    /// Reveals an off-viewport or virtualized target inside its scroll container (`scroll_to T [in C]`).
    case scrollTo = "scroll_to"
    /// Switches execution context to another running app inside a multi-app program (`app "Name"`).
    case app
    /// Captures literal text/value from a target into a tainted variable (`read e5 -> {var}`).
    case read
    /// Single-pass guarded conditional step (`if <cond> : <step> [; <step> ...]`).
    case conditional = "if"
    /// Opens a file directly in the target app (`open "/abs/path"`).
    case openFile = "open"
    /// Declaratively binds or updates the active `CanvasFrame` (`frame canvas = w1@(x,y,w,h)` or `frame canvas = r#`).
    case frame
}

public struct Step: Codable, Hashable, Sendable {
    public var id: Int
    public var action: StepAction
    public var target: Target?
    /// Second target (drag destination, or `scroll_to` container).
    public var to: Target?
    /// Text to type / value to set / key combo / escalation reason / app name / variable name for `read`.
    public var text: String?
    public var menu: [String]?
    public var amount: Double?
    public var expect: Condition?
    public var timeoutMs: Int?
    /// Modifier keys held during a click, drag, scroll or draw (`with shift+cmd`).
    public var modifiers: [Modifier]?
    /// Horizontal amount of a scroll.
    public var amountX: Double?
    /// Named settings of an act (`key=value` words), such as a draw's `box`, `fit`, `pressure` and `speed`.
    public var options: [String: String]?
    /// Ordered alternative menu paths tried when `menu` is not found (`menu "A › B" | "C › D"`).
    public var menuFallbacks: [[String]]?
    /// Deterministic guard condition for `conditional` (`if`) steps.
    public var guardCondition: Condition?
    /// Inline sub-steps executed when `guardCondition` holds (flat, non-nested).
    public var branchSteps: [Step]?

    public init(id: Int, action: StepAction, target: Target? = nil, to: Target? = nil, text: String? = nil, menu: [String]? = nil,
                amount: Double? = nil, expect: Condition? = nil, timeoutMs: Int? = nil, modifiers: [Modifier]? = nil,
                amountX: Double? = nil, options: [String: String]? = nil, menuFallbacks: [[String]]? = nil,
                guardCondition: Condition? = nil, branchSteps: [Step]? = nil) {
        self.modifiers = modifiers
        self.amountX = amountX
        self.options = options
        self.menuFallbacks = menuFallbacks
        self.guardCondition = guardCondition
        self.branchSteps = branchSteps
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

    public static func openFile(id: Int = 1, path: String, expect: Condition? = nil, timeoutMs: Int? = nil) -> Step {
        Step(id: id, action: .openFile, text: path, expect: expect, timeoutMs: timeoutMs)
    }

    /// Replaces `{name}` placeholders with parameter values, and with `data`: final values that are put in as they
    /// are (see `Program.substitute`).
    public func substituting(_ params: [String: String], data: [String: String] = [:]) -> Step {
        func sub(_ s: String?) -> String? { s.map { Program.substitute($0, params, data: data) } }
        var s = self
        s.target = target?.substituting(params, data: data)
        s.to = to?.substituting(params, data: data)
        s.text = sub(text)
        s.menu = menu?.map { sub($0)! }
        s.menuFallbacks = menuFallbacks?.map { $0.map { sub($0)! } }
        s.options = options?.mapValues { sub($0)! }
        s.expect = expect.map { $0.substituting(params, data: data) }
        s.guardCondition = guardCondition.map { $0.substituting(params, data: data) }
        s.branchSteps = branchSteps?.map { $0.substituting(params, data: data) }
        // A key that a parameter named is spelled as the parser spells keys: modifiers in one order, keys by one name.
        if [.key, .keydown, .keyup].contains(action), let combo = s.text.flatMap({ PlanDSL.keyCombo($0, holding: action != .key) }) {
            s.text = combo.text
        }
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
        case .contains(let x, let v): return .contains(f(x), v)
        case .focused(let x): return .focused(f(x))
        case .regionChanged(let x): return .regionChanged(x.map(f))
        case .styled(let x, let text, let traits): return .styled(x.map(f), text, traits)
        case .colorIs(let x, let hex): return .colorIs(f(x), hex)
        case .all(let cs): return .all(cs.map { $0.mapTargets(f) })
        case .any(let cs): return .any(cs.map { $0.mapTargets(f) })
        case .not(let c): return .not(c.mapTargets(f))
        case .ocrContains(let x, let text): return .ocrContains(x.map(f), text)
        case .regionColor(let x, let hex): return .regionColor(f(x), hex)
        case .visualMatch(let x, let path, let minScore): return .visualMatch(x.map(f), path, minScore)
        case .windowAppears, .windowGone, .frontmost, .fileExists, .fileContains, .check: return self
        }
    }

    /// The condition with `f` applied to every value it compares a target with (not to targets, paths or questions).
    public func mapValues(_ f: (String) -> String) -> Condition {
        switch self {
        case .valueEquals(let x, let v): return .valueEquals(x, f(v))
        case .contains(let x, let v): return .contains(x, f(v))
        case .styled(let x, let text, let traits): return .styled(x, f(text), traits)
        case .ocrContains(let x, let text): return .ocrContains(x, f(text))
        case .all(let cs): return .all(cs.map { $0.mapValues(f) })
        case .any(let cs): return .any(cs.map { $0.mapValues(f) })
        case .not(let c): return .not(c.mapValues(f))
        default: return self
        }
    }

    public func substituting(_ p: [String: String], data: [String: String] = [:]) -> Condition {
        func t(_ x: Target) -> Target { x.substituting(p, data: data) }
        func sub(_ s: String) -> String { Program.substitute(s, p, data: data) }
        switch self {
        case .windowAppears(let s): return .windowAppears(sub(s))
        case .windowGone(let s): return .windowGone(sub(s))
        case .exists(let x): return .exists(t(x))
        case .gone(let x): return .gone(t(x))
        case .valueEquals(let x, let v): return .valueEquals(t(x), sub(v))
        case .contains(let x, let v): return .contains(t(x), sub(v))
        case .focused(let x): return .focused(t(x))
        case .frontmost(let s): return .frontmost(sub(s))
        case .regionChanged(let x): return .regionChanged(x.map(t))
        case .fileExists(let s): return .fileExists(sub(s))
        case .fileContains(let s, let t): return .fileContains(sub(s), sub(t))
        case .styled(let x, let text, let traits): return .styled(x.map(t), sub(text), traits)
        case .colorIs(let x, let hex): return .colorIs(t(x), sub(hex))
        case .check(let s): return .check(sub(s))
        case .all(let cs): return .all(cs.map { $0.substituting(p, data: data) })
        case .any(let cs): return .any(cs.map { $0.substituting(p, data: data) })
        case .not(let c): return .not(c.substituting(p, data: data))
        case .ocrContains(let x, let text): return .ocrContains(x.map(t), sub(text))
        case .regionColor(let x, let hex): return .regionColor(t(x), sub(hex))
        case .visualMatch(let x, let path, let minScore): return .visualMatch(x.map(t), sub(path), minScore)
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
    /// Reusable macros declared with `export def name(params) ... end` for verified promotion into `AppAtlas`.
    public var exportedMacros: [ExportedMacro]

    private enum CodingKeys: String, CodingKey {
        case template, params, steps, handlers, doneWhen, next, exportedMacros
    }

    public init(template: String? = nil, params: [String: String] = [:], steps: [Step], handlers: [Handler] = [], doneWhen: Condition? = nil,
                next: String? = nil, exportedMacros: [ExportedMacro] = []) {
        self.template = template
        self.params = params
        self.steps = steps
        self.handlers = handlers
        self.doneWhen = doneWhen
        self.next = next
        self.exportedMacros = exportedMacros
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.template = try c.decodeIfPresent(String.self, forKey: .template)
        self.params = try c.decodeIfPresent([String: String].self, forKey: .params) ?? [:]
        self.steps = try c.decode([Step].self, forKey: .steps)
        self.handlers = try c.decodeIfPresent([Handler].self, forKey: .handlers) ?? []
        self.doneWhen = try c.decodeIfPresent(Condition.self, forKey: .doneWhen)
        self.next = try c.decodeIfPresent(String.self, forKey: .next)
        self.exportedMacros = try c.decodeIfPresent([ExportedMacro].self, forKey: .exportedMacros) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(template, forKey: .template)
        try c.encode(params, forKey: .params)
        try c.encode(steps, forKey: .steps)
        try c.encode(handlers, forKey: .handlers)
        try c.encodeIfPresent(doneWhen, forKey: .doneWhen)
        try c.encodeIfPresent(next, forKey: .next)
        if !exportedMacros.isEmpty { try c.encode(exportedMacros, forKey: .exportedMacros) }
    }

    /// Fills in `{name}` placeholders, then works out every `{=expression}` exactly.
    /// `{name}` is the parameter's value, `{name:name}` the last component of a path value (the file's name).
    public static func substitute(_ s: String, _ params: [String: String]) -> String {
        substitute(s, params, data: [:])
    }

    /// `substitute` with `data`: values that are final and not the plan's own text (a caller's table or note, a
    /// parameter that is worked out already). One that holds braces is put in as it is and nothing in it is read
    /// again, neither as a placeholder nor as an expression; one without braces may be part of an expression of the
    /// text (`{={n}*2}`). A name in `data` takes the place of the parameter of that name.
    static func substitute(_ s: String, _ params: [String: String], data: [String: String]) -> String {
        // One pass over the text, so a value is never read for placeholders and the outcome does not depend on the
        // order of the parameters. The text is kept in pieces around the data that holds braces.
        var pieces: [String] = []
        var sealed: [String] = []
        var open = s
        if !(params.isEmpty && data.isEmpty), s.contains("{") {
            let ns = s as NSString
            open = ""
            var at = 0
            for m in placeholder.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
                let name = ns.substring(with: m.range(at: 1))
                let key = data[name] != nil || params[name] != nil ? name : name.hasSuffix(":name") ? String(name.dropLast(5)) : name
                guard var value = data[key] ?? params[key] else { continue }
                if key != name { value = (value as NSString).lastPathComponent }
                open += ns.substring(with: NSRange(location: at, length: m.range.location - at))
                at = m.range.location + m.range.length
                if data[key] != nil, value.contains("{") || value.contains("}") {
                    pieces.append(open)
                    sealed.append(value)
                    open = ""
                } else {
                    open += value
                }
            }
            open += ns.substring(from: at)
        }
        pieces.append(open)
        // A numeric parameter named inside an expression ("{=width}", "{=width*2}") stands for its value.
        let numbers = params.merging(data) { _, final in final }.filter { $0.value.range(of: #"^-?\d+(\.\d+)?$"#, options: .regularExpression) != nil }
        var out = ""
        for (i, piece) in pieces.enumerated() {
            var text = piece
            if !numbers.isEmpty, text.contains("{=") {
                for m in Arithmetic.innermost.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                    guard let r = Range(m.range(at: 1), in: text) else { continue }
                    var expr = String(text[r])
                    for (k, v) in numbers {
                        expr = expr.replacingOccurrences(of: "\\b" + NSRegularExpression.escapedPattern(for: k) + "\\b", with: v, options: .regularExpression)
                    }
                    text.replaceSubrange(r, with: expr)
                }
            }
            out += Arithmetic.substitute(text) + (i < sealed.count ? sealed[i] : "")
        }
        return out
    }

    /// Single-pass literal `{var}` substitution for tainted UI values captured via `read`.
    /// Never evaluates `{=...}` expressions and never re-expands braces inside substituted values.
    public static func substituteTainted(_ s: String, _ tainted: [String: String]) -> String {
        guard !tainted.isEmpty, s.contains("{") else { return s }
        let ns = s as NSString
        var out = ""
        var at = 0
        for m in placeholder.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: m.range(at: 1))
            guard !name.hasPrefix("="), let value = tainted[name] else { continue }
            out += ns.substring(with: NSRange(location: at, length: m.range.location - at))
            out += value
            at = m.range.location + m.range.length
        }
        out += ns.substring(from: at)
        return out
    }

    /// A `{name}` with nothing else in braces inside it.
    static let placeholder = try! NSRegularExpression(pattern: #"\{([^{}]+)\}"#)

    /// Whether the text still names a value to fill in (`{name}`; a lone brace is a character).
    static func hasPlaceholder(_ s: String) -> Bool {
        s.contains("{") && placeholder.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }

    /// The program with all placeholders filled in.
    public var resolved: Program { resolved(with: [:]) }

    /// The program with all placeholders filled in, from its own parameters and from `inputs`, the values the caller
    /// supplied by name. An input takes the place of a parameter of the same name; neither is copied into `params`, so
    /// a program written out again (for a replan, as a skill) still only refers to them.
    public func resolved(with inputs: [String: String]) -> Program {
        // The program's own parameters are templates: they may refer to each other and to inputs
        // (`param path = {folder}/a.txt`) and hold expressions. An input is data: it is put in once, as it is.
        var own = params.filter { inputs[$0.key] == nil }
        for _ in 0..<4 {
            var changed = false
            for (name, value) in own where value.contains("{") {
                let filled = Program.substitute(value, own.filter { $0.key != name })
                if filled != value {
                    own[name] = filled
                    changed = true
                }
            }
            if !changed { break }
        }
        if !inputs.isEmpty { own = own.mapValues { Program.substitute($0, [:], data: inputs) } }
        // Worked out, a parameter is final too: one that took in an input's braces is not read again either.
        let values = own.merging(inputs) { _, input in input }
        var p = self
        p.steps = steps.map { $0.substituting([:], data: values) }
        p.handlers = handlers.map { Handler(when: $0.when.substituting([:], data: values), steps: $0.steps.map { $0.substituting([:], data: values) }) }
        p.doneWhen = doneWhen?.substituting([:], data: values)
        p.next = next.map { Program.substitute($0, [:], data: values) }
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
    /// Time the run has left for this planning call and everything after it (nil = unbounded).
    public var remainingMs: Int?
    /// Values the caller supplied by name (a table, a long text, path data): a plan uses them as `{name}` and never
    /// copies them out. Each entry is the name with a short preview of its value.
    public var inputs: [String]

    public init(goal: String, observation: String, failure: String? = nil, previous: Program? = nil, sessionId: String,
                procedures: [String] = [], contract: GoalContract? = nil, visualUnavailable: Bool = false, done: [String] = [],
                continuation: String? = nil, remainingMs: Int? = nil, inputs: [String] = []) {
        self.remainingMs = remainingMs
        self.inputs = inputs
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
