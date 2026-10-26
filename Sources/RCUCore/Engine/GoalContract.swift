import Foundation

/// What must hold for a goal to be done, fixed before any plan is accepted. Plans may add checks and change the
/// procedure, but they cannot replace these obligations: a replan cannot turn "save the file" into "the app is in front".
public struct GoalContract: Codable, Hashable, Sendable {
    public static let currentVersion = 1
    public var version: Int
    /// Files the goal asks to create or write. Each must be written during the run; one that merely exists does not count.
    public var outputs: [String]
    /// The caller's own success criterion, checked as stated (visually when needed).
    public var criterion: String?
    /// Set when the whole goal is bringing this app to the front: then being frontmost is the outcome.
    public var activation: String?
    /// Texts the goal quotes that a text-format output must contain (a label drawn into an SVG, a line saved to RTF).
    public var contents: [String: [String]]?
    /// The goal draws or paints something: only a check of what is shown (a visual question or a pixel colour) or the
    /// drawing's text in a text-format output proves it; a written file alone does not.
    public var drawing: Bool?
    /// Files the goal opens: a window showing each one's name must appear during the run.
    public var inputs: [String]?

    public init(outputs: [String] = [], criterion: String? = nil, activation: String? = nil) {
        version = Self.currentVersion
        self.outputs = outputs
        self.criterion = criterion
        self.activation = activation
    }

    public var isEmpty: Bool { outputs.isEmpty && criterion == nil && activation == nil }

    /// The obligations, in words, for results that list what is still unproven.
    public var descriptions: [String] {
        var out: [String] = outputs.map { "the file \($0) is written" }
        for (path, texts) in (contents ?? [:]).sorted(by: { $0.key < $1.key }) { out += texts.map { "the file \(path) contains \"\($0)\"" } }
        if let criterion { out.append(criterion) }
        if let activation { out.append("\(activation) is frontmost") }
        if drawing == true { out.append("what the goal draws is shown (only a visual or pixel check proves it)") }
        for path in inputs ?? [] { out.append("the file \(path) is open") }
        return out
    }

    static let drawingVerbs = try! NSRegularExpression(pattern: #"(?i)\b(draw|draws|drawing|paint(?!\s+(layer|brush|bucket|tool))|zeichne|zeichnen|male|malen|dessine|dessiner|dibuja|dibujar)\b"#)

    public static func drawsSomething(_ goal: String) -> Bool {
        // A quoted name ("Sketch") is no verb.
        let unquoted = goal.replacingOccurrences(of: #""[^"]*"|“[^”]*”"#, with: " ", options: .regularExpression)
        return drawingVerbs.firstMatch(in: unquoted, range: NSRange(unquoted.startIndex..., in: unquoted)) != nil
    }

    public static func derive(goal: String, criterion: String?) -> GoalContract {
        var c = GoalContract(outputs: outputPaths(in: goal), criterion: criterion.flatMap { $0.isEmpty ? nil : $0 }, activation: activationTarget(goal))
        let texts = PlanScore.quoted(goal).filter { !$0.hasPrefix("/") && !$0.hasPrefix("~") && !$0.contains("/") }
        var contents: [String: [String]] = [:]
        for path in c.outputs where textFormats.contains((path as NSString).pathExtension.lowercased()) {
            // RTF escapes non-ASCII letters and braces, so only plain names are looked for there.
            let wanted = (path as NSString).pathExtension.lowercased() == "rtf"
                ? texts.filter { $0.allSatisfy { $0.isASCII && !"\\{}".contains($0) } } : texts
            if !wanted.isEmpty { contents[path] = wanted }
        }
        c.contents = contents.isEmpty ? nil : contents
        c.drawing = drawsSomething(goal) ? true : nil
        let inputs = inputPaths(in: goal).filter { !c.outputs.contains($0) }
        c.inputs = inputs.isEmpty ? nil : inputs
        // "Open X … and save the file": saving in place writes the one file opened.
        if c.outputs.isEmpty, inputs.count == 1,
           goal.range(of: #"(?i)\b(save|speicher\w*|sicher\w*)\s+(the\s+|die\s+|das\s+)?(file|document|it|datei|dokument|changes)\b"#, options: .regularExpression) != nil {
            c.outputs = inputs
        }
        return c
    }

    /// Output formats whose content is text the goal's quoted names can be found in.
    static let textFormats: Set<String> = ["svg", "txt", "text", "rtf", "csv", "tsv", "html", "htm", "md", "markdown", "json", "xml", "yaml", "yml"]

    /// Whether `content` (a text file) holds `text`, ignoring case, spacing and the XML escapes of SVG and HTML.
    public static func contains(_ content: String, _ text: String) -> Bool {
        let unescaped = content.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
        let collapse = { (s: String) in Resolver.fold(s).split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let want = collapse(text)
        return !want.isEmpty && collapse(unescaped).contains(want)
    }

    static let pathPattern = try! NSRegularExpression(pattern: #"(?:~|/)[^\s"“”'’,;]*[^\s"“”'’,;.:)]"#)
    static let writeVerbs = try! NSRegularExpression(pattern: #"(?i)\b(save|saving|saved|export|exporting|exported|write|writing|store|speicher\w*|sicher\w*|exportier\w*|schreib\w*|ablegen|enregistr\w*|guard\w*)\b"#)
    static let readVerbs = try! NSRegularExpression(pattern: #"(?i)\b(open|opens|load|import|reproduce|copy from|from|read|öffne\w*|lade\w*|importier\w*)\b"#)

    /// Absolute paths the goal names as something to save or export: the closest verb before the path is a writing verb.
    static func outputPaths(in goal: String) -> [String] {
        let ns = goal as NSString
        var out: [String] = []
        for m in pathPattern.matches(in: goal, range: NSRange(location: 0, length: ns.length)) {
            let path = ns.substring(with: m.range)
            guard path.count > 1, (path as NSString).pathExtension.isEmpty == false else { continue }
            let before = ns.substring(to: m.range.location)
            let lastWrite = writeVerbs.matches(in: before, range: NSRange(location: 0, length: (before as NSString).length)).last?.range.location ?? -1
            let lastRead = readVerbs.matches(in: before, range: NSRange(location: 0, length: (before as NSString).length)).last?.range.location ?? -1
            if lastWrite >= 0, lastWrite > lastRead, !out.contains(path) { out.append(path) }
        }
        return out
    }

    /// Absolute paths of files the goal opens: the closest verb before the path is an opening verb.
    static func inputPaths(in goal: String) -> [String] {
        let ns = goal as NSString
        let open = try! NSRegularExpression(pattern: #"(?i)\b(open|opens|load|import|öffne\w*|lade\w*|importier\w*|ouvr\w*|abr\w*)\b"#)
        var out: [String] = []
        for m in pathPattern.matches(in: goal, range: NSRange(location: 0, length: ns.length)) {
            let path = ns.substring(with: m.range)
            guard path.count > 1, !(path as NSString).pathExtension.isEmpty else { continue }
            let before = ns.substring(to: m.range.location)
            let range = NSRange(location: 0, length: (before as NSString).length)
            let lastOpen = open.matches(in: before, range: range).last?.range.location ?? -1
            let lastWrite = writeVerbs.matches(in: before, range: range).last?.range.location ?? -1
            if lastOpen >= 0, lastOpen > lastWrite, !out.contains(path) { out.append(path) }
        }
        return out
    }

    static let activationPattern = try! NSRegularExpression(pattern: #"(?i)^\s*(?:please\s+)?(?:open|activate|switch to|bring|launch|start|öffne|aktiviere|wechsle zu|starte)\s+(?:the\s+)?(?:app\s+)?(.{1,40}?)(?:\s+app)?(?:\s+to the front|\s+(?:in den|nach) vordergrund)?\s*[.!]?\s*$"#)

    /// The app a goal asks only to bring forward ("Open Calculator", "switch to Krita"); nil for any goal that asks for more.
    static func activationTarget(_ goal: String) -> String? {
        let ns = goal as NSString
        guard let m = activationPattern.firstMatch(in: goal, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let name = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.contains("/"), name.range(of: #"(?i)\b(and|then|und|dann|file|datei|document|dokument|folder|ordner|new|neue?s?|in|im|field|feld|tab|window|fenster)\b"#,
                                                               options: .regularExpression) == nil else { return nil }
        return name
    }
}

/// When a file was last written, to tell a fresh save from a file that was already there.
public struct FileStamp: Codable, Hashable, Sendable {
    public var modified: Date?
    public var size: Int?
    public var inode: UInt64?

    public init(modified: Date?, size: Int?, inode: UInt64? = nil) {
        self.modified = modified
        self.size = size
        self.inode = inode
    }

    /// Whether `now` shows a write after `before` (nil = the file did not exist then).
    public static func written(before: FileStamp?, now: FileStamp?) -> Bool {
        guard let now else { return false }
        guard let before else { return true }
        if let a = before.modified, let b = now.modified, b > a { return true }
        return before.size != now.size || before.inode != now.inode
    }
}

extension Condition {
    /// Flattens nested `all` conditions into their parts.
    var parts: [Condition] {
        if case .all(let cs) = self { return cs.flatMap(\.parts) }
        return [self]
    }

    /// What a check is about: a replan may replace a check only with one about the same thing (the same file, value,
    /// styled text or question), so a failed outcome check cannot be swapped for an unrelated, easier one.
    var bindingSubject: String? {
        switch self {
        case .fileExists(let p): return "file:" + (p as NSString).expandingTildeInPath
        case .fileContains(let p, let t): return "contains:" + (p as NSString).expandingTildeInPath + ":" + Resolver.fold(t)
        case .valueEquals(_, let v): return "value:" + Resolver.fold(v)
        case .styled(_, let text, _): return "style:" + Resolver.fold(text)
        case .check(let q): return "check:" + Resolver.fold(q)
        case .colorIs(_, let hex): return "color:" + hex.lowercased().replacingOccurrences(of: "#", with: "")
        default: return nil
        }
    }
}
