import Foundation

/// Classifies steps as irreversible or outward-facing before they run. Patterns are multilingual (en/de/ar); an optional
/// judge can only add gating, never remove it.
public struct SafetyGate: Sendable {
    public struct Decision: Sendable, Equatable {
        public var risk: RiskClass
        public var reason: String
    }

    static let patterns: [(RiskClass, [String])] = [
        (.overwrite, ["overwrite", "überschreiben", "uberschreiben"] + replaceWords),
        (.delete, ["delete", "remove", "trash", "erase", "löschen", "loschen", "entfernen", "papierkorb", "in den papierkorb", "حذف", "مسح", "إزالة"]),
        (.send, ["send", "submit", "publish", "post ", "share", "senden", "absenden", "versenden", "veröffentlichen", "teilen", "إرسال", "ارسال", "نشر"]),
        (.purchase, ["buy", "purchase", "checkout", "pay ", "order now", "kaufen", "bezahlen", "bestellen", "zahlungspflichtig", "شراء", "ادفع", "دفع"]),
        (.discard, ["don't save", "do not save", "discard", "nicht sichern", "nicht speichern", "verwerfen", "ohne sichern", "dontsave", "عدم الحفظ", "تجاهل"]),
        (.quit, ["quit", "beenden", "force quit", "sofort beenden", "إنهاء"]),
    ]

    /// Replacing is overwriting when an existing item is replaced (a file the save panel asks about); replacing text
    /// (a menu's Find and Replace, a find bar's Replace All) is an edit that can be undone.
    static let replaceWords = ["replace", "ersetzen", "استبدال", "استبدل"]

    static func onlyReplaces(_ text: String) -> Bool {
        let t = normalized(text)
        return replaceWords.contains { t.contains($0) } && !patterns.contains { risk, words in
            words.contains { w in !replaceWords.contains(w) && (" " + t + " ").contains(w) }
        }
    }

    /// Commands that open an app's own preferences (changes there persist beyond the task).
    static let settingsPattern = try! NSRegularExpression(pattern: #"^\s*(preferences|settings|einstellungen|optionen|options|réglages|préférences|configure\b.*|.*\beinrichten|konfigurieren|الإعدادات|التفضيلات|خيارات)\s*(…|\.\.\.)?\s*$"#, options: [.caseInsensitive])

    static func opensSettings(_ title: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespaces)
        return settingsPattern.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil
    }

    static let riskyCombos: [String: RiskClass] = [
        "cmd+,": .settings,
        "cmd+q": .quit, "cmd+option+escape": .quit, "cmd+backspace": .delete, "cmd+option+backspace": .delete,
        "cmd+shift+backspace": .delete, "cmd+shift+option+backspace": .delete,
    ]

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
    public func isDenied(name query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ".app", with: "")
        return Self.deniedApps.contains(q) || extraDenied.contains(q) || Self.deniedNames.contains(q.lowercased())
    }

    static func normalized(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "’", with: "'")
    }

    static func match(_ text: String) -> (RiskClass, String)? {
        let t = " " + normalized(text) + " "
        for (risk, words) in patterns {
            for w in words where t.contains(w) { return (risk, w) }
        }
        return nil
    }

    /// Deterministic classification from the step and the names of the element it will act on.
    public func classify(step: Step, elementNames: [String], dialogText: String?, app: AppRef) -> Decision? {
        classify(ActionIntent(step: step, app: app, targetNames: elementNames, dialogText: dialogText))
    }

    /// Classifies what an action will do, whatever transport reaches the control: accessibility, a visual mark, an OCR
    /// hit or a point all act on the control at that place, and Return confirms a dialog's default button.
    public func classify(_ intent: ActionIntent) -> Decision? {
        let step = intent.step, app = intent.app, elementNames = intent.targetNames + intent.targetDescriptions
        let dialogText = intent.dialogText
        if let id = app.bundleId, Self.systemApps.contains(id), ![.wait, .hover, .scroll, .focus].contains(step.action) {
            return Decision(risk: .system, reason: "changes in System Settings")
        }
        switch step.action {
        case .escalate:
            return Decision(risk: .discard, reason: step.text ?? "the plan asked for a decision")
        case .key:
            guard let combo = step.text.flatMap(KeyCombo.init(parsing:)) else { return nil }
            if let risk = Self.riskyCombos[combo.description] {
                return Decision(risk: risk, reason: "shortcut \(combo)")
            }
            // Return (or Enter) in a dialog presses its default button, whichever transport delivers the key.
            if ["return", "enter", "keypadenter"].contains(combo.key), combo.modifiers.isEmpty || combo.modifiers == [.command],
               intent.inDialog, !intent.returnInsertsText {
                for name in intent.dialogButtons {
                    if let (risk, w) = Self.match(name) { return Decision(risk: risk, reason: "Return may confirm '\(name)' (\(w))") }
                }
                if let dialogText, let (risk, w) = Self.match(dialogText) {
                    return Decision(risk: risk, reason: "Return confirms a dialog that mentions '\(w)'")
                }
            }
            return nil
        case .menu:
            if let leaf = step.menu?.last, Self.opensSettings(leaf) {
                return Decision(risk: .settings, reason: "opens the app's preferences ('\(step.menu!.joined(separator: " › "))')")
            }
            if let leaf = step.menu?.last, !Self.onlyReplaces(leaf), let (risk, w) = Self.match(leaf) {
                return Decision(risk: risk, reason: "menu command '\(step.menu!.joined(separator: " › "))' (\(w))")
            }
            return nil
        case .press, .click, .dclick, .drag:
            if let name = elementNames.first(where: Self.opensSettings) {
                return Decision(risk: .settings, reason: "opens the app's preferences ('\(name)')")
            }
            for name in elementNames where !(intent.besideSearchField && !intent.inDialog && Self.onlyReplaces(name)) {
                if let (risk, w) = Self.match(name) { return Decision(risk: risk, reason: "button '\(name)' (\(w))") }
            }
            if let dialogText, Self.isConfirmLabel(elementNames), let (risk, w) = Self.match(dialogText) {
                return Decision(risk: risk, reason: "confirming a dialog that mentions '\(w)'")
            }
            return nil
        default:
            return nil
        }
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
        /// Return would insert a line into a multi-line text area instead of confirming.
        public var returnInsertsText: Bool
        /// The control's window has a search field (a find bar or Find & Replace panel), where Replace edits text.
        public var besideSearchField: Bool

        public init(step: Step, app: AppRef, targetNames: [String] = [], targetDescriptions: [String] = [], dialogText: String? = nil,
                    dialogButtons: [String] = [], inDialog: Bool = false, returnInsertsText: Bool = false, besideSearchField: Bool = false) {
            self.besideSearchField = besideSearchField
            self.step = step
            self.app = app
            self.targetNames = targetNames
            self.targetDescriptions = targetDescriptions
            self.dialogText = dialogText
            self.dialogButtons = dialogButtons
            self.inDialog = inDialog || dialogText != nil
            self.returnInsertsText = returnInsertsText
        }
    }

    static let confirmLabels = ["ok", "ja", "yes", "bestätigen", "confirm", "fortfahren", "continue", "weiter", "nochmal", "موافق", "نعم"]

    static func isConfirmLabel(_ names: [String]) -> Bool {
        names.contains { n in confirmLabels.contains(normalized(n).trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}
