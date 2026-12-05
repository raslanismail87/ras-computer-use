import Foundation
import Testing
@testable import RCUCore

@Suite struct ObservationOrderTests {
    @Test func childrenAreListedDirectlyUnderTheirParent() {
        var b = TreeBuilder()
        let toolbar = b.add("AXToolbar", "Tools")
        let sidebar = b.add("AXGroup", "Layers")
        let wrapper = b.add("AXGroup", parent: toolbar)
        b.add("AXButton", "Hide", parent: sidebar)
        b.add("AXButton", "Brush", parent: wrapper)
        b.add("AXButton", "Eraser", parent: wrapper)
        let lines = ObservationRenderer(includeFrames: false).render(b.snapshot()).split(separator: "\n").map(String.init)
        #expect(Array(lines.dropFirst(2)) == [
            "  e1 AXToolbar \"Tools\"",
            "    e5 AXButton \"Brush\"",
            "    e6 AXButton \"Eraser\"",
            "  e2 AXGroup \"Layers\"",
            "    e4 AXButton \"Hide\"",
        ], "refs stay numbered level by level; a container without a line of its own adds no indent")
    }

    /// A spreadsheet window: a toolbar, the sheet with its table, and a long format inspector.
    static func spreadsheet(inspectorControls: Int = 150) -> (Snapshot, table: String) {
        var b = TreeBuilder()
        let toolbar = b.add("AXToolbar", frame: ScreenRect(x: 0, y: 30, width: 1200, height: 50))
        let sheet = b.add("AXScrollArea", frame: ScreenRect(x: 0, y: 80, width: 900, height: 720))
        let inspector = b.add("AXScrollArea", frame: ScreenRect(x: 900, y: 80, width: 300, height: 720))
        for i in 0..<8 { b.add("AXButton", "Tool \(i)", parent: toolbar, frame: ScreenRect(x: 20 + Double(i) * 60, y: 40, width: 40, height: 30)) }
        let table = b.add("AXTable", "Table 1", parent: sheet, frame: ScreenRect(x: 40, y: 120, width: 400, height: 220))
        for i in 0..<inspectorControls {
            b.add("AXCheckBox", "Format option \(i)", parent: inspector, frame: ScreenRect(x: 920, y: 100 + Double(i) * 24, width: 200, height: 20))
        }
        var focused = ""
        for r in 0..<10 {
            for c in 0..<4 {
                let ref = b.add("AXCell", value: "r\(r)c\(c)", parent: table, frame: ScreenRect(x: 40 + Double(c) * 100, y: 120 + Double(r) * 22, width: 100, height: 22)) {
                    $0.row = r
                    $0.column = c
                    $0.selected = r == 0 && c == 0
                }
                if r == 0 && c == 0 { focused = ref }
            }
        }
        return (b.snapshot(focused: focused), table)
    }

    @Test func aTablesCellsComeBeforeTheControlsAroundThem() {
        let (s, _) = Self.spreadsheet()
        let text = ObservationRenderer(tokenBudget: 500).render(s)
        for r in 0..<10 { #expect(text.contains("row \(r + 1): "), "row \(r + 1) of the table is shown") }
        #expect(text.contains("r9c3"))
        #expect(text.contains("[focused]"))
        #expect(text.contains("omitted") || text.contains("more AXCheckBox"))
        #expect(text.count < 500 * 4 + 200)
        // What is left of the budget goes to the controls nearest the focus, and long repeated inspector runs fold.
        #expect(text.contains("\"Tool 0\""))
        #expect(!text.contains("\"Format option 75\""))
    }

    @Test func controlsNearTheFocusComeBeforeThoseFarAway() {
        var b = TreeBuilder()
        let field = b.add("AXTextField", "Size", value: "12", frame: ScreenRect(x: 1000, y: 700, width: 80, height: 22))
        for i in 0..<120 { b.add("AXButton", "Far \(i)", frame: ScreenRect(x: 10, y: 10 + Double(i) * 2, width: 60, height: 20)) }
        let near = b.add("AXPopUpButton", "Unit", frame: ScreenRect(x: 1090, y: 700, width: 60, height: 22))
        let text = ObservationRenderer(tokenBudget: 150).render(b.snapshot(focused: field))
        #expect(text.contains("\(field) AXTextField \"Size\""), "the focused element is always shown")
        #expect(text.contains("\(near) AXPopUpButton \"Unit\""), "the control beside the focus survives 120 controls listed before it")
        #expect(text.contains("omitted"))
    }

    @Test func aLongPageLeavesRoomForTheControlsAroundIt() {
        var b = TreeBuilder()
        let toolbar = b.add("AXToolbar", frame: ScreenRect(x: 0, y: 30, width: 1200, height: 50))
        let page = b.add("AXWebArea", "Article", frame: ScreenRect(x: 0, y: 80, width: 1200, height: 720))
        let address = b.add("AXTextField", "Address", value: "example.com", parent: toolbar, frame: ScreenRect(x: 200, y: 40, width: 600, height: 30))
        for i in 0..<400 { b.add("AXLink", "Link number \(i)", parent: page, frame: ScreenRect(x: 20, y: 100 + Double(i) * 20, width: 300, height: 18), actions: ["AXPress"]) }
        let text = ObservationRenderer(tokenBudget: 400).render(b.snapshot())
        #expect(text.contains("\(address) AXTextField \"Address\""), "the page does not take the whole budget")
        #expect(text.contains("\"Link number 0\"") && !text.contains("\"Link number 200\""))
        #expect(text.count < 400 * 4 + 200)
    }

    @Test func aLineBringsTheLinesItIsListedUnder() {
        var b = TreeBuilder()
        for i in 0..<40 { b.add("AXButton", "Toolbar button number \(i)", frame: ScreenRect(x: 10 + Double(i) * 28, y: 40, width: 24, height: 24)) }
        let pane = b.add("AXGroup", "Document pane", frame: ScreenRect(x: 0, y: 80, width: 1200, height: 720))
        let editor = b.add("AXGroup", "Editor", parent: pane, frame: ScreenRect(x: 0, y: 80, width: 900, height: 720))
        let area = b.add("AXTextArea", value: "Hello world", parent: editor, frame: ScreenRect(x: 0, y: 80, width: 900, height: 720))
        let lines = ObservationRenderer(tokenBudget: 250, includeFrames: false).render(b.snapshot()).split(separator: "\n").map(String.init)
        #expect(lines.contains { $0.contains("omitted") }, "the budget is short")
        // Without its panes the text area would read as part of the last toolbar button printed above it.
        guard let at = lines.firstIndex(of: "      \(area) AXTextArea value=\"Hello world\"") else {
            Issue.record("the text area is not listed: \(lines)")
            return
        }
        #expect(lines[at - 1] == "    \(editor) AXGroup \"Editor\"" && lines[at - 2] == "  \(pane) AXGroup \"Document pane\"", "\(lines)")
    }

    @Test func aSheetStaysFirstAndWhatIsBehindItGoesLast() {
        var b = TreeBuilder()
        for i in 0..<60 { b.add("AXButton", "Behind \(i)", frame: ScreenRect(x: 10, y: 100, width: 80, height: 20)) }
        let sheet = b.add("AXSheet", "Save", frame: ScreenRect(x: 300, y: 80, width: 500, height: 300))
        let save = b.add("AXButton", "Save", parent: sheet, frame: ScreenRect(x: 700, y: 340, width: 80, height: 24))
        let text = ObservationRenderer(tokenBudget: 200).render(b.snapshot())
        #expect(text.contains("with sheet \(sheet)"))
        let first = text.range(of: "\(save) AXButton \"Save\"")!.lowerBound
        #expect(first < text.range(of: "\"Behind 0\"")!.lowerBound)
        #expect(text.contains("omitted"), "the buttons behind the sheet are what the budget drops")
    }

    @Test func aRowsIconAndAScrollBarsPartsAreNotListed() {
        var table = el("e1", "AXOutline", "Sidebar")
        table.frame = ScreenRect(x: 0, y: 0, width: 200, height: 400)
        var row = el("e2", "AXRow")
        row.parentRef = "e1"
        row.row = 0
        var cell = el("e3", "AXCell", value: "Recents")
        cell.parentRef = "e2"
        cell.row = 0
        cell.column = 0
        var icon = el("e4", "AXImage", "Clock")
        icon.parentRef = "e3"
        var bar = el("e5", "AXScrollBar", value: "0.5")
        var arrow = UIElement(ref: "e6", role: "AXButton", subrole: "AXIncrementArrow", frame: ScreenRect(x: 0, y: 0, width: 10, height: 10), actions: ["AXPress"],
                              depth: 2, parentRef: "e5", windowRef: "w1")
        arrow.depth = 2
        bar.actions = []
        let snap = Snapshot(id: 1, app: AppRef(name: "Fake", bundleId: nil, pid: 1),
                            windows: [WindowInfo(ref: "w1", title: "Main", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true, isFocused: true)],
                            elements: [table, row, cell, icon, bar, arrow, el("e7", "AXImage", "Logo")], focusedRef: nil, truncated: false, durationMs: 1)
        let text = ObservationRenderer().render(snap)
        #expect(text.contains("e2 AXRow 1: e3=\"Recents\"") && !text.contains("e4 AXImage"), "\(text)")
        #expect(text.contains("e5 AXScrollBar") && !text.contains("e6 AXButton"), "\(text)")
        #expect(text.contains("e7 AXImage \"Logo\""), "a picture outside a row is content")
    }

    @Test func aSearchReturnsTheLinesThatShowTheTextAndWhereTheyAre() {
        var group = el("e1", "AXGroup", "Table options")
        group.childCount = 2
        var rows = el("e2", "AXTextField", "Rows", value: "22")
        rows.parentRef = "e1"
        var columns = el("e3", "AXTextField", "Columns", value: "7")
        columns.parentRef = "e1"
        let snap = Snapshot(id: 1, app: AppRef(name: "Fake", bundleId: nil, pid: 1),
                            windows: [WindowInfo(ref: "w1", title: "Sheet", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true, isFocused: true)],
                            elements: [group, rows, columns] + (10...300).map { el("e\($0)", "AXButton", "Filler \($0)") },
                            focusedRef: nil, truncated: false, durationMs: 1)
        let menu = [MenuCommand(path: ["Table", "Add Row Above"], enabled: true), MenuCommand(path: ["File", "Save"], enabled: true)]
        let lines = ObservationRenderer().render(snap, finding: "röws", menu: [], language: nil).components(separatedBy: "\n")
        #expect(lines.count == 4 && lines[1] == "window w1 \"Sheet\" focused", "\(lines)")
        #expect(lines[2].hasPrefix("  e1 AXGroup \"Table options\"") && lines[3].hasPrefix("    e2 AXTextField \"Rows\" value=\"22\""), "\(lines)")
        let withMenu = ObservationRenderer().render(snap, finding: "row", menu: menu)
        #expect(withMenu.contains("menu:\n  Table › Add Row Above") && !withMenu.contains("Save"), "\(withMenu)")
        #expect(ObservationRenderer().render(snap, finding: "zebra").hasSuffix("nothing shows \"zebra\""))
        let many = ObservationRenderer().render(snap, finding: "Filler").components(separatedBy: "\n")
        #expect(many.count == ObservationRenderer.findLimit + 3 && many.last == "(231 more lines show it)", "\(many.suffix(2))")
    }

    @Test func aWindowListedWithoutItsElementsSaysSo() {
        var s = TreeBuilder().snapshot()
        var other = WindowInfo(ref: "w2", title: "Notes", role: "AXWindow", subrole: "AXStandardWindow")
        other.walked = false
        s.windows.append(other)
        let text = ObservationRenderer().render(s)
        #expect(text.contains("window w2 \"Notes\" (another window: its elements are not listed"))
        #expect(!text.contains("window w1 \"Main\" focused main ("))
    }

    @Test func menuStatesAreMarkedStaleOnlyWhenTheyAre() {
        let s = TreeBuilder().snapshot()
        var copy = MenuCommand(path: ["Edit", "Copy"], enabled: false)
        let fresh = ObservationRenderer().render(s, menu: [copy])
        #expect(fresh.contains("\nmenu:\n") && fresh.contains("Edit › Copy [disabled]"))
        copy.stale = true
        let kept = ObservationRenderer().render(s, menu: [copy, MenuCommand(path: ["Edit", "Paste"])])
        #expect(kept.contains("menu (read before the latest actions: enabled states may be stale):"))
        #expect(kept.contains("Edit › Copy [disabled?]") && !kept.contains("[disabled]"))
    }
}

@Suite struct ObservationCanvasTests {
    /// A paint app: tool buttons on the left, a custom view without any accessibility in the middle, scroll bars beside it.
    static func paintWindow() -> (TreeBuilder, canvas: String, area: String) {
        var b = TreeBuilder()
        let tools = b.add("AXGroup", frame: ScreenRect(x: 0, y: 30, width: 60, height: 770))
        let area = b.add("AXScrollArea", frame: ScreenRect(x: 60, y: 30, width: 1140, height: 770))
        for i in 0..<12 { b.add("AXButton", "Tool \(i)", parent: tools, frame: ScreenRect(x: 10, y: 40 + Double(i) * 44, width: 40, height: 40)) }
        let canvas = b.add("AXUnknown", parent: area, frame: ScreenRect(x: 60, y: 30, width: 1125, height: 755))
        b.add("AXScrollBar", value: "0.5", parent: area, frame: ScreenRect(x: 1185, y: 30, width: 15, height: 755)) { $0.orientation = "vertical" }
        return (b, canvas, area)
    }

    @Test func aLargeEmptySurfaceIsMarkedAsACanvas() {
        let (b, canvas, area) = Self.paintWindow()
        let s = b.snapshot()
        #expect(ObservationRenderer.canvases(s) == [canvas], "the innermost surface, not the scroll area around it (\(area))")
        let text = ObservationRenderer().render(s)
        #expect(text.contains("\(canvas) AXUnknown @60,30 1125×755 [canvas]"))
        #expect(text.contains("AXScrollBar value=\"0.5\" vertical @1185,30 15×755"), "a live scroll bar tells where its area is scrolled")
    }

    @Test func aScrollAreaShowingNothingButItsScrollBarsIsTheCanvas() {
        var b = TreeBuilder()
        let area = b.add("AXScrollArea", frame: ScreenRect(x: 0, y: 30, width: 1200, height: 770))
        b.add("AXScrollBar", value: "0", parent: area, frame: ScreenRect(x: 1185, y: 30, width: 15, height: 770))
        #expect(ObservationRenderer.canvases(b.snapshot()) == [area])
        #expect(ObservationRenderer().render(b.snapshot()).contains("\(area) AXScrollArea @0,30 1200×770 [canvas]"))
    }

    @Test func areasFullOfControlsOrContentAreNoCanvas() {
        var b = TreeBuilder()
        let pane = b.add("AXGroup", frame: ScreenRect(x: 0, y: 30, width: 600, height: 770))
        for r in 0..<8 {
            for c in 0..<3 { b.add("AXCheckBox", "Option \(r).\(c)", parent: pane, frame: ScreenRect(x: 20 + Double(c) * 200, y: 60 + Double(r) * 90, width: 150, height: 20)) }
        }
        let editor = b.add("AXScrollArea", frame: ScreenRect(x: 600, y: 30, width: 600, height: 385))
        b.add("AXTextArea", value: "Text", parent: editor, frame: ScreenRect(x: 600, y: 30, width: 600, height: 385))
        let list = b.add("AXScrollArea", frame: ScreenRect(x: 600, y: 415, width: 600, height: 385))
        b.add("AXTable", parent: list, frame: ScreenRect(x: 600, y: 415, width: 600, height: 385))
        b.add("AXImage", frame: ScreenRect(x: 10, y: 40, width: 32, height: 32))
        #expect(ObservationRenderer.canvases(b.snapshot()).isEmpty)
    }

    @Test func aCanvasWithFloatingControlsOverPartOfItStillCounts() {
        var b = TreeBuilder()
        let board = b.add("AXLayoutArea", "Board", frame: ScreenRect(x: 0, y: 30, width: 1200, height: 770))
        for i in 0..<6 { b.add("AXButton", "Shape \(i)", parent: board, frame: ScreenRect(x: 500 + Double(i) * 40, y: 40, width: 36, height: 36)) }
        let s = b.snapshot()
        #expect(ObservationRenderer.canvases(s) == [board])
        #expect(ObservationRenderer().render(s).contains("\(board) AXLayoutArea \"Board\" @0,30 1200×770 [canvas]"))
        let free = ObservationRenderer.freeArea(of: 0, in: ObservationRenderer.Tree(s))
        #expect(free.share > 0.9 && free.width == 1200)
    }

    @Test func passiveActionsAreToldOnlyWhereTheyAreTheWayToUseAnElement() {
        var b = TreeBuilder()
        let area = b.add("AXScrollArea", "List", frame: ScreenRect(x: 0, y: 100, width: 400, height: 300))
        // A walk reads the actions of custom controls; roles with standard actions (buttons, links) list those alone.
        b.add("AXGroup", "Visible", parent: area, frame: ScreenRect(x: 10, y: 120, width: 100, height: 20), actions: ["AXPress", "AXShowMenu", "AXScrollToVisible"])
        b.add("AXGroup", "Below the fold", parent: area, frame: ScreenRect(x: 10, y: 900, width: 100, height: 20), actions: ["AXPress", "AXShowMenu", "AXScrollToVisible"])
        b.add("AXImage", "Photo", parent: area, frame: ScreenRect(x: 10, y: 150, width: 100, height: 80), actions: ["AXShowMenu", "AXScrollToVisible"])
        b.add("AXPopUpButton", "Zoom", frame: ScreenRect(x: 10, y: 40, width: 80, height: 22), actions: ["AXPress", "AXShowMenu"])
        b.add("AXMenuButton", "Share", frame: ScreenRect(x: 300, y: 40, width: 80, height: 22), actions: ["AXPress", "AXShowMenu"])
        b.add("AXIncrementor", "Width", value: "10", frame: ScreenRect(x: 100, y: 40, width: 80, height: 22), actions: ["AXIncrement", "AXDecrement"])
        b.add("AXMenuItem", "Red", frame: ScreenRect(x: 200, y: 40, width: 80, height: 22), actions: ["AXPress", "AXPick", "AXCancel"])
        let text = ObservationRenderer(includeFrames: false).render(b.snapshot())
        #expect(text.contains("AXGroup \"Visible\" [press]\n"))
        #expect(text.contains("AXGroup \"Below the fold\" [out of view,press,reveal]"))
        #expect(text.contains("AXImage \"Photo\" [menu]"))
        #expect(text.contains("AXPopUpButton \"Zoom\" [press,menu]"))
        #expect(text.contains("AXMenuButton \"Share\" [press,menu]"))
        #expect(text.contains("AXIncrementor \"Width\" value=\"10\" [inc,dec]"))
        #expect(text.contains("AXMenuItem \"Red\" [pick,cancel]"))
    }

    @Test func aControlScrolledOutOfItsWindowSaysSoWithoutOfferingToReveal() {
        var b = TreeBuilder()
        let area = b.add("AXScrollArea", "Pane", frame: ScreenRect(x: 0, y: 0, width: 400, height: 300))
        b.add("AXButton", "Sharing", parent: area, frame: ScreenRect(x: 10, y: 700, width: 100, height: 40), actions: ["AXPress"])
        b.add("AXButton", "About", parent: area, frame: ScreenRect(x: 10, y: 100, width: 100, height: 40), actions: ["AXPress"])
        let text = ObservationRenderer(includeFrames: false).render(b.snapshot())
        #expect(text.contains("AXButton \"Sharing\" [out of view]"), "\(text)")
        #expect(text.contains("AXButton \"About\"") && !text.contains("AXButton \"About\" [out of view"))
    }
}
