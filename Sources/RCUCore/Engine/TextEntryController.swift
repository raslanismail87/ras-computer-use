import Foundation

public enum TextEntryController {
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
    /// decimal convention (live UI value beats OS locale; `AXIncrementor` falls back to `localeDecimalSeparator`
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

        if role == "AXIncrementor" {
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
            guard c == "\n" || c == "\t" else { break }
            keys.insert(KeyCombo(key: c == "\n" ? "return" : "tab"), at: 0)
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
            var out = current
            var searchFrom = out.startIndex
            while searchFrom < out.endIndex, let open = out.range(of: "{=", range: searchFrom..<out.endIndex) {
                // Find matching closing brace for this `{=...}` (accounting for nested `{var:number}`).
                var depth = 0
                var idx = open.lowerBound
                var closeEnd: String.Index?
                while idx < out.endIndex {
                    let ch = out[idx]
                    if ch == "{" { depth += 1 }
                    else if ch == "}" {
                        depth -= 1
                        if depth == 0 {
                            closeEnd = out.index(after: idx)
                            break
                        }
                    }
                    idx = out.index(after: idx)
                }
                guard let end = closeEnd else { break }
                let exprBody = String(out[open.upperBound..<out.index(before: end)])
                guard exprBody.contains(":number}") else {
                    searchFrom = end
                    continue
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
                    matchedAny = true
                }
                guard matchedAny, let result = Arithmetic.evaluate(numericExpr) else {
                    throw DesktopError.failed("could not evaluate numeric expression {=\(exprBody)}")
                }
                let formatted = Arithmetic.format(result)
                out.replaceSubrange(open.lowerBound..<end, with: formatted)
                searchFrom = out.index(open.lowerBound, offsetBy: formatted.count)
            }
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

    /// Applies safe substitution of tainted UI values captured via `read T -> {var}` ONLY to allowed data sinks
    /// (`type`/`paste`/`set` text and `value`/`contains`/`ocr_contains` expectations). Supports literal `{var}`,
    /// strict numeric extraction `{var:number}`, and numeric-only `{={a:number} + {b:number}}` expressions.
    /// Never substitutes into `key`/`menu`/`launch`/`app`/`call`/file paths, and rejects `/` or `..` inside file panels.
    static func applyingTainted(_ step: Step, tainted: [String: String], inPanel: Bool) throws -> Step {
        guard !tainted.isEmpty else { return step }
        var out = step
        if [.type, .paste, .set].contains(step.action), let text = step.text, text.contains("{") {
            let substituted = try substituteTaintedData(text, tainted: tainted)
            if substituted != text {
                if inPanel {
                    // Reject any tainted value containing path separators or traversal inside a save/open panel.
                    for (name, val) in tainted where text.contains("{\(name)}") {
                        if val.contains("/") || val.contains("..") {
                            throw DesktopError.refused("tainted value {\(name)} read from the UI contains '/' or '..' and cannot be entered into a file panel")
                        }
                    }
                }
                out.text = substituted
            }
        }
        func subCondition(_ c: Condition) throws -> Condition {
            switch c {
            case .valueEquals(let t, let v): return .valueEquals(t, try substituteTaintedData(v, tainted: tainted))
            case .contains(let t, let v): return .contains(t, try substituteTaintedData(v, tainted: tainted))
            case .ocrContains(let t, let v): return .ocrContains(t, try substituteTaintedData(v, tainted: tainted))
            case .all(let cs): return .all(try cs.map(subCondition))
            case .any(let cs): return .any(try cs.map(subCondition))
            case .not(let inner): return .not(try subCondition(inner))
            default: return c
            }
        }
        out.expect = try out.expect.map(subCondition)
        return out
    }
}
