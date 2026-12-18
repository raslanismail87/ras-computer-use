import Foundation

/// Classifies steps as irreversible or outward-facing before they run. Patterns are multilingual (en/de/ar); an optional
/// judge can only add gating, never remove it.
public struct SafetyGate: Sendable {
    public struct Decision: Sendable, Equatable {
        public var risk: RiskClass
        public var reason: String
        /// The step makes a choice that is the person's to make (a document the goal does not name): it does not run
        /// whatever the caller allows, and the run ends asking for help.
        public var refused: Bool

        public init(risk: RiskClass, reason: String, refused: Bool = false) {
            self.risk = risk
            self.reason = reason
            self.refused = refused
        }

        /// Whether the caller's `allow` lets the step run.
        public func isLifted(by allow: Set<RiskClass>) -> Bool { !refused && allow.contains(risk) }
    }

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
    static func canonical(_ combo: KeyCombo, held: [Modifier] = []) -> KeyCombo {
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

    /// Deterministic classification from the step and the names of the element it will act on.
    public func classify(step: Step, elementNames: [String], dialogText: String?, app: AppRef) -> Decision? {
        classify(ActionIntent(step: step, app: app, targetNames: elementNames, dialogText: dialogText))
    }

    /// Classifies what an action will do, whatever transport reaches the control: accessibility, a visual mark, an OCR
    /// hit or a point all act on the control at that place, and Return confirms a dialog's default button.
    public func classify(_ intent: ActionIntent) -> Decision? {
        let step = intent.step, app = intent.app, elementNames = intent.targetNames + intent.targetDescriptions
        let dialogText = intent.dialogText
        // Releasing a key only ends a hold (the press was judged when it went down), and a release must always go out.
        if step.action == .keyup { return nil }
        let role = intent.targetRole ?? step.target?.role
        // Input meant for text reaches a control that takes none by clicking it, which operates the control.
        let clicksControl = [.focus, .type, .set, .paste].contains(step.action) && role.map { !Self.takesText($0, for: step.action) } == true
        if let id = app.bundleId, Self.systemApps.contains(id), ![.wait, .hover, .scroll, .scrollTo, .read, .conditional].contains(step.action),
           !(step.action == .focus && role.map { Self.takesText($0, for: .focus) } == true) {
            return Decision(risk: .system, reason: "changes in System Settings")
        }
        // Return (or Enter) in a dialog presses its default button, whichever transport delivers the key, unless it
        // starts a new line in the text area that receives it.
        func confirmsDialog(_ modifiers: [Modifier], insertsLine: Bool) -> Decision? {
            guard modifiers.isEmpty || modifiers == [.command], intent.inDialog, !insertsLine else { return nil }
            for name in intent.dialogButtons {
                if let (risk, w) = Self.match(name) { return Decision(risk: risk, reason: "Return may confirm '\(name)' (\(w))") }
            }
            if let dialogText, let (risk, w) = Self.match(dialogText, inSentence: true) {
                return Decision(risk: risk, reason: "Return confirms a dialog that mentions '\(w)'")
            }
            return nil
        }
        func operatesControl() -> Decision? {
            if let name = elementNames.first(where: Self.opensSettings) {
                return Decision(risk: .settings, reason: "opens the app's preferences ('\(name)')")
            }
            for name in elementNames where !(intent.besideSearchField && !intent.inDialog && Self.onlyReplaces(name)) {
                if let (risk, w) = Self.match(name) { return Decision(risk: risk, reason: "button '\(name)' (\(w))") }
            }
            if let dialogText, Self.isConfirmLabel(elementNames), let (risk, w) = Self.match(dialogText, inSentence: true) {
                return Decision(risk: risk, reason: "confirming a dialog that mentions '\(w)'")
            }
            return nil
        }
        if clicksControl, let d = operatesControl() { return d }
        switch step.action {
        case .escalate:
            return Decision(risk: .discard, reason: step.text ?? "the plan asked for a decision")
        case .key, .keydown:
            // A key pressed while earlier steps hold modifiers down is the shortcut of both together.
            guard let combo = step.text.flatMap(KeyCombo.init(parsing:)).map({ Self.canonical($0, held: intent.heldModifiers) }) else { return nil }
            if let risk = Self.riskyCombos[combo.description] {
                return Decision(risk: risk, reason: "shortcut \(combo)")
            }
            // A plain key edits text even where a menu command also lists it (Backspace for Delete).
            if combo.modifiers.contains(.command) || combo.modifiers.contains(.control) {
                for command in intent.menu where command.enabled || command.stale {
                    guard let shortcut = command.shortcut.flatMap(KeyCombo.init(parsing:)), Self.canonical(shortcut) == combo,
                          let d = Self.menuDecision(command.path) else { continue }
                    return Decision(risk: d.risk, reason: "shortcut \(combo) runs " + d.reason)
                }
            }
            return ["return", "enter", "keypadenter"].contains(combo.key) ? confirmsDialog(combo.modifiers, insertsLine: intent.returnInsertsText) : nil
        case .type where step.text?.contains(where: \.isNewline) == true:
            // A line break in typed text is the Return key. The text goes to the element the step names, which need
            // not have focus yet, and only without one to the focused element. The rest of the text, like pasted
            // text, is ordinary input.
            let insertsLine = (intent.targetRole ?? step.target?.role).map { $0 == "AXTextArea" } ?? intent.returnInsertsText
            if let d = Self.openPanelChoice(step.text, buttons: intent.dialogButtons, goal: intent.goal) { return d }
            return confirmsDialog(Self.canonical(KeyCombo(key: "return"), held: intent.heldModifiers).modifiers, insertsLine: insertsLine)
        case .menu:
            guard let path = step.menu else { return nil }
            if let d = Self.recentDocumentChoice(path, goal: intent.goal) { return d }
            return Self.menuDecision(path)
        case .press, .click, .dclick, .drag, .draw:
            if role == "AXMenuItem", let name = intent.targetNames.first,
               let d = Self.recentDocumentChoice(intent.targetContainers.reversed() + [name], goal: intent.goal) { return d }
            // A stroke is pointer input like a click or a drag: it operates the control it is drawn on.
            return operatesControl()
        case .type, .paste, .set:
            return Self.openPanelChoice(step.text, buttons: intent.dialogButtons, goal: intent.goal)
        case .fill:
            for entry in step.fillEntries ?? [] {
                if let d = Self.openPanelChoice(entry.value, buttons: intent.dialogButtons, goal: intent.goal) { return d }
            }
            return nil
        case .adjust:
            return operatesControl()
        case .app, .launch:
            if let name = step.text, isDenied(name: name) {
                return Decision(risk: .system, reason: "'\(name)' is a denied app (passwords, keychain or terminal)", refused: true)
            }
            return nil
        case .openFile:
            if let path = step.text, let d = sensitivePathDecision(path) { return d }
            return Self.openFileChoice(step.text, goal: intent.goal)
        case .read, .scan:
            if role == "AXSecureTextField" {
                return Decision(risk: .system, reason: "refused to read text from a secure password field", refused: true)
            }
            return nil
        case .scrollTo, .conditional, .ensure:
            return nil
        default:
            return nil
        }
    }

    /// Edit › Undo and Redo, which AppKit titles after the edit they take back or make again ("Undo Delete",
    /// "Widerrufen: Löschen", "Löschen widerrufen"): the edit happened in the app and stays undoable.
    static let undoRedo = try! NSRegularExpression(
        pattern: #"^\s*(?:undo|redo|rückgängig|widerrufen|wiederholen|تراجع)(?![\p{L}\p{N}])|(?<![\p{L}\p{N}])(?:widerrufen|rückgängig machen)\s*(?:…|\.\.\.)?\s*$"#,
        options: [.caseInsensitive])

    static func undoesOrRedoes(_ title: String) -> Bool {
        let t = normalized(title)
        return undoRedo.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil
    }

    public static func menuDecision(_ path: [String]) -> Decision? {
        guard let leaf = path.last, !undoesOrRedoes(leaf) else { return nil }
        if opensSettings(leaf) { return Decision(risk: .settings, reason: "opens the app's preferences ('\(path.joined(separator: " › "))')") }
        if !onlyReplaces(leaf), let (risk, w) = match(leaf) {
            return Decision(risk: risk, reason: "menu command '\(path.joined(separator: " › "))' (\(w))")
        }
        return nil
    }

    static func folded(_ s: String) -> String { Resolver.fold(normalized(s)) }

    static func containsPhrase(_ text: String, _ phrase: String) -> Bool {
        var from = text.startIndex
        while let r = text.range(of: phrase, range: from..<text.endIndex) {
            let before = r.lowerBound == text.startIndex ? nil : text[text.index(before: r.lowerBound)]
            let after = r.upperBound == text.endIndex ? nil : text[r.upperBound]
            if !(before?.isLetter ?? false || before?.isNumber ?? false), !(after?.isLetter ?? false || after?.isNumber ?? false) { return true }
            from = text.index(after: r.lowerBound)
        }
        return false
    }

    /// Whether `goal` names the document `name`: as a whole word, case and accents aside, with or without its
    /// extension, without the " — folder" a menu adds to tell two documents of one name apart. A name of one or two
    /// characters ("A", "Q3") counts only quoted or with an extension: alone it is mostly a column, a key or a word.
    static func names(_ goal: String, document name: String) -> Bool {
        let g = folded(goal)
        var n = folded(name)
        if let dash = n.range(of: " — ") { n = String(n[..<dash.lowerBound]) }
        // Some apps list a recent document by its path.
        if let file = n.split(separator: "/").last, file.count < n.count { n = String(file) }
        var forms = [n]
        if let dot = n.lastIndex(of: "."), dot != n.startIndex {
            let ext = n[n.index(after: dot)...]
            if (1...10).contains(ext.count), ext.contains(where: \.isLetter), ext.allSatisfy({ $0.isLetter || $0.isNumber }) { forms.append(String(n[..<dot])) }
        }
        return forms.contains { form in
            guard !form.isEmpty else { return false }
            if form.count > 2 { return containsPhrase(g, form) }
            let quotes = "\"'“”„‚‘’«»"
            let escaped = NSRegularExpression.escapedPattern(for: form)
            let pattern = "(?<![\\p{L}\\p{N}])" + escaped + "\\.\\p{L}" + "|[\(quotes)]" + escaped + "[\(quotes)]"
            return g.range(of: pattern, options: .regularExpression) != nil
        }
    }

    static func isRecentDocumentsMenu(_ title: String) -> Bool {
        let t = folded(title)
        return UIWords.recentDocuments.contains { containsPhrase(t, $0) }
    }

    /// Opening a document from a recent-documents submenu that the goal does not name chooses that document on the
    /// person's behalf, and later steps edit whatever it holds. A nil `goal` leaves the choice to whoever wrote the step.
    static func recentDocumentChoice(_ path: [String], goal: String?) -> Decision? {
        guard let goal, path.count >= 2, let leaf = path.last, path.dropLast().contains(where: isRecentDocumentsMenu) else { return nil }
        let command = folded(leaf).trimmingCharacters(in: CharacterSet(charactersIn: "….").union(.whitespaces))
        guard !command.isEmpty, !UIWords.recentMenuCommands.contains(command), !names(goal, document: leaf) else { return nil }
        return Decision(risk: .overwrite, reason: "the goal does not name '\(leaf)'; opening it from the recent documents ('\(path.joined(separator: " › "))') "
                        + "would choose a document on the person's behalf. Ask which document to use, or name it in the goal", refused: true)
    }

    /// A path typed into an Open panel (a dialog with an Open button and no Save button) chooses the file it ends in.
    static func openPanelChoice(_ text: String?, buttons: [String], goal: String?) -> Decision? {
        guard let goal, let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), text.contains("/") || text.hasPrefix("~"),
              !text.hasSuffix("/"), let file = text.split(separator: "/").last.map(String.init), !file.isEmpty else { return nil }
        let labels = Set(buttons.map { folded($0) })
        let saves = UIWords.groups.filter { ["save", "save as", "export"].contains($0[0]) }.joined().map(Resolver.fold)
        guard let opens = UIWords.byWord["open"], opens.contains(where: { labels.contains(Resolver.fold($0)) }),
              !saves.contains(where: labels.contains) else { return nil }
        if containsPhrase(folded(goal), folded(text)) || names(goal, document: file) { return nil }
        return Decision(risk: .overwrite, reason: "the goal does not name '\(file)'; opening '\(text)' would choose a document on the person's behalf. "
                        + "Ask which document to use, or name it in the goal", refused: true)
    }

    /// Sensitive directory names and filenames that `open "/abs/path"` must never open (credentials, keys, keychains, system auth).
    private static let sensitiveDirectories: Set<String> = [".ssh", ".gnupg", ".aws", ".kube"]
    private static let sensitiveFilenames: Set<String> = [
        ".netrc", ".npmrc", ".pypirc", ".git-credentials",
        "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", "authorized_keys", "known_hosts",
        "credentials", "credentials.json", "secrets.json",
        "keychain-2.db", "login.keychain-db", "login.keychain",
        "sudoers", "master.passwd", "shadow",
    ]
    private static let envTemplateSuffixes: Set<String> = [".env.example", ".env.sample", ".env.template"]
    private static let sensitivePrefixes: [String] = ["/system/", "/private/var/db/", "/var/db/", "/private/etc/sudoers", "/etc/sudoers", "/private/etc/shadow", "/etc/shadow", "/private/etc/master.passwd", "/etc/master.passwd"]

    /// Refuses sensitive paths (SSH/GPG/AWS/Kube credentials, Keychains, `.env`, system auth files, `..` traversal, denied `.app` bundles).
    public func sensitivePathDecision(_ rawPath: String) -> Decision? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if (trimmed as NSString).pathComponents.contains("..") {
            return Decision(risk: .system, reason: "refused to open path '\(rawPath)' containing '..' traversal", refused: true)
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let standardized = (expanded as NSString).standardizingPath
        let lowerPath = standardized.lowercased()
        let components = (standardized as NSString).pathComponents.map { $0.lowercased() }
        if let dir = components.first(where: { Self.sensitiveDirectories.contains($0) }) {
            return Decision(risk: .system, reason: "refused to open sensitive path '\(rawPath)' inside '\(dir)'", refused: true)
        }
        if lowerPath.contains("/library/keychains/") || lowerPath.hasSuffix("/library/keychains") {
            return Decision(risk: .system, reason: "refused to open sensitive Keychains path '\(rawPath)'", refused: true)
        }
        if Self.sensitivePrefixes.contains(where: { lowerPath == $0 || lowerPath.hasPrefix($0) }) {
            return Decision(risk: .system, reason: "refused to open protected system path '\(rawPath)'", refused: true)
        }
        let base = (standardized as NSString).lastPathComponent.lowercased()
        if Self.sensitiveFilenames.contains(base) || ((base == ".env" || base.hasPrefix(".env.")) && !Self.envTemplateSuffixes.contains(base)) {
            return Decision(risk: .system, reason: "refused to open sensitive credential/environment file '\(rawPath)'", refused: true)
        }
        if lowerPath.contains("/.docker/config.json") {
            return Decision(risk: .system, reason: "refused to open sensitive Docker credentials '\(rawPath)'", refused: true)
        }
        if base.hasSuffix(".app"), isDenied(name: base) {
            return Decision(risk: .system, reason: "'\(rawPath)' names a denied app (passwords, keychain or terminal)", refused: true)
        }
        return nil
    }

    /// Direct `open "/abs/path"` in a planned run refuses any existing document the goal does not name (never lifted by `allow`).
    static func openFileChoice(_ path: String?, goal: String?) -> Decision? {
        guard let goal, let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let expanded = (raw as NSString).expandingTildeInPath
        let standardized = (expanded as NSString).standardizingPath
        let file = (standardized as NSString).lastPathComponent
        guard !file.isEmpty, file != "/" else { return nil }
        if containsPhrase(folded(goal), folded(raw)) || containsPhrase(folded(goal), folded(expanded)) || names(goal, document: file) {
            return nil
        }
        return Decision(risk: .overwrite, reason: "the goal does not name '\(file)'; opening '\(raw)' would choose a document on the person's behalf. "
                        + "Ask which document to use, or name it in the goal", refused: true)
    }

    /// Names of the elements that enclose `el`, nearest first (a menu item's submenu, then its menu).
    public static func containerNames(of el: UIElement, in snap: Snapshot) -> [String] {
        var out: [String] = []
        var seen: Set<String> = [el.ref]
        var ref = el.parentRef
        while let r = ref, seen.insert(r).inserted, let parent = snap.element(r) {
            out += parent.names
            ref = parent.parentRef
        }
        return out
    }

    /// Roles that take typed text, and spreadsheet cells and rows, which take it through their table: input aimed at
    /// one of these does not operate a control. A web area takes it at the page's focused field; its own names are the
    /// page's title, not a control's.
    static let textTakingRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField", "AXIncrementor",
                                               "AXDateField", "AXTimeField", "AXCell", "AXRow", "AXWebArea"]

    /// Controls whose value `set` writes through accessibility (as plan admission accepts them).
    static let valueRoles: Set<String> = ["AXSlider", "AXPopUpButton"]

    static func takesText(_ role: String, for action: StepAction) -> Bool {
        textTakingRoles.contains(role) || action == .set && valueRoles.contains(role)
    }

    /// A key on an on-screen keypad (its group holds eight or more single-digit buttons): its "delete" or "clear"
    /// erases typed input, not data.
    public static func isKeypadKey(_ el: UIElement, in snap: Snapshot) -> Bool {
        guard let parent = el.parentRef else { return false }
        let digits = snap.elements.filter { e in
            e.parentRef == parent && e.role == "AXButton" && e.names.contains { $0.count == 1 && $0.first!.isNumber }
        }
        return Set(digits.compactMap { e in e.names.first { $0.count == 1 && $0.first!.isNumber } }).count >= 8
    }

    public struct ActionIntent: Sendable {
        public var step: Step
        public var app: AppRef
        /// Names of the control the action reaches: the resolved element, or the control under a mark, OCR hit or point.
        public var targetNames: [String]
        /// What the plan called a visual or text target ("the Delete button", OCR text "Remove").
        public var targetDescriptions: [String]
        public var dialogText: String?
        /// Buttons of the dialog in front, which Return may press.
        public var dialogButtons: [String]
        public var inDialog: Bool
        /// Return would insert a line into the focused multi-line text area instead of confirming.
        public var returnInsertsText: Bool
        /// The role of the element the step names, once resolved: typed text goes there, not to the focused element.
        public var targetRole: String?
        /// The control's window has a search field (a find bar or Find & Replace panel), where Replace edits text.
        public var besideSearchField: Bool
        /// Modifier keys earlier `keydown` steps still hold: they are part of whatever key this step presses.
        public var heldModifiers: [Modifier]
        /// The app's menu commands: a key combination runs the command whose shortcut it is.
        public var menu: [MenuCommand]
        /// What the person asked for (the goal, its criterion and supplied values): a document it does not name is not
        /// the run's to choose. Nil when the steps are the caller's own.
        public var goal: String?
        /// Names of the elements enclosing the target, nearest first (`SafetyGate.containerNames`).
        public var targetContainers: [String]
        /// Optional visual mark metadata (`m#`) whose OCR text and enclosing panel context feed risk classification.
        public var visualMark: VisualMark?

        public init(step: Step, app: AppRef, targetNames: [String] = [], targetDescriptions: [String] = [], dialogText: String? = nil,
                    dialogButtons: [String] = [], inDialog: Bool = false, returnInsertsText: Bool = false, besideSearchField: Bool = false,
                    heldModifiers: [Modifier] = [], targetRole: String? = nil, menu: [MenuCommand] = [], goal: String? = nil,
                    targetContainers: [String] = [], visualMark: VisualMark? = nil) {
            self.menu = menu
            self.goal = goal
            self.targetContainers = targetContainers
            self.besideSearchField = besideSearchField
            self.heldModifiers = heldModifiers
            self.targetRole = targetRole
            self.step = step
            self.app = app
            self.visualMark = visualMark
            var names = targetNames
            if let ocr = visualMark?.ocrText?.trimmingCharacters(in: .whitespacesAndNewlines), !ocr.isEmpty, !names.contains(ocr) {
                names.append(ocr)
            }
            self.targetNames = names
            self.targetDescriptions = targetDescriptions
            var mergedDialog = dialogText
            if let panel = visualMark?.enclosingPanelText?.trimmingCharacters(in: .whitespacesAndNewlines), !panel.isEmpty {
                if let existing = mergedDialog, !existing.isEmpty {
                    if !existing.contains(panel) { mergedDialog = existing + "\n" + panel }
                } else {
                    mergedDialog = panel
                }
            }
            self.dialogText = mergedDialog
            self.dialogButtons = dialogButtons
            self.inDialog = inDialog || mergedDialog != nil
            self.returnInsertsText = returnInsertsText
        }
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
