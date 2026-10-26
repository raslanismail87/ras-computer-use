import Foundation

/// Renders a snapshot as compact text for planners and agents: one line per meaningful element, indented by depth,
/// within a token budget (≈ 4 characters per token), stating what was omitted.
public struct ObservationRenderer: Sendable {
    public var tokenBudget: Int
    public var menuTokenBudget: Int
    public var includeFrames: Bool

    /// The menu has its own budget so the planner always sees the app's full command vocabulary.
    public init(tokenBudget: Int = 3000, menuTokenBudget: Int = 3000, includeFrames: Bool = true) {
        self.tokenBudget = tokenBudget
        self.menuTokenBudget = menuTokenBudget
        self.includeFrames = includeFrames
    }

    private static let decorative: Set<String> = ["AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXLayoutItem",
                                                  "AXUnknown", "AXSplitter", "AXGrowArea", "AXMatte", "AXList", "AXOutline"]

    /// Whether the menu's enabled states are current (the app is frontmost) or possibly stale (a background app keeps the
    /// states its menus had when it was last active).
    public enum MenuState: Sendable { case current, stale }

    public func render(_ snapshot: Snapshot, menu: [MenuCommand] = [], ocr: [TextBox] = [], language: String? = nil,
                       menuState: MenuState = .current) -> String {
        var lines: [String] = []
        let appLine = "app: \(snapshot.app.name)" + (snapshot.app.bundleId.map { " (\($0))" } ?? "")
            + (snapshot.app.toolkit.map { " toolkit: \($0)" } ?? "") + (language.map { " language: \($0)" } ?? "")
            + (Self.showsWebPage(snapshot) ? " content: web page" : "")
        lines.append(appLine)
        if snapshot.windows.isEmpty { lines.append("windows: none (the app is running and has no open window)") }
        let budgetChars = tokenBudget * 4
        var used = appLine.count
        var omitted = 0
        var omittedByWindow: [String: Int] = [:]

        let blocking = Resolver.blockingDialog(snapshot)
        let browser = Self.browserControls(snapshot)
        let behindSheet = Resolver.blockedBySheet(snapshot)
        for window in snapshot.windows {
            var flags: [String] = []
            if window.isFocused { flags.append("focused") }
            if window.ref == blocking { flags.append("blocking (the window behind it takes no input until it closes)") }
            if let sheet = snapshot.elements.last(where: { $0.role == "AXSheet" && $0.windowRef == window.ref }) {
                flags.append("with sheet \(sheet.ref)\(sheet.label.map { " \"\($0)\"" } ?? "") in front (listed first; the rest of the window takes no input until it closes)")
            }
            if window.isMain { flags.append("main") }
            if let sub = window.subrole, sub != "AXStandardWindow" { flags.append(sub.replacingOccurrences(of: "AX", with: "").lowercased()) }
            let header = "window \(window.ref) \"\(window.title)\"" + (flags.isEmpty ? "" : " " + flags.joined(separator: " "))
                + (includeFrames ? (window.frame.map { " @\($0.compact)" } ?? "") : "")
            lines.append(header)
            used += header.count
            // A sheet takes the window's input: its elements come first, so the budget never cuts them off.
            let all = snapshot.elements.filter { $0.windowRef == window.ref }
            let elements = all.filter { !behindSheet.contains($0.ref) } + all.filter { behindSheet.contains($0.ref) }
            for el in elements {
                guard keep(el) else { continue }
                let line = String(repeating: "  ", count: min(el.depth, 8)) + describe(el, browser: browser.contains(el.ref))
                if used + line.count > budgetChars {
                    omitted += 1
                    omittedByWindow[window.ref, default: 0] += 1
                    continue
                }
                lines.append(line)
                used += line.count + 1
            }
        }
        if !ocr.isEmpty {
            lines.append("visible text (OCR):")
            for box in ocr.prefix(80) {
                let line = "  text\"\(box.text)\" @\(box.frame.compact)"
                if used + line.count > budgetChars { omitted += 1; continue }
                lines.append(line)
                used += line.count + 1
            }
        }
        if !menu.isEmpty {
            lines.append(menuState == .current ? "menu:"
                         : "menu (the app is in the background: enabled states may be stale until a command runs):")
            var menuUsed = 0
            for cmd in menu {
                let state = cmd.enabled ? "" : (menuState == .current ? " [disabled]" : " [disabled?]")
                let line = "  " + cmd.displayPath + (cmd.shortcut.map { " (\($0))" } ?? "") + (cmd.checked ? " ✓" : "") + state
                if menuUsed + line.count > menuTokenBudget * 4 { omitted += 1; continue }
                lines.append(line)
                menuUsed += line.count + 1
            }
        }
        if omitted > 0 || snapshot.truncated {
            let per = omittedByWindow.map { "\($0.key): \($0.value)" }.sorted().joined(separator: ", ")
            lines.append("(omitted \(omitted) lines to fit the budget\(per.isEmpty ? "" : "; " + per)\(snapshot.truncated ? "; tree truncated" : ""))")
        }
        return lines.joined(separator: "\n")
    }

    func keep(_ el: UIElement) -> Bool {
        if el.isInteractive { return true }
        if el.label != nil && el.role == "AXStaticText" { return true }
        if let v = el.value, !v.isEmpty, el.role == "AXStaticText" || el.role == "AXTextArea" { return true }
        if Self.decorative.contains(el.role) { return el.label != nil && el.childCount > 0 }
        return el.label != nil || el.role == "AXImage" || el.role == "AXWebArea"
    }

    func describe(_ el: UIElement, browser: Bool = false) -> String {
        var s = "\(el.ref) \(el.role)"
        if let sub = el.subrole, sub != "AXUnknown" { s += "/\(sub.replacingOccurrences(of: "AX", with: ""))" }
        if let label = el.label {
            s += " \"\(Self.clip(label, 80))\""
            if el.title == nil && el.description == nil && el.placeholder == nil, el.nearbyLabel != nil { s += "(label)" }
        }
        if let row = el.rowLabel { s += " row\"\(Self.clip(row, 40))\"" }
        if let shown = el.visibleText, shown != el.label, shown != el.value { s += " text\"\(Self.clip(shown, 60))\"" }
        if let v = el.value, !v.isEmpty, v != el.label { s += " value=\"\(Self.clip(v, 80))\"" }
        if let id = el.identifier, !id.isEmpty, id.count < 60 { s += " id=\(id)" }
        if includeFrames, let f = el.frame { s += " @\(f.compact)" }
        var flags: [String] = []
        if !el.enabled { flags.append("disabled") }
        if el.focused { flags.append("focused") }
        if el.selected { flags.append("selected") }
        let acts = el.actions.compactMap { a -> String? in
            switch a {
            case "AXPress": return "press"
            case "AXIncrement": return "inc"
            case "AXDecrement": return "dec"
            case "AXConfirm": return "confirm"
            case "AXShowMenu": return "menu"
            case "AXPick": return "pick"
            case "AXCancel": return "cancel"
            default: return nil
            }
        }
        flags.append(contentsOf: acts)
        if browser { flags.append("browser") }
        if !flags.isEmpty { s += " [\(flags.joined(separator: ","))]" }
        if let hidden = el.hiddenRows, hidden > 0 { s += " (+\(hidden) rows out of view; scroll to reach them)" }
        return s
    }

    /// Whether the focused window mostly shows a web page (a browser tab or a web app in its own window). Its menu bar
    /// and window buttons then belong to the browser and act on the page itself, not on the web app's document.
    public static func showsWebPage(_ snapshot: Snapshot) -> Bool {
        guard isBrowser(snapshot.app.bundleId), let window = snapshot.windows.first(where: \.isFocused) ?? snapshot.windows.first,
              let wf = window.frame else { return false }
        return snapshot.elements.contains { el in
            guard el.role == "AXWebArea", el.windowRef == window.ref, let f = el.frame else { return false }
            return f.width * f.height >= 0.5 * wf.width * wf.height
        }
    }

    /// Web browsers (and the app windows they open for installed web apps). Native apps that embed a web view (a
    /// dictionary, an Electron app) keep their own menus and controls.
    static func isBrowser(_ bundleId: String?) -> Bool {
        guard let id = bundleId?.lowercased() else { return false }
        return ["com.google.chrome", "com.apple.safari", "com.apple.safaritechnologypreview", "org.mozilla.firefox", "com.microsoft.edgemac",
                "company.thebrowser.browser", "com.brave.browser", "com.operasoftware.opera", "com.vivaldi.vivaldi", "org.chromium.chromium"]
            .contains { id == $0 || id.hasPrefix($0 + ".") }
    }

    /// The browser's own controls in the window showing a web page: interactive elements outside its web area (the
    /// browser's toolbar and menus), apart from the window's close, minimise and zoom buttons and anything in a sheet (a
    /// save panel the page opened). They act on the page itself.
    public static func browserControls(_ snapshot: Snapshot) -> Set<String> {
        guard showsWebPage(snapshot), let window = (snapshot.windows.first(where: \.isFocused) ?? snapshot.windows.first)?.ref else { return [] }
        let byRef = Dictionary(snapshot.elements.map { ($0.ref, $0) }, uniquingKeysWith: { a, _ in a })
        var placed: [String: Bool] = [:]
        // Whether the element lies in the page or a sheet (memoised; a cycle counts as neither).
        func excluded(_ el: UIElement) -> Bool {
            if let known = placed[el.ref] { return known }
            placed[el.ref] = false
            let result = el.role == "AXWebArea" || el.role == "AXSheet" || (el.parentRef.flatMap { byRef[$0] }.map(excluded) ?? false)
            placed[el.ref] = result
            return result
        }
        let windowButtons: Set<String> = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"]
        return Set(snapshot.elements.filter {
            $0.windowRef == window && $0.isInteractive && !windowButtons.contains($0.subrole ?? "") && !excluded($0)
        }.map(\.ref))
    }

    static func clip(_ s: String, _ n: Int) -> String {
        let flat = s.replacingOccurrences(of: "\n", with: " ")
        return flat.count > n ? String(flat.prefix(n)) + "…" : flat
    }
}
