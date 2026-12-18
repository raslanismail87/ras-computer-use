import Foundation

/// A verified program remembered as a parameterized skill.
public struct Skill: Codable, Sendable {
    public var id: String
    public var app: String
    public var appVersion: String?
    public var language: String?
    public var template: String
    public var program: Program
    public var fingerprints: [Int: Fingerprint]
    public var uses: Int
    public var successes: Int
    public var created: Date
    public var lastUsed: Date
    /// Nil for skills learned before outcome contracts: they are replayed only when their check proves an outcome.
    public var version: Int?
    /// Replays in a row that did not end in a verified outcome (nil after one that did).
    public var failedReplays: Int?
    /// Content-addressed digest covering app, version, language, template, steps, handlers, doneWhen, and fingerprints.
    public var canonicalHash: String? = nil
    /// Verified run counts keyed by ordered branch signature (e.g. `"main"`).
    public var verifiedBranches: [String: Int]? = nil

    /// A demoted skill is neither replayed nor offered as a procedure until a verified run teaches its template again.
    public var demoted: Bool { (failedReplays ?? 0) >= SkillMemory.demotedAfter }

    public var eligibilityTier: ProcedureEligibility.Tier {
        ProcedureEligibility.skillTier(self)
    }

    public func computedHash() -> String {
        ProcedureEligibility.skillDigest(
            app: app, appVersion: appVersion, language: language,
            template: template, program: program, fingerprints: fingerprints
        )
    }
}

/// Stores skills per app as JSON. Matching is a deterministic regex over the goal, so replay needs no model call.
public final class SkillMemory: @unchecked Sendable {
    private let store: LockedJSONStore<[Skill]>

    public init(directory: String) {
        self.store = LockedJSONStore<[Skill]>(directory: directory)
    }

    /// One per-user location shared by every host (Claude Code and Codex learn from each other's runs).
    public static var defaultDirectory: String {
        let env = ProcessInfo.processInfo.environment
        if let d = env["RCU_SKILLS_DIR"], !d.isEmpty { return d }
        return NSHomeDirectory() + "/Library/Application Support/ras-computer-use/skills"
    }

    static func key(_ app: AppRef) -> String { (app.bundleId ?? app.name).replacingOccurrences(of: "/", with: "_") }

    private static func sanitize(_ skill: Skill) -> Skill {
        var s = skill
        // Strip transient export metadata excluded from the skill digest so persisted skills cannot promote macros (R5-04).
        s.program.exportedMacros = []
        let expected = s.computedHash()
        if let stored = s.canonicalHash, stored != expected {
            // Persisted skill was altered relative to its recorded canonical digest; reset reputation (R2-21, R3-04).
            s.successes = 0
            s.verifiedBranches = nil
            s.canonicalHash = expected
        }
        return s
    }

    private static let filenamePlaceholderRegex = try! NSRegularExpression(pattern: #"\{[A-Za-z_][A-Za-z0-9_]*:name\}"#)
    private static let barePlaceholderRegex = try! NSRegularExpression(pattern: #"^\{[A-Za-z_][A-Za-z0-9_]*\}$"#)

    /// True when a stored skill contains a malformed target role (e.g. `""` or `"/"`) or a target label relying on
    /// a legacy regex-matched parameter placeholder without explicit literal-identity flags (`{param:name}` without
    /// `literalLabel` + `literalItem` on non-window targets, or pre-v3 bare `{param}` without `literalLabel`, or
    /// without `literalItem` on list-item-capable/unspecified roles — R19-03, R20-03, R20-04).
    static func hasLegacyParameterTarget(_ skill: Skill) -> Bool {
        let isLegacyVersion = (skill.version ?? 0) < Self.currentVersion
        return skill.program.hasTarget { t in
            let baseRole: String?
            if let role = t.role {
                guard let first = role.split(separator: "/", maxSplits: 1).first,
                      !first.isEmpty,
                      first == first.trimmingCharacters(in: .whitespaces) else {
                    return true
                }
                baseRole = String(first)
            } else {
                baseRole = nil
            }
            guard let label = t.label, label.contains("{") else { return false }
            let range = NSRange(label.startIndex..., in: label)
            if filenamePlaceholderRegex.firstMatch(in: label, range: range) != nil {
                let isWindow = baseRole.map { Resolver.windowKinds.contains($0) } ?? false
                return isWindow ? !t.literalLabel : !(t.literalLabel && t.literalItem)
            }
            if isLegacyVersion, barePlaceholderRegex.firstMatch(in: label, range: range) != nil {
                if !t.literalLabel { return true }
                if baseRole.map(Resolver.isListItemCapableRole) ?? true {
                    return !t.literalItem
                }
            }
            return false
        }
    }

    /// True when a persisted skill carries neither a `sealedOrigin` nor a legacy unpinned parameter-name target (R16-01, R19-03).
    static func isValidStored(_ skill: Skill) -> Bool {
        skill.program.sealedOrigin == nil && !hasLegacyParameterTarget(skill)
    }

    private func load(_ key: String) -> [Skill] {
        // Reject persisted skills carrying `sealedOrigin` or legacy unpinned parameter-name targets (R16-01, R19-03).
        store.load(key, defaultValue: { [] }).compactMap { Self.isValidStored($0) ? Self.sanitize($0) : nil }
    }

    public static func normalize(_ s: String, appNames: [String]? = nil) -> String {
        canonical(s, appNames: appNames).lowercased()
    }

    /// The names a goal may call `app` by.
    public static func names(of app: AppRef) -> [String] { [app.name] + (app.bundleId.map { [$0] } ?? []) }

    static let leadingClause = try! NSRegularExpression(pattern: #"^(?:in der app|in|using|with|im|mit) ([^,"]{1,40}), "#, options: [.caseInsensitive])

    /// Whether the words of a leading clause name the app ("TextEdit", "the TextEdit app", "der App TextEdit").
    static func namesApp(_ words: String, _ appNames: [String]) -> Bool {
        func bare(_ s: String) -> String {
            var w = s.lowercased().split(separator: " ").filter { !["the", "app", "application", "der", "die"].contains($0) }.joined(separator: " ")
            if w.hasSuffix(".app") { w.removeLast(4) }
            return w
        }
        let w = bare(words)
        return appNames.contains { !$0.isEmpty && ($0.lowercased() == words.lowercased() || !w.isEmpty && bare($0) == w) }
    }

    /// The goal text as hosts vary it without changing its meaning: typographic quotes, spacing, final punctuation, and
    /// a leading "In TextEdit," that a host may drop when it passes the app separately. Case is kept. A leading clause
    /// that names something else ("In cell B2,", "In Downloads,") is part of the task and stays; with `appNames` nil
    /// the app is unknown and any leading clause is taken to name it.
    public static func canonical(_ s: String, appNames: [String]? = nil) -> String {
        var t = s.replacingOccurrences(of: "[“”„«»]", with: "\"", options: .regularExpression)
            .replacingOccurrences(of: "[‘’‚]", with: "'", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " .!").union(.whitespacesAndNewlines))
        if let m = leadingClause.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)), let r = Range(m.range, in: t),
           let words = Range(m.range(at: 1), in: t), appNames.map({ namesApp(String(t[words]), $0) }) ?? true {
            t.removeSubrange(r)
        }
        return t
    }

    /// Words a host may add when it rephrases a goal without changing what it asks for. Anything else (a negation, a
    /// different object) makes the goal a different task.
    static let fillerWords = ["exactly", "just", "please", "the", "a", "an", "simply", "also", "then", "both", "following", "precisely", "new"]

    private final class RegexCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (NSRegularExpression, [String])?] = [:]

        func get(_ key: String, build: () -> (NSRegularExpression, [String])?) -> (NSRegularExpression, [String])? {
            if let hit = lock.withLock({ entries[key] }) { return hit }
            let built = build()
            lock.withLock {
                if entries.count >= 256 { entries.removeAll(keepingCapacity: true) }
                entries[key] = built
            }
            return built
        }
    }

    private static let regexCache = RegexCache()

    /// Builds an anchored regex from a template like "set the foreground colour to {hex}". `loose` lets up to two filler
    /// words stand between any two template words. Compiled patterns are cached for fast repeated skill matching.
    static func regex(for template: String, loose: Bool = false, appNames: [String]? = nil) -> (NSRegularExpression, [String])? {
        let norm = normalize(template, appNames: appNames)
        let cacheKey = (loose ? "1|" : "0|") + norm
        return regexCache.get(cacheKey) {
            func literal(_ text: String) -> String {
                guard loose else { return NSRegularExpression.escapedPattern(for: text) }
                let gap = "\\s+(?:(?:" + fillerWords.joined(separator: "|") + ")\\s+){0,2}"
                return text.components(separatedBy: " ").map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: gap)
            }
            var pattern = "^"
            var names: [String] = []
            var rest = Substring(norm)
            while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
                var before = String(rest[..<open])
                var after = rest[rest.index(after: close)...]
                // A quoted placeholder ("{label}") also matches its value without the quotes: planners drop them when they
                // restate a goal as a procedure call.
                let quoted = before.hasSuffix("\"") && after.hasPrefix("\"")
                if quoted {
                    before.removeLast()
                    after = after.dropFirst()
                }
                pattern += literal(before)
                let name = String(rest[rest.index(after: open)..<close])
                guard name.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil else { return nil }
                names.append(name)
                pattern += quoted ? "\"?(.+?)\"?" : "(.+?)"
                rest = after
            }
            pattern += literal(String(rest)) + "$"
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
            return (re, names)
        }
    }

    /// Parameters of `goal` under `template`, or nil when the goal does not fit the template.
    public static func extract(template: String, goal: String, appNames: [String]? = nil) -> [String: String]? {
        // The pattern is case-insensitive, so matching the canonical (not lowercased) goal keeps each value's case.
        let g = canonical(goal, appNames: appNames)
        let range = NSRange(g.startIndex..., in: g)
        var found: (NSRegularExpression, [String], NSTextCheckingResult)?
        for loose in [false, true] {
            if let (re, names) = regex(for: template, loose: loose, appNames: appNames), let m = re.firstMatch(in: g, range: range) { found = (re, names, m); break }
        }
        guard let (_, names, m) = found else { return nil }
        var params: [String: String] = [:]
        for (i, n) in names.enumerated() {
            guard let r = Range(m.range(at: i + 1), in: g) else { return nil }
            let value = String(g[r])
            // A value the goal quotes ends at its closing quote. Any other value ends where the template goes on, and
            // one that runs on into further instructions has swallowed work the template does not do.
            let inQuotes = r.lowerBound > g.startIndex && r.upperBound < g.endIndex && "\"'".contains(g[g.index(before: r.lowerBound)])
                && g[r.upperBound] == g[g.index(before: r.lowerBound)]
            let isQuote = value.count >= 2 && value.hasPrefix("\"") && value.hasSuffix("\"") && !value.dropFirst().dropLast().contains("\"")
            if !isQuote, value.contains("\"") || !inQuotes && carriesInstruction(value) { return nil }
            // A number joined to another by an operator is a calculation, not a value ("5678 minus 91").
            if !inQuotes, !isQuote, Self.calculation.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil { return nil }
            // Repeated occurrences of the same placeholder must agree with the first capture (R18-03).
            if let prev = params[n], prev != value { return nil }
            params[n] = value
        }
        return params
    }

    /// A whole value that is numbers joined by operators. A dash or slash counts only between spaces: without them it
    /// joins the parts of a date, a range or a name.
    static let calculation = try! NSRegularExpression(
        pattern: #"^\s*[-+]?\d[\d.,]*(?:\s*(?:[+*×÷^]|\s[-/–]\s|\b(?:plus|minus|times|multiplied by|divided by|over|to the power of|mal|geteilt durch|hoch)\b)\s*[-+]?\d[\d.,]*)+\s*$"#,
        options: [.caseInsensitive])

    static let instructionVerbs = "save|make|set|export|close|open|type|write|click|press|hit|tap|select|choose|pick|rename|delete|remove|add|insert|create|copy"
        + "|paste|move|drag|change|apply|format|print|send|share|quit|switch|turn|enable|disable|check|uncheck|fill|enter|replace|find|search|sort"
        + "|filter|resize|crop|rotate|draw|undo|redo|put|name|call|show|hide|go|run|start|stop|use|do|bold|italici[sz]e|underline|highlight|cent(?:er|re)"
        + "|align|duplicate|email|upload|download|tag|zoom|scroll|attach|merge|clear|reset|convert|import|speicher\\w*|sicher\\w*|mach\\w*|setz\\w*"
        + "|stell\\w*|exportier\\w*|schließ\\w*|öffne\\w*|tipp\\w*|schreib\\w*|klick\\w*|drück\\w*|wähl\\w*|benenn\\w*|lösch\\w*|entfern\\w*"
        + "|füg\\w*|erstell\\w*|kopier\\w*|verschieb\\w*|änder\\w*|druck\\w*"

    /// Joints after which a value has turned into another instruction. Each alone is enough, whatever the words
    /// around it: a word that orders steps ("… and then …", "… then …", "… after that …", "…, finally …"); a
    /// semicolon; a conjunction or comma followed by a word and its object ("… and bold it", "…, underline the
    /// title"); a conjunction or comma followed by a verb of the interface ("… and hit Return").
    static let instructionJoint = try! NSRegularExpression(
        pattern: "(?<![\\p{L}\\p{N}])(?:then|after that|afterwards|dann|danach|anschließend)\\s+\\S"
            + "|;|,\\s*(?:(?:and|und)\\s+)?(?:then|next|finally|afterwards|dann|danach)(?![\\p{L}\\p{N}])"
            + "|(?:,\\s*|&\\s+|(?<![\\p{L}\\p{N}])(?:and|und|sowie|next|finally)\\s+)(?:(?:and|also|und|auch)\\s+)*"
            + "(?:[\\p{L}\\-]+\\s+(?:it|them|the|this|that|these|those|its|their|all|es|sie|ihn|den|die|das|dem|diese[mnrs]?|alle)|(?:" + instructionVerbs + "))(?![\\p{L}\\p{N}])",
        options: [.caseInsensitive])

    /// Whether a captured value reads on into further work: an instruction joint, or a new sentence. Doubt counts as
    /// yes: a goal that is not matched is planned, one matched wrongly has its extra work typed in as text.
    static func carriesInstruction(_ value: String) -> Bool {
        instructionJoint.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
            || value.range(of: #"[.!?]\s+\p{Lu}"#, options: .regularExpression) != nil
    }

    /// The template for a verified goal, built from the goal itself: each planned parameter value found in the goal
    /// (as a whole word) becomes its placeholder, and placeholders already written in an explicit `act` template
    /// (`template: Export to {path}`) stay parameterized; values not in the goal stay fixed. Nil unless extraction
    /// round-trips. `order` lists parameter names by first use in the program, so equal values (two "200"s) pair with
    /// their occurrences in the goal in the same order.
    private static let maxTemplateSampleBytes = 4_096

    public static func learnTemplate(goal: String, params: [String: String], order: [String] = [], appNames: [String]? = nil) -> (template: String, fixed: [String: String])? {
        learnTemplateWithBindings(goal: goal, params: params, order: order, appNames: appNames).map { ($0.template, $0.fixed) }
    }

    /// Variant of `learnTemplate` returning the validated `extracted` bindings reproduced from the sample goal (so
    /// explicit parameterized templates like `template: Rename to {value}` can verify candidate resolution without
    /// pulling in transient `request.inputs` — R17-02, R17-04).
    static func learnTemplateWithBindings(
        goal: String,
        params: [String: String],
        order: [String] = [],
        appNames: [String]? = nil
    ) -> (template: String, fixed: [String: String], extracted: [String: String])? {
        var template = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !template.isEmpty, template.utf8.count <= maxTemplateSampleBytes else { return nil }
        var fixed: [String: String] = [:]
        var used: [String: String] = [:]
        var alreadyParameterized = false
        func rank(_ n: String) -> Int { order.firstIndex(of: n) ?? Int.max }
        for (name, value) in params.sorted(by: { ($0.value.count, -rank($0.key)) > ($1.value.count, -rank($1.key)) }) {
            guard !value.isEmpty, name.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil else {
                fixed[name] = value
                continue
            }
            let placeholder = "{\(name)}"
            if template.contains(placeholder) {
                used[name] = value
                alreadyParameterized = true
                continue
            }
            let pattern = "(?<![\\p{L}\\p{N}{])" + NSRegularExpression.escapedPattern(for: value) + "(?![\\p{L}\\p{N}}])"
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let m = re.firstMatch(in: template, range: NSRange(template.startIndex..., in: template)),
                  let r = Range(m.range, in: template) else {
                fixed[name] = value
                continue
            }
            template.replaceSubrange(r, with: placeholder)
            used[name] = value
        }
        let sampleGoal: String
        if alreadyParameterized {
            var budget = Program.SubstitutionBudget(remaining: maxTemplateSampleBytes)
            // Expand with sealed `data: used` under `maxTemplateSampleBytes` so oversized values or `{=...}` cannot
            // blow up memory or evaluate during template learning (R17-02).
            sampleGoal = Program.substituteBounded(template, [:], data: used, budget: &budget)
            if budget.exceeded { return nil }
        } else {
            sampleGoal = goal
        }
        guard let extracted = extract(template: template, goal: sampleGoal, appNames: appNames), extracted.count == used.count,
              used.allSatisfy({ extracted[$0.key]?.caseInsensitiveCompare($0.value) == .orderedSame }) else { return nil }
        return (template, fixed, extracted)
    }

    /// The best skill for a goal, with parameters extracted from the goal text. Demoted skills are passed over.
    public func match(goal: String, app: AppRef, language: String?) -> (Skill, [String: String])? {
        for skill in Self.ranked(load(Self.key(app))) {
            if let v = app.version, let sv = skill.appVersion, v != sv { continue }
            if let l = language, let sl = skill.language, l != sl { continue }
            if let params = Self.extract(template: skill.template, goal: goal, appNames: Self.names(of: app)) { return (skill, params) }
        }
        return nil
    }

    /// Direct template-name match for parameterized zero-LLM `call "<template>"` invocations whose `{param}` values
    /// are supplied in `inputs` (e.g. `call "Export to {path}"` with `inputs: {"path": "/tmp/out.png"}`).
    public func matchTemplate(_ templateQuery: String, inputs: [String: String], app: AppRef, language: String?) -> (Skill, [String: String])? {
        let appNames = Self.names(of: app)
        let wanted = Self.normalize(templateQuery, appNames: appNames)
        guard !wanted.isEmpty else { return nil }
        for skill in Self.ranked(load(Self.key(app))) {
            if let v = app.version, let sv = skill.appVersion, v != sv { continue }
            if let l = language, let sl = skill.language, l != sl { continue }
            guard Self.normalize(skill.template, appNames: appNames) == wanted else { continue }
            guard let (_, names) = Self.regex(for: skill.template, loose: false, appNames: appNames) else { continue }
            var bound: [String: String] = [:]
            var allBound = true
            for name in names {
                if let val = inputs[name], !val.isEmpty {
                    bound[name] = val
                } else if let def = skill.program.params[name], !def.isEmpty {
                    bound[name] = def
                } else {
                    allBound = false
                    break
                }
            }
            if allBound { return (skill, bound) }
        }
        return nil
    }

    /// Stores a skill a verified run taught. When an existing non-demoted skill has the exact same template,
    /// app version, and canonical hash, increments its verified count and merges branch evidence so distinct runs
    /// promote it from `.candidate` to `.verified`. Any semantic change resets reputation (never inherited).
    public func save(_ skill: Skill) {
        guard Self.isValidStored(skill) else { return }
        let app = AppRef(name: skill.app, bundleId: skill.app, pid: 0)
        let key = Self.key(app)
        var stamped = skill
        let incomingHash = stamped.computedHash()
        let suppliedMismatch = skill.canonicalHash != nil && skill.canonicalHash != incomingHash
        if suppliedMismatch {
            // Reset any inherited successes/branches when a caller modifies a skill without matching its digest (R2-21).
            stamped.successes = 0
            stamped.verifiedBranches = nil
        }
        stamped.canonicalHash = incomingHash
        store.modify(key, defaultValue: { [] }) { skills in
            skills = skills.compactMap { Self.isValidStored($0) ? Self.sanitize($0) : nil }
            var merged = stamped
            if let existing = skills.first(where: { $0.template.lowercased() == stamped.template.lowercased() }) {
                if !existing.demoted,
                   existing.appVersion == stamped.appVersion,
                   existing.computedHash() == incomingHash {
                    merged.id = existing.id
                    merged.created = existing.created
                    merged.uses = existing.uses + max(1, stamped.uses)
                    merged.successes = existing.successes + max(0, stamped.successes)
                    merged.lastUsed = max(existing.lastUsed, stamped.lastUsed)
                    merged.failedReplays = nil
                    var branches = existing.verifiedBranches ?? [:]
                    if let incomingBranches = stamped.verifiedBranches, !incomingBranches.isEmpty {
                        for (k, v) in incomingBranches { branches[k, default: 0] += v }
                    } else if stamped.successes > 0 {
                        branches[ProcedureEligibility.defaultBranch, default: 0] += stamped.successes
                    }
                    merged.verifiedBranches = branches.isEmpty ? nil : branches
                } else if existing.computedHash() != incomingHash, !suppliedMismatch {
                    // Semantic replacement of an existing skill: never inherit or jump past 1 verified run (R2-21).
                    let capped = min(1, max(0, stamped.successes))
                    merged.successes = capped
                    if var branches = stamped.verifiedBranches {
                        for k in branches.keys { branches[k] = min(capped, max(0, branches[k] ?? 0)) }
                        let filtered = branches.filter { $0.value > 0 }
                        merged.verifiedBranches = filtered.isEmpty ? nil : filtered
                    }
                }
            }
            skills = skills.filter { old in
                old.template.lowercased() != stamped.template.lowercased()
                    && !((old.failedReplays ?? 0) > 0 && Self.extract(template: old.template, goal: stamped.template, appNames: Self.names(of: app)) != nil)
            }
            skills.append(merged)
            return (true, ())
        }
    }

    /// Failed replays in a row after which a skill is demoted.
    public static let demotedAfter = 2

    /// Skills that may be replayed, the most trustworthy first: those whose last replay held before those that failed
    /// once, then by verified uses.
    static func ranked(_ skills: [Skill]) -> [Skill] {
        skills.filter { !$0.demoted }.sorted { a, b in
            let fa = a.failedReplays ?? 0, fb = b.failedReplays ?? 0
            return fa != fb ? fa < fb : a.successes > b.successes
        }
    }

    /// Records a use of a skill. `success` is a verified outcome; it also clears earlier failed replays. A use without
    /// one only counts: the caller may have stopped for a confirmation, for the person at the Mac or for a
    /// cancellation, none of which says anything about the skill (`recordFailedReplay` says that a replay failed).
    public func recordUse(_ id: String, app: AppRef, success: Bool, branch: String = ProcedureEligibility.defaultBranch,
                          expectedHash: String? = nil) {
        update(id, app: app, expectedHash: expectedHash) { skill in
            skill.uses += 1
            if success {
                skill.successes += 1
                skill.failedReplays = nil
                var branches = skill.verifiedBranches ?? [:]
                branches[branch, default: 0] += 1
                skill.verifiedBranches = branches
            }
            skill.lastUsed = Date()
        }
    }

    /// Records a replay that ran to its end and failed verification, and demotes the skill: replaying it first again
    /// would only repeat that.
    public func recordFailedReplay(_ id: String, app: AppRef, expectedHash: String? = nil) {
        update(id, app: app, expectedHash: expectedHash) { skill in
            skill.uses += 1
            skill.failedReplays = Self.demotedAfter
            skill.lastUsed = Date()
        }
    }

    private func update(_ id: String, app: AppRef, expectedHash: String? = nil, _ change: (inout Skill) -> Void) {
        let key = Self.key(app)
        store.modify(key, defaultValue: { [] }) { skills in
            skills = skills.compactMap { Self.isValidStored($0) ? Self.sanitize($0) : nil }
            guard let i = skills.firstIndex(where: { $0.id == id }) else { return (false, ()) }
            // Refuse applying an in-flight replay outcome to a skill whose body was edited concurrently (R4-04).
            if let expectedHash, skills[i].computedHash() != expectedHash { return (false, ()) }
            change(&skills[i])
            return (true, ())
        }
    }

    public static let currentVersion = 3

    /// Marks a legacy skill as revalidated by a verified replay.
    public func markCurrent(_ id: String, app: AppRef, expectedHash: String? = nil) {
        update(id, app: app, expectedHash: expectedHash) { $0.version = Self.currentVersion }
    }

    /// Removes a skill.
    public func invalidate(_ id: String, app: AppRef) {
        let key = Self.key(app)
        store.modify(key, defaultValue: { [] }) { skills in
            skills.removeAll { $0.id == id }
            return (true, ())
        }
    }

    /// Records a replay that could not be carried out (a recorded element was not there). Something may only have
    /// been in the way this once (an open dialog, a blocked window), so the skill is kept and tried again another time;
    /// a second such failure in a row demotes it. A verified run of the same goal replaces it either way. The skill
    /// stays matchable, so the caller must keep it out of the run that saw it fail.
    public func recordGuardFailure(_ id: String, app: AppRef, expectedHash: String? = nil) {
        update(id, app: app, expectedHash: expectedHash) { skill in
            skill.uses += 1
            skill.failedReplays = (skill.failedReplays ?? 0) + 1
            skill.lastUsed = Date()
        }
    }

    /// The skills of exactly this app that a plan may call, the most trustworthy first. Demoted ones are left out,
    /// and so are those of apps whose identifier merely contains this one's.
    public func procedures(for app: AppRef) -> [Skill] {
        Self.ranked(load(Self.key(app)))
    }

    /// Every stored skill, or those of the apps whose key contains `app` (a search, as the `skills` command offers
    /// it). Demoted skills are listed too (`Skill.demoted`), so they can be shown and forgotten; `procedures(for:)`
    /// and `match` are what leave them out.
    public func list(app: String? = nil) -> [Skill] {
        store.listKeys()
            .filter { app == nil || $0.localizedCaseInsensitiveContains(app!) }
            .flatMap { load($0) }
    }

    @discardableResult
    public func forget(_ idOrTemplate: String) -> Int {
        var removed = 0
        for key in store.listKeys() {
            removed += store.modify(key, defaultValue: { [] }) { skills in
                let before = skills.count
                skills.removeAll { $0.id == idOrTemplate || $0.template.lowercased() == idOrTemplate.lowercased() }
                let delta = before - skills.count
                return (delta > 0, delta)
            }
        }
        return removed
    }
}
