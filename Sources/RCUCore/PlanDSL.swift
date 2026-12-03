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
        // `{=…}` is worked out by the executor and allows only arithmetic: anything else (a method call, splitting a path)
        // could never be checked, so the plan is rejected instead of running with a check that cannot hold.
        for expr in invalidExpressions(program) {
            issues.append("{=\(expr)} is not arithmetic: use only numbers (no thousands separators), + - * / and parentheses")
        }
        // Path data, draw settings and keys are read when the plan is admitted, not when its step runs.
        issues += stepIssues(program.resolved)
        if !issues.isEmpty { throw ParseError(issues: issues) }
        return program
    }

    /// What is wrong with the steps of a program whose placeholders are filled in (`Program.resolved`): path data and
    /// draw settings, keys, and what is done under held keys. What a named input fills in later (a `{name}` still
    /// standing) is skipped: once the inputs are filled in, the same check reads it.
    public static func stepIssues(_ executed: Program) -> [String] {
        var issues: [String] = []
        for step in executed.steps + executed.handlers.flatMap(\.steps) {
            switch step.action {
            case .draw: if let issue = drawIssue(step) { issues.append("step \(step.id): draw: \(issue)") }
            case .key, .keydown, .keyup: if let issue = keyIssue(step) { issues.append("step \(step.id): \(issue)") }
            default: break
            }
            if let issue = boundIssue(step) { issues.append("step \(step.id): \(issue)") }
        }
        return issues + holdIssues(executed)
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
        for step in p.steps {
            switch step.action {
            case .keydown, .keyup:
                guard let text = step.text else { continue }
                // A key an input names later is not known yet: it may be a modifier.
                let combo = keyCombo(text, holding: true)?.combo
                let keys = combo.map { $0.modifiers.compactMap { modifierSpelling[$0] } + [$0.key] } ?? [text]
                held.removeAll { keys.contains($0.key) }
                if step.action == .keydown { held += keys.map { ($0, step.id) } }
                holdsModifier = holdsModifier || held.contains { isModifier($0.key) }
            case _ where keyboard(step):
                guard let hold = held.first(where: { isModifier($0.key) }) else { continue }
                var advice = "release it first (keyup \(hold.key))"
                if step.action == .key, let own = step.text.flatMap({ keyCombo($0) }),
                   let whole = keyCombo((held.map(\.key).filter(isModifier) + [own.text]).joined(separator: "+")) {
                    advice = "write the shortcut as one step (key \(whole.text))"
                }
                issues.append("step \(step.id): \(step.action.rawValue) runs while \(hold.key) is held (keydown in step \(hold.step)): \(advice)")
            default:
                break
            }
        }
        for hold in held { issues.append("\(hold.key) is still held when the program ends (keydown in step \(hold.step)): add keyup \(hold.key)") }
        if holdsModifier, let step = p.handlers.flatMap(\.steps).first(where: keyboard) {
            issues.append("a handler's \(step.action.rawValue) step could run while a modifier is held: handlers of a program that holds one take no key, type, paste, set, menu or call step")
        }
        return issues
    }

    /// What is wrong with a draw step's path data or settings, as far as they are written out.
    static func drawIssue(_ step: Step) -> String? {
        do {
            _ = try StrokeGeometry.options((step.options ?? [:]).filter { !$0.value.contains("{") })
            if let data = step.text, !data.contains("{") { try StrokeGeometry.validate(data) }
            return nil
        } catch {
            return "\(error)"
        }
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
        // "1." and "1)" number a step as "1" does.
        guard tokens.count >= 2, case .word(let idText) = tokens.removeFirst(),
              let id = Int(idText.trimmingCharacters(in: CharacterSet(charactersIn: ".):"))) else { throw LineError("missing step number") }
        guard case .word(let actWord) = tokens.removeFirst() else { throw LineError("missing action") }
        guard let action = StepAction(rawValue: actWord.lowercased()) ?? alias(actWord.lowercased()) else {
            throw LineError("unknown action '\(actWord)'")
        }
        var step = Step(id: id, action: action, expect: expect, timeoutMs: timeout)
        switch action {
        case .press, .focus, .hover:
            step.target = try target(&tokens, required: true)
        case .click, .dclick, .rclick:
            step.target = try target(&tokens, required: true)
            step.modifiers = try modifiers(&tokens)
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
            guard let s = string(&tokens) else { throw LineError("menu needs a quoted path") }
            step.menu = menuPath(s)
            // The observation lists commands with their shortcut ("Neu … (cmd+n)"); a planner copies it into the path.
            if let last = step.menu?.last, let r = last.range(of: #"\s*\((cmd|command|ctrl|control|alt|opt|option|shift|fn|⌘|⌃|⌥|⇧)\b[^)]*\)?\s*$"#,
                                                               options: [.regularExpression, .caseInsensitive]), r.lowerBound > last.startIndex {
                step.menu![step.menu!.count - 1] = String(last[..<r.lowerBound])
            }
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
        case .wait:
            step.amount = try milliseconds(&tokens, of: "wait") ?? 300
        case .launch:
            step.text = text(&tokens)
        case .activate:
            break
        case .escalate:
            step.text = text(&tokens) ?? "needs a decision"
        case .call:
            guard let s = string(&tokens) else { throw LineError("call needs the quoted procedure") }
            step.text = s
        case .draw:
            step.target = try target(&tokens, required: true)
            guard let s = string(&tokens) else { throw LineError("draw needs quoted path data") }
            step.text = s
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
        case "open": return .launch
        case "procedure", "run_procedure", "skill": return .call
        case "stroke", "sketch": return .draw
        case "key_down", "hold": return .keydown
        case "key_up", "release": return .keyup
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

    /// The largest scroll a step may ask for, in lines either way: the executor converts it to a whole number of pixels.
    static let maxScrollAmount = 1000.0

    /// The largest screen coordinate a point may name either way: a drag moves through every few points between its ends.
    static let maxCoordinate = 100_000.0

    static func scrollIssue(_ amount: Double) -> String? {
        guard !amount.isFinite || abs(amount) > maxScrollAmount else { return nil }
        let limit = Int(maxScrollAmount)
        return "scroll takes an amount from -\(limit) to \(limit) lines, not \(number(amount)): scroll several times or use a smaller amount"
    }

    static func pointIssue(_ p: ScreenPoint) -> String? {
        guard !p.x.isFinite || !p.y.isFinite || abs(p.x) > maxCoordinate || abs(p.y) > maxCoordinate else { return nil }
        let limit = Int(maxCoordinate)
        return "a point takes two finite screen coordinates from -\(limit) to \(limit), not (\(number(p.x)),\(number(p.y))): write the point as the observation shows it, such as (640,400)"
    }

    /// What is wrong with the amounts and points of a step, wherever it comes from (a stored procedure is not parsed).
    static func boundIssue(_ step: Step) -> String? {
        if step.action == .scroll, let issue = [step.amount, step.amountX].compactMap({ $0 }).lazy.compactMap(scrollIssue).first { return issue }
        return [step.target?.point, step.to?.point].compactMap { $0 }.lazy.compactMap(pointIssue).first.map { "\(step.action.rawValue): \($0)" }
    }

    /// A time in milliseconds: `500`, `500ms`, `500 ms`, `2s` or `2 s`. Nil when no number comes next. A time that
    /// is no number from 0 to `maxWaitMs` is an error: the executor counts it in whole nanoseconds.
    static func milliseconds(_ tokens: inout [Token], of what: String) throws -> Double? {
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
        guard ms >= 0, ms <= maxWaitMs else { throw LineError("\(what) takes a time from 0 to \(Int(maxWaitMs)) ms, not \(w)") }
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

    static let statement = try! NSRegularExpression(pattern: #"^\s*(\d+\s|on\s|done:|next:|template:|param\s)"#, options: [.caseInsensitive])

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

    public static func parseCondition(_ raw: String) throws -> Condition? {
        let parts = splitAllOutsideQuotes(raw, separator: " and ")
        let conds = try parts.compactMap { try parseSingleCondition($0) }
        if conds.isEmpty { return nil }
        return conds.count == 1 ? conds[0] : .all(conds)
    }

    static func parseSingleCondition(_ raw: String) throws -> Condition? {
        var tokenizer = Tokenizer(raw)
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
            if tokens.isEmpty, let label = t.label, t.role != nil, ColourSample.parse(label) != nil || label.hasPrefix("{") { glued = label; t.label = nil }
            guard let hex = glued ?? string(&tokens) ?? word(&tokens), ColourSample.parse(hex) != nil || hex.contains("{") else {
                throw LineError("color needs \"#RRGGBB\"")
            }
            condition = .colorIs(t, hex)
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
        case .word(let w) where w.range(of: #"^[ew]\d+$"#, options: .regularExpression) != nil:
            // An element ref, or a window ref: the window itself.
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
                let point = ScreenPoint(x: nums[0], y: nums[1])
                if let issue = pointIssue(point) { throw LineError(issue) }
                tokens.removeFirst(used)
                return Target(point: point)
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
                    while i < chars.count, !chars[i].isWhitespace, chars[i] != "\"" { w.append(chars[i]); i += 1 }
                    if i < chars.count, chars[i] == "\"", w.hasSuffix("\\") { strayEscape = true }
                    out.append(.word(w))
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
            while i < chars.count, !chars[i].isWhitespace, chars[i] != "\"", chars[i] != "#", !atRelativePoint { raw.append(chars[i]); i += 1 }
            var target = Target()
            var subrole: String?
            if let slash = raw.firstIndex(of: "/"), raw.first != "/" {
                subrole = String(raw[raw.index(after: slash)...])
                raw = String(raw[..<slash])
            }
            let quote = i < chars.count && chars[i] == "\""
            if !raw.isEmpty {
                // An exact role wins ("AXTable" is no "AXTab" with a glued label "le"); otherwise the longest role it starts with.
                if let exact = PlanDSL.knownRoles.first(where: { $0.lowercased() == raw.lowercased() }) {
                    target.role = exact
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
                while i < chars.count, !chars[i].isWhitespace, chars[i] != "\"", !atRelativePoint { id.append(chars[i]); i += 1 }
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
            let items = s.menu ?? []
            parts.append(quote((items.count == 1 && items[0].contains(" > ") ? "› " : "") + items.joined(separator: " › ")))
        case .key, .keydown, .keyup: parts.append(s.text ?? "")
        case .type, .set, .select, .paste:
            if let t = s.target { parts.append(t.description) }
            parts.append(quote(s.text ?? ""))
        case .draw:
            if let t = s.target { parts.append(t.description) }
            parts.append(quote(s.text ?? ""))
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
        case .launch, .escalate, .call: parts.append(quote(s.text ?? ""))
        case .activate: break
        case .click, .dclick, .rclick:
            if let t = s.target { parts.append(t.description) }
            takesModifiers = true
        case .press, .focus, .hover:
            if let t = s.target { parts.append(t.description) }
        }
        if takesModifiers, let held = s.modifiers, !held.isEmpty {
            parts.append("with " + held.compactMap { modifierSpelling[$0] }.joined(separator: "+"))
        }
        var line = parts.joined(separator: " ")
        if let e = s.expect { line += " -> \(e)" }
        if let t = s.timeoutMs { line += " within \(t)ms" }
        return line
    }
}
