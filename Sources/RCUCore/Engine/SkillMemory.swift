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
}

/// Stores skills per app as JSON. Matching is a deterministic regex over the goal, so replay needs no model call.
public final class SkillMemory: @unchecked Sendable {
    private let directory: URL
    private let lock = NSLock()
    private var cache: [String: [Skill]] = [:]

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

    private func load(_ key: String) -> [Skill] {
        if let c = cache[key] { return c }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let skills = (try? Data(contentsOf: file(key))).flatMap { try? dec.decode([Skill].self, from: $0) } ?? []
        cache[key] = skills
        return skills
    }

    private func store(_ key: String, _ skills: [Skill]) {
        cache[key] = skills
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(skills) { try? data.write(to: file(key), options: .atomic) }
    }

    public static func normalize(_ s: String) -> String {
        canonical(s).lowercased()
    }

    /// The goal text as hosts vary it without changing its meaning: typographic quotes, spacing, final punctuation, and
    /// a leading "In TextEdit," that a host may drop when it passes the app separately. Case is kept.
    public static func canonical(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "[“”„«»]", with: "\"", options: .regularExpression)
            .replacingOccurrences(of: "[‘’‚]", with: "'", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " .!").union(.whitespacesAndNewlines))
        if let r = t.range(of: #"^(in|using|with|im|mit|in der app) [^,"]{1,40}, "#, options: [.regularExpression, .caseInsensitive]) {
            t.removeSubrange(r)
        }
        return t
    }

    /// Words a host may add when it rephrases a goal without changing what it asks for. Anything else (a negation, a
    /// different object) makes the goal a different task.
    static let fillerWords = ["exactly", "just", "please", "the", "a", "an", "simply", "also", "then", "both", "following", "precisely", "new"]

    /// Builds an anchored regex from a template like "set the foreground colour to {hex}". `loose` lets up to two filler
    /// words stand between any two template words.
    static func regex(for template: String, loose: Bool = false) -> (NSRegularExpression, [String])? {
        let norm = normalize(template)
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

    /// Parameters of `goal` under `template`, or nil when the goal does not fit the template.
    public static func extract(template: String, goal: String) -> [String: String]? {
        // The pattern is case-insensitive, so matching the canonical (not lowercased) goal keeps each value's case.
        let g = canonical(goal)
        let range = NSRange(g.startIndex..., in: g)
        var found: (NSRegularExpression, [String], NSTextCheckingResult)?
        for loose in [false, true] {
            if let (re, names) = regex(for: template, loose: loose), let m = re.firstMatch(in: g, range: range) { found = (re, names, m); break }
        }
        guard let (_, names, m) = found else { return nil }
        var params: [String: String] = [:]
        for (i, n) in names.enumerated() {
            if let r = Range(m.range(at: i + 1), in: g) { params[n] = String(g[r]) }
        }
        return params
    }

    /// The template for a verified goal, built from the goal itself: each planned parameter value found in the goal
    /// (as a whole word) becomes its placeholder; values not in the goal stay fixed. Nil unless extraction round-trips.
    /// `order` lists parameter names by first use in the program, so equal values (two "200"s) pair with their
    /// occurrences in the goal in the same order.
    public static func learnTemplate(goal: String, params: [String: String], order: [String] = []) -> (template: String, fixed: [String: String])? {
        var template = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        var fixed: [String: String] = [:]
        var used: [String: String] = [:]
        func rank(_ n: String) -> Int { order.firstIndex(of: n) ?? Int.max }
        for (name, value) in params.sorted(by: { ($0.value.count, -rank($0.key)) > ($1.value.count, -rank($1.key)) }) {
            let pattern = "(?<![\\p{L}\\p{N}{])" + NSRegularExpression.escapedPattern(for: value) + "(?![\\p{L}\\p{N}}])"
            guard !value.isEmpty, name.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil,
                  let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let m = re.firstMatch(in: template, range: NSRange(template.startIndex..., in: template)),
                  let r = Range(m.range, in: template) else {
                fixed[name] = value
                continue
            }
            template.replaceSubrange(r, with: "{\(name)}")
            used[name] = value
        }
        guard let extracted = extract(template: template, goal: goal), extracted.count == used.count,
              used.allSatisfy({ extracted[$0.key]?.caseInsensitiveCompare($0.value) == .orderedSame }) else { return nil }
        return (template, fixed)
    }

    /// The best skill for a goal, with parameters extracted from the goal text.
    public func match(goal: String, app: AppRef, language: String?) -> (Skill, [String: String])? {
        lock.withLock {
            for skill in load(Self.key(app)).sorted(by: { $0.successes > $1.successes }) {
                if let v = app.version, let sv = skill.appVersion, v != sv { continue }
                if let l = language, let sl = skill.language, l != sl { continue }
                if let params = Self.extract(template: skill.template, goal: goal) { return (skill, params) }
            }
            return nil
        }
    }

    public func save(_ skill: Skill) {
        lock.withLock {
            let key = Self.key(AppRef(name: skill.app, bundleId: skill.app, pid: 0))
            var skills = load(key).filter { $0.template.lowercased() != skill.template.lowercased() }
            skills.append(skill)
            store(key, skills)
        }
    }

    public func recordUse(_ id: String, app: AppRef, success: Bool) {
        lock.withLock {
            let key = Self.key(app)
            var skills = load(key)
            guard let i = skills.firstIndex(where: { $0.id == id }) else { return }
            skills[i].uses += 1
            if success { skills[i].successes += 1 }
            skills[i].lastUsed = Date()
            store(key, skills)
        }
    }

    public static let currentVersion = 2

    /// Marks a legacy skill as revalidated by a verified replay.
    public func markCurrent(_ id: String, app: AppRef) {
        lock.withLock {
            let key = Self.key(app)
            var skills = load(key)
            guard let i = skills.firstIndex(where: { $0.id == id }) else { return }
            skills[i].version = Self.currentVersion
            store(key, skills)
        }
    }

    public func invalidate(_ id: String, app: AppRef) {
        lock.withLock {
            let key = Self.key(app)
            store(key, load(key).filter { $0.id != id })
        }
    }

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
                let skills = load(key)
                let kept = skills.filter { $0.id != idOrTemplate && $0.template.lowercased() != idOrTemplate.lowercased() }
                removed += skills.count - kept.count
                if kept.count != skills.count { store(key, kept) }
            }
            return removed
        }
    }
}
