import Foundation

extension PlanDSL {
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
        case .word(let w) where w.lowercased() == "cursor":
            tokens.removeFirst()
            result = Target(cursorOffset: ScreenPoint(x: 0, y: 0))
        case .word(let w) where w.lowercased().hasPrefix("cursor+(") || w.lowercased().hasPrefix("cursor-("):
            let sign: Double = w.lowercased().hasPrefix("cursor-(") ? -1.0 : 1.0
            var text = w
            var used = 1
            while !text.hasSuffix(")"), used < tokens.count, case .word(let more) = tokens[used] { text += more; used += 1 }
            guard text.hasSuffix(")"), let open = text.firstIndex(of: "(") else {
                throw LineError("bad cursor offset in \(w) (use cursor+(dx,dy) or cursor-(dx,dy))")
            }
            let inner = text[text.index(after: open)..<text.index(before: text.endIndex)]
            let nums = inner.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard nums.count == 2, nums.allSatisfy({ $0.isFinite && abs($0) <= 10_000 }) else {
                throw LineError("bad cursor offset in \(w) (expected finite dx,dy within ±10000)")
            }
            tokens.removeFirst(used)
            result = Target(cursorOffset: ScreenPoint(x: sign * nums[0], y: sign * nums[1]))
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

}
