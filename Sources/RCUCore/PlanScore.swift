import Foundation

/// Chooses among candidate programs for the same goal without running them, in two stages. First admissibility: what
/// the goal names that the program must produce (files to save, quoted names, exact colours, sizes) has to appear in
/// what the program executes, not merely in its template or parameters; a candidate that leaves one out is rejected.
/// Then cost (lower is better): fewer steps, a completion check, no typing into non-text elements, no expected numbers
/// the model worked out itself. Coverage is a necessary condition, never a proof that a program is complete.
public enum PlanScore {
    public struct Assessment: Sendable, Equatable {
        /// A short content-free identifier of the candidate (a hash of its text).
        public var id: String
        public var admissible: Bool
        /// Reason codes for rejection (`missing-output`, `missing-name`, `missing-colour`, `missing-size`).
        public var reasons: [String]
        public var score: Double
        /// How the score is made up, by component.
        public var components: [String: Double]
    }

    public static func score(_ p: Program, goal: String, observation: String) -> Double {
        assess(p, goal: goal, observation: observation).score
    }

    public static func best(_ programs: [Program], goal: String, observation: String, contract: GoalContract? = nil) -> Program? {
        select(programs, goal: goal, observation: observation, contract: contract).best
    }

    /// The cheapest admissible candidate (earliest on ties), with the assessment of every candidate.
    public static func select(_ programs: [Program], goal: String, observation: String, contract: GoalContract? = nil,
                              visualUnavailable: Bool = false, done: [String] = []) -> (best: Program?, assessments: [Assessment]) {
        let assessed = programs.map { assess($0, goal: goal, observation: observation, contract: contract, visualUnavailable: visualUnavailable, done: done) }
        let pick = assessed.enumerated().filter { $0.element.admissible }.min { a, b in
            a.element.score != b.element.score ? a.element.score < b.element.score : a.offset < b.offset
        }
        return (pick.map { programs[$0.offset] }, assessed)
    }

    /// `done` describes steps earlier programs of the run already performed: a replan that continues after them covers
    /// what they did (it is told not to redo it).
    public static func assess(_ p: Program, goal: String, observation: String, contract: GoalContract? = nil,
                              visualUnavailable: Bool = false, done: [String] = []) -> Assessment {
        let executed = ([executedText(p, observation: observation)] + done.map { $0.lowercased() }).joined(separator: "\n")
        let screen = observation.lowercased()
        var reasons: [String] = []
        let contract = contract ?? GoalContract.derive(goal: goal, criterion: nil)
        // A program that stops at a screen it has not seen (`next:`) leaves the rest of the goal to the programs planned
        // from that screen: its obligations are checked when the run completes, not here.
        let partial = p.next != nil
        for path in contract.outputs where !partial && !covers(executed, path) { reasons.append("missing-output") }
        // A name inside an output path ("Idea" in …/idea.svg) is not the name typed or drawn.
        var named = executed
        for path in contract.outputs {
            named = named.replacingOccurrences(of: path.lowercased(), with: " ")
                .replacingOccurrences(of: (path as NSString).expandingTildeInPath.lowercased(), with: " ")
        }
        for name in quoted(goal) where !partial && !named.contains(name.lowercased()) && !screen.contains(name.lowercased()) {
            if !contract.outputs.contains(where: { $0.contains(name) }) { reasons.append("missing-name") }
        }
        for hex in colours(goal) where !partial && !executed.contains(hex.lowercased()) && !executed.contains(String(hex.lowercased().dropFirst())) {
            reasons.append("missing-colour")
        }
        for size in dimensions(goal) where !partial && !size.allSatisfy({ executed.contains($0) }) { reasons.append("missing-size") }
        for n in unitNumbers(goal) where !partial && !containsNumber(executed, n.number) { reasons.append("missing-number") }
        if !partial, contract.drawing == true, !drawsSomething(p) { reasons.append("missing-drawing") }
        if visualUnavailable, usesVisualJudge(p) { reasons.append("visual-unavailable") }
        if savesBeforeChange(p, contract: contract) != nil { reasons.append("saves-before-change") }

        var c: [String: Double] = ["steps": Double(p.steps.count)]
        if partial { c["continues"] = 2 } else if p.doneWhen == nil { c["no-check"] = 5 }
        // A control named by a label the screen does not show is a guess about a dialog or menu not yet open: such
        // programs fail at the guess, where one that stops there sees the real controls.
        let guesses = unseenTargets(p, observation: Resolver.fold(observation), goal: Resolver.fold(goal))
        if guesses > 0 { c["unseen-targets"] = 3 * Double(guesses) }
        // Typing at an element the observation shows is no text input sends keys nowhere useful (or is refused).
        for step in p.steps where step.action == .type || step.action == .set {
            guard let ref = step.target?.ref, let role = role(of: ref, in: observation) else { continue }
            if !textRoles.contains(role) && !(step.action == .set && ["AXIncrementor", "AXSlider", "AXPopUpButton"].contains(role)) {
                c["typing-into-non-text", default: 0] += 5
            }
        }
        // Names the goal shares with on-screen labels are probably targets: a draft that never touches one likely does
        // only part of the goal (a soft penalty: the same element may be reached by a shortcut).
        let missingLabels = uncovered(p, goal: goal, observation: observation)
        if !missingLabels.isEmpty { c["uncovered-labels"] = 4 * Double(missingLabels.count) }
        let known = numbers(in: goal + " " + observation + " " + p.params.values.joined(separator: " "), parts: true)
        for value in expectedValues(p) {
            for n in numbers(in: value, parts: false) where n.count >= 3 && !known.contains(n) { c["self-computed", default: 0] += 10 }
        }
        return Assessment(id: identifier(p), admissible: reasons.isEmpty, reasons: reasons, score: c.values.reduce(0, +), components: c)
    }

    /// The id of a `call` whose procedure saves a goal output ("… and save it as {path}") while later steps still change
    /// the document and nothing saves again: the file would miss those changes.
    public static func savesBeforeChange(_ p: Program, contract: GoalContract) -> Int? {
        let steps = p.resolved.steps
        let saveWords = UIWords.groups.first { $0[0] == "save" } ?? ["save"]
        func text(_ s: Step) -> String { ([s.text].compactMap { $0 } + (s.menu ?? [])).joined(separator: " ").lowercased() }
        func writesOutput(_ s: Step) -> Bool { contract.outputs.contains { covers(text(s), $0) } }
        func saves(_ s: Step) -> Bool {
            if writesOutput(s) { return true }
            if s.action == .key, let k = s.text.flatMap(KeyCombo.init(parsing:)), k.modifiers.contains(.command), k.key.lowercased() == "s" { return true }
            guard s.action == .menu, let item = s.menu?.last.map(Resolver.fold) else { return false }
            return saveWords.contains { item.hasPrefix(Resolver.fold($0)) }
        }
        let changes: Set<StepAction> = [.type, .set, .press, .click, .dclick, .rclick, .menu, .key, .drag, .select, .call]
        guard let i = steps.lastIndex(where: { $0.action == .call && writesOutput($0) }) else { return nil }
        let after = steps[(i + 1)...]
        guard after.contains(where: { changes.contains($0.action) }), !after.contains(where: saves) else { return nil }
        return steps[i].id
    }

    /// Numbers the goal gives with a unit ("10 px", "12 pt", "50 %"): the plan must enter each.
    public static func unitNumbers(_ goal: String) -> [(number: String, unit: String)] {
        let re = try! NSRegularExpression(pattern: #"(?<![\d.,])(\d+(?:[.,]\d+)?)\s?(px|pt|%|pixels?)(?![\p{L}])"#, options: [.caseInsensitive])
        // Sizes ("400 x 300 pixels") are the size rule's; quoted text is a name, not a setting.
        let text = goal.replacingOccurrences(of: #"\b\d{2,5}\s*[×x]\s*\d{2,5}\b"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #""[^"]*"|“[^”]*”"#, with: " ", options: .regularExpression)
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { (ns.substring(with: $0.range(at: 1)), ns.substring(with: $0.range(at: 2))) }
    }

    public static func containsNumber(_ text: String, _ number: String) -> Bool {
        let alternatives = Set([number, number.replacingOccurrences(of: ",", with: "."), number.replacingOccurrences(of: ".", with: ",")])
        return alternatives.contains { text.range(of: "(?<![\\d])" + NSRegularExpression.escapedPattern(for: $0) + "(?![\\d])", options: .regularExpression) != nil }
    }

    /// Whether a program draws: a drag, a shape command, or a call of a verified procedure.
    public static func drawsSomething(_ p: Program) -> Bool {
        let steps = p.resolved.steps + p.handlers.flatMap(\.steps)
        let shapes = #"(?i)\b(line|linie|rectangle|rechteck|ellipse|circle|kreis|shape|form|brush|pinsel|stroke|strich|polygon|arrow|pfeil)"#
        return steps.contains { s in
            s.action == .drag || s.action == .call
                || s.action == .menu && (s.menu ?? []).joined(separator: " ").range(of: shapes, options: .regularExpression) != nil
        }
    }

    /// Whether a program needs the visual judge: a mark target or a check question anywhere.
    public static func usesVisualJudge(_ p: Program) -> Bool {
        func target(_ t: Target?) -> Bool { t?.mark != nil }
        func condition(_ c: Condition?) -> Bool {
            switch c {
            case .check?: return true
            case .exists(let t)?, .gone(let t)?, .valueEquals(let t, _)?, .focused(let t)?, .colorIs(let t, _)?: return target(t)
            case .all(let cs)?: return cs.contains { condition($0) }
            default: return false
            }
        }
        let steps = p.steps + p.handlers.flatMap(\.steps)
        return steps.contains { target($0.target) || target($0.to) || condition($0.expect) } || condition(p.doneWhen) || p.handlers.contains { condition($0.when) }
    }

    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField"]

    /// Steps whose target is named only by a label that no alternative of appears on screen or in the goal (a file or item
    /// the goal names is the user's data, not a guess), standard macOS words such as Save or Cancel aside (the native
    /// panels that show them are known).
    static func unseenTargets(_ p: Program, observation: String, goal: String) -> Int {
        func unseen(_ t: Target?) -> Bool {
            guard let t, t.ref == nil, t.mark == nil, t.text == nil, t.point == nil, let label = t.label else { return false }
            let bases = label.components(separatedBy: "|").map { Resolver.fold(UIWords.split($0).0) }.filter { $0.count >= 2 }
            guard !bases.isEmpty else { return false }
            return !bases.contains { observation.contains($0) || goal.contains($0) || UIWords.byWord[$0] != nil }
        }
        return p.resolved.steps.filter { unseen($0.target) || unseen($0.to) }.count
    }

    /// What the program does, lowercased: the text it types or sets, menus, keys, call names and the names of its
    /// targets (a ref counts with the element's line in the observation). Template, parameters and checks are excluded.
    public static func executedText(_ p: Program, observation: String) -> String {
        let lines = observation.split(separator: "\n")
        func target(_ t: Target?) -> [String] {
            guard let t else { return [] }
            var out = [t.label, t.text, t.mark, t.identifier, t.window].compactMap { $0 }
            if let ref = t.ref, let line = lines.first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix(ref + " ") }) {
                out.append(String(line))
            }
            return out
        }
        let r = p.resolved
        let steps = r.steps + r.handlers.flatMap(\.steps)
        return steps.flatMap { s in [s.text].compactMap { $0 } + (s.menu ?? []) + target(s.target) + target(s.to) }
            .joined(separator: "\n").lowercased()
    }

    public static func covers(_ executed: String, _ path: String) -> Bool {
        let expanded = (path as NSString).expandingTildeInPath.lowercased()
        return executed.contains(path.lowercased()) || executed.contains(expanded)
    }

    /// Exact colours the goal names (#RRGGBB).
    public static func colours(_ goal: String) -> [String] {
        let re = try! NSRegularExpression(pattern: #"#[0-9A-Fa-f]{6}\b"#)
        let ns = goal as NSString
        return re.matches(in: goal, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    /// Sizes the goal gives as width × height ("800×600", "1060 x 1484"): both numbers must be entered.
    public static func dimensions(_ goal: String) -> [[String]] {
        let re = try! NSRegularExpression(pattern: #"\b(\d{2,5})\s*[×x]\s*(\d{2,5})\b"#)
        let ns = goal as NSString
        return re.matches(in: goal, range: NSRange(location: 0, length: ns.length)).map {
            [ns.substring(with: $0.range(at: 1)), ns.substring(with: $0.range(at: 2))]
        }
    }

    /// Words of the goal that label an on-screen element (not the app header) and that nothing the program executes names.
    static func uncovered(_ p: Program, goal: String, observation: String) -> [String] {
        let planText = executedText(p, observation: observation)
        var names = Set(quoted(goal).map { $0.lowercased() })
        let lines = observation.split(separator: "\n")
        let labels = Set(lines.dropFirst().flatMap { quoted(String($0)) }.map { $0.lowercased() })
        let header = lines.first.map { $0.lowercased() } ?? ""
        let words = goal.components(separatedBy: CharacterSet.alphanumerics.inverted.subtracting(CharacterSet(charactersIn: "-_"))).filter { !$0.isEmpty }
        for n in 1...3 where words.count >= n {
            for i in 0...(words.count - n) {
                let gram = words[i..<(i + n)].joined(separator: " ").lowercased()
                if gram.count >= 3, labels.contains(gram), !header.contains(gram) { names.insert(gram) }
            }
        }
        return names.filter { !$0.isEmpty && !planText.contains($0) }.sorted()
    }

    public static func quoted(_ text: String) -> [String] {
        let re = try! NSRegularExpression(pattern: #""([^"\n]{1,80})"|“([^”\n]{1,80})”|„([^“\n]{1,80})“"#)
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            (1...3).lazy.map { m.range(at: $0) }.first { $0.location != NSNotFound }.map { ns.substring(with: $0) }
        }
    }

    static func role(of ref: String, in observation: String) -> String? {
        let re = try! NSRegularExpression(pattern: "(?m)^\\s*" + NSRegularExpression.escapedPattern(for: ref) + " (AX[A-Za-z]+)")
        let ns = observation as NSString
        guard let m = re.firstMatch(in: observation, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    /// Digit runs with grouping separators removed ("7.006.561" → "7006561"), and with `parts` their pieces too.
    static func numbers(in text: String, parts: Bool) -> Set<String> {
        let re = try! NSRegularExpression(pattern: #"\d[\d., ]*\d|\d"#)
        let ns = text as NSString
        var out = Set<String>()
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let raw = ns.substring(with: m.range)
            out.insert(raw.filter(\.isNumber))
            if parts { for part in raw.split(whereSeparator: { !$0.isNumber }) { out.insert(String(part)) } }
        }
        return out
    }

    static func expectedValues(_ p: Program) -> [String] {
        func values(_ c: Condition?) -> [String] {
            switch c {
            case .valueEquals(_, let v)?: return [v]
            case .all(let cs)?: return cs.flatMap { values($0) }
            default: return []
            }
        }
        return p.steps.flatMap { values($0.expect) } + values(p.doneWhen)
    }

    /// FNV-1a of the program text: identifies a candidate in diagnostics without revealing it.
    public static func identifier(_ p: Program) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in PlanDSL.serialize(p).utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 16).leftPadded(16)
    }
}

private extension String {
    func leftPadded(_ n: Int) -> String { count >= n ? self : String(repeating: "0", count: n - count) + self }
}
