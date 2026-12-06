import Foundation

extension PlanDSL {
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

}
