import Foundation

/// The compact line format Mercury writes (≈ 8× fewer tokens than JSON):
///
///     template: Rename the current layer to {name}
///     param name = Sky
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

    // MARK: Parsing

    public static func parse(_ text: String) throws -> Program {
        var program = Program(steps: [])
        var issues: [String] = []
        var cleaned = text
        if cleaned.contains("```") {
            cleaned = cleaned.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }.joined(separator: "\n")
        }
        for rawLine in joinQuotedLineBreaks(cleaned.components(separatedBy: .newlines)) {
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
                }
                program.params[name] = value
            } else if lower.hasPrefix("done:") {
                // A completion check that does not parse would leave the plan without one: the whole plan is rejected.
                do { program.doneWhen = try parseCondition(String(line.dropFirst(5))) } catch { issues.append("bad completion check '\(line)': \(error)") }
            } else if lower.hasPrefix("next:") {
                let rest = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if rest.isEmpty { issues.append("next: needs the work that remains") } else { program.next = rest }
            } else if lower.hasPrefix("on ") {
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
                do { program.steps.append(try parseStep(line)) } catch { issues.append("line '\(line)': \(error)") }
            }
            // Any other line is prose around the program (it carries no steps, guards or checks) and is skipped.
        }
        // A program with nothing left to do but its completion check (the answer is on screen) has no steps.
        if program.steps.isEmpty && program.doneWhen == nil { issues.append("no steps") }
        // `{=…}` is worked out by the executor and allows only arithmetic: anything else (a method call, splitting a path)
        // could never be checked, so the plan is rejected instead of running with a check that cannot hold.
        for expr in invalidExpressions(program) { issues.append("{=\(expr)} is not arithmetic: use only numbers, + - * / and parentheses") }
        if !issues.isEmpty { throw ParseError(issues: issues) }
        return program
    }

    /// The `{=…}` expressions left over once parameters are filled in and arithmetic is worked out.
    static func invalidExpressions(_ p: Program) -> [String] {
        var executed = p.resolved
        executed.params = [:]
        executed.template = nil
        let text = serialize(executed)
        guard text.contains("{=") else { return [] }
        var out: [String] = []
        var rest = Substring(text)
        while let open = rest.range(of: "{="), let close = rest[open.upperBound...].firstIndex(of: "}") {
            out.append(String(rest[open.upperBound..<close]))
            rest = rest[rest.index(after: close)...]
        }
        return out
    }

    struct LineError: Error, CustomStringConvertible {
        var description: String
        init(_ d: String) { description = d }
    }

    static func parseStep(_ line: String) throws -> Step {
        var body = line
        var expect: Condition?
        var timeout: Int?
        if let (lhs, rhs) = splitOutsideQuotes(line, separator: "->") {
            body = lhs
            var cond = rhs
            if let (c, t) = splitOutsideQuotes(cond, separator: " within "), let ms = Int(t.trimmingCharacters(in: CharacterSet.whitespaces).replacingOccurrences(of: "ms", with: "")) {
                cond = c
                timeout = ms
            }
            expect = try parseCondition(cond)
        }
        var tokenizer = Tokenizer(body)
        var tokens = tokenizer.tokens()
        guard tokens.count >= 2, case .word(let idText) = tokens.removeFirst(), let id = Int(idText) else { throw LineError("missing step number") }
        guard case .word(let actWord) = tokens.removeFirst() else { throw LineError("missing action") }
        guard let action = StepAction(rawValue: actWord.lowercased()) ?? alias(actWord.lowercased()) else {
            throw LineError("unknown action '\(actWord)'")
        }
        var step = Step(id: id, action: action, expect: expect, timeoutMs: timeout)
        switch action {
        case .press, .click, .dclick, .rclick, .focus, .hover:
            step.target = try target(&tokens, required: true)
        case .type, .set, .select:
            step.target = try target(&tokens, required: false)
            if let s = string(&tokens) {
                step.text = s
            } else if let label = step.target?.label {
                // `type @AXTextArea"text"`: the text glued to a role reads as a label; it is the text.
                step.text = label
                step.target?.label = nil
                if step.target?.role == nil && step.target?.identifier == nil { step.target = nil }
            } else {
                throw LineError("\(action.rawValue) needs a quoted text")
            }
        case .key:
            guard let combo = tokens.first.flatMap({ t -> String? in
                if case .word(let w) = t { return w }
                if case .string(let s) = t { return s }
                return nil
            }) else { throw LineError("key needs a combo") }
            tokens.removeFirst()
            guard KeyCombo(parsing: combo) != nil else { throw LineError("bad key combo '\(combo)'") }
            step.text = combo
        case .menu:
            guard let s = string(&tokens) else { throw LineError("menu needs a quoted path") }
            step.menu = s.components(separatedBy: CharacterSet(charactersIn: "›>")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            // The observation lists commands with their shortcut ("Neu … (cmd+n)"); a planner copies it into the path.
            if let last = step.menu?.last, let r = last.range(of: #"\s*\((cmd|command|ctrl|control|alt|opt|option|shift|fn|⌘|⌃|⌥|⇧)\b[^)]*\)?\s*$"#,
                                                               options: [.regularExpression, .caseInsensitive]), r.lowerBound > last.startIndex {
                step.menu![step.menu!.count - 1] = String(last[..<r.lowerBound])
            }
        case .drag:
            step.target = try target(&tokens, required: true)
            step.to = try target(&tokens, required: true)
        case .scroll:
            step.target = try target(&tokens, required: false)
            step.amount = number(&tokens) ?? 3
        case .wait:
            step.amount = number(&tokens) ?? 300
        case .launch:
            step.text = string(&tokens) ?? word(&tokens)
        case .activate:
            break
        case .escalate:
            step.text = string(&tokens) ?? "needs a decision"
        case .call:
            guard let s = string(&tokens) else { throw LineError("call needs the quoted procedure") }
            step.text = s
        }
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
        case "open": return .launch
        case "procedure", "run_procedure", "skill": return .call
        default: return nil
        }
    }

    /// A line break inside a quoted string (the model sometimes writes one instead of \n) continues the string, unless
    /// the next line starts a new statement (then the quote is simply unterminated and ends at the end of its line).
    static func joinQuotedLineBreaks(_ lines: [String]) -> [String] {
        func opensQuote(_ line: String) -> Bool {
            var open = false
            var escaped = false
            for c in line {
                if escaped { escaped = false; continue }
                if c == "\\" { escaped = true; continue }
                if c == "\"" { open.toggle() }
            }
            return open
        }
        let statement = try! NSRegularExpression(pattern: #"^\s*(\d+\s|on\s|done:|next:|template:|param\s)"#, options: [.caseInsensitive])
        var out: [String] = []
        for line in lines {
            if let last = out.last, opensQuote(last),
               statement.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) == nil {
                out[out.count - 1] = last + "\\n" + line
            } else {
                out.append(line)
            }
        }
        return out
    }

    public static func parseCondition(_ raw: String) throws -> Condition? {
        let parts = splitAllOutsideQuotes(raw, separator: " and ")
        let conds = try parts.compactMap { try parseSingleCondition($0) }
        if conds.isEmpty { return nil }
        return conds.count == 1 ? conds[0] : .all(conds)
    }

    static func parseSingleCondition(_ raw: String) throws -> Condition? {
        var tokenizer = Tokenizer(raw)
        var tokens = tokenizer.tokens()
        guard case .word(let w0) = tokens.first else { return nil }
        tokens.removeFirst()
        switch w0.lowercased() {
        case "window":
            return .windowAppears(string(&tokens) ?? word(&tokens) ?? ".*")
        case "gone":
            if case .word(let w) = tokens.first, w.lowercased() == "window" {
                tokens.removeFirst()
                return .windowGone(string(&tokens) ?? ".*")
            }
            return .gone(try target(&tokens, required: true)!)
        case "exists":
            // `exists window "X"` reads as the window check, like `gone window "X"`.
            if case .word(let w) = tokens.first, w.lowercased() == "window" {
                tokens.removeFirst()
                return .windowAppears(string(&tokens) ?? ".*")
            }
            return .exists(try target(&tokens, required: true)!)
        case "value":
            var t = try target(&tokens, required: true)!
            var wanted = string(&tokens)
            // `value @AXTextArea"text"`: the text glued to a role is the value.
            if wanted == nil, let label = t.label, t.role != nil { wanted = label; t.label = nil }
            return .valueEquals(t, wanted ?? "")
        case "focused": return .focused(try target(&tokens, required: true)!)
        case "changed": return .regionChanged(try target(&tokens, required: false))
        case "file":
            let path = string(&tokens) ?? word(&tokens) ?? ""
            if case .word(let w) = tokens.first, w.lowercased() == "contains" {
                tokens.removeFirst()
                guard let text = string(&tokens) else { throw LineError("file … contains needs a quoted text") }
                return .fileContains(path, text)
            }
            return .fileExists(path)
        case "style", "styled", "format":
            var t = try target(&tokens, required: false)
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
            return .styled(t, text, traits)
        case "front", "frontmost": return .frontmost(string(&tokens) ?? word(&tokens) ?? "")
        case "color", "colour":
            var t = try target(&tokens, required: true)!
            var glued: String?
            if tokens.isEmpty, let label = t.label, t.role != nil, ColourSample.parse(label) != nil || label.hasPrefix("{") { glued = label; t.label = nil }
            guard let hex = glued ?? string(&tokens) ?? word(&tokens), ColourSample.parse(hex) != nil || hex.contains("{") else {
                throw LineError("color needs \"#RRGGBB\"")
            }
            return .colorIs(t, hex)
        case "check":
            guard let q = string(&tokens), !placeholderChecks.contains(q.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters)) else { return nil }
            return .check(q)
        case "none", "nothing": return nil
        default:
            throw LineError("unknown expectation '\(w0)'")
        }
    }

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

    static func number(_ tokens: inout [Token]) -> Double? {
        guard case .word(let s) = tokens.first, let d = Double(s) else { return nil }
        tokens.removeFirst()
        return d
    }

    static func target(_ tokens: inout [Token], required: Bool) throws -> Target? {
        guard let t = tokens.first else {
            if required { throw LineError("missing target") }
            return nil
        }
        switch t {
        case .target(var target):
            tokens.removeFirst()
            // `@AXButton"OK" in "Dialog"`: the window the element must be in.
            if case .word(let w)? = tokens.first, w.lowercased() == "in", tokens.count >= 2, case .string(let win) = tokens[1] {
                tokens.removeFirst(2)
                target.window = win
            }
            return target
        case .word(let w) where w.range(of: #"^e\d+$"#, options: .regularExpression) != nil:
            tokens.removeFirst()
            return Target(ref: w)
        case .word(let w) where w.range(of: #"^[ew]\d+@\("#, options: .regularExpression) != nil:
            // `e42@(0.3,0.4)`: a point inside element (or window) e42; `(0.3, 0.4)` may be split at the space.
            var text = w
            var used = 1
            while !text.hasSuffix(")"), used < tokens.count, case .word(let more) = tokens[used] { text += more; used += 1 }
            guard let at = text.range(of: "@("), let rel = relativePoint(String(text[at.lowerBound...].dropFirst())) else {
                throw LineError("bad relative point in \(w)")
            }
            tokens.removeFirst(used)
            return Target(ref: String(text[..<at.lowerBound]), relative: rel)
        case .word(var w) where w.hasPrefix("(") || w.lowercased().hasPrefix("point("):
            // `(10,20)`, `point(10,20)` and `(10, 20)` are the same point.
            var used = 1
            while !w.hasSuffix(")"), used < tokens.count, case .word(let more) = tokens[used] { w += more; used += 1 }
            let inner = w.drop { $0 != "(" }.dropFirst().dropLast()
            let nums = inner.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if w.hasSuffix(")"), nums.count == 2 {
                tokens.removeFirst(used)
                return Target(point: ScreenPoint(x: nums[0], y: nums[1]))
            }
        default:
            break
        }
        if required { throw LineError("expected a target, got \(t)") }
        return nil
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

    static func splitAllOutsideQuotes(_ s: String, separator: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            // An escaped quote inside a string does not end it.
            if escaped {
                escaped = false
            } else if inQuotes, c == "\\" {
                escaped = true
            } else if c == "\"" {
                inQuotes.toggle()
            }
            if !inQuotes, s[i...].hasPrefix(separator) {
                parts.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
                i = s.index(i, offsetBy: separator.count)
                continue
            }
            current.append(c)
            i = s.index(after: i)
        }
        parts.append(current.trimmingCharacters(in: .whitespaces))
        return parts
    }

    enum Token: CustomStringConvertible {
        case word(String)
        case string(String)
        case target(Target)

        var description: String {
            switch self {
            case .word(let w): return w
            case .string(let s): return "\"\(s)\""
            case .target(let t): return t.description
            }
        }
    }

    struct Tokenizer {
        let chars: [Character]
        var i = 0

        init(_ s: String) { chars = Array(s) }

        mutating func tokens() -> [Token] {
            var out: [Token] = []
            while true {
                while i < chars.count, chars[i].isWhitespace { i += 1 }
                guard i < chars.count else { break }
                let c = chars[i]
                if c == "\"" {
                    out.append(.string(quoted()))
                } else if c == "@" {
                    i += 1
                    if prefix("mark\"") {
                        i += 4
                        out.append(.target(Target(mark: quoted())))
                    } else {
                        out.append(.target(roleTarget()))
                    }
                } else if prefix("text\"") {
                    i += 4
                    out.append(.target(Target(text: quoted())))
                } else if prefix("mark\"") {
                    i += 4
                    out.append(.target(Target(mark: quoted())))
                } else {
                    var w = ""
                    while i < chars.count, !chars[i].isWhitespace, chars[i] != "\"" { w.append(chars[i]); i += 1 }
                    if i < chars.count, chars[i] == "\"", ["text", "mark"].contains(w.lowercased()) {
                        let q = quoted()
                        out.append(.target(w.lowercased() == "text" ? Target(text: q) : Target(mark: q)))
                    } else {
                        out.append(.word(w))
                    }
                }
            }
            return out
        }

        func prefix(_ p: String) -> Bool {
            let pc = Array(p)
            guard i + pc.count <= chars.count else { return false }
            return Array(chars[i..<(i + pc.count)]).map { Character($0.lowercased()) } == pc
        }

        /// Reads a quoted string; an unterminated quote ends at the end of the line.
        mutating func quoted() -> String {
            precondition(chars[i] == "\"")
            i += 1
            var s = ""
            while i < chars.count {
                if chars[i] == "\\", i + 1 < chars.count, let escaped = ["\"": "\"", "n": "\n", "t": "\t", "\\": "\\"][chars[i + 1]] {
                    s.append(escaped)
                    i += 2
                    continue
                }
                if chars[i] == "\"" { i += 1; return s }
                s.append(chars[i])
                i += 1
            }
            return s
        }

        /// `@Role"label"#identifier`, `@"label"`, `@Role` — repairing a missing quote after a known role.
        mutating func roleTarget() -> Target {
            var raw = ""
            while i < chars.count, !chars[i].isWhitespace, chars[i] != "\"", chars[i] != "#" { raw.append(chars[i]); i += 1 }
            var target = Target()
            var labelPrefix: String?
            var subrole: String?
            if let slash = raw.firstIndex(of: "/"), raw.first != "/" {
                subrole = String(raw[raw.index(after: slash)...])
                raw = String(raw[..<slash])
            }
            if !raw.isEmpty {
                // An exact role wins ("AXTable" is no "AXTab" with a glued label "le"); otherwise the longest role it starts with.
                if let exact = PlanDSL.knownRoles.first(where: { $0.lowercased() == raw.lowercased() }) {
                    target.role = exact
                } else if let known = PlanDSL.knownRoles.filter({ raw.lowercased().hasPrefix($0.lowercased()) }).max(by: { $0.count < $1.count }) {
                    target.role = known
                    labelPrefix = String(raw.dropFirst(known.count))
                } else {
                    target.role = raw
                }
            }
            if i < chars.count, chars[i] == "\"", let lp = labelPrefix {
                // Role and label glued together: this quote closes the label whose opening quote is missing.
                i += 1
                target.label = lp.hasSuffix("\"") && lp.count > 1 ? String(lp.dropLast()) : lp
            } else if i < chars.count, chars[i] == "\"" {
                // A properly quoted label is taken as written (it may end in an escaped quote).
                target.label = quoted()
            } else if let lp = labelPrefix {
                var rest = lp
                while i < chars.count, !chars[i].isWhitespace { rest.append(chars[i]); i += 1 }
                target.label = rest.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
            if let subrole, !subrole.isEmpty, let role = target.role { target.role = role + "/" + subrole }
            if i < chars.count, chars[i] == "#" {
                i += 1
                var id = ""
                while i < chars.count, !chars[i].isWhitespace, !(chars[i] == "@" && i + 1 < chars.count && chars[i + 1] == "(") { id.append(chars[i]); i += 1 }
                target.identifier = id
            }
            // `@AXImage"Canvas"@(0.3,0.4)`: a point inside the element.
            if i + 1 < chars.count, chars[i] == "@", chars[i + 1] == "(" {
                var rel = ""
                i += 1
                while i < chars.count, chars[i] != ")" { rel.append(chars[i]); i += 1 }
                if i < chars.count { rel.append(")"); i += 1 }
                target.relative = PlanDSL.relativePoint(rel)
            }
            return target
        }
    }

    // MARK: Serialization

    public static func serialize(_ p: Program) -> String {
        var lines: [String] = []
        if let t = p.template { lines.append("template: \(t)") }
        for (k, v) in p.params.sorted(by: { $0.key < $1.key }) { lines.append("param \(k) = \(quote(v))") }
        for s in p.steps { lines.append(serialize(s)) }
        for h in p.handlers {
            lines.append("on \(h.when) : " + h.steps.map { String(serialize($0).drop(while: { $0 != " " }).dropFirst()) }.joined(separator: " ; "))
        }
        if let d = p.doneWhen { lines.append("done: \(d)") }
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

    public static func serialize(_ s: Step) -> String {
        var parts = ["\(s.id)", s.action.rawValue]
        switch s.action {
        case .menu: parts.append(quote((s.menu ?? []).joined(separator: " › ")))
        case .key: parts.append(s.text ?? "")
        case .type, .set, .select:
            if let t = s.target { parts.append(t.description) }
            parts.append(quote(s.text ?? ""))
        case .drag:
            if let t = s.target { parts.append(t.description) }
            if let t = s.to { parts.append(t.description) }
        case .scroll:
            if let t = s.target { parts.append(t.description) }
            parts.append(number(s.amount ?? 3))
        case .wait: parts.append(number(s.amount ?? 300))
        case .launch, .escalate, .call: parts.append(quote(s.text ?? ""))
        case .activate: break
        default:
            if let t = s.target { parts.append(t.description) }
        }
        var line = parts.joined(separator: " ")
        if let e = s.expect { line += " -> \(e)" }
        if let t = s.timeoutMs { line += " within \(t)ms" }
        return line
    }
}
