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

    /// A demoted skill is neither replayed nor offered as a procedure until a verified run teaches its template again.
    public var demoted: Bool { (failedReplays ?? 0) >= SkillMemory.demotedAfter }
}

/// Stores skills per app as JSON. Matching is a deterministic regex over the goal, so replay needs no model call.
public final class SkillMemory: @unchecked Sendable {
    private let directory: URL
    private let lock = NSLock()
    /// Each app's skills with the stamp of the file they were read from: other processes (another host's server, the
    /// `skills` command) write the same files.
    private var cache: [String: (skills: [Skill], stamp: FileStamp?)] = [:]

    struct FileStamp: Equatable {
        var modified: Date?
        var size: Int?
        var inode: Int?
    }

    public init(directory: String) {
        self.directory = URL(fileURLWithPath: directory)
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    /// One per-user location shared by every host (Claude Code and Codex learn from each other's runs).
    public static var defaultDirectory: String {
        let env = ProcessInfo.processInfo.environment
        if let d = env["RCU_SKILLS_DIR"], !d.isEmpty { return d }
        return NSHomeDirectory() + "/Library/Application Support/ras-computer-use/skills"
    }

    static func key(_ app: AppRef) -> String { (app.bundleId ?? app.name).replacingOccurrences(of: "/", with: "_") }

    private func file(_ key: String) -> URL { directory.appendingPathComponent(key + ".json") }

    private func stamp(_ key: String) -> FileStamp? { stamp(at: file(key)) }

    private func stamp(at url: URL) -> FileStamp? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return FileStamp(modified: a[.modificationDate] as? Date, size: (a[.size] as? NSNumber)?.intValue,
                         inode: (a[.systemFileNumber] as? NSNumber)?.intValue)
    }

    private func load(_ key: String) -> [Skill] {
        let current = stamp(key)
        if let c = cache[key], c.stamp == current { return c.skills }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let skills = (try? Data(contentsOf: file(key))).flatMap { try? dec.decode([Skill].self, from: $0) } ?? []
        cache[key] = (skills, current)
        return skills
    }

    private func store(_ key: String, _ skills: [Skill]) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        // The stamp is read from the new file before it replaces the old one (a rename keeps inode, size and date), so
        // it is this write's even if another writer renames its own file right after. A write that fails leaves the
        // file as it was, and the next load reads that again.
        let temp = directory.appendingPathComponent(".\(key).\(UUID().uuidString).tmp")
        guard let data = try? enc.encode(skills), (try? data.write(to: temp)) != nil else {
            cache[key] = nil
            return
        }
        let written = stamp(at: temp)
        guard rename(temp.path, file(key).path) == 0 else {
            try? FileManager.default.removeItem(at: temp)
            cache[key] = nil
            return
        }
        cache[key] = (skills, written)
    }

    /// Runs a read-modify-write of `key`'s file under an advisory lock that every process using this directory takes,
    /// so one process's change is not lost to another's write of the list it read before. `flock` waits in the
    /// kernel; holders keep the lock only for one read and one write, and it is released if the process ends.
    private func exclusive<T>(_ key: String, _ body: () -> T) -> T {
        let fd = open(directory.appendingPathComponent("." + key + ".lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        var locked = false
        if fd >= 0 {
            var r: Int32
            repeat { r = flock(fd, LOCK_EX) } while r != 0 && errno == EINTR
            locked = r == 0
        }
        defer {
            if locked { flock(fd, LOCK_UN) }
            if fd >= 0 { close(fd) }
        }
        return body()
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
            guard let r = Range(m.range(at: i + 1), in: g) else { continue }
            let value = String(g[r])
            // A value the goal quotes ends at its closing quote. Any other value ends where the template goes on, and
            // one that runs on into further instructions has swallowed work the template does not do.
            let inQuotes = r.lowerBound > g.startIndex && r.upperBound < g.endIndex && "\"'".contains(g[g.index(before: r.lowerBound)])
                && g[r.upperBound] == g[g.index(before: r.lowerBound)]
            let isQuote = value.count >= 2 && value.hasPrefix("\"") && value.hasSuffix("\"") && !value.dropFirst().dropLast().contains("\"")
            if !isQuote, value.contains("\"") || !inQuotes && carriesInstruction(value) { return nil }
            // A number joined to another by an operator is a calculation, not a value ("5678 minus 91").
            if !inQuotes, !isQuote, Self.calculation.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil { return nil }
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
    public static func learnTemplate(goal: String, params: [String: String], order: [String] = [], appNames: [String]? = nil) -> (template: String, fixed: [String: String])? {
        var template = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !template.isEmpty else { return nil }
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
        let sampleGoal = alreadyParameterized ? Program.substitute(template, used) : goal
        guard let extracted = extract(template: template, goal: sampleGoal, appNames: appNames), extracted.count == used.count,
              used.allSatisfy({ extracted[$0.key]?.caseInsensitiveCompare($0.value) == .orderedSame }) else { return nil }
        return (template, fixed)
    }

    /// Builds and verifies a reusable template for an explicit `act` program whose outcome was proven.
    /// Returns nil unless the program carries a non-generic `template:` whose placeholders round-trip cleanly.
    public static func learnExplicitTemplate(program: Program, inputs: [String: String] = [:], appNames: [String]? = nil) -> (template: String, fixed: [String: String])? {
        guard let raw = program.template?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, raw.lowercased() != "act" else { return nil }
        let combined = program.params.merging(inputs) { _, input in input }
        return learnTemplate(goal: raw, params: combined, appNames: appNames)
    }

    /// The best skill for a goal, with parameters extracted from the goal text. Demoted skills are passed over.
    public func match(goal: String, app: AppRef, language: String?) -> (Skill, [String: String])? {
        lock.withLock {
            for skill in Self.ranked(load(Self.key(app))) {
                if let v = app.version, let sv = skill.appVersion, v != sv { continue }
                if let l = language, let sl = skill.language, l != sl { continue }
                if let params = Self.extract(template: skill.template, goal: goal, appNames: Self.names(of: app)) { return (skill, params) }
            }
            return nil
        }
    }

    /// Direct template-name match for parameterized zero-LLM `call "<template>"` invocations whose `{param}` values
    /// are supplied in `inputs` (e.g. `call "Export to {path}"` with `inputs: {"path": "/tmp/out.png"}`).
    public func matchTemplate(_ templateQuery: String, inputs: [String: String], app: AppRef, language: String?) -> (Skill, [String: String])? {
        let appNames = Self.names(of: app)
        let wanted = Self.normalize(templateQuery, appNames: appNames)
        guard !wanted.isEmpty else { return nil }
        return lock.withLock {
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
    }

    /// Stores a skill a verified run taught. It takes the place of the skill with the same template, and of any skill
    /// that failed its last replay and covers the same goal: the new run is how that goal is done now.
    public func save(_ skill: Skill) {
        lock.withLock {
            let app = AppRef(name: skill.app, bundleId: skill.app, pid: 0)
            let key = Self.key(app)
            exclusive(key) {
                var skills = load(key).filter { old in
                    old.template.lowercased() != skill.template.lowercased()
                        && !((old.failedReplays ?? 0) > 0 && Self.extract(template: old.template, goal: skill.template, appNames: Self.names(of: app)) != nil)
                }
                skills.append(skill)
                store(key, skills)
            }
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
    public func recordUse(_ id: String, app: AppRef, success: Bool) {
        update(id, app: app) { skill in
            skill.uses += 1
            if success {
                skill.successes += 1
                skill.failedReplays = nil
            }
            skill.lastUsed = Date()
        }
    }

    /// Records a replay that ran to its end and failed verification, and demotes the skill: replaying it first again
    /// would only repeat that.
    public func recordFailedReplay(_ id: String, app: AppRef) {
        update(id, app: app) { skill in
            skill.uses += 1
            skill.failedReplays = Self.demotedAfter
            skill.lastUsed = Date()
        }
    }

    private func update(_ id: String, app: AppRef, _ change: (inout Skill) -> Void) {
        lock.withLock {
            let key = Self.key(app)
            exclusive(key) {
                var skills = load(key)
                guard let i = skills.firstIndex(where: { $0.id == id }) else { return }
                change(&skills[i])
                store(key, skills)
            }
        }
    }

    public static let currentVersion = 2

    /// Marks a legacy skill as revalidated by a verified replay.
    public func markCurrent(_ id: String, app: AppRef) {
        update(id, app: app) { $0.version = Self.currentVersion }
    }

    /// Removes a skill.
    public func invalidate(_ id: String, app: AppRef) {
        lock.withLock {
            let key = Self.key(app)
            exclusive(key) { store(key, load(key).filter { $0.id != id }) }
        }
    }

    /// Records a replay that could not be carried out (a recorded element was not there). Something may only have
    /// been in the way this once (an open dialog, a blocked window), so the skill is kept and tried again another time;
    /// a second such failure in a row demotes it. A verified run of the same goal replaces it either way. The skill
    /// stays matchable, so the caller must keep it out of the run that saw it fail.
    public func recordGuardFailure(_ id: String, app: AppRef) {
        update(id, app: app) { skill in
            skill.uses += 1
            skill.failedReplays = (skill.failedReplays ?? 0) + 1
            skill.lastUsed = Date()
        }
    }

    /// The skills of exactly this app that a plan may call, the most trustworthy first. Demoted ones are left out,
    /// and so are those of apps whose identifier merely contains this one's.
    public func procedures(for app: AppRef) -> [Skill] {
        lock.withLock { Self.ranked(load(Self.key(app))) }
    }

    /// Every stored skill, or those of the apps whose key contains `app` (a search, as the `skills` command offers
    /// it). Demoted skills are listed too (`Skill.demoted`), so they can be shown and forgotten; `procedures(for:)`
    /// and `match` are what leave them out.
    public func list(app: String? = nil) -> [Skill] {
        lock.withLock {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            let keys = files.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }
            return keys.filter { app == nil || $0.localizedCaseInsensitiveContains(app!) }.flatMap { load($0) }
        }
    }

    @discardableResult
    public func forget(_ idOrTemplate: String) -> Int {
        lock.withLock {
            var removed = 0
            let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            for f in files where f.hasSuffix(".json") {
                let key = String(f.dropLast(5))
                removed += exclusive(key) {
                    let skills = load(key)
                    let kept = skills.filter { $0.id != idOrTemplate && $0.template.lowercased() != idOrTemplate.lowercased() }
                    if kept.count != skills.count { store(key, kept) }
                    return skills.count - kept.count
                }
            }
            return removed
        }
    }
}
