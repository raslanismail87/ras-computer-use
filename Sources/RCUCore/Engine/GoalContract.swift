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
    /// Texts the goal quotes that a text-format output must contain (a heading saved to HTML, a line saved to RTF).
    public var contents: [String: [String]]?
    /// Files the goal opens: a window showing each one's name must appear during the run.
    public var inputs: [String]?
    /// The lines a goal replaces a text's whole content with: once it is done, a text of the app shows exactly these.
    public var replacement: [String]?
    /// Text the goal enters but formats no part of, with the traits it must not show: "make the first line bold" leaves
    /// the other lines as they were entered, and text typed over a bold selection would be bold too. Only traits text
    /// has when it is given them are asked about, not a size or a font the other lines may share by default.
    public var unformatted: [String: [String]]?

    public init(outputs: [String] = [], criterion: String? = nil, activation: String? = nil) {
        version = Self.currentVersion
        self.outputs = outputs
        self.criterion = criterion
        self.activation = activation
    }

    /// Whether a planned run may open `path`: it must be named by the contract's `inputs`/`outputs` or by `goal` itself.
    public func allowsOpening(_ path: String, goal: String) -> Bool {
        let raw = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return false }
        let expanded = (raw as NSString).expandingTildeInPath
        let standardized = (expanded as NSString).standardizingPath
        let known = (inputs ?? []) + outputs
        if known.contains(where: {
            let kExpanded = ($0 as NSString).expandingTildeInPath
            return kExpanded == expanded || (kExpanded as NSString).standardizingPath == standardized
        }) {
            return true
        }
        let file = (standardized as NSString).lastPathComponent
        guard !file.isEmpty, file != "/" else { return false }
        return SafetyGate.containsPhrase(SafetyGate.folded(goal), SafetyGate.folded(raw))
            || SafetyGate.containsPhrase(SafetyGate.folded(goal), SafetyGate.folded(expanded))
            || SafetyGate.names(goal, document: file)
    }

    public var isEmpty: Bool { outputs.isEmpty && criterion == nil && activation == nil }

    /// The obligations, in words, for results that list what is still unproven.
    public var descriptions: [String] {
        var out: [String] = outputs.map { "the file \($0) is written" }
        for (path, texts) in (contents ?? [:]).sorted(by: { $0.key < $1.key }) { out += texts.map { "the file \(path) contains \"\($0)\"" } }
        if let criterion { out.append(criterion) }
        if let activation { out.append("\(activation) is frontmost") }
        for path in inputs ?? [] { out.append("the file \(path) is open") }
        if let lines = replacement { out.append("the text is exactly " + lines.map { "\"\($0)\"" }.joined(separator: " then ")) }
        for (text, traits) in (unformatted ?? [:]).sorted(by: { $0.key < $1.key }) {
            out.append("\"\(text)\" is not " + traits.map { String($0.dropFirst()) }.joined(separator: " or "))
        }
        return out
    }

    /// `inputs` are the values the caller supplied by name: a goal refers to them, it does not quote them as content.
    public static func derive(goal: String, criterion: String?, inputs: [String: String] = [:]) -> GoalContract {
        var c = GoalContract(outputs: outputPaths(in: goal), criterion: criterion.flatMap { $0.isEmpty ? nil : $0 }, activation: activationTarget(goal))
        let scoped = scopedContentTexts(in: goal, outputs: c.outputs, inputs: inputs)
        var contents: [String: [String]] = [:]
        for path in c.outputs where textFormats.contains((path as NSString).pathExtension.lowercased()) {
            let texts = scoped[path] ?? []
            // RTF escapes non-ASCII letters and braces, so only plain names are looked for there.
            let wanted = (path as NSString).pathExtension.lowercased() == "rtf"
                ? texts.filter { $0.allSatisfy { $0.isASCII && !"\\{}".contains($0) } } : texts
            if !wanted.isEmpty { contents[path] = wanted }
        }
        c.contents = contents.isEmpty ? nil : contents
        c.replacement = replacementLines(in: goal)
        c.unformatted = unformattedLines(in: goal, inputs: inputs)
        let opened = inputPaths(in: goal).filter { !c.outputs.contains($0) }
        c.inputs = opened.isEmpty ? nil : opened
        // "Open X … and save the file": saving in place writes the one file opened.
        if c.outputs.isEmpty, opened.count == 1,
           goal.range(of: #"(?i)\b(save|speicher\w*|sicher\w*)\s+(the\s+|die\s+|das\s+)?(file|document|it|datei|dokument|changes)\b"#, options: .regularExpression) != nil {
            c.outputs = opened
        }
        return c
    }

    /// "Replace the document's text with …", "replace the content of the note with …", "ersetze den Text durch …".
    static let replacesText = try! NSRegularExpression(pattern: #"(?i)\b(?:replace|ersetze\w*)\s+(?:(?:the|its|den|die|das|ganzen?|whole|entire|all)\s+|[\p{L}]+['’]s\s+){0,3}(?:text|content|contents|inhalt)(?:\s+(?:of|in|des|der|im)\s+(?:(?:the|this|dem|des|der)\s+)?[\p{L}]+)?\s+(?:with|by|durch|mit)\b"#)

    /// The quoted lines a goal replaces a text's whole content with, in order: every quote after the request up to the
    /// end of its sentence (a full stop, semicolon or "then" outside quotes). Nil unless the goal asks for that.
    static func replacementLines(in goal: String) -> [String]? {
        let ns = goal as NSString
        guard let m = replacesText.firstMatch(in: goal, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let all = quoteRanges(in: goal)
        let after = m.range.upperBound
        var end = ns.length
        let boundary = try! NSRegularExpression(pattern: #"[.;!?](?:\s|$)|\b(?:then|dann)\b"#, options: [.caseInsensitive])
        for b in boundary.matches(in: goal, range: NSRange(location: after, length: ns.length - after))
        where !all.contains(where: { NSLocationInRange(b.range.location, $0.range) }) {
            end = b.range.location
            break
        }
        let lines = all.filter { $0.range.location >= after && $0.range.location < end }.map(\.text)
        guard !lines.isEmpty, lines.allSatisfy({ !$0.contains("{") && !$0.isEmpty }) else { return nil }
        return lines
    }

    static let negatableTraits = ["bold", "italic", "underline", "strikethrough", "centered"]
    static let traitContinuationGlue = try! NSRegularExpression(
        pattern: #"(?i)\b(?:and|or|und|oder|in|at|with|mit|size|font|set|to|also|auch|plus)\b"#)

    /// What the goal's formatting leaves alone: when every clause that formats names one entered line (by its place,
    /// "the first line", or by quoting it), the other lines it quotes must not show the traits that line was given.
    /// Negated traits are bound per clause rather than globally across the whole goal, and any formatting clause whose
    /// subject cannot be tied to an entered line aborts derivation.
    static func unformattedLines(in goal: String, inputs: [String: String] = [:]) -> [String: [String]]? {
        let lines = contentTexts(in: goal, inputs: inputs)
        guard lines.count >= 2, let (scope, traits) = formattedLineAndTraits(in: goal, lines: lines), !traits.isEmpty else { return nil }
        let others = lines.filter { $0 != scope }
        return others.isEmpty ? nil : Dictionary(uniqueKeysWithValues: others.map { ($0, traits.map { "!" + $0 }) })
    }

    static let formatWord = try! NSRegularExpression(
        pattern: #"(?i)\b(?:bold|fett|italic\w*|kursiv|underlin\w*|unterstr\w*|strikethrough|strike-through|durchgestrichen|cent(?:er|re)(?:d|-aligned)?|zentrier\w*|\d{1,3}(?:[.,]\d)?\s?(?:pt|points?|punkte?))\b"#)
    static let ordinalLine = try! NSRegularExpression(
        pattern: #"(?i)\b(first|second|third|fourth|fifth|last|erste[nrs]?|zweite[nrs]?|dritte[nrs]?|vierte[nrs]?|letzte[nrs]?)\s+(?:line|paragraph|zeile|absatz)\b"#)
    static let ordinals: [(stem: String, index: Int)] = [("first", 0), ("second", 1), ("third", 2), ("fourth", 3), ("fifth", 4),
                                                         ("erst", 0), ("zweit", 1), ("dritt", 2), ("viert", 3)]
    static let clauseBreak = try! NSRegularExpression(pattern: #"[,;.:]|\b(?:and then|then|dann)\b"#, options: [.caseInsensitive])
    static let wholeText = try! NSRegularExpression(pattern: #"(?i)\b(?:all|everything|whole|entire|both|every|each|text|document|alle[ns]?|ganze[nrs]?|beide)\b"#)

    /// True when a comma-separated fragment holds only formatting traits and list glue (", centred and 24 points"),
    /// continuing the immediately preceding formatting clause's subject rather than introducing an unnamed target.
    private static func isTraitListContinuation(_ clause: String) -> Bool {
        let ns = clause as NSString
        let noFormats = formatWord.stringByReplacingMatches(in: clause, range: NSRange(location: 0, length: ns.length), withTemplate: " ")
        let noGlue = traitContinuationGlue.stringByReplacingMatches(
            in: noFormats, range: NSRange(location: 0, length: (noFormats as NSString).length), withTemplate: " ")
        return noGlue.unicodeScalars.allSatisfy { !CharacterSet.letters.contains($0) && !CharacterSet.decimalDigits.contains($0) }
    }

    /// The one entered line the goal's formatting clauses name, nil when they name none, several, or all of the text.
    static func formattedLine(in goal: String, lines: [String]) -> String? {
        formattedLineAndTraits(in: goal, lines: lines)?.line
    }

    private static func formattedLineAndTraits(in goal: String, lines: [String]) -> (line: String, traits: [String])? {
        // Quotes become markers, so their commas and words split and match nothing.
        var masked = goal
        var marked: [String: String] = [:]
        for (k, q) in quoteRanges(in: goal).enumerated().reversed() {
            guard let r = Range(q.range, in: masked) else { return nil }
            masked.replaceSubrange(r, with: " Q\(k)Q ")
            marked["Q\(k)Q"] = q.text
        }
        var named = Set<String>()
        var traitsForNamed = Set<String>()
        let whole = masked as NSString
        var clauses: [(sep: String, text: String)] = []
        var start = 0
        var prevSep = ""
        for m in clauseBreak.matches(in: masked, range: NSRange(location: 0, length: whole.length)) {
            clauses.append((prevSep, whole.substring(with: NSRange(location: start, length: m.range.location - start))))
            prevSep = whole.substring(with: m.range)
            start = m.range.upperBound
        }
        clauses.append((prevSep, whole.substring(from: start)))
        var lastTargets = Set<String>()
        for (sep, clause) in clauses {
            let ns = clause as NSString
            let all = NSRange(location: 0, length: ns.length)
            guard formatWord.firstMatch(in: clause, range: all) != nil else {
                lastTargets.removeAll()
                continue
            }
            var here = Set<String>()
            for m in ordinalLine.matches(in: clause, range: all) {
                let word = ns.substring(with: m.range(at: 1)).lowercased()
                let last = word.hasPrefix("last") || word.hasPrefix("letzt")
                guard let index = last ? lines.count - 1 : Self.ordinals.first(where: { word.hasPrefix($0.stem) })?.index,
                      index < lines.count else { return nil }
                here.insert(lines[index])
            }
            for (marker, text) in marked where clause.contains(marker) && lines.contains(text) { here.insert(text) }
            let unquoted = marked.keys.reduce(clause) { $0.replacingOccurrences(of: $1, with: " ") }
            if here.isEmpty {
                if sep == ",", !lastTargets.isEmpty, isTraitListContinuation(unquoted) {
                    here = lastTargets
                } else {
                    // Any formatting clause whose subject is not tied to an entered line (e.g. "bold the heading"
                    // or "make everything bold") aborts unformatted-line derivation.
                    return nil
                }
            } else if wholeText.firstMatch(in: unquoted, range: NSRange(location: 0, length: (unquoted as NSString).length)) != nil {
                // Keep ordinal/quoted targets when a phrase like "bold only the first line of the document" names one line.
            }
            lastTargets = here
            named.formUnion(here)
            for trait in PlanScore.formats(unquoted) where negatableTraits.contains(trait) {
                traitsForNamed.insert(trait)
            }
        }
        guard named.count == 1, let target = named.first else { return nil }
        let ordered = negatableTraits.filter(traitsForNamed.contains)
        return (target, ordered)
    }

    /// Every quote of the goal (double or single) with the range it takes, quotes included.
    static func quoteRanges(in goal: String) -> [(text: String, range: NSRange)] {
        quotes(in: goal).map { q in (q.text, NSRange(location: q.location, length: (q.text as NSString).length + 2)) }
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

    /// A quoted text with the place of its opening quote in the goal. With `single`, text in single quotes counts too
    /// (`PlanScore.singleQuote`: an apostrophe is none), where no double quotes hold it.
    static func quotes(in goal: String, single: Bool = true) -> [(text: String, location: Int)] {
        let re = try! NSRegularExpression(pattern: #""([^"]*)"|“([^”]*)”|„([^“]*)“"#)
        let ns = goal as NSString
        let double = re.matches(in: goal, range: NSRange(location: 0, length: ns.length)).compactMap { m -> (text: String, location: Int, range: NSRange)? in
            (1...3).lazy.map { m.range(at: $0) }.first { $0.location != NSNotFound }.map { (ns.substring(with: $0), m.range.location, m.range) }
        }
        guard single else { return double.map { ($0.text, $0.location) } }
        let singles = PlanScore.singleQuote.matches(in: goal, range: NSRange(location: 0, length: ns.length))
            .filter { m in !double.contains { NSIntersectionRange($0.range, m.range).length > 0 } }
            .map { (text: ns.substring(with: $0.range(at: 1)), location: $0.range.location) }
        return (double.map { ($0.text, $0.location) } + singles).sorted { $0.location < $1.location }
    }

    /// Words that introduce a quote as data for a table or a drawing ("the rows "…"", "draw the path "…"", "cell "B2"").
    static let dataCue = try! NSRegularExpression(pattern: #"(?i)\b(?:draw|sketch|trace|zeichne\w*|paths?|pfad|strokes?|points|punkte|shape|outline|tables?|tabelle|rows?|zeilen?|cells?|zellen?|columns?|spalten?|data|daten|values|werte)\b\s*(?:(?:the|a|an|with|of|from|along|mit|den|die|das|aus)\s+)?(?:(?:paths?|strokes?|points|shape|outline|rows?|cells?|values|data)\s*)?:?\s*$"#)

    /// Quotes that name the *source* text being replaced or searched for ("replace "old" with "new"", "change 'a' to 'b'").
    static let replaceFromBefore = try! NSRegularExpression(
        pattern: #"(?i)\b(?:replace|change|turn|rename|substitute|swap|find|search(?:\s+for)?|ersetze\w*|ändere\w*|suche(?:\s+nach)?)\s+(?:all\s+)?(?:(?:occurrences?|instances?|every\s+occurrence)\s+of\s+|the\s+(?:word|text|string|token|symbol|identifier|line|value)\s+)?$"#)
    static let replaceFromAfter = try! NSRegularExpression(
        pattern: #"(?i)^\s*(?:with|to|into|by|durch|mit|zu|and\s+replace(?:\s+(?:it|them|all))?\s+(?:with|by))\b"#)

    /// Quotes that name a UI control or navigation target ("click "Replace All"", "open the "Settings" tab", "the "File" menu").
    static let uiActionBefore = try! NSRegularExpression(
        pattern: #"(?i)(?:\b(?:click|press|tap|hit|push|toggle|uncheck|klicke?\w*|drücke?\w*)\s+(?:(?:on|the|a|an|auf|den|die|das)\s+){0,2}|\b(?:the|a|an|in|from|on|to|open|close|switch\s+to|go\s+to|navigate\s+to|choose|pick|select|öffne\w*|wähle\w*)\s+(?:(?:the|a|an|den|die|das)\s+)?(?:button|tab|menu(?:\s+item)?|command|icon|link|checkbox|switch|option|pane|panel|sidebar|section|toolbar|window|dialog|sheet|dropdown|popup|schaltfläche|reiter|menü|fenster|symbol)\s+)$"#)
    static let uiControlAfter = try! NSRegularExpression(
        pattern: #"(?i)^\s*(?:button|tab|menu(?:\s+item)?|command|icon|link|checkbox|switch|option|pane|panel|sidebar|section|toolbar|window|dialog|sheet|dropdown|popup|schaltfläche|reiter|menü|fenster|symbol)\b"#)

    /// Text that is data by its own shape: a block of cells (tabs or line breaks, real or written as `\t` and `\n`), SVG
    /// path data, or a list of points.
    static func isDataBlock(_ text: String) -> Bool {
        if text.contains(where: { $0 == "\t" || $0.isNewline }) || text.contains("\\t") || text.contains("\\n") { return true }
        let path = #"^\s*[Mm]\s*-?[\d.]+\s*[\s,]\s*-?[\d.]+[\d\s,.\-+eEMmLlHhVvCcSsQqTtAaZz]*$"#
        let points = #"^\s*-?[\d.]+\s*,\s*-?[\d.]+(?:\s*,\s*[\d.]+)?(?:\s*[;\s]\s*-?[\d.]+\s*,\s*-?[\d.]+(?:\s*,\s*[\d.]+)?)+\s*;?\s*$"#
        return text.range(of: path, options: .regularExpression) != nil || text.range(of: points, options: .regularExpression) != nil
    }

    private static func contentQuoteEntries(in goal: String, inputs: [String: String]) -> [(text: String, location: Int)] {
        let ns = goal as NSString
        let names = Set(inputs.keys.map { $0.lowercased() })
        var out: [(text: String, location: Int)] = []
        for q in quoteRanges(in: goal) {
            let text = q.text
            guard (1...80).contains(text.count), !text.hasPrefix("/"), !text.hasPrefix("~"), !text.contains("/"), !isDataBlock(text),
                  text.range(of: #"\{[A-Za-z_][A-Za-z0-9_]*\}"#, options: .regularExpression) == nil,
                  !names.contains(text.trimmingCharacters(in: .whitespaces).lowercased()) else { continue }
            let before = ns.substring(to: q.range.location)
            let after = q.range.upperBound < ns.length ? ns.substring(from: q.range.upperBound) : ""
            let beforeRange = NSRange(location: 0, length: (before as NSString).length)
            let afterRange = NSRange(location: 0, length: (after as NSString).length)
            if dataCue.firstMatch(in: before, range: beforeRange) != nil { continue }
            if replaceFromBefore.firstMatch(in: before, range: beforeRange) != nil,
               replaceFromAfter.firstMatch(in: after, range: afterRange) != nil { continue }
            if uiActionBefore.firstMatch(in: before, range: beforeRange) != nil
                || uiControlAfter.firstMatch(in: after, range: afterRange) != nil { continue }
            out.append((text, q.range.location))
        }
        return out
    }

    /// Quoted texts of the goal that a text output must hold: what the goal has entered into the document. Paths are
    /// not content; neither is a value supplied by name (`{rows}`, or an input's name), data for a table or a
    /// drawing, text being replaced away, or names of UI controls.
    static func contentTexts(in goal: String, inputs: [String: String] = [:]) -> [String] {
        var out: [String] = []
        for entry in contentQuoteEntries(in: goal, inputs: inputs) {
            if !out.contains(entry.text) { out.append(entry.text) }
        }
        return out
    }

    /// Associates quoted content texts with their output path. When a goal names multiple outputs, each quote is scoped
    /// to the output written in its own segment so file A is not required to contain text meant for file B.
    private static func scopedContentTexts(in goal: String, outputs: [String], inputs: [String: String]) -> [String: [String]] {
        guard !outputs.isEmpty else { return [:] }
        let entries = contentQuoteEntries(in: goal, inputs: inputs)
        if outputs.count == 1 {
            var dedup: [String] = []
            for e in entries where !dedup.contains(e.text) { dedup.append(e.text) }
            return [outputs[0]: dedup]
        }
        let outputLocs = outputPathLocations(in: goal).sorted { $0.location < $1.location }
        guard outputLocs.count > 1 else {
            var dedup: [String] = []
            for e in entries where !dedup.contains(e.text) { dedup.append(e.text) }
            return Dictionary(uniqueKeysWithValues: outputs.map { ($0, dedup) })
        }
        var perOutput: [String: [String]] = [:]
        for entry in entries {
            // A quote belongs to the first output mentioned after it ("write 'A' to /a.txt and 'B' to /b.txt");
            // quotes after the last output belong to that last output ("save /b.txt with 'B'").
            let owner = outputLocs.first(where: { $0.location >= entry.location })?.path ?? outputLocs.last!.path
            if !(perOutput[owner]?.contains(entry.text) ?? false) {
                perOutput[owner, default: []].append(entry.text)
            }
        }
        return perOutput
    }

    /// A path in single quotes. An apostrophe is no quote: the opening one stands where no word runs into it, and a
    /// path follows it directly.
    static let singleQuotedPath = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])['‘]((?:~/|/(?!/))[^'‘’\n]*)['’]"#)

    /// A path written in the goal, with the place it starts at. A quoted path is one path whatever spaces it holds; an
    /// unquoted one ends at the first space (unless escaped with a backslash). The slashes inside a URL or a relative
    /// path ("docs/a.txt") start no path.
    static func paths(in goal: String) -> [(path: String, location: Int)] {
        let ns = goal as NSString
        var found: [(path: String, range: NSRange)] = []
        for (text, location) in quotes(in: goal) where text.hasPrefix("/") || text.hasPrefix("~/") {
            let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.contains(where: \.isNewline) { found.append((path, NSRange(location: location, length: (text as NSString).length + 2))) }
        }
        for m in singleQuotedPath.matches(in: goal, range: NSRange(location: 0, length: ns.length)) {
            if found.contains(where: { NSIntersectionRange($0.range, m.range).length > 0 }) { continue }
            found.append((ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces), m.range))
        }
        for m in pathPattern.matches(in: goal, range: NSRange(location: 0, length: ns.length)) {
            if found.contains(where: { NSIntersectionRange($0.range, m.range).length > 0 }) { continue }
            found.append((ns.substring(with: m.range).replacingOccurrences(of: "\\ ", with: " "), m.range))
        }
        return found.sorted { $0.range.location < $1.range.location }.map { ($0.path, $0.range.location) }
    }

    static let pathPattern = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}/.~_\\-])(?:~|/(?!/))(?:\\ |[^\s"“”'’,;])*[^\s"“”'’,;.:)\\]"#)
    static let writeVerbs = try! NSRegularExpression(pattern: #"(?i)\b(save|saving|saved|export|exporting|exported|write|writing|store|speicher\w*|sicher\w*|exportier\w*|schreib\w*|ablegen|enregistr\w*|guard\w*)\b"#)
    static let readVerbs = try! NSRegularExpression(pattern: #"(?i)\b(open|opens|load|import|reproduce|read|öffne\w*|lade\w*|importier\w*)\b"#)
    static let immediateFromCue = try! NSRegularExpression(pattern: #"(?i)\bfrom\s*$"#)
    static let openVerbs = try! NSRegularExpression(pattern: #"(?i)\b(open|opens|load|import|öffne\w*|lade\w*|importier\w*|ouvr\w*|abr\w*)\b"#)
    static let folderOutputCue = try! NSRegularExpression(pattern: #"(?i)\b(?:into|to|in|as)\s+(?:(?:the|a|an|new|den|einen|neuen)\s+){0,2}(?:folder|directory|dir|ordner|verzeichnis)\s*:?\s*$"#)

    /// Where the last match of `verbs` starts in `text` (-1 when there is none).
    static func last(_ verbs: NSRegularExpression, in text: String) -> Int {
        verbs.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).last?.range.location ?? -1
    }

    private static func outputPathLocations(in goal: String) -> [(path: String, location: Int)] {
        let ns = goal as NSString
        let all = paths(in: goal)
        var out: [(path: String, location: Int)] = []
        for (path, location) in all where path.count > 1 {
            let before = ns.substring(to: location)
            let beforeRange = NSRange(location: 0, length: (before as NSString).length)
            if immediateFromCue.firstMatch(in: before, range: beforeRange) != nil { continue }
            let hasExt = !(path as NSString).pathExtension.isEmpty
            if !hasExt {
                guard folderOutputCue.firstMatch(in: before, range: beforeRange) != nil else { continue }
                let prefix = path.hasSuffix("/") ? path : path + "/"
                if all.contains(where: { $0.path != path && $0.path.hasPrefix(prefix) }) { continue }
            }
            let lastWrite = last(writeVerbs, in: before)
            if lastWrite >= 0, lastWrite > last(readVerbs, in: before) {
                if let idx = out.firstIndex(where: { $0.path == path }) {
                    out[idx] = (path, location)
                } else {
                    out.append((path, location))
                }
            }
        }
        return out
    }

    /// Absolute paths the goal names as something to save or export: the closest verb before the path is a writing verb.
    /// Folder outputs ("export into the folder /tmp/slides") are recognized even without a filename extension when no
    /// child path inside that folder is named separately.
    static func outputPaths(in goal: String) -> [String] {
        outputPathLocations(in: goal).map(\.path)
    }

    /// Absolute paths of files the goal opens: the closest verb before the path is an opening verb.
    static func inputPaths(in goal: String) -> [String] {
        let ns = goal as NSString
        var out: [String] = []
        for (path, location) in paths(in: goal) where path.count > 1 && !(path as NSString).pathExtension.isEmpty {
            let before = ns.substring(to: location)
            let lastOpen = last(openVerbs, in: before)
            if lastOpen >= 0, lastOpen > last(writeVerbs, in: before), !out.contains(path) { out.append(path) }
        }
        return out
    }

    static let activationPattern = try! NSRegularExpression(pattern: #"(?i)^\s*(?:please\s+)?(?:open|activate|switch to|bring|launch|start|öffne|aktiviere|wechsle zu|starte)\s+(?:the\s+)?(?:app\s+)?(.{1,40}?)(?:\s+app)?(?:\s+to the front|\s+(?:in den|nach) vordergrund)?\s*[.!]?\s*$"#)

    /// The app a goal asks only to bring forward ("Open Calculator", "switch to Preview"); nil for any goal that asks for more.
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
