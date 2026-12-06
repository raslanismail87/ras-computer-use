import Foundation

/// The compact line format Mercury writes (≈ 8× fewer tokens than JSON):
///
///     template: Rename the current item to {name}
///     param name = Archive
///     1 menu "Ebene › Ebene umbenennen" -> focused @AXTextField"Name"
///     2 type @AXTextField"Name" "{name}" -> value @AXTextField"Name" "{name}"
///     3 key return -> gone @AXTextField"Name"
///     on window "Ersetzen|Replace" : escalate "overwrite"
///     done: exists @AXRow"{name}"
///
/// A program that stops at a screen it cannot see yet ends with `next: <the work that remains>` instead of `done:`.
public enum PlanDSL {
    public struct ParseError: Error, CustomStringConvertible {
        public var issues: [String]
        public var description: String { issues.joined(separator: "; ") }
    }

    static let knownRoles = ["AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXComboBox", "AXTextField",
                             "AXTextArea", "AXSlider", "AXIncrementor", "AXLink", "AXMenuItem", "AXTab", "AXDisclosureTriangle",
                             "AXSearchField", "AXSecureTextField", "AXCell", "AXRow", "AXStaticText", "AXImage", "AXGroup",
                             "AXWindow", "AXSheet", "AXList", "AXTable", "AXOutline", "AXScrollArea", "AXToolbar", "AXColorWell",
                             "AXMenuBarItem", "AXSwitch", "AXSplitGroup", "AXWebArea", "AXHeading", "AXDialog", "AXTabGroup",
                             "AXRadioGroup", "AXProgressIndicator", "AXValueIndicator", "AXLevelIndicator", "AXLayoutArea", "AXLayoutItem",
                             "AXBrowser", "AXColumn", "AXSplitter", "AXPopover", "AXMenu", "AXMenuBar", "AXDateField", "AXTimeField",
                             "AXRuler", "AXBusyIndicator", "AXDrawer", "AXHandle", "AXStepper", "AXSegmentedControl"]
    static let placeholderChecks: Set<String> = ["yes", "done", "true", "ok", "success", "completed", "no"]
    /// The highest step number a program may use: the executor keys every step by its number, and the numbers above
    /// this are taken by the steps of handlers and called procedures.
    public static let maxStepNumber = 9_999
    /// Hard compile-time expansion limits for PlanDSL 3.0 (`repeat`, `foreach`, `def`/`use`).
    public static let maxRepeatCount = 100
    public static let maxForEachRows = 100
    public static let maxMacroDepth = 2
    public static let maxExpandedSteps = 500

    // MARK: Parsing

    public static func parse(_ text: String, inputs: [String: String] = [:]) throws -> Program {
        var program = Program(steps: [])
        var issues: [String] = []
        var cleaned = text
        if cleaned.contains("```") {
            cleaned = cleaned.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }.joined(separator: "\n")
        }
        let joined = joinQuotedLineBreaks(cleaned.components(separatedBy: .newlines))
        let rawLines: [String]
        let sealedData: [String: String]
        let exportedMacros: [ExportedMacro]
        if containsExpansionDirective(joined) {
            (rawLines, sealedData, exportedMacros) = try expandStatements(joined, inputs: inputs)
        } else {
            rawLines = joined
            sealedData = [:]
            exportedMacros = []
        }
        program.exportedMacros = exportedMacros
        for rawLine in rawLines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") { continue }
            let lower = line.lowercased()
            if lower.hasPrefix("template:") {
                program.template = String(line.dropFirst(9)).trimmingCharacters(in: .whitespaces)
            } else if lower.hasPrefix("param ") {
                let body = line.dropFirst(6)
                guard let eq = body.firstIndex(of: "=") else { issues.append("bad param line: \(line)"); continue }
                let name = body[..<eq].trimmingCharacters(in: .whitespaces)
                var value = body[body.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                if value.hasPrefix("\"") {
                    var t = Tokenizer(value)
                    value = t.quoted()
                } else {
                    // Written without quotes, \n and \t still mean a line break and a tab (rows of a table to type).
                    value = unescaped(value)
                }
                program.params[name] = value
            } else if lower.hasPrefix("done:") {
                // A completion check that does not parse would leave the plan without one: the whole plan is rejected.
                let line = withoutComment(line)
                do { program.doneWhen = try parseCondition(String(line.dropFirst(5))) } catch { issues.append("bad completion check '\(line)': \(error)") }
            } else if lower.hasPrefix("next:") {
                let rest = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if rest.isEmpty { issues.append("next: needs the work that remains") } else { program.next = rest }
            } else if lower.hasPrefix("on ") {
                let line = withoutComment(line)
                guard let colon = splitOutsideQuotes(String(line.dropFirst(3)), separator: " : ") else {
                    issues.append("bad handler: \(line)"); continue
                }
                do {
                    guard let when = try parseCondition(colon.0) else { issues.append("handler without a condition: \(line)"); continue }
                    let steps = try splitAllOutsideQuotes(colon.1, separator: " ; ").enumerated().map { i, s in try parseStep("\(i + 1) " + s) }
                    program.handlers.append(Handler(when: when, steps: steps))
                } catch {
                    issues.append("bad handler '\(line)': \(error)")
                }
            } else if let first = line.first, first.isNumber {
                let line = withoutComment(line)
                do { program.steps.append(try parseStep(line)) } catch { issues.append("line '\(line)': \(error)") }
            }
            // Any other line is prose around the program (it carries no steps, guards or checks) and is skipped.
        }
        // A program with nothing left to do but its completion check (the answer is on screen) has no steps.
        if program.steps.isEmpty && program.doneWhen == nil { issues.append("no steps") }
        // The executor keys what a step resolved to by its number: a second step with the same number would act on the
        // first one's element, and the numbers above `maxStepNumber` are keys of other steps.
        var uses: [Int: Int] = [:]
        for step in program.steps { uses[step.id, default: 0] += 1 }
        var told = Set<Int>()
        for step in program.steps where told.insert(step.id).inserted {
            let count = uses[step.id, default: 0]
            if count > 1 {
                issues.append("step \(step.id) is numbered \(count == 2 ? "twice" : "\(count) times"): give every step its own number (1, 2, 3 …)")
            }
            if step.id > maxStepNumber { issues.append("step \(step.id) is numbered too high: number the steps 1, 2, 3 … up to \(maxStepNumber)") }
        }
        // Path data, draw settings, keys, held modifiers and tainted `read` variables are checked at admission.
        var taint = taintIssues(program)
        for issue in taintIssues(program.resolved) where !taint.contains(issue) { taint.append(issue) }
        // `{=…}` is worked out by the executor and allows only arithmetic: anything else (a method call, splitting a path)
        // could never be checked, so the plan is rejected instead of running with a check that cannot hold.
        for expr in invalidExpressions(program) where !taint.contains(where: { $0.contains("{=expr}") }) {
            issues.append("{=\(expr)} is not arithmetic: use only numbers (no thousands separators), + - * / and parentheses")
        }
        issues += taint
        issues += stepIssues(program.resolved)
        if !issues.isEmpty { throw ParseError(issues: issues) }
        if !sealedData.isEmpty {
            program.steps = program.steps.map { $0.substituting([:], data: sealedData) }
            program.handlers = program.handlers.map { Handler(when: $0.when.substituting([:], data: sealedData), steps: $0.steps.map { $0.substituting([:], data: sealedData) }) }
            program.doneWhen = program.doneWhen?.substituting([:], data: sealedData)
        }
        return program
    }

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
        let readVars = Set(steps.compactMap { $0.action == .read ? $0.text : nil }.filter { !$0.isEmpty })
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
            let safeDataSink = [.type, .paste, .set].contains(step.action)
            if let v = exprVar(in: step.text, allowNumericSanitized: safeDataSink) { issues.append("\(label): tainted variable '{\(v)}' from read cannot be used in {=expr}") }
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
        func keyboard(_ step: Step) -> Bool { [.key, .type, .paste, .set, .menu, .call].contains(step.action) }
        func isModifier(_ key: String) -> Bool { modifierNames[key] != nil || Program.hasPlaceholder(key) }
        var issues: [String] = []
        var held: [(key: String, step: Int)] = []
        var holdsModifier = false
        func checkStep(_ step: Step, parentId: Int? = nil) {
            let sid = parentId ?? step.id
            switch step.action {
            case .keydown, .keyup:
                if parentId != nil {
                    issues.append("step \(sid): \(step.action.rawValue) is not allowed inside 'if'")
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
            case .conditional:
                for sub in step.branchSteps ?? [] { checkStep(sub, parentId: sid) }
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
    static func invalidExpressions(_ p: Program) -> [String] {
        let readVars = Set(allSteps(p).compactMap { $0.action == .read ? $0.text : nil }.filter { !$0.isEmpty })
        var executed = p.resolved
        executed.params = [:]
        executed.template = nil
        let text = serialize(executed)
        guard text.contains("{=") else { return [] }
        var out: [String] = []
        var rest = Substring(text)
        while let open = rest.range(of: "{=") {
            var depth = 1
            var idx = open.upperBound
            while idx < rest.endIndex, depth > 0 {
                if rest[idx] == "{" { depth += 1 } else if rest[idx] == "}" { depth -= 1 }
                if depth > 0 { idx = rest.index(after: idx) }
            }
            guard depth == 0 else { break }
            let expr = String(rest[open.upperBound..<idx])
            if !readVars.isEmpty, expr.contains(":number}") {
                var probe = expr
                for v in readVars { probe = probe.replacingOccurrences(of: "{\(v):number}", with: "1") }
                if Arithmetic.evaluate(probe) != nil {
                    rest = rest[rest.index(after: idx)...]
                    continue
                }
            }
            out.append(expr)
            rest = rest[rest.index(after: idx)...]
        }
        return out
    }

    struct LineError: Error, CustomStringConvertible {
        var description: String
        init(_ d: String) { description = d }
    }

    /// Extracts the leading step number, action word and remaining raw text of a step line before splitting on `->` or `:`.
    private static func splitStepHead(_ line: String) throws -> (id: Int, action: StepAction, rest: String) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let firstEnd = trimmed.firstIndex(where: \.isWhitespace) else { throw LineError("missing step number") }
        let idText = String(trimmed[..<firstEnd])
        guard let id = Int(idText.trimmingCharacters(in: CharacterSet(charactersIn: ".):"))) else { throw LineError("missing step number") }
        let afterId = trimmed[firstEnd...].drop(while: \.isWhitespace)
        guard !afterId.isEmpty else { throw LineError("missing action") }
        let actEnd = afterId.firstIndex(where: \.isWhitespace) ?? afterId.endIndex
        let actWord = String(afterId[..<actEnd])
        guard !actWord.hasPrefix("\"") else { throw LineError("missing action") }
        guard let action = StepAction(rawValue: actWord.lowercased()) ?? alias(actWord.lowercased()) else {
            throw LineError("unknown action '\(actWord)'")
        }
        let rest = String(afterId[actEnd...]).trimmingCharacters(in: .whitespaces)
        return (id, action, rest)
    }

    static let maxFallbackAlternatives = 4
    static let maxBranchSteps = 6
    static let maxOrBranches = 4
    static let maxAndConjuncts = 6

    static func parseStep(_ line: String) throws -> Step {
        let (id, action, rest) = try splitStepHead(line)

        if action == .conditional {
            guard let (condRaw, bodyRaw) = splitOutsideQuotes(rest, separator: " : ") else {
                throw LineError("if needs '<condition> : <step>' (spaces around ':')")
            }
            guard let guardCond = try parseCondition(condRaw) else { throw LineError("if needs a condition before ':'") }
            guard guardCond.isDeterministic else { throw LineError("if condition must be deterministic (no check or mark\"...\")") }
            let rawSteps = splitAllOutsideQuotes(bodyRaw, separator: " ; ").filter { !$0.isEmpty }
            guard (1...maxBranchSteps).contains(rawSteps.count) else {
                throw LineError("if takes 1 to \(maxBranchSteps) steps separated by ' ; '")
            }
            var branch: [Step] = []
            for (i, rawSub) in rawSteps.enumerated() {
                let sub = try parseStep("\(i + 1) " + rawSub)
                if sub.action == .conditional { throw LineError("nested 'if' is not allowed") }
                if sub.action == .keydown || sub.action == .keyup { throw LineError("\(sub.action.rawValue) is not allowed inside 'if'") }
                branch.append(sub)
            }
            return Step(id: id, action: .conditional, guardCondition: guardCond, branchSteps: branch)
        }

        if action == .read {
            guard let (lhs, rhs) = splitOutsideQuotes(rest, separator: "->") else {
                throw LineError("read needs '-> {var}', e.g. read e5 -> {total} or read color canvas@(0.5,0.5) -> {bg}")
            }
            var tokenizer = Tokenizer(lhs)
            var tokens = try tokenizer.tokens()
            var readColor = false
            if case .word(let kw)? = tokens.first, ["color", "colour"].contains(kw.lowercased()) {
                readColor = true
                tokens.removeFirst()
            }
            let t = try target(&tokens, required: true)
            if let extra = tokens.first { throw LineError("unexpected \(extra) after the arguments of read") }
            let dest = rhs.trimmingCharacters(in: .whitespaces)
            guard dest.hasPrefix("{"), dest.hasSuffix("}") else {
                throw LineError("read destination must be {var}, got '\(dest)'")
            }
            let name = String(dest.dropFirst().dropLast())
            guard name.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil else {
                throw LineError("read variable name '\(name)' must be letters, digits and _")
            }
            return Step(id: id, action: .read, target: t, text: name, options: readColor ? ["kind": "color"] : nil)
        }

        if action == .frame {
            var body = rest
            var expect: Condition?
            var timeout: Int?
            if let (lhs, rhs) = splitOutsideQuotes(rest, separator: "->") {
                body = lhs
                var cond = rhs
                let parts = splitAllOutsideQuotes(rhs, separator: " within ")
                var limit = Tokenizer(parts[parts.count - 1])
                if parts.count >= 2, var time = try? limit.tokens(), let ms = try milliseconds(&time, of: "within"), time.isEmpty {
                    cond = parts.dropLast().joined(separator: " within ")
                    timeout = Int(ms.rounded())
                }
                expect = try parseCondition(cond)
            }
            guard let (lhsRaw, rhsRaw) = splitOutsideQuotes(body, separator: "=") else {
                throw LineError("frame needs 'canvas = w1@(x,y,w,h)' or 'canvas = r#'")
            }
            let lhs = lhsRaw.trimmingCharacters(in: .whitespaces).lowercased()
            guard lhs == "canvas" else {
                throw LineError("frame only binds 'canvas' (got '\(lhsRaw.trimmingCharacters(in: .whitespaces))')")
            }
            let rhs = rhsRaw.trimmingCharacters(in: .whitespaces)
            if rhs.range(of: #"^[rR]\d+$"#, options: .regularExpression) != nil {
                return Step(id: id, action: .frame, target: Target(canvasTarget: .region(id: rhs.lowercased(), useSeed: false)),
                            expect: expect, timeoutMs: timeout)
            }
            if let at = rhs.range(of: "@(", options: .backwards), rhs.hasSuffix(")") {
                let winPart = String(rhs[..<at.lowerBound]).trimmingCharacters(in: .whitespaces)
                let rectPart = String(rhs[at.upperBound..<rhs.index(before: rhs.endIndex)])
                let nums = rectPart.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                guard nums.count == 4, nums.allSatisfy(\.isFinite),
                      nums[0] >= 0, nums[0] <= 1, nums[1] >= 0, nums[1] <= 1,
                      nums[2] > 0, nums[3] > 0, nums[0] + nums[2] <= 1.0001, nums[1] + nums[3] <= 1.0001 else {
                    throw LineError("frame canvas rect must be @(x,y,w,h) with normalized 0..1 values, got '\(rhs)'")
                }
                var winTarget: Target?
                if !winPart.isEmpty {
                    var tok = Tokenizer(winPart)
                    var toks = try tok.tokens()
                    winTarget = try target(&toks, required: true)
                    if let extra = toks.first { throw LineError("unexpected \(extra) in frame canvas target") }
                }
                let rectStr = nums.map(number).joined(separator: ",")
                return Step(id: id, action: .frame, target: winTarget, expect: expect, timeoutMs: timeout, options: ["rect": rectStr])
            }
            if rhs.hasPrefix("("), rhs.hasSuffix(")") {
                let rectPart = String(rhs.dropFirst().dropLast())
                let nums = rectPart.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                guard nums.count == 4, nums.allSatisfy(\.isFinite),
                      nums[0] >= 0, nums[0] <= 1, nums[1] >= 0, nums[1] <= 1,
                      nums[2] > 0, nums[3] > 0, nums[0] + nums[2] <= 1.0001, nums[1] + nums[3] <= 1.0001 else {
                    throw LineError("frame canvas rect must be (x,y,w,h) with normalized 0..1 values, got '\(rhs)'")
                }
                let rectStr = nums.map(number).joined(separator: ",")
                return Step(id: id, action: .frame, target: nil, expect: expect, timeoutMs: timeout, options: ["rect": rectStr])
            }
            throw LineError("frame canvas expects w1@(x,y,w,h) or r#, got '\(rhs)'")
        }

        var body = rest
        var expect: Condition?
        var timeout: Int?
        if let (lhs, rhs) = splitOutsideQuotes(rest, separator: "->") {
            body = lhs
            var cond = rhs
            // `within 2500ms`, `within 2500 ms`, `within 2s`: the last one, when a time follows it.
            let parts = splitAllOutsideQuotes(rhs, separator: " within ")
            var limit = Tokenizer(parts[parts.count - 1])
            if parts.count >= 2, var time = try? limit.tokens(), let ms = try milliseconds(&time, of: "within"), time.isEmpty {
                cond = parts.dropLast().joined(separator: " within ")
                timeout = Int(ms.rounded())
            }
            expect = try parseCondition(cond)
        }
        var tokenizer = Tokenizer(body)
        var tokens = try tokenizer.tokens()
        var step = Step(id: id, action: action, expect: expect, timeoutMs: timeout)
        switch action {
        case .press, .focus:
            step.target = try target(&tokens, required: true)
        case .hover:
            step.target = try target(&tokens, required: true)
            if let ms = try milliseconds(&tokens, of: "hover", maxMs: maxHoverMs) {
                step.amount = ms
            }
        case .click, .dclick, .rclick:
            step.target = try target(&tokens, required: true)
            step.modifiers = try modifiers(&tokens)
        case .type, .set, .select:
            step.target = try target(&tokens, required: false)
            if let s = string(&tokens) {
                step.text = s
            } else if let label = step.target?.label, step.target?.fallbacks.isEmpty == true, step.target?.scope == nil {
                // `type @AXTextArea"text"`: the text glued to a role reads as a label; it is the text.
                step.text = label
                step.target?.label = nil
                if step.target?.role == nil && step.target?.identifier == nil { step.target = nil }
            } else {
                throw LineError("\(action.rawValue) needs a quoted text")
            }
        case .key, .keydown, .keyup:
            guard var written = word(&tokens) ?? string(&tokens) else { throw LineError("\(action.rawValue) needs a key") }
            // "cmd + s" is "cmd+s".
            while case .word(let more)? = tokens.first, written.hasSuffix("+") || more.hasPrefix("+") {
                written += more
                tokens.removeFirst()
            }
            if Program.hasPlaceholder(written) {
                // A key that a parameter or an input names is read once that is filled in.
                step.text = written
            } else {
                guard let combo = keyCombo(written, holding: action != .key) else { throw LineError(badKey(written)) }
                step.text = combo.text
            }
        case .menu:
            func normalizedMenu(_ s: String) -> [String] {
                var items = menuPath(s)
                // The observation lists commands with their shortcut ("Neu … (cmd+n)"); a planner copies it into the path.
                if let last = items.last, let r = last.range(of: #"\s*\((cmd|command|ctrl|control|alt|opt|option|shift|fn|⌘|⌃|⌥|⇧)\b[^)]*\)?\s*$"#,
                                                             options: [.regularExpression, .caseInsensitive]), r.lowerBound > last.startIndex {
                    items[items.count - 1] = String(last[..<r.lowerBound])
                }
                return items
            }
            guard let s = string(&tokens) else { throw LineError("menu needs a quoted path") }
            step.menu = normalizedMenu(s)
            var fallbacks: [[String]] = []
            while case .pipe? = tokens.first {
                tokens.removeFirst()
                guard let alt = string(&tokens) else { throw LineError("menu fallback after '|' needs a quoted path") }
                fallbacks.append(normalizedMenu(alt))
                if fallbacks.count >= maxFallbackAlternatives {
                    throw LineError("at most \(maxFallbackAlternatives) menu paths may be joined with '|'")
                }
            }
            if !fallbacks.isEmpty { step.menuFallbacks = fallbacks }
        case .drag:
            step.target = try target(&tokens, required: true)
            step.to = try target(&tokens, required: true)
            step.modifiers = try modifiers(&tokens)
        case .scroll:
            step.target = try target(&tokens, required: false)
            step.amount = number(&tokens) ?? 3
            step.amountX = number(&tokens)
            if let issue = [step.amount, step.amountX].compactMap({ $0 }).lazy.compactMap(scrollIssue).first { throw LineError(issue) }
            step.modifiers = try modifiers(&tokens)
        case .scrollTo:
            step.target = try target(&tokens, required: true)
            if case .word(let w)? = tokens.first, w.lowercased() == "in" {
                tokens.removeFirst()
                step.to = try target(&tokens, required: true)
            }
            if step.timeoutMs == nil, case .word(let w)? = tokens.first, w.lowercased() == "within" {
                tokens.removeFirst()
                guard let ms = try milliseconds(&tokens, of: "within") else { throw LineError("within needs a time such as 3s or 2500ms") }
                step.timeoutMs = Int(ms.rounded())
            }
        case .wait:
            step.amount = try milliseconds(&tokens, of: "wait") ?? 300
        case .launch:
            step.text = text(&tokens)
        case .app:
            guard let name = text(&tokens), !name.isEmpty else { throw LineError("app needs an app name") }
            step.text = name
        case .openFile:
            guard let path = string(&tokens), !path.isEmpty else {
                throw LineError("open needs a quoted absolute file path (e.g. open \"/path/to/file\")")
            }
            step.text = path
            if !Program.hasPlaceholder(path), let issue = openFileIssue(step) {
                throw LineError("open: \(issue)")
            }
        case .activate:
            break
        case .escalate:
            step.text = text(&tokens) ?? "needs a decision"
        case .call:
            guard let s = string(&tokens) else { throw LineError("call needs the quoted procedure") }
            step.text = s
        case .draw:
            step.target = try target(&tokens, required: true)
            if let s = string(&tokens) {
                step.text = s
            } else if case .word(let tok)? = tokens.first, tok.hasPrefix("$") {
                guard StrokeBank.isStrokeToken(tok) else {
                    throw LineError("invalid stroke bank reference '\(tok)' (use $refN:ink, $refN:ink[a..b], $refN:layer_k, or $refN:layer_k[a..b])")
                }
                guard !tok.hasSuffix(":seeds") else {
                    throw LineError("'\(tok)' names fill seed points, not strokes (use $refN:ink or $refN:layer_k)")
                }
                tokens.removeFirst()
                step.text = tok
            } else {
                throw LineError("draw needs quoted path data or a $ref stroke token")
            }
            var options: [String: String] = [:]
            while let token = tokens.first {
                if let held = try modifiers(&tokens) {
                    guard step.modifiers == nil else { throw LineError("with is written twice") }
                    step.modifiers = held
                    continue
                }
                guard case .word(let w) = token, let eq = w.firstIndex(of: "="), eq != w.startIndex else { break }
                tokens.removeFirst()
                let key = w[..<eq].lowercased()
                var value = String(w[w.index(after: eq)...])
                // `box="0 0 24 24"`: a value with spaces is quoted.
                if value.isEmpty, let quoted = string(&tokens) { value = quoted }
                guard StrokeGeometry.optionNames.contains(key) else {
                    throw LineError("unknown draw option '\(key)' (the options are \(StrokeGeometry.optionNames.joined(separator: ", ")))")
                }
                guard options.updateValue(value, forKey: key) == nil else { throw LineError("draw option '\(key)' is written twice") }
            }
            if !options.isEmpty { step.options = options }
        case .paste:
            step.target = try target(&tokens, required: false)
            guard let s = string(&tokens) else { throw LineError("paste needs a quoted text") }
            step.text = s
        case .read, .conditional, .frame:
            break
        }
        // Whatever is left is something the step would not do: a third drag point, a modifier without `with`.
        if let extra = tokens.first { throw LineError("unexpected \(extra) after the arguments of \(action.rawValue)") }
        return step
    }

    static func alias(_ w: String) -> StepAction? {
        switch w {
        case "doubleclick", "double_click": return .dclick
        case "rightclick", "right_click": return .rclick
        case "type_text", "write": return .type
        case "select_text", "highlight": return .select
        case "set_value", "setvalue": return .set
        case "press_key", "shortcut", "hotkey": return .key
        case "select_menu", "menu_select": return .menu
        case "move": return .hover
        case "sleep", "pause": return .wait
        case "open_file", "openfile": return .openFile
        case "procedure", "run_procedure", "skill": return .call
        case "stroke", "sketch": return .draw
        case "key_down", "hold": return .keydown
        case "key_up", "release": return .keyup
        case "reveal": return .scrollTo
        default: return nil
        }
    }

    // MARK: Keys and modifiers

    static let modifierNames: [String: Modifier] = [
        "cmd": .command, "command": .command, "⌘": .command, "meta": .command, "super": .command, "shift": .shift, "⇧": .shift,
        "alt": .option, "opt": .option, "option": .option, "⌥": .option, "ctrl": .control, "control": .control, "⌃": .control,
        "fn": .function, "function": .function,
    ]

    static let modifierSpelling: [Modifier: String] = [.command: "cmd", .shift: "shift", .option: "option", .control: "ctrl", .function: "fn"]

    /// The one order a key combination's modifiers are stored in, whatever order a plan names them in: a shortcut is
    /// looked up and compared by its spelling (`shift+cmd+backspace` is `cmd+shift+backspace`).
    static let modifierOrder: [Modifier] = [.command, .shift, .option, .control, .function]

    static func ordered(_ held: [Modifier]) -> [Modifier] { modifierOrder.filter(held.contains) }

    /// The keys with a name (every other key is the one character it types), as `KeyCombo` spells them.
    public static let keyNames: Set<String> = Set(["return", "tab", "space", "backspace", "escape", "forward_delete", "home", "end", "pageup",
                                                   "pagedown", "left", "right", "down", "up", "help", "capslock"] + (1...12).map { "f\($0)" })

    /// Names for keys whose character has a meaning in a combo or is awkward to write.
    static let characterNames = ["plus": "+", "minus": "-", "equals": "=", "equal": "=", "comma": ",", "period": ".", "slash": "/"]

    /// A key combination as a `key`, `keydown` or `keyup` step writes it, with its canonical spelling ("⌘+S" is
    /// "cmd+s", "cmd++" is "cmd+plus", "shift+cmd+z" is "cmd+shift+z"). Nil for an unknown modifier or key name. With
    /// `holding`, modifiers may stand alone ("shift", "option+cmd"): the last of them in the fixed order is the key.
    public static func keyCombo(_ written: String, holding: Bool = false) -> (combo: KeyCombo, text: String)? {
        let s = written.trimmingCharacters(in: .whitespaces).lowercased()
        var names: [String]
        // "+" separates and is a key: a combo ending in it names the plus key.
        if s == "+" {
            names = ["plus"]
        } else if s.hasSuffix("++") {
            names = s.dropLast(2).components(separatedBy: "+") + ["plus"]
        } else {
            names = s.components(separatedBy: "+")
        }
        names = names.map { $0.trimmingCharacters(in: .whitespaces) }
        guard let last = names.last, !names.contains("") else { return nil }
        var held: [Modifier] = []
        for name in names.dropLast() {
            guard let m = modifierNames[name] else { return nil }
            held.append(m)
        }
        held = ordered(held)
        var key = last
        if holding, let m = modifierNames[last] {
            held = ordered(held + [m])
            key = modifierSpelling[held.removeLast()] ?? last
        } else if last.count > 1 {
            var name = last.replacingOccurrences(of: "_", with: "")
            for direction in ["left", "right", "up", "down"] where name == "arrow" + direction || name == direction + "arrow" { name = direction }
            key = characterNames[name] ?? KeyCombo.canonicalKey(name)
            guard key.count == 1 || keyNames.contains(key) else { return nil }
        }
        let text = (held.compactMap { modifierSpelling[$0] } + [key == "+" ? "plus" : key]).joined(separator: "+")
        return (KeyCombo(key: key, modifiers: held), text)
    }

    /// `with shift+cmd` after a pointer act: the modifier keys held during it.
    static func modifiers(_ tokens: inout [Token]) throws -> [Modifier]? {
        guard case .word(let w)? = tokens.first, w.lowercased() == "with" else { return nil }
        tokens.removeFirst()
        guard let names = word(&tokens) else { throw LineError("with needs modifier keys, such as shift or option+cmd") }
        var held: [Modifier] = []
        for name in names.lowercased().components(separatedBy: "+") {
            guard let m = modifierNames[name] else { throw LineError("unknown modifier '\(name)' after with (the modifiers are cmd, shift, option, ctrl, fn)") }
            if !held.contains(m) { held.append(m) }
        }
        return held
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
        return (points(step.target) + points(step.to)).lazy.compactMap(pointIssue).first.map { "\(step.action.rawValue): \($0)" }
    }

    /// A time in milliseconds: `500`, `500ms`, `500 ms`, `2s` or `2 s`. Nil when no number comes next. A time that
    /// is no number from 0 to `maxMs` is an error: the executor counts it in whole nanoseconds.
    static func milliseconds(_ tokens: inout [Token], of what: String, maxMs: Double = maxWaitMs) throws -> Double? {
        guard case .word(let w)? = tokens.first else { return nil }
        var text = w.lowercased()
        var scale = 1.0
        var used = 1
        if text.hasSuffix("ms") {
            text.removeLast(2)
        } else if text.hasSuffix("s") {
            text.removeLast()
            scale = 1000
        } else if tokens.count > 1, case .word(let unit) = tokens[1], ["ms", "s"].contains(unit.lowercased()) {
            used = 2
            scale = unit.lowercased() == "s" ? 1000 : 1
        }
        guard let value = Double(text) else { return nil }
        let ms = value * scale
        guard ms.isFinite, ms >= 0, ms <= maxMs else { throw LineError("\(what) takes a time from 0 to \(Int(maxMs)) ms, not \(w)") }
        tokens.removeFirst(used)
        return ms
    }

    /// A menu path's items: divided by "›", or by " > " in a path without one (an item's own ">" stays in its title).
    static func menuPath(_ s: String) -> [String] {
        s.components(separatedBy: s.contains("›") ? "›" : " > ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// A caller's program with every step numbered. A step may be written without its number (`click e5`); when one
    /// is, all steps are numbered in the order written, whatever numbers some of them carry. A program that numbers
    /// every step is returned as it is.
    public static func numbered(_ text: String) -> String {
        func isAct(_ word: Substring) -> Bool {
            let w = word.lowercased()
            return StepAction(rawValue: w) != nil || alias(w) != nil
        }
        /// The statement without its number when it is a numbered step, as it is when it is a step without one.
        func step(_ statement: String) -> (body: String, bare: Bool)? {
            let line = statement.trimmingCharacters(in: .whitespaces)
            let words = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let first = words.first else { return nil }
            if isAct(first) { return (line, true) }
            guard words.count == 2, Int(first.trimmingCharacters(in: CharacterSet(charactersIn: ".):"))) != nil,
                  let act = words[1].split(maxSplits: 1, whereSeparator: \.isWhitespace).first, isAct(act) else { return nil }
            return (String(words[1]), false)
        }
        let statements = statements(text)
        if containsExpansionDirective(statements.map(\.text)) { return text }
        let steps = statements.map { step($0.text) }
        guard steps.contains(where: { $0?.bare == true }) else { return text }
        var n = 0
        return zip(statements, steps).map { statement, step -> String in
            guard let step else { return statement.text }
            n += 1
            return "\(n) \(step.body)"
        }.joined(separator: "\n")
    }


    // MARK: Line breaks inside quotes

    /// A line break inside a quoted string (the model sometimes writes one instead of \n) continues the string, unless
    /// the next line starts a new statement (then the quote is simply unterminated and ends at the end of its line).
    /// A line that only looks like a statement stays text when it is a row of a table the quote goes on to close.
    static func joinQuotedLineBreaks(_ lines: [String]) -> [String] { joinedStatements(lines).map(\.text) }

    /// The statements of a program as `parse` reads them, each with the number (from 1) of the line it starts on:
    /// fence lines are dropped and a line break inside a quoted text is joined into its statement.
    ///
    /// A program whose first step is written without a number is read as one written that way throughout: there a
    /// line that reads as a step by itself (`key return`) starts one, as a numbered line does in a numbered program,
    /// so a quote left open never takes the steps after it for text. A line of quoted text that merely begins with
    /// an act's name ("click here to go on") reads as no step and stays text.
    public static func statements(_ text: String) -> [(line: Int, text: String)] {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated()
            .filter { !$0.element.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
        let written = lines.map { String($0.element) }
        return joinedStatements(written, bare: firstStepIsBare(written)).map { (line: lines[$0.first].offset + 1, text: $0.text) }
    }

    /// Whether a line starts with an act (`click e5`), as a step written without its number does.
    public static func startsBareStep(_ line: String) -> Bool {
        guard let first = line.split(maxSplits: 1, whereSeparator: \.isWhitespace).first else { return false }
        let word = first.lowercased()
        return StepAction(rawValue: word) != nil || alias(word) != nil
    }

    /// Whether a line is a whole step written without its number.
    static func isBareStep(_ line: String) -> Bool {
        startsBareStep(line) && (try? parse("1 " + line.trimmingCharacters(in: .whitespaces)))?.steps.count == 1
    }

    /// Whether the first step of a program carries no number.
    static func firstStepIsBare(_ lines: [String]) -> Bool {
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") || t.hasPrefix("//") { continue }
            if startsBareStep(t) { return true }
            // Lines that are no step (a handler, `template:`, `param`) come before the first step in either form.
            if t.first?.isNumber == true { return false }
        }
        return false
    }

    /// `joinQuotedLineBreaks` with the index in `lines` of each statement's first line. `bare`: see `statements`.
    static func joinedStatements(_ lines: [String], bare: Bool = false) -> [(first: Int, text: String)] {
        func startsStatement(_ line: String) -> Bool { Self.startsStatement(line) || (bare && isBareStep(line)) }
        var out: [(first: Int, text: String)] = []
        var open = false
        var rowsEnd = -1
        for (i, line) in lines.enumerated() {
            var continues = open && !startsStatement(line)
            if open, !continues, i > rowsEnd, isRow(line) {
                // Rows are text only up to the line that closes the quote, and only if no statement comes first.
                var j = i
                while j < lines.count, j == i || !startsStatement(lines[j]) || isRow(lines[j]) {
                    if !endsInsideQuote(lines[j], startingInside: true) {
                        rowsEnd = j
                        break
                    }
                    j += 1
                }
            }
            if open, i <= rowsEnd { continues = true }
            if continues {
                out[out.count - 1].text += "\\n" + line
            } else {
                out.append((i, line))
            }
            open = endsInsideQuote(line, startingInside: continues)
        }
        return out
    }

    static let statement = try! NSRegularExpression(pattern: #"^\s*(\d+\s|on\s|done:|next:|template:|param\s|repeat\s|foreach\s|(?:export\s+)?def\s|use\s|end(?:\s|$))"#, options: [.caseInsensitive])

    static func startsStatement(_ line: String) -> Bool {
        statement.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    /// Whether a line that starts like a statement is clearly data: it holds a tab, it is numbered but names no act
    /// ("2 Alan 85"), or it starts with "on" without a handler's colon.
    static func isRow(_ line: String) -> Bool {
        if line.contains("\t") { return true }
        let words = line.lowercased().split(whereSeparator: \.isWhitespace)
        guard let first = words.first else { return false }
        if first == "on" { return !line.contains(" : ") }
        guard words.count >= 2, Int(first.trimmingCharacters(in: CharacterSet(charactersIn: ".):"))) != nil else { return false }
        return StepAction(rawValue: String(words[1])) == nil && alias(String(words[1])) == nil
    }

    /// Whether a line leaves a quote open, as the tokenizer reads it: the quote that closes a label written without
    /// its opening quote opens nothing.
    static func endsInsideQuote(_ line: String, startingInside: Bool) -> Bool {
        var rest = Substring(line)
        if startingInside {
            var escaped = false
            var close: String.Index?
            for i in line.indices {
                if escaped { escaped = false } else if line[i] == "\\" { escaped = true } else if line[i] == "\"" { close = i; break }
            }
            guard let close else { return true }
            rest = line[line.index(after: close)...]
        }
        // A quote mark in a trailing comment (`# the 15" option`) opens nothing.
        var tokenizer = Tokenizer(withoutComment(String(rest)))
        _ = try? tokenizer.tokens()
        return tokenizer.unterminated
    }

    // MARK: Expectations

    private static let maxConditionDepth = 8

    public static func parseCondition(_ raw: String) throws -> Condition? {
        try parseCondition(raw, depth: 0)
    }

    private static func parseCondition(_ raw: String, depth: Int) throws -> Condition? {
        guard depth <= maxConditionDepth else {
            throw LineError("condition parentheses nested too deeply (max \(maxConditionDepth))")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return nil }
        let orParts = try splitConditionOutsideQuotesAndParens(trimmed, separator: " or ")
        guard orParts.count <= maxOrBranches else { throw LineError("at most \(maxOrBranches) conditions may be joined with 'or'") }
        var branches: [Condition] = []
        for orPart in orParts {
            let andParts = try splitConditionOutsideQuotesAndParens(orPart, separator: " and ")
            guard andParts.count <= maxAndConjuncts else { throw LineError("at most \(maxAndConjuncts) conditions may be joined with 'and'") }
            var conjuncts: [Condition] = []
            for part in andParts {
                if let c = try parseSingleCondition(part, depth: depth) {
                    if andParts.count > 1, case .all(let inner) = c {
                        conjuncts.append(contentsOf: inner)
                    } else {
                        conjuncts.append(c)
                    }
                } else if orParts.count > 1 || andParts.count > 1 {
                    throw LineError("empty condition in '\(trimmed)'")
                }
            }
            guard conjuncts.count <= maxAndConjuncts else {
                throw LineError("at most \(maxAndConjuncts) conditions may be joined with 'and'")
            }
            if !conjuncts.isEmpty {
                let branch: Condition = conjuncts.count == 1 ? conjuncts[0] : .all(conjuncts)
                if orParts.count > 1, case .any(let inner) = branch {
                    branches.append(contentsOf: inner)
                } else {
                    branches.append(branch)
                }
            }
        }
        guard branches.count <= maxOrBranches else {
            throw LineError("at most \(maxOrBranches) conditions may be joined with 'or'")
        }
        if branches.isEmpty { return nil }
        return branches.count == 1 ? branches[0] : .any(branches)
    }

    /// Recursively checks for conditions (`check`, `changed`) that may never appear under negation `!`.
    private static func forbiddenInNegation(_ c: Condition) -> String? {
        switch c {
        case .check: return "'!' cannot negate 'check'"
        case .regionChanged: return "'!' cannot negate 'changed'"
        case .all(let cs), .any(let cs):
            for sub in cs {
                if let issue = forbiddenInNegation(sub) { return issue }
            }
            return nil
        case .not(let inner):
            return forbiddenInNegation(inner)
        default:
            return nil
        }
    }

    /// Unwraps a single pair of balanced grouping parentheses spanning the entire string, returning the trimmed interior.
    private static func unwrapOuterParens(_ raw: String) throws -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("(") else { return nil }
        let (chars, quoted) = quoting(trimmed)
        guard chars.count >= 2, chars.first == "(" else { return nil }
        var depth = 0
        for i in chars.indices where !quoted[i] {
            if chars[i] == "(" {
                depth += 1
            } else if chars[i] == ")" {
                depth -= 1
                if depth < 0 { throw LineError("unexpected ')' in condition '\(trimmed)'") }
                if depth == 0 {
                    if i < chars.count - 1 { return nil }
                    let inner = String(chars[1..<(chars.count - 1)]).trimmingCharacters(in: .whitespaces)
                    guard !inner.isEmpty else { throw LineError("empty '()' in condition") }
                    return inner
                }
            }
        }
        throw LineError("unclosed '(' in condition '\(trimmed)'")
    }

    static func parseSingleCondition(_ raw: String, depth: Int = 0) throws -> Condition? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("!") {
            let innerRaw = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            guard !innerRaw.isEmpty else { throw LineError("'!' needs a condition after it") }
            guard !innerRaw.hasPrefix("!") else { throw LineError("double negation '!!' is not allowed") }
            let inner: Condition?
            if let grouped = try unwrapOuterParens(innerRaw) {
                inner = try parseCondition(grouped, depth: depth + 1)
            } else {
                inner = try parseSingleCondition(innerRaw, depth: depth + 1)
            }
            guard let inner else { throw LineError("'!' cannot negate 'none'") }
            if case .not = inner { throw LineError("double negation is not allowed") }
            if let issue = forbiddenInNegation(inner) { throw LineError(issue) }
            return .not(inner)
        }
        if let grouped = try unwrapOuterParens(trimmed) {
            return try parseCondition(grouped, depth: depth + 1)
        }
        var tokenizer = Tokenizer(trimmed)
        var tokens = try tokenizer.tokens()
        guard let first = tokens.first else { return nil }
        guard case .word(let w0) = first else { throw LineError("expected an expectation, got \(first)") }
        tokens.removeFirst()
        func isWindow(_ tokens: inout [Token]) -> Bool {
            guard case .word(let w)? = tokens.first, w.lowercased() == "window" else { return false }
            tokens.removeFirst()
            return true
        }
        /// The element a check reads. A window ref names none: a value or a style is read from an element.
        func element(_ t: Target, _ instead: String) throws -> Target {
            guard let ref = t.ref, ref.hasPrefix("w") else { return t }
            throw LineError("\(w0.lowercased()) takes an element, not the window \(ref): \(instead)")
        }
        let shown = "name the element that shows it (a table, a list, a text area)"
        /// What a check of presence, content or focus reads: an element or a window. A point in a window is neither.
        func subject(_ t: Target) throws -> Target {
            // A kind of window alone names every open window of that kind, the one in use too: never the one a step opens.
            if ["exists", "gone", "focused"].contains(w0.lowercased()), Resolver.namesWindowKind(t), t.label == nil, t.role?.contains("/") != true,
               Resolver.windowKind(t) == "AXWindow" {
                throw LineError("\(w0.lowercased()) @AXWindow names every open window, the one in use too: name the window by its title (\(w0.lowercased()) @AXWindow\"Resize\", window \"Resize\"), by its kind (\(w0.lowercased()) @AXDialog, \(w0.lowercased()) @AXSheet), or wait for changed")
            }
            guard let ref = t.ref, ref.hasPrefix("w"), t.relative != nil else { return t }
            throw LineError("\(w0.lowercased()) takes an element or a window, not a point in the window \(ref)")
        }
        let condition: Condition?
        switch w0.lowercased() {
        case "window":
            condition = .windowAppears(text(&tokens) ?? ".*")
        case "gone":
            // A window ref (`gone w2`) names that window, as an element ref names its element.
            if isWindow(&tokens) { condition = .windowGone(text(&tokens) ?? ".*") } else { condition = .gone(try subject(target(&tokens, required: true)!)) }
        case "exists":
            // `exists window "X"` reads as the window check, like `gone window "X"`.
            if isWindow(&tokens) { condition = .windowAppears(text(&tokens) ?? ".*") } else { condition = .exists(try subject(target(&tokens, required: true)!)) }
        case "value":
            var t = try element(target(&tokens, required: true)!, shown)
            var wanted = string(&tokens) ?? word(&tokens)
            // `value @AXTextArea"text"`: the text glued to a role is the value.
            if wanted == nil, let label = t.label, t.role != nil { wanted = label; t.label = nil }
            condition = .valueEquals(t, wanted ?? "")
        case "contains", "shows":
            // A window shows a text when anything in it, or its title, does.
            let t = try subject(target(&tokens, required: true)!)
            guard let text = string(&tokens), !text.isEmpty else { throw LineError("contains needs a quoted text") }
            condition = .contains(t, text)
        case "focused":
            condition = .focused(try subject(target(&tokens, required: true)!))
        case "changed":
            // `changed window` is how `changed` without a target is written out.
            if isWindow(&tokens) { condition = .regionChanged(nil) } else { condition = .regionChanged(try target(&tokens, required: false)) }
        case "file":
            let path = string(&tokens) ?? word(&tokens) ?? ""
            if case .word(let w) = tokens.first, w.lowercased() == "contains" {
                tokens.removeFirst()
                guard let text = string(&tokens) else { throw LineError("file … contains needs a quoted text") }
                condition = .fileContains(path, text)
            } else {
                condition = .fileExists(path)
            }
        case "style", "styled", "format":
            var t = try target(&tokens, required: false).map { try element($0, shown) }
            var quoted = string(&tokens)
            // `style @AXTextArea"text" bold`: the text glued to a role reads as a label; it is the text.
            if quoted == nil, let label = t?.label, t?.role != nil {
                quoted = label
                t?.label = nil
            }
            guard let text = quoted else { throw LineError("style needs the quoted text") }
            var traits: [String] = []
            while let w = word(&tokens) { traits += w.split(separator: ",").map(String.init).filter { !$0.isEmpty } }
            guard !traits.isEmpty else { throw LineError("style needs traits such as bold or !italic") }
            // A placeholder is a trait an input names later.
            let unknown = TextStyle.unknownTraits(traits.filter { !Program.hasPlaceholder($0) })
            guard unknown.isEmpty else { throw LineError("style knows no trait '\(unknown[0])': use \(TextStyle.traitSyntax) (prefix ! for not)") }
            condition = .styled(t, text, traits)
        case "front", "frontmost":
            condition = .frontmost(text(&tokens) ?? "")
        case "color", "colour":
            var t = try target(&tokens, required: true)!
            var glued: String?
            if tokens.isEmpty, let label = t.label, t.role != nil, t.fallbacks.isEmpty, t.scope == nil,
               ColourSample.parse(label) != nil || label.hasPrefix("{") { glued = label; t.label = nil }
            guard let hex = glued ?? string(&tokens) ?? word(&tokens), ColourSample.parse(hex) != nil || hex.contains("{") else {
                throw LineError("color needs \"#RRGGBB\"")
            }
            var tol: Double?
            if case .word(let w)? = tokens.first, w.lowercased().hasPrefix("tol=") {
                tokens.removeFirst()
                let rawTol = String(w.dropFirst(4))
                guard let d = Double(rawTol), d.isFinite, d >= 0, d <= 200 else {
                    throw LineError("color tol= needs a finite ΔE2000 number in 0..200, got '\(rawTol)'")
                }
                tol = d
            }
            condition = .colorIs(t, ColourSample.formatSpec(hex: hex, deltaE: tol))
        case "region_color", "region_colour":
            var t = try target(&tokens, required: true)!
            var glued: String?
            if tokens.isEmpty, let label = t.label, t.role != nil, t.fallbacks.isEmpty, t.scope == nil,
               ColourSample.parse(label) != nil || label.hasPrefix("{") { glued = label; t.label = nil }
            guard let hex = glued ?? string(&tokens) ?? word(&tokens), ColourSample.parse(hex) != nil || hex.contains("{") else {
                throw LineError("region_color needs \"#RRGGBB\"")
            }
            var tol: Double?
            if case .word(let w)? = tokens.first, w.lowercased().hasPrefix("tol=") {
                tokens.removeFirst()
                let rawTol = String(w.dropFirst(4))
                guard let d = Double(rawTol), d.isFinite, d >= 0, d <= 200 else {
                    throw LineError("region_color tol= needs a finite ΔE2000 number in 0..200, got '\(rawTol)'")
                }
                tol = d
            }
            condition = .regionColor(t, ColourSample.formatSpec(hex: hex, deltaE: tol))
        case "ocr_contains":
            var t = try target(&tokens, required: false)
            var quoted = string(&tokens)
            if quoted == nil, let label = t?.label, t?.role != nil, t?.fallbacks.isEmpty == true, t?.scope == nil {
                quoted = label
                t?.label = nil
            }
            guard let text = quoted, !text.isEmpty else { throw LineError("ocr_contains needs a quoted text") }
            condition = .ocrContains(t, text)
        case "visual_match":
            var t = try target(&tokens, required: false)
            var quoted = string(&tokens)
            if quoted == nil, let label = t?.label, t?.role != nil, t?.fallbacks.isEmpty == true, t?.scope == nil {
                quoted = label
                t?.label = nil
            }
            guard let path = quoted, !path.isEmpty else { throw LineError("visual_match needs a quoted reference image path") }
            var minScore = 0.80
            if case .word(let w)? = tokens.first, w.lowercased().hasPrefix("min=") {
                tokens.removeFirst()
                let rawMin = String(w.dropFirst(4))
                guard let m = Double(rawMin), m.isFinite, m > 0, m <= 1.0 else {
                    throw LineError("visual_match min= needs a finite number in (0, 1], got '\(rawMin)'")
                }
                minScore = m
            }
            condition = .visualMatch(t, path, minScore)
        case "check":
            let question = text(&tokens)
            condition = question.flatMap { q in
                placeholderChecks.contains(q.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters)) ? nil : .check(q)
            }
        case "none", "nothing":
            condition = nil
        default:
            throw LineError("unknown expectation '\(w0)'")
        }
        if let extra = tokens.first { throw LineError("unexpected \(extra) after the arguments of \(w0.lowercased())") }
        return condition
    }

    // MARK: Tokens

    static func string(_ tokens: inout [Token]) -> String? {
        guard case .string(let s) = tokens.first else { return nil }
        tokens.removeFirst()
        return s
    }

    static func word(_ tokens: inout [Token]) -> String? {
        guard case .word(let s) = tokens.first else { return nil }
        tokens.removeFirst()
        return s
    }

    /// A quoted string, or the words written without quotes up to the end of the arguments.
    static func text(_ tokens: inout [Token]) -> String? {
        if let s = string(&tokens) { return s }
        var words: [String] = []
        while let w = word(&tokens) { words.append(w) }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }

    static func number(_ tokens: inout [Token]) -> Double? {
        guard case .word(let s) = tokens.first, let d = Double(s), d.isFinite else { return nil }
        tokens.removeFirst()
        return d
    }

    static func target(_ tokens: inout [Token], required: Bool) throws -> Target? {
        guard var primary = try singleTarget(&tokens, required: required, allowScope: true, allowWindow: true) else { return nil }
        var fallbacks: [Target] = []
        while case .pipe? = tokens.first {
            tokens.removeFirst()
            guard let alt = try singleTarget(&tokens, required: true, allowScope: true, allowWindow: true) else {
                throw LineError("missing target after '|'")
            }
            fallbacks.append(alt)
            if fallbacks.count >= maxFallbackAlternatives {
                throw LineError("at most \(maxFallbackAlternatives) fallback targets may be joined with '|'")
            }
        }
        primary.fallbacks = fallbacks
        return primary
    }

    static func singleTarget(_ tokens: inout [Token], required: Bool, allowScope: Bool, allowWindow: Bool) throws -> Target? {
        guard let t = tokens.first else {
            if required { throw LineError("missing target") }
            return nil
        }
        var result: Target?
        switch t {
        case .target(let parsed):
            tokens.removeFirst()
            result = parsed
        case .word(let w) where w.lowercased() == "canvas":
            tokens.removeFirst()
            result = Target(canvasTarget: .frame)
        case .word(let w) where w.lowercased().hasPrefix("canvas@("):
            var text = w
            var used = 1
            while !text.hasSuffix(")"), used < tokens.count, case .word(let more) = tokens[used] { text += more; used += 1 }
            guard let at = text.range(of: "@("), let rel = relativePoint(String(text[at.lowerBound...].dropFirst())) else {
                throw LineError("bad relative point in \(w)")
            }
            tokens.removeFirst(used)
            result = Target(relative: rel, canvasTarget: .frame)
        case .word(let w) where w.range(of: #"^[rR]\d+@seed$"#, options: .regularExpression) != nil:
            tokens.removeFirst()
            let rid = String(w.prefix(while: { $0 != "@" })).lowercased()
            result = Target(canvasTarget: .region(id: rid, useSeed: true))
        case .word(let w) where w.range(of: #"^[rR]\d+$"#, options: .regularExpression) != nil:
            tokens.removeFirst()
            result = Target(canvasTarget: .region(id: w.lowercased(), useSeed: false))
        case .word(let w) where w.range(of: #"^[rR]\d+@\("#, options: .regularExpression) != nil:
            var text = w
            var used = 1
            while !text.hasSuffix(")"), used < tokens.count, case .word(let more) = tokens[used] { text += more; used += 1 }
            guard let at = text.range(of: "@("), let rel = relativePoint(String(text[at.lowerBound...].dropFirst())) else {
                throw LineError("bad relative point in \(w)")
            }
            tokens.removeFirst(used)
            let rid = String(text[..<at.lowerBound]).lowercased()
            result = Target(relative: rel, canvasTarget: .region(id: rid, useSeed: false))
        case .word(let w) where w.range(of: #"^[ewm]\d+$"#, options: .regularExpression) != nil:
            // An element ref, window ref, or visual mark ref (`m1`).
            tokens.removeFirst()
            result = Target(ref: w)
        case .word(let w) where w.range(of: #"^[ewm]\d+@\("#, options: .regularExpression) != nil:
            // `e42@(0.3,0.4)`: a point inside element, window or mark ref; `(0.3, 0.4)` may be split at the space.
            var text = w
            var used = 1
            while !text.hasSuffix(")"), used < tokens.count, case .word(let more) = tokens[used] { text += more; used += 1 }
            guard let at = text.range(of: "@("), let rel = relativePoint(String(text[at.lowerBound...].dropFirst())) else {
                throw LineError("bad relative point in \(w)")
            }
            tokens.removeFirst(used)
            result = Target(ref: String(text[..<at.lowerBound]), relative: rel)
        case .word(var w) where w.hasPrefix("(") || w.lowercased().hasPrefix("point("):
            // `(10,20)`, `point(10,20)` and `(10, 20)` are the same point.
            var used = 1
            while !w.hasSuffix(")"), used < tokens.count, case .word(let more) = tokens[used] { w += more; used += 1 }
            let inner = w.drop { $0 != "(" }.dropFirst().dropLast()
            let nums = inner.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if w.hasSuffix(")"), nums.count == 2 {
                let point = ScreenPoint(x: nums[0], y: nums[1])
                if let issue = pointIssue(point) { throw LineError(issue) }
                tokens.removeFirst(used)
                result = Target(point: point)
            }
        default:
            break
        }
        guard var base = result else {
            if required { throw LineError("expected a target, got \(t)") }
            return nil
        }
        func consumeWindow() {
            guard allowWindow, base.ref == nil, base.point == nil, base.window == nil else { return }
            if case .word(let w)? = tokens.first, w.lowercased() == "in", tokens.count >= 2, case .string(let win) = tokens[1] {
                tokens.removeFirst(2)
                base.window = win
            }
        }
        consumeWindow()
        if allowScope, base.point == nil {
            if case .bracket(let inner, let rel)? = tokens.first {
                tokens.removeFirst()
                base.scope = try parseCellScope(inner)
                if let rel {
                    guard base.relative == nil else { throw LineError("relative point is written twice") }
                    base.relative = rel
                }
            } else if case .word(let w)? = tokens.first {
                let lower = w.lowercased()
                if lower == "inside" {
                    tokens.removeFirst()
                    guard let anchor = try singleTarget(&tokens, required: true, allowScope: false, allowWindow: false) else {
                        throw LineError("inside needs a container target")
                    }
                    base.scope = .inside(anchor)
                } else if let rel = SpatialRelation(rawValue: lower) {
                    tokens.removeFirst()
                    guard let anchor = try singleTarget(&tokens, required: true, allowScope: false, allowWindow: false) else {
                        throw LineError("\(lower) needs an anchor target")
                    }
                    base.scope = .spatial(rel, anchor)
                } else if w.hasPrefix("#"), w.count >= 2, let ord = Int(w.dropFirst()) {
                    guard ord != 0 else { throw LineError("ordinal '#0' is invalid: use #1, #2, … or #-1 from the end") }
                    tokens.removeFirst()
                    base.scope = .ordinal(ord)
                }
            }
        }
        consumeWindow()
        return base
    }

    /// Parses `[B2]` or `[row="Total", col="Q3"]` into `.cell(row:col:)`.
    static func parseCellScope(_ raw: String) throws -> TargetScope {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw LineError("empty cell selector '[]'") }
        // Spreadsheet shorthand like `[B2]` or `[AA12]`.
        if !trimmed.contains("="), !trimmed.contains(",") {
            let letters = String(trimmed.prefix { $0.isASCII && $0.isLetter })
            let digits = String(trimmed.dropFirst(letters.count))
            if !letters.isEmpty, !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), (Int(digits) ?? 0) >= 1 {
                return .cell(row: digits, col: letters.uppercased())
            }
            throw LineError("bad cell selector '[\(trimmed)]': use [B2] or [row=\"...\", col=\"...\"]")
        }
        var row: String?
        var col: String?
        for part in splitAllOutsideQuotes(trimmed, separator: ",") {
            let item = part.trimmingCharacters(in: .whitespaces)
            guard let (lhs, rhs) = splitOutsideQuotes(item, separator: "=") else {
                throw LineError("bad cell selector '[\(trimmed)]': expected row=\"...\" or col=\"...\"")
            }
            let key = lhs.trimmingCharacters(in: .whitespaces).lowercased()
            let valRaw = rhs.trimmingCharacters(in: .whitespaces)
            let value: String
            if valRaw.hasPrefix("\"") {
                var tok = Tokenizer(valRaw)
                value = tok.quoted()
            } else {
                value = valRaw
            }
            guard !value.isEmpty else { throw LineError("cell selector '\(key)' cannot be empty") }
            switch key {
            case "row":
                guard row == nil else { throw LineError("cell selector specifies 'row' twice") }
                row = value
            case "col", "column":
                guard col == nil else { throw LineError("cell selector specifies 'col' twice") }
                col = value
            default:
                throw LineError("unknown cell selector key '\(key)': use row or col")
            }
        }
        guard row != nil || col != nil else { throw LineError("cell selector needs row and/or col") }
        return .cell(row: row, col: col)
    }

    /// `(0.3,0.4)` with both fractions within 0…1.
    static func relativePoint(_ s: String) -> ScreenPoint? {
        guard s.hasPrefix("("), s.hasSuffix(")") else { return nil }
        let nums = s.dropFirst().dropLast().split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard nums.count == 2, (0...1).contains(nums[0]), (0...1).contains(nums[1]) else { return nil }
        return ScreenPoint(x: nums[0], y: nums[1])
    }

    /// Splits at the first separator outside double quotes.
    static func splitOutsideQuotes(_ s: String, separator: String) -> (String, String)? {
        let parts = splitAllOutsideQuotes(s, separator: separator)
        guard parts.count >= 2 else { return nil }
        return (parts[0], parts.dropFirst().joined(separator: separator))
    }

    /// Splits a condition string on `separator` only outside double quotes and at parenthesis depth 0,
    /// rejecting unbalanced parentheses outside quotes.
    static func splitConditionOutsideQuotesAndParens(_ s: String, separator: String) throws -> [String] {
        let (chars, quoted) = quoting(s)
        let mark = Array(separator)
        var parts: [String] = []
        var current = ""
        var depth = 0
        var i = 0
        while i < chars.count {
            if !quoted[i] {
                if chars[i] == "(" {
                    depth += 1
                    current.append(chars[i])
                    i += 1
                    continue
                }
                if chars[i] == ")" {
                    depth -= 1
                    if depth < 0 { throw LineError("unexpected ')' in condition '\(s)'") }
                    current.append(chars[i])
                    i += 1
                    continue
                }
                if depth == 0, chars[i...].starts(with: mark) {
                    parts.append(current.trimmingCharacters(in: .whitespaces))
                    current = ""
                    i += mark.count
                    continue
                }
            }
            current.append(chars[i])
            i += 1
        }
        if depth != 0 { throw LineError("unclosed '(' in condition '\(s)'") }
        parts.append(current.trimmingCharacters(in: .whitespaces))
        return parts
    }

    static func splitAllOutsideQuotes(_ s: String, separator: String) -> [String] {
        let (chars, quoted) = quoting(s)
        let mark = Array(separator)
        var parts: [String] = []
        var current = ""
        var i = 0
        while i < chars.count {
            if !quoted[i], chars[i...].starts(with: mark) {
                parts.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
                i += mark.count
                continue
            }
            current.append(chars[i])
            i += 1
        }
        parts.append(current.trimmingCharacters(in: .whitespaces))
        return parts
    }

    /// The characters of a line and, for each, whether it lies in a quoted string (its quotes included) as the
    /// tokenizer reads the line: the quote that closes a label written without its opening quote opens nothing.
    static func quoting(_ s: String) -> (chars: [Character], quoted: [Bool]) {
        var tokenizer = Tokenizer(s)
        var quoted = [Bool](repeating: false, count: tokenizer.chars.count)
        if (try? tokenizer.tokens()) != nil {
            for span in tokenizer.quotedSpans { for i in span { quoted[i] = true } }
            return (tokenizer.chars, quoted)
        }
        // A line the tokenizer gives up on is rejected when its parts are read; until then every quote opens or closes.
        var inside = false
        var escaped = false
        for (i, c) in tokenizer.chars.enumerated() {
            let before = inside
            if escaped { escaped = false } else if inside, c == "\\" { escaped = true } else if c == "\"" { inside.toggle() }
            quoted[i] = before || inside
        }
        return (tokenizer.chars, quoted)
    }

    /// What a backslash writes: a quote, a line break, a tab, a backslash. Any other backslash is itself.
    static let escapes: [Character: Character] = ["\"": "\"", "n": "\n", "t": "\t", "\\": "\\"]

    static func unescaped(_ s: String) -> String {
        guard s.contains("\\") else { return s }
        let chars = Array(s)
        var out = ""
        var i = 0
        while i < chars.count {
            if chars[i] == "\\", i + 1 < chars.count, let escaped = escapes[chars[i + 1]] {
                out.append(escaped)
                i += 2
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    enum Token: CustomStringConvertible {
        case word(String)
        case string(String)
        case target(Target)
        case pipe
        case bracket(String, ScreenPoint?)

        var description: String {
            switch self {
            case .word(let w): return w
            case .string(let s): return "\"\(s)\""
            case .target(let t): return t.description
            case .pipe: return "|"
            case .bracket(let inner, let rel):
                return "[\(inner)]" + (rel.map { "@(\(PlanDSL.number($0.x)),\(PlanDSL.number($0.y)))" } ?? "")
            }
        }
    }

    struct Tokenizer {
        let chars: [Character]
        var i = 0
        /// The line ended inside a quoted string.
        var unterminated = false
        /// Where the quoted strings read so far lie, their quotes included.
        var quotedSpans: [Range<Int>] = []
        /// A string opened right after a backslash: an escaped quote, which belongs inside a string, was read outside one.
        var strayEscape = false
        /// Whether the quote at a position closes a label written without its opening quote. Kept across the trial
        /// readings that decide it, so each position is decided once.
        let repairs = Repairs()

        final class Repairs {
            var closes: [Int: Bool] = [:]
        }

        init(_ s: String) { chars = Array(s) }

        mutating func tokens() throws -> [Token] {
            var out: [Token] = []
            while true {
                while i < chars.count, chars[i].isWhitespace { i += 1 }
                guard i < chars.count else { break }
                let c = chars[i]
                if c == "\"" {
                    out.append(.string(quoted()))
                } else if c == "|" {
                    i += 1
                    out.append(.pipe)
                } else if c == "[", canAttachBracket(to: out.last), hasClosingBracket(from: i) {
                    out.append(try bracketToken())
                } else if c == "@" {
                    i += 1
                    if prefix("mark\"") {
                        out.append(.target(try visualTarget()))
                    } else {
                        out.append(.target(try roleTarget()))
                    }
                } else if prefix("text\"") || prefix("mark\"") {
                    out.append(.target(try visualTarget()))
                } else {
                    var w = ""
                    while i < chars.count, !chars[i].isWhitespace, chars[i] != "\"", chars[i] != "|" {
                        if chars[i] == "[", w.range(of: #"^[ewm]\d+$"#, options: .regularExpression) != nil, hasClosingBracket(from: i) {
                            break
                        }
                        w.append(chars[i])
                        i += 1
                    }
                    if i < chars.count, chars[i] == "\"", w.hasSuffix("\\") { strayEscape = true }
                    out.append(.word(w))
                }
            }
            return out
        }

        private func canAttachBracket(to previous: Token?) -> Bool {
            switch previous {
            case .target?: return true
            case .word(let w)?: return w.range(of: #"^[ewm]\d+$"#, options: .regularExpression) != nil
            default: return false
            }
        }

        private func hasClosingBracket(from start: Int) -> Bool {
            var j = start + 1
            var inQuote = false
            var escaped = false
            while j < chars.count {
                let ch = chars[j]
                if inQuote {
                    if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { inQuote = false }
                } else {
                    if ch == "\"" { inQuote = true } else if ch == "]" { return true }
                }
                j += 1
            }
            return false
        }

        private mutating func bracketToken() throws -> Token {
            precondition(chars[i] == "[")
            i += 1
            var inner = ""
            while i < chars.count, chars[i] != "]" {
                if chars[i] == "\"" {
                    let start = i
                    _ = quoted()
                    inner += String(chars[start..<i])
                } else {
                    inner.append(chars[i])
                    i += 1
                }
            }
            guard i < chars.count, chars[i] == "]" else { throw LineError("unterminated '[' in target cell selector") }
            i += 1
            let rel = try relativePoint()
            return .bracket(inner, rel)
        }

        func prefix(_ p: String) -> Bool {
            let pc = Array(p)
            guard i + pc.count <= chars.count else { return false }
            return Array(chars[i..<(i + pc.count)]).map { Character($0.lowercased()) } == pc
        }

        /// Reads a quoted string; an unterminated quote ends at the end of the line.
        mutating func quoted() -> String {
            precondition(chars[i] == "\"")
            let start = i
            defer { quotedSpans.append(start..<i) }
            i += 1
            var s = ""
            while i < chars.count {
                if chars[i] == "\\", i + 1 < chars.count, let escaped = PlanDSL.escapes[chars[i + 1]] {
                    s.append(escaped)
                    i += 2
                    continue
                }
                if chars[i] == "\"" { i += 1; return s }
                s.append(chars[i])
                i += 1
            }
            unterminated = true
            return s
        }

        /// `text"…"` or `mark"…"`, with an optional point inside what it finds.
        mutating func visualTarget() throws -> Target {
            let mark = chars[i].lowercased() == "m"
            i += 4
            let q = quoted()
            var target = mark ? Target(mark: q) : Target(text: q)
            target.relative = try relativePoint()
            return target
        }

        /// `@(0.3,0.4)` right after a target: a point inside it. A point outside 0…1 is an error, never the centre.
        mutating func relativePoint() throws -> ScreenPoint? {
            guard i + 1 < chars.count, chars[i] == "@", chars[i + 1] == "(" else { return nil }
            var rel = ""
            i += 1
            while i < chars.count, chars[i] != ")" { rel.append(chars[i]); i += 1 }
            if i < chars.count { rel.append(")"); i += 1 }
            guard let point = PlanDSL.relativePoint(rel) else { throw LineError("bad relative point @\(rel): two fractions from 0 to 1") }
            return point
        }

        var atRelativePoint: Bool { i + 1 < chars.count && chars[i] == "@" && chars[i + 1] == "(" }

        /// `@Role"label"#identifier`, `@"label"`, `@Role` — repairing a missing quote after a known role.
        mutating func roleTarget() throws -> Target {
            var raw = ""
            while i < chars.count, !chars[i].isWhitespace, chars[i] != "\"", chars[i] != "#", !atRelativePoint {
                if chars[i] == "[", hasClosingBracket(from: i) { break }
                if chars[i] == "|", raw.isEmpty
                    || PlanDSL.knownRoles.contains(where: { $0.lowercased() == raw.lowercased() })
                    || ObservationRenderer.axRolesByShort[raw.lowercased()] != nil
                    || (i + 1 < chars.count && chars[i + 1] == "@") { break }
                raw.append(chars[i])
                i += 1
            }
            var target = Target()
            var subrole: String?
            if let slash = raw.firstIndex(of: "/"), raw.first != "/" {
                subrole = String(raw[raw.index(after: slash)...])
                raw = String(raw[..<slash])
            }
            let quote = i < chars.count && chars[i] == "\""
            if !raw.isEmpty {
                // An exact role wins ("AXTable" is no "AXTab" with a glued label "le"); otherwise short role alias, then longest known prefix.
                if let exact = PlanDSL.knownRoles.first(where: { $0.lowercased() == raw.lowercased() }) {
                    target.role = exact
                } else if let mapped = ObservationRenderer.axRolesByShort[raw.lowercased()] {
                    target.role = mapped
                } else if let known = PlanDSL.knownRoles.filter({ raw.lowercased().hasPrefix($0.lowercased()) }).max(by: { $0.count < $1.count }),
                          gluesLabel(String(raw.dropFirst(known.count)), quote: quote) {
                    target.role = known
                    target.label = String(raw.dropFirst(known.count))
                    // The quote that closes the label whose opening quote is missing.
                    if quote { i += 1 }
                } else {
                    target.role = raw
                }
            }
            // A properly quoted label is taken as written (it may end in an escaped quote).
            if target.label == nil, i < chars.count, chars[i] == "\"" { target.label = quoted() }
            if let subrole, !subrole.isEmpty, let role = target.role { target.role = role + "/" + subrole }
            try suffix(of: &target)
            return target
        }

        /// What may follow a role and label: `#identifier`, then `@(0.3,0.4)`, a point inside the element.
        mutating func suffix(of target: inout Target) throws {
            if i < chars.count, chars[i] == "#" {
                i += 1
                var id = ""
                while i < chars.count, !chars[i].isWhitespace, chars[i] != "\"", chars[i] != "|", !atRelativePoint {
                    if chars[i] == "[", hasClosingBracket(from: i) { break }
                    id.append(chars[i])
                    i += 1
                }
                target.identifier = id
            }
            target.relative = try relativePoint()
        }

        /// Whether what follows a known role inside one word is a label written without its opening quote
        /// (`@AXPopUpButtonFormat|Typ"`) rather than the rest of a longer role name (`@AXOutlineRow"Documents"`,
        /// `@AXRulerMarker`): a quote right after it closes instead of opening, or it holds what no role name does.
        func gluesLabel(_ rest: String, quote: Bool) -> Bool {
            guard quote else { return !rest.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } }
            let after = i + 1
            guard after >= chars.count || chars[after].isWhitespace || chars[after] == "#" || chars[after] == "@" else { return false }
            if let known = repairs.closes[i] { return known }
            // A proper label may itself start with a space, "#" or "@" (`@AXOutlineRow"#general"`). Read as a closing
            // quote, this one must leave the rest of the line readable: a string left open, or an escaped quote
            // that ends up outside every string, says it opened the label.
            var trial = self
            trial.i = after
            trial.strayEscape = false
            var closes = true
            var scratch = Target()
            if (try? trial.suffix(of: &scratch)) != nil, (try? trial.tokens()) != nil { closes = !trial.unterminated && !trial.strayEscape }
            repairs.closes[i] = closes
            return closes
        }
    }

    // MARK: Serialization

    public static func format(_ p: Program) -> String { serialize(p) }

    public static func format(_ s: Step) -> String { serialize(s) }

    public static func serialize(_ condition: Condition) -> String {
        switch condition {
        case .all(let cs):
            return cs.map { sub in
                if case .any = sub { return "(\(serialize(sub)))" }
                return serialize(sub)
            }.joined(separator: " and ")
        case .any(let cs):
            return cs.map { serialize($0) }.joined(separator: " or ")
        case .not(let inner):
            switch inner {
            case .all, .any, .not:
                return "!(\(serialize(inner)))"
            default:
                return "!\(serialize(inner))"
            }
        default:
            return condition.description
        }
    }

    public static func serialize(_ p: Program) -> String {
        var lines: [String] = []
        if let t = p.template { lines.append("template: \(t)") }
        for (k, v) in p.params.sorted(by: { $0.key < $1.key }) { lines.append("param \(k) = \(quote(v))") }
        for s in p.steps { lines.append(serialize(s)) }
        for h in p.handlers {
            lines.append("on \(serialize(h.when)) : " + h.steps.map { String(serialize($0).drop(while: { $0 != " " }).dropFirst()) }.joined(separator: " ; "))
        }
        if let d = p.doneWhen { lines.append("done: \(serialize(d))") }
        if let n = p.next { lines.append("next: \(n)") }
        return lines.joined(separator: "\n")
    }

    /// A number as the parser reads it back: whole numbers without a fraction, others exactly.
    static func number(_ d: Double) -> String {
        d.rounded() == d && abs(d) < 1e15 ? String(Int(d)) : "\(d)"
    }

    static func quote(_ s: String) -> String {
        let escaped = s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\t", with: "\\t")
        return "\"" + escaped + "\""
    }

    /// A step as the plan language writes it, without its number and expectation and with a long text cut short: what
    /// a result or a replanning prompt says about it. Path data or a pasted table is not repeated in full.
    public static func brief(_ s: Step, limit: Int = 120) -> String {
        var short = s
        short.expect = nil
        short.timeoutMs = nil
        if let text = s.text, text.count > limit { short.text = text.prefix(limit) + "… (\(text.count) characters)" }
        return String(serialize(short).drop(while: { $0 != " " }).dropFirst())
    }

    public static func serialize(_ s: Step) -> String {
        var parts = ["\(s.id)", s.action.rawValue]
        var takesModifiers = false
        switch s.action {
        case .menu:
            // One item whose title holds " > " is written behind a divider, or it would read back as a path.
            func formatMenu(_ items: [String]) -> String {
                quote((items.count == 1 && items[0].contains(" > ") ? "› " : "") + items.joined(separator: " › "))
            }
            let primary = formatMenu(s.menu ?? [])
            if let fallbacks = s.menuFallbacks, !fallbacks.isEmpty {
                parts.append(([primary] + fallbacks.map(formatMenu)).joined(separator: " | "))
            } else {
                parts.append(primary)
            }
        case .key, .keydown, .keyup: parts.append(s.text ?? "")
        case .type, .set, .select, .paste:
            if let t = s.target { parts.append(t.description) }
            parts.append(quote(s.text ?? ""))
        case .draw:
            if let t = s.target { parts.append(t.description) }
            let rawText = s.text ?? ""
            parts.append(StrokeBank.isStrokeToken(rawText) ? rawText : quote(rawText))
            for (key, value) in (s.options ?? [:]).sorted(by: { $0.key < $1.key }) {
                let plain = !value.isEmpty && !value.contains { $0.isWhitespace || $0 == "\"" || $0 == "\\" }
                parts.append(key + "=" + (plain ? value : quote(value)))
            }
            takesModifiers = true
        case .drag:
            if let t = s.target { parts.append(t.description) }
            if let t = s.to { parts.append(t.description) }
            takesModifiers = true
        case .scroll:
            if let t = s.target { parts.append(t.description) }
            parts.append(number(s.amount ?? 3))
            if let x = s.amountX { parts.append(number(x)) }
            takesModifiers = true
        case .wait: parts.append(number(s.amount ?? 300))
        case .launch, .escalate, .call, .openFile: parts.append(quote(s.text ?? ""))
        case .activate: break
        case .click, .dclick, .rclick:
            if let t = s.target { parts.append(t.description) }
            takesModifiers = true
        case .press, .focus:
            if let t = s.target { parts.append(t.description) }
        case .hover:
            if let t = s.target { parts.append(t.description) }
            if let ms = s.amount { parts.append(number(ms)) }
        case .scrollTo:
            if let t = s.target { parts.append(t.description) }
            if let c = s.to { parts.append("in " + c.description) }
        case .app:
            parts.append(quote(s.text ?? ""))
        case .read:
            if s.options?["kind"] == "color" { parts.append("color") }
            if let t = s.target { parts.append(t.description) }
            parts.append("-> {\(s.text ?? "")}")
        case .frame:
            parts.append("canvas =")
            if let t = s.target {
                if let rect = s.options?["rect"] {
                    parts.append("\(t.description)@(\(rect))")
                } else {
                    parts.append(t.description)
                }
            } else if let rect = s.options?["rect"] {
                parts.append("(\(rect))")
            }
        case .conditional:
            if let g = s.guardCondition { parts.append("\(serialize(g)) :") }
            if let body = s.branchSteps, !body.isEmpty {
                parts.append(body.map { String(serialize($0).drop(while: { $0 != " " }).dropFirst()) }.joined(separator: " ; "))
            }
        }
        if takesModifiers, let held = s.modifiers, !held.isEmpty {
            parts.append("with " + held.compactMap { modifierSpelling[$0] }.joined(separator: "+"))
        }
        var line = parts.joined(separator: " ")
        if let e = s.expect { line += " -> \(serialize(e))" }
        if let t = s.timeoutMs { line += " within \(t)ms" }
        return line
    }

    // MARK: PlanDSL 3.0 Compile-Time Expansion

    static func isDirectiveLine(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces).lowercased()
        if t.hasPrefix("export ") {
            let afterExport = t.dropFirst(7).trimmingCharacters(in: .whitespaces)
            if afterExport.hasPrefix("def ") { return true }
        }
        return t.hasPrefix("repeat ") || t.hasPrefix("foreach ") || t.hasPrefix("def ")
            || t.hasPrefix("use ") || t == "end" || t.hasPrefix("end ") || t.hasPrefix("end#")
    }

    static func containsExpansionDirective(_ lines: [String]) -> Bool {
        for raw in lines {
            let line = withoutComment(raw.trimmingCharacters(in: .whitespaces))
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") { continue }
            let stripped = stripLeadingStepNumber(line)
            if isDirectiveLine(stripped) { return true }
        }
        return false
    }

    private static func stripLeadingStepNumber(_ line: String) -> String {
        let t = line.trimmingCharacters(in: .whitespaces)
        let parts = t.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard parts.count == 2,
              Int(parts[0].trimmingCharacters(in: CharacterSet(charactersIn: ".):"))) != nil else { return t }
        return String(parts[1]).trimmingCharacters(in: .whitespaces)
    }

    private static func isDeclarationLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        return lower.hasPrefix("template:") || lower.hasPrefix("param ")
            || lower.hasPrefix("done:") || lower.hasPrefix("next:") || lower.hasPrefix("on ")
    }

    private static func collectReadVars(_ lines: [String]) -> Set<String> {
        let re = try! NSRegularExpression(pattern: #"(?:^|\s|;\s*)read\s+.+?->\s*\{([A-Za-z_][A-Za-z0-9_]*)\}"#, options: [.caseInsensitive])
        var vars = Set<String>()
        for raw in lines {
            let ns = raw as NSString
            for m in re.matches(in: raw, range: NSRange(location: 0, length: ns.length)) {
                vars.insert(ns.substring(with: m.range(at: 1)))
            }
        }
        return vars
    }

    private static func checkNotTainted(_ raw: String, tainted: Set<String>, context: String) throws {
        guard !tainted.isEmpty else { return }
        let ns = raw as NSString
        for m in Program.placeholder.matches(in: raw, range: NSRange(location: 0, length: ns.length)) {
            let inside = ns.substring(with: m.range(at: 1))
            if inside.hasPrefix("=") {
                let expr = String(inside.dropFirst())
                for v in tainted {
                    let pat = "(?<![A-Za-z0-9_])" + NSRegularExpression.escapedPattern(for: v) + "(?![A-Za-z0-9_])"
                    if expr.range(of: pat, options: .regularExpression) != nil {
                        throw ParseError(issues: ["tainted variable '{\(v)}' from read cannot be used in \(context)"])
                    }
                }
            } else {
                let base = inside.hasSuffix(":number") ? String(inside.dropLast(7))
                    : inside.hasSuffix(":name") ? String(inside.dropLast(5)) : inside
                if tainted.contains(base) {
                    throw ParseError(issues: ["tainted variable '{\(base)}' from read cannot be used in \(context)"])
                }
            }
        }
    }

    private static func splitInlineBody(_ bodyRaw: String) -> [String] {
        let trimmed = bodyRaw.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased().hasPrefix("if ") { return [trimmed] }
        return splitAllOutsideQuotes(trimmed, separator: " ; ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private enum ExpansionNode {
        case line(String)
        case repeatBlock(header: String, body: [ExpansionNode])
        case foreachBlock(header: String, body: [ExpansionNode])
        case useCall(String)
    }

    private struct MacroDef {
        var name: String
        var params: [String]
        var body: [ExpansionNode]
        var isExported: Bool = false
        var rawBodyLines: [String] = []
    }

    private static func inferMacroParamTypes(_ params: [String]) -> [String: String] {
        var types: [String: String] = [:]
        for p in params {
            let low = p.lowercased()
            if low.contains("hex") || low.contains("color") || low.contains("colour") {
                types[p] = "hex"
            } else if low.contains("path") || low.contains("file") || low.contains("dir") {
                types[p] = "path"
            } else if low == "n" || low == "x" || low == "y" || low == "w" || low == "h"
                || low.contains("px") || low.contains("size") || low.contains("count")
                || low.contains("width") || low.contains("height") || low.contains("num") {
                types[p] = "number"
            } else {
                types[p] = "string"
            }
        }
        return types
    }

    private static let identRegex = try! NSRegularExpression(pattern: #"^[A-Za-z_][A-Za-z0-9_]*$"#)

    private static func isValidIdent(_ s: String) -> Bool {
        let ns = s as NSString
        return identRegex.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) != nil
    }

    /// Deterministically expands `repeat`, `foreach`, and `[export] def`/`use` into flat numbered steps before admission & `SafetyGate`.
    static func expandStatements(_ rawLines: [String], inputs: [String: String]) throws -> (lines: [String], sealedData: [String: String], exportedMacros: [ExportedMacro]) {
        let taintedVars = collectReadVars(rawLines)
        // Pre-scan all top-level param declarations and merge caller inputs (inputs win).
        var baseBindings: [String: String] = [:]
        var cleanedLines: [String] = []
        for raw in rawLines {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("//") { continue }
            let line = withoutComment(trimmed)
            if line.isEmpty { continue }
            let lower = line.lowercased()
            if lower.hasPrefix("param ") {
                let body = line.dropFirst(6)
                if let eq = body.firstIndex(of: "=") {
                    let name = body[..<eq].trimmingCharacters(in: .whitespaces)
                    var value = body[body.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                    if value.hasPrefix("\"") {
                        var t = Tokenizer(value)
                        value = t.quoted()
                    } else {
                        value = unescaped(value)
                    }
                    baseBindings[name] = value
                }
            }
            cleanedLines.append(line)
        }
        for (k, v) in inputs { baseBindings[k] = v }

        // Parse block structure and collect macro definitions.
        var macros: [String: MacroDef] = [:]
        var macroOrder: [String] = []

        func parseNodes(_ lines: [String], from start: Int, stopAtEnd: Bool, allowDef: Bool) throws -> ([ExpansionNode], Int) {
            var nodes: [ExpansionNode] = []
            var idx = start
            while idx < lines.count {
                let raw = lines[idx]
                let stripped = isDeclarationLine(raw) ? raw : stripLeadingStepNumber(raw)
                let lower = stripped.lowercased()
                if lower == "end" || lower.hasPrefix("end ") {
                    guard stopAtEnd else { throw ParseError(issues: ["unexpected 'end' without matching repeat/foreach/def"]) }
                    return (nodes, idx + 1)
                }
                func splitHeader(_ rest: String) -> (String, String)? {
                    splitOutsideQuotes(rest, separator: " : ") ?? splitOutsideQuotes(rest, separator: ": ")
                }
                func stripTrailingColon(_ s: String) -> String {
                    let t = s.trimmingCharacters(in: .whitespaces)
                    return t.hasSuffix(":") ? String(t.dropLast()).trimmingCharacters(in: .whitespaces) : t
                }
                let defHead: (isExported: Bool, rest: String)? = {
                    if lower.hasPrefix("def ") {
                        return (false, String(stripped.dropFirst(4)).trimmingCharacters(in: .whitespaces))
                    }
                    if lower.hasPrefix("export ") {
                        let afterExport = stripped.dropFirst(7).trimmingCharacters(in: .whitespaces)
                        if afterExport.lowercased().hasPrefix("def ") {
                            return (true, String(afterExport.dropFirst(4)).trimmingCharacters(in: .whitespaces))
                        }
                    }
                    return nil
                }()
                if let defHead {
                    guard allowDef else { throw ParseError(issues: ["'def' macro must be declared at top level: \(stripped)"]) }
                    let rest = defHead.rest
                    if let (sig, bodyRaw) = splitHeader(rest) {
                        let (name, params) = try parseMacroSignature(sig)
                        guard macros[name] == nil else { throw ParseError(issues: ["macro '\(name)' is defined twice"]) }
                        let inlineLines = splitInlineBody(bodyRaw)
                        guard !inlineLines.isEmpty else { throw ParseError(issues: ["macro '\(name)' has an empty body"]) }
                        let (bodyNodes, _) = try parseNodes(inlineLines, from: 0, stopAtEnd: false, allowDef: false)
                        macros[name] = MacroDef(name: name, params: params, body: bodyNodes,
                                                isExported: defHead.isExported, rawBodyLines: inlineLines)
                        macroOrder.append(name)
                        idx += 1
                    } else {
                        let (name, params) = try parseMacroSignature(stripTrailingColon(rest))
                        guard macros[name] == nil else { throw ParseError(issues: ["macro '\(name)' is defined twice"]) }
                        let (bodyNodes, nextIdx) = try parseNodes(lines, from: idx + 1, stopAtEnd: true, allowDef: false)
                        guard !bodyNodes.isEmpty else { throw ParseError(issues: ["macro '\(name)' has an empty body"]) }
                        let rawBody = lines[(idx + 1)..<max(idx + 1, nextIdx - 1)].map { stripLeadingStepNumber($0) }
                        macros[name] = MacroDef(name: name, params: params, body: bodyNodes,
                                                isExported: defHead.isExported, rawBodyLines: rawBody)
                        macroOrder.append(name)
                        idx = nextIdx
                    }
                    continue
                }
                if lower.hasPrefix("repeat ") {
                    let rest = String(stripped.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                    if let (header, bodyRaw) = splitHeader(rest) {
                        let inlineLines = splitInlineBody(bodyRaw)
                        guard !inlineLines.isEmpty else { throw ParseError(issues: ["repeat has an empty body: \(stripped)"]) }
                        let (bodyNodes, _) = try parseNodes(inlineLines, from: 0, stopAtEnd: false, allowDef: false)
                        nodes.append(.repeatBlock(header: header.trimmingCharacters(in: .whitespaces), body: bodyNodes))
                        idx += 1
                    } else {
                        let (bodyNodes, nextIdx) = try parseNodes(lines, from: idx + 1, stopAtEnd: true, allowDef: false)
                        guard !bodyNodes.isEmpty else { throw ParseError(issues: ["repeat block has an empty body: \(stripped)"]) }
                        nodes.append(.repeatBlock(header: stripTrailingColon(rest), body: bodyNodes))
                        idx = nextIdx
                    }
                    continue
                }
                if lower.hasPrefix("foreach ") {
                    let rest = String(stripped.dropFirst(8)).trimmingCharacters(in: .whitespaces)
                    if let (header, bodyRaw) = splitHeader(rest) {
                        let inlineLines = splitInlineBody(bodyRaw)
                        guard !inlineLines.isEmpty else { throw ParseError(issues: ["foreach has an empty body: \(stripped)"]) }
                        let (bodyNodes, _) = try parseNodes(inlineLines, from: 0, stopAtEnd: false, allowDef: false)
                        nodes.append(.foreachBlock(header: header.trimmingCharacters(in: .whitespaces), body: bodyNodes))
                        idx += 1
                    } else {
                        let (bodyNodes, nextIdx) = try parseNodes(lines, from: idx + 1, stopAtEnd: true, allowDef: false)
                        guard !bodyNodes.isEmpty else { throw ParseError(issues: ["foreach block has an empty body: \(stripped)"]) }
                        nodes.append(.foreachBlock(header: stripTrailingColon(rest), body: bodyNodes))
                        idx = nextIdx
                    }
                    continue
                }
                if lower.hasPrefix("use ") {
                    nodes.append(.useCall(String(stripped.dropFirst(4)).trimmingCharacters(in: .whitespaces)))
                    idx += 1
                    continue
                }
                nodes.append(.line(stripped))
                idx += 1
            }
            if stopAtEnd { throw ParseError(issues: ["unclosed repeat/foreach/def block: missing 'end'"]) }
            return (nodes, idx)
        }

        let (topNodes, _) = try parseNodes(cleanedLines, from: 0, stopAtEnd: false, allowDef: true)

        var output: [String] = []
        var sealedData: [String: String] = [:]
        var stepCounter = 0

        func sealBraces(_ bindings: [String: String]) -> [String: String] {
            var safe: [String: String] = [:]
            safe.reserveCapacity(bindings.count)
            for (k, v) in bindings {
                if v.contains("{") || v.contains("}") {
                    let token = "__rcu_d\(sealedData.count)"
                    sealedData[token] = v
                    safe[k] = "{\(token)}"
                } else {
                    safe[k] = v
                }
            }
            return safe
        }

        func emitLine(_ raw: String, localBindings: [String: String]) throws {
            let line = localBindings.isEmpty ? raw : substituteInLine(raw, bindings: sealBraces(localBindings))
            if isDeclarationLine(line) {
                output.append(line)
                return
            }
            let stripped = stripLeadingStepNumber(line)
            if startsBareStep(stripped) {
                stepCounter += 1
                guard stepCounter <= maxExpandedSteps else {
                    throw ParseError(issues: ["program expands to more than \(maxExpandedSteps) steps (cap: \(maxExpandedSteps))"])
                }
                output.append("\(stepCounter) \(stripped)")
            } else {
                // Keep non-step lines (or unrecognized lines so normal parser reports clean errors if numbered).
                output.append(line)
            }
        }

        func expand(_ nodes: [ExpansionNode], localBindings: [String: String], activeMacros: Set<String>, depth: Int) throws {
            let combined = baseBindings.merging(localBindings) { _, loc in loc }
            for node in nodes {
                switch node {
                case .line(let raw):
                    try emitLine(raw, localBindings: localBindings)
                case .repeatBlock(let header, let body):
                    try checkNotTainted(header, tainted: taintedVars, context: "repeat")
                    let (varName, values) = try parseRepeatHeader(header, bindings: combined)
                    for v in values {
                        var nextLocal = localBindings
                        nextLocal[varName] = String(v)
                        try expand(body, localBindings: nextLocal, activeMacros: activeMacros, depth: depth)
                    }
                case .foreachBlock(let header, let body):
                    try checkNotTainted(header, tainted: taintedVars, context: "foreach")
                    let (cols, rows) = try parseForEachHeader(header, bindings: combined)
                    for (rowIdx, row) in rows.enumerated() {
                        var nextLocal = localBindings
                        nextLocal["_i"] = String(rowIdx + 1)
                        for (ci, val) in row.enumerated() { nextLocal["_\(ci)"] = val }
                        for (ci, col) in cols.enumerated() { nextLocal[col] = row[ci] }
                        try expand(body, localBindings: nextLocal, activeMacros: activeMacros, depth: depth)
                    }
                case .useCall(let callRaw):
                    let resolvedCall = localBindings.isEmpty ? callRaw : substituteInLine(callRaw, bindings: localBindings)
                    try checkNotTainted(resolvedCall, tainted: taintedVars, context: "macro call")
                    let (name, args) = try parseMacroCall(resolvedCall)
                    guard let def = macros[name] else {
                        throw ParseError(issues: ["unknown macro '\(name)' in 'use \(resolvedCall)'"])
                    }
                    guard !activeMacros.contains(name) else {
                        throw ParseError(issues: ["recursive macro '\(name)' is not allowed"])
                    }
                    guard depth < maxMacroDepth else {
                        throw ParseError(issues: ["macro nesting exceeds maximum depth \(maxMacroDepth) at '\(name)'"])
                    }
                    guard args.count == def.params.count else {
                        throw ParseError(issues: ["macro '\(name)' expects \(def.params.count) argument(s), got \(args.count)"])
                    }
                    var nextLocal = localBindings
                    for (p, a) in zip(def.params, args) { nextLocal[p] = a }
                    var nextActive = activeMacros
                    nextActive.insert(name)
                    try expand(def.body, localBindings: nextLocal, activeMacros: nextActive, depth: depth + 1)
                }
            }
        }

        try expand(topNodes, localBindings: [:], activeMacros: [], depth: 0)
        let exportedMacros: [ExportedMacro] = macroOrder.compactMap { name in
            guard let def = macros[name], def.isExported else { return nil }
            return ExportedMacro(
                name: def.name,
                params: def.params,
                paramTypes: inferMacroParamTypes(def.params),
                bodyLines: def.rawBodyLines
            )
        }
        return (output, sealedData, exportedMacros)
    }

    private static func parseMacroSignature(_ raw: String) throws -> (String, [String]) {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard let open = s.firstIndex(of: "(") else {
            guard isValidIdent(s) else { throw ParseError(issues: ["bad macro name '\(s)'"]) }
            return (s, [])
        }
        guard s.hasSuffix(")") else { throw ParseError(issues: ["macro '\(s)' is missing closing ')'"]) }
        let name = String(s[..<open]).trimmingCharacters(in: .whitespaces)
        guard isValidIdent(name) else { throw ParseError(issues: ["bad macro name '\(name)'"]) }
        let inside = String(s[s.index(after: open)..<s.index(before: s.endIndex)]).trimmingCharacters(in: .whitespaces)
        if inside.isEmpty { return (name, []) }
        let params = inside.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        var seen = Set<String>()
        for p in params {
            guard isValidIdent(p) else { throw ParseError(issues: ["bad macro parameter '\(p)' in '\(name)'"]) }
            guard seen.insert(p).inserted else { throw ParseError(issues: ["duplicate macro parameter '\(p)' in '\(name)'"]) }
        }
        return (name, params)
    }

    private static func parseMacroCall(_ raw: String) throws -> (String, [String]) {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard let open = s.firstIndex(of: "(") else {
            guard isValidIdent(s) else { throw ParseError(issues: ["bad macro call '\(s)'"]) }
            return (s, [])
        }
        guard s.hasSuffix(")") else { throw ParseError(issues: ["macro call '\(s)' is missing closing ')'"]) }
        let name = String(s[..<open]).trimmingCharacters(in: .whitespaces)
        guard isValidIdent(name) else { throw ParseError(issues: ["bad macro name '\(name)'"]) }
        let inside = String(s[s.index(after: open)..<s.index(before: s.endIndex)]).trimmingCharacters(in: .whitespaces)
        if inside.isEmpty { return (name, []) }
        let parts = splitAllOutsideQuotes(inside, separator: ",")
        let args = parts.map { part -> String in
            let t = part.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("\"") && t.hasSuffix("\"") && t.count >= 2 {
                var tok = Tokenizer(t)
                return tok.quoted()
            }
            return t
        }
        return (name, args)
    }

    private static func evalInt(_ raw: String, bindings: [String: String], label: String) throws -> Int {
        let sub = Program.substitute(raw.trimmingCharacters(in: .whitespaces), [:], data: bindings)
            .trimmingCharacters(in: .whitespaces)
        if let n = Int(sub) { return n }
        if let d = Double(sub), d.isFinite, d.rounded() == d, abs(d) < 1e9 { return Int(d) }
        throw ParseError(issues: ["\(label) must be an integer, got '\(raw)'"])
    }

    private static func parseRepeatHeader(_ raw: String, bindings: [String: String]) throws -> (String, [Int]) {
        var tokens = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { throw ParseError(issues: ["repeat needs a count or range (e.g. repeat 5 or repeat 1..10)"]) }
        var varName = "i"
        // Optional trailing `as {var}`
        if tokens.count >= 2 && tokens[tokens.count - 2].lowercased() == "as" {
            let vRaw = tokens.removeLast()
            tokens.removeLast()
            if vRaw.hasPrefix("{") && vRaw.hasSuffix("}") {
                varName = String(vRaw.dropFirst().dropLast())
            } else if !vRaw.contains("{") && !vRaw.contains("}") {
                varName = vRaw
            } else {
                throw ParseError(issues: ["repeat 'as' variable must be written as {var} or var, got '\(vRaw)'"])
            }
            guard isValidIdent(varName) else { throw ParseError(issues: ["bad repeat variable name '\(varName)'"]) }
        }
        // Optional `step S`
        var explicitStep: Int?
        if tokens.count >= 2 && tokens[tokens.count - 2].lowercased() == "step" {
            let sRaw = tokens.removeLast()
            tokens.removeLast()
            explicitStep = try evalInt(sRaw, bindings: bindings, label: "repeat step")
        }
        guard tokens.count == 1 else { throw ParseError(issues: ["bad repeat header '\(raw)'"]) }
        let spec = tokens[0]
        if let dots = spec.range(of: "..") {
            let a = try evalInt(String(spec[..<dots.lowerBound]), bindings: bindings, label: "repeat range start")
            let b = try evalInt(String(spec[dots.upperBound...]), bindings: bindings, label: "repeat range end")
            let step = explicitStep ?? (a <= b ? 1 : -1)
            guard step != 0 else { throw ParseError(issues: ["repeat step cannot be 0"]) }
            if (step > 0 && a > b) || (step < 0 && a < b) {
                throw ParseError(issues: ["repeat range \(a)..\(b) does not match step \(step)"])
            }
            var out: [Int] = []
            var cur = a
            while (step > 0 ? cur <= b : cur >= b) {
                out.append(cur)
                if out.count > maxRepeatCount {
                    throw ParseError(issues: ["repeat exceeds maximum count \(maxRepeatCount)"])
                }
                cur += step
            }
            return (varName, out)
        } else {
            guard explicitStep == nil else { throw ParseError(issues: ["repeat step requires a range A..B"]) }
            let n = try evalInt(spec, bindings: bindings, label: "repeat count")
            guard n >= 1 && n <= maxRepeatCount else {
                throw ParseError(issues: ["repeat count must be 1..\(maxRepeatCount), got \(n)"])
            }
            return (varName, Array(1...n))
        }
    }

    private static func parseForEachHeader(_ raw: String, bindings: [String: String]) throws -> ([String], [[String]]) {
        guard let inRange = raw.range(of: " in ", options: [.caseInsensitive]) else {
            throw ParseError(issues: ["foreach needs '{vars} in <source>', got '\(raw)'"])
        }
        let lhs = String(raw[..<inRange.lowerBound]).trimmingCharacters(in: .whitespaces)
        let rhs = String(raw[inRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        let rawCols: String
        if lhs.hasPrefix("{") && lhs.hasSuffix("}") {
            rawCols = String(lhs.dropFirst().dropLast())
        } else if !lhs.contains("{") && !lhs.contains("}") {
            rawCols = lhs
        } else {
            throw ParseError(issues: ["foreach variables must be {a, b} or a, b, got '\(lhs)'"])
        }
        let cols = rawCols.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard !cols.isEmpty else { throw ParseError(issues: ["foreach needs at least one variable"]) }
        var seen = Set<String>()
        for c in cols {
            guard isValidIdent(c) else { throw ParseError(issues: ["bad foreach variable '\(c)'"]) }
            guard seen.insert(c).inserted else { throw ParseError(issues: ["duplicate foreach variable '\(c)'"]) }
        }
        var rows: [[String]]
        if rhs.hasPrefix("{") && rhs.hasSuffix("}") {
            let key = String(rhs.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            guard let tableText = bindings[key] else {
                throw ParseError(issues: ["foreach source '{\(key)}' not found in inputs or params"])
            }
            rows = parseTabularData(tableText)
            if let first = rows.first,
               first.count >= cols.count,
               zip(first.prefix(cols.count), cols).allSatisfy({ $0.trimmingCharacters(in: .whitespaces).lowercased() == $1.lowercased() }) {
                rows.removeFirst()
            }
        } else if rhs.hasPrefix("[") && rhs.hasSuffix("]") {
            rows = try parseInlineList(String(rhs.dropFirst().dropLast()), colCount: cols.count)
        } else if rhs.hasPrefix("$ref") && rhs.lowercased().hasSuffix(":seeds") {
            guard let pts = StrokeBank.shared.seeds(for: rhs) else {
                throw ParseError(issues: ["seed bank token '\(rhs)' not found (call decompose_image first)"])
            }
            func fmtCoord(_ v: Double) -> String { String(format: "%.3f", v) }
            switch cols.count {
            case 1:
                rows = pts.map { ["canvas@(\(fmtCoord($0.x)),\(fmtCoord($0.y)))"] }
            case 2:
                rows = pts.map { [fmtCoord($0.x), fmtCoord($0.y)] }
            default:
                throw ParseError(issues: ["foreach over seed bank token '\(rhs)' takes 1 ({seed}) or 2 ({x, y}) variables, got \(cols.count)"])
            }
        } else {
            throw ParseError(issues: ["foreach source must be {input_name}, inline [...], or $refN:layer_k:seeds, got '\(rhs)'"])
        }
        guard rows.count <= maxForEachRows else {
            throw ParseError(issues: ["foreach exceeds maximum row count \(maxForEachRows) (got \(rows.count))"])
        }
        for (i, row) in rows.enumerated() where row.count < cols.count {
            throw ParseError(issues: ["foreach row \(i + 1) has \(row.count) column(s), expected at least \(cols.count)"])
        }
        return (cols, rows)
    }

    private static func parseTabularData(_ raw: String) -> [[String]] {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if normalized.contains("\t") {
            return normalized.split(separator: "\n", omittingEmptySubsequences: true).map { line in
                line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            }
        }
        // RFC-4180 CSV parser (handles quoted commas and "" escapes).
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuote = false
        let chars = Array(normalized)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if inQuote {
                if ch == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" { field.append("\""); i += 2; continue }
                    inQuote = false
                } else {
                    field.append(ch)
                }
            } else {
                if ch == "\"" && field.isEmpty {
                    inQuote = true
                } else if ch == "," {
                    row.append(field.trimmingCharacters(in: .whitespaces))
                    field = ""
                } else if ch == "\n" {
                    row.append(field.trimmingCharacters(in: .whitespaces))
                    if !(row.count == 1 && row[0].isEmpty) { rows.append(row) }
                    row = []
                    field = ""
                } else {
                    field.append(ch)
                }
            }
            i += 1
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(field.trimmingCharacters(in: .whitespaces))
            if !(row.count == 1 && row[0].isEmpty) { rows.append(row) }
        }
        return rows
    }

    private static func parseInlineList(_ inside: String, colCount: Int) throws -> [[String]] {
        let trimmed = inside.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        // Split top-level items by comma outside quotes and parentheses.
        var items: [String] = []
        var cur = ""
        var inQuote = false
        var parenDepth = 0
        let chars = Array(trimmed)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if inQuote {
                cur.append(ch)
                if ch == "\\" && i + 1 < chars.count { cur.append(chars[i + 1]); i += 2; continue }
                if ch == "\"" { inQuote = false }
            } else {
                if ch == "\"" { inQuote = true; cur.append(ch) }
                else if ch == "(" { parenDepth += 1; cur.append(ch) }
                else if ch == ")" { parenDepth = max(0, parenDepth - 1); cur.append(ch) }
                else if ch == "," && parenDepth == 0 {
                    items.append(cur.trimmingCharacters(in: .whitespaces))
                    cur = ""
                } else {
                    cur.append(ch)
                }
            }
            i += 1
        }
        if !cur.trimmingCharacters(in: .whitespaces).isEmpty { items.append(cur.trimmingCharacters(in: .whitespaces)) }
        func decodeAtom(_ s: String) -> String {
            let t = s.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("\"") && t.hasSuffix("\"") && t.count >= 2 {
                var tok = Tokenizer(t)
                return tok.quoted()
            }
            return t
        }
        var rows: [[String]] = []
        for item in items {
            if item.hasPrefix("(") && item.hasSuffix(")") {
                let inner = String(item.dropFirst().dropLast())
                let cols = splitAllOutsideQuotes(inner, separator: ",").map(decodeAtom)
                rows.append(cols)
            } else {
                guard colCount == 1 else {
                    throw ParseError(issues: ["foreach with \(colCount) variables needs tuple items like [(a, b), ...], got '\(item)'"])
                }
                rows.append([decodeAtom(item)])
            }
        }
        return rows
    }

    private static func escapeForQuotedDSL(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
    }

    /// Quote-aware single-pass substitution for compile-time expansion (`repeat`/`foreach`/`def`):
    /// inside `"..."` substituted values are DSL-escaped; values containing `{` or `}` are sealed and never re-expanded;
    /// numeric bindings also substitute into `{=expr}` arithmetic expressions.
    private static func substituteInLine(_ line: String, bindings: [String: String]) -> String {
        guard !bindings.isEmpty, line.contains("{") else { return line }
        let numbers = bindings.filter { $0.value.range(of: #"^-?\d+(\.\d+)?$"#, options: .regularExpression) != nil }
        let chars = Array(line)
        var out = ""
        var inQuote = false
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if inQuote && ch == "\\" && i + 1 < chars.count {
                out.append(ch); out.append(chars[i + 1]); i += 2; continue
            }
            if ch == "\"" {
                inQuote.toggle(); out.append(ch); i += 1; continue
            }
            if ch == "{" {
                // Find matching closing brace (supports nested braces in `{={i}+1}`).
                var depth = 1
                var j = i + 1
                while j < chars.count && depth > 0 {
                    if chars[j] == "{" { depth += 1 }
                    else if chars[j] == "}" { depth -= 1 }
                    if depth > 0 { j += 1 }
                }
                if depth == 0 {
                    let inside = String(chars[(i + 1)..<j])
                    if inside.hasPrefix("=") {
                        // Evaluate arithmetic expression using known numeric bindings; leave unresolved expressions intact.
                        var expr = String(inside.dropFirst())
                        // Replace any `{name}` inside `{=...}` if bound.
                        let ns = expr as NSString
                        var replaced = ""
                        var at = 0
                        for m in Program.placeholder.matches(in: expr, range: NSRange(location: 0, length: ns.length)) {
                            let k = ns.substring(with: m.range(at: 1))
                            guard let val = numbers[k] else { continue }
                            replaced += ns.substring(with: NSRange(location: at, length: m.range.location - at)) + val
                            at = m.range.location + m.range.length
                        }
                        expr = replaced + ns.substring(from: at)
                        for (k, v) in numbers {
                            expr = expr.replacingOccurrences(of: "\\b" + NSRegularExpression.escapedPattern(for: k) + "\\b", with: v, options: .regularExpression)
                        }
                        let evaluated = Arithmetic.substitute("{=\(expr)}")
                        out += inQuote ? escapeForQuotedDSL(evaluated) : evaluated
                        i = j + 1
                        continue
                    } else {
                        let key = bindings[inside] != nil ? inside : (inside.hasSuffix(":name") ? String(inside.dropLast(5)) : inside)
                        if var val = bindings[key] {
                            if key != inside { val = (val as NSString).lastPathComponent }
                            out += inQuote ? escapeForQuotedDSL(val) : val
                            i = j + 1
                            continue
                        }
                    }
                }
            }
            out.append(ch)
            i += 1
        }
        return out
    }
}
