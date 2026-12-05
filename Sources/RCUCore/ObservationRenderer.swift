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

    private static let toggleRoles: Set<String> = ["AXCheckBox", "AXRadioButton", "AXSwitch", "AXDisclosureTriangle"]
    private static let compactIntrinsicPressRoles: Set<String> = [
        "AXButton", "AXLink", "AXMenuItem", "AXCheckBox", "AXRadioButton", "AXTab",
        "AXComboBox", "AXMenuButton", "AXPopUpButton", "AXDisclosureTriangle",
    ]
    private static let paletteEligibleRoles: Set<String> = ["AXCheckBox", "AXButton", "AXRadioButton"]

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
    /// Roles whose default action is inherently press: omitting `[press]` is lossless.
    private static let intrinsicPressRoles: Set<String> = [
        "AXButton", "AXLink", "AXMenuItem", "AXCheckBox", "AXRadioButton", "AXTab",
    ]
    /// Minimum contiguous run of homogeneous leaf siblings under a container before folding.
    private static let foldRunThreshold = 8
    /// Maximum inline `[+N collapsed in eX]` summaries per window.
    private static let maxCollapseNotes = 8

    /// One line of an observation: its text, the elements it stands for (a row's line stands for the row and its
    /// cells) and the line it is listed under.
    struct Line {
        var text: String
        var refs: [String]
        var parent: Int?
        /// A table's row, told with its cells.
        var row = false
    }

    /// The parts of a scroll bar: the bar itself tells where it stands and takes a value.
    static let scrollBarParts: Set<String> = ["AXIncrementArrow", "AXDecrementArrow", "AXIncrementPage", "AXDecrementPage"]

    /// The lines an observation lists for one window, in reading order and without a budget or sibling folding.
    func lines(of window: WindowInfo, in snapshot: Snapshot) -> [Line] {
        var pass = Pass(renderer: self, snapshot: snapshot, blocking: Resolver.blockingDialog(snapshot), foldSiblings: false)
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
                       atlasHint: String? = nil) -> String {
        rendered(snapshot, menu: menu, ocr: ocr, language: language, menuState: menuState, visual: visual, canvas: canvas,
                 under: under, procedures: procedures, canvasFrame: canvasFrame, topology: topology, atlasHint: atlasHint).text
    }

    public func rendered(_ snapshot: Snapshot, menu: [MenuCommand] = [], ocr: [TextBox] = [], language: String? = nil,
                         menuState: MenuState = .current, visual: VisualScene? = nil, canvas: CanvasScene? = nil,
                         under: String? = nil, procedures: [String] = [],
                         canvasFrame: CanvasFrame? = nil, topology: CanvasTopologyResult? = nil,
                         atlasHint: String? = nil) -> Rendered {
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

        var shown = Set(snapshot.windows.map(\.ref))
        // A walk cut at its limits still lists every window: an empty list in a snapshot that is not whole was not answered.
        if snapshot.windows.isEmpty {
            lines.append(snapshot.unanswered || snapshot.truncated ? "windows: not read (the app did not answer in time; look again)"
                         : "windows: none (the app is running and has no open window)")
        }

        let blocking = Resolver.blockingDialog(snapshot)
        let drawn = Set(Self.drawnWindows(snapshot))
        var pass = Pass(renderer: self, snapshot: snapshot, blocking: blocking, foldSiblings: true)
        var headers: [String] = []
        for (order, window) in snapshot.windows.enumerated() {
            let header = windowHeader(window, snapshot: snapshot, blocking: blocking, drawn: drawn, panelHints: pass.panelHints)
            headers.append(header)
            used += header.count
            pass.window(window, order: window.isFocused ? 0 : order + 1)
        }

        // 4-tier salience selection: T0 (focus, sheets, canvases) -> T2 content (preserving T1 landmark reserve)
        // -> T1 spatially stratified interactive landmarks across quadrants -> overflow T2/T3.
        let entries = pass.entries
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
            if compact, let off = pass.offscreenByWindow[window.ref], off > 0 {
                lines.append(" [+\(off) offscreen; use find/scroll_to]")
            }
        }

        let visualMarks = appendVisualScene(visual, ocr: ocr, snapshot: snapshot, lines: &lines, shown: &shown,
                                            used: &used, budgetChars: budgetChars, omitted: &omitted)
        if canvasFrame != nil || topology != nil {
            appendCanvasFrame(canvasFrame, topology: topology, snapshot: snapshot, lines: &lines, shown: &shown,
                              used: &used, budgetChars: budgetChars, omitted: &omitted)
        } else {
            appendCanvasScene(canvas, snapshot: snapshot, lines: &lines, used: &used, budgetChars: budgetChars, omitted: &omitted)
        }
        appendMenu(menu, menuState: menuState, lines: &lines, omitted: &omitted)
        appendProcedures(procedures, lines: &lines)
        appendAtlasHint(atlasHint, lines: &lines)

        if omitted > 0 || snapshot.truncated {
            let per = omittedByWindow.map { "\($0.key): \($0.value)" }.sorted().joined(separator: ", ")
            let cut = snapshot.unanswered ? "; tree truncated: the app did not answer in time, so what is missing may still be there"
                : snapshot.truncated ? "; tree truncated" : ""
            lines.append("(omitted \(omitted) lines to fit the budget\(per.isEmpty ? "" : "; " + per)\(cut))")
        }
        return Rendered(text: lines.joined(separator: "\n"), refs: shown, visualMarks: visualMarks, hasFoldedContainers: pass.hasFoldedContainers)
    }

    private func windowHeader(_ window: WindowInfo, snapshot: Snapshot, blocking: String?, drawn: Set<String>,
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

    private func selectEntries(_ entries: [Entry], used: inout Int, budgetChars: Int) -> [Bool] {
        var chosen = [Bool](repeating: false, count: entries.count)
        func take(_ candidates: [Int], limit: Int) {
            for i in candidates where !chosen[i] {
                var chain = [i]
                var above = entries[i].parent
                while let a = above, !chosen[a] {
                    chain.append(a)
                    above = entries[a].parent
                }
                let cost = chain.reduce(0) { $0 + entries[$1].text.count + 1 }
                guard used + cost - 1 <= limit else { continue }
                for line in chain { chosen[line] = true }
                used += cost
            }
        }
        func bySalience(_ a: Int, _ b: Int) -> Bool {
            (entries[a].windowOrder, entries[a].distance, a) < (entries[b].windowOrder, entries[b].distance, b)
        }

        let t0 = entries.indices.filter { entries[$0].rank == 0 }.sorted(by: bySalience)
        let t2 = entries.indices.filter { entries[$0].rank == 2 }.sorted(by: bySalience)
        let t3Front = entries.indices.filter { entries[$0].rank == 3 && !entries[$0].behind }.sorted(by: bySalience)
        let t3Behind = entries.indices.filter { entries[$0].rank == 3 && entries[$0].behind }.sorted(by: bySalience)

        // Spatially stratify T1 interactive landmarks round-robin across window quadrants so all corners stay visible.
        var byQuad: [[Int]] = Array(repeating: [], count: 4)
        for i in entries.indices where entries[i].rank == 1 {
            byQuad[entries[i].quadrant & 3].append(i)
        }
        for q in 0..<4 { byQuad[q].sort(by: bySalience) }
        var t1: [Int] = []
        let maxBucket = byQuad.map(\.count).max() ?? 0
        for round in 0..<maxBucket {
            let slice = (0..<4).compactMap { round < byQuad[$0].count ? byQuad[$0][round] : nil }.sorted(by: bySalience)
            t1.append(contentsOf: slice)
        }

        let t1Cost = t1.reduce(0) { $0 + entries[$1].text.count + 1 }
        let reserve = min(t1Cost, Int(Double(budgetChars) * Self.chromeShare))
        take(t0, limit: budgetChars)
        take(t2, limit: max(used, budgetChars - reserve))
        take(t1, limit: budgetChars)
        take(t2, limit: budgetChars)
        take(t3Front, limit: budgetChars)
        take(t3Behind, limit: budgetChars)
        return chosen
    }

    private func renderSubtree(_ snapshot: Snapshot, under targetRef: String, appLine: String, budgetChars: Int,
                               visual: VisualScene?, canvas: CanvasScene? = nil,
                               canvasFrame: CanvasFrame? = nil, topology: CanvasTopologyResult? = nil,
                               procedures: [String], atlasHint: String? = nil) -> Rendered {
        let blocking = Resolver.blockingDialog(snapshot)
        var pass = Pass(renderer: self, snapshot: snapshot, blocking: blocking, foldSiblings: true, expandParentRef: targetRef)
        guard let targetIdx = pass.tree.position[targetRef] else {
            return Rendered(text: "\(appLine)\n(element \(targetRef) not found in snapshot)", refs: [])
        }
        var lines = [appLine]
        var used = appLine.count
        var shown = Set<String>()
        var omitted = 0
        let winRef = pass.tree.elements[targetIdx].windowRef
        if let winRef, let win = snapshot.windows.first(where: { $0.ref == winRef }) {
            let header = windowHeader(win, snapshot: snapshot, blocking: blocking, drawn: Set(Self.drawnWindows(snapshot)), panelHints: pass.panelHints)
            lines.append(header)
            used += header.count + 1
            shown.insert(win.ref)
            pass.subtree(at: targetIdx, in: win)
        } else {
            pass.subtree(at: targetIdx, in: nil)
        }
        let entries = pass.entries
        let chosen = selectEntries(entries, used: &used, budgetChars: budgetChars)
        for i in entries.indices {
            if chosen[i] {
                lines.append(entries[i].text)
                shown.formUnion(entries[i].refs)
            } else {
                omitted += 1
            }
        }
        let marks = appendVisualScene(visual, ocr: [], snapshot: snapshot, lines: &lines, shown: &shown,
                                      used: &used, budgetChars: budgetChars, omitted: &omitted)
        if canvasFrame != nil || topology != nil {
            appendCanvasFrame(canvasFrame, topology: topology, snapshot: snapshot, lines: &lines, shown: &shown,
                              used: &used, budgetChars: budgetChars, omitted: &omitted)
        } else {
            appendCanvasScene(canvas, snapshot: snapshot, lines: &lines, used: &used, budgetChars: budgetChars, omitted: &omitted)
        }
        appendProcedures(procedures, lines: &lines)
        appendAtlasHint(atlasHint, lines: &lines)
        if omitted > 0 { lines.append("(omitted \(omitted) lines to fit the budget)") }
        return Rendered(text: lines.joined(separator: "\n"), refs: shown, visualMarks: marks, hasFoldedContainers: pass.hasFoldedContainers)
    }

    private func appendVisualScene(_ visual: VisualScene?, ocr: [TextBox], snapshot: Snapshot, lines: inout [String],
                                   shown: inout Set<String>, used: inout Int, budgetChars: Int, omitted: inout Int) -> [VisualMark] {
        var emittedMarks: [VisualMark] = []
        let targetWindow = visual?.windowId.flatMap { id in snapshot.windows.first { $0.windowId == id } }
            ?? snapshot.windows.first(where: \.isFocused) ?? snapshot.windows.first
        let wRef = targetWindow?.ref ?? "w1"
        if let visual, !visual.marks.isEmpty {
            lines.append("visual marks (\(wRef)):")
            used += 20
            for mark in visual.marks {
                let cx = max(0, min(1, mark.normalizedRect.x + mark.normalizedRect.width / 2))
                let cy = max(0, min(1, mark.normalizedRect.y + mark.normalizedRect.height / 2))
                var line = "  \(mark.ref) @(\(String(format: "%.2f", cx)),\(String(format: "%.2f", cy)))"
                if let text = mark.ocrText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    line += " \"\(Self.clip(text, 60))\""
                }
                if let panel = mark.enclosingPanelText?.trimmingCharacters(in: .whitespacesAndNewlines), !panel.isEmpty {
                    line += " [in \"\(Self.clip(panel, 40))\"]"
                }
                if used + line.count > budgetChars { omitted += 1; continue }
                lines.append(line)
                used += line.count + 1
                shown.insert(mark.ref)
                emittedMarks.append(mark)
            }
        }
        let ocrBoxes = !(visual?.textBoxes.isEmpty ?? true) ? visual!.textBoxes : ocr
        if !ocrBoxes.isEmpty {
            lines.append("visible text (OCR):")
            let wf = visual?.windowFrame ?? targetWindow?.frame
            for box in ocrBoxes.prefix(80) {
                let line: String
                if visual != nil, let wf, wf.width > 0, wf.height > 0 {
                    let nx = max(0, min(1, (box.frame.center.x - wf.minX) / wf.width))
                    let ny = max(0, min(1, (box.frame.center.y - wf.minY) / wf.height))
                    let pad = compact ? " " : "  "
                    if compact {
                        line = "\(pad)text\"\(Self.clip(box.text, 60))\" \(wRef)@(\(String(format: "%.2f", nx)),\(String(format: "%.2f", ny)))"
                    } else {
                        line = "\(pad)text\"\(Self.clip(box.text, 80))\" \(wRef)@(\(String(format: "%.2f", nx)),\(String(format: "%.2f", ny))) @\(box.frame.compact)"
                    }
                } else {
                    line = "\(compact ? " " : "  ")text\"\(box.text)\" @\(box.frame.compact)"
                }
                if used + line.count > budgetChars { omitted += 1; continue }
                lines.append(line)
                used += line.count + 1
            }
        }
        return emittedMarks
    }

    private func appendCanvasFrame(_ frame: CanvasFrame?, topology: CanvasTopologyResult?, snapshot: Snapshot,
                                   lines: inout [String], shown: inout Set<String>,
                                   used: inout Int, budgetChars: Int, omitted: inout Int) {
        func rectStr(_ r: ScreenRect) -> String {
            String(format: "(%.2f,%.2f,%.2f,%.2f)", r.x, r.y, r.width, r.height)
        }
        func ptStr(_ p: ScreenPoint) -> String {
            String(format: "@(%.2f,%.2f)", p.x, p.y)
        }
        if let frame {
            let targetWindow = snapshot.windows.first { $0.windowId == frame.windowId }
                ?? snapshot.windows.first(where: \.isFocused) ?? snapshot.windows.first
            let wRef = targetWindow?.ref ?? "w1"
            let borderNote = frame.borderVisible ? "" : " [no paper border visible]"
            let header = "canvas (\(wRef)): \(frame.kind.rawValue) \(frame.unitsWidth)x\(frame.unitsHeight) rect=\(rectStr(frame.normalizedRect))\(borderNote)"
            lines.append(header)
            used += header.count + 1
            shown.insert("canvas")
        }
        let regions = !(topology?.regions.isEmpty ?? true) ? topology!.regions : (frame?.regions ?? [])
        if !regions.isEmpty {
            let regHeader = " regions:"
            if used + regHeader.count <= budgetChars {
                lines.append(regHeader)
                used += regHeader.count + 1
                for region in regions.prefix(24) {
                    let pct = Int((region.areaFraction * 100).rounded())
                    var line = "  \(region.id) seed=canvas\(ptStr(region.interiorSeed)) box=\(rectStr(region.normalizedRect)) area=\(pct)%"
                    if region.clearancePx > 0 { line += " clr=\(Int(region.clearancePx.rounded()))px" }
                    if !region.avgRGB.isEmpty { line += " \(region.avgRGB)" }
                    if used + line.count > budgetChars { omitted += 1; continue }
                    lines.append(line)
                    used += line.count + 1
                    shown.insert(region.id)
                }
            } else {
                omitted += regions.count
            }
        }
        if let gaps = topology?.gaps, !gaps.isEmpty {
            let gapHeader = " gaps:"
            if used + gapHeader.count <= budgetChars {
                lines.append(gapHeader)
                used += gapHeader.count + 1
                for gap in gaps.prefix(16) {
                    var line = "  \(gap.id) canvas\(ptStr(gap.point)) w=\(Int(gap.widthPx.rounded()))px"
                    if let leaks = gap.leaksTo, !leaks.isEmpty { line += " leaks=\(leaks)" }
                    if !gap.repair.isEmpty { line += " repair=\"\(gap.repair)\"" }
                    if used + line.count > budgetChars { omitted += 1; continue }
                    lines.append(line)
                    used += line.count + 1
                }
            } else {
                omitted += gaps.count
            }
        }
        if let topo = topology, let enclosed = topo.previewEnclosed {
            var parts = ["preview_fill: enclosed=\(enclosed)"]
            if let seed = topo.previewSeed { parts.append("seed=canvas\(ptStr(seed))") }
            if let area = topo.previewAreaFraction { parts.append("area=\(Int((area * 100).rounded()))%") }
            if let leaks = topo.previewLeaksTo, !leaks.isEmpty { parts.append("leaks=\(leaks)") }
            if !topo.previewGapIds.isEmpty { parts.append("gaps=[\(topo.previewGapIds.joined(separator: ","))]") }
            let line = " " + parts.joined(separator: " ")
            if used + line.count <= budgetChars {
                lines.append(line)
                used += line.count + 1
            } else {
                omitted += 1
            }
        }
    }

    private func appendCanvasScene(_ canvas: CanvasScene?, snapshot: Snapshot, lines: inout [String],
                                   used: inout Int, budgetChars: Int, omitted: inout Int) {
        guard let canvas else { return }
        let targetWindow = canvas.windowId.flatMap { id in snapshot.windows.first { $0.windowId == id } }
            ?? snapshot.windows.first(where: \.isFocused) ?? snapshot.windows.first
        let wRef = targetWindow?.ref ?? "w1"
        func rectStr(_ r: ScreenRect) -> String {
            String(format: "(%.2f,%.2f,%.2f,%.2f)", r.x, r.y, r.width, r.height)
        }
        func ptStr(_ p: ScreenPoint) -> String {
            String(format: "@(%.2f,%.2f)", p.x, p.y)
        }
        var header = "canvas (\(wRef)): viewport \(rectStr(canvas.viewport)) bg=\(canvas.backgroundRGB)"
        if let ink = canvas.inkBounds { header += " ink=\(rectStr(ink))" }
        lines.append(header)
        used += header.count + 1
        if !canvas.openSpaces.isEmpty {
            let openLine = " open: " + canvas.openSpaces.prefix(3).map(rectStr).joined(separator: " ")
            if used + openLine.count <= budgetChars {
                lines.append(openLine)
                used += openLine.count + 1
            } else {
                omitted += 1
            }
        }
        if !canvas.regions.isEmpty {
            let regHeader = " regions:"
            if used + regHeader.count <= budgetChars {
                lines.append(regHeader)
                used += regHeader.count + 1
                for region in canvas.regions.prefix(24) {
                    let pct = Int((region.areaFraction * 100).rounded())
                    var line = "  \(region.id) seed=\(wRef)\(ptStr(region.interiorSeed)) box=\(rectStr(region.bounds)) area=\(pct)% \(region.avgRGB)"
                    if !region.vertices.isEmpty && region.vertices.count <= 8 {
                        let poly = region.vertices.map { String(format: "%.2f,%.2f", $0.x, $0.y) }.joined(separator: " ")
                        if line.count + poly.count + 8 <= 130 { line += " poly=[\(poly)]" }
                    }
                    if used + line.count > budgetChars { omitted += 1; continue }
                    lines.append(line)
                    used += line.count + 1
                }
            } else {
                omitted += canvas.regions.count
            }
        }
    }

    private static func compactShortcut(_ raw: String) -> String {
        raw.replacingOccurrences(of: "cmd+", with: "⌘")
            .replacingOccurrences(of: "shift+", with: "⇧")
            .replacingOccurrences(of: "option+", with: "⌥")
            .replacingOccurrences(of: "ctrl+", with: "⌃")
    }

    private func appendMenu(_ menu: [MenuCommand], menuState: MenuState, lines: inout [String], omitted: inout Int) {
        guard !menu.isEmpty else { return }
        if compact {
            let staleMenu = menuState == .stale || menu.contains(where: \.stale)
            lines.append(staleMenu ? "menu (bg; states may be stale):" : "menu:")
            var groupOrder: [String] = []
            var grouped: [String: [String]] = [:]
            var disabledOmitted = 0
            for cmd in menu {
                let isStaleItem = menuState == .stale || cmd.stale
                if !cmd.enabled && !isStaleItem {
                    disabledOmitted += 1
                    continue
                }
                let parent = cmd.path.count > 1 ? cmd.path.dropLast().joined(separator: " › ") : ""
                let leaf = cmd.path.last ?? cmd.displayPath
                var entry = leaf
                if let sc = cmd.shortcut, !sc.isEmpty { entry += " (\(Self.compactShortcut(sc)))" }
                if cmd.checked { entry += " ✓" }
                if !cmd.enabled { entry += "✗" }
                if grouped[parent] == nil { groupOrder.append(parent) }
                grouped[parent, default: []].append(entry)
            }
            var menuUsed = 0
            let budget = menuTokenBudget * 4
            for parent in groupOrder {
                guard let items = grouped[parent], !items.isEmpty else { continue }
                let line: String
                if parent.contains(" › ") && items.count > 8 {
                    line = " \(parent): (+\(items.count) items; use find)"
                } else if parent.isEmpty {
                    line = " " + items.joined(separator: " | ")
                } else {
                    line = " \(parent): " + items.joined(separator: " | ")
                }
                if menuUsed + line.count > budget { omitted += items.count; continue }
                lines.append(line)
                menuUsed += line.count + 1
            }
            if disabledOmitted > 0 {
                lines.append(" (+\(disabledOmitted) disabled omitted)")
            }
            return
        }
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

    private func appendProcedures(_ procedures: [String], lines: inout [String]) {
        guard !procedures.isEmpty else { return }
        lines.append("skills (replay via call \"<template>\"):")
        for template in procedures.prefix(5) {
            lines.append("  - \(template)")
        }
    }

    private func appendAtlasHint(_ atlasHint: String?, lines: inout [String]) {
        guard let trimmed = atlasHint?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return }
        lines.append(trimmed)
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

    private static func cleanLabel(_ s: String) -> String {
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

    private struct PaletteItem {
        var role: String
        var ref: String
        var label: String
        var on: Bool
    }

    private struct Entry {
        var text: String
        var indent: Int
        var window: String
        var windowOrder: Int
        /// 0: focus, sheets, canvases, selected rows. 1: spatially stratified interactive landmarks.
        /// 2: content (tables, text, web pages). 3: non-interactive chrome & elements behind a sheet or dialog.
        var rank: Int
        /// Window quadrant (0..3) used to stratify T1 interactive landmarks.
        var quadrant: Int
        /// True when the element lies behind a sheet or a blocking dialog.
        var behind: Bool
        /// How far the element is from the focused one.
        var distance: Double
        /// The line this one is listed under.
        var parent: Int?
        /// The elements the line stands for (empty for folded-run summaries).
        var refs: [String] = []
        var row = false
        /// Eligible leaf control for compact inline palette packing.
        var paletteItem: PaletteItem? = nil
    }

    /// One rendering: walks each window's tree in reading order and collects its lines with their importance.
    private struct Pass {
        let renderer: ObservationRenderer
        let snapshot: Snapshot
        let tree: Tree
        let windows: [String: WindowInfo]
        let canvases: Set<Int>
        let browser: Set<String>
        let behindSheet: Set<String>
        let sheetWindows: Set<String>
        let blocking: String?
        let foldSiblings: Bool
        let expandParentRef: String?
        /// The focused element and everything it is in.
        let focusPath: Set<Int>
        let focusFrame: (window: String, frame: ScreenRect)?
        /// The places and file lists of native file panels, which are not listed, and what is said instead, by window.
        let panelBrowsers: Set<Int>
        let panelHints: [String: String]
        /// Title-bar window controls and duplicate labels precomputed for compact pruning.
        let windowControls: Set<String>
        let adjacentLabels: [String: Set<String>]
        let ambiguousLabels: Set<String>
        var entries: [Entry] = []
        var offscreenByWindow: [String: Int] = [:]
        var hasFoldedContainers = false
        private var window = ""
        private var windowOrder = 0
        private var done: Set<Int> = []
        private var consumed: Set<Int> = []
        private var deferred: Set<Int> = []

        init(renderer: ObservationRenderer, snapshot: Snapshot, blocking: String?, foldSiblings: Bool = true, expandParentRef: String? = nil) {
            let tree = Tree(snapshot)
            self.renderer = renderer
            self.snapshot = snapshot
            self.blocking = blocking
            self.tree = tree
            self.foldSiblings = foldSiblings
            self.expandParentRef = expandParentRef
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
            (panelBrowsers, panelHints) = ObservationRenderer.filePanels(tree, snapshot: snapshot, compact: renderer.compact)
            if renderer.compact {
                var wc = Set<String>()
                var adj: [String: Set<String>] = [:]
                var counts: [String: Int] = [:]
                for el in snapshot.elements {
                    if ObservationDiff.isWindowControl(el, in: snapshot) { wc.insert(el.ref) }
                    let w = el.windowRef ?? ""
                    if el.isInteractive {
                        if let nl = el.nearbyLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !nl.isEmpty {
                            adj[w, default: []].insert(nl.lowercased())
                        }
                        if let rl = el.rowLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !rl.isEmpty {
                            adj[w, default: []].insert(rl.lowercased())
                        }
                    }
                    if let lbl = el.label.map(ObservationRenderer.cleanLabel), !lbl.isEmpty {
                        counts["\(w)|\(el.role)|\(lbl)", default: 0] += 1
                    }
                }
                windowControls = wc
                adjacentLabels = adj
                ambiguousLabels = Set(counts.filter { $0.value > 1 }.keys)
            } else {
                windowControls = []
                adjacentLabels = [:]
                ambiguousLabels = []
            }
        }

        mutating func window(_ info: WindowInfo, order: Int) {
            window = info.ref
            windowOrder = order
            // In compact mode, collapse untitled non-focused backdrop windows (e.g. Desktop) when another window is focused.
            if renderer.compact, !info.isFocused, info.ref != blocking, !sheetWindows.contains(info.ref),
               info.title.isEmpty, snapshot.windows.contains(where: \.isFocused) {
                let count = snapshot.elements.filter { $0.windowRef == info.ref }.count
                if count > 0 {
                    hasFoldedContainers = true
                    entries.append(Entry(text: " [+\(count) elements; use all_windows:true]", indent: 1, window: info.ref,
                                         windowOrder: order, rank: 3, quadrant: 0, behind: false, distance: 0, parent: nil, refs: []))
                }
                return
            }
            let startIdx = entries.count
            let roots = tree.roots[info.ref] ?? []
            // A sheet takes the window's input: its elements come first.
            for i in tree.elements.indices where tree.elements[i].role == "AXSheet" && tree.elements[i].windowRef == info.ref {
                walk(i, indent: 1, inContent: false, under: nil)
            }
            for i in roots { walk(i, indent: 1, inContent: false, under: nil) }
            if renderer.compact, foldSiblings {
                packPalettes(from: startIdx)
            }
        }

        /// Walks the ancestor chain of `target` (root down) followed by `target`'s full subtree.
        mutating func subtree(at target: Int, in info: WindowInfo?) {
            window = info?.ref ?? tree.elements[target].windowRef ?? ""
            windowOrder = 0
            var indent = 1
            var under: Int? = nil
            for a in tree.ancestors(of: target).reversed() {
                let el = tree.elements[a]
                if renderer.keep(el, canvas: canvases.contains(a)) || el.label != nil {
                    let line = renderer.describe(el, browser: browser.contains(el.ref), canvas: canvases.contains(a),
                                                 outOfView: outOfView(a), ambiguous: isAmbiguous(el))
                    under = add(line, at: a, indent: indent, content: false, front: true, under: under)
                    indent += 1
                }
            }
            walk(target, indent: indent, inContent: false, under: under, forceKeep: true, forceFront: true)
        }

        private func isAmbiguous(_ el: UIElement) -> Bool {
            guard renderer.compact else { return true }
            guard let lbl = el.label.map(ObservationRenderer.cleanLabel), !lbl.isEmpty else { return true }
            return ambiguousLabels.contains("\(el.windowRef ?? "")|\(el.role)|\(lbl)")
        }

        private func hasKeptDescendant(_ i: Int) -> Bool {
            for d in tree.descendants(of: i) {
                let del = tree.elements[d]
                if !windowControls.contains(del.ref), renderer.keep(del, canvas: canvases.contains(d)) { return true }
            }
            return false
        }

        private mutating func markSubtreeDone(_ i: Int) {
            done.insert(i)
            for d in tree.descendants(of: i) { done.insert(d) }
        }

        /// `under` is the line the element's own line, or those of what it holds, are listed under. `inRow`: inside a
        /// table's row, whose line already tells what the row shows.
        private mutating func walk(_ i: Int, indent: Int, inContent: Bool, under: Int?, inRow: Bool = false,
                                   forceKeep: Bool = false, forceFront: Bool = false) {
            guard !deferred.contains(i), done.insert(i).inserted else { return }
            // A file panel's places and file list are not listed (see `filePanels`), nor anything in them.
            if panelBrowsers.contains(i) { return }
            let el = tree.elements[i]
            if renderer.compact, !forceKeep {
                if windowControls.contains(el.ref) || el.role == "AXScrollBar" { return }
                if el.role == "AXStaticText", !el.focused, !el.selected {
                    let t = (el.label ?? el.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if t.isEmpty || (adjacentLabels[window]?.contains(t) == true) { return }
                }
            }
            let canvas = canvases.contains(i)
            let hidden = outOfView(i)
            if renderer.compact, foldSiblings, expandParentRef == nil, hidden, !forceKeep, !canvas, !inRow,
               !el.focused, !el.selected, !focusPath.contains(i) {
                if renderer.keep(el, canvas: false) {
                    offscreenByWindow[window, default: 0] += 1
                    hasFoldedContainers = true
                }
                for d in tree.descendants(of: i) where !done.contains(d) {
                    done.insert(d)
                    if !windowControls.contains(tree.elements[d].ref), renderer.keep(tree.elements[d], canvas: canvases.contains(d)) {
                        offscreenByWindow[window, default: 0] += 1
                        hasFoldedContainers = true
                    }
                }
                return
            }
            var indent = indent, inContent = inContent, under = under
            var skipChildren = false
            if !consumed.contains(i) {
                if gridRoles.contains(el.role), let grid = Grid(table: i, tree: tree) { return table(grid, at: i, indent: indent, under: under) }
                // The icon beside a row's text is no control and tells nothing the row's line does not.
                let icon = inRow && el.role == "AXImage" && !el.isInteractive && !canvas
                if forceKeep || (!icon && renderer.keep(el, canvas: canvas)) {
                    var extraSuffix: String? = nil
                    if renderer.compact, foldSiblings, ["AXComboBox", "AXPopUpButton"].contains(el.role),
                       !el.focused, !focusPath.contains(i), el.ref != expandParentRef, !tree.children[i].isEmpty {
                        let desc = tree.descendants(of: i)
                        let optCount = desc.filter {
                            let r = tree.elements[$0].role
                            return r == "AXStaticText" || r == "AXMenuItem"
                        }.count
                        if optCount > 0 {
                            extraSuffix = "(+\(optCount) opts)"
                            for d in desc { done.insert(d) }
                            skipChildren = true
                            hasFoldedContainers = true
                        }
                    }
                    let line = renderer.describe(el, browser: browser.contains(el.ref), canvas: canvas, outOfView: hidden,
                                                 ambiguous: isAmbiguous(el), extraSuffix: extraSuffix)
                    let paletteItem: PaletteItem?
                    if renderer.compact, !inRow, !canvas, !hidden, !el.focused, el.enabled, !browser.contains(el.ref),
                       ObservationRenderer.paletteEligibleRoles.contains(el.role),
                       let rawLbl = el.label.map(ObservationRenderer.cleanLabel), !rawLbl.isEmpty,
                       (el.value == nil || el.value == "0" || el.value == "1"),
                       !hasKeptDescendant(i) {
                        paletteItem = PaletteItem(role: ObservationRenderer.shortRole(el.role), ref: el.ref,
                                                  label: ObservationRenderer.clip(rawLbl, 28), on: el.value == "1" || el.selected)
                    } else {
                        paletteItem = nil
                    }
                    under = add(line, at: i, indent: indent, content: inContent || contentRoles.contains(el.role),
                                front: forceFront || canvas, under: under, paletteItem: paletteItem)
                    indent += 1
                    inContent = inContent || el.role == "AXWebArea"
                }
            }
            if skipChildren { return }
            let children = tree.children[i]
            let threshold = renderer.compact ? 6 : ObservationRenderer.foldRunThreshold
            if foldSiblings, el.ref != expandParentRef, children.count >= threshold {
                walkChildrenWithFolding(children, parentRef: el.ref, indent: indent, inContent: inContent, under: under, inRow: inRow, threshold: threshold)
            } else {
                for c in children { walk(c, indent: indent, inContent: inContent, under: under, inRow: inRow) }
            }
        }

        private func isFoldableLeaf(_ c: Int, inRow: Bool) -> Bool {
            guard !deferred.contains(c), !done.contains(c), !consumed.contains(c), !panelBrowsers.contains(c) else { return false }
            guard !canvases.contains(c) else { return false }
            if renderer.compact {
                if hasKeptDescendant(c) { return false }
            } else {
                guard tree.children[c].isEmpty else { return false }
            }
            let el = tree.elements[c]
            if renderer.compact, windowControls.contains(el.ref) { return false }
            guard el.role != "AXSheet", !gridRoles.contains(el.role) else { return false }
            if inRow && el.role == "AXImage" && !el.isInteractive { return false }
            return renderer.keep(el, canvas: false)
        }

        private mutating func walkChildrenWithFolding(_ children: [Int], parentRef: String, indent: Int, inContent: Bool, under: Int?, inRow: Bool, threshold: Int) {
            var idx = 0
            while idx < children.count {
                let first = children[idx]
                guard isFoldableLeaf(first, inRow: inRow) else {
                    walk(first, indent: indent, inContent: inContent, under: under, inRow: inRow)
                    idx += 1
                    continue
                }
                let role = tree.elements[first].role
                var end = idx + 1
                while end < children.count, isFoldableLeaf(children[end], inRow: inRow), tree.elements[children[end]].role == role {
                    end += 1
                }
                let runCount = end - idx
                // In compact mode, let palette-eligible interactive runs (chk/btn/radio) pass through to inline palette packing
                // so all tools stay clickable in 1 turn, while still folding data/text/image/group runs.
                let packableInteractive = renderer.compact && !inRow && ObservationRenderer.paletteEligibleRoles.contains(role) && runCount <= 60
                guard !packableInteractive, runCount >= threshold else {
                    for k in idx..<end { walk(children[k], indent: indent, inContent: inContent, under: under, inRow: inRow) }
                    idx = end
                    continue
                }
                var kept: Set<Int> = renderer.compact ? Set([0, 1, runCount - 1]) : Set([0, 1, 2, runCount - 2, runCount - 1])
                for offset in 0..<runCount {
                    let node = children[idx + offset]
                    let el = tree.elements[node]
                    if el.focused || el.selected || focusPath.contains(node) {
                        kept.insert(max(0, offset - 1))
                        kept.insert(offset)
                        kept.insert(min(runCount - 1, offset + 1))
                    }
                }
                var offset = 0
                while offset < runCount {
                    if kept.contains(offset) {
                        walk(children[idx + offset], indent: indent, inContent: inContent, under: under, inRow: inRow)
                        offset += 1
                    } else {
                        let gapStart = offset
                        while offset < runCount, !kept.contains(offset) {
                            markSubtreeDone(children[idx + offset])
                            offset += 1
                        }
                        let hiddenCount = offset - gapStart
                        hasFoldedContainers = true
                        let sample = children[idx + gapStart]
                        let roleDisplay = renderer.compact ? ObservationRenderer.shortRole(role) : role
                        add("... (+\(hiddenCount) more \(roleDisplay)s in \(parentRef))", at: sample, indent: indent,
                            content: inContent, front: false, under: under, standsFor: [])
                    }
                }
                idx = end
            }
        }

        /// Packs contiguous runs of >=4 leaf interactive controls (`chk`/`btn`/`radio`) sharing `(parent, indent, role)`
        /// into compact inline lines (`<=110` chars) so every control stays visible and clickable without wasting lines.
        private mutating func packPalettes(from startIdx: Int) {
            guard entries.count - startIdx >= 4 else { return }
            var hasChild = [Bool](repeating: false, count: entries.count)
            for idx in startIdx..<entries.count {
                if let p = entries[idx].parent, p >= startIdx { hasChild[p] = true }
            }
            var newEntries: [Entry] = Array(entries[..<startIdx])
            var oldToNew = [Int](repeating: 0, count: entries.count)
            for i in 0..<startIdx { oldToNew[i] = i }

            var i = startIdx
            while i < entries.count {
                guard let firstItem = entries[i].paletteItem, !hasChild[i] else {
                    oldToNew[i] = newEntries.count
                    var e = entries[i]
                    if let p = e.parent { e.parent = oldToNew[p] }
                    newEntries.append(e)
                    i += 1
                    continue
                }
                let parent = entries[i].parent
                let indent = entries[i].indent
                let role = firstItem.role
                var j = i + 1
                while j < entries.count,
                      let nextItem = entries[j].paletteItem,
                      !hasChild[j],
                      entries[j].parent == parent,
                      entries[j].indent == indent,
                      nextItem.role == role {
                    j += 1
                }
                let runCount = j - i
                if runCount < 4 {
                    for k in i..<j {
                        oldToNew[k] = newEntries.count
                        var e = entries[k]
                        if let p = e.parent { e.parent = oldToNew[p] }
                        newEntries.append(e)
                    }
                    i = j
                    continue
                }
                let mappedParent = parent.map { oldToNew[$0] }
                let pad = String(repeating: " ", count: indent)
                var buf = "\(pad)\(role):"
                var chunkRefs: [String] = []
                var chunkDist = Double.infinity
                var chunkRank = 3
                var chunkBehind = true
                let sample = entries[i]

                func flushChunk() {
                    guard !chunkRefs.isEmpty else { return }
                    newEntries.append(Entry(text: buf, indent: indent, window: sample.window, windowOrder: sample.windowOrder,
                                            rank: chunkRank, quadrant: sample.quadrant, behind: chunkBehind,
                                            distance: chunkDist.isFinite ? chunkDist : 0, parent: mappedParent, refs: chunkRefs))
                    buf = "\(pad)\(role):"
                    chunkRefs = []
                    chunkDist = Double.infinity
                    chunkRank = 3
                    chunkBehind = true
                }

                for k in i..<j {
                    guard let item = entries[k].paletteItem else { continue }
                    let piece = " \(item.ref)\(item.on ? "*" : "")\"\(ObservationRenderer.escaped(item.label))\""
                    if !chunkRefs.isEmpty && buf.count + piece.count > 110 {
                        flushChunk()
                    }
                    buf += piece
                    chunkRefs.append(item.ref)
                    chunkDist = min(chunkDist, entries[k].distance)
                    chunkRank = min(chunkRank, entries[k].rank)
                    chunkBehind = chunkBehind && entries[k].behind
                    oldToNew[k] = newEntries.count
                }
                flushChunk()
                i = j
            }
            entries = newEntries
        }

        /// Adds a line and returns its place among the entries. `standsFor`: the elements a line tells besides `i`
        /// (empty array means a summary line carrying no shown refs).
        @discardableResult
        private mutating func add(_ line: String, at i: Int, indent: Int, content: Bool, front: Bool = false, under: Int?,
                                  standsFor: [Int]? = nil, paletteItem: PaletteItem? = nil) -> Int {
            let el = tree.elements[i]
            let behind = behindSheet.contains(el.ref) || (blocking != nil && blocking != window)
            let rank: Int
            if behind {
                rank = 3
            } else if front || focusPath.contains(i) || sheetWindows.contains(window) {
                rank = 0
            } else if content {
                rank = 2
            } else if el.isInteractive {
                rank = 1
            } else {
                rank = 3
            }
            // Under a short budget what lies nearest the focus is kept first: the rows around the cell being edited,
            // the newest messages above an input field, the controls beside a field.
            var distance = 0.0
            if rank >= 1, let focus = focusFrame, focus.window == window, let f = el.frame {
                let dx = max(0, f.minX - focus.frame.maxX, focus.frame.minX - f.maxX), dy = max(0, f.minY - focus.frame.maxY, focus.frame.minY - f.maxY)
                distance = (dx * dx + dy * dy).squareRoot()
            }
            var quadrant = 0
            if let wf = windows[window]?.frame, wf.width > 0, wf.height > 0, let f = el.frame {
                let midX = wf.minX + wf.width / 2, midY = wf.minY + wf.height / 2
                quadrant = (f.center.x >= midX ? 1 : 0) + (f.center.y >= midY ? 2 : 0)
            }
            let maxIndent = renderer.compact ? 4 : 8
            let indentUnit = renderer.compact ? " " : "  "
            let clampedIndent = min(indent, maxIndent)
            entries.append(Entry(text: String(repeating: indentUnit, count: clampedIndent) + line, indent: clampedIndent,
                                 window: window, windowOrder: windowOrder, rank: rank, quadrant: quadrant, behind: behind,
                                 distance: distance, parent: under, refs: (standsFor ?? [i]).map { tree.elements[$0].ref },
                                 paletteItem: paletteItem))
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
            var s: String
            if renderer.compact {
                s = "\(el.ref) \(ObservationRenderer.shortRole(el.role))"
                if let label = el.label { s += " \"\(ObservationRenderer.clip(label, 48))\"" }
                s += " \(grid.rows.count)×\(grid.columns)"
                var flags = ObservationRenderer.state(el)
                if let hidden = el.hiddenRows, hidden > 0 { flags.append("+\(hidden) hidden") }
                if !flags.isEmpty { s += " [\(flags.joined(separator: ","))]" }
            } else {
                s = "\(el.ref) \(el.role)"
                if let label = el.label { s += " \"\(ObservationRenderer.clip(label, 80))\"" }
                s += " \(grid.rows.count) rows × \(grid.columns) columns"
                if renderer.includeFrames, let f = el.frame { s += " @\(f.compact)" }
                let flags = ObservationRenderer.state(el)
                if !flags.isEmpty { s += " [\(flags.joined(separator: ","))]" }
                if let hidden = el.hiddenRows, hidden > 0 { s += " (+\(hidden) rows out of view; scroll to reach them)" }
            }
            let marked = grid.rows.contains { row in row.cells.contains { $0.selected || $0.focused } || row.element.map { tree.elements[$0].selected } == true }
            let line = add(s, at: i, indent: indent, content: true, front: marked, under: under)

            consumed.formUnion(grid.consumed)
            deferred.formUnion(grid.owned)
            for c in tree.children[i] { walk(c, indent: indent + 1, inContent: true, under: line) }

            // In compact mode, fold long unfocused 1-column sidebar outlines (>12 rows) keeping head 4 + selected ±1 + tail 2.
            let foldSidebarRows = renderer.compact && foldSiblings && el.ref != expandParentRef && grid.columns == 1 && !el.focused && !focusPath.contains(i) && grid.rows.count > 12
            var keptSidebarRows = Set<Int>()
            if foldSidebarRows {
                keptSidebarRows.formUnion([0, 1, 2, 3, grid.rows.count - 2, grid.rows.count - 1])
                for (rk, row) in grid.rows.enumerated() {
                    let isSel = row.element.map { tree.elements[$0].selected } == true || row.cells.contains { $0.selected || $0.focused }
                    if isSel {
                        keptSidebarRows.insert(max(0, rk - 1))
                        keptSidebarRows.insert(rk)
                        keptSidebarRows.insert(min(grid.rows.count - 1, rk + 1))
                    }
                }
            }

            var k = 0
            while k < grid.rows.count {
                if foldSidebarRows && !keptSidebarRows.contains(k) {
                    let gapStart = k
                    while k < grid.rows.count && !keptSidebarRows.contains(k) {
                        let r = grid.rows[k]
                        for root in roots(of: r) { markSubtreeDone(root) }
                        deferred.subtract(r.cells.map(\.position))
                        if let re = r.element { deferred.remove(re) }
                        k += 1
                    }
                    hasFoldedContainers = true
                    add("... (+\(k - gapStart) rows in \(el.ref))", at: i, indent: indent + 1, content: true, under: line, standsFor: [])
                    continue
                }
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
                var text: String
                if renderer.compact {
                    text = row.element.map { "\(tree.elements[$0].ref) r\(row.index + 1)\(selected ? "*" : "")" } ?? "row \(row.index + 1)"
                    if let r = row.element, let name = tree.elements[r].ownName, name != row.cells.first?.text { text += " \"\(quoted(name, 48))\"" }
                } else {
                    text = row.element.map { "\(tree.elements[$0].ref) AXRow \(row.index + 1)" } ?? "row \(row.index + 1)"
                    if let r = row.element, let name = tree.elements[r].ownName, name != row.cells.first?.text { text += " \"\(quoted(name, 60))\"" }
                    if selected { text += " [selected]" }
                }
                let cells = self.cells(row.cells, rowSelected: selected)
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
        private func cells(_ cells: [Grid.Cell], rowSelected: Bool = false) -> String {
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
                if !cell.text.isEmpty { s += "=\"\(quoted(cell.text, renderer.compact ? 48 : 60))\"" }
                var flags = (cell.field && !renderer.compact) ? ["field"] : []
                if cell.focused { flags.append("focused") }
                else if cell.selected && !(renderer.compact && rowSelected) { flags.append("selected") }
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

    static func clip(_ s: String, _ n: Int) -> String {
        let flat = s.replacingOccurrences(of: "\n", with: " ")
        return flat.count > n ? String(flat.prefix(n)) + "…" : flat
    }
}
