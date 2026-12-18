import Foundation

public enum TextEntryController {
    /// True when `text` contains any tab or newline character/scalar (including CRLF grapheme clusters `\r\n`,
    /// CR, LF, VT, FF, NEL, LS, PS), matching native keyboard delivery's `c == "\t" || c.isNewline`.
    public static func containsTaintedNavigation(_ text: String) -> Bool {
        text.contains { $0 == "\t" || $0.isNewline } || text.unicodeScalars.contains { s in
            s == "\t" || s == "\n" || s == "\r" || s == "\u{000B}" || s == "\u{000C}"
                || s == "\u{0085}" || s == "\u{2028}" || s == "\u{2029}"
        }
    }

    /// Effective displayed value of a control: Qt `AXComboBox` and some `AXPopUpButton` controls report their active
    /// selection in `title` while leaving `value` empty/nil.
    public static func effectiveControlValue(_ el: UIElement) -> String? {
        if let v = el.value, !v.isEmpty { return v }
        if el.role == "AXComboBox" || el.role == "AXPopUpButton" { return el.title ?? el.value }
        return el.value
    }

    private static let plainDecimalRegex = try! NSRegularExpression(pattern: #"^\s*[-+]?\d+[.,]\d+\s*$"#)
    private static let fieldCommaDecimalRegex = try! NSRegularExpression(
        pattern: #"^\s*[^\d/]{0,8}?[-+]?(\d+),(\d+)\s*(?:%|°[CFcf]?|[A-Za-zµμ€$£¥]{0,4})?\s*$"#)
    private static let fieldDotDecimalRegex = try! NSRegularExpression(
        pattern: #"^\s*[^\d/]{0,8}?[-+]?(\d+)\.(\d+)\s*(?:%|°[CFcf]?|[A-Za-zµμ€$£¥]{0,4})?\s*$"#)
    private static let fieldBothSeparatorsRegex = try! NSRegularExpression(
        pattern: #"^\s*[^\d/]{0,8}?[-+]?\d[\d\u00A0\u202F .,]*\d\s*(?:%|°[CFcf]?|[A-Za-zµμ€$£¥]{0,4})?\s*$"#)

    /// Rewrites the decimal separator of a plain decimal (`^\s*[-+]?\d+[.,]\d+\s*$`) to match the live control's
    /// decimal convention (live UI value beats OS locale; numeric fields fall back to `localeDecimalSeparator`
    /// when `fieldValue` has no conflicting separator). Never touches IPs, versions, paths, or multi-separator strings.
    public static func localizeNumericValue(
        _ value: String,
        fieldValue: String?,
        role: String?,
        localeDecimalSeparator: String = Locale.current.decimalSeparator ?? "."
    ) -> String {
        let nsVal = value as NSString
        guard plainDecimalRegex.firstMatch(in: value, range: NSRange(location: 0, length: nsVal.length)) != nil else {
            return value
        }
        let usesDot = value.contains(".")
        let usesComma = value.contains(",")
        guard usesDot != usesComma else { return value }

        if let fv = fieldValue?.trimmingCharacters(in: .whitespacesAndNewlines), !fv.isEmpty,
           !fv.contains("/"), !fv.contains("://") {
            let detected = detectedFieldDecimalSeparator(fv, localeDecimalSeparator: localeDecimalSeparator)
            if detected == "," {
                return usesDot ? value.replacingOccurrences(of: ".", with: ",") : value
            }
            if detected == "." {
                return usesComma ? value.replacingOccurrences(of: ",", with: ".") : value
            }
        }

        let numericText = role == "AXTextField" && !WaitHub.unitNumberReadings(fieldValue ?? "").readings.isEmpty
        if role == "AXIncrementor" || numericText {
            let fv = fieldValue ?? ""
            if localeDecimalSeparator == ",", usesDot, !fv.contains(".") {
                return value.replacingOccurrences(of: ".", with: ",")
            }
            if localeDecimalSeparator == ".", usesComma, !fv.contains(",") {
                return value.replacingOccurrences(of: ",", with: ".")
            }
        }
        return value
    }

    static func decimalRequest(_ value: String, field: UIElement) -> Decimal? {
        guard field.role == "AXIncrementor" || (field.role == "AXTextField" && !WaitHub.unitNumberReadings(field.value ?? "").readings.isEmpty),
              plainDecimalRegex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil else { return nil }
        return Decimal(string: value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: "."),
                       locale: Locale(identifier: "en_US_POSIX"))
    }

    static func verifyDecimalCommit(_ requested: Decimal, shown: String?) throws {
        let readings = WaitHub.unitNumberReadings(shown ?? "").readings
        guard !readings.isEmpty else { throw DesktopError.failed("could not verify numeric commit of \(requested)") }
        guard readings.contains(requested) else {
            throw DesktopError.failed("numeric mismatch: requested \(requested), field committed \(shown ?? "")")
        }
    }

    private static func detectedFieldDecimalSeparator(_ fieldValue: String, localeDecimalSeparator: String) -> String? {
        let ns = fieldValue as NSString
        let range = NSRange(location: 0, length: ns.length)
        let hasDot = fieldValue.contains(".")
        let hasComma = fieldValue.contains(",")
        if hasDot && hasComma {
            guard fieldBothSeparatorsRegex.firstMatch(in: fieldValue, range: range) != nil,
                  let lastDot = fieldValue.lastIndex(of: "."),
                  let lastComma = fieldValue.lastIndex(of: ",") else { return nil }
            return lastComma > lastDot ? "," : "."
        }
        if hasComma, let m = fieldCommaDecimalRegex.firstMatch(in: fieldValue, range: range) {
            let intPart = ns.substring(with: m.range(at: 1))
            let fracPart = ns.substring(with: m.range(at: 2))
            if fracPart.count != 3 || intPart == "0" || localeDecimalSeparator == "," {
                return ","
            }
        }
        if hasDot, let m = fieldDotDecimalRegex.firstMatch(in: fieldValue, range: range) {
            let intPart = ns.substring(with: m.range(at: 1))
            let fracPart = ns.substring(with: m.range(at: 2))
            if fracPart.count != 3 || intPart == "0" || localeDecimalSeparator == "." {
                return "."
            }
        }
        return nil
    }

    /// True when the control's live value already equals `wanted` (using `WaitHub.shows` numeric/unit equivalence for
    /// numbers and exact folded equality for non-numeric strings, never loose substring containment).
    public static func alreadyShowsExactValue(_ shown: String?, wanted: String) -> Bool {
        guard let shown else { return false }
        let b = WaitHub.unitNumberReadings(wanted)
        if !b.readings.isEmpty {
            return WaitHub.shows(shown, wanted)
        }
        return Resolver.fold(shown) == Resolver.fold(wanted)
    }
}

extension TaskEngine {
    static let textInputRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXIncrementor"]

    public static func focusedElement(_ snap: Snapshot) -> UIElement? {
        snap.focusedRef.flatMap { snap.element($0) } ?? snap.elements.first(where: \.focused)
    }

    public static func isTextInput(_ el: UIElement) -> Bool { textInputRoles.contains(el.role) }

    /// The modifier a key name stands for when it is the key itself (`keydown shift`).
    static func modifier(named key: String) -> Modifier? {
        switch key.lowercased() {
        case "cmd", "command": return .command
        case "shift": return .shift
        case "option", "alt", "opt": return .option
        case "ctrl", "control": return .control
        case "fn", "function": return .function
        default: return nil
        }
    }

    /// Whether a text field takes its text only as typing. AppKit's text fields treat a written value as their content;
    /// other toolkits (Qt, Electron, web views, JVM) show it without their own code seeing an edit, a save panel keeps
    /// the name it had, and a combo box shows the text without choosing it.
    static func mustBeTyped(_ el: UIElement, app: AppRef, in snap: Snapshot) -> Bool {
        guard ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(el.role) else { return false }
        return app.toolkit != "appkit" || el.role == "AXComboBox" || SystemDialogs.isSavePanelField(el, in: snap)
    }

    /// Controls that hold a value rather than text: what is typed into them counts once the edit is committed.
    static let appliesOnCommit: Set<String> = ["AXIncrementor", "AXComboBox"]

    /// Whether the element that has the keyboard is the field meant to get the text: the field itself, or the editor
    /// inside it (a combo box and a spin box hold a text field of their own).
    static func sameField(_ focused: UIElement, _ wanted: UIElement) -> Bool {
        if let a = focused.identifier, let b = wanted.identifier, !a.isEmpty, a == b, focused.role == wanted.role { return true }
        guard let f = focused.frame, let w = wanted.frame, !f.isEmpty, !w.isEmpty else { return focused.role == wanted.role && focused.label == wanted.label }
        let overlapW = min(f.x + f.width, w.x + w.width) - max(f.x, w.x)
        let overlapH = min(f.y + f.height, w.y + w.height) - max(f.y, w.y)
        guard overlapW > 0, overlapH > 0 else { return false }
        return overlapW * overlapH >= 0.5 * min(f.width * f.height, w.width * w.height)
    }

    static let takesNoText: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXTab",
                                           "AXSlider", "AXLink", "AXDisclosureTriangle", "AXMenuItem", "AXSwitch"]

    /// The Return and Tab keys a typed text ends with.
    static func trailingKeys(_ text: String) -> [KeyCombo] {
        var keys: [KeyCombo] = []
        for c in text.reversed() {
            guard c.isNewline || c == "\t" else { break }
            keys.insert(KeyCombo(key: c == "\t" ? "tab" : "return"), at: 0)
        }
        return keys
    }

    static func isNumber(_ s: String?) -> Bool {
        s?.range(of: #"^\s*[-+]?\d[\d\u00A0\u202F ]*([.,]\d+)?\s*$"#, options: .regularExpression) != nil
    }

    /// Typing `value` into `field` means replacing what it shows: both are numbers (a unit may follow the shown one) in a
    /// single-line input.
    static func replacesNumber(_ value: String, in field: UIElement) -> Bool {
        guard isNumber(value), isTextInput(field), field.role != "AXTextArea", let shown = field.value else { return false }
        return shown.range(of: #"^\s*[-+]?\d[\d.,\u00A0\u202F ]*\s*(%|°|[A-Za-zµ]{1,3})?\s*$"#, options: .regularExpression) != nil
    }

    static func isSearchField(_ el: UIElement) -> Bool {
        if el.subrole == "AXSearchField" || el.role == "AXSearchField" { return true }
        guard isTextInput(el) else { return false }
        let words = ([el.placeholder, el.identifier, el.description, el.title].compactMap { $0 } + el.names).joined(separator: " ")
        return words.range(of: #"(?i)\b(such|search|filter|find|finden|recherche|buscar)"#, options: .regularExpression) != nil
    }

    static func mentionsSearch(_ goal: String) -> Bool {
        // Replacing text goes through a find field too.
        goal.range(of: #"(?i)\b(search|filter|find|look up|such|filtr|replace|ersetz)"#, options: .regularExpression) != nil
    }

    /// A word inside a search field's sentence ("filter by name") does not name it: an item's name would filter a list.
    static func misnamedSearchField(_ step: Step, _ resolved: ResolvedTarget?, goal: String) -> String? {
        guard let el = resolved?.element, isSearchField(el), step.target?.ref == nil, let label = step.target?.label,
              (Resolver.labelScore(pattern: label, names: el.names) ?? 0) < 4, !mentionsSearch(goal) else { return nil }
        // An address the goal writes out belongs in a browser's combined address and search field.
        if let text = step.text, isAddress(text), statedInGoal(text, goal) { return nil }
        return "the only field matching \"\(label)\" is a search or filter field (\(el.names.first ?? el.role)), which the goal does not ask to use"
    }

    /// Text a "change X to Y" goal quotes, typed into a find field to reach it (not a new name for something).
    static func findsTextToChange(_ value: String, _ goal: String) -> Bool {
        PlanScore.goalQuotes(goal).contains(value.trimmingCharacters(in: .whitespacesAndNewlines))
            && goal.range(of: #"(?i)\b(change|modify|correct|fix|update|ändere|ändern)\b"#, options: .regularExpression) != nil
    }

    /// A web address or file path (what an address field takes, unlike a search term or a name).
    static func isAddress(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.contains("://") || t.hasPrefix("/") || t.hasPrefix("~/")
            || t.range(of: #"^[\w-]+(\.[\w-]+)+(/\S*)?$"#, options: .regularExpression) != nil
    }

    static func statedInGoal(_ text: String, _ goal: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return PlanScore.goalQuotes(goal).contains(t) || (t.count >= 6 && goal.contains(t))
    }

    /// Whether typing `text` would repeat a word the goal quotes without asking to write it.
    static func duplicatesNamedText(_ text: String, goal: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, PlanScore.goalQuotes(goal).contains(t) else { return false }
        return goal.range(of: #"(?i)\b(type|write|insert|add|enter|append|paste|tipp\w*|schreib\w*|füg\w*|einfüg\w*|gib\w*)\b"#, options: .regularExpression) == nil
    }

    static func focusMissedAimedField(_ intended: Fingerprint?, in snap: Snapshot) -> String? {
        guard let intended, let now = focusedElement(snap), let aimed = Resolver.find(intended, in: snap), aimed.ref != now.ref else { return nil }
        if isTextInput(now) { return "keyboard focus stayed in \(now.label ?? now.role) instead of moving to \(aimed.label ?? aimed.role)" }
        // Focus on a window itself means no control has the keyboard: letters typed now reach the app's shortcuts. A key
        // pressed since the click can be such a shortcut and take the keyboard away from the field.
        guard now.role == "AXWindow" else { return nil }
        return "no control has keyboard focus any more (it is on the window \"\(now.label ?? now.title ?? "")\" itself), so \(aimed.label ?? aimed.role) "
            + "would not get the text and its letters would reach the app's shortcuts; click the field again before typing"
    }

    /// Keys that move or delete within a text field, and pauses, leave it the target of the typing that follows.
    static func staysInField(_ step: Step) -> Bool {
        if step.action == .wait { return true }
        guard step.action == .key, step.target == nil, let combo = step.text.flatMap(KeyCombo.init(parsing:)), !combo.modifiers.contains(.command) else { return false }
        return ["end", "home", "left", "right", "up", "down", "backspace", "forward_delete", "delete", "pageup", "pagedown"].contains(combo.key.lowercased())
    }

    /// Keyboard focus on a large surface that is neither a text input nor a control (a document surface or preview).
    static func focusIsNonTextSurface(_ snap: Snapshot) -> Bool {
        guard let ref = snap.focusedRef, let el = snap.element(ref), let f = el.frame else { return false }
        let text: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXIncrementor", "AXSecureTextField", "AXWebArea"]
        if text.contains(el.role) || UIElement.interactiveRoles.contains(el.role) { return false }
        guard let w = el.windowRef.flatMap({ snap.window($0) })?.frame, w.width > 0, w.height > 0 else { return false }
        return f.width * f.height >= 0.4 * w.width * w.height
    }

    /// Whether an element lies inside a web page (an AXWebArea among its ancestors).
    static func inWebArea(_ el: UIElement, _ s: Snapshot) -> Bool {
        var seen = Set<String>()
        var parent = el.parentRef
        while let ref = parent, seen.insert(ref).inserted, let p = s.element(ref) {
            if p.role == "AXWebArea" { return true }
            parent = p.parentRef
        }
        return false
    }

    /// Whether the element now shows `value`: when `probeFirst` is true (synchronous AppKit `setValue` where `endEvent`
    /// already committed the change), probes `desktop.refresh` once before waiting; otherwise waits for the app to settle
    /// via `waits.quiet`, reads the element via `desktop.refresh`, and falls back to `freshSnapshot` if unavailable.
    /// With `readbackMs > 0`, allows bounded event-driven post-commit AX readback (waking on value/focus/layout events)
    /// so async toolkits like Qt finish flushing committed spinbox/field values before failing.
    func valueTook(_ fp: Fingerprint?, _ value: String, handle: ElementHandle? = nil, run: Run, since mark: Int,
                   probeFirst: Bool = false, readbackMs: Double = 0) async throws -> Bool? {
        guard fp != nil || handle != nil else { return nil }
        if probeFirst, let handle, let now = await desktop.refresh(handle, app: run.app),
           fp == nil || now.role == fp?.role, WaitHub.shows(TextEntryController.effectiveControlValue(now), value) {
            run.lastShownValue = TextEntryController.effectiveControlValue(now)
            run.stale = true
            return true
        }
        _ = await waits.quiet(run.app, since: mark)
        let start = DispatchTime.now()
        let readbackKinds: Set<UIEventKind> = [.valueChanged, .focusedElementChanged, .layoutChanged]
        while true {
            let seen = waits.events(run.app)
            if let handle, let now = await desktop.refresh(handle, app: run.app), fp == nil || now.role == fp?.role {
                let shown = TextEntryController.effectiveControlValue(now)
                run.lastShownValue = shown
                run.stale = true
                if WaitHub.shows(shown, value) { return true }
                let left = readbackMs - WaitHub.ms(since: start)
                if left <= 0 || WaitHub.stopped { return false }
                await waits.wake(run.app, after: seen, withinMs: min(left, 25), kinds: readbackKinds)
                continue
            }
            guard let fp else { return nil }
            let snap = try await freshSnapshot(run)
            guard let now = Resolver.find(fp, in: snap) else { return nil }
            let shown = TextEntryController.effectiveControlValue(now)
            run.lastShownValue = shown
            if WaitHub.shows(shown, value) { return true }
            let left = readbackMs - WaitHub.ms(since: start)
            if left <= 0 || WaitHub.stopped { return false }
            await waits.wake(run.app, after: seen, withinMs: min(left, 25), kinds: readbackKinds)
        }
    }

    private static let taintedNumberToken = try! NSRegularExpression(pattern: #"-?\d[\d.,]*"#)
    private static let taintedNumberPlaceholder = try! NSRegularExpression(pattern: #"\{([A-Za-z_][A-Za-z0-9_]*):number\}"#)

    /// Extracts the first strict `Decimal` number from a tainted UI string (e.g. `"Total: $1,234.50"` → `1234.5`),
    /// ignoring surrounding prose/currency/units and never evaluating operators.
    static func extractTaintedNumber(_ raw: String) -> Decimal? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = Arithmetic.evaluate(trimmed), trimmed.range(of: #"^\s*[+-]?\d[\d.,]*\s*$"#, options: .regularExpression) != nil {
            return direct
        }
        let ns = raw as NSString
        for m in taintedNumberToken.matches(in: raw, range: NSRange(location: 0, length: ns.length)) {
            var token = ns.substring(with: m.range)
            while let last = token.last, last == "." || last == "," { token.removeLast() }
            guard !token.isEmpty else { continue }
            let negative = token.hasPrefix("-")
            let body = negative ? String(token.dropFirst()) : token
            if let d = Arithmetic.number(body) {
                return negative ? -d : d
            }
            // Fallback for ambiguous 1-comma thousands like "1,234" when unambiguous in decimal context: try stripping commas if 3-digit groups.
            let parts = body.split(separator: ",", omittingEmptySubsequences: false)
            if parts.count > 1, parts.dropFirst().allSatisfy({ $0.count == 3 }),
               let d = Decimal(string: parts.joined(), locale: Locale(identifier: "en_US_POSIX")) {
                return negative ? -d : d
            }
        }
        return nil
    }

    /// Evaluates safe numeric `{var:number}` extraction and `{={a:number} + {b:number}}` arithmetic over tainted UI
    /// variables on the trusted template string BEFORE literal `{var}` substitution (immune to second-order injection).
    static func substituteTaintedData(_ text: String, tainted: [String: String]) throws -> String {
        guard text.contains("{") else { return text }
        var current = text
        // 1. Evaluate `{=...}` expressions whose tainted variable references all carry `:number`.
        if current.contains("{="), current.contains(":number}") {
            let braceMap = Program.matchingBraceMap(in: current)
            try Task.checkCancellation()
            var out = ""
            out.reserveCapacity(current.utf8.count)
            var searchFrom = current.startIndex
            var iter = 0
            while searchFrom < current.endIndex, let open = current.range(of: "{=", range: searchFrom..<current.endIndex) {
                iter &+= 1
                if (iter & 0x3FF) == 0 { try Task.checkCancellation() }
                guard let end = braceMap[open.lowerBound] else {
                    out.append(contentsOf: current[searchFrom..<open.upperBound])
                    searchFrom = open.upperBound
                    continue
                }
                let exprBody = String(current[open.upperBound..<current.index(before: end)])
                guard exprBody.contains(":number}") else {
                    out.append(contentsOf: current[searchFrom..<end])
                    searchFrom = end
                    continue
                }
                if exprBody.utf8.count > Program.maxArithmeticExpressionBytes {
                    throw DesktopError.failed("numeric expression exceeded maximum expansion size")
                }
                let nsBody = exprBody as NSString
                var numericExpr = exprBody
                var matchedAny = false
                for m in taintedNumberPlaceholder.matches(in: exprBody, range: NSRange(location: 0, length: nsBody.length)).reversed() {
                    let name = nsBody.substring(with: m.range(at: 1))
                    guard let rawVal = tainted[name] else {
                        throw DesktopError.failed("tainted variable {\(name)} was not read before evaluating {=\(exprBody)}")
                    }
                    guard let decimal = extractTaintedNumber(rawVal) else {
                        throw DesktopError.failed("tainted variable {\(name)} (\"\(Self.quoted(rawVal))\") does not contain a valid number for {=\(exprBody)}")
                    }
                    numericExpr = (numericExpr as NSString).replacingCharacters(in: m.range, with: Arithmetic.format(decimal))
                    if numericExpr.utf8.count > Program.maxArithmeticExpressionBytes {
                        throw DesktopError.failed("numeric expression exceeded maximum expansion size")
                    }
                    matchedAny = true
                }
                guard matchedAny, let result = Arithmetic.evaluate(numericExpr) else {
                    throw DesktopError.failed("could not evaluate numeric expression {=\(exprBody)}")
                }
                out.append(contentsOf: current[searchFrom..<open.lowerBound])
                out.append(Arithmetic.format(result))
                searchFrom = end
            }
            out.append(contentsOf: current[searchFrom...])
            current = out
        }
        // 2. Standalone `{var:number}` extractions.
        if current.contains(":number}") {
            let ns = current as NSString
            var out = current
            for m in taintedNumberPlaceholder.matches(in: current, range: NSRange(location: 0, length: ns.length)).reversed() {
                let name = ns.substring(with: m.range(at: 1))
                guard let rawVal = tainted[name] else { continue }
                guard let decimal = extractTaintedNumber(rawVal) else {
                    throw DesktopError.failed("tainted variable {\(name)} (\"\(Self.quoted(rawVal))\") does not contain a valid number")
                }
                out = (out as NSString).replacingCharacters(in: m.range, with: Arithmetic.format(decimal))
            }
            current = out
        }
        // 3. Single-pass literal substitution for plain `{var}` placeholders.
        return Program.substituteTainted(current, tainted)
    }

    /// Single-pass provenance-preserving substitution: when caller `data` (inputs/params) contain `{`, scans the
    /// original `template` so literal braces inside caller data are NEVER re-scanned as tainted `{read}` placeholders.
    private static func resolveTaintedText(_ resolvedText: String, template: String?, data: [String: String],
                                           tainted: [String: String]) throws -> (text: String, didTaint: Bool) {
        let hasDataBraces = !data.isEmpty && data.values.contains { $0.contains("{") }
        guard hasDataBraces, let template, template.contains("{") else {
            if let template, template.contains("{=") {
                try verifyTrustedExpressions(in: template, data: data)
            }
            let sub = try substituteTaintedData(resolvedText, tainted: tainted)
            return (sub, sub != resolvedText)
        }
        let braceMap = Program.matchingBraceMap(in: template)
        try Task.checkCancellation()
        if template.contains("{=") {
            try verifyTrustedExpressions(in: template, data: data, braceMap: braceMap)
        }
        return try reconstructTrustedSegment(template, range: template.startIndex..<template.endIndex,
                                             braceMap: braceMap, data: data, tainted: tainted, depth: 0)
    }

    /// Linear-time, nested-expression-aware reconstruction for trusted templates when caller `data` carries literal
    /// braces: uses a precomputed `braceMap` so unmatched `{` never causes quadratic scans, seals `data` values
    /// verbatim (never recursing into caller data), and descends into literal surrounding brace groups (such as
    /// `{"total":{=n+1}}`) so mixed tainted templates keep evaluated expressions (R12-03, R13-04).
    private static func reconstructTrustedSegment(
        _ template: String,
        range: Range<String.Index>,
        braceMap: [String.Index: String.Index],
        data: [String: String],
        tainted: [String: String],
        depth: Int
    ) throws -> (text: String, didTaint: Bool) {
        guard depth <= 32 else {
            throw DesktopError.failed("nested brace depth exceeded while resolving text")
        }
        var out = ""
        var didTaint = false
        var cursor = range.lowerBound
        var iter = 0
        while cursor < range.upperBound {
            iter &+= 1
            if (iter & 0x3FF) == 0 { try Task.checkCancellation() }
            guard let open = template[cursor..<range.upperBound].firstIndex(of: "{") else {
                out.append(contentsOf: template[cursor..<range.upperBound])
                break
            }
            out.append(contentsOf: template[cursor..<open])
            guard let end = braceMap[open], end <= range.upperBound else {
                // Unmatched literal `{`: emit it and continue scanning so subsequent expressions/placeholders resolve.
                out.append("{")
                cursor = template.index(after: open)
                continue
            }
            let innerRange = template.index(after: open)..<template.index(before: end)
            let innerSlice = template[innerRange]
            if innerSlice.first != "=", innerSlice.contains("{") {
                let nested = try reconstructTrustedSegment(template, range: innerRange, braceMap: braceMap,
                                                           data: data, tainted: tainted, depth: depth + 1)
                out.append("{")
                out.append(nested.text)
                out.append("}")
                if nested.didTaint { didTaint = true }
                cursor = end
                continue
            }
            if innerSlice.first == "=", template[open..<end].utf8.count > Program.maxArithmeticExpressionBytes {
                throw DesktopError.failed("numeric expression exceeded maximum expansion size")
            }
            let token = String(template[open..<end])
            let inner = String(innerSlice)
            if let literal = data[inner] {
                out.append(literal)
            } else if inner.hasSuffix(":name"), let literal = data[String(inner.dropLast(5))] {
                out.append((literal as NSString).lastPathComponent)
            } else if inner.hasPrefix("="), inner.contains(":number}") {
                // Bind strictly identifier-named, strictly numeric trusted `data` placeholders and reduce nested
                // trusted arithmetic subexpressions using the shared helper and strict pass/size bounds (checked
                // before expansion even when `numericOnly` is empty — R6-13, R7-09, R8-04, R9-04).
                var boundToken = token
                let maxPasses = 8
                let maxBytes = Program.maxArithmeticExpressionBytes
                if boundToken.utf8.count > maxBytes {
                    throw DesktopError.failed("numeric expression exceeded maximum expansion size")
                }
                let numericOnly = Program.numericIdentifierBindings(data)
                if !numericOnly.isEmpty {
                    for (k, v) in numericOnly {
                        boundToken = try replaceBounded(boundToken, target: "{\(k)}", with: v, maxBytes: maxBytes)
                    }
                    // Repeat innermost bare-identifier substitution + reduction with hard bounds on passes and size.
                    for _ in 0..<maxPasses {
                        try Task.checkCancellation()
                        let before = boundToken
                        let exprCountBefore = boundToken.components(separatedBy: "{=").count
                        let sub = Program.substituteNumericIdentifiers(in: boundToken, numbers: numericOnly)
                        if sub.exceededLimit || sub.text.utf8.count > maxBytes {
                            throw DesktopError.failed("numeric expression exceeded maximum expansion size")
                        }
                        boundToken = sub.text
                        boundToken = Arithmetic.substitute(boundToken, maxExpressionBytes: maxBytes)
                        if boundToken.utf8.count > maxBytes {
                            throw DesktopError.failed("numeric expression exceeded maximum expansion size")
                        }
                        let exprCountAfter = boundToken.components(separatedBy: "{=").count
                        if boundToken == before || exprCountAfter >= exprCountBefore { break }
                    }
                } else {
                    boundToken = Arithmetic.substitute(boundToken, maxExpressionBytes: maxBytes)
                }
                let eval = try substituteTaintedData(boundToken, tainted: tainted)
                out.append(eval)
                if eval != token { didTaint = true }
            } else if inner.hasPrefix("=") {
                // Evaluate ordinary arithmetic over trusted caller parameters with per-expression size and
                // resolution checks so oversized or unresolved expressions never reach text delivery (R5-15, R10-03).
                out.append(try evaluateTrustedExpression(token, data: data))
            } else if inner.hasSuffix(":number") {
                let name = String(inner.dropLast(7))
                if let rawVal = tainted[name] {
                    guard let decimal = extractTaintedNumber(rawVal) else {
                        throw DesktopError.failed("tainted variable {\(name)} (\"\(Self.quoted(rawVal))\") does not contain a valid number")
                    }
                    out.append(Arithmetic.format(decimal))
                    didTaint = true
                } else {
                    out.append(token)
                }
            } else if let rawVal = tainted[inner] {
                out.append(rawVal)
                didTaint = true
            } else {
                out.append(token)
            }
            cursor = end
        }
        return (out, didTaint)
    }

    private static func replaceBounded(_ s: String, target: String, with replacement: String, maxBytes: Int) throws -> String {
        guard s.contains(target) else { return s }
        var out = ""
        out.reserveCapacity(min(maxBytes, s.utf8.count))
        var cursor = s.startIndex
        while cursor < s.endIndex, let r = s.range(of: target, range: cursor..<s.endIndex) {
            let prefix = s[cursor..<r.lowerBound]
            if out.utf8.count + prefix.utf8.count + replacement.utf8.count > maxBytes {
                throw DesktopError.failed("numeric expression exceeded maximum expansion size")
            }
            out.append(contentsOf: prefix)
            out.append(replacement)
            cursor = r.upperBound
        }
        let tail = s[cursor...]
        if out.utf8.count + tail.utf8.count > maxBytes {
            throw DesktopError.failed("numeric expression exceeded maximum expansion size")
        }
        out.append(contentsOf: tail)
        return out
    }

    private static func evaluateTrustedExpression(_ token: String, data: [String: String]) throws -> String {
        let maxBytes = Program.maxArithmeticExpressionBytes
        if token.utf8.count > maxBytes {
            throw DesktopError.failed("numeric expression exceeded maximum expansion size")
        }
        // Incrementally expand `{k}` / `{k:name}` placeholders with a running byte limit so braced numeric
        // operands (e.g. 500× `{n}`) cannot bypass `maxBytes` or allocate an oversized string (R11-02).
        let ns = token as NSString
        var expanded = ""
        expanded.reserveCapacity(token.utf8.count)
        var at = 0
        for m in Program.placeholder.matches(in: token, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: m.range(at: 1))
            let key = data[name] != nil ? name : (name.hasSuffix(":name") ? String(name.dropLast(5)) : name)
            guard var val = data[key] else { continue }
            if key != name { val = (val as NSString).lastPathComponent }
            if val.contains("{") || val.contains("}") {
                throw DesktopError.failed("could not evaluate numeric expression \(String(token.prefix(64)))")
            }
            let prefix = ns.substring(with: NSRange(location: at, length: m.range.location - at))
            if expanded.utf8.count + prefix.utf8.count + val.utf8.count > maxBytes {
                throw DesktopError.failed("numeric expression exceeded maximum expansion size")
            }
            expanded += prefix + val
            at = m.range.location + m.range.length
        }
        let tail = ns.substring(from: at)
        if expanded.utf8.count + tail.utf8.count > maxBytes {
            throw DesktopError.failed("numeric expression exceeded maximum expansion size")
        }
        expanded += tail

        if !data.isEmpty {
            let sub = Program.substituteNumericIdentifiers(in: expanded) { data[$0] }
            if sub.exceededLimit || sub.text.utf8.count > maxBytes {
                throw DesktopError.failed("numeric expression exceeded maximum expansion size")
            }
            expanded = sub.text
        }
        let eval = Arithmetic.substitute(expanded, maxExpressionBytes: maxBytes)
        if eval.contains("{=") {
            throw DesktopError.failed("could not evaluate numeric expression \(String(token.prefix(64)))")
        }
        return eval
    }

    /// Scans trusted `template` for `{=...}` openings at ANY nesting depth (including inside literal JSON braces),
    /// validating per-expression expanded size and resolution in linear O(n) time without touching caller `data`
    /// literals (R10-03, R11-03, R13-04).
    private static func verifyTrustedExpressions(
        in template: String,
        data: [String: String],
        braceMap precomputed: [String.Index: String.Index]? = nil
    ) throws {
        let braceMap = precomputed ?? Program.matchingBraceMap(in: template)
        try Task.checkCancellation()
        var searchFrom = template.startIndex
        var iter = 0
        while searchFrom < template.endIndex, let open = template.range(of: "{=", range: searchFrom..<template.endIndex) {
            iter &+= 1
            if (iter & 0x3FF) == 0 { try Task.checkCancellation() }
            guard let end = braceMap[open.lowerBound] else {
                searchFrom = open.upperBound
                continue
            }
            let tokenSlice = template[open.lowerBound..<end]
            if tokenSlice.utf8.count > Program.maxArithmeticExpressionBytes {
                throw DesktopError.failed("numeric expression exceeded maximum expansion size")
            }
            let token = String(tokenSlice)
            if !token.contains(":number}") {
                _ = try evaluateTrustedExpression(token, data: data)
            }
            searchFrom = end
        }
    }

    /// Applies safe substitution of tainted UI values captured via `read T -> {var}` ONLY to allowed data sinks
    /// (`type`/`paste`/`set` text and `value`/`contains`/`ocr_contains` expectations). Supports literal `{var}`,
    /// strict numeric extraction `{var:number}`, and numeric-only `{={a:number} + {b:number}}` expressions.
    /// Never substitutes into `key`/`menu`/`launch`/`app`/`call`/file paths, validates the final assembled string for
    /// `/` or `..` inside file panels, and preserves placeholder provenance against braces inside caller `inputs`.
    static func applyingTainted(_ step: Step, tainted: [String: String], inPanel: Bool,
                                sourceStep: Step? = nil, inputs: [String: String] = [:]) throws -> Step {
        if tainted.isEmpty {
            // Even without tainted `read` variables, reject oversized or unresolved trusted `{=...}` expressions
            // before text delivery (R10-03).
            if [.type, .paste, .set].contains(step.action), let tmpl = sourceStep?.text, tmpl.contains("{=") {
                try verifyTrustedExpressions(in: tmpl, data: inputs)
            }
            if step.action == .fill, let srcEntries = sourceStep?.fillEntries {
                for e in srcEntries where e.value.contains("{=") {
                    try verifyTrustedExpressions(in: e.value, data: inputs)
                }
            }
            return step
        }
        var out = step
        if [.type, .paste, .set].contains(step.action), let text = step.text,
           text.contains("{") || (sourceStep?.text?.contains("{") == true) {
            let res = try resolveTaintedText(text, template: sourceStep?.text, data: inputs, tainted: tainted)
            if res.didTaint {
                if inPanel && (res.text.contains("/") || res.text.contains("..")) {
                    throw DesktopError.refused("assembled tainted value contains '/' or '..' and cannot be entered into a file panel")
                }
                out.text = res.text
                out.taintedText = true
            }
        }
        if step.action == .fill, var entries = step.fillEntries {
            for i in entries.indices {
                let raw = entries[i].value
                let tmpl = sourceStep?.fillEntries.flatMap { i < $0.count ? $0[i].value : nil }
                guard raw.contains("{") || (tmpl?.contains("{") == true) else { continue }
                let res = try resolveTaintedText(raw, template: tmpl, data: inputs, tainted: tainted)
                if res.didTaint {
                    if inPanel && (res.text.contains("/") || res.text.contains("..")) {
                        throw DesktopError.refused("assembled tainted fill value contains '/' or '..' and cannot be entered into a file panel")
                    }
                    entries[i].value = res.text
                    out.taintedText = true
                }
            }
            out.fillEntries = entries
        }
        func subCondition(_ c: Condition, _ src: Condition?) throws -> Condition {
            switch c {
            case .valueEquals(let t, let v):
                let tmpl: String? = if case .valueEquals(_, let sv) = src { sv } else { nil }
                return .valueEquals(t, try resolveTaintedText(v, template: tmpl, data: inputs, tainted: tainted).text)
            case .contains(let t, let v):
                let tmpl: String? = if case .contains(_, let sv) = src { sv } else { nil }
                return .contains(t, try resolveTaintedText(v, template: tmpl, data: inputs, tainted: tainted).text)
            case .ocrContains(let t, let v):
                let tmpl: String? = if case .ocrContains(_, let sv) = src { sv } else { nil }
                return .ocrContains(t, try resolveTaintedText(v, template: tmpl, data: inputs, tainted: tainted).text)
            case .all(let cs):
                let srcs: [Condition]? = if case .all(let scs) = src, scs.count == cs.count { scs } else { nil }
                return .all(try cs.enumerated().map { try subCondition($1, srcs?[$0]) })
            case .any(let cs):
                let srcs: [Condition]? = if case .any(let scs) = src, scs.count == cs.count { scs } else { nil }
                return .any(try cs.enumerated().map { try subCondition($1, srcs?[$0]) })
            case .not(let inner):
                let sInner: Condition? = if case .not(let si) = src { si } else { nil }
                return .not(try subCondition(inner, sInner))
            default: return c
            }
        }
        out.expect = try out.expect.map { try subCondition($0, sourceStep?.expect) }
        return out
    }
}
