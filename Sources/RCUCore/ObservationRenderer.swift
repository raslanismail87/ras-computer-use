import Foundation

/// Renders a snapshot as compact text for planners and agents: one line per meaningful element with its children
/// directly below it, tables as grids, within a token budget (≈ 4 characters per token), stating what was omitted.
/// When the budget is short, what the work is about (the focus, sheets, tables, text, pages, drawing surfaces) is kept
/// before the controls around it, and those nearest the focus before those far from it.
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
    /// Roles a drawing surface or custom view shows up as.
    private static let surfaceRoles: Set<String> = ["AXGroup", "AXLayoutArea", "AXScrollArea", "AXUnknown", "AXImage", "AXCanvas"]
    /// Containers that show nothing themselves: they do not fill the area they span.
    private static let hollowRoles: Set<String> = surfaceRoles.union(["AXSplitGroup", "AXLayoutItem", "AXMatte", "AXGrowArea"])
    private static let gridRoles: Set<String> = ["AXTable", "AXOutline"]
    /// What the work is about, as opposed to the controls around it.
    private static let contentRoles: Set<String> = ["AXTextArea", "AXWebArea"]
    /// The part of the budget controls keep when the content alone would use all of it (a long page must not hide
    /// the toolbar that navigates it).
    private static let chromeShare = 0.3

    /// Whether the menu's enabled states are current (the app is frontmost) or possibly stale (a background app keeps the
    /// states its menus had when it was last active).
    public enum MenuState: Sendable { case current, stale }

    /// Said of a window that is listed without its elements (another document of the app).
    static let unreadNote = "(another window: its elements are not listed until it is in front, or all windows are looked at)"
    /// The parts of a scroll bar: the bar itself tells where it stands and takes a value.
    static let scrollBarParts: Set<String> = ["AXIncrementArrow", "AXDecrementArrow", "AXIncrementPage", "AXDecrementPage"]

    /// One line of an observation: its text, the elements it stands for (a row's line stands for the row and its
    /// cells) and the line it is listed under.
    struct Line {
        var text: String
        var refs: [String]
        var parent: Int?
        /// A table's row, told with its cells.
        var row = false
    }

    /// The lines an observation lists for one window, in reading order and without a budget.
    func lines(of window: WindowInfo, in snapshot: Snapshot) -> [Line] {
        var pass = Pass(renderer: self, snapshot: snapshot, blocking: Resolver.blockingDialog(snapshot))
        pass.window(window, order: 0)
        return pass.entries.map { Line(text: $0.text, refs: $0.refs, parent: $0.parent, row: $0.row) }
    }

    /// Most lines a search of the observation returns.
    static let findLimit = 60

    /// The lines of the observation that show `needle` (case and accents aside; in a label, a value, a role or a
    /// ref), each under the lines that say where it is, without a budget: what a crowded window's budget would cut
    /// is found by what it is called. Menu commands that show it follow.
    public func render(_ snapshot: Snapshot, finding needle: String, menu: [MenuCommand] = [], language: String? = nil) -> String {
        rendered(snapshot, finding: needle, menu: menu, language: language).text
    }

    public func rendered(_ snapshot: Snapshot, finding needle: String, menu: [MenuCommand] = [], language: String? = nil) -> Rendered {
        let wanted = Resolver.fold(needle)
        var shown = Set<String>()
        var out = ["app: \(snapshot.app.name)" + (snapshot.app.bundleId.map { " (\($0))" } ?? "") + (language.map { " language: \($0)" } ?? "")]
        var found = 0, more = 0
        for window in snapshot.windows {
            let lines = self.lines(of: window, in: snapshot)
            var chosen = [Bool](repeating: false, count: lines.count)
            var hits = Set<Int>()
            for (i, line) in lines.enumerated() where Resolver.fold(line.text).contains(wanted) {
                guard found < Self.findLimit else { more += 1; continue }
                found += 1
                hits.insert(i)
                var above: Int? = i
                while let a = above, !chosen[a] {
                    chosen[a] = true
                    above = lines[a].parent
                }
            }
            let titled = Resolver.fold(window.title).contains(wanted)
            guard !hits.isEmpty || titled else { continue }
            out.append("window \(window.ref) \"\(window.title)\"" + (window.isFocused ? " focused" : "") + (window.walked ? "" : " " + Self.unreadNote))
            out.append(contentsOf: lines.indices.filter { chosen[$0] }.map { lines[$0].text })
            shown.insert(window.ref)
            for i in lines.indices where chosen[i] { shown.formUnion(lines[i].refs) }
        }
        let commands = menu.filter { Resolver.fold($0.displayPath).contains(wanted) }
        if !commands.isEmpty {
            out.append("menu:")
            out.append(contentsOf: commands.prefix(Self.findLimit).map { "  " + $0.displayPath + ($0.shortcut.map { " (\($0))" } ?? "") + ($0.checked ? " ✓" : "") })
        }
        if out.count == 1 {
            out.append("nothing shows \"\(needle)\"" + (snapshot.windows.contains { !$0.walked } ? " in the windows listed with their elements" : "")
                       + (snapshot.truncated ? " (the app's tree was read up to a limit)" : ""))
        }
        if more > 0 { out.append("(\(more) more lines show it)") }
        return Rendered(text: out.joined(separator: "\n"), refs: shown)
    }

    /// An observation as text, with the refs it shows its reader: every window's, and those of the elements its
    /// lines stand for (a line the budget dropped shows none).
    public struct Rendered: Sendable {
        public var text: String
        public var refs: Set<String>
    }

    public func render(_ snapshot: Snapshot, menu: [MenuCommand] = [], ocr: [TextBox] = [], language: String? = nil,
                       menuState: MenuState = .current) -> String {
        rendered(snapshot, menu: menu, ocr: ocr, language: language, menuState: menuState).text
    }

    public func rendered(_ snapshot: Snapshot, menu: [MenuCommand] = [], ocr: [TextBox] = [], language: String? = nil,
                         menuState: MenuState = .current) -> Rendered {
        var lines: [String] = []
        var shown = Set(snapshot.windows.map(\.ref))
        let appLine = "app: \(snapshot.app.name)" + (snapshot.app.bundleId.map { " (\($0))" } ?? "")
            + (snapshot.app.toolkit.map { " toolkit: \($0)" } ?? "") + (language.map { " language: \($0)" } ?? "")
            + (Self.showsWebPage(snapshot) ? " content: web page" : "")
        lines.append(appLine)
        // A walk cut at its limits still lists every window: an empty list in a snapshot that is not whole was not answered.
        if snapshot.windows.isEmpty {
            lines.append(snapshot.unanswered || snapshot.truncated ? "windows: not read (the app did not answer in time; look again)"
                         : "windows: none (the app is running and has no open window)")
        }
        let budgetChars = tokenBudget * 4
        var used = appLine.count
        var omitted = 0
        var omittedByWindow: [String: Int] = [:]

        let blocking = Resolver.blockingDialog(snapshot)
        let drawn = Set(Self.drawnWindows(snapshot))
        var pass = Pass(renderer: self, snapshot: snapshot, blocking: blocking)
        var headers: [String] = []
        for (order, window) in snapshot.windows.enumerated() {
            var flags: [String] = []
            if window.isFocused { flags.append("focused") }
            if window.ref == blocking { flags.append("blocking (the window behind it takes no input until it closes)") }
            if let sheet = snapshot.elements.last(where: { $0.role == "AXSheet" && $0.windowRef == window.ref }) {
                flags.append("with sheet \(sheet.ref)\(sheet.label.map { " \"\($0)\"" } ?? "") in front (listed first; the rest of the window takes no input until it closes)")
            }
            if window.isMain { flags.append("main") }
            if let sub = window.subrole, sub != "AXStandardWindow" { flags.append(sub.replacingOccurrences(of: "AX", with: "").lowercased()) }
            switch window.placement {
            case .otherSpace? where !window.walked:
                flags.append("(on another Space, where accessibility reaches nothing: its controls cannot be read or used until the app is brought to the front with activate)")
            case .otherSpace?:
                flags.append("(on another Space: its controls take input only once the app is brought to the front with activate)")
            case .unlisted?:
                flags.append("(shown on screen, but the app lists no windows to accessibility: its controls cannot be read)")
            case .hidden?:
                flags.append("(not shown: hidden while its app is in the background, or minimized; it takes no input until the app is brought to the front with activate)")
            case nil:
                if !window.walked { flags.append(Self.unreadNote) }
            }
            if let hint = pass.panelHints[window.ref] { flags.append(hint) }
            if drawn.contains(window.ref) { flags.append("[canvas: drawn by the app; nothing in it is exposed to accessibility, so a picture shows it]") }
            let header = "window \(window.ref) \"\(window.title)\"" + (flags.isEmpty ? "" : " " + flags.joined(separator: " "))
                + (includeFrames ? (window.frame.map { " @\($0.compact)" } ?? "") : "")
            headers.append(header)
            used += header.count
            pass.window(window, order: window.isFocused ? 0 : order + 1)
        }

        // Lines are chosen by importance and printed in reading order. A line brings the lines it is listed under with
        // it (the panes and groups that say where it is), so it never reads as part of whatever else was printed above it.
        let entries = pass.entries
        var chosen = [Bool](repeating: false, count: entries.count)
        let ranked = entries.indices.sorted {
            (entries[$0].rank, entries[$0].windowOrder, entries[$0].distance, $0) < (entries[$1].rank, entries[$1].windowOrder, entries[$1].distance, $1)
        }
        func take(_ candidates: [Int], limit: Int) {
            for i in candidates where !chosen[i] {
                var lines = [i]
                var above = entries[i].parent
                while let a = above, !chosen[a] {
                    lines.append(a)
                    above = entries[a].parent
                }
                let cost = lines.reduce(0) { $0 + entries[$1].text.count + 1 }
                guard used + cost - 1 <= limit else { continue }
                for line in lines { chosen[line] = true }
                used += cost
            }
        }
        let content = ranked.filter { entries[$0].rank <= 1 }, chrome = ranked.filter { entries[$0].rank == 2 }
        let reserve = min(chrome.reduce(0) { $0 + entries[$1].text.count + 1 }, Int(Double(budgetChars) * Self.chromeShare))
        take(content, limit: budgetChars - reserve)
        take(chrome, limit: budgetChars)
        take(ranked, limit: budgetChars)
        for (window, header) in zip(snapshot.windows, headers) {
            lines.append(header)
            for i in entries.indices where entries[i].window == window.ref {
                if chosen[i] {
                    lines.append(entries[i].text)
                    shown.formUnion(entries[i].refs)
                } else {
                    omitted += 1
                    omittedByWindow[window.ref, default: 0] += 1
                }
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
            // Commands kept from an earlier reading carry their own mark: the app was used since they were read.
            lines.append(menuState == .stale ? "menu (the app is in the background: enabled states may be stale until a command runs):"
                         : menu.contains(where: \.stale) ? "menu (read before the latest actions: enabled states may be stale):" : "menu:")
            var menuUsed = 0
            for cmd in menu {
                let state = cmd.enabled ? "" : (menuState == .current && !cmd.stale ? " [disabled]" : " [disabled?]")
                let line = "  " + cmd.displayPath + (cmd.shortcut.map { " (\($0))" } ?? "") + (cmd.checked ? " ✓" : "") + state
                if menuUsed + line.count > menuTokenBudget * 4 { omitted += 1; continue }
                lines.append(line)
                menuUsed += line.count + 1
            }
        }
        if omitted > 0 || snapshot.truncated {
            let per = omittedByWindow.map { "\($0.key): \($0.value)" }.sorted().joined(separator: ", ")
            let cut = snapshot.unanswered ? "; tree truncated: the app did not answer in time, so what is missing may still be there"
                : snapshot.truncated ? "; tree truncated" : ""
            lines.append("(omitted \(omitted) lines to fit the budget\(per.isEmpty ? "" : "; " + per)\(cut))")
        }
        return Rendered(text: lines.joined(separator: "\n"), refs: shown)
    }

    func keep(_ el: UIElement, canvas: Bool = false) -> Bool {
        if canvas { return true }
        if let sub = el.subrole, Self.scrollBarParts.contains(sub) { return false }
        if el.isInteractive { return true }
        if el.label != nil && el.role == "AXStaticText" { return true }
        if let v = el.value, !v.isEmpty, el.role == "AXStaticText" || el.role == "AXTextArea" { return true }
        // A live scroll bar tells how far its area is scrolled, and setting its value scrolls there.
        if el.role == "AXScrollBar" { return el.enabled && !(el.value ?? "").isEmpty }
        if Self.decorative.contains(el.role) { return el.label != nil && el.childCount > 0 }
        return el.label != nil || el.role == "AXImage" || el.role == "AXWebArea"
    }

    /// One element's line. `canvas` marks a drawing surface; `outOfView` an element scrolled out of sight (the pointer
    /// cannot reach it until it is scrolled into view, or it offers to scroll itself back: "reveal").
    func describe(_ el: UIElement, browser: Bool = false, canvas: Bool = false, outOfView: Bool = false) -> String {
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
        if let id = el.identifier, !id.isEmpty, id.count < 60 { s += " id=\(id)" }
        if includeFrames, let f = el.frame { s += " @\(f.compact)" }
        var flags = Self.state(el)
        if outOfView { flags.append("out of view") }
        if canvas { flags.append("canvas") }
        // The context menu and scrolling into view are offered by nearly everything: they are told only where they
        // are the way to use the element.
        let active = el.actions.contains { !UIElement.passiveActions.contains($0) }
        let acts = el.actions.compactMap { a -> String? in
            switch a {
            case "AXPress": return "press"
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

    private static func state(_ el: UIElement) -> [String] {
        var flags: [String] = []
        if !el.enabled { flags.append("disabled") }
        if el.focused { flags.append("focused") }
        if el.selected { flags.append("selected") }
        return flags
    }

    static func number(_ d: Double) -> String {
        d == d.rounded() && abs(d) < 1e15 ? String(Int(d)) : String(format: "%g", d)
    }

    /// What an observation says about a ref: its line, or for a table cell its entry in the row's line ("e22=\"3\"").
    public static func mention(of ref: String, in observation: String) -> String? {
        // A quoted text is stepped over whole, so a ref written inside a cell's text is not taken for a cell.
        let quoted = #""(?:[^"\\]|\\.)*""#
        let cell = try? NSRegularExpression(pattern: quoted + "|(?<![A-Za-z0-9])(" + NSRegularExpression.escapedPattern(for: ref)
                                            + ")(?![0-9])(?:" + quoted + ")?(?:=" + quoted + ")?")
        var inRow: String?
        for line in observation.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix(ref + " ") { return String(line) }
            guard inRow == nil, text.hasPrefix("row ") || text.hasPrefix("rows ") || text.contains(" AXRow "), let cell else { continue }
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

    // MARK: Structure

    /// The snapshot's elements as a tree. Refs are numbered level by level, so the flat list is not in reading order.
    struct Tree {
        let elements: [UIElement]
        let position: [String: Int]
        private(set) var children: [[Int]]
        private(set) var parent: [Int?]
        /// Per window: the elements without a parent in it.
        private(set) var roots: [String: [Int]] = [:]

        init(_ snapshot: Snapshot) { self.init(snapshot.elements) }

        init(_ elements: [UIElement]) {
            self.elements = elements
            position = Dictionary(elements.enumerated().map { ($1.ref, $0) }, uniquingKeysWith: { a, _ in a })
            children = Array(repeating: [], count: elements.count)
            parent = Array(repeating: nil, count: elements.count)
            for (i, el) in elements.enumerated() {
                // A walk lists parents before their children; anything else could form a cycle and counts as a root.
                if let p = el.parentRef.flatMap({ position[$0] }), p < i, elements[p].windowRef == el.windowRef {
                    children[p].append(i)
                    parent[i] = p
                } else if let w = el.windowRef {
                    roots[w, default: []].append(i)
                }
            }
        }

        /// Everything below `i` in reading order; with `stop`, elements it accepts are listed but not entered.
        func descendants(of i: Int, stoppingAt stop: ((UIElement) -> Bool)? = nil) -> [Int] {
            var out: [Int] = []
            var stack = Array(children[i].reversed())
            while let n = stack.popLast() {
                out.append(n)
                if stop?(elements[n]) != true { stack.append(contentsOf: children[n].reversed()) }
            }
            return out
        }

        func ancestors(of i: Int) -> [Int] {
            var out: [Int] = []
            var node = parent[i]
            while let n = node {
                out.append(n)
                node = parent[n]
            }
            return out
        }
    }

    /// Drawing surfaces: large areas most of which holds no control, text or other content, so a plan can draw there.
    /// Of a surface nested in bare containers, the innermost one counts.
    /// Windows whose content the app draws itself and exposes nothing of to accessibility (an OpenGL or Metal interface):
    /// walked, on screen and large, with the keyboard on the window itself and nothing in it but title-bar controls.
    /// Only a snapshot the app finished answering, and that no limit cut, can show that, as it can show nothing absent
    /// otherwise.
    public static func drawnWindows(_ s: Snapshot) -> [String] {
        guard !s.truncated, !s.unanswered else { return [] }
        return s.windows.filter { w in
            guard w.walked, w.placement == nil, let f = w.frame, f.width >= 150, f.height >= 194 else { return false }
            let inside = s.elements.filter { $0.windowRef == w.ref }
            // The title bar's buttons, title and what they hold (a button's own groups) lie in its strip.
            func titleBar(_ el: UIElement) -> Bool { ObservationDiff.isWindowControl(el, in: s) || el.frame.map { $0.y + $0.height <= f.y + 44 } == true }
            return inside.contains { isWindowItself($0, w) } && inside.allSatisfy { titleBar($0) || isWindowItself($0, w) }
        }.map(\.ref)
    }

    /// An element that is the window: an app whose focused element is the window itself lists it among its elements.
    static func isWindowItself(_ el: UIElement, _ w: WindowInfo) -> Bool {
        guard el.role == "AXWindow", el.parentRef == nil, let f = el.frame, let wf = w.frame else { return false }
        return abs(f.x - wf.x) <= 2 && abs(f.y - wf.y) <= 2 && abs(f.width - wf.width) <= 2 && abs(f.height - wf.height) <= 2
    }

    public static func canvases(_ snapshot: Snapshot) -> Set<String> {
        let tree = Tree(snapshot)
        return Set(canvases(tree, windows: snapshot.windows).map { tree.elements[$0].ref })
    }

    static func canvases(_ tree: Tree, windows: [WindowInfo]) -> Set<Int> {
        let windowArea = Dictionary(windows.compactMap { w in w.frame.map { (w.ref, $0.area) } }, uniquingKeysWith: { a, _ in a })
        var found: Set<Int> = [], around: Set<Int> = []
        // Children come after their parents, so going backwards meets the innermost surface first.
        for i in tree.elements.indices.reversed() {
            let el = tree.elements[i]
            guard surfaceRoles.contains(el.role), !around.contains(i), let f = el.frame, f.width >= 150, f.height >= 150,
                  f.area >= 0.15 * (el.windowRef.flatMap { windowArea[$0] } ?? 0) else { continue }
            let free = freeArea(of: i, in: tree)
            guard free.share >= 0.5, free.width >= 150, free.height >= 150 else { continue }
            found.insert(i)
            around.formUnion(tree.ancestors(of: i))
        }
        return found
    }

    /// The largest rectangle inside an element that nothing in it fills, on a 16 × 16 grid: its share of the element
    /// and its size in points. Bare containers fill nothing; controls, texts and named or valued elements do.
    static func freeArea(of i: Int, in tree: Tree) -> (share: Double, width: Double, height: Double) {
        guard let f = tree.elements[i].frame, !f.isEmpty else { return (0, 0, 0) }
        let n = 16
        var filled = [Bool](repeating: false, count: n * n)
        for d in tree.descendants(of: i) {
            let el = tree.elements[d]
            guard el.isInteractive || el.label != nil || !(el.value ?? "").isEmpty || !hollowRoles.contains(el.role),
                  let r = el.frame?.intersection(f) else { continue }
            let c0 = max(0, Int((r.minX - f.minX) / f.width * Double(n))), c1 = min(n - 1, Int(((r.maxX - f.minX) / f.width * Double(n)).rounded(.up)) - 1)
            let r0 = max(0, Int((r.minY - f.minY) / f.height * Double(n))), r1 = min(n - 1, Int(((r.maxY - f.minY) / f.height * Double(n)).rounded(.up)) - 1)
            guard c0 <= c1, r0 <= r1 else { continue }
            for y in r0...r1 { for x in c0...c1 { filled[y * n + x] = true } }
        }
        // Largest all-free rectangle: per row, the free run above each cell, then the widest span at every height.
        var heights = [Int](repeating: 0, count: n)
        var best = (cells: 0, w: 0, h: 0)
        for y in 0..<n {
            for x in 0..<n { heights[x] = filled[y * n + x] ? 0 : heights[x] + 1 }
            for x in 0..<n where heights[x] > 0 {
                var low = heights[x]
                for x2 in x..<n {
                    low = min(low, heights[x2])
                    if low == 0 { break }
                    if low * (x2 - x + 1) > best.cells { best = (low * (x2 - x + 1), x2 - x + 1, low) }
                }
            }
        }
        return (Double(best.cells) / Double(n * n), Double(best.w) / Double(n) * f.width, Double(best.h) / Double(n) * f.height)
    }

    /// Where every table row and cell among the elements sits, zero-based and by ref: by the app's own indexes where it
    /// gives them, else by the order of the rows read and by the cells' places on screen (cells at one height are a
    /// row, cells with one left edge a column). A row has no column.
    public static func gridPlaces(_ elements: [UIElement]) -> [String: (row: Int, column: Int?)] {
        let tree = Tree(elements)
        var places: [String: (row: Int, column: Int?)] = [:]
        for i in elements.indices where gridRoles.contains(elements[i].role) {
            guard let grid = Grid(table: i, tree: tree) else { continue }
            for row in grid.rows {
                if let r = row.element { places[elements[r].ref] = (row.index, nil) }
                for cell in row.cells where elements[cell.position].role == "AXCell" { places[elements[cell.position].ref] = (row.index, cell.column) }
            }
        }
        return places
    }

    /// A table or outline read as rows of cells.
    struct Grid {
        struct Cell {
            var position: Int
            /// The element whose ref stands for the cell in its row's line: the cell, or the text field that is its
            /// only text (what takes typing is the field, not the cell around it).
            var shown: Int
            var field: Bool
            var column: Int
            var label: String?
            var text: String
            var selected: Bool
            var focused: Bool
            /// Nothing shown and no name that could carry content (a short address such as "B2" is only a name).
            var isEmpty: Bool { text.isEmpty && (label?.count ?? 0) <= 6 }
        }

        struct Row {
            /// Zero-based index in the table.
            var index: Int
            var element: Int?
            var cells: [Cell]
        }

        var rows: [Row] = []
        var columns = 0
        /// Elements the row lines stand for: they get no line of their own.
        var consumed: Set<Int> = []
        /// Row elements and cells: reached through their row's line, not through the table's other children.
        var owned: Set<Int> = []

        /// Nil when the element shows neither cells nor rows.
        init?(table: Int, tree: Tree) {
            let inside = tree.descendants(of: table) { gridRoles.contains($0.role) }
            let cells = inside.filter { tree.elements[$0].role == "AXCell" }
            let rowElements = inside.filter { tree.elements[$0].role == "AXRow" }
            guard !cells.isEmpty || !rowElements.isEmpty else { return nil }
            let ordinal = Dictionary(rowElements.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
            let rowOf: [Int: Int] = Dictionary(cells.compactMap { c in
                tree.ancestors(of: c).prefix { $0 != table }.first { tree.elements[$0].role == "AXRow" }.map { (c, $0) }
            }, uniquingKeysWith: { a, _ in a })
            let inRows = cells.allSatisfy { rowOf[$0] != nil }
            func stated(_ number: Int?) -> Int? { number.flatMap { (0..<UIElement.indexLimit).contains($0) ? $0 : nil } }

            // An app's own row numbers count rows scrolled out of view; the order of the rows read does not. They are
            // kept only where they can be: one number per row element (its own, else the one its cells agree on),
            // ascending. Rows that all call themselves row 0 are numbered as they were read.
            var cellRows: [Int: Set<Int?>] = [:]
            if inRows { for c in cells { cellRows[rowOf[c]!, default: []].insert(stated(tree.elements[c].row)) } }
            let numbers = rowElements.map { r in stated(tree.elements[r].row) ?? cellRows[r].flatMap { $0.count == 1 ? $0.first! : nil } }
            let numbered = !numbers.isEmpty && !numbers.contains(nil) && zip(numbers, numbers.dropFirst()).allSatisfy { $0! < $1! }
            func index(ofRow r: Int) -> Int { numbered ? numbers[ordinal[r]!]! : ordinal[r]! }

            var placed = cells
            var rowAt: [Int: Int] = [:], columnAt: [Int: Int] = [:]
            // Which row element stands for which row of cells.
            var elementAt: [Int: Int] = [:]
            if inRows {
                // A cell belongs to the row element it is in, whatever number the cell gives itself.
                for c in cells { rowAt[c] = index(ofRow: rowOf[c]!) }
                for r in rowElements { elementAt[index(ofRow: r)] = r }
            } else if cells.allSatisfy({ stated(tree.elements[$0].row) != nil }) {
                for c in cells { rowAt[c] = tree.elements[c].row }
                // Row elements beside the cells stand for the rows of their number.
                if numbered { for r in rowElements { elementAt[index(ofRow: r)] = r } }
            } else {
                // Cells that share a height on screen are a row.
                placed = cells.filter { tree.elements[$0].frame != nil }
                let frames = placed.map { tree.elements[$0].frame! }
                let bands = Self.bands(frames.map(\.center.y), tolerance: max(2, (frames.map(\.height).min() ?? 0) / 2))
                for (k, c) in placed.enumerated() { rowAt[c] = bands[k] }
            }
            if placed.allSatisfy({ stated(tree.elements[$0].column) != nil }) {
                for c in placed { columnAt[c] = tree.elements[c].column }
            } else if placed.allSatisfy({ rowOf[$0] != nil }) {
                var next: [Int: Int] = [:]
                for c in placed {
                    columnAt[c] = next[rowAt[c]!, default: 0]
                    next[rowAt[c]!, default: 0] += 1
                }
            } else {
                // Cells that share a left edge are a column.
                placed = placed.filter { tree.elements[$0].frame != nil }
                let frames = placed.map { tree.elements[$0].frame! }
                let bands = Self.bands(frames.map(\.minX), tolerance: max(2, (frames.map(\.width).min() ?? 0) / 2))
                for (k, c) in placed.enumerated() { columnAt[c] = bands[k] }
            }

            var byRow: [Int: Row] = [:]
            for c in placed {
                let el = tree.elements[c]
                let below = tree.descendants(of: c)
                let statics = below.filter { tree.elements[$0].role == "AXStaticText" }
                let fields = below.filter { Self.fieldRoles.contains(tree.elements[$0].role) }
                // A cell shows its own value, else the texts in it. A field that is its only text shows what is being
                // typed, and stands for the cell under its own ref.
                let field = statics.isEmpty && fields.count == 1 ? fields[0] : nil
                let parts = field.map { [$0] } ?? statics
                var text = field.map { Self.shown(tree.elements[$0]) } ?? ""
                if text.isEmpty { text = Self.shown(el) }
                if text.isEmpty { text = parts.map { Self.shown(tree.elements[$0]) }.filter { !$0.isEmpty }.joined(separator: " ") }
                if text.isEmpty { text = el.visibleText ?? "" }
                let name = ([el.title, el.description] + (field.map { [tree.elements[$0].title, tree.elements[$0].description, tree.elements[$0].placeholder] } ?? []))
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
                let cell = Cell(position: c, shown: field ?? c, field: field != nil, column: columnAt[c]!, label: name == text ? nil : name,
                                text: text, selected: el.selected || parts.contains { tree.elements[$0].selected },
                                focused: el.focused || parts.contains { tree.elements[$0].focused })
                byRow[rowAt[c]!, default: Row(index: rowAt[c]!, element: elementAt[rowAt[c]!], cells: [])].cells.append(cell)
                consumed.insert(c)
                consumed.formUnion(parts)
                owned.insert(c)
            }
            // A row without cells (a plain outline, a group row): the texts in it are its cells.
            for (number, r) in elementAt where byRow[number] == nil {
                let texts = tree.descendants(of: r).filter { Self.textRoles.contains(tree.elements[$0].role) && !Self.shown(tree.elements[$0]).isEmpty }
                byRow[number] = Row(index: number, element: r, cells: texts.enumerated().map { k, t in
                    Cell(position: t, shown: t, field: Self.fieldRoles.contains(tree.elements[t].role), column: k, label: nil,
                         text: Self.shown(tree.elements[t]), selected: tree.elements[t].selected, focused: tree.elements[t].focused)
                })
                consumed.formUnion(texts)
            }
            let represented = Set(byRow.values.compactMap(\.element))
            guard !byRow.isEmpty else { return nil }
            consumed.formUnion(represented)
            owned.formUnion(represented)
            rows = byRow.values.sorted { $0.index < $1.index }
            for i in rows.indices { rows[i].cells.sort { ($0.column, $0.position) < ($1.column, $1.position) } }
            columns = (rows.flatMap(\.cells).map(\.column).max() ?? -1) + 1
        }

        private static let fieldRoles: Set<String> = ["AXTextField", "AXTextArea"]
        private static let textRoles: Set<String> = fieldRoles.union(["AXStaticText"])

        /// What an element shows as text: its value, else its title. A field's title names it; it is not what it holds.
        static func shown(_ el: UIElement) -> String {
            for candidate in fieldRoles.contains(el.role) ? [el.value] : [el.value, el.title] {
                if let c = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty { return c }
            }
            return ""
        }

        /// Groups values lying within `tolerance` of the lowest one of their group: the group number of each, ascending.
        static func bands(_ values: [Double], tolerance: Double) -> [Int] {
            var out = [Int](repeating: 0, count: values.count)
            var band = -1, start = -Double.infinity
            for i in values.indices.sorted(by: { values[$0] < values[$1] }) {
                if values[i] - start > tolerance {
                    band += 1
                    start = values[i]
                }
                out[i] = band
            }
            return out
        }
    }

    // MARK: Lines

    private struct Entry {
        var text: String
        var window: String
        var windowOrder: Int
        /// 0: where the work is (the focus, a sheet in front). 1: content (tables, text, pages, drawing surfaces).
        /// 2: the controls around it. 3: what takes no input now (behind a sheet or a dialog).
        var rank: Int
        /// How far the element is from the focused one.
        var distance: Double
        /// The line this one is listed under.
        var parent: Int?
        /// The elements the line stands for.
        var refs: [String] = []
        var row = false
    }

    /// One rendering: walks each window's tree in reading order and collects its lines with their importance.
    private struct Pass {
        let renderer: ObservationRenderer
        let tree: Tree
        let windows: [String: WindowInfo]
        let canvases: Set<Int>
        let browser: Set<String>
        let behindSheet: Set<String>
        let sheetWindows: Set<String>
        let blocking: String?
        /// The focused element and everything it is in.
        let focusPath: Set<Int>
        let focusFrame: (window: String, frame: ScreenRect)?
        /// The places and file lists of native file panels, which are not listed, and what is said instead, by window.
        let panelBrowsers: Set<Int>
        let panelHints: [String: String]
        var entries: [Entry] = []
        private var window = ""
        private var windowOrder = 0
        private var done: Set<Int> = []
        private var consumed: Set<Int> = []
        private var deferred: Set<Int> = []

        init(renderer: ObservationRenderer, snapshot: Snapshot, blocking: String?) {
            let tree = Tree(snapshot)
            self.renderer = renderer
            self.blocking = blocking
            self.tree = tree
            windows = Dictionary(snapshot.windows.map { ($0.ref, $0) }, uniquingKeysWith: { a, _ in a })
            canvases = ObservationRenderer.canvases(tree, windows: snapshot.windows)
            browser = ObservationRenderer.browserControls(snapshot)
            behindSheet = Resolver.blockedBySheet(snapshot)
            sheetWindows = Set(snapshot.elements.filter { $0.role == "AXSheet" }.compactMap(\.windowRef))
            let focused = snapshot.focusedRef.flatMap { tree.position[$0] } ?? tree.elements.firstIndex(where: \.focused)
            focusPath = Set(focused.map { [$0] + tree.ancestors(of: $0) } ?? [])
            focusFrame = focused.flatMap { i in
                guard let w = tree.elements[i].windowRef, let f = tree.elements[i].frame else { return nil }
                return (w, f)
            }
            (panelBrowsers, panelHints) = ObservationRenderer.filePanels(tree, snapshot: snapshot)
        }

        mutating func window(_ info: WindowInfo, order: Int) {
            window = info.ref
            windowOrder = order
            let roots = tree.roots[info.ref] ?? []
            // A sheet takes the window's input: its elements come first.
            for i in tree.elements.indices where tree.elements[i].role == "AXSheet" && tree.elements[i].windowRef == info.ref {
                walk(i, indent: 1, inContent: false, under: nil)
            }
            for i in roots { walk(i, indent: 1, inContent: false, under: nil) }
        }

        /// `under` is the line the element's own line, or those of what it holds, are listed under. `inRow`: inside a
        /// table's row, whose line already tells what the row shows.
        private mutating func walk(_ i: Int, indent: Int, inContent: Bool, under: Int?, inRow: Bool = false) {
            guard !deferred.contains(i), done.insert(i).inserted else { return }
            // A file panel's places and file list are not listed (see `filePanels`), nor anything in them.
            if panelBrowsers.contains(i) { return }
            let el = tree.elements[i]
            var indent = indent, inContent = inContent, under = under
            if !consumed.contains(i) {
                if gridRoles.contains(el.role), let grid = Grid(table: i, tree: tree) { return table(grid, at: i, indent: indent, under: under) }
                let canvas = canvases.contains(i)
                // The icon beside a row's text is no control and tells nothing the row's line does not.
                let icon = inRow && el.role == "AXImage" && !el.isInteractive && !canvas
                if !icon, renderer.keep(el, canvas: canvas) {
                    let line = renderer.describe(el, browser: browser.contains(el.ref), canvas: canvas, outOfView: outOfView(i))
                    under = add(line, at: i, indent: indent, content: inContent || canvas || contentRoles.contains(el.role), under: under)
                    indent += 1
                    inContent = inContent || el.role == "AXWebArea"
                }
            }
            for c in tree.children[i] { walk(c, indent: indent, inContent: inContent, under: under, inRow: inRow) }
        }

        /// Adds a line and returns its place among the entries. `standsFor`: the elements a line tells besides `i`.
        @discardableResult
        private mutating func add(_ line: String, at i: Int, indent: Int, content: Bool, front: Bool = false, under: Int?,
                                  standsFor: [Int]? = nil) -> Int {
            let el = tree.elements[i]
            var rank = front || focusPath.contains(i) ? 0 : content ? 1 : 2
            if behindSheet.contains(el.ref) || (blocking != nil && blocking != window) {
                rank = 3
            } else if sheetWindows.contains(window) {
                rank = 0
            }
            // Under a short budget what lies nearest the focus is kept first: the rows around the cell being edited,
            // the newest messages above an input field, the controls beside a field.
            var distance = 0.0
            if rank == 1 || rank == 2, let focus = focusFrame, focus.window == window, let f = el.frame {
                let dx = max(0, f.minX - focus.frame.maxX, focus.frame.minX - f.maxX), dy = max(0, f.minY - focus.frame.maxY, focus.frame.minY - f.maxY)
                distance = (dx * dx + dy * dy).squareRoot()
            }
            entries.append(Entry(text: String(repeating: "  ", count: min(indent, 8)) + line, window: window, windowOrder: windowOrder,
                                 rank: rank, distance: distance, parent: under, refs: (standsFor ?? [i]).map { tree.elements[$0].ref }))
            return entries.count - 1
        }

        /// Scrolled out of its window or of a scroll area it is in.
        private func outOfView(_ i: Int) -> Bool {
            let el = tree.elements[i]
            guard let f = el.frame, !f.isEmpty else { return false }
            var visible = windows[window]?.frame
            for a in tree.ancestors(of: i) where tree.elements[a].role == "AXScrollArea" {
                guard let af = tree.elements[a].frame else { continue }
                guard let v = visible else { visible = af; continue }
                guard let clipped = v.intersection(af) else { return true }
                visible = clipped
            }
            return visible.map { f.intersection($0) == nil } ?? false
        }

        /// A table: its own line, what it holds besides rows (a header, scroll bars), then a line per row.
        private mutating func table(_ grid: Grid, at i: Int, indent: Int, under: Int?) {
            let el = tree.elements[i]
            var s = "\(el.ref) \(el.role)"
            if let label = el.label { s += " \"\(ObservationRenderer.clip(label, 80))\"" }
            s += " \(grid.rows.count) rows × \(grid.columns) columns"
            if renderer.includeFrames, let f = el.frame { s += " @\(f.compact)" }
            let flags = ObservationRenderer.state(el)
            if !flags.isEmpty { s += " [\(flags.joined(separator: ","))]" }
            if let hidden = el.hiddenRows, hidden > 0 { s += " (+\(hidden) rows out of view; scroll to reach them)" }
            let marked = grid.rows.contains { row in row.cells.contains { $0.selected || $0.focused } || row.element.map { tree.elements[$0].selected } == true }
            let line = add(s, at: i, indent: indent, content: true, front: marked, under: under)

            consumed.formUnion(grid.consumed)
            deferred.formUnion(grid.owned)
            for c in tree.children[i] { walk(c, indent: indent + 1, inContent: true, under: line) }

            var k = 0
            while k < grid.rows.count {
                // Rows showing nothing are told together.
                var end = k
                while end < grid.rows.count, blank(grid.rows[end]), end == k || grid.rows[end].index == grid.rows[end - 1].index + 1 { end += 1 }
                if end - k >= 2 {
                    add(blankRows(Array(grid.rows[k..<end])), at: i, indent: indent + 1, content: true, under: line,
                        standsFor: grid.rows[k..<end].flatMap { elements(of: $0, in: grid) })
                    k = end
                    continue
                }
                let row = grid.rows[k]
                let selected = row.element.map { tree.elements[$0].selected } == true
                var text = row.element.map { "\(tree.elements[$0].ref) AXRow \(row.index + 1)" } ?? "row \(row.index + 1)"
                if let r = row.element, let name = tree.elements[r].ownName, name != row.cells.first?.text { text += " \"\(quoted(name, 60))\"" }
                if selected { text += " [selected]" }
                let cells = self.cells(row.cells)
                if !cells.isEmpty { text += ": " + cells }
                let rowLine = add(text, at: row.element ?? row.cells.first?.position ?? i, indent: indent + 1, content: true,
                                  front: selected || row.cells.contains { $0.selected || $0.focused }, under: line, standsFor: elements(of: row, in: grid))
                entries[rowLine].row = true
                deferred.subtract(row.cells.map(\.position))
                if let element = row.element { deferred.remove(element) }
                for root in roots(of: row) { walk(root, indent: indent + 2, inContent: true, under: rowLine, inRow: true) }
                k += 1
            }
            // Whatever a row's line did not reach (a control in a cell of a row told as empty) still gets its line.
            for owned in grid.owned.sorted() where deferred.remove(owned) != nil { walk(owned, indent: indent + 1, inContent: true, under: line) }
        }

        /// The row's element, its cells, what stands for them, and the texts inside a cell that its text is read from:
        /// the row's line tells them all. The row's element comes first, where there is one.
        private func elements(of row: Grid.Row, in grid: Grid) -> [Int] {
            var out = row.element.map { [$0] } ?? []
            for cell in row.cells {
                out.append(cell.position)
                if cell.shown != cell.position { out.append(cell.shown) }
                out.append(contentsOf: tree.descendants(of: cell.position).filter { grid.consumed.contains($0) && $0 != cell.shown })
            }
            return out
        }

        /// Where a row's own elements start: its row element, and the cells that are not inside it.
        private func roots(of row: Grid.Row) -> [Int] {
            guard let element = row.element else { return row.cells.map(\.position) }
            return [element] + row.cells.map(\.position).filter { !tree.ancestors(of: $0).contains(element) }
        }

        /// A row with nothing to tell: no text, no selection, and no control in it that needs a line.
        private func blank(_ row: Grid.Row) -> Bool {
            guard row.cells.allSatisfy({ $0.isEmpty && !$0.selected && !$0.focused }) else { return false }
            if let r = row.element, tree.elements[r].selected || tree.elements[r].ownName != nil { return false }
            return !roots(of: row).contains { root in
                ([root] + tree.descendants(of: root)).contains { !consumed.contains($0) && renderer.keep(tree.elements[$0], canvas: canvases.contains($0)) }
            }
        }

        /// Whether the cell's ref is the number after the other's, so a range of refs between two cells means them all.
        private func follows(_ cell: Grid.Cell, _ before: Grid.Cell) -> Bool {
            guard let a = Int(tree.elements[before.shown].ref.dropFirst()), let b = Int(tree.elements[cell.shown].ref.dropFirst()) else { return false }
            return b == a + 1
        }

        private func quoted(_ text: String, _ limit: Int) -> String { ObservationRenderer.escaped(ObservationRenderer.clip(text, limit)) }

        private func name(_ cell: Grid.Cell) -> String {
            tree.elements[cell.shown].ref + (cell.label.map { "\"\(quoted($0, 24))\"" } ?? "")
        }

        /// A row's cells in column order: `ref="text"`, the bare ref for a cell that shows nothing, and three or more
        /// such cells in a row as a range. A text field standing for its cell is marked.
        private func cells(_ cells: [Grid.Cell]) -> String {
            var parts: [String] = []
            var k = 0
            while k < cells.count {
                var end = k
                while end < cells.count, cells[end].isEmpty, !cells[end].selected, !cells[end].focused, cells[end].field == cells[k].field,
                      end == k || follows(cells[end], cells[end - 1]) { end += 1 }
                if end - k >= 3 {
                    parts.append("\(name(cells[k]))..\(name(cells[end - 1])) empty" + (cells[k].field ? " fields" : ""))
                    k = end
                    continue
                }
                let cell = cells[k]
                var s = name(cell)
                if !cell.text.isEmpty { s += "=\"\(quoted(cell.text, 60))\"" }
                var flags = cell.field ? ["field"] : []
                if cell.focused { flags.append("focused") } else if cell.selected { flags.append("selected") }
                if !flags.isEmpty { s += "[\(flags.joined(separator: ","))]" }
                parts.append(s)
                k += 1
            }
            return parts.joined(separator: " ")
        }

        /// Several empty rows in one line: each row's first cell, from which the others follow in column order.
        private func blankRows(_ rows: [Grid.Row]) -> String {
            var s = "rows \(rows[0].index + 1)-\(rows[rows.count - 1].index + 1) empty"
            let firsts = rows.compactMap { $0.cells.first }
            guard firsts.count == rows.count else { return s }
            s += ": first cells " + firsts.prefix(60).map(name).joined(separator: " ") + (firsts.count > 60 ? " …" : "")
            let widths = Set(rows.map(\.cells.count))
            let ordered = rows.allSatisfy { row in zip(row.cells.dropFirst(), row.cells).allSatisfy { follows($0, $1) } }
            if ordered, widths.count == 1, let n = widths.first, n > 1 { s += " (\(n) cells per row, refs in column order)" }
            return s
        }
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

    /// What a native file panel lists of folders and files: its sidebar of places, its file browser and their scroll bars.
    static let panelBrowsingRoles: Set<String> = ["AXOutline", "AXBrowser", "AXTable", "AXList", "AXGrid", "AXScrollBar"]

    /// The native save and open panels of a snapshot. A full path typed into one chooses its folder and name (or its
    /// file) through the panel itself, so its places and file list, a few hundred lines that change with every folder,
    /// are left out of an observation and the window says how the panel is used instead. Returns the elements left
    /// out and that word, by the window the panel's controls are listed in.
    static func filePanels(_ tree: Tree, snapshot: Snapshot) -> (browsers: Set<Int>, hints: [String: String]) {
        var browsers = Set<Int>()
        var hints: [String: String] = [:]
        let open = SystemDialogs.openPanelWindow(in: snapshot)
        for w in snapshot.windows {
            let inside = tree.elements.indices.filter { tree.elements[$0].windowRef == w.ref }
            let saves = inside.contains { tree.elements[$0].identifier == "saveAsNameTextField" }
            guard saves || open == w.ref else { continue }
            // The panel is an element of the window (a sheet over the document) or the window itself.
            let panel = inside.first { i in
                tree.elements[i].identifier.map(SystemDialogs.savePanelIdentifiers.contains) == true && !tree.children[i].isEmpty
            }
            let scope = panel.map { tree.descendants(of: $0) } ?? inside
            let found = scope.filter { panelBrowsingRoles.contains(tree.elements[$0].role) }
            guard !found.isEmpty else { continue }
            browsers.formUnion(found)
            hints[w.ref] = saves
                ? "(a file panel: `type \"/folder/name.ext\"` enters the folder and the name through the panel, then press its default button; its places and file list are not listed)"
                : "(a file panel: `type \"/folder/file\"` opens that file and closes the panel; its places and file list are not listed)"
        }
        return (browsers, hints)
    }

    static func clip(_ s: String, _ n: Int) -> String {
        let flat = s.replacingOccurrences(of: "\n", with: " ")
        return flat.count > n ? String(flat.prefix(n)) + "…" : flat
    }
}
