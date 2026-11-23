import Foundation
import Testing
@testable import RCUCore

@Suite struct CellIdentityTests {
    static func cell(_ ref: String, _ title: String?, row: Int, column: Int, parent: String, children: Int = 0) -> UIElement {
        var e = UIElement(ref: ref, role: "AXCell", title: title, frame: ScreenRect(x: 200 + Double(column) * 120, y: 100 + Double(row) * 25, width: 120, height: 25),
                          depth: 3, parentRef: parent, windowRef: "w1", childCount: children)
        e.row = row
        e.column = column
        return e
    }

    static func rowElement(_ ref: String, _ index: Int) -> UIElement {
        var e = UIElement(ref: ref, role: "AXRow", title: "\(index + 1)", frame: ScreenRect(x: 200, y: 100 + Double(index) * 25, width: 600, height: 25),
                          depth: 2, parentRef: "e1", windowRef: "w1", childCount: 2)
        e.row = index
        return e
    }

    static let table = UIElement(ref: "e1", role: "AXTable", title: "Table 1", frame: ScreenRect(x: 200, y: 100, width: 600, height: 400),
                                 depth: 1, windowRef: "w1", childCount: 3)

    /// Rows 0 to 3 with cells in columns 0 and 1; `b` is what column 1 shows in rows 1 to 3.
    static func sheet(_ b: [String?], first: Int = 10, id: UInt64 = 1, editing: (row: Int, text: String)? = nil) -> Snapshot {
        var els = [table]
        var n = first
        for r in 0..<4 {
            let row = "e\(n)"
            n += 1
            els.append(rowElement(row, r))
            els.append(cell("e\(n)", "Item \(r)", row: r, column: 0, parent: row))
            n += 1
            if let editing, editing.row == r {
                let host = "e\(n)"
                els.append(cell(host, "\(editing.text), edited", row: r, column: 1, parent: row, children: 1))
                var editor = UIElement(ref: "e\(n + 1)", role: "AXTextArea", value: editing.text, frame: ScreenRect(x: 320, y: 100 + Double(r) * 25, width: 119, height: 24),
                                       focused: true, depth: 4, parentRef: host, windowRef: "w1")
                editor.description = ""
                els.append(editor)
                n += 2
            } else {
                els.append(cell("e\(n)", r == 0 ? "B" : b[r - 1], row: r, column: 1, parent: row))
                n += 1
            }
        }
        var s = snap(els, id: id)
        s.focusedRef = els.first(where: \.focused)?.ref
        return s
    }

    static func ref(row: Int, column: Int, in s: Snapshot) -> String {
        s.elements.first { $0.role == "AXCell" && $0.row == row && $0.column == column }!.ref
    }

    @Test func aCellIsFoundByItsPlaceAfterWhatItShowsChanged() throws {
        let before = Self.sheet(["x", "x", nil])
        let b2 = Self.ref(row: 1, column: 1, in: before)
        let fp = Resolver.fingerprint(of: before.element(b2)!, in: before)
        #expect(fp.row == 1 && fp.column == 1 && fp.item == nil)
        let after = Self.sheet(["4", "5", "6"], first: 40, id: 2)
        #expect(Resolver.find(fp, in: after)?.ref == Self.ref(row: 1, column: 1, in: after))
        // The empty cell is found again too.
        let b4 = Resolver.fingerprint(of: before.element(Self.ref(row: 3, column: 1, in: before))!, in: before)
        #expect(Resolver.find(b4, in: after)?.ref == Self.ref(row: 3, column: 1, in: after))
        // A cell repeated in an edited row has one identity, whatever it showed.
        #expect(TaskEngine.identity(before.element(b2)!, in: before) == TaskEngine.identity(after.element(Self.ref(row: 1, column: 1, in: after))!, in: after))
    }

    @Test func aCellWhoseTextLiesInsideItIsNamedByThatText() {
        var file = Self.cell("e5", nil, row: 2, column: 0, parent: "e4", children: 2)
        file.title = nil
        #expect(!Resolver.isGridCell(file))
        var titled = Self.cell("e7", "Safari", row: 2, column: 1, parent: "e4", children: 2)
        titled.title = "Safari"
        #expect(!Resolver.isGridCell(titled), "a list cell with a title and its own content inside")
        let s = snap([file, UIElement(ref: "e6", role: "AXTextField", value: "Report.pdf", depth: 4, parentRef: "e5", windowRef: "w1")])
        let fp = Resolver.fingerprint(of: file, in: s)
        #expect(fp.row == nil && fp.column == nil)
    }

    @Test func aValueCheckReadsWhatACellsTitleShows() {
        let s = Self.sheet(["4", "1,25", "12, Formula result"])
        func value(_ row: Int, _ v: String) -> Bool {
            WaitHub.evaluateElements(.valueEquals(Target(ref: Self.ref(row: row, column: 1, in: s)), v), s)
        }
        #expect(value(1, "4") && !value(1, "5"))
        #expect(value(2, "1,25") && !value(2, "1"))
        #expect(value(3, "12"))
    }

    @Test func anEditInProgressIsNotWhatTheTableHolds() {
        let s = Self.sheet(["4", "5", nil], editing: (row: 3, text: "6"))
        let host = Self.ref(row: 3, column: 1, in: s)
        let editor = s.focusedRef!
        #expect(!WaitHub.evaluateElements(.valueEquals(Target(ref: host), "6"), s))
        #expect(!WaitHub.evaluateElements(.contains(Target(ref: "e1"), "6"), s))
        #expect(!WaitHub.evaluateElements(.contains(Target(ref: "w1"), "6"), s))
        #expect(WaitHub.evaluateElements(.contains(Target(ref: "e1"), "5"), s))
        // The editor itself shows what was typed into it.
        #expect(WaitHub.evaluateElements(.contains(Target(ref: editor), "6"), s))
        let committed = Self.sheet(["4", "5", "6"], id: 2)
        #expect(WaitHub.evaluateElements(.valueEquals(Target(ref: Self.ref(row: 3, column: 1, in: committed)), "6"), committed))
        #expect(WaitHub.evaluateElements(.contains(Target(ref: "e1"), "6"), committed))
    }

    @Test func aFocusedFieldOutsideATableIsNoEditInProgress() {
        var field = UIElement(ref: "e2", role: "AXTextField", value: "6", focused: true, depth: 1, windowRef: "w1")
        field.frame = ScreenRect(x: 10, y: 10, width: 100, height: 20)
        var s = snap([field])
        s.focusedRef = "e2"
        #expect(WaitHub.uncommitted(s).isEmpty)
        #expect(WaitHub.evaluateElements(.contains(Target(ref: "w1"), "6"), s))
    }

    @Test func aReplanNamesACellByItsRefInTheScreenItReads() {
        let before = Self.sheet(["x", "x", nil])
        let after = Self.sheet(["4", "5", nil], first: 40, id: 2)
        let b2 = Self.ref(row: 1, column: 1, in: before)
        let named = TaskEngine.named(Target(ref: b2), in: before, now: after)
        #expect(named.ref == Self.ref(row: 1, column: 1, in: after) && named.label == nil)
        // Other elements are told by role and name.
        let button = snap([el("e3", "AXButton", "Save")])
        let told = TaskEngine.named(Target(ref: "e3"), in: button, now: after)
        #expect(told.role == "AXButton" && told.label == "Save" && told.ref == nil)
    }

    static let observation = """
        app: Numbers
        window w1 "Budget" focused main @234,33 1260×1020
          e98 AXTable "Table 1, 4 rows, 3 columns" 4 rows × 3 columns @272,169 863×593
            e129 AXRow 1 "1": e160="Name" e161="Count" e162="Note"
            e130 AXRow 2 "2": e167="Item 1, Header cell" e168="x" e169="a"
            e131 AXRow 3 "3": e174="Item 2, Header cell" e175 e176
            e132 AXRow 4 "4": e181="Item 3, Header cell" e182..e183 empty
          e300 AXTextField "Search" value="" @10,10 100×20
        """

    @Test func typingThatLeavesACellUncommittedIsSentBack() throws {
        let goal = "Enter 4, 5 and 6 into column B"
        func gap(_ program: String, _ obs: String = Self.observation) throws -> Int? {
            let p = try PlanDSL.parse(program)
            return PlanScore.gaps(p, goal: goal, observation: obs).compactMap { if case .uncommittedCell(let s) = $0 { return s }; return nil }.first
        }
        #expect(try gap("1 click e168\n2 type \"4\\n5\\n6\"\ndone: value e168 \"4\"") == 2)
        #expect(try gap("1 click e168\n2 type \"4\\n5\\n6\\n\"\ndone: value e168 \"4\"") == nil)
        #expect(try gap("1 click e168\n2 type \"4\\n5\\n6\"\n3 key return\ndone: value e168 \"4\"") == nil)
        #expect(try gap("1 click e168\n2 type \"4\"\n3 click e175\n4 type \"5\\n\"\ndone: value e168 \"4\"") == nil, "a click on another cell commits")
        #expect(try gap("1 type e182 \"7\"\ndone: value e182 \"7\"") == 1, "a cell of an empty range")
        #expect(try gap("1 click e175\n2 key down\n3 type \"7\"\ndone: contains e98 \"7\"") == 3, "arrows keep the selection in the table")
        // A text field outside the table, and a cell that is a field, take text as it is typed.
        #expect(try gap("1 click e300\n2 type \"report\"\ndone: value e300 \"report\"") == nil)
        let field = Self.observation.replacingOccurrences(of: "e182..e183 empty", with: "e343\"6, edited\"=\"6\"[field,focused] e183")
        #expect(try gap("1 type e343 \"7\"\ndone: value e343 \"7\"", field) == nil)
        #expect(PlanScore.cellRefs(Self.observation) == ["e160", "e161", "e162", "e167", "e168", "e169", "e174", "e175", "e176", "e181", "e182", "e183"])
    }
}
