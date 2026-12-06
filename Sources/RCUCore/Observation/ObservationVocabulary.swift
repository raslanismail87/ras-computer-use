import Foundation

extension ObservationRenderer {
    /// Single source-of-truth bidirectional role table shared by `ObservationRenderer`, `PlanDSL`, and `PlanScore`.
    public static let shortRoles: [String: String] = [
        "AXButton": "btn", "AXCheckBox": "chk", "AXRadioButton": "radio", "AXStaticText": "txt",
        "AXTextField": "field", "AXTextArea": "area", "AXPopUpButton": "popup", "AXMenuButton": "mbtn",
        "AXComboBox": "combo", "AXSlider": "slider", "AXIncrementor": "stepper", "AXOutline": "outline",
        "AXTable": "table", "AXRow": "row", "AXCell": "cell", "AXGroup": "grp", "AXImage": "img",
        "AXTab": "tab", "AXTabGroup": "tabs", "AXLink": "link", "AXSheet": "sheet", "AXDialog": "dlg",
        "AXToolbar": "toolbar", "AXSearchField": "search", "AXSecureTextField": "secure", "AXWebArea": "web",
        "AXSwitch": "switch", "AXDisclosureTriangle": "disclose", "AXColorWell": "color", "AXList": "list",
        "AXMenuItem": "item", "AXMenu": "menu", "AXMenuBar": "menubar", "AXMenuBarItem": "mbaritem",
        "AXPopover": "popover", "AXHeading": "heading", "AXScrollArea": "scroll", "AXSplitGroup": "split",
        "AXWindow": "window", "AXScrollBar": "sbar",
    ]

    public static let axRolesByShort: [String: String] = {
        var map: [String: String] = [:]
        for (ax, short) in shortRoles {
            map[short] = ax
            map[String(ax.dropFirst(2)).lowercased()] = ax
        }
        return map
    }()

    public static func shortRole(_ role: String) -> String {
        shortRoles[role] ?? (role.hasPrefix("AX") ? String(role.dropFirst(2)).lowercased() : role)
    }

    public static func axRole(_ token: String) -> String? {
        if token.hasPrefix("AX") { return token }
        return axRolesByShort[token.lowercased()]
    }

    static let toggleRoles: Set<String> = ["AXCheckBox", "AXRadioButton", "AXSwitch", "AXDisclosureTriangle"]
    static let compactIntrinsicPressRoles: Set<String> = [
        "AXButton", "AXLink", "AXMenuItem", "AXCheckBox", "AXRadioButton", "AXTab",
        "AXComboBox", "AXMenuButton", "AXPopUpButton", "AXDisclosureTriangle",
    ]
    static let paletteEligibleRoles: Set<String> = ["AXCheckBox", "AXButton", "AXRadioButton"]

    static let decorative: Set<String> = ["AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXLayoutItem",
                                                  "AXUnknown", "AXSplitter", "AXGrowArea", "AXMatte", "AXList", "AXOutline"]
    /// Roles a drawing surface or custom view shows up as.
    static let surfaceRoles: Set<String> = ["AXGroup", "AXLayoutArea", "AXScrollArea", "AXUnknown", "AXImage", "AXCanvas"]
    /// Containers that show nothing themselves: they do not fill the area they span.
    static let hollowRoles: Set<String> = surfaceRoles.union(["AXSplitGroup", "AXLayoutItem", "AXMatte", "AXGrowArea"])
    static let gridRoles: Set<String> = ["AXTable", "AXOutline"]
    /// What the work is about, as opposed to the controls around it.
    static let contentRoles: Set<String> = ["AXTextArea", "AXWebArea"]
    /// Roles whose default action is inherently press: omitting `[press]` is lossless.
    static let intrinsicPressRoles: Set<String> = [
        "AXButton", "AXLink", "AXMenuItem", "AXCheckBox", "AXRadioButton", "AXTab",
    ]
    /// The parts of a scroll bar: the bar itself tells where it stands and takes a value.
    static let scrollBarParts: Set<String> = ["AXIncrementArrow", "AXDecrementArrow", "AXIncrementPage", "AXDecrementPage"]

    static func cleanLabel(_ s: String) -> String {
        var t = s
        if t.contains("<p>") || t.contains("</p>") {
            t = t.replacingOccurrences(of: "<p>", with: "").replacingOccurrences(of: "</p>", with: "")
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One element's line. `canvas` marks a drawing surface; `outOfView` an element scrolled out of sight (the pointer
    /// cannot reach it until it is scrolled into view, or it offers to scroll itself back: "reveal").
    func describe(_ el: UIElement, browser: Bool = false, canvas: Bool = false, outOfView: Bool = false,
                  ambiguous: Bool = true, extraSuffix: String? = nil) -> String {
        if compact {
            var roleToken = Self.shortRole(el.role)
            if let sub = el.subrole, sub != "AXUnknown" {
                let cleanSub = sub.replacingOccurrences(of: "AX", with: "")
                if cleanSub == "SearchField" {
                    roleToken = "search"
                } else if cleanSub != "Segment" && cleanSub != "Toggle" {
                    roleToken += "/\(cleanSub.lowercased())"
                }
            }
            var s = "\(el.ref) \(roleToken)"
            let labelLimit = el.focused ? 80 : 48
            let cleanedLabel = el.label.map(Self.cleanLabel)
            if let label = cleanedLabel, !label.isEmpty {
                s += " \"\(Self.clip(label, labelLimit))\""
            }
            if let row = el.rowLabel, ambiguous || cleanedLabel == nil {
                s += " row\"\(Self.clip(row, 32))\""
            }
            if let shown = el.visibleText, shown != el.label, shown != el.value {
                s += " text\"\(Self.clip(shown, 48))\""
            }
            var toggleOn = false
            var toggleMixed = false
            if let v = el.value, !v.isEmpty, v != el.label {
                if el.role == "AXStaticText" {
                    if cleanedLabel == nil { s += " \"\(Self.clip(Self.cleanLabel(v), 64))\"" }
                } else if Self.toggleRoles.contains(el.role) {
                    if v == "1" { toggleOn = true }
                    else if v == "2" { toggleMixed = true }
                    else if v != "0" { s += " value=\"\(Self.clip(v, 48))\"" }
                } else {
                    s += " value=\"\(Self.clip(v, el.focused ? 80 : 48))\""
                }
            }
            if let low = el.minValue, let high = el.maxValue { s += " \(Self.number(low))..\(Self.number(high))" }
            if let o = el.orientation, el.role != "AXScrollBar" { s += " \(o)" }
            if let id = el.identifier, !id.isEmpty, id.count < 60, !Self.isEphemeralIdentifier(id),
               ambiguous || cleanedLabel == nil {
                s += " id=\(id)"
            }
            let hasNameOrValue = (cleanedLabel != nil && !cleanedLabel!.isEmpty) || !(el.value ?? "").isEmpty || el.role == "AXStaticText"
            if includeFrames, let f = el.frame, canvas || !hasNameOrValue {
                s += " @\(f.compact)"
            }
            var flags = Self.state(el)
            if toggleOn { flags.append("on") }
            if toggleMixed { flags.append("mixed") }
            if outOfView { flags.append("hidden") }
            if canvas { flags.append("canvas") }
            let active = el.actions.contains { !UIElement.passiveActions.contains($0) }
            let acts = el.actions.compactMap { a -> String? in
                switch a {
                case "AXPress": return Self.compactIntrinsicPressRoles.contains(el.role) ? nil : "press"
                case "AXIncrement": return (el.role == "AXIncrementor" || el.role == "AXSlider") ? nil : "inc"
                case "AXDecrement": return (el.role == "AXIncrementor" || el.role == "AXSlider") ? nil : "dec"
                case "AXConfirm": return ["AXTextField", "AXTextArea", "AXSearchField"].contains(el.role) ? nil : "confirm"
                case "AXShowMenu": return !active && el.role != "AXPopUpButton" && el.role != "AXMenuButton" ? "menu" : nil
                case "AXPick": return "pick"
                case "AXCancel": return "cancel"
                case "AXScrollToVisible": return outOfView ? "reveal" : nil
                default: return nil
                }
            }
            flags.append(contentsOf: acts)
            if browser { flags.append("browser") }
            if !flags.isEmpty { s += " [\(flags.joined(separator: ","))]" }
            if let extraSuffix, !extraSuffix.isEmpty { s += " \(extraSuffix)" }
            if let hidden = el.hiddenRows, hidden > 0 { s += " (+\(hidden) hidden)" }
            return s
        }
        var s = "\(el.ref) \(el.role)"
        if let sub = el.subrole, sub != "AXUnknown" { s += "/\(sub.replacingOccurrences(of: "AX", with: ""))" }
        if let label = el.label {
            s += " \"\(Self.clip(label, 80))\""
            if el.ownName == nil { s += (el.nearbyLabel ?? "").isEmpty ? "(tip)" : "(label)" }
        }
        if let row = el.rowLabel { s += " row\"\(Self.clip(row, 40))\"" }
        if let shown = el.visibleText, shown != el.label, shown != el.value { s += " text\"\(Self.clip(shown, 60))\"" }
        if let v = el.value, !v.isEmpty, v != el.label {
            // A scroll bar's position is a long fraction; two digits tell where it stands.
            let shown = el.role == "AXScrollBar" ? Double(v).map { Self.number(($0 * 100).rounded() / 100) } ?? v : v
            s += " value=\"\(Self.clip(shown, 80))\""
        }
        if let low = el.minValue, let high = el.maxValue { s += " range \(Self.number(low))..\(Self.number(high))" }
        if let o = el.orientation { s += " \(o)" }
        if let id = el.identifier, !id.isEmpty, id.count < 60, !Self.isEphemeralIdentifier(id) { s += " id=\(id)" }
        if includeFrames, let f = el.frame { s += " @\(f.compact)" }
        var flags = Self.state(el)
        if outOfView { flags.append("out of view") }
        if canvas { flags.append("canvas") }
        // The context menu and scrolling into view are offered by nearly everything: they are told only where they
        // are the way to use the element.
        let active = el.actions.contains { !UIElement.passiveActions.contains($0) }
        let acts = el.actions.compactMap { a -> String? in
            switch a {
            case "AXPress": return Self.intrinsicPressRoles.contains(el.role) ? nil : "press"
            case "AXIncrement": return "inc"
            case "AXDecrement": return "dec"
            case "AXConfirm": return "confirm"
            case "AXShowMenu": return !active || el.role == "AXPopUpButton" || el.role == "AXMenuButton" ? "menu" : nil
            case "AXPick": return "pick"
            case "AXCancel": return "cancel"
            case "AXScrollToVisible": return outOfView ? "reveal" : nil
            default: return nil
            }
        }
        flags.append(contentsOf: acts)
        if browser { flags.append("browser") }
        if !flags.isEmpty { s += " [\(flags.joined(separator: ","))]" }
        if let hidden = el.hiddenRows, hidden > 0 { s += " (+\(hidden) rows out of view; scroll to reach them)" }
        return s
    }

    /// Ephemeral AppKit (`_NS:142`) or UUID accessibility identifiers carry no stable meaning across runs.
    static func isEphemeralIdentifier(_ id: String) -> Bool {
        if id.hasPrefix("_NS:"), id.count > 4, id.dropFirst(4).allSatisfy({ $0.isASCII && $0.isNumber }) { return true }
        if id.count == 36, id.range(of: #"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    static func state(_ el: UIElement) -> [String] {
        var flags: [String] = []
        if !el.enabled { flags.append("disabled") }
        if el.focused { flags.append("focused") }
        if el.selected { flags.append("selected") }
        return flags
    }

    static func number(_ d: Double) -> String {
        d == d.rounded() && abs(d) < 1e15 ? String(Int(d)) : String(format: "%g", d)
    }

    /// What an observation says about a ref: its line, an inline palette item, or for a table cell its entry in the row's line ("e22=\"3\"").
    public static func mention(of ref: String, in observation: String) -> String? {
        // A quoted text is stepped over whole, so a ref written inside a cell's text is not taken for a cell.
        let quoted = #""(?:[^"\\]|\\.)*""#
        let cell = try? NSRegularExpression(pattern: quoted + "|(?<![A-Za-z0-9])(" + NSRegularExpression.escapedPattern(for: ref)
                                            + #")(?![0-9])\*?(?:"# + quoted + ")?(?:=" + quoted + ")?")
        var inRow: String?
        for line in observation.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix(ref + " ") { return String(line) }
            let isContainerLine = text.hasPrefix("row ") || text.hasPrefix("rows ") || text.contains(" AXRow ")
                || text.hasPrefix("chk:") || text.hasPrefix("btn:") || text.hasPrefix("radio:")
                || (text.hasPrefix("e") && text.range(of: #"^e\d+ r\d+\*?:"#, options: .regularExpression) != nil)
            guard inRow == nil, isContainerLine, let cell else { continue }
            let ns = text as NSString
            let entry = cell.matches(in: text, range: NSRange(location: 0, length: ns.length)).first { $0.range(at: 1).location != NSNotFound }
            if let entry { inRow = ns.substring(with: entry.range) }
        }
        return inRow
    }

    /// A text as it stands between the quotes of a row's line, with the plan language's own escapes: a quote inside a
    /// cell does not end its text, and the text can be copied into a plan as it is.
    static func escaped(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    static func clip(_ s: String, _ n: Int) -> String {
        let flat = s.replacingOccurrences(of: "\n", with: " ")
        return flat.count > n ? String(flat.prefix(n)) + "…" : flat
    }
}
