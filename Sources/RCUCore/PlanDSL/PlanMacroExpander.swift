import Foundation

extension PlanDSL {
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
    static func expandStatements(
        _ rawLines: [String],
        inputs: [String: String],
        budget: inout Program.SubstitutionBudget
    ) throws -> (lines: [String], syntaxSealed: [String: String], dataSealed: [String: String], exportedMacros: [ExportedMacro], expandedFromExternalData: Bool) {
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
                nodes.append(.line(stopAtEnd || !allowDef ? stripped : raw))
                idx += 1
            }
            if stopAtEnd { throw ParseError(issues: ["unclosed repeat/foreach/def block: missing 'end'"]) }
            return (nodes, idx)
        }

        let (topNodes, _) = try parseNodes(cleanedLines, from: 0, stopAtEnd: false, allowDef: true)

        var output: [String] = []
        // `syntaxSealed` holds brace-bearing arguments from trusted program syntax (e.g. `use set_color("{c}")`):
        // unsealed after parsing so `{c}` still resolves against runtime `inputs`. `dataSealed` holds brace-bearing
        // values from `foreach` data rows: kept in `Program.sealedOrigin` so they stay strictly literal at runtime (R15-03).
        var syntaxSealed: [String: String] = [:]
        var syntaxTokenByValue: [String: String] = [:]
        var dataSealed: [String: String] = [:]
        var dataTokenByValue: [String: String] = [:]
        var sealedCounter = 0
        // Pre-scan any existing `__rcu_d<N>` / `__rcu_s<N>` tokens in source/inputs/params once so fresh sealed tokens
        // can never collide with user text or caller inputs in O(1) per allocation (R15-03).
        var reservedTokens = Set(inputs.keys).union(baseBindings.keys)
        if let tokenRegex = try? NSRegularExpression(pattern: #"__rcu_[ds]\d+"#) {
            for raw in cleanedLines where raw.contains("__rcu_") {
                let ns = raw as NSString
                for m in tokenRegex.matches(in: raw, range: NSRange(location: 0, length: ns.length)) {
                    reservedTokens.insert(ns.substring(with: m.range))
                }
            }
        }
        var stepCounter = 0
        var macroStepIds: [String: [Int]] = [:]

        func allocToken(prefix: String) -> String {
            var token: String
            repeat {
                token = "\(prefix)\(sealedCounter)"
                sealedCounter += 1
            } while reservedTokens.contains(token)
            reservedTokens.insert(token)
            return token
        }

        func sealBraces(_ bindings: [String: String], dataKeys: Set<String>, onlyData: Bool = false) -> [String: String] {
            var safe: [String: String] = [:]
            safe.reserveCapacity(bindings.count)
            for (k, v) in bindings {
                let isData = dataKeys.contains(k)
                if (v.contains("{") || v.contains("}")), isData || !onlyData {
                    if isData {
                        if let existing = dataTokenByValue[v] {
                            safe[k] = "{\(existing)}"
                        } else {
                            let token = allocToken(prefix: "__rcu_d")
                            dataSealed[token] = v
                            dataTokenByValue[v] = token
                            safe[k] = "{\(token)}"
                        }
                    } else {
                        if let existing = syntaxTokenByValue[v] {
                            safe[k] = "{\(existing)}"
                        } else {
                            let token = allocToken(prefix: "__rcu_s")
                            syntaxSealed[token] = v
                            syntaxTokenByValue[v] = token
                            safe[k] = "{\(token)}"
                        }
                    }
                } else {
                    safe[k] = v
                }
            }
            return safe
        }

        func emitLine(_ raw: String, localBindings: [String: String], dataKeys: Set<String>, inBlock: Bool, activeMacros: Set<String> = []) throws {
            let line: String
            if localBindings.isEmpty {
                guard budget.consume(raw.utf8.count) else {
                    throw ParseError(issues: ["program expansion exceeded maximum size limit"])
                }
                line = raw
            } else {
                line = try substituteInLine(raw, bindings: sealBraces(localBindings, dataKeys: dataKeys), budget: &budget)
            }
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
                for m in activeMacros {
                    macroStepIds[m, default: []].append(stepCounter)
                }
                output.append("\(stepCounter) \(stripped)")
            } else if inBlock {
                let trimmed = stripped.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    throw ParseError(issues: ["malformed step in block/macro: '\(trimmed)'"])
                }
            } else {
                // Keep non-step lines (or unrecognized lines so normal parser reports clean errors if numbered).
                output.append(line)
            }
        }

        func validateBlockNodes(_ nodes: [ExpansionNode]) throws {
            for node in nodes {
                switch node {
                case .line(let raw):
                    let trimmed = raw.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty || isDeclarationLine(trimmed) { continue }
                    let stripped = stripLeadingStepNumber(trimmed)
                    if !startsBareStep(stripped) {
                        throw ParseError(issues: ["malformed step in macro body: '\(stripped)'"])
                    }
                case .repeatBlock(_, let body), .foreachBlock(_, let body):
                    try validateBlockNodes(body)
                case .useCall:
                    continue
                }
            }
        }

        var invokedMacros: Set<String> = []
        var macroDependencies: [String: Set<String>] = [:]
        let inputKeys = Set(inputs.keys)
        var expandedFromExternalData = false

        func expand(_ nodes: [ExpansionNode], localBindings: [String: String], dataKeys: Set<String>, activeMacros: Set<String>,
                    enclosingMacro: String? = nil, depth: Int, inBlock: Bool) throws {
            let combined = baseBindings.merging(localBindings) { _, loc in loc }
            let externalKeys = inputKeys.isEmpty ? [] : inputKeys.subtracting(localBindings.keys)
            for node in nodes {
                switch node {
                case .line(let raw):
                    try emitLine(raw, localBindings: localBindings, dataKeys: dataKeys, inBlock: inBlock, activeMacros: activeMacros)
                case .repeatBlock(let header, let body):
                    try checkNotTainted(header, tainted: taintedVars, context: "repeat")
                    let (varName, values) = try parseRepeatHeader(header, bindings: combined, externalKeys: externalKeys,
                                                                  usedExternal: &expandedFromExternalData, budget: &budget)
                    for v in values {
                        var nextLocal = localBindings
                        var nextDataKeys = dataKeys
                        nextLocal[varName] = String(v)
                        nextDataKeys.remove(varName)
                        try expand(body, localBindings: nextLocal, dataKeys: nextDataKeys, activeMacros: activeMacros, enclosingMacro: enclosingMacro, depth: depth, inBlock: true)
                    }
                case .foreachBlock(let header, let body):
                    try checkNotTainted(header, tainted: taintedVars, context: "foreach")
                    let (cols, rows) = try parseForEachHeader(header, bindings: combined, externalKeys: externalKeys,
                                                              usedExternal: &expandedFromExternalData)
                    for (rowIdx, row) in rows.enumerated() {
                        var nextLocal = localBindings
                        var nextDataKeys = dataKeys
                        nextLocal["_i"] = String(rowIdx + 1)
                        nextDataKeys.remove("_i")
                        for (ci, val) in row.enumerated() {
                            nextLocal["_\(ci)"] = val
                            nextDataKeys.insert("_\(ci)")
                        }
                        for (ci, col) in cols.enumerated() {
                            nextLocal[col] = row[ci]
                            nextDataKeys.insert(col)
                        }
                        try expand(body, localBindings: nextLocal, dataKeys: nextDataKeys, activeMacros: activeMacros, enclosingMacro: enclosingMacro, depth: depth, inBlock: true)
                    }
                case .useCall(let callRaw):
                    try checkNotTainted(callRaw, tainted: taintedVars, context: "macro call")
                    let (rawName, rawArgs) = try parseMacroCall(callRaw)
                    // Seal only `foreach` data bindings when interpolating macro call args so brace-bearing CSV cells
                    // keep their `dataSealed` provenance through nested macros without freezing trusted `{c}` args (R15-03).
                    let callBindings = dataKeys.isEmpty ? localBindings : sealBraces(localBindings, dataKeys: dataKeys, onlyData: true)
                    let name = callBindings.isEmpty ? rawName : try substituteInLine(rawName, bindings: callBindings, budget: &budget)
                    let args = callBindings.isEmpty ? rawArgs : try rawArgs.map { try substituteInLine($0, bindings: callBindings, budget: &budget) }
                    for arg in args {
                        try checkNotTainted(arg, tainted: taintedVars, context: "macro call")
                    }
                    guard let def = macros[name] else {
                        throw ParseError(issues: ["unknown macro '\(name)' in 'use \(callRaw)'"])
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
                    invokedMacros.insert(name)
                    if let caller = enclosingMacro {
                        macroDependencies[caller, default: []].insert(name)
                    }
                    var nextLocal = localBindings
                    var nextDataKeys = dataKeys
                    for (p, a) in zip(def.params, args) {
                        nextLocal[p] = a
                        nextDataKeys.remove(p)
                    }
                    var nextActive = activeMacros
                    nextActive.insert(name)
                    try expand(def.body, localBindings: nextLocal, dataKeys: nextDataKeys, activeMacros: nextActive, enclosingMacro: name, depth: depth + 1, inBlock: true)
                }
            }
        }

        for name in macroOrder {
            if let def = macros[name], def.isExported {
                try validateBlockNodes(def.body)
            }
        }
        try expand(topNodes, localBindings: [:], dataKeys: [], activeMacros: [], enclosingMacro: nil, depth: 0, inBlock: false)
        // Collect ONLY `export def` macros that were actually invoked during expansion so an unrelated,
        // unexecuted definition can never be promoted into `AppAtlas` on the back of a verified run.
        // Record transitive dependency closure digests so identical wrappers over distinct leaves never collide (R5-06).
        var closureCache: [String: String] = [:]
        func closureSignature(for name: String, visiting: Set<String> = []) -> String? {
            if let cached = closureCache[name] { return cached }
            guard !visiting.contains(name), let def = macros[name] else { return nil }
            var nextVisiting = visiting
            nextVisiting.insert(name)
            var childSigs: [String: String] = [:]
            for dep in (macroDependencies[name] ?? []).sorted() {
                guard let depSig = closureSignature(for: dep, visiting: nextVisiting) else { return nil }
                childSigs[dep.lowercased()] = depSig
            }
            let bodySig = AppAtlas.macroBodySignature(params: def.params, bodyLines: def.rawBodyLines)
            let digest = AppAtlas.macroClosureDigest(bodySignature: bodySig, dependencySignatures: childSigs)
            closureCache[name] = digest
            return digest
        }
        let exportedMacros: [ExportedMacro] = macroOrder.compactMap { name in
            guard let def = macros[name], def.isExported, invokedMacros.contains(name) else { return nil }
            let deps = (macroDependencies[name] ?? []).sorted()
            var depSigs: [String: String] = [:]
            for dep in deps {
                if let sig = closureSignature(for: dep) {
                    depSigs[dep.lowercased()] = sig
                }
            }
            return ExportedMacro(
                name: def.name,
                params: def.params,
                paramTypes: inferMacroParamTypes(def.params),
                bodyLines: def.rawBodyLines,
                dependencies: deps,
                invoked: true,
                expandedStepIds: macroStepIds[name] ?? [],
                dependencySignatures: depSigs
            )
        }
        return (output, syntaxSealed, dataSealed, exportedMacros, expandedFromExternalData)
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

    static func parseMacroCall(_ raw: String) throws -> (String, [String]) {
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
                let unquoted = tok.quoted()
                if tok.i == tok.chars.count && !tok.unterminated { return unquoted }
            }
            return t
        }
        return (name, args)
    }

    private static let maxRepeatHeaderBytes = 256

    private static func evalInt(
        _ raw: String,
        bindings: [String: String],
        externalKeys: Set<String>,
        usedExternal: inout Bool,
        label: String,
        budget: inout Program.SubstitutionBudget
    ) throws -> Int {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.utf8.count <= maxRepeatHeaderBytes else {
            budget.exceeded = true
            throw ParseError(issues: ["\(label) expression exceeded maximum size limit"])
        }
        if !externalKeys.isEmpty, !Program.parameterDependencies(of: trimmed, in: externalKeys).isEmpty {
            usedExternal = true
        }
        var headerBudget = Program.SubstitutionBudget(remaining: min(maxRepeatHeaderBytes, budget.exceeded ? 0 : budget.remaining))
        let sub = Program.substituteBounded(trimmed, [:], data: bindings, budget: &headerBudget)
            .trimmingCharacters(in: .whitespaces)
        guard !headerBudget.exceeded, budget.consume(sub.utf8.count) else {
            budget.exceeded = true
            throw ParseError(issues: ["\(label) expression exceeded maximum size limit"])
        }
        if let n = Int(sub) { return n }
        if let d = Double(sub), d.isFinite, d.rounded() == d, abs(d) < 1e9 { return Int(d) }
        throw ParseError(issues: ["\(label) must be an integer, got '\(raw)'"])
    }

    private static func parseRepeatHeader(
        _ raw: String,
        bindings: [String: String],
        externalKeys: Set<String>,
        usedExternal: inout Bool,
        budget: inout Program.SubstitutionBudget
    ) throws -> (String, [Int]) {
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
            explicitStep = try evalInt(sRaw, bindings: bindings, externalKeys: externalKeys, usedExternal: &usedExternal, label: "repeat step", budget: &budget)
        }
        guard tokens.count == 1 else { throw ParseError(issues: ["bad repeat header '\(raw)'"]) }
        let spec = tokens[0]
        if let dots = spec.range(of: "..") {
            let a = try evalInt(String(spec[..<dots.lowerBound]), bindings: bindings, externalKeys: externalKeys, usedExternal: &usedExternal, label: "repeat range start", budget: &budget)
            let b = try evalInt(String(spec[dots.upperBound...]), bindings: bindings, externalKeys: externalKeys, usedExternal: &usedExternal, label: "repeat range end", budget: &budget)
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
                let (nextCur, overflow) = cur.addingReportingOverflow(step)
                if overflow { break }
                cur = nextCur
            }
            return (varName, out)
        } else {
            guard explicitStep == nil else { throw ParseError(issues: ["repeat step requires a range A..B"]) }
            let n = try evalInt(spec, bindings: bindings, externalKeys: externalKeys, usedExternal: &usedExternal, label: "repeat count", budget: &budget)
            guard n >= 1 && n <= maxRepeatCount else {
                throw ParseError(issues: ["repeat count must be 1..\(maxRepeatCount), got \(n)"])
            }
            return (varName, Array(1...n))
        }
    }

    private static func parseForEachHeader(
        _ raw: String,
        bindings: [String: String],
        externalKeys: Set<String>,
        usedExternal: inout Bool
    ) throws -> ([String], [[String]]) {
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
            if externalKeys.contains(key) { usedExternal = true }
            rows = parseTabularData(tableText)
            if let first = rows.first,
               first.count >= cols.count,
               zip(first.prefix(cols.count), cols).allSatisfy({ $0.trimmingCharacters(in: .whitespaces).lowercased() == $1.lowercased() }) {
                rows.removeFirst()
            }
        } else if rhs.hasPrefix("[") && rhs.hasSuffix("]") {
            rows = try parseInlineList(String(rhs.dropFirst().dropLast()), colCount: cols.count)
        } else if rhs.hasPrefix("$ref") && rhs.lowercased().hasSuffix(":seeds") {
            guard let pts = StrokeBank.active.seeds(for: rhs) else {
                throw ParseError(issues: ["seed bank token '\(rhs)' not found (call decompose_image first)"])
            }
            usedExternal = true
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
    private static func substituteInLine(
        _ line: String,
        bindings: [String: String],
        budget: inout Program.SubstitutionBudget
    ) throws -> String {
        guard !bindings.isEmpty, line.contains("{") else {
            guard budget.consume(line.utf8.count) else {
                throw ParseError(issues: ["program expansion exceeded maximum size limit"])
            }
            return line
        }
        let chars = Array(line)
        // Single linear O(n) matching-brace + next-open tables so unmatched OR deeply nested `{` groups never
        // cause quadratic scans or substring allocations (R15-02, R16-06).
        var matchClose = Array(repeating: -1, count: chars.count)
        var stack: [Int] = []
        for idx in chars.indices {
            if (idx & 0x3FFF) == 0, Task.isCancelled {
                throw ParseError(issues: ["program expansion cancelled"])
            }
            if chars[idx] == "{" { stack.append(idx) }
            else if chars[idx] == "}", let open = stack.popLast() { matchClose[open] = idx }
        }
        var nextOpen = Array(repeating: chars.count, count: chars.count + 1)
        for idx in chars.indices.reversed() {
            if (idx & 0x3FFF) == 0, Task.isCancelled {
                throw ParseError(issues: ["program expansion cancelled"])
            }
            nextOpen[idx] = chars[idx] == "{" ? idx : nextOpen[idx + 1]
        }
        let maxKeyChars = (bindings.keys.map(\.count).max() ?? 0) + 5
        var out = ""
        var inQuote = false
        var i = 0
        while i < chars.count {
            if (i & 0x3FFF) == 0, Task.isCancelled {
                throw ParseError(issues: ["program expansion cancelled"])
            }
            let ch = chars[i]
            if inQuote && ch == "\\" && i + 1 < chars.count {
                let b0 = ch.utf8.count, b1 = chars[i + 1].utf8.count
                guard budget.consume(b0), budget.consume(b1) else {
                    throw ParseError(issues: ["program expansion exceeded maximum size limit"])
                }
                out.append(ch); out.append(chars[i + 1]); i += 2; continue
            }
            if ch == "\"" {
                guard budget.consume(1) else {
                    throw ParseError(issues: ["program expansion exceeded maximum size limit"])
                }
                inQuote.toggle(); out.append(ch); i += 1; continue
            }
            if ch == "{", matchClose[i] >= 0 {
                let j = matchClose[i]
                let innerLen = j - (i + 1)
                if innerLen > 0, chars[i + 1] == "=" {
                    let maxExpr = Program.maxArithmeticExpressionBytes
                    // Check byte length BEFORE allocating a substring so huge `{=...}` spans reject immediately (R16-06).
                    var spanBytes = 2
                    for k in (i + 1)..<j {
                        spanBytes += chars[k].utf8.count
                        if spanBytes > maxExpr {
                            throw ParseError(issues: ["numeric expression exceeded maximum expansion size"])
                        }
                    }
                    // Expand `{name}` inside `{=...}` with a running byte cap, then substitute bare numeric
                    // identifiers via the single-tokenization shared helper (no per-binding regex loop — R15-02, R15-05).
                    var expr = String(chars[(i + 2)..<j])
                    let ns = expr as NSString
                    var replaced = ""
                    var at = 0
                    for m in Program.placeholder.matches(in: expr, range: NSRange(location: 0, length: ns.length)) {
                        let k = ns.substring(with: m.range(at: 1))
                        guard let val = bindings[k], Program.isNumericLiteral(val) else { continue }
                        let prefix = ns.substring(with: NSRange(location: at, length: m.range.location - at))
                        if val.utf8.count > maxExpr || replaced.utf8.count + prefix.utf8.count > maxExpr - val.utf8.count {
                            throw ParseError(issues: ["numeric expression exceeded maximum expansion size"])
                        }
                        replaced += prefix + val
                        at = m.range.location + m.range.length
                    }
                    let tail = ns.substring(from: at)
                    if tail.utf8.count > maxExpr - replaced.utf8.count {
                        throw ParseError(issues: ["numeric expression exceeded maximum expansion size"])
                    }
                    expr = replaced + tail
                    let sub = Program.substituteNumericIdentifiers(in: "{=\(expr)}") { bindings[$0] }
                    if sub.exceededLimit {
                        throw ParseError(issues: ["numeric expression exceeded maximum expansion size"])
                    }
                    let evaluated = Arithmetic.substitute(sub.text, maxExpressionBytes: maxExpr)
                    let emitted = inQuote ? escapeForQuotedDSL(evaluated) : evaluated
                    guard budget.consume(emitted.utf8.count) else {
                        throw ParseError(issues: ["program expansion exceeded maximum size limit"])
                    }
                    out += emitted
                    i = j + 1
                    continue
                } else if innerLen > 0, innerLen <= maxKeyChars, nextOpen[i + 1] >= j {
                    let inside = String(chars[(i + 1)..<j])
                    let key = bindings[inside] != nil ? inside : (inside.hasSuffix(":name") ? String(inside.dropLast(5)) : inside)
                    if var val = bindings[key] {
                        if key != inside { val = (val as NSString).lastPathComponent }
                        // Check raw size BEFORE calling `escapeForQuotedDSL` so huge args never double-allocate (R15-02).
                        guard !budget.exceeded, val.utf8.count <= budget.remaining else {
                            budget.exceeded = true
                            throw ParseError(issues: ["program expansion exceeded maximum size limit"])
                        }
                        let emitted = inQuote ? escapeForQuotedDSL(val) : val
                        guard budget.consume(emitted.utf8.count) else {
                            throw ParseError(issues: ["program expansion exceeded maximum size limit"])
                        }
                        out += emitted
                        i = j + 1
                        continue
                    }
                }
            }
            guard budget.consume(ch.utf8.count) else {
                throw ParseError(issues: ["program expansion exceeded maximum size limit"])
            }
            out.append(ch)
            i += 1
        }
        return out
    }
}
