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
    /// Offset in screen points relative to the live pointer (`cursor` = `(0,0)`, `cursor+(dx,dy)`, `cursor-(dx,dy)`).
    public var cursorOffset: ScreenPoint?
    /// When true, `label` is matched strictly as literal text (case-insensitive, exact role, no regex/partial/OCR
    /// fallback) so learned parameter-named targets cannot select regex look-alikes (R18-04). Omitted when false.
    public var literalLabel: Bool
    /// When true, the learned target came from a list item's displayed value (`Fingerprint.item`) and must match only
    /// a live non-grid, non-editing list item's `value` — never auxiliary names like `identifier` or `help` (R19-05).
    /// Omitted from JSON when false.
    public var literalItem: Bool

    /// True when this target requires strict literal identity matching (R18-04, R19-04, R19-05).
    public var isLiteralIdentity: Bool { literalLabel || literalItem }

    public enum Anchor: Codable, Hashable, Sendable {
        case element(Fingerprint)
        case window(id: UInt32?, title: String, frame: ScreenRect?)
        case visualMark(VisualMark)
    }

    private enum CodingKeys: String, CodingKey {
        case ref, role, label, identifier, text, mark, window, point, relative, anchor, scope, fallbacks, canvasTarget, cursorOffset, literalLabel, literalItem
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
        self.cursorOffset = try c.decodeIfPresent(ScreenPoint.self, forKey: .cursorOffset)
        self.literalLabel = try c.decodeIfPresent(Bool.self, forKey: .literalLabel) ?? false
        self.literalItem = try c.decodeIfPresent(Bool.self, forKey: .literalItem) ?? false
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
        try c.encodeIfPresent(cursorOffset, forKey: .cursorOffset)
        if literalLabel { try c.encode(true, forKey: .literalLabel) }
        if literalItem { try c.encode(true, forKey: .literalItem) }
    }

    public static func == (a: Target, b: Target) -> Bool {
        a.ref == b.ref && a.role == b.role && a.label == b.label && a.identifier == b.identifier && a.text == b.text
            && a.mark == b.mark && a.window == b.window && a.point == b.point && a.relative == b.relative
            && a.scope == b.scope && a.fallbacks == b.fallbacks && a.canvasTarget == b.canvasTarget
            && a.cursorOffset == b.cursorOffset && a.literalLabel == b.literalLabel && a.literalItem == b.literalItem
    }

    public func hash(into h: inout Hasher) {
        h.combine(ref); h.combine(role); h.combine(label); h.combine(identifier); h.combine(text)
        h.combine(mark); h.combine(window); h.combine(point); h.combine(relative)
        h.combine(scope); h.combine(fallbacks); h.combine(canvasTarget); h.combine(cursorOffset); h.combine(literalLabel); h.combine(literalItem)
    }

    public init(ref: String? = nil, role: String? = nil, label: String? = nil, identifier: String? = nil, text: String? = nil,
                mark: String? = nil, window: String? = nil, point: ScreenPoint? = nil, relative: ScreenPoint? = nil,
                anchor: Anchor? = nil, scope: TargetScope? = nil, fallbacks: [Target] = [],
                canvasTarget: CanvasTarget? = nil, cursorOffset: ScreenPoint? = nil,
                literalLabel: Bool = false, literalItem: Bool = false) {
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
        self.cursorOffset = cursorOffset
        self.literalLabel = literalLabel
        self.literalItem = literalItem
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
        var budget = Program.SubstitutionBudget(remaining: .max)
        return substituting(params, data: data, budget: &budget)
    }

    func substituting(_ params: [String: String], data: [String: String], budget: inout Program.SubstitutionBudget) -> Target {
        guard !budget.exceeded else { return self }
        func sub(_ s: String?) -> String? { s.map { Program.substituteBounded($0, params, data: data, budget: &budget) } }
        var t = self
        t.label = sub(t.label)
        t.text = sub(t.text)
        t.mark = sub(t.mark)
        t.window = sub(t.window)
        t.identifier = sub(t.identifier)
        if let scope = t.scope {
            switch scope {
            case .inside(let inner):
                t.scope = .inside(inner.substituting(params, data: data, budget: &budget))
            case .spatial(let rel, let anchorTarget):
                t.scope = .spatial(rel, anchorTarget.substituting(params, data: data, budget: &budget))
            case .ordinal(let n):
                t.scope = .ordinal(n)
            case .cell(let row, let col):
                t.scope = .cell(row: sub(row), col: sub(col))
            }
        }
        if !t.fallbacks.isEmpty {
            t.fallbacks = t.fallbacks.map { $0.substituting(params, data: data, budget: &budget) }
        }
        return t
    }

    func mapStrings(_ f: (String) -> String) -> Target {
        var t = self
        t.label = t.label.map(f)
        t.text = t.text.map(f)
        t.mark = t.mark.map(f)
        t.window = t.window.map(f)
        t.identifier = t.identifier.map(f)
        if let scope = t.scope {
            switch scope {
            case .inside(let inner): t.scope = .inside(inner.mapStrings(f))
            case .spatial(let rel, let inner): t.scope = .spatial(rel, inner.mapStrings(f))
            case .ordinal: break
            case .cell(let row, let col): t.scope = .cell(row: row.map(f), col: col.map(f))
            }
        }
        if !t.fallbacks.isEmpty { t.fallbacks = t.fallbacks.map { $0.mapStrings(f) } }
        return t
    }

    func hasTarget(matching predicate: (Target) -> Bool) -> Bool {
        if predicate(self) { return true }
        if let scope {
            switch scope {
            case .inside(let inner), .spatial(_, let inner):
                if inner.hasTarget(matching: predicate) { return true }
            case .ordinal, .cell:
                break
            }
        }
        return fallbacks.contains { $0.hasTarget(matching: predicate) }
    }

    var rawTextBytes: Int {
        var total = (label?.utf8.count ?? 0) + (text?.utf8.count ?? 0) + (mark?.utf8.count ?? 0)
            + (window?.utf8.count ?? 0) + (identifier?.utf8.count ?? 0)
        if let scope {
            switch scope {
            case .inside(let inner), .spatial(_, let inner): total += inner.rawTextBytes
            case .ordinal: break
            case .cell(let row, let col): total += (row?.utf8.count ?? 0) + (col?.utf8.count ?? 0)
            }
        }
        for fb in fallbacks { total += fb.rawTextBytes }
        return total
    }

    /// The plan-language spelling, which the parser reads back to the same target.
    public var description: String {
        var s: String
        if let point {
            s = "(\(PlanDSL.number(point.x)),\(PlanDSL.number(point.y)))"
        } else if let offset = cursorOffset {
            s = (offset.x == 0 && offset.y == 0)
                ? "cursor"
                : "cursor+(\(PlanDSL.number(offset.x)),\(PlanDSL.number(offset.y)))"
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
    /// Idempotent 3-valued guard (`ensure <cond> [within <ms>] : <step> [; <step> ...]`).
    case ensure
    /// Declarative multi-field form fill (`fill T1 = "v1", T2 = "v2"`).
    case fill
    /// Read-only bounded collection enumeration (`scan T [limit N] -> {var}`) with explicit completeness reporting.
    case scan
    /// Bounded local feedback loop (`adjust T to <number> [tolerance <eps>] [max <N>]`).
    case adjust
}

/// One target/value assignment inside a `fill` compound step.
public struct FillEntry: Codable, Hashable, Sendable {
    public var target: Target
    public var value: String

    public init(target: Target, value: String) {
        self.target = target
        self.value = value
    }

    public func substituting(_ params: [String: String], data: [String: String] = [:]) -> FillEntry {
        var budget = Program.SubstitutionBudget(remaining: .max)
        return substituting(params, data: data, budget: &budget)
    }

    func substituting(_ params: [String: String], data: [String: String], budget: inout Program.SubstitutionBudget) -> FillEntry {
        FillEntry(target: target.substituting(params, data: data, budget: &budget),
                  value: Program.substituteBounded(value, params, data: data, budget: &budget))
    }

    func mapStrings(_ f: (String) -> String) -> FillEntry {
        FillEntry(target: target.mapStrings(f), value: f(value))
    }

    var rawTextBytes: Int { target.rawTextBytes + value.utf8.count }
}

public struct Step: Codable, Hashable, Sendable {
    public var id: Int
    public var action: StepAction
    public var target: Target?
    /// Second target (drag destination, or `scroll_to` container).
    public var to: Target?
    /// Text to type / value to set / key combo / escalation reason / app name / variable name for `read` and `scan`.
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
    /// Deterministic guard condition for `conditional` (`if`) and `ensure` steps.
    public var guardCondition: Condition?
    /// Inline sub-steps executed when `guardCondition` holds (`if`) or is false (`ensure`) (flat, non-nested).
    public var branchSteps: [Step]?
    /// Ordered field assignments for a `fill` compound step.
    public var fillEntries: [FillEntry]?
    /// True when `text` incorporates tainted UI data captured via `read`/`scan` (guards native typing fallbacks).
    public var taintedText: Bool?

    public init(id: Int, action: StepAction, target: Target? = nil, to: Target? = nil, text: String? = nil, menu: [String]? = nil,
                amount: Double? = nil, expect: Condition? = nil, timeoutMs: Int? = nil, modifiers: [Modifier]? = nil,
                amountX: Double? = nil, options: [String: String]? = nil, menuFallbacks: [[String]]? = nil,
                guardCondition: Condition? = nil, branchSteps: [Step]? = nil, fillEntries: [FillEntry]? = nil,
                taintedText: Bool? = nil) {
        self.modifiers = modifiers
        self.amountX = amountX
        self.options = options
        self.menuFallbacks = menuFallbacks
        self.guardCondition = guardCondition
        self.branchSteps = branchSteps
        self.fillEntries = fillEntries
        self.taintedText = taintedText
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
        var budget = Program.SubstitutionBudget(remaining: .max)
        return substituting(params, data: data, budget: &budget)
    }

    func substituting(_ params: [String: String], data: [String: String], budget: inout Program.SubstitutionBudget) -> Step {
        guard !budget.exceeded else { return self }
        func sub(_ s: String?) -> String? { s.map { Program.substituteBounded($0, params, data: data, budget: &budget) } }
        var s = self
        s.target = target?.substituting(params, data: data, budget: &budget)
        s.to = to?.substituting(params, data: data, budget: &budget)
        s.text = sub(text)
        s.menu = menu?.map { sub($0)! }
        s.menuFallbacks = menuFallbacks?.map { $0.map { sub($0)! } }
        s.options = options?.mapValues { sub($0)! }
        s.expect = expect.map { $0.substituting(params, data: data, budget: &budget) }
        s.guardCondition = guardCondition.map { $0.substituting(params, data: data, budget: &budget) }
        s.branchSteps = branchSteps?.map { $0.substituting(params, data: data, budget: &budget) }
        s.fillEntries = fillEntries?.map { $0.substituting(params, data: data, budget: &budget) }
        // A key that a parameter named is spelled as the parser spells keys: modifiers in one order, keys by one name.
        if !budget.exceeded, [.key, .keydown, .keyup].contains(action), let combo = s.text.flatMap({ PlanDSL.keyCombo($0, holding: action != .key) }) {
            s.text = combo.text
        }
        return s
    }

    func mapStrings(_ f: (String) -> String) -> Step {
        var s = self
        s.target = target?.mapStrings(f)
        s.to = to?.mapStrings(f)
        s.text = text.map(f)
        s.menu = menu?.map(f)
        s.menuFallbacks = menuFallbacks?.map { $0.map(f) }
        s.options = options?.mapValues(f)
        s.expect = expect?.mapStrings(f)
        s.guardCondition = guardCondition?.mapStrings(f)
        s.branchSteps = branchSteps?.map { $0.mapStrings(f) }
        s.fillEntries = fillEntries?.map { $0.mapStrings(f) }
        return s
    }

    func hasTarget(matching predicate: (Target) -> Bool) -> Bool {
        if target?.hasTarget(matching: predicate) == true { return true }
        if to?.hasTarget(matching: predicate) == true { return true }
        if expect?.hasTarget(matching: predicate) == true { return true }
        if guardCondition?.hasTarget(matching: predicate) == true { return true }
        if branchSteps?.contains(where: { $0.hasTarget(matching: predicate) }) == true { return true }
        if fillEntries?.contains(where: { $0.target.hasTarget(matching: predicate) }) == true { return true }
        return false
    }

    var rawTextBytes: Int {
        var total = (target?.rawTextBytes ?? 0) + (to?.rawTextBytes ?? 0) + (text?.utf8.count ?? 0)
        if let menu { for m in menu { total += m.utf8.count } }
        if let menuFallbacks { for row in menuFallbacks { for m in row { total += m.utf8.count } } }
        if let options { for (_, v) in options { total += v.utf8.count } }
        if let expect { total += expect.rawTextBytes }
        if let guardCondition { total += guardCondition.rawTextBytes }
        if let branchSteps { for b in branchSteps { total += b.rawTextBytes } }
        if let fillEntries { for e in fillEntries { total += e.rawTextBytes } }
        return total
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
        var budget = Program.SubstitutionBudget(remaining: .max)
        return substituting(p, data: data, budget: &budget)
    }

    func substituting(_ p: [String: String], data: [String: String], budget: inout Program.SubstitutionBudget) -> Condition {
        guard !budget.exceeded else { return self }
        func t(_ x: Target) -> Target { x.substituting(p, data: data, budget: &budget) }
        func sub(_ s: String) -> String { Program.substituteBounded(s, p, data: data, budget: &budget) }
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
        case .all(let cs): return .all(cs.map { $0.substituting(p, data: data, budget: &budget) })
        case .any(let cs): return .any(cs.map { $0.substituting(p, data: data, budget: &budget) })
        case .not(let c): return .not(c.substituting(p, data: data, budget: &budget))
        case .ocrContains(let x, let text): return .ocrContains(x.map(t), sub(text))
        case .regionColor(let x, let hex): return .regionColor(t(x), sub(hex))
        case .visualMatch(let x, let path, let minScore): return .visualMatch(x.map(t), sub(path), minScore)
        }
    }

    func mapStrings(_ f: (String) -> String) -> Condition {
        switch self {
        case .windowAppears(let s): return .windowAppears(f(s))
        case .windowGone(let s): return .windowGone(f(s))
        case .exists(let x): return .exists(x.mapStrings(f))
        case .gone(let x): return .gone(x.mapStrings(f))
        case .valueEquals(let x, let v): return .valueEquals(x.mapStrings(f), f(v))
        case .contains(let x, let v): return .contains(x.mapStrings(f), f(v))
        case .focused(let x): return .focused(x.mapStrings(f))
        case .frontmost(let s): return .frontmost(f(s))
        case .regionChanged(let x): return .regionChanged(x.map { $0.mapStrings(f) })
        case .fileExists(let s): return .fileExists(f(s))
        case .fileContains(let s, let t): return .fileContains(f(s), f(t))
        case .styled(let x, let text, let traits): return .styled(x.map { $0.mapStrings(f) }, f(text), traits)
        case .colorIs(let x, let hex): return .colorIs(x.mapStrings(f), f(hex))
        case .check(let s): return .check(f(s))
        case .all(let cs): return .all(cs.map { $0.mapStrings(f) })
        case .any(let cs): return .any(cs.map { $0.mapStrings(f) })
        case .not(let c): return .not(c.mapStrings(f))
        case .ocrContains(let x, let text): return .ocrContains(x.map { $0.mapStrings(f) }, f(text))
        case .regionColor(let x, let hex): return .regionColor(x.mapStrings(f), f(hex))
        case .visualMatch(let x, let path, let minScore): return .visualMatch(x.map { $0.mapStrings(f) }, f(path), minScore)
        }
    }

    func hasTarget(matching predicate: (Target) -> Bool) -> Bool {
        switch self {
        case .windowAppears, .windowGone, .frontmost, .fileExists, .fileContains, .check:
            return false
        case .exists(let x), .gone(let x), .valueEquals(let x, _), .contains(let x, _), .focused(let x),
             .colorIs(let x, _), .regionColor(let x, _):
            return x.hasTarget(matching: predicate)
        case .regionChanged(let x), .styled(let x, _, _), .ocrContains(let x, _), .visualMatch(let x, _, _):
            return x?.hasTarget(matching: predicate) == true
        case .all(let cs), .any(let cs):
            return cs.contains { $0.hasTarget(matching: predicate) }
        case .not(let c):
            return c.hasTarget(matching: predicate)
        }
    }

    var rawTextBytes: Int {
        switch self {
        case .windowAppears(let s), .windowGone(let s), .frontmost(let s), .fileExists(let s), .check(let s):
            return s.utf8.count
        case .exists(let x), .gone(let x), .focused(let x):
            return x.rawTextBytes
        case .valueEquals(let x, let v), .contains(let x, let v):
            return x.rawTextBytes + v.utf8.count
        case .regionChanged(let x):
            return x?.rawTextBytes ?? 0
        case .fileContains(let s, let t):
            return s.utf8.count + t.utf8.count
        case .styled(let x, let text, _), .ocrContains(let x, let text), .visualMatch(let x, let text, _):
            return (x?.rawTextBytes ?? 0) + text.utf8.count
        case .colorIs(let x, let hex), .regionColor(let x, let hex):
            return x.rawTextBytes + hex.utf8.count
        case .all(let cs), .any(let cs):
            return cs.reduce(0) { $0 + $1.rawTextBytes }
        case .not(let c):
            return c.rawTextBytes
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
    /// Preserves the pre-unsealing template produced by `PlanDSL` (`foreach` compile-time expansion) alongside
    /// its sealed `__rcu_dN -> literal` map so subsequent `resolved`/`TaskEngine` substitution keeps brace-bearing
    /// CSV cells strictly literal (including when captured by `param` lines) instead of re-expanding them as templates
    /// or `{=...}` (R15-03, R16-07).
    public struct SealedOrigin: Codable, Hashable, Sendable {
        public var params: [String: String]
        public var steps: [Step]
        public var handlers: [Handler]
        public var doneWhen: Condition?
        public var next: String?
        public var data: [String: String]

        enum CodingKeys: String, CodingKey {
            case params, steps, handlers, doneWhen, next, data
        }

        public init(params: [String: String] = [:], steps: [Step], handlers: [Handler],
                    doneWhen: Condition?, next: String? = nil, data: [String: String]) {
            self.params = params
            self.steps = steps
            self.handlers = handlers
            self.doneWhen = doneWhen
            self.next = next
            self.data = data
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.params = try c.decodeIfPresent([String: String].self, forKey: .params) ?? [:]
            self.steps = try c.decode([Step].self, forKey: .steps)
            self.handlers = try c.decodeIfPresent([Handler].self, forKey: .handlers) ?? []
            self.doneWhen = try c.decodeIfPresent(Condition.self, forKey: .doneWhen)
            self.next = try c.decodeIfPresent(String.self, forKey: .next)
            self.data = try c.decode([String: String].self, forKey: .data)
        }

        private static let tokenRegex = try! NSRegularExpression(pattern: #"__rcu_d\d+"#)

        private static func collectTokens(in s: String, into out: inout Set<String>) {
            guard s.contains("__rcu_d") else { return }
            let ns = s as NSString
            for m in tokenRegex.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
                out.insert(ns.substring(with: m.range))
            }
        }

        private static func collectTokens(params: [String: String], steps: [Step], handlers: [Handler],
                                          doneWhen: Condition?, next: String?, into out: inout Set<String>) {
            var found = out
            let visit: (String) -> String = { s in collectTokens(in: s, into: &found); return s }
            for (k, v) in params { collectTokens(in: k, into: &found); collectTokens(in: v, into: &found) }
            for s in steps { _ = s.mapStrings(visit) }
            for h in handlers {
                _ = h.when.mapStrings(visit)
                for s in h.steps { _ = s.mapStrings(visit) }
            }
            _ = doneWhen?.mapStrings(visit)
            if let next { collectTokens(in: next, into: &found) }
            out = found
        }

        /// Merges `previous` and `next` sealed origins during continuation/replan, deterministically remapping any
        /// colliding `__rcu_dN` tokens into a collision-free namespace before merging `data` (R16-02).
        static func merge(
            previous: Program,
            next: Program,
            earlierDone: Condition?,
            extraReserved: Set<String>,
            combineDone: (Condition?, Condition?) -> Condition?
        ) -> SealedOrigin {
            let prevOrigin = previous.sealedOrigin
            let nextOrigin = next.sealedOrigin
            let emptyKeys = [String: String]().keys
            var prevUsed = Set(previous.params.keys).union(prevOrigin?.data.keys ?? emptyKeys)
            collectTokens(params: prevOrigin?.params ?? previous.params,
                          steps: prevOrigin?.steps ?? [],
                          handlers: prevOrigin?.handlers ?? previous.handlers,
                          doneWhen: earlierDone,
                          next: nil,
                          into: &prevUsed)
            var nextUsed = Set(next.params.keys).union(nextOrigin?.data.keys ?? emptyKeys)
            collectTokens(params: nextOrigin?.params ?? next.params,
                          steps: nextOrigin?.steps ?? next.steps,
                          handlers: nextOrigin?.handlers ?? next.handlers,
                          doneWhen: nextOrigin?.doneWhen ?? next.doneWhen,
                          next: nextOrigin?.next ?? next.next,
                          into: &nextUsed)
            var reserved = extraReserved.union(prevUsed).union(nextUsed)
            var counter = reserved.count
            func freshToken() -> String {
                var tok: String
                repeat {
                    tok = "__rcu_d\(counter)"
                    counter += 1
                } while reserved.contains(tok)
                reserved.insert(tok)
                return tok
            }
            func remapOrigin(
                _ origin: SealedOrigin,
                doneOverride: Condition?,
                collidingWith forbidden: Set<String>
            ) -> (SealedOrigin, Condition?) {
                var rename: [String: String] = [:]
                var newData: [String: String] = Dictionary(minimumCapacity: origin.data.count)
                for k in origin.data.keys.sorted() {
                    let val = origin.data[k]!
                    if forbidden.contains(k) {
                        let fresh = freshToken()
                        rename[k] = "{\(fresh)}"
                        newData[fresh] = val
                    } else {
                        newData[k] = val
                    }
                }
                guard !rename.isEmpty else { return (origin, doneOverride) }
                let sub: (String) -> String = { Program.substituteTainted($0, rename) }
                let updated = SealedOrigin(
                    params: origin.params.mapValues(sub),
                    steps: origin.steps.map { $0.mapStrings(sub) },
                    handlers: origin.handlers.map { Handler(when: $0.when.mapStrings(sub), steps: $0.steps.map { $0.mapStrings(sub) }) },
                    doneWhen: origin.doneWhen?.mapStrings(sub),
                    next: origin.next.map(sub),
                    data: newData
                )
                return (updated, doneOverride?.mapStrings(sub))
            }

            let nextLiteral = nextUsed.subtracting(nextOrigin?.data.keys ?? emptyKeys)
            let (finalPrev, finalEarlier): (SealedOrigin?, Condition?) = prevOrigin.map {
                remapOrigin($0, doneOverride: earlierDone, collidingWith: nextLiteral)
            } ?? (nil, earlierDone)
            let prevForbidden = prevUsed.union(finalPrev?.data.keys ?? emptyKeys)
            let finalNext: SealedOrigin? = nextOrigin.map {
                var effective = $0
                if effective.next == nil { effective.next = next.next }
                return remapOrigin(effective, doneOverride: nil, collidingWith: prevForbidden).0
            }

            var mergedData = finalPrev?.data ?? [:]
            if let nd = finalNext?.data { mergedData.merge(nd) { _, new in new } }
            let mergedParams = (finalPrev?.params ?? previous.params).merging(finalNext?.params ?? next.params) { _, new in new }
            let mergedHandlers = (finalNext?.handlers ?? next.handlers) + (finalPrev?.handlers ?? previous.handlers)
            let mergedDone = combineDone(finalEarlier, finalNext?.doneWhen ?? next.doneWhen)
            return SealedOrigin(params: mergedParams,
                                steps: finalNext?.steps ?? next.steps,
                                handlers: mergedHandlers,
                                doneWhen: mergedDone,
                                next: finalNext?.next ?? next.next,
                                data: mergedData)
        }
    }

    /// Reusable macros declared with `export def name(params) ... end` for verified promotion into `AppAtlas`.
    public var exportedMacros: [ExportedMacro]
    /// Non-nil when `PlanDSL.parse` expanded compile-time directives (`foreach`/`repeat`/`def`) with brace-bearing
    /// data values or caller-supplied/external expansion inputs (`R15-03`, `R19-02`).
    public var sealedOrigin: SealedOrigin?

    private enum CodingKeys: String, CodingKey {
        case template, params, steps, handlers, doneWhen, next, exportedMacros, sealedOrigin
    }

    public init(template: String? = nil, params: [String: String] = [:], steps: [Step], handlers: [Handler] = [], doneWhen: Condition? = nil,
                next: String? = nil, exportedMacros: [ExportedMacro] = [], sealedOrigin: SealedOrigin? = nil) {
        self.template = template
        self.params = params
        self.steps = steps
        self.handlers = handlers
        self.doneWhen = doneWhen
        self.next = next
        self.exportedMacros = exportedMacros
        self.sealedOrigin = sealedOrigin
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
        if c.contains(.sealedOrigin), try !c.decodeNil(forKey: .sealedOrigin) {
            let originContainer = try c.nestedContainer(keyedBy: SealedOrigin.CodingKeys.self, forKey: .sealedOrigin)
            var origin = try c.decode(SealedOrigin.self, forKey: .sealedOrigin)
            if !originContainer.contains(.params) {
                // Legacy `SealedOrigin` payloads omitted `params`; migrate from the enclosing program rather than
                // masking existing defaults with an empty dictionary (R17-06).
                origin.params = self.params
            }
            if !originContainer.contains(.next) {
                // Legacy `SealedOrigin` payloads omitted `next`; migrate from the enclosing program so continuation
                // tokens are remapped on merge (R18-05).
                origin.next = self.next
            }
            self.sealedOrigin = origin
        } else {
            self.sealedOrigin = nil
        }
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
        if let sealedOrigin { try c.encode(sealedOrigin, forKey: .sealedOrigin) }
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
    /// Shared incremental UTF-8 byte budget enforced across full program materialization so repeated references
    /// to large defaults cannot expand unboundedly across steps, handlers, or conditions (R14-02).
    struct SubstitutionBudget {
        var remaining: Int
        var exceeded: Bool = false

        mutating func consume(_ bytes: Int) -> Bool {
            if exceeded || bytes > remaining {
                exceeded = true
                return false
            }
            remaining -= bytes
            return true
        }
    }

    static func substituteBounded(_ s: String, _ params: [String: String], data: [String: String],
                                  budget: inout SubstitutionBudget) -> String {
        guard !budget.exceeded else { return s }
        if budget.remaining == .max {
            return substituteTracked(s, params, data: data).text
        }
        let res = substituteTracked(s, params, data: data, maxOutputBytes: budget.remaining)
        if res.hadOversizedOutput || !budget.consume(res.text.utf8.count) {
            budget.exceeded = true
            return s
        }
        return res.text
    }

    static func substitute(_ s: String, _ params: [String: String], data: [String: String]) -> String {
        substituteTracked(s, params, data: data).text
    }

    private struct SubstituteResult {
        var text: String
        var hadUnresolvedExpr: Bool
        var hadOversizedExpr: Bool
        var hadOversizedOutput: Bool = false
        var cancelled: Bool = false
    }

    private struct ExpandedArithmeticSpan {
        var pieces: [String]
        var sealed: [String]
        var hadSealed: Bool
    }

    /// Computes the matching closing-brace index (exclusive, immediately after `}`) for every balanced `{` in `s`
    /// in a single linear O(n) pass. Unmatched `{` entries are omitted so lookup is O(1) and unmatched openings
    /// never trigger quadratic suffix scans (R13-04).
    static func matchingBraceMap(in s: String) -> [String.Index: String.Index] {
        var map: [String.Index: String.Index] = [:]
        var stack: [String.Index] = []
        var idx = s.startIndex
        var steps = 0
        while idx < s.endIndex {
            steps &+= 1
            if (steps & 0x3FFF) == 0, Task.isCancelled { break }
            let ch = s[idx]
            if ch == "{" {
                stack.append(idx)
            } else if ch == "}", let open = stack.popLast() {
                map[open] = s.index(after: idx)
            }
            idx = s.index(after: idx)
        }
        return map
    }

    /// Expands `{name}` / `{name:name}` placeholders inside a single `{=...}` span while enforcing a running
    /// `maxBytes` cap so oversized braced operands never allocate a disproportionately large intermediate string (R12-02).
    private static func expandArithmeticSpan(
        _ rawSpan: String,
        _ params: [String: String],
        data: [String: String],
        maxBytes: Int
    ) -> ExpandedArithmeticSpan? {
        guard rawSpan.utf8.count <= maxBytes else { return nil }
        guard !(params.isEmpty && data.isEmpty), rawSpan.contains("{") else {
            return ExpandedArithmeticSpan(pieces: [rawSpan], sealed: [], hadSealed: false)
        }
        let ns = rawSpan as NSString
        var spanPieces: [String] = []
        var spanSealed: [String] = []
        var spanOpen = ""
        var totalBytes = 0
        var at = 0
        var hadSealed = false
        for m in placeholder.matches(in: rawSpan, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: m.range(at: 1))
            let key = data[name] != nil || params[name] != nil ? name : name.hasSuffix(":name") ? String(name.dropLast(5)) : name
            guard var value = data[key] ?? params[key] else { continue }
            if key != name { value = (value as NSString).lastPathComponent }
            let prefix = ns.substring(with: NSRange(location: at, length: m.range.location - at))
            if totalBytes + prefix.utf8.count + value.utf8.count > maxBytes {
                return nil
            }
            totalBytes += prefix.utf8.count + value.utf8.count
            spanOpen += prefix
            at = m.range.location + m.range.length
            if data[key] != nil, value.contains("{") || value.contains("}") {
                spanPieces.append(spanOpen)
                spanSealed.append(value)
                spanOpen = ""
                hadSealed = true
            } else {
                spanOpen += value
            }
        }
        let tail = ns.substring(from: at)
        if totalBytes + tail.utf8.count > maxBytes {
            return nil
        }
        spanOpen += tail
        spanPieces.append(spanOpen)
        return ExpandedArithmeticSpan(pieces: spanPieces, sealed: spanSealed, hadSealed: hadSealed)
    }

    private static func evaluateOpenArithmeticChunk(
        _ chunk: String,
        hasBindings: Bool,
        lookup: (String) -> String?,
        maxBytes: Int,
        hadUnresolvedExpr: inout Bool,
        hadOversizedExpr: inout Bool
    ) -> String {
        guard chunk.contains("{=") else { return chunk }
        let braceMap = matchingBraceMap(in: chunk)
        if Task.isCancelled { return chunk }
        var out = ""
        out.reserveCapacity(chunk.utf8.count)
        var pos = chunk.startIndex
        var iter = 0
        while pos < chunk.endIndex {
            iter &+= 1
            if (iter & 0x3FF) == 0, Task.isCancelled { return chunk }
            guard let openRange = chunk.range(of: "{=", range: pos..<chunk.endIndex) else {
                out.append(contentsOf: chunk[pos...])
                break
            }
            if openRange.lowerBound > pos {
                out.append(contentsOf: chunk[pos..<openRange.lowerBound])
            }
            guard let end = braceMap[openRange.lowerBound] else {
                out.append("{=")
                pos = openRange.upperBound
                continue
            }
            let rawSpan = String(chunk[openRange.lowerBound..<end])
            if rawSpan.utf8.count > maxBytes {
                hadOversizedExpr = true
                out.append(rawSpan)
                pos = end
                continue
            }
            var exprText = rawSpan
            var spanOversized = false
            if hasBindings {
                let sub = substituteNumericIdentifiers(in: exprText, lookup: lookup)
                if sub.exceededLimit || sub.text.utf8.count > maxBytes {
                    hadOversizedExpr = true
                    spanOversized = true
                    out.append(rawSpan)
                } else {
                    exprText = sub.text
                }
            }
            if !spanOversized {
                let eval = Arithmetic.substitute(exprText, maxExpressionBytes: maxBytes)
                if eval.contains("{=") { hadUnresolvedExpr = true }
                out.append(eval)
            }
            pos = end
        }
        return out
    }

    private static func substituteTracked(
        _ s: String,
        _ params: [String: String],
        data: [String: String],
        maxOutputBytes: Int? = nil
    ) -> SubstituteResult {
        // One pass over the text, so a value is never read for placeholders and the outcome does not depend on the
        // order of the parameters. Literal regions outside `{=...}` stay unrestricted (unless `maxOutputBytes` is set);
        // arithmetic spans `{=...}` enforce `maxArithmeticExpressionBytes` incrementally before materializing expanded
        // text, and any `{=...}` introduced by trusted `params` is still evaluated while `data` stays sealed
        // (R10-03, R12-02, R13-02, R13-04, R13-05).
        var runningBytes = 0
        var sawTrustedParam = false
        func canAppend(_ count: Int) -> Bool {
            guard let limit = maxOutputBytes else { return true }
            if count > limit || runningBytes > limit - count { return false }
            runningBytes += count
            return true
        }
        func appendLiteral(_ segment: String, pieces: inout [String], sealed: inout [String], open: inout String) -> Bool {
            guard !(params.isEmpty && data.isEmpty), segment.contains("{") else {
                guard canAppend(segment.utf8.count) else { return false }
                open += segment
                return true
            }
            let ns = segment as NSString
            var at = 0
            for m in placeholder.matches(in: segment, range: NSRange(location: 0, length: ns.length)) {
                let name = ns.substring(with: m.range(at: 1))
                let key = data[name] != nil || params[name] != nil ? name : name.hasSuffix(":name") ? String(name.dropLast(5)) : name
                guard var value = data[key] ?? params[key] else { continue }
                if key != name { value = (value as NSString).lastPathComponent }
                let prefix = ns.substring(with: NSRange(location: at, length: m.range.location - at))
                guard canAppend(prefix.utf8.count), canAppend(value.utf8.count) else { return false }
                open += prefix
                at = m.range.location + m.range.length
                if data[key] != nil, value.contains("{") || value.contains("}") {
                    pieces.append(open)
                    sealed.append(value)
                    open = ""
                } else {
                    if data[key] == nil { sawTrustedParam = true }
                    open += value
                }
            }
            let tail = ns.substring(from: at)
            guard canAppend(tail.utf8.count) else { return false }
            open += tail
            return true
        }
        func join(_ pieces: [String], _ sealed: [String], _ open: String) -> String {
            guard !pieces.isEmpty else { return open }
            var out = ""
            for i in sealed.indices {
                out += pieces[i] + sealed[i]
            }
            out += open
            return out
        }

        var pieces: [String] = []
        var sealed: [String] = []
        var open = ""
        let maxBytes = Self.maxArithmeticExpressionBytes
        var hadUnresolvedExpr = false
        var hadOversizedExpr = false
        let hasBindings = !(params.isEmpty && data.isEmpty)
        let lookup: (String) -> String? = { data[$0] ?? params[$0] }
        func evaluateInsertedTrustedArithmetic() {
            // Preserve arithmetic evaluation for `{=...}` introduced by trusted `params` (never `data`, which is sealed
            // into `sealed` whenever it contains `{` or `}`), scanning each completed unsealed chunk AT MOST ONCE so
            // repeated unmatched `{=` openings never trigger quadratic prefix rescans (R13-05, R14-05).
            guard sawTrustedParam, open.contains("{=") || pieces.contains(where: { $0.contains("{=") }) else { return }
            for i in pieces.indices where pieces[i].contains("{=") {
                if Task.isCancelled { return }
                pieces[i] = evaluateOpenArithmeticChunk(pieces[i], hasBindings: hasBindings, lookup: lookup, maxBytes: maxBytes,
                                                        hadUnresolvedExpr: &hadUnresolvedExpr, hadOversizedExpr: &hadOversizedExpr)
            }
            if !Task.isCancelled, open.contains("{=") {
                open = evaluateOpenArithmeticChunk(open, hasBindings: hasBindings, lookup: lookup, maxBytes: maxBytes,
                                                   hadUnresolvedExpr: &hadUnresolvedExpr, hadOversizedExpr: &hadOversizedExpr)
            }
        }
        guard s.contains("{=") else {
            guard appendLiteral(s, pieces: &pieces, sealed: &sealed, open: &open) else {
                return SubstituteResult(text: s, hadUnresolvedExpr: false, hadOversizedExpr: false, hadOversizedOutput: true)
            }
            evaluateInsertedTrustedArithmetic()
            return SubstituteResult(text: join(pieces, sealed, open),
                                    hadUnresolvedExpr: hadUnresolvedExpr,
                                    hadOversizedExpr: hadOversizedExpr,
                                    cancelled: Task.isCancelled)
        }

        let braceMap = matchingBraceMap(in: s)
        if Task.isCancelled {
            return SubstituteResult(text: s, hadUnresolvedExpr: false, hadOversizedExpr: false, cancelled: true)
        }
        var pos = s.startIndex
        var iter = 0
        while pos < s.endIndex {
            iter &+= 1
            if (iter & 0x3FF) == 0, Task.isCancelled {
                return SubstituteResult(text: s, hadUnresolvedExpr: false, hadOversizedExpr: false, cancelled: true)
            }
            guard let openRange = s.range(of: "{=", range: pos..<s.endIndex) else {
                guard appendLiteral(String(s[pos...]), pieces: &pieces, sealed: &sealed, open: &open) else {
                    return SubstituteResult(text: s, hadUnresolvedExpr: false, hadOversizedExpr: false, hadOversizedOutput: true)
                }
                break
            }
            if openRange.lowerBound > pos {
                guard appendLiteral(String(s[pos..<openRange.lowerBound]), pieces: &pieces, sealed: &sealed, open: &open) else {
                    return SubstituteResult(text: s, hadUnresolvedExpr: false, hadOversizedExpr: false, hadOversizedOutput: true)
                }
            }
            guard let end = braceMap[openRange.lowerBound] else {
                guard canAppend(2) else {
                    return SubstituteResult(text: s, hadUnresolvedExpr: false, hadOversizedExpr: false, hadOversizedOutput: true)
                }
                open += "{="
                pos = openRange.upperBound
                continue
            }
            let rawSpan = String(s[openRange.lowerBound..<end])
            if let expanded = expandArithmeticSpan(rawSpan, params, data: data, maxBytes: maxBytes) {
                if !expanded.hadSealed {
                    var exprText = expanded.pieces[0]
                    var spanOversized = false
                    if hasBindings, exprText.contains("{=") {
                        let sub = Self.substituteNumericIdentifiers(in: exprText, lookup: lookup)
                        if sub.exceededLimit || sub.text.utf8.count > maxBytes {
                            hadOversizedExpr = true
                            spanOversized = true
                            guard canAppend(rawSpan.utf8.count) else {
                                return SubstituteResult(text: s, hadUnresolvedExpr: false, hadOversizedExpr: false, hadOversizedOutput: true)
                            }
                            pieces.append(open)
                            sealed.append(rawSpan)
                            open = ""
                        } else {
                            exprText = sub.text
                        }
                    }
                    if !spanOversized {
                        let eval = Arithmetic.substitute(exprText, maxExpressionBytes: maxBytes)
                        if eval.contains("{=") { hadUnresolvedExpr = true }
                        guard canAppend(eval.utf8.count) else {
                            return SubstituteResult(text: s, hadUnresolvedExpr: false, hadOversizedExpr: false, hadOversizedOutput: true)
                        }
                        open += eval
                    }
                } else {
                    hadUnresolvedExpr = true
                    for (i, piece) in expanded.pieces.enumerated() {
                        var text = piece
                        if hasBindings, text.contains("{=") {
                            let sub = Self.substituteNumericIdentifiers(in: text, lookup: lookup)
                            if sub.exceededLimit || sub.text.utf8.count > maxBytes {
                                hadOversizedExpr = true
                            } else {
                                text = sub.text
                            }
                        }
                        let eval = Arithmetic.substitute(text, maxExpressionBytes: maxBytes)
                        guard canAppend(eval.utf8.count) else {
                            return SubstituteResult(text: s, hadUnresolvedExpr: false, hadOversizedExpr: false, hadOversizedOutput: true)
                        }
                        open += eval
                        if i < expanded.sealed.count {
                            guard canAppend(expanded.sealed[i].utf8.count) else {
                                return SubstituteResult(text: s, hadUnresolvedExpr: false, hadOversizedExpr: false, hadOversizedOutput: true)
                            }
                            pieces.append(open)
                            sealed.append(expanded.sealed[i])
                            open = ""
                        }
                    }
                }
            } else {
                hadOversizedExpr = true
                guard canAppend(rawSpan.utf8.count) else {
                    return SubstituteResult(text: s, hadUnresolvedExpr: false, hadOversizedExpr: false, hadOversizedOutput: true)
                }
                pieces.append(open)
                sealed.append(rawSpan)
                open = ""
            }
            pos = end
        }
        evaluateInsertedTrustedArithmetic()
        return SubstituteResult(text: join(pieces, sealed, open),
                                hadUnresolvedExpr: hadUnresolvedExpr,
                                hadOversizedExpr: hadOversizedExpr,
                                cancelled: Task.isCancelled)
    }

    static let maxArithmeticExpressionBytes = 4_096
    static let maxParameterExpansionBytes = 1_048_576
    static let maxProgramExpansionBytes = 2_097_152
    private static let paramIdentifierRegex = try! NSRegularExpression(pattern: #"^[A-Za-z_][A-Za-z0-9_]*$"#)
    private static let identifierTokenRegex = try! NSRegularExpression(pattern: #"[A-Za-z_][A-Za-z0-9_]*"#)

    static func isValidParamName(_ name: String) -> Bool {
        !name.isEmpty && paramIdentifierRegex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
    }

    static func isNumericLiteral(_ s: String) -> Bool {
        let bytes = s.utf8
        guard !bytes.isEmpty else { return false }
        var i = bytes.startIndex
        if bytes[i] == 0x2D {
            bytes.formIndex(after: &i)
            guard i < bytes.endIndex else { return false }
        }
        var digitsBeforeDot = 0
        while i < bytes.endIndex, (0x30...0x39).contains(bytes[i]) {
            digitsBeforeDot += 1
            bytes.formIndex(after: &i)
        }
        guard digitsBeforeDot > 0 else { return false }
        if i == bytes.endIndex { return true }
        guard bytes[i] == 0x2E else { return false }
        bytes.formIndex(after: &i)
        var digitsAfterDot = 0
        while i < bytes.endIndex, (0x30...0x39).contains(bytes[i]) {
            digitsAfterDot += 1
            bytes.formIndex(after: &i)
        }
        return digitsAfterDot > 0 && i == bytes.endIndex
    }

    private static func isWordUTF16(_ u: unichar) -> Bool {
        (u >= 0x30 && u <= 0x39) || (u >= 0x41 && u <= 0x5A) || (u >= 0x61 && u <= 0x7A) || u == 0x5F
    }

    static func numericIdentifierBindings(_ values: [String: String]) -> [String: String] {
        values.filter { k, v in isValidParamName(k) && isNumericLiteral(v) }
    }

    static func substituteNumericIdentifiers(in text: String, numbers: [String: String]) -> (text: String, exceededLimit: Bool) {
        guard !numbers.isEmpty else { return (text, text.utf8.count > maxArithmeticExpressionBytes) }
        return substituteNumericIdentifiers(in: text) { numbers[$0] }
    }

    /// Substitutes exact identifier-named numeric bindings inside innermost `{=...}` expressions by tokenizing each
    /// expression ONCE and looking up only identifiers actually present in it (O(|expr|) per expression, zero
    /// per-binding regex compilation or environment scan — R15-05), enforcing `maxArithmeticExpressionBytes` on both
    /// each individual expression and the enclosing span's projected total UTF-8 size BEFORE materializing each
    /// replacement (R9-04, R10-03, R13-03).
    static func substituteNumericIdentifiers(in text: String, lookup: (String) -> String?) -> (text: String, exceededLimit: Bool) {
        let maxTotal = maxArithmeticExpressionBytes
        var projectedTotalBytes = text.utf8.count
        guard projectedTotalBytes <= maxTotal else { return (text, true) }
        guard text.contains("{=") else { return (text, false) }
        var out = text
        for m in Arithmetic.innermost.matches(in: out, range: NSRange(out.startIndex..., in: out)).reversed() {
            if Task.isCancelled { return (text, false) }
            guard let r = Range(m.range(at: 1), in: out) else { continue }
            var expr = String(out[r])
            let oldLen = expr.utf8.count
            let exprLimit = min(maxTotal, max(0, maxTotal - (projectedTotalBytes - oldLen)))
            if oldLen > exprLimit { return (text, true) }
            let nsExpr = expr as NSString
            let matches = identifierTokenRegex.matches(in: expr, range: NSRange(location: 0, length: nsExpr.length))
            guard !matches.isEmpty else { continue }
            var rebuilt = ""
            var at = 0
            var changed = false
            for match in matches {
                if match.range.location > 0, isWordUTF16(nsExpr.character(at: match.range.location - 1)) {
                    continue
                }
                let ident = nsExpr.substring(with: match.range)
                guard let rawVal = lookup(ident), isNumericLiteral(rawVal) else { continue }
                let prefix = nsExpr.substring(with: NSRange(location: at, length: match.range.location - at))
                if rawVal.utf8.count > exprLimit || rebuilt.utf8.count + prefix.utf8.count > exprLimit - rawVal.utf8.count {
                    return (text, true)
                }
                if !changed { rebuilt.reserveCapacity(min(exprLimit, expr.utf8.count)) }
                rebuilt += prefix + rawVal
                at = match.range.location + match.range.length
                changed = true
            }
            if changed {
                let tail = nsExpr.substring(from: at)
                if tail.utf8.count > exprLimit - rebuilt.utf8.count {
                    return (text, true)
                }
                rebuilt += tail
                expr = rebuilt
                let newLen = expr.utf8.count
                if newLen > exprLimit { return (text, true) }
                projectedTotalBytes = projectedTotalBytes - oldLen + newLen
                out.replaceSubrange(r, with: expr)
            }
        }
        return (out, false)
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

    /// Resolves the program's own parameter templates together with caller `inputs` (where `inputs` take precedence).
    public func resolvedParameters(with inputs: [String: String]) -> [String: String] {
        resolvedParametersValidated(with: inputs).values
    }

    /// Extracts direct parameter dependencies referenced by `value` (via `{name}`, `{name:name}`, or bare
    /// identifiers inside balanced `{=...}` spans) that belong to `ownKeys`.
    func hasTarget(matching predicate: (Target) -> Bool) -> Bool {
        if steps.contains(where: { $0.hasTarget(matching: predicate) }) { return true }
        if handlers.contains(where: { $0.when.hasTarget(matching: predicate) || $0.steps.contains(where: { $0.hasTarget(matching: predicate) }) }) { return true }
        if doneWhen?.hasTarget(matching: predicate) == true { return true }
        if let origin = sealedOrigin {
            if origin.steps.contains(where: { $0.hasTarget(matching: predicate) }) { return true }
            if origin.handlers.contains(where: { $0.when.hasTarget(matching: predicate) || $0.steps.contains(where: { $0.hasTarget(matching: predicate) }) }) { return true }
            if origin.doneWhen?.hasTarget(matching: predicate) == true { return true }
        }
        return false
    }

    static func parameterDependencies(of value: String, in ownKeys: Set<String>) -> Set<String> {
        guard value.contains("{") else { return [] }
        var deps: Set<String> = []
        let ns = value as NSString
        for m in placeholder.matches(in: value, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: m.range(at: 1))
            let key = ownKeys.contains(name) ? name : (name.hasSuffix(":name") ? String(name.dropLast(5)) : name)
            if ownKeys.contains(key) { deps.insert(key) }
        }
        if value.contains("{=") {
            let braceMap = matchingBraceMap(in: value)
            var pos = value.startIndex
            while pos < value.endIndex, let open = value.range(of: "{=", range: pos..<value.endIndex) {
                guard let end = braceMap[open.lowerBound] else {
                    pos = open.upperBound
                    continue
                }
                let innerRange = open.upperBound..<value.index(before: end)
                let nsRange = NSRange(innerRange, in: value)
                // Exclude non-`{=...}` placeholder spans (already extracted above) so modifiers like `:name` in
                // `{={path:name}+1}` are not mistaken for bare parameter identifiers (R14-04).
                let placeholderRanges = placeholder.matches(in: value, range: nsRange)
                    .filter { !ns.substring(with: $0.range(at: 1)).hasPrefix("=") }
                    .map(\.range)
                var phIdx = 0
                for m in identifierTokenRegex.matches(in: value, range: nsRange) {
                    while phIdx < placeholderRanges.count, NSMaxRange(placeholderRanges[phIdx]) <= m.range.location {
                        phIdx += 1
                    }
                    if phIdx < placeholderRanges.count, NSIntersectionRange(placeholderRanges[phIdx], m.range).length > 0 {
                        continue
                    }
                    let ident = ns.substring(with: m.range)
                    if ownKeys.contains(ident) { deps.insert(ident) }
                }
                pos = end
            }
        }
        return deps
    }

    /// Resolves parameters once in topological dependency order, rejecting cyclic defaults before expansion and
    /// enforcing an incremental aggregate output budget. All caller `inputs` (including replay/procedure bindings)
    /// are passed as sealed `data` and never re-interpreted as templates; every resolved default is also passed as
    /// sealed `data` to dependents so literal braces from `inputs` are never rescanned (R12-04, R13-01, R13-02).
    public func resolvedParametersValidated(with inputs: [String: String]) -> (values: [String: String], issues: [String]) {
        var unlimited = SubstitutionBudget(remaining: .max)
        return resolvedParametersValidated(with: inputs, budget: &unlimited)
    }

    func resolvedParametersValidated(with inputs: [String: String], budget: inout SubstitutionBudget) -> (values: [String: String], issues: [String]) {
        // When `sealedOrigin` is present, resolve against its pre-unsealing `params` with `origin.data` merged as
        // winning sealed `data` so `param` lines emitted inside `foreach` keep sealed literals without leaking
        // internal `__rcu_dN` tokens (R16-07).
        let origin = sealedOrigin
        let srcParams = origin?.params ?? params
        let effectiveInputs = origin.map { inputs.merging($0.data) { _, sealed in sealed } } ?? inputs
        let own = srcParams.filter { effectiveInputs[$0.key] == nil }
        let ownKeys = Set(own.keys)
        let sortedKeys = own.keys.sorted()

        var inDegree: [String: Int] = Dictionary(minimumCapacity: sortedKeys.count)
        var dependents: [String: [String]] = [:]
        for (i, name) in sortedKeys.enumerated() {
            if (i & 0x3FF) == 0, Task.isCancelled {
                return (own.merging(inputs) { _, input in input }, ["parameter resolution cancelled"])
            }
            let deps = Program.parameterDependencies(of: own[name] ?? "", in: ownKeys)
            inDegree[name] = deps.count
            for dep in deps {
                dependents[dep, default: []].append(name)
            }
        }

        // Deterministic O(V + E) Kahn's topological sort (indexed FIFO; `sortedKeys` and `dependents` lists are sorted)
        // with periodic cancellation checks so large parameter sets never degrade quadratically (R14-06).
        var ready = sortedKeys.filter { inDegree[$0] == 0 }
        var head = 0
        var order: [String] = []
        order.reserveCapacity(sortedKeys.count)
        while head < ready.count {
            if (head & 0x3FF) == 0, Task.isCancelled {
                return (own.merging(inputs) { _, input in input }, ["parameter resolution cancelled"])
            }
            let current = ready[head]
            head += 1
            order.append(current)
            for next in dependents[current] ?? [] {
                let remaining = (inDegree[next] ?? 1) - 1
                inDegree[next] = remaining
                if remaining == 0 {
                    ready.append(next)
                }
            }
        }

        var issues: [String] = []
        let cyclicKeys = ownKeys.subtracting(order).sorted()
        var resolvedOwn: [String: String] = [:]
        resolvedOwn.reserveCapacity(own.count)
        for name in cyclicKeys {
            // Keep cyclic defaults unexpanded so non-throwing callers still see an unresolved `{...}` placeholder
            // without risking exponential growth (R13-02).
            resolvedOwn[name] = own[name] ?? ""
            issues.append("parameter '\(name)' has a cyclic dependency")
        }

        let rawBytes = own.values.reduce(0) { $0 + $1.utf8.count } + effectiveInputs.values.reduce(0) { $0 + $1.utf8.count }
        let localCap = Program.maxParameterExpansionBytes + rawBytes
        let aggregateBudget = min(localCap, budget.exceeded ? 0 : budget.remaining)
        var totalExpandedBytes = 0
        var sealedEnv = effectiveInputs
        sealedEnv.reserveCapacity(effectiveInputs.count + own.count)

        for name in order {
            if Task.isCancelled {
                resolvedOwn[name] = own[name] ?? ""
                issues.append("parameter resolution cancelled")
                break
            }
            let raw = own[name] ?? ""
            let remaining = max(0, aggregateBudget - totalExpandedBytes)
            let res: SubstituteResult
            if raw.contains("{") {
                res = Program.substituteTracked(raw, [:], data: sealedEnv, maxOutputBytes: remaining)
            } else {
                res = SubstituteResult(text: raw, hadUnresolvedExpr: false, hadOversizedExpr: false,
                                       hadOversizedOutput: raw.utf8.count > remaining)
            }
            if res.cancelled {
                resolvedOwn[name] = raw
                issues.append("parameter resolution cancelled")
                break
            } else if res.hadOversizedOutput {
                resolvedOwn[name] = raw
                if budget.remaining != .max { budget.exceeded = true }
                issues.append("parameter '\(name)' exceeded maximum expansion size")
            } else {
                resolvedOwn[name] = res.text
                sealedEnv[name] = res.text
                totalExpandedBytes += res.text.utf8.count
                if budget.remaining != .max { _ = budget.consume(res.text.utf8.count) }
                if res.hadOversizedExpr {
                    issues.append("parameter '\(name)' numeric expression exceeded maximum expansion size")
                } else if res.hadUnresolvedExpr {
                    issues.append("parameter '\(name)' contains an unresolved numeric expression")
                }
            }
        }
        return (resolvedOwn.merging(inputs) { _, input in input }, issues)
    }

    var rawTextBytes: Int {
        var total = 0
        if let origin = sealedOrigin {
            total += (origin.next ?? next)?.utf8.count ?? 0
            for (_, v) in origin.params { total += v.utf8.count }
            total += origin.doneWhen?.rawTextBytes ?? 0
            for s in origin.steps { total += s.rawTextBytes }
            for h in origin.handlers {
                total += h.when.rawTextBytes
                for s in h.steps { total += s.rawTextBytes }
            }
            for (_, v) in origin.data { total += v.utf8.count }
        } else {
            total += next?.utf8.count ?? 0
            for (_, v) in params { total += v.utf8.count }
            total += doneWhen?.rawTextBytes ?? 0
            for s in steps { total += s.rawTextBytes }
            for h in handlers {
                total += h.when.rawTextBytes
                for s in h.steps { total += s.rawTextBytes }
            }
        }
        return total
    }

    /// Resolves parameters and validates the full program materialization under a shared incremental byte budget
    /// (`maxProgramExpansionBytes + rawTextBytes + inputBytes`). Returns early BEFORE materializing executable steps
    /// when parameter validation fails (R14-02).
    public func resolvedValidated(with inputs: [String: String]) -> (program: Program, values: [String: String], issues: [String]) {
        let inputBytes = inputs.values.reduce(0) { $0 + $1.utf8.count }
        var budget = SubstitutionBudget(remaining: Program.maxProgramExpansionBytes + rawTextBytes + inputBytes)
        return resolvedValidated(with: inputs, budget: &budget)
    }

    func resolvedValidated(with inputs: [String: String], budget: inout SubstitutionBudget) -> (program: Program, values: [String: String], issues: [String]) {
        let (values, paramIssues) = resolvedParametersValidated(with: inputs, budget: &budget)
        guard paramIssues.isEmpty else { return (self, values, paramIssues) }
        let p = resolved(using: values, budget: &budget)
        if budget.exceeded {
            return (self, values, ["program expansion exceeded maximum size limit"])
        }
        return (p, values, [])
    }

    /// The program with all placeholders filled in, from its own parameters and from `inputs`, the values the caller
    /// supplied by name. An input takes the place of a parameter of the same name; neither is copied into `params`, so
    /// a program written out again (for a replan, as a skill) still only refers to them. Bounded by
    /// `maxProgramExpansionBytes` so repeated references cannot exhaust memory (R14-02).
    public func resolved(with inputs: [String: String]) -> Program {
        let inputBytes = inputs.values.reduce(0) { $0 + $1.utf8.count }
        var budget = SubstitutionBudget(remaining: Program.maxProgramExpansionBytes + rawTextBytes + inputBytes)
        let (values, _) = resolvedParametersValidated(with: inputs, budget: &budget)
        return resolved(using: values, budget: &budget)
    }

    func resolved(using values: [String: String], budget: inout SubstitutionBudget) -> Program {
        // Worked out, a parameter is final too: one that took in an input's braces is not read again either.
        // When `sealedOrigin` is present (from `PlanDSL` `foreach`/`def` expansion), substitute from the pre-unsealing
        // template with `origin.data` merged as winning sealed `data` so brace-bearing cells stay literal (R15-03).
        let origin = sealedOrigin
        let data = origin.map { values.merging($0.data) { _, sealed in sealed } } ?? values
        let srcSteps = origin?.steps ?? steps
        let srcHandlers = origin?.handlers ?? handlers
        let srcDoneWhen = origin?.doneWhen ?? doneWhen
        let srcNext = origin?.next ?? next
        var p = self
        p.sealedOrigin = nil
        p.steps = srcSteps.map { $0.substituting([:], data: data, budget: &budget) }
        p.handlers = srcHandlers.map {
            Handler(when: $0.when.substituting([:], data: data, budget: &budget),
                    steps: $0.steps.map { $0.substituting([:], data: data, budget: &budget) })
        }
        p.doneWhen = srcDoneWhen?.substituting([:], data: data, budget: &budget)
        p.next = srcNext.map { Program.substituteBounded($0, [:], data: data, budget: &budget) }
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
    public static func score(_ name: String, _ instructions: String, _ levels: [String]) -> Question {
        Question(name: name, instructions: instructions, kind: .score(levels))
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
