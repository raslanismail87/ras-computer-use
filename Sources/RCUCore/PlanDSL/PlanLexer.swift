import Foundation

extension PlanDSL {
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

    /// Splits at the first separator outside double quotes.
    public static func splitOutsideQuotes(_ s: String, separator: String) -> (String, String)? {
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

    public static func splitAllOutsideQuotes(_ s: String, separator: String) -> [String] {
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

    /// Splits `s` on `separator` only where it lies outside quoted strings and outside `(...)` groups
    /// (so commas inside `@(0.5,0.5)` or `cell(1,2)` are preserved).
    public static func splitAllOutsideQuotesAndParens(_ s: String, separator: String) throws -> [String] {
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
                } else if chars[i] == ")" {
                    depth -= 1
                    if depth < 0 { throw LineError("unexpected ')' in '\(s)'") }
                } else if depth == 0, chars[i...].starts(with: mark) {
                    parts.append(current.trimmingCharacters(in: .whitespaces))
                    current = ""
                    i += mark.count
                    continue
                }
            }
            current.append(chars[i])
            i += 1
        }
        if depth != 0 { throw LineError("unclosed '(' in '\(s)'") }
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

}
