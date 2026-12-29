import Foundation

public struct SafetyGate: Sendable {
    static let patterns: [(RiskClass, [String])] = [
        (.overwrite, ["overwrite", "überschreiben", "uberschreiben"] + replaceWords),
        (.delete, ["delete", "remove", "trash", "erase", "löschen", "loschen", "entfernen", "papierkorb", "in den papierkorb", "حذف", "مسح", "إزالة"]),
        (.send, ["send", "submit", "publish", "post", "share", "senden", "absenden", "versenden", "veröffentlichen", "teilen", "إرسال", "ارسال", "نشر"]),
        (.purchase, ["buy", "purchase", "checkout", "check out", "pay", "order now", "place order", "place your order", "complete order", "confirm order",
                     "kaufen", "bezahlen", "bestellen", "zahlungspflichtig", "bestellung aufgeben", "bestellung abschließen", "bestellung abschliessen",
                     "kauf abschließen", "kauf abschliessen", "شراء", "ادفع", "دفع", "إتمام الطلب", "تأكيد الطلب"]),
        (.discard, ["don't save", "do not save", "discard", "nicht sichern", "nicht speichern", "verwerfen", "ohne sichern", "dontsave", "dont save", "عدم الحفظ", "تجاهل"]),
        (.quit, ["quit", "beenden", "force quit", "sofort beenden", "إنهاء"]),
    ]

    /// Words that name a control's command but, in a dialog's prose, mostly mean something else ("Check out what's
    /// new").
    static let nameOnly: Set<String> = ["check out"]

    /// Replacing is overwriting when an existing item is replaced (a file the save panel asks about); replacing text
    /// (a menu's Find and Replace, a find bar's Replace All) is an edit that can be undone.
    static let replaceWords = ["replace", "ersetzen", "استبدال", "استبدل"]

    static func onlyReplaces(_ text: String) -> Bool {
        let found = matches(text).map(\.1)
        return !found.isEmpty && found.allSatisfy(replaceWords.contains)
    }

    /// Prefixes under which a risk word still names the same kind of action ("Unpublish", "Resend", "Autopay",
    /// "Zurücksenden"; German puts its infinitive particle in between: "abzusenden"). Any other word that merely ends
    /// in a risk word names something else ("Compost", "Verteilen", "Vorteilen", "Undelete").
    static let prefixes: [(pattern: String, words: Set<String>)] = [
        ("un|re|pre|auto|cross", ["send", "submit", "publish", "post", "share"]),
        ("re|pre|auto", ["buy", "purchase", "pay"]),
        ("(?:zurück|zuruck|ein|weiter|zu|über|uber|nach|mit|ab|ver)(?:zu)?", ["senden"]),
        ("(?:vor|nach|ab|mit)(?:zu)?", ["bestellen"]),
        ("(?:ver|weiterver|ein|an|zu|nach)(?:zu)?", ["kaufen"]),
        ("(?:heraus|raus|weg|aus)(?:zu)?", ["löschen", "loschen"]),
        ("mit(?:zu)?", ["teilen"]),
    ]

    /// Commands that carry a risk word and are ordinary, reversible edits: arranging objects in front of or behind
    /// each other. Only the command itself is harmless (alone, or followed by the kind of control that carries it:
    /// "sendToBackButton", "the Send to Back button"), not one that goes on to say where something is sent ("Send to
    /// Back Office", "Send to Front Desk").
    static let harmless = try! NSRegularExpression(
        pattern: "(?<![\\p{L}\\p{N}])(?:send to back|send to front|send backwards?|ansicht(?:\\s+nicht)?\\s+teilen|إرسال إلى الخلف|إرسال للخلف)"
            + "(?=\\s*(?:$|[^\\p{L}\\p{N}\\s]|(?:button|btn|item|action|command|control|icon|menu|tool)(?![\\p{L}\\p{N}])))")

    /// Commands that open an app's own preferences (changes there persist beyond the task).
    static let settingsPattern = try! NSRegularExpression(pattern: #"^\s*(preferences|settings|einstellungen|optionen|options|réglages|préférences|configure\b.*|.*\beinrichten|konfigurieren|الإعدادات|التفضيلات|خيارات)\s*(…|\.\.\.)?\s*$"#, options: [.caseInsensitive])

    static func opensSettings(_ title: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespaces)
        return settingsPattern.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil
    }

    /// Keyed by the canonical spelling of a combination (see `canonical`).
    static let riskyCombos: [String: RiskClass] = [
        "cmd+,": .settings,
        "cmd+q": .quit, "cmd+option+q": .quit, "cmd+shift+q": .quit, "cmd+shift+option+q": .quit, "cmd+ctrl+q": .system, "cmd+option+escape": .quit, "cmd+backspace": .delete, "cmd+option+backspace": .delete,
        "cmd+shift+backspace": .delete, "cmd+shift+option+backspace": .delete,
    ]

    static let modifierOrder: [Modifier] = [.command, .shift, .option, .control, .function]

    /// The combination as the keyboard receives it: the modifiers the step writes and those earlier steps still hold,
    /// each once and in one fixed order, so `shift+cmd+backspace` and `cmd+shift+backspace` are the same shortcut.
    package static func canonical(_ combo: KeyCombo, held: [Modifier] = []) -> KeyCombo {
        let down = Set(combo.modifiers + held)
        return KeyCombo(key: KeyCombo.canonicalKey(combo.key.lowercased()), modifiers: modifierOrder.filter(down.contains))
    }

    static let deniedApps: Set<String> = ["com.apple.keychainaccess", "com.apple.Passwords", "com.apple.Terminal", "com.googlecode.iterm2",
                                          "dev.warp.Warp-Stable", "com.1password.1password", "com.bitwarden.desktop"]
    /// Names of the denied apps, so a launch or activation can be refused before the app is even started.
    static let deniedNames: Set<String> = ["keychain access", "schlüsselbundverwaltung", "passwords", "passwörter", "terminal", "iterm",
                                           "iterm2", "warp", "1password", "1password 7", "bitwarden"]
    static let systemApps: Set<String> = ["com.apple.systempreferences", "com.apple.Settings"]

    public var extraDenied: Set<String>

    public init(extraDenied: Set<String> = []) { self.extraDenied = extraDenied }

    public func isDenied(_ app: AppRef) -> Bool {
        if isDenied(name: app.name) { return true }
        guard let id = app.bundleId else { return false }
        return Self.deniedApps.contains(id) || extraDenied.contains(id)
    }

    /// Whether a launch or activation query names a denied app (by bundle id or app name).
    /// Strips default-ignorable characters and folds case, diacritics, and width to match `AppMatch.fold` (R3-06).
    public func isDenied(name query: String) -> Bool {
        let visible = query.unicodeScalars.lazy
            .filter { !$0.properties.isDefaultIgnorableCodePoint }
            .map { $0.properties.isWhitespace ? " " : $0 }
        var q = String(String.UnicodeScalarView(visible)).trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip only an actual trailing `.app` suffix (never corrupting `com.apple.*` bundle identifiers).
        if q.lowercased().hasSuffix(".app") {
            q = String(q.dropLast(4))
        }
        let lower = q.lowercased()
        if Self.deniedApps.contains(where: { $0.lowercased() == lower }) { return true }
        if extraDenied.contains(where: { $0.lowercased() == lower }) { return true }
        let folded = q.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        if Self.deniedNames.contains(lower) { return true }
        return Self.deniedNames.contains(where: {
            $0.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil) == folded
        })
    }

    /// Lowercased and composed: a name typed with combining marks ("o" + "¨") is the same word as its composed form.
    static func normalized(_ s: String) -> String {
        s.precomposedStringWithCanonicalMapping.lowercased().replacingOccurrences(of: "’", with: "'")
    }

    /// Product names written in two humps: together the humps say nothing about what a control does.
    static let productNames: Set<String> = ["postscript", "sharepoint", "paypal"]

    /// A control named by a developer identifier alone ("deleteButton", "MoveToTrash", "sendMessage:",
    /// "toolbar.delete") names its command in camel case: its words are set apart, except the two halves of a product
    /// name ("postScriptName"). A label with spaces is left as written ("Save as PostScript…").
    static func words(_ name: String) -> String {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let separators: Set<Character> = ["_", ":", ".", "-"]
        guard t.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || separators.contains($0)) }) else { return name }
        var words: [String] = []
        for part in t.split(whereSeparator: separators.contains) {
            let humps = part.replacingOccurrences(of: #"(?<=[a-z0-9])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])|(?<=[A-Za-z])(?=[0-9])"#, with: " ", options: .regularExpression)
            for word in humps.split(separator: " ") {
                if let last = words.last, productNames.contains((last + word).lowercased()) { words[words.count - 1] = last + word } else { words.append(String(word)) }
            }
        }
        return words.joined(separator: " ")
    }

    /// The forms an English risk word takes in a sentence ("deletes", "deleted", "deleting", "submitted"), never
    /// another word that merely begins with it ("eraser", "publisher", "quite"). "post" and "pay" stay as they are:
    /// what follows them is mostly another word ("postal", "postpone", "payment").
    static func inflected(_ word: String) -> String {
        let core = NSRegularExpression.escapedPattern(for: word)
        guard word.allSatisfy({ $0.isASCII && $0.isLetter }), !["post", "pay"].contains(word), let last = word.last else { return core }
        return last == "e" ? String(core.dropLast()) + "(?:e[sd]?|ing)" : core + "(?:e?s|\(last)?(?:ed|ing))?"
    }

    /// Two patterns per risk word, each for the whole word (under one of its prefixes): "Eraser" does not erase,
    /// "Shared" does not share, "verteilen" is not "teilen". A control's name carries the word as it is; a dialog's
    /// sentence may inflect it ("will be deleted", "is being removed"). Arabic attaches its article, conjunctions and
    /// object pronouns to the word, so those may stand around it ("الحذف", "وحذف", "حذفها").
    static let matchers: [(risk: RiskClass, word: String, name: NSRegularExpression, sentence: NSRegularExpression)] = patterns.flatMap { risk, words in
        words.map { word in
            let arabic = word.unicodeScalars.contains { (0x0600...0x06FF).contains($0.value) }
            let composed = word.precomposedStringWithCanonicalMapping
            let prefix = prefixes.first { $0.words.contains(word) }.map { "(?:\($0.pattern))?" } ?? ""
            let start = "(?<![\\p{L}\\p{N}])" + (arabic ? "[وفبلكا]{0,3}" : prefix)
            let end = (arabic ? "(?:ها|هم|هن|ه)?" : "") + "(?![\\p{L}\\p{N}])"
            return (risk, word, try! NSRegularExpression(pattern: start + NSRegularExpression.escapedPattern(for: composed) + end),
                    try! NSRegularExpression(pattern: start + (arabic ? NSRegularExpression.escapedPattern(for: composed) : inflected(composed)) + end))
        }
    }

    /// Every risk word `text` names, in the order of `patterns`. `inSentence` reads `text` as prose (a dialog's message)
    /// instead of a control's name.
    static func matches(_ text: String, inSentence: Bool = false) -> [(RiskClass, String)] {
        var t = normalized(words(text))
        t = harmless.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: " ")
        let range = NSRange(t.startIndex..., in: t)
        return matchers.filter { m in
            inSentence ? !nameOnly.contains(m.word) && m.sentence.firstMatch(in: t, range: range) != nil : m.name.firstMatch(in: t, range: range) != nil
        }.map { ($0.risk, $0.word) }
    }

    static func match(_ text: String, inSentence: Bool = false) -> (RiskClass, String)? { matches(text, inSentence: inSentence).first }

    /// "Widerrufen: Löschen", "Löschen widerrufen"): the edit happened in the app and stays undoable.
    static let undoRedo = try! NSRegularExpression(
        pattern: #"^\s*(?:undo|redo|rückgängig|widerrufen|wiederholen|تراجع)(?![\p{L}\p{N}])|(?<![\p{L}\p{N}])(?:widerrufen|rückgängig machen)\s*(?:…|\.\.\.)?\s*$"#,
        options: [.caseInsensitive])

    static func undoesOrRedoes(_ title: String) -> Bool {
        let t = normalized(title)
        return undoRedo.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil
    }

    private static func menuRisk(_ path: [String]) -> RiskClass? {
        guard let leaf = path.last, !undoesOrRedoes(leaf) else { return nil }
        if opensSettings(leaf) { return .settings }
        return onlyReplaces(leaf) ? nil : match(leaf)?.0
    }

    static let confirmLabels = ["ok", "ja", "yes", "bestätigen", "confirm", "fortfahren", "continue", "weiter", "nochmal", "موافق", "نعم"]

    /// Verbs that carry out what a dialog's sentence announces though no risk word names them ("Clear History",
    /// "Reset", "Abmelden"), as a label's first word or words.
    static let carryOutVerbs = ["clear", "empty", "reset", "revert", "proceed", "sign out", "log out", "turn off", "disable",
                                "leeren", "zurücksetzen", "abmelden", "ausschalten", "deaktivieren", "إعادة تعيين", "تسجيل الخروج"]

    static func isConfirmLabel(_ names: [String]) -> Bool {
        names.contains { n in
            let label = normalized(n).trimmingCharacters(in: .whitespacesAndNewlines)
            if confirmLabels.contains(label) { return true }
            return carryOutVerbs.contains { verb in
                guard label.hasPrefix(verb) else { return false }
                let rest = label.dropFirst(verb.count)
                return rest.first.map { !$0.isLetter && !$0.isNumber } ?? true
            }
        }
    }
}

extension SafetyGate {
    package static func risks(app: AppRef, names: [String] = [], key: KeyCombo? = nil, path: [String]? = nil,
                              commands: [MenuCommand] = [], dialog: String? = nil, buttons: [String] = [],
                              multiline: Bool = false) -> Set<RiskClass> {
        var risks = Set<RiskClass>()
        if let bundle = app.bundleId, systemApps.contains(bundle) { risks.insert(.system) }
        func classify(_ text: String, sentence: Bool = false) {
            if opensSettings(text) { risks.insert(.settings) }
            for (risk, _) in matches(text, inSentence: sentence) { risks.insert(risk) }
        }
        for name in names { classify(name) }
        if let dialog, isConfirmLabel(names) { classify(dialog, sentence: true) }
        if let path, let risk = menuRisk(path) { risks.insert(risk) }
        if let key {
            let k = canonical(key)
            if let risk = riskyCombos[k.description] { risks.insert(risk) }
            if k.modifiers.contains(.command) || k.modifiers.contains(.control) {
                for cmd in commands where cmd.enabled {
                    if let s = cmd.shortcut.flatMap(KeyCombo.init(parsing:)), canonical(s) == k,
                       let risk = menuRisk(cmd.path) { risks.insert(risk) }
                }
            }
            if let dialog, !multiline, ["return", "keypadenter", "space"].contains(k.key) {
                for button in buttons { classify(button) }
                classify(dialog, sentence: true)
            }
        }
        return risks
    }

    package static func require(_ risks: Set<RiskClass>, allow: Set<RiskClass>) throws {
        let missing = risks.subtracting(allow).map(\.rawValue).sorted()
        if !missing.isEmpty { throw DesktopError.refused("authorization required for " + missing.joined(separator: ", ")) }
    }
}
