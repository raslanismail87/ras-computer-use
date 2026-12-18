import Foundation

/// Renders a snapshot as compact text for planners and agents: one line per meaningful element with its children
/// directly below it, tables as grids, within a token budget (≈ 4 characters per token), stating what was omitted.
/// When the budget is short, what the work is about (the focus, sheets, tables, text, pages, drawing surfaces) is kept
/// before the controls around it, and those nearest the focus before those far from it.
public struct ObservationRenderer: Sendable {
    public var tokenBudget: Int
    public var menuTokenBudget: Int
    public var includeFrames: Bool
    /// RCU 3.0 compact format (ObsV3): short roles, frame omission on labeled controls, chrome/offscreen/combo pruning,
    /// inline palette packing, and grouped menus. Default `false` preserves legacy tests; live MCP/CLI use `.compact()`.
    public var compact: Bool

    /// The menu has its own budget so the planner always sees the app's full command vocabulary.
    public init(tokenBudget: Int = 3000, menuTokenBudget: Int = 3000, includeFrames: Bool = true, compact: Bool = false) {
        self.tokenBudget = tokenBudget
        self.menuTokenBudget = menuTokenBudget
        self.includeFrames = includeFrames
        self.compact = compact
    }

    /// RCU 3.0 compact observation renderer (~3x–5x fewer tokens than verbose mode).
    public static func compact(tokenBudget: Int = 1500, menuTokenBudget: Int = 1200, includeFrames: Bool = true) -> ObservationRenderer {
        ObservationRenderer(tokenBudget: tokenBudget, menuTokenBudget: menuTokenBudget, includeFrames: includeFrames, compact: true)
    }

    /// Whether the menu's enabled states are current (the app is frontmost) or possibly stale (a background app keeps the
    /// states its menus had when it was last active).
    public enum MenuState: Sendable { case current, stale }

    /// Compact section projection for `look(need:)`: callers can request only the slices they need instead of paying
    /// tokens (or full AX walks) for irrelevant sections.
    public struct Projection: OptionSet, Sendable, Hashable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        public static let controls = Projection(rawValue: 1 << 0)
        public static let text     = Projection(rawValue: 1 << 1)
        public static let windows  = Projection(rawValue: 1 << 2)
        public static let menu     = Projection(rawValue: 1 << 3)
        public static let all: Projection = [.controls, .text, .windows, .menu]
    }

    /// Parses a comma- or whitespace-separated `need` specification (`controls`, `text`, `windows`, `menu`, `all`).
    /// Returns `nil` for empty strings or unrecognized tokens.
    public static func parseNeed(_ raw: String) -> Projection? {
        let tokens = raw.split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }
        var out: Projection = []
        for token in tokens {
            switch token {
            case "controls", "control": out.insert(.controls)
            case "text": out.insert(.text)
            case "windows", "window": out.insert(.windows)
            case "menu", "menus": out.insert(.menu)
            case "all": out.formUnion(.all)
            default: return nil
            }
        }
        return out
    }

    /// Said of a window that is listed without its elements (another document of the app).
    static let unreadNote = "(another window: its elements are not listed until it is in front, or all windows are looked at)"
    /// The lines an observation lists for one window, in reading order and without a budget or sibling folding.
    func lines(of window: WindowInfo, in snapshot: Snapshot) -> [Line] {
        var pass = Pass(renderer: self, snapshot: snapshot, blocking: Resolver.blockingDialog(snapshot), foldSiblings: false)
        pass.window(window, order: 0)
        return pass.entries.map { Line(text: $0.text, refs: $0.refs, parent: $0.parent, row: $0.row) }
    }

    /// An observation as text, with the refs it shows its reader: every window's, and those of the elements its
    /// lines stand for (a line the budget dropped shows none).
    public struct Rendered: Sendable {
        public var text: String
        public var refs: Set<String>
        public var visualMarks: [VisualMark]
        public var hasFoldedContainers: Bool

        public init(text: String, refs: Set<String>, visualMarks: [VisualMark] = [], hasFoldedContainers: Bool = false) {
            self.text = text
            self.refs = refs
            self.visualMarks = visualMarks
            self.hasFoldedContainers = hasFoldedContainers
        }
    }

    public func render(_ snapshot: Snapshot, menu: [MenuCommand] = [], ocr: [TextBox] = [], language: String? = nil,
                       menuState: MenuState = .current, visual: VisualScene? = nil, canvas: CanvasScene? = nil,
                       under: String? = nil, procedures: [String] = [],
                       canvasFrame: CanvasFrame? = nil, topology: CanvasTopologyResult? = nil,
                       atlasHint: String? = nil, need: Projection? = nil) -> String {
        rendered(snapshot, menu: menu, ocr: ocr, language: language, menuState: menuState, visual: visual, canvas: canvas,
                 under: under, procedures: procedures, canvasFrame: canvasFrame, topology: topology, atlasHint: atlasHint,
                 need: need).text
    }

    public func rendered(_ snapshot: Snapshot, menu: [MenuCommand] = [], ocr: [TextBox] = [], language: String? = nil,
                         menuState: MenuState = .current, visual: VisualScene? = nil, canvas: CanvasScene? = nil,
                         under: String? = nil, procedures: [String] = [],
                         canvasFrame: CanvasFrame? = nil, topology: CanvasTopologyResult? = nil,
                         atlasHint: String? = nil, need: Projection? = nil) -> Rendered {
        let projection = need ?? .all
        let wantElements = projection.contains(.controls) || projection.contains(.text)
        let wantWindows = projection.contains(.windows) || wantElements
        let wantMenu = projection.contains(.menu)
        let filterElements = wantElements && need != nil && !(projection.contains(.controls) && projection.contains(.text))

        var lines: [String] = []
        let appLine = "app: \(snapshot.app.name)" + (!compact ? (snapshot.app.bundleId.map { " (\($0))" } ?? "") : "")
            + (snapshot.app.toolkit.map { " toolkit: \($0)" } ?? "") + (language.map { " language: \($0)" } ?? "")
            + (Self.showsWebPage(snapshot) ? " content: web page" : "")
        lines.append(appLine)

        let budgetChars = tokenBudget * 4
        var used = appLine.count
        var omitted = 0
        var omittedByWindow: [String: Int] = [:]

        if let underRef = under?.trimmingCharacters(in: .whitespacesAndNewlines), !underRef.isEmpty {
            return renderSubtree(snapshot, under: underRef, appLine: appLine, budgetChars: budgetChars,
                                 visual: visual, canvas: canvas, canvasFrame: canvasFrame, topology: topology,
                                 procedures: procedures, atlasHint: atlasHint)
        }

        var shown = wantWindows ? Set(snapshot.windows.map(\.ref)) : Set<String>()
        // A walk cut at its limits still lists every window: an empty list in a snapshot that is not whole was not answered.
        if wantWindows, snapshot.windows.isEmpty {
            lines.append(snapshot.unanswered || snapshot.truncated ? "windows: not read (the app did not answer in time; look again)"
                         : "windows: none (the app is running and has no open window)")
        }

        let blocking = Resolver.blockingDialog(snapshot)
        let drawn = Set(Self.drawnWindows(snapshot))
        var pass = Pass(renderer: self, snapshot: snapshot, blocking: blocking, foldSiblings: true)
        var headers: [String] = []
        if wantWindows {
            for (order, window) in snapshot.windows.enumerated() {
                let header = windowHeader(window, snapshot: snapshot, blocking: blocking, drawn: drawn, panelHints: pass.panelHints)
                headers.append(header)
                used += header.count
                if wantElements {
                    pass.window(window, order: window.isFocused ? 0 : order + 1)
                }
            }
        }

        let entries: [Entry]
        if filterElements {
            let byRef = Dictionary(snapshot.elements.map { ($0.ref, $0) }, uniquingKeysWith: { a, _ in a })
            let raw = pass.entries
            var keptMap = [Int?](repeating: nil, count: raw.count)
            var filtered: [Entry] = []
            filtered.reserveCapacity(raw.count)
            for (i, var entry) in raw.enumerated() {
                let matches: Bool
                if entry.refs.isEmpty {
                    matches = projection.contains(.controls) && entry.paletteItem != nil
                } else {
                    matches = entry.refs.contains { ref in
                        guard let el = byRef[ref] else { return false }
                        return Self.matchesProjection(el, projection: projection)
                    }
                }
                guard matches else { continue }
                var ancestor = entry.parent
                while let a = ancestor, keptMap[a] == nil {
                    ancestor = raw[a].parent
                }
                entry.parent = ancestor.flatMap { keptMap[$0] }
                keptMap[i] = filtered.count
                filtered.append(entry)
            }
            entries = filtered
        } else {
            entries = pass.entries
        }
        let chosen = selectEntries(entries, used: &used, budgetChars: budgetChars)

        // Count budget-dropped entries under each chosen parent so we can emit inline `[+N collapsed in eX]` hints.
        var collapsedUnder: [Int: Int] = [:]
        var lastChosenDescendant: [Int: Int] = [:]
        for i in entries.indices {
            if chosen[i] {
                lastChosenDescendant[i] = i
                var above = entries[i].parent
                while let a = above {
                    if chosen[a] { lastChosenDescendant[a] = i }
                    above = entries[a].parent
                }
            } else {
                var above = entries[i].parent
                while let a = above {
                    if chosen[a] { collapsedUnder[a, default: 0] += 1; break }
                    above = entries[a].parent
                }
            }
        }
        var closeAt: [Int: [Int]] = [:]
        for (parentIdx, lastIdx) in lastChosenDescendant where (collapsedUnder[parentIdx] ?? 0) >= 2 {
            closeAt[lastIdx, default: []].append(parentIdx)
        }

        let indentUnit = compact ? " " : "  "
        let maxIndent = compact ? 4 : 8
        if wantWindows {
            for (window, header) in zip(snapshot.windows, headers) {
                lines.append(header)
                var collapseNotes = 0
                for i in entries.indices where entries[i].window == window.ref {
                    if chosen[i] {
                        lines.append(entries[i].text)
                        shown.formUnion(entries[i].refs)
                        if let closedParents = closeAt[i] {
                            for p in closedParents.sorted(by: >) where collapseNotes < Self.maxCollapseNotes {
                                guard let parentRef = entries[p].refs.first, let count = collapsedUnder[p], count >= 2 else { continue }
                                let pad = String(repeating: indentUnit, count: min(entries[p].indent + 1, maxIndent))
                                lines.append("\(pad)[+\(count) collapsed in \(parentRef)]")
                                collapseNotes += 1
                            }
                        }
                    } else {
                        omitted += 1
                        omittedByWindow[window.ref, default: 0] += 1
                    }
                }
                if wantElements, compact, let off = pass.offscreenByWindow[window.ref], off > 0 {
                    lines.append(" [+\(off) offscreen; use find/scroll_to]")
                }
            }
        }

        let visualMarks: [VisualMark]
        if wantElements {
            visualMarks = appendVisualScene(visual, ocr: ocr, snapshot: snapshot, lines: &lines, shown: &shown,
                                            used: &used, budgetChars: budgetChars, omitted: &omitted)
            if canvasFrame != nil || topology != nil {
                appendCanvasFrame(canvasFrame, topology: topology, snapshot: snapshot, lines: &lines, shown: &shown,
                                  used: &used, budgetChars: budgetChars, omitted: &omitted)
            } else {
                appendCanvasScene(canvas, snapshot: snapshot, lines: &lines, used: &used, budgetChars: budgetChars, omitted: &omitted)
            }
        } else {
            visualMarks = []
        }
        if wantMenu {
            appendMenu(menu, menuState: menuState, lines: &lines, omitted: &omitted)
        }
        if wantElements {
            appendProcedures(procedures, lines: &lines)
            appendAtlasHint(atlasHint, lines: &lines)
        }

        let reportTruncated = wantElements ? snapshot.truncated : snapshot.unanswered
        if omitted > 0 || reportTruncated {
            let per = omittedByWindow.map { "\($0.key): \($0.value)" }.sorted().joined(separator: ", ")
            let cut = snapshot.unanswered ? "; tree truncated: the app did not answer in time, so what is missing may still be there"
                : snapshot.truncated ? "; tree truncated" : ""
            lines.append("(omitted \(omitted) lines to fit the budget\(per.isEmpty ? "" : "; " + per)\(cut))")
        }
        return Rendered(text: lines.joined(separator: "\n"), refs: shown, visualMarks: visualMarks, hasFoldedContainers: wantElements && pass.hasFoldedContainers)
    }

    private static let textProjectionRoles: Set<String> = ["AXStaticText", "AXHeading", "AXTextArea", "AXCell"]

    static func matchesProjection(_ el: UIElement, projection: Projection) -> Bool {
        if projection.contains(.text) {
            if textProjectionRoles.contains(el.role) { return true }
            if el.role == "AXTextField", !(el.value ?? "").isEmpty { return true }
        }
        if projection.contains(.controls) {
            if el.isInteractive && el.role != "AXStaticText" && el.role != "AXHeading" { return true }
        }
        return false
    }

    func windowHeader(_ window: WindowInfo, snapshot: Snapshot, blocking: String?, drawn: Set<String>,
                              panelHints: [String: String]) -> String {
        var flags: [String] = []
        if window.isFocused { flags.append("focused") }
        if window.ref == blocking {
            flags.append(compact ? "blocking" : "blocking (the window behind it takes no input until it closes)")
        }
        if let sheet = snapshot.elements.last(where: { $0.role == "AXSheet" && $0.windowRef == window.ref }) {
            let sheetLabel = sheet.label.map { " \"\($0)\"" } ?? ""
            flags.append(compact ? "sheet \(sheet.ref)\(sheetLabel)"
                         : "with sheet \(sheet.ref)\(sheetLabel) in front (listed first; the rest of the window takes no input until it closes)")
        }
        if window.isMain { flags.append("main") }
        if let sub = window.subrole, sub != "AXStandardWindow" { flags.append(sub.replacingOccurrences(of: "AX", with: "").lowercased()) }
        switch window.placement {
        case .otherSpace? where !window.walked:
            flags.append(compact ? "(other Space; use activate)" : "(on another Space, where accessibility reaches nothing: its controls cannot be read or used until the app is brought to the front with activate)")
        case .otherSpace?:
            flags.append(compact ? "(other Space; use activate)" : "(on another Space: its controls take input only once the app is brought to the front with activate)")
        case .unlisted?:
            flags.append(compact ? "(unlisted to AX)" : "(shown on screen, but the app lists no windows to accessibility: its controls cannot be read)")
        case .hidden?:
            flags.append(compact ? "(hidden; use activate)" : "(not shown: hidden while its app is in the background, or minimized; it takes no input until the app is brought to the front with activate)")
        case nil:
            if !window.walked { flags.append(compact ? "(unwalked; all_windows:true)" : Self.unreadNote) }
        }
        if let hint = panelHints[window.ref] { flags.append(hint) }
        if drawn.contains(window.ref) {
            flags.append(compact ? "[canvas: drawn by the app]" : "[canvas: drawn by the app; nothing in it is exposed to accessibility, so a picture shows it]")
        }
        return "window \(window.ref) \"\(window.title)\"" + (flags.isEmpty ? "" : " " + flags.joined(separator: " "))
            + (includeFrames ? (window.frame.map { " @\($0.compact)" } ?? "") : "")
    }

    func keep(_ el: UIElement, canvas: Bool = false) -> Bool {
        if canvas { return true }
        if let sub = el.subrole, Self.scrollBarParts.contains(sub) { return false }
        if compact {
            if el.role == "AXScrollBar" { return false }
            if el.role == "AXStaticText" {
                let text = (el.label ?? el.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty { return false }
            }
            if el.role == "AXImage" && !el.isInteractive && el.label == nil {
                if let f = el.frame, f.width < 48 || f.height < 48 { return false }
            }
        }
        if el.isInteractive { return true }
        if el.label != nil && el.role == "AXStaticText" { return true }
        if let v = el.value, !v.isEmpty, el.role == "AXStaticText" || el.role == "AXTextArea" { return true }
        // A live scroll bar tells how far its area is scrolled, and setting its value scrolls there.
        if el.role == "AXScrollBar" { return el.enabled && !(el.value ?? "").isEmpty }
        if Self.decorative.contains(el.role) { return el.label != nil && el.childCount > 0 }
        return el.label != nil || el.role == "AXImage" || el.role == "AXWebArea"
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
    static func filePanels(_ tree: Tree, snapshot: Snapshot, compact: Bool = false) -> (browsers: Set<Int>, hints: [String: String]) {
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
            if compact {
                hints[w.ref] = saves
                    ? "(file panel: `type \"/abs/path.ext\"` then press default button)"
                    : "(file panel: `type \"/abs/path\"` opens and closes)"
            } else {
                hints[w.ref] = saves
                    ? "(a file panel: `type \"/folder/name.ext\"` enters the folder and the name through the panel, then press its default button; its places and file list are not listed)"
                    : "(a file panel: `type \"/folder/file\"` opens that file and closes the panel; its places and file list are not listed)"
            }
        }
        return (browsers, hints)
    }

}
