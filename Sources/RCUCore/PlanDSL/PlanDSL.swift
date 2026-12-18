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

    public static func parse(_ text: String, inputs: [String: String] = [:], validationInputs: [String: String] = [:]) throws -> Program {
        var program = Program(steps: [])
        var issues: [String] = []
        var cleaned = text
        if cleaned.contains("```") {
            cleaned = cleaned.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }.joined(separator: "\n")
        }
        let joined = joinQuotedLineBreaks(cleaned.components(separatedBy: .newlines))
        let extraValidationBytes = validationInputs.reduce(0) { $0 + (inputs[$1.key] == nil ? $1.value.utf8.count : 0) }
        let rawSourceBytes = text.utf8.count + inputs.values.reduce(0) { $0 + $1.utf8.count } + extraValidationBytes
        // Single shared expansion budget derived strictly from original source + caller inputs (never inflated by
        // repeated sealed tokens), covering macro expansion, validation resolution, and sealed restoration (R15-02).
        var expansionBudget = Program.SubstitutionBudget(remaining: Program.maxProgramExpansionBytes + rawSourceBytes * 3)
        let rawLines: [String]
        let syntaxSealed: [String: String]
        let dataSealed: [String: String]
        let exportedMacros: [ExportedMacro]
        let expandedFromExternalData: Bool
        if containsExpansionDirective(joined) {
            (rawLines, syntaxSealed, dataSealed, exportedMacros, expandedFromExternalData) = try expandStatements(joined, inputs: inputs, budget: &expansionBudget)
        } else {
            rawLines = joined
            syntaxSealed = [:]
            dataSealed = [:]
            exportedMacros = []
            expandedFromExternalData = false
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
                guard Program.isValidParamName(name) else {
                    issues.append("bad param name '\(name)': use an identifier starting with a letter or underscore")
                    continue
                }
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
        // Resolve parameters and program ONCE under the shared expansion budget, short-circuiting expansion/cancellation
        // failures immediately while still evaluating independent valid `{=...}` expressions even when an unrelated
        // cyclic default awaits a caller override at execution time (R14-02, R15-02, R15-06, R16-08).
        let (resolvedParams, paramIssues) = program.resolvedParametersValidated(with: validationInputs, budget: &expansionBudget)
        let paramExpansionIssues = paramIssues.filter { $0.contains("exceeded maximum") || $0.contains("cancelled") }
        if !paramExpansionIssues.isEmpty {
            throw ParseError(issues: issues + paramExpansionIssues)
        }
        let resolved = program.resolved(using: resolvedParams, budget: &expansionBudget)
        if expansionBudget.exceeded {
            throw ParseError(issues: issues + ["program expansion exceeded maximum size limit"])
        }
        var taint = taintIssues(program)
        for issue in taintIssues(resolved) where !taint.contains(issue) { taint.append(issue) }
        // `{=…}` is worked out by the executor and allows only arithmetic: anything else (a method call, splitting a path)
        // could never be checked, so the plan is rejected instead of running with a check that cannot hold.
        for expr in invalidExpressions(program, resolved: resolved) where !taint.contains(where: { $0.contains("{=expr}") }) {
            issues.append("{=\(expr)} is not arithmetic: use only numbers (no thousands separators), + - * / and parentheses")
        }
        issues += taint
        issues += stepIssues(resolved)
        if !issues.isEmpty { throw ParseError(issues: issues) }
        if !syntaxSealed.isEmpty {
            // Unseal trusted macro-syntax arguments (e.g. `use set_color("{c}")`) first so they still participate in
            // runtime parameter resolution (and sit inside `sealedOrigin` alongside any `dataSealed` tokens).
            program.params = program.params.mapValues { Program.substituteBounded($0, [:], data: syntaxSealed, budget: &expansionBudget) }
            program.steps = program.steps.map { $0.substituting([:], data: syntaxSealed, budget: &expansionBudget) }
            program.handlers = program.handlers.map {
                Handler(when: $0.when.substituting([:], data: syntaxSealed, budget: &expansionBudget),
                        steps: $0.steps.map { $0.substituting([:], data: syntaxSealed, budget: &expansionBudget) })
            }
            program.doneWhen = program.doneWhen?.substituting([:], data: syntaxSealed, budget: &expansionBudget)
            program.next = program.next.map { Program.substituteBounded($0, [:], data: syntaxSealed, budget: &expansionBudget) }
            if expansionBudget.exceeded {
                throw ParseError(issues: ["program expansion exceeded maximum size limit"])
            }
        }
        if !dataSealed.isEmpty || expandedFromExternalData {
            // Preserve the pre-unsealing template (including `params` and `next` for declarations emitted inside
            // `foreach`) and record `sealedOrigin` whenever compile-time expansion consumed caller-supplied or
            // transient external data (even without braces) so literal braces stay sealed and caller-derived expanded
            // programs are never learned or persisted as reusable skills (R15-03, R16-07, R17-03, R19-02).
            program.sealedOrigin = Program.SealedOrigin(params: program.params, steps: program.steps,
                                                        handlers: program.handlers, doneWhen: program.doneWhen,
                                                        next: program.next, data: dataSealed)
            if !dataSealed.isEmpty {
                program.params = program.params.mapValues { Program.substituteBounded($0, [:], data: dataSealed, budget: &expansionBudget) }
                program.steps = program.steps.map { $0.substituting([:], data: dataSealed, budget: &expansionBudget) }
                program.handlers = program.handlers.map {
                    Handler(when: $0.when.substituting([:], data: dataSealed, budget: &expansionBudget),
                            steps: $0.steps.map { $0.substituting([:], data: dataSealed, budget: &expansionBudget) })
                }
                program.doneWhen = program.doneWhen?.substituting([:], data: dataSealed, budget: &expansionBudget)
                program.next = program.next.map { Program.substituteBounded($0, [:], data: dataSealed, budget: &expansionBudget) }
                if expansionBudget.exceeded {
                    throw ParseError(issues: ["program expansion exceeded maximum size limit"])
                }
            }
        }
        return program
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
                if sub.action == .conditional || sub.action == .ensure { throw LineError("nested '\(sub.action.rawValue)' is not allowed inside 'if'") }
                if sub.action == .keydown || sub.action == .keyup { throw LineError("\(sub.action.rawValue) is not allowed inside 'if'") }
                branch.append(sub)
            }
            return Step(id: id, action: .conditional, guardCondition: guardCond, branchSteps: branch)
        }

        if action == .ensure {
            guard let (condSection, bodyRaw) = splitOutsideQuotes(rest, separator: " : ") else {
                throw LineError("ensure needs '<condition> [within <ms>] : <step>' (spaces around ':')")
            }
            var condRaw = condSection
            var timeout: Int?
            let withinParts = splitAllOutsideQuotes(condSection, separator: " within ")
            var limitTok = Tokenizer(withinParts[withinParts.count - 1])
            if withinParts.count >= 2, var time = try? limitTok.tokens(),
               let ms = try milliseconds(&time, of: "within"), time.isEmpty {
                condRaw = withinParts.dropLast().joined(separator: " within ")
                timeout = Int(ms.rounded())
            }
            guard let guardCond = try parseCondition(condRaw) else { throw LineError("ensure needs a condition before ':'") }
            guard guardCond.isDeterministic else { throw LineError("ensure condition must be deterministic (no check or mark\"...\")") }
            let rawSteps = splitAllOutsideQuotes(bodyRaw, separator: " ; ").filter { !$0.isEmpty }
            guard (1...maxBranchSteps).contains(rawSteps.count) else {
                throw LineError("ensure takes 1 to \(maxBranchSteps) steps separated by ' ; '")
            }
            var branch: [Step] = []
            for (i, rawSub) in rawSteps.enumerated() {
                let sub = try parseStep("\(i + 1) " + rawSub)
                if sub.action == .conditional || sub.action == .ensure { throw LineError("nested '\(sub.action.rawValue)' is not allowed inside 'ensure'") }
                if sub.action == .keydown || sub.action == .keyup { throw LineError("\(sub.action.rawValue) is not allowed inside 'ensure'") }
                branch.append(sub)
            }
            return Step(id: id, action: .ensure, timeoutMs: timeout, guardCondition: guardCond, branchSteps: branch)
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

        if action == .scan {
            guard let (lhs, rhs) = splitOutsideQuotes(rest, separator: "->") else {
                throw LineError("scan needs '-> {var}', e.g. scan @AXTable limit 50 -> {rows}")
            }
            var tokenizer = Tokenizer(lhs)
            var tokens = try tokenizer.tokens()
            let t = try target(&tokens, required: true)
            var options: [String: String]?
            if case .word(let kw)? = tokens.first, kw.lowercased() == "limit" {
                tokens.removeFirst()
                guard let countWord = word(&tokens), let n = Int(countWord), (1...IRCompiler.maxScanLimit).contains(n) else {
                    throw LineError("scan limit must be a whole number from 1 to \(IRCompiler.maxScanLimit)")
                }
                options = ["limit": "\(n)"]
            }
            if let extra = tokens.first { throw LineError("unexpected \(extra) after the arguments of scan") }
            let dest = rhs.trimmingCharacters(in: .whitespaces)
            guard dest.hasPrefix("{"), dest.hasSuffix("}") else {
                throw LineError("scan destination must be {var}, got '\(dest)'")
            }
            let name = String(dest.dropFirst().dropLast())
            guard name.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil else {
                throw LineError("scan variable name '\(name)' must be letters, digits and _")
            }
            return Step(id: id, action: .scan, target: t, text: name, options: options)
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
        if action == .fill {
            let trimmedBody = body.trimmingCharacters(in: .whitespaces)
            guard !trimmedBody.isEmpty else {
                throw LineError("fill needs at least one '<target> = \"value\"' assignment")
            }
            let segments = try splitAllOutsideQuotesAndParens(trimmedBody, separator: ",")
            guard !segments.isEmpty, segments.allSatisfy({ !$0.isEmpty }) else {
                throw LineError("fill has an empty assignment between commas")
            }
            guard segments.count <= IRCompiler.maxFillEntries else {
                throw LineError("fill takes at most \(IRCompiler.maxFillEntries) assignments")
            }
            var entries: [FillEntry] = []
            entries.reserveCapacity(segments.count)
            for seg in segments {
                let halves = try splitAllOutsideQuotesAndParens(seg, separator: "=")
                guard halves.count == 2 else {
                    throw LineError("fill assignment '\(seg)' must have the form '<target> = \"value\"'")
                }
                var lhsTok = Tokenizer(halves[0])
                var lhsTokens = try lhsTok.tokens()
                guard let t = try target(&lhsTokens, required: true) else {
                    throw LineError("fill assignment '\(seg)' is missing a target")
                }
                if let extra = lhsTokens.first {
                    throw LineError("unexpected \(extra) in fill target '\(halves[0])'")
                }
                var rhsTok = Tokenizer(halves[1])
                var rhsTokens = try rhsTok.tokens()
                guard let val = string(&rhsTokens) else {
                    throw LineError("fill assignment for \(t.description) needs a quoted value")
                }
                if let extra = rhsTokens.first {
                    throw LineError("unexpected \(extra) after fill value for \(t.description)")
                }
                entries.append(FillEntry(target: t, value: val))
            }
            return Step(id: id, action: .fill, expect: expect, timeoutMs: timeout, fillEntries: entries)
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
        case .adjust:
            step.target = try target(&tokens, required: true)
            guard case .word(let toKw)? = tokens.first, toKw.lowercased() == "to" else {
                throw LineError("adjust needs 'to <number>', e.g. adjust @AXSlider to 50 tolerance 1 max 12")
            }
            tokens.removeFirst()
            guard let goal = number(&tokens) else {
                throw LineError("adjust needs a finite numeric target after 'to'")
            }
            step.amount = goal
            var options: [String: String] = [:]
            while case .word(let kw)? = tokens.first {
                switch kw.lowercased() {
                case "tolerance", "tol":
                    tokens.removeFirst()
                    guard options["tolerance"] == nil else { throw LineError("adjust tolerance is written twice") }
                    guard let eps = number(&tokens), eps > 0 else {
                        throw LineError("adjust tolerance must be a finite number greater than 0")
                    }
                    options["tolerance"] = number(eps)
                case "max":
                    tokens.removeFirst()
                    guard options["max"] == nil else { throw LineError("adjust max is written twice") }
                    guard let nWord = word(&tokens), let n = Int(nWord), (1...AdjustBounds.maxAllowedSteps).contains(n) else {
                        throw LineError("adjust max must be a whole number from 1 to \(AdjustBounds.maxAllowedSteps)")
                    }
                    options["max"] = "\(n)"
                default:
                    break
                }
                if !["tolerance", "tol", "max"].contains(kw.lowercased()) { break }
            }
            if !options.isEmpty { step.options = options }
        case .read, .conditional, .frame, .ensure, .fill, .scan:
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
        if let entries = s.fillEntries {
            short.fillEntries = entries.map { e in
                e.value.count > limit ? FillEntry(target: e.target, value: e.value.prefix(limit) + "… (\(e.value.count) characters)") : e
            }
        }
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
        case .ensure:
            if let g = s.guardCondition {
                let within = s.timeoutMs.map { " within \($0)ms" } ?? ""
                parts.append("\(serialize(g))\(within) :")
            }
            if let body = s.branchSteps, !body.isEmpty {
                parts.append(body.map { String(serialize($0).drop(while: { $0 != " " }).dropFirst()) }.joined(separator: " ; "))
            }
        case .fill:
            let pairs = (s.fillEntries ?? []).map { "\($0.target.description) = \(quote($0.value))" }
            parts.append(pairs.joined(separator: ", "))
        case .scan:
            if let t = s.target { parts.append(t.description) }
            if let lim = s.options?["limit"] { parts.append("limit \(lim)") }
            parts.append("-> {\(s.text ?? "")}")
        case .adjust:
            if let t = s.target { parts.append(t.description) }
            parts.append("to \(number(s.amount ?? 0))")
            if let tol = s.options?["tolerance"] { parts.append("tolerance \(tol)") }
            if let m = s.options?["max"] { parts.append("max \(m)") }
        }
        if takesModifiers, let held = s.modifiers, !held.isEmpty {
            parts.append("with " + held.compactMap { modifierSpelling[$0] }.joined(separator: "+"))
        }
        var line = parts.joined(separator: " ")
        if let e = s.expect { line += " -> \(serialize(e))" }
        if s.action != .ensure, let t = s.timeoutMs { line += " within \(t)ms" }
        return line
    }

}
