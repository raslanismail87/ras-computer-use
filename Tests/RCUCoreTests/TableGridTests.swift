import Foundation
import Testing
@testable import RCUCore

/// Builds elements the way a walk numbers them: level by level, children after every element of their parents' level.
struct TreeBuilder {
    private(set) var elements: [UIElement] = []

    @discardableResult
    mutating func add(_ role: String, _ title: String? = nil, value: String? = nil, parent: String? = nil, frame: ScreenRect? = nil,
                      actions: [String]? = nil, _ more: (inout UIElement) -> Void = { _ in }) -> String {
        let ref = "e\(elements.count + 1)"
        let depth = (parent.flatMap { p in elements.first { $0.ref == p }?.depth } ?? 0) + 1
        var e = UIElement(ref: ref, role: role, title: title, value: value, frame: frame,
                          actions: actions ?? (["AXButton", "AXCheckBox", "AXDisclosureTriangle", "AXPopUpButton"].contains(role) ? ["AXPress"] : []),
                          depth: depth, parentRef: parent, windowRef: "w1")
        more(&e)
        elements.append(e)
        if let p = parent, let i = elements.firstIndex(where: { $0.ref == p }) { elements[i].childCount += 1 }
        return ref
    }

    func snapshot(focused: String? = nil, window: ScreenRect = ScreenRect(x: 0, y: 0, width: 1200, height: 800)) -> Snapshot {
        var elements = elements
        if let focused, let i = elements.firstIndex(where: { $0.ref == focused }) { elements[i].focused = true }
        return Snapshot(id: 1, app: AppRef(name: "Fake", bundleId: "com.example.fake", pid: 1),
                        windows: [WindowInfo(ref: "w1", title: "Main", role: "AXWindow", frame: window, isMain: true, isFocused: true)],
                        elements: elements, focusedRef: focused, truncated: false, durationMs: 0)
    }
}

@Suite struct TableGridTests {
    /// A list view as AppKit exposes it: table → rows → cells → texts, all numbered level by level.
    static func fileList(selected: Int? = 1) -> TreeBuilder {
        var b = TreeBuilder()
        let table = b.add("AXTable", "Files", frame: ScreenRect(x: 200, y: 100, width: 600, height: 400))
        let files = [("Report.pdf", "12 KB"), ("Notes.txt", "1 KB"), ("Budget.numbers", "")]
        let rows = files.indices.map { i in b.add("AXRow", parent: table) { $0.row = i; $0.selected = i == selected } }
        var cells: [[String]] = []
        for row in rows { cells.append((0..<2).map { k in b.add("AXCell", parent: row) { $0.column = k } }) }
        for (i, file) in files.enumerated() {
            b.add("AXStaticText", value: file.0, parent: cells[i][0])
            if !file.1.isEmpty { b.add("AXStaticText", value: file.1, parent: cells[i][1]) }
        }
        return b
    }

    @Test func aTableIsOneLineAndOneLinePerRow() {
        let text = ObservationRenderer().render(Self.fileList().snapshot())
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.contains("  e1 AXTable \"Files\" 3 rows × 2 columns @200,100 600×400"))
        #expect(lines.contains("    e2 AXRow 1: e5=\"Report.pdf\" e6=\"12 KB\""))
        #expect(lines.contains("    e3 AXRow 2 [selected]: e7=\"Notes.txt\" e8=\"1 KB\""))
        #expect(lines.contains("    e4 AXRow 3: e9=\"Budget.numbers\" e10"), "a cell that shows nothing is its bare ref")
        #expect(!text.contains("AXCell") && !text.contains("AXStaticText"), "cells and their texts are told in their row's line")
        #expect(lines.count == 6, "\(lines)")
    }

    /// A spreadsheet: cells are the table's own children and state their row and column.
    static func sheet(rows: Int = 6, columns: Int = 4, values: [[String]] = [["Item", "Qty"], ["Apple", "3"]], selected: (Int, Int)? = (1, 1),
                      names: Bool = false) -> TreeBuilder {
        var b = TreeBuilder()
        let table = b.add("AXTable", "Table 1", frame: ScreenRect(x: 100, y: 150, width: 400, height: 132))
        for r in 0..<rows {
            for c in 0..<columns {
                let value = r < values.count && c < values[r].count ? values[r][c] : nil
                b.add("AXCell", value: value, parent: table, frame: ScreenRect(x: 100 + Double(c) * 100, y: 150 + Double(r) * 22, width: 100, height: 22)) {
                    $0.row = r
                    $0.column = c
                    $0.selected = selected.map { $0 == (r, c) } ?? false
                    if names { $0.description = "\(["A", "B", "C", "D", "E", "F", "G", "H"][c])\(r + 1)" }
                }
            }
        }
        return b
    }

    @Test func emptyCellsAndRowsAreToldAsRanges() {
        let text = ObservationRenderer().render(Self.sheet().snapshot())
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.contains("  e1 AXTable \"Table 1\" 6 rows × 4 columns @100,150 400×132"))
        #expect(lines.contains("    row 1: e2=\"Item\" e3=\"Qty\" e4 e5"))
        #expect(lines.contains("    row 2: e6=\"Apple\" e7=\"3\"[selected] e8 e9"))
        #expect(lines.contains("    rows 3-6 empty: first cells e10 e14 e18 e22 (4 cells per row, refs in column order)"))
        #expect(lines.count == 6, "\(lines)")
    }

    @Test func threeOrMoreEmptyCellsInARowAreARange() {
        let text = ObservationRenderer().render(Self.sheet(rows: 2, columns: 6, values: [["Item"], []], selected: (1, 5)).snapshot())
        #expect(text.contains("row 1: e2=\"Item\" e3..e7 empty"))
        #expect(text.contains("row 2: e8..e12 empty e13[selected]"), "a selected cell is always told, also in an empty row")
    }

    @Test func cellNamesAreShownBesideTheirValues() {
        let text = ObservationRenderer().render(Self.sheet(rows: 3, columns: 4, names: true).snapshot())
        #expect(text.contains("row 1: e2\"A1\"=\"Item\" e3\"B1\"=\"Qty\" e4\"C1\" e5\"D1\""))
        #expect(text.contains("row 2: e6\"A2\"=\"Apple\" e7\"B2\"=\"3\"[selected] e8\"C2\" e9\"D2\""))
        #expect(text.contains("row 3: e10\"A3\"..e13\"D3\" empty"))
    }

    @Test func aNameThatMayCarryTheCellsContentIsNeverFoldedIntoARange() {
        var b = TreeBuilder()
        let table = b.add("AXTable", "Sheet", frame: ScreenRect(x: 0, y: 0, width: 400, height: 44))
        for r in 0..<2 {
            for c in 0..<3 {
                b.add("AXCell", parent: table) {
                    $0.description = "\(r * 3 + c + 10), Table 1, Row: \(r + 1), Column: \(c + 1)"
                    $0.row = r
                    $0.column = c
                }
            }
        }
        let text = ObservationRenderer().render(b.snapshot())
        #expect(text.contains("row 1: e2\"10, Table 1, Row: 1, Col…\" e3\"11, Table 1, Row: 1, Col…\" e4\"12, Table 1, Row: 1, Col…\""))
        #expect(!text.contains("empty"))
    }

    @Test func cellsWithoutIndexesAreRowsByTheirPlaceOnScreen() {
        var s = Self.sheet(rows: 3, columns: 3, values: [["a", "b", "c"], [], ["g", "", "i"]], selected: nil).snapshot()
        for i in s.elements.indices {
            s.elements[i].row = nil
            s.elements[i].column = nil
        }
        // A toolkit may list cells in any order: the grid follows their frames.
        s.elements = [s.elements[0]] + s.elements.dropFirst().reversed()
        let text = ObservationRenderer().render(s)
        #expect(text.contains("3 rows × 3 columns"))
        #expect(text.contains("row 1: e2=\"a\" e3=\"b\" e4=\"c\""))
        #expect(text.contains("row 2: e5..e7 empty"))
        #expect(text.contains("row 3: e8=\"g\" e9 e10=\"i\""))
    }

    @Test func anOutlineRowKeepsTheControlsInIt() {
        var b = TreeBuilder()
        let outline = b.add("AXOutline", frame: ScreenRect(x: 0, y: 50, width: 200, height: 600))
        let rows = (0..<3).map { _ in b.add("AXRow", parent: outline) }
        b.add("AXStaticText", value: "Favourites", parent: rows[0])
        let cell = b.add("AXCell", parent: rows[1])
        b.add("AXStaticText", value: "Documents", parent: cell)
        b.add("AXDisclosureTriangle", parent: rows[1]) { $0.value = "0" }
        let done = b.add("AXCell", parent: rows[2])
        b.add("AXCheckBox", "Synced", value: "1", parent: done)
        let lines = ObservationRenderer(includeFrames: false).render(b.snapshot()).split(separator: "\n").map(String.init)
        #expect(lines.contains("  e1 AXOutline 3 rows × 1 columns"))
        #expect(lines.contains("    e2 AXRow 1: e5=\"Favourites\""), "a row without cells shows its texts")
        #expect(lines.contains("    e3 AXRow 2: e6=\"Documents\""))
        #expect(lines.contains("      e8 AXDisclosureTriangle value=\"0\" [press]"), "\(lines)")
        #expect(lines.contains("    e4 AXRow 3: e9"))
        #expect(lines.contains("      e10 AXCheckBox \"Synced\" value=\"1\" [press]"))
    }

    @Test func aLabelAndAFieldInOneCellStayApart() {
        var b = TreeBuilder()
        let table = b.add("AXTable", "Settings", frame: ScreenRect(x: 0, y: 0, width: 400, height: 100))
        let row = b.add("AXRow", parent: table)
        let cell = b.add("AXCell", parent: row)
        b.add("AXStaticText", value: "Name:", parent: cell)
        b.add("AXTextField", value: "Ada", parent: cell)
        let editing = b.add("AXCell", parent: row)
        let field = b.add("AXTextField", value: "42", parent: editing)
        let lines = ObservationRenderer(includeFrames: false).render(b.snapshot(focused: field)).split(separator: "\n").map(String.init)
        #expect(lines.contains("    e2 AXRow 1: e3=\"Name:\" e7=\"42\"[field,focused]"), "\(lines)")
        #expect(lines.contains("      e5 AXTextField value=\"Ada\""))
        #expect(!lines.contains { $0.contains("e7 AXTextField") }, "a cell's only field is told in the row's line")
    }

    /// An editable grid (a timesheet on a page, a view-based table): every cell holds a text or a text field.
    static func timesheet() -> (TreeBuilder, fields: [String]) {
        var b = TreeBuilder()
        let table = b.add("AXTable", "Hours", frame: ScreenRect(x: 0, y: 0, width: 600, height: 100))
        let rows = (0..<2).map { _ in b.add("AXRow", parent: table) }
        var cells: [[String]] = []
        for row in rows { cells.append((0..<4).map { _ in b.add("AXCell", parent: row) }) }
        b.add("AXStaticText", value: "Monday", parent: cells[0][0])
        var fields = [b.add("AXTextField", value: "8", parent: cells[0][1], actions: ["AXConfirm"])]
        fields.append(b.add("AXTextField", parent: cells[0][2], actions: ["AXConfirm"]) { $0.placeholder = "Note" })
        fields.append(b.add("AXTextField", "Overtime", parent: cells[0][3], actions: ["AXConfirm"]))
        b.add("AXStaticText", value: "Tuesday", parent: cells[1][0])
        for k in 1..<4 { fields.append(b.add("AXTextField", parent: cells[1][k], actions: ["AXConfirm"])) }
        return (b, fields)
    }

    @Test func aFieldThatIsACellsOnlyTextStandsForItUnderItsOwnRef() {
        let (b, fields) = Self.timesheet()
        let text = ObservationRenderer(includeFrames: false).render(b.snapshot())
        let lines = text.split(separator: "\n").map(String.init)
        // Typing goes to the field, not to the cell around it, so the field's ref is the one a plan must be able to name.
        #expect(lines.contains("    e2 AXRow 1: e4=\"Monday\" \(fields[0])=\"8\"[field] \(fields[1])\"Note\"[field] \(fields[2])\"Overtime\"[field]"),
                "a field's placeholder or title names it and is not taken for what it holds: \(lines)")
        #expect(lines.contains("    e3 AXRow 2: e8=\"Tuesday\" \(fields[3])..\(fields[5]) empty fields"), "\(lines)")
        #expect(!text.contains("AXTextField") && !text.contains("AXCell"))
        #expect(ObservationRenderer.mention(of: fields[0], in: text) == "\(fields[0])=\"8\"")
        for field in fields.prefix(4) { #expect(text.contains(field), "every field can be named: \(field)") }
    }

    @Test func quotesAndEmptyCellsKeepARowsTextsApart() {
        let b = Self.sheet(rows: 2, columns: 5, values: [["Apple", "", "Pear", "", "Plum"], ["see e3 \"quoted\" text", "5\" pipe", "C:\\new"]], selected: nil)
        let text = ObservationRenderer().render(b.snapshot())
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.contains("    row 1: e2=\"Apple\" e3 e4=\"Pear\" e5 e6=\"Plum\""))
        #expect(PlanScore.quoted(lines[3]) == ["Apple", "Pear", "Plum"], "readers that pair quotes get every text of the row")
        // A quote or backslash inside a cell is written as the plan language writes it, so it ends no text.
        #expect(lines.contains(#"    row 2: e7="see e3 \"quoted\" text" e8="5\" pipe" e9="C:\\new" e10 e11"#), "\(lines)")
        #expect(ObservationRenderer.mention(of: "e3", in: text) == "e3", "the cell itself, not the ref written in another cell's text")
        #expect(ObservationRenderer.mention(of: "e7", in: text) == #"e7="see e3 \"quoted\" text""#)
        #expect(ObservationRenderer.mention(of: "e8", in: text) == #"e8="5\" pipe""#)
        #expect(ObservationRenderer.mention(of: "e9", in: text) == #"e9="C:\\new""#)
    }

    /// Rows of an option list: each holds a cell with a text and a checkbox.
    static func optionRows(rowNumbers: [Int?], cellRows: [Int?]) -> TreeBuilder {
        var b = TreeBuilder()
        let table = b.add("AXTable", "Options", frame: ScreenRect(x: 0, y: 0, width: 400, height: 100))
        let rows = rowNumbers.map { n in b.add("AXRow", parent: table) { $0.row = n } }
        let cells = zip(rows, cellRows).map { row, n in b.add("AXCell", parent: row) { $0.row = n; $0.column = 0 } }
        for (i, cell) in cells.enumerated() {
            b.add("AXStaticText", value: "Option \(i)", parent: cell)
            b.add("AXCheckBox", "Enable \(i)", value: "0", parent: cell)
        }
        return b
    }

    @Test func rowsThatAllGiveTheSameNumberAreNumberedAsTheyWereRead() {
        for number in [0, -1, Int.max] {
            let lines = ObservationRenderer(includeFrames: false).render(Self.optionRows(rowNumbers: [number, number, number], cellRows: [nil, nil, nil]).snapshot())
                .split(separator: "\n").map(String.init)
            #expect(Array(lines.dropFirst(2)) == [
                "  e1 AXTable \"Options\" 3 rows × 1 columns",
                "    e2 AXRow 1: e5=\"Option 0\"",
                "      e9 AXCheckBox \"Enable 0\" value=\"0\" [press]",
                "    e3 AXRow 2: e6=\"Option 1\"",
                "      e11 AXCheckBox \"Enable 1\" value=\"0\" [press]",
                "    e4 AXRow 3: e7=\"Option 2\"",
                "      e13 AXCheckBox \"Enable 2\" value=\"0\" [press]",
            ], "row number \(number): \(lines)")
        }
    }

    @Test func aCellBelongsToTheRowItIsInWhateverNumberItGivesItself() {
        let text = ObservationRenderer(includeFrames: false).render(Self.optionRows(rowNumbers: [0, 1, 2], cellRows: [1, 2, 3]).snapshot())
        #expect(text.contains("3 rows × 1 columns"))
        for (row, cell) in [("e2 AXRow 1", "e5"), ("e3 AXRow 2", "e6"), ("e4 AXRow 3", "e7")] {
            #expect(text.components(separatedBy: row.prefix(2) + " ").count == 2, "\(row.prefix(2)) has one line")
            #expect(text.contains("\(row): \(cell)="))
        }
        for i in 0..<3 { #expect(text.contains("AXCheckBox \"Enable \(i)\"")) }
    }

    @Test func rowsWithoutANumberTakeTheOneTheirCellsAgreeOn() {
        let text = ObservationRenderer(includeFrames: false).render(Self.optionRows(rowNumbers: [nil, nil, nil], cellRows: [40, 41, 42]).snapshot())
        #expect(text.contains("e2 AXRow 41: e5=") && text.contains("e4 AXRow 43: e7="), "rows scrolled out of view are counted")
        let places = ObservationRenderer.gridPlaces(Self.optionRows(rowNumbers: [nil, nil, nil], cellRows: [nil, nil, nil]).elements)
        #expect(places["e3"]?.row == 1 && places["e6"]?.row == 1 && places["e6"]?.column == 0)
    }

    @Test func rowsOutOfViewAreCounted() {
        var s = Self.fileList().snapshot()
        s.elements[0].hiddenRows = 240
        for i in 1...3 { s.elements[i].row = 120 + i }
        let text = ObservationRenderer().render(s)
        #expect(text.contains("3 rows × 2 columns @200,100 600×400 (+240 rows out of view; scroll to reach them)"))
        #expect(text.contains("e2 AXRow 122: e5=\"Report.pdf\""), "rows keep the app's own numbers")
    }

    @Test func aRefInsideARowLineCanBeLookedUp() {
        let text = ObservationRenderer().render(Self.sheet(rows: 4, columns: 4, names: true).snapshot())
        #expect(ObservationRenderer.mention(of: "e7", in: text) == "e7\"B2\"=\"3\"")
        #expect(ObservationRenderer.mention(of: "e1", in: text)?.contains("AXTable \"Table 1\"") == true)
        #expect(ObservationRenderer.mention(of: "e10", in: text) == "e10\"A3\"")
        #expect(ObservationRenderer.mention(of: "e99", in: text) == nil)
        let list = ObservationRenderer().render(Self.fileList().snapshot())
        #expect(ObservationRenderer.mention(of: "e3", in: list)?.contains("Notes.txt") == true, "a row's ref names its whole line")
        #expect(ObservationRenderer.mention(of: "e7", in: list) == "e7=\"Notes.txt\"")
    }
}
