import Foundation

extension PlanDSL {
    /// Flattens top-level steps, `if` branch steps and handler steps for static validation.
    static func allSteps(_ p: Program) -> [Step] {
        func flatten(_ steps: [Step]) -> [Step] {
            steps.flatMap { [$0] + ($0.branchSteps.map(flatten) ?? []) }
        }
        return flatten(p.steps) + flatten(p.handlers.flatMap(\.steps))
    }

    /// What is wrong with the steps of a program whose placeholders are filled in (`Program.resolved`): path data and
    /// draw settings, keys, and what is done under held keys. What a named input fills in later (a `{name}` still
    /// standing) is skipped: once the inputs are filled in, the same check reads it.
    public static func stepIssues(_ executed: Program) -> [String] {
        var issues: [String] = []
        for step in allSteps(executed) {
            switch step.action {
            case .draw: if let issue = drawIssue(step) { issues.append("step \(step.id): draw: \(issue)") }
            case .key, .keydown, .keyup: if let issue = keyIssue(step) { issues.append("step \(step.id): \(issue)") }
            case .openFile: if let issue = openFileIssue(step) { issues.append("step \(step.id): open: \(issue)") }
            case .ensure:
                if step.guardCondition == nil {
                    issues.append("step \(step.id): ensure requires a condition")
                } else if step.guardCondition?.isDeterministic == false {
                    issues.append("step \(step.id): ensure condition must be deterministic")
                }
                let body = step.branchSteps ?? []
                if !(1...maxBranchSteps).contains(body.count) {
                    issues.append("step \(step.id): ensure takes 1 to \(maxBranchSteps) steps")
                }
                if body.contains(where: { $0.action == .conditional || $0.action == .ensure }) {
                    issues.append("step \(step.id): nested conditional is not allowed inside 'ensure'")
                }
            case .fill:
                let count = step.fillEntries?.count ?? 0
                if !(1...IRCompiler.maxFillEntries).contains(count) {
                    issues.append("step \(step.id): fill requires 1 to \(IRCompiler.maxFillEntries) field assignments")
                }
            case .scan:
                if step.target == nil { issues.append("step \(step.id): scan requires a target") }
                if let raw = step.options?["limit"], let n = Int(raw), !(1...IRCompiler.maxScanLimit).contains(n) {
                    issues.append("step \(step.id): scan limit must be between 1 and \(IRCompiler.maxScanLimit)")
                } else if let raw = step.options?["limit"], Int(raw) == nil {
                    issues.append("step \(step.id): scan limit must be a whole number")
                }
                let name = (step.text ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "{} \t\n"))
                if name.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) == nil {
                    issues.append("step \(step.id): scan variable name '\(name)' must be letters, digits and _")
                }
            case .adjust:
                if step.target == nil { issues.append("step \(step.id): adjust requires a target") }
                if step.amount?.isFinite != true { issues.append("step \(step.id): adjust target value must be a finite number") }
                if let raw = step.options?["tolerance"], !(Double(raw).map({ $0.isFinite && $0 > 0 }) ?? false) {
                    issues.append("step \(step.id): adjust tolerance must be greater than 0")
                }
                if let raw = step.options?["max"], !(Int(raw).map({ (1...AdjustBounds.maxAllowedSteps).contains($0) }) ?? false) {
                    issues.append("step \(step.id): adjust max steps must be between 1 and \(AdjustBounds.maxAllowedSteps)")
                }
            default: break
            }
            if let issue = boundIssue(step) { issues.append("step \(step.id): \(issue)") }
        }
        return issues + holdIssues(executed)
    }

    /// Static taint analysis for `read T -> {var}`: values read from untrusted UI must only flow into data sinks
    /// (`type`, `paste`, `set`, `select`, value comparisons) and never into control sinks (`key`, `keydown`, `keyup`,
    /// `menu`, `launch`, `app`, `call`), file paths (`file "..."`), or `{=...}` arithmetic expressions.
    public static func taintIssues(_ p: Program) -> [String] {
        let steps = allSteps(p)
        let readVars = Set(steps.compactMap { ($0.action == .read || $0.action == .scan) ? $0.text : nil }.filter { !$0.isEmpty })
        guard !readVars.isEmpty else { return [] }

        func placeholderVar(in s: String?) -> String? {
            guard let s, s.contains("{") else { return nil }
            let ns = s as NSString
            for m in Program.placeholder.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
                let raw = ns.substring(with: m.range(at: 1))
                guard !raw.hasPrefix("=") else { continue }
                let base = raw.hasSuffix(":number") ? String(raw.dropLast(7))
                    : raw.hasSuffix(":name") ? String(raw.dropLast(5)) : raw
                if readVars.contains(base) { return base }
            }
            return nil
        }

        func stripNumericReadPlaceholders(in expr: String) -> String {
            var s = expr
            for v in readVars {
                s = s.replacingOccurrences(of: "{\(v):number}", with: "1")
            }
            return s
        }

        func exprVar(in s: String?, allowNumericSanitized: Bool = false) -> String? {
            guard let s, s.contains("{=") else { return nil }
            var rest = Substring(s)
            while let open = rest.range(of: "{=") {
                var depth = 1
                var idx = open.upperBound
                while idx < rest.endIndex, depth > 0 {
                    if rest[idx] == "{" { depth += 1 } else if rest[idx] == "}" { depth -= 1 }
                    if depth > 0 { idx = rest.index(after: idx) }
                }
                let rawExpr = String(rest[open.upperBound..<idx])
                let expr = allowNumericSanitized ? stripNumericReadPlaceholders(in: rawExpr) : rawExpr
                if let v = placeholderVar(in: expr) { return v }
                for v in readVars {
                    let pattern = "(?<![A-Za-z0-9_])" + NSRegularExpression.escapedPattern(for: v) + "(?![A-Za-z0-9_])"
                    if expr.range(of: pattern, options: .regularExpression) != nil { return v }
                }
                rest = idx < rest.endIndex ? rest[rest.index(after: idx)...] : ""
            }
            return nil
        }

        var issues: [String] = []
        func checkTargetExprs(_ t: Target?, label: String) {
            guard let t else { return }
            for s in [t.label, t.text, t.mark, t.window, t.identifier] {
                if let v = exprVar(in: s) { issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in {=expr}") }
            }
            if let scope = t.scope {
                switch scope {
                case .inside(let inner), .spatial(_, let inner):
                    checkTargetExprs(inner, label: label)
                case .cell(let row, let col):
                    for s in [row, col] {
                        if let v = exprVar(in: s) { issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in {=expr}") }
                    }
                case .ordinal:
                    break
                }
            }
            for fb in t.fallbacks { checkTargetExprs(fb, label: label) }
        }

        func checkCondition(_ c: Condition?, label: String) {
            guard let c else { return }
            switch c {
            case .fileExists(let path):
                if let v = placeholderVar(in: path) { issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in file path") }
                if let v = exprVar(in: path) { issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in {=expr}") }
            case .fileContains(let path, let text):
                if let v = placeholderVar(in: path) { issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in file path") }
                if let v = exprVar(in: path) ?? exprVar(in: text, allowNumericSanitized: true) { issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in {=expr}") }
            case .windowAppears(let s), .windowGone(let s), .frontmost(let s), .check(let s):
                if let v = exprVar(in: s) { issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in {=expr}") }
            case .exists(let t), .gone(let t), .focused(let t):
                checkTargetExprs(t, label: label)
            case .valueEquals(let t, let s), .contains(let t, let s):
                checkTargetExprs(t, label: label)
                if let v = exprVar(in: s, allowNumericSanitized: true) { issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in {=expr}") }
            case .colorIs(let t, let s), .regionColor(let t, let s):
                checkTargetExprs(t, label: label)
                if let v = exprVar(in: s) { issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in {=expr}") }
            case .regionChanged(let t):
                checkTargetExprs(t, label: label)
            case .ocrContains(let t, let s):
                checkTargetExprs(t, label: label)
                if let v = exprVar(in: s, allowNumericSanitized: true) { issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in {=expr}") }
            case .visualMatch(let t, let path, _):
                checkTargetExprs(t, label: label)
                if let v = placeholderVar(in: path) { issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in visual_match path") }
                if let v = exprVar(in: path) { issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in {=expr}") }
            case .styled(let t, let s, let traits):
                checkTargetExprs(t, label: label)
                if let v = exprVar(in: s) ?? traits.lazy.compactMap({ exprVar(in: $0) }).first {
                    issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in {=expr}")
                }
            case .all(let cs), .any(let cs):
                for item in cs { checkCondition(item, label: label) }
            case .not(let inner):
                checkCondition(inner, label: label)
            }
        }

        for (k, v) in p.params.sorted(by: { $0.key < $1.key }) {
            if let tv = exprVar(in: v) { issues.append("param \(k): tainted variable '{\(tv)}' from read cannot be used in {=expr}") }
        }
        for step in steps {
            let label = "step \(step.id)"
            switch step.action {
            case .key, .keydown, .keyup, .launch, .app, .call, .openFile:
                if let v = placeholderVar(in: step.text) {
                    issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in \(step.action.rawValue)")
                }
            case .menu:
                let paths = (step.menu.map { [$0] } ?? []) + (step.menuFallbacks ?? [])
                for path in paths {
                    for item in path {
                        if let v = placeholderVar(in: item) {
                            issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in menu")
                        }
                    }
                }
            default:
                break
            }
            let safeDataSink = [.type, .paste, .set, .fill].contains(step.action)
            if let v = exprVar(in: step.text, allowNumericSanitized: safeDataSink) { issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in {=expr}") }
            for entry in step.fillEntries ?? [] {
                checkTargetExprs(entry.target, label: label)
                if let v = exprVar(in: entry.value, allowNumericSanitized: true) {
                    issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in {=expr}")
                }
            }
            for path in (step.menu.map { [$0] } ?? []) + (step.menuFallbacks ?? []) {
                for item in path {
                    if let v = exprVar(in: item) { issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in {=expr}") }
                }
            }
            for (_, val) in (step.options ?? [:]).sorted(by: { $0.key < $1.key }) {
                if let v = exprVar(in: val) { issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in {=expr}") }
            }
            checkTargetExprs(step.target, label: label)
            checkTargetExprs(step.to, label: label)
            checkCondition(step.expect, label: label)
            checkCondition(step.guardCondition, label: label)
        }
        for handler in p.handlers { checkCondition(handler.when, label: "handler") }
        checkCondition(p.doneWhen, label: "done:")
        var unique: [String] = []
        var seen = Set<String>()
        for issue in issues where seen.insert(issue).inserted { unique.append(issue) }
        return unique
    }

    /// A statement without its trailing comment: `#` or `//` outside quotes, with a space before it and a space or
    /// the end of the line after it (`"#FF0000"`, `#identifier` and `http://…` are no comments).
    static func withoutComment(_ line: String) -> String {
        let (chars, quoted) = quoting(line)
        for i in chars.indices.dropFirst() where !quoted[i] && chars[i - 1].isWhitespace {
            let end = chars[i] == "#" ? i + 1 : chars[i] == "/" && i + 1 < chars.count && chars[i + 1] == "/" ? i + 2 : nil
            if let end, end == chars.count || chars[end].isWhitespace { return String(chars[..<i]).trimmingCharacters(in: .whitespaces) }
        }
        return line
    }

    /// What is wrong with the key a `key`, `keydown` or `keyup` step names, once its placeholders are filled in.
    static func keyIssue(_ step: Step) -> String? {
        guard let text = step.text, !Program.hasPlaceholder(text), keyCombo(text, holding: step.action != .key) == nil else { return nil }
        return badKey(text)
    }

    static func badKey(_ written: String) -> String {
        "bad key combo '\(written)': write the modifiers (cmd, shift, option, ctrl, fn), then one key: a character or a name such as return, tab, space, escape, backspace, left, f5, plus, minus"
    }

    /// What a program does with held keys that no check of a single step can stand behind. A key, typed text or a
    /// paste sent while a modifier is held is another shortcut than its step says (Backspace under a held Command
    /// moves a file to the Trash), and a key that stays down after the program is the user's problem. So steps that
    /// send keys (a called procedure may) do not run under a held modifier, also not from a handler, and every
    /// `keydown` has its `keyup`.
    static func holdIssues(_ p: Program) -> [String] {
        // A set may type its value and commit it with a key, and a menu command in a background app is sent as its shortcut.
        func keyboard(_ step: Step) -> Bool { [.key, .type, .paste, .set, .menu, .call, .fill, .adjust].contains(step.action) }
        func isModifier(_ key: String) -> Bool { modifierNames[key] != nil || Program.hasPlaceholder(key) }
        var issues: [String] = []
        var held: [(key: String, step: Int)] = []
        var holdsModifier = false
        func checkStep(_ step: Step, parentId: Int? = nil, parentKind: String = "if") {
            let sid = parentId ?? step.id
            switch step.action {
            case .keydown, .keyup:
                if parentId != nil {
                    issues.append("step \(sid): \(step.action.rawValue) is not allowed inside '\(parentKind)'")
                    return
                }
                guard let text = step.text else { return }
                // A key an input names later is not known yet: it may be a modifier.
                let combo = keyCombo(text, holding: true)?.combo
                let keys = combo.map { $0.modifiers.compactMap { modifierSpelling[$0] } + [$0.key] } ?? [text]
                held.removeAll { keys.contains($0.key) }
                if step.action == .keydown { held += keys.map { ($0, step.id) } }
                holdsModifier = holdsModifier || held.contains { isModifier($0.key) }
            case .app, .launch, .openFile:
                guard let hold = held.first else { return }
                issues.append("step \(sid): \(step.action.rawValue) runs while \(hold.key) is held (keydown in step \(hold.step)): release it first (keyup \(hold.key))")
            case .conditional, .ensure:
                for sub in step.branchSteps ?? [] { checkStep(sub, parentId: sid, parentKind: step.action.rawValue) }
            case _ where keyboard(step):
                guard let hold = held.first(where: { isModifier($0.key) }) else { return }
                var advice = "release it first (keyup \(hold.key))"
                if step.action == .key, let own = step.text.flatMap({ keyCombo($0) }),
                   let whole = keyCombo((held.map(\.key).filter(isModifier) + [own.text]).joined(separator: "+")) {
                    advice = "write the shortcut as one step (key \(whole.text))"
                }
                issues.append("step \(sid): \(step.action.rawValue) runs while \(hold.key) is held (keydown in step \(hold.step)): \(advice)")
            default:
                break
            }
        }
        for step in p.steps { checkStep(step) }
        for hold in held { issues.append("\(hold.key) is still held when the program ends (keydown in step \(hold.step)): add keyup \(hold.key)") }
        let handlerSteps = p.handlers.flatMap(\.steps).flatMap { [$0] + ($0.branchSteps ?? []) }
        if holdsModifier, let step = handlerSteps.first(where: keyboard) {
            issues.append("a handler's \(step.action.rawValue) step could run while a modifier is held: handlers of a program that holds one take no key, type, paste, set, menu or call step")
        }
        return issues
    }

    /// What is wrong with an `open "/abs/path"` step's path, once placeholders are filled in.
    public static func openFileIssue(_ step: Step) -> String? {
        guard let raw = step.text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return "needs a quoted absolute file path"
        }
        if Program.hasPlaceholder(raw) { return nil }
        guard raw.hasPrefix("/") || raw.hasPrefix("~/") else {
            return "path '\(raw)' must be absolute (starting with '/' or '~/')"
        }
        if raw.contains("\0") || raw.contains("\n") || raw.contains("\r") {
            return "path contains invalid control characters"
        }
        if (raw as NSString).pathComponents.contains("..") {
            return "path '\(raw)' must not contain '..' traversal"
        }
        return nil
    }

    /// What is wrong with a draw step's path data or settings, as far as they are written out.
    static func drawIssue(_ step: Step) -> String? {
        do {
            _ = try StrokeGeometry.options((step.options ?? [:]).filter { !$0.value.contains("{") })
            if let data = step.text, !data.contains("{") {
                let trimmed = data.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("$") {
                    guard StrokeBank.isStrokeToken(trimmed) else {
                        return "invalid stroke bank reference '\(trimmed)' (use $refN:ink, $refN:ink[a..b], $refN:layer_k, or $refN:layer_k[a..b])"
                    }
                    guard !trimmed.hasSuffix(":seeds") else {
                        return "'\(trimmed)' names fill seed points, not strokes (use $refN:ink or $refN:layer_k)"
                    }
                } else {
                    try StrokeGeometry.validate(data)
                }
            }
            return nil
        } catch {
            return "\(error)"
        }
    }

    /// The `{=…}` expressions left over once parameters are filled in and arithmetic is worked out.
    /// Accepts a pre-resolved `Program` to avoid resolving twice during parsing (R15-06).
    static func invalidExpressions(_ p: Program, resolved: Program? = nil) -> [String] {
        let readVars = Set(allSteps(p).compactMap { ($0.action == .read || $0.action == .scan) ? $0.text : nil }.filter { !$0.isEmpty })
        var executed = resolved ?? p.resolved
        executed.params = [:]
        executed.template = nil
        let text = serialize(executed)
        guard text.contains("{=") else { return [] }
        let braceMap = Program.matchingBraceMap(in: text)
        var out: [String] = []
        var searchFrom = text.startIndex
        while searchFrom < text.endIndex, let open = text.range(of: "{=", range: searchFrom..<text.endIndex) {
            guard let end = braceMap[open.lowerBound] else {
                searchFrom = open.upperBound
                continue
            }
            let expr = String(text[open.upperBound..<text.index(before: end)])
            if !readVars.isEmpty, expr.contains(":number}") {
                var probe = expr
                for v in readVars { probe = probe.replacingOccurrences(of: "{\(v):number}", with: "1") }
                if Arithmetic.evaluate(probe) != nil {
                    searchFrom = end
                    continue
                }
            }
            out.append(expr)
            searchFrom = end
        }
        return out
    }

    /// The longest wait or timeout a plan may ask for: the longest run a caller can budget.
    static let maxWaitMs = 600_000.0

    /// Default dwell duration (in milliseconds) for `hover T` when no explicit dwell is given.
    public static let defaultHoverMs = 300

    /// The longest dwell duration a `hover T <ms>` step may ask for.
    public static let maxHoverMs = 10_000.0

    /// The largest scroll a step may ask for, in lines either way: the executor converts it to a whole number of pixels.
    static let maxScrollAmount = 1000.0

    /// The largest screen coordinate a point may name either way: a drag moves through every few points between its ends.
    static let maxCoordinate = 100_000.0

    static func scrollIssue(_ amount: Double) -> String? {
        guard !amount.isFinite || abs(amount) > maxScrollAmount else { return nil }
        let limit = Int(maxScrollAmount)
        return "scroll takes an amount from -\(limit) to \(limit) lines, not \(number(amount)): scroll several times or use a smaller amount"
    }

    static func hoverIssue(_ amount: Double) -> String? {
        guard !amount.isFinite || amount < 0 || amount > maxHoverMs else { return nil }
        return "hover takes a time from 0 to \(Int(maxHoverMs)) ms, not \(number(amount))"
    }

    static func pointIssue(_ p: ScreenPoint) -> String? {
        guard !p.x.isFinite || !p.y.isFinite || abs(p.x) > maxCoordinate || abs(p.y) > maxCoordinate else { return nil }
        let limit = Int(maxCoordinate)
        return "a point takes two finite screen coordinates from -\(limit) to \(limit), not (\(number(p.x)),\(number(p.y))): write the point as the observation shows it, such as (640,400)"
    }

    /// What is wrong with the amounts and points of a step, wherever it comes from (a stored procedure is not parsed).
    static func boundIssue(_ step: Step) -> String? {
        if step.action == .scroll, let issue = [step.amount, step.amountX].compactMap({ $0 }).lazy.compactMap(scrollIssue).first { return issue }
        if step.action == .hover, let amount = step.amount, let issue = hoverIssue(amount) { return issue }
        func points(_ t: Target?) -> [ScreenPoint] {
            guard let t else { return [] }
            var out = t.point.map { [$0] } ?? []
            if case .inside(let inner)? = t.scope { out += points(inner) }
            if case .spatial(_, let inner)? = t.scope { out += points(inner) }
            for fb in t.fallbacks { out += points(fb) }
            return out
        }
        let fillPoints = (step.fillEntries ?? []).flatMap { points($0.target) }
        return (points(step.target) + points(step.to) + fillPoints).lazy.compactMap(pointIssue).first.map { "\(step.action.rawValue): \($0)" }
    }

}
