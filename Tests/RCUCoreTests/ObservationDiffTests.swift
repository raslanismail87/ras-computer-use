import Foundation
import Testing
@testable import RCUCore

/// What a caller is told of an app after its program ran: the changes since it last saw the app.
@Suite struct ObservationDiffTests {
    static let app = AppRef(name: "Fake", bundleId: "com.example.fake", pid: 1)
    static let main = WindowInfo(ref: "w1", title: "Main", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true, isFocused: true, windowId: 11)

    static func snap(_ id: UInt64, windows: [WindowInfo] = [main], _ elements: [UIElement], focus: String? = nil, truncated: Bool = false) -> Snapshot {
        Snapshot(id: id, app: app, windows: windows, elements: elements, focusedRef: focus, truncated: truncated, durationMs: 1)
    }

    static func lines(_ before: Snapshot, _ after: Snapshot) -> [String] {
        ObservationDiff.render(from: before, to: after)?.text.components(separatedBy: "\n") ?? ["(too many)"]
    }

    @Test func aChangedValueIsToldWithWhatItWas() {
        let before = Self.snap(1, [el("e1", "AXButton", "Add"), el("e2", "AXStaticText", "Total", value: "0")])
        let after = Self.snap(2, [el("e1", "AXButton", "Add"), el("e2", "AXStaticText", "Total", value: "36")])
        #expect(Self.lines(before, after) == ["~ e2 AXStaticText \"Total\" value=\"36\" (was value=\"0\")"])
        #expect(ObservationDiff.render(from: before, to: after)?.unchanged == false)
    }

    @Test func nothingChangedIsSaid() {
        let before = Self.snap(1, [el("e1", "AXButton", "Add")])
        // A window that moved changes every frame in it and nothing an observation says.
        var moved = el("e1", "AXButton", "Add")
        moved.frame = ScreenRect(x: 300, y: 300, width: 80, height: 24)
        let r = ObservationDiff.render(from: before, to: Self.snap(2, [moved]))
        #expect(r?.text == "no change in what the app shows" && r?.unchanged == true)
    }

    @Test func newAndGoneElementsAreListed() {
        let before = Self.snap(1, [el("e1", "AXButton", "Add"), el("e2", "AXButton", "Old")])
        let after = Self.snap(2, [el("e1", "AXButton", "Add"), el("e5", "AXTextField", "Name", value: "")])
        let lines = Self.lines(before, after)
        #expect(lines.count == 2 && lines[0].hasPrefix("+ e5 AXTextField \"Name\"") && lines[1] == "- e2 AXButton \"Old\"", "\(lines)")
    }

    @Test func aStateThatChangedIsNamed() {
        var off = el("e1", "AXButton", "Save")
        off.enabled = false
        var row = el("e2", "AXRow", value: "notes.txt")
        let before = Self.snap(1, [off, row])
        row.selected = true
        let lines = Self.lines(before, Self.snap(2, [el("e1", "AXButton", "Save"), row]))
        #expect(lines.count == 2 && lines[0].hasSuffix("(was disabled)") && lines[1].hasSuffix("(was not selected)"), "\(lines)")
        #expect(!lines[1].contains("@"), "a changed element is told without its place")
    }

    @Test func aNewWindowIsShownWhole() {
        let dialog = WindowInfo(ref: "w2", title: "Save", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 100, y: 100, width: 400, height: 200), isFocused: true, windowId: 12)
        var behind = Self.main
        behind.isFocused = false
        let before = Self.snap(1, [el("e1", "AXButton", "Add")])
        let after = Self.snap(2, windows: [dialog, behind], [el("e1", "AXButton", "Add"), el("e7", "AXTextField", "Save As", value: "Untitled", window: "w2"), el("e8", "AXButton", "Save", window: "w2")])
        let lines = Self.lines(before, after)
        #expect(lines.contains("~ window w1 \"Main\" (no longer focused)"), "\(lines)")
        #expect(lines.contains { $0.hasPrefix("+ window w2 \"Save\" focused") && $0.hasSuffix("(new)") }, "\(lines)")
        #expect(lines.contains { $0.contains("e7 AXTextField \"Save As\" value=\"Untitled\"") } && lines.contains { $0.contains("e8 AXButton \"Save\"") }, "\(lines)")
        // What is in the new window is not listed a second time as additions.
        #expect(!lines.contains { $0.hasPrefix("+ e7") })
        var focused = after
        focused.elements[1].focused = true
        focused.focusedRef = "e7"
        #expect(!Self.lines(before, focused).contains { $0.hasPrefix("focus:") }, "the new window shows where the keyboard is")
        let closed = Self.lines(after, before)
        #expect(closed.contains("- window w2 \"Save\" closed") && closed.contains("~ window w1 \"Main\" (now focused)"), "\(closed)")
        #expect(!closed.contains { $0.hasPrefix("- e7") }, "what a closed window held goes with it")
    }

    @Test func whatIsGoneIsToldByItsOutermostElement() {
        var sheet = el("e10", "AXSheet")
        sheet.childCount = 3
        var name = el("e11", "AXTextField", "Name")
        name.parentRef = "e10"
        var ok = el("e12", "AXButton", "OK")
        ok.parentRef = "e10"
        var cancel = el("e13", "AXButton", "Cancel")
        cancel.parentRef = "e10"
        let before = Self.snap(1, [el("e1", "AXButton", "Add"), sheet, name, ok, cancel])
        #expect(Self.lines(before, Self.snap(2, [el("e1", "AXButton", "Add")])) == ["- e10 AXSheet and 3 elements in it"])
    }

    @Test func anElementBuiltAnewIsToldAsOneChangedElementWithTheRefItHad() {
        var group = el("e3", "AXScrollArea")
        group.childCount = 1
        var shown = el("e4", "AXStaticText", "Last expression", value: "1 + 2")
        shown.parentRef = "e3"
        var again = el("e8", "AXScrollArea")
        again.childCount = 1
        var now = el("e9", "AXStaticText", "Last expression", value: "12 × 3")
        now.parentRef = "e8"
        let lines = Self.lines(Self.snap(1, [group, shown]), Self.snap(2, [again, now]))
        #expect(lines.count == 1 && lines[0].hasPrefix("~ e9 AXStaticText \"Last expression\" value=\"12 × 3\"")
                && lines[0].hasSuffix("(replaces e4, was value=\"1 + 2\")"), "\(lines)")
    }

    @Test func aTextBuiltAnewThatShowsTheSameIsNoNews() {
        let before = Self.snap(1, [el("e1", "AXButton", "Add"), el("e2", "AXStaticText", value: "report.rtf"), el("e3", "AXButton", "Go")])
        let after = Self.snap(2, [el("e1", "AXButton", "Add"), el("e7", "AXStaticText", value: "report.rtf"), el("e8", "AXButton", "Go")])
        // The button's new ref is told, since a caller may hold the old one; the text's is not.
        let lines = Self.lines(before, after)
        #expect(lines.count == 1 && lines[0].hasPrefix("~ e8 AXButton \"Go\"") && lines[0].hasSuffix("(replaces e3)"), "\(lines)")
        let gone = Self.lines(before, Self.snap(3, [el("e1", "AXButton", "Add"), el("e3", "AXButton", "Go")]))
        #expect(gone == ["- e2 AXStaticText \"report.rtf\""], "\(gone)")
    }

    @Test func twoOfOneNameAreNotTakenForOneAnother() {
        let before = Self.snap(1, [el("e1", "AXButton", "OK"), el("e2", "AXButton", "OK")])
        let after = Self.snap(2, [el("e5", "AXButton", "OK"), el("e6", "AXButton", "OK")])
        let lines = Self.lines(before, after)
        #expect(lines.filter { $0.hasPrefix("+ ") }.count == 2 && lines.filter { $0.hasPrefix("- ") }.count == 2, "\(lines)")
    }

    @Test func aRefThatNowNamesAnotherKindOfElementIsOneGoneAndOneNew() {
        let lines = Self.lines(Self.snap(1, [el("e2", "AXButton", "Go")]), Self.snap(2, [el("e2", "AXTextField", "Name")]))
        #expect(lines.count == 2 && lines[0].hasPrefix("+ e2 AXTextField") && lines[1] == "- e2 AXButton \"Go\"", "\(lines)")
    }

    @Test func aWindowsOwnButtonsAreNoChange() {
        func control(_ ref: String, _ role: String, _ subrole: String?, x: Double, width: Double = 16) -> UIElement {
            var e = UIElement(ref: ref, role: role, subrole: subrole, frame: ScreenRect(x: x, y: 8, width: width, height: 16), actions: ["AXPress"], depth: 1, windowRef: "w1")
            if subrole == nil { e.title = "Tile Window" }
            return e
        }
        let inactive = Self.snap(1, [control("e2", "AXButton", "AXCloseButton", x: 8), control("e3", "AXButton", "AXMinimizeButton", x: 30), control("e4", "AXButton", "AXZoomButton", x: 52)])
        let key = Self.snap(2, [control("e9", "AXMenuButton", nil, x: 8, width: 60)])
        #expect(ObservationDiff.render(from: inactive, to: key)?.unchanged == true)
    }

    @Test func whereTheKeyboardWentIsSaid() {
        var field = el("e2", "AXTextField", "Name", value: "x")
        let before = Self.snap(1, [el("e1", "AXButton", "Add"), field])
        field.focused = true
        let lines = Self.lines(before, Self.snap(2, [el("e1", "AXButton", "Add"), field], focus: "e2"))
        #expect(lines.count == 1 && lines[0].hasPrefix("focus: e2 AXTextField \"Name\""), "\(lines)")
    }

    @Test func tooManyChangesAreLeftToTheWholeObservation() {
        let many = (1...400).map { el("e\($0)", "AXButton", "Button number \($0) with a long name") }
        #expect(ObservationDiff.render(from: Self.snap(1, []), to: Self.snap(2, many), tokenBudget: 300) == nil)
        // A window of which more is new than a list can tell is shown as it is now.
        let lines = Self.lines(Self.snap(1, []), Self.snap(2, Array(many.prefix(60))))
        #expect(lines.count == 61 && lines[0].hasPrefix("~ window w1 \"Main\"") && lines[0].hasSuffix("(much of it changed; as it is now)"), "\(lines.prefix(2))")
        #expect(lines[1].hasPrefix("  e1 AXButton"), "\(lines.prefix(2))")
    }

    @Test func aTreeReadUpToALimitSaysSo() {
        let lines = Self.lines(Self.snap(1, [el("e1", "AXButton", "Add")]), Self.snap(2, [el("e1", "AXButton", "Add")], truncated: true))
        #expect(lines == ["no change in what could be read of the app",
                          "(the app's tree was read up to a limit: elements beyond it are not compared, and nothing is reported as gone)"])
        #expect(ObservationDiff.report(from: Self.snap(1, []), to: Self.snap(2, [], truncated: true))?.unchanged == false)
    }

    @Test func aCutSnapshotProvesNothingGone() {
        let before = Self.snap(1, [el("e1", "AXButton", "Add"), el("e2", "AXButton", "Save"), el("e3", "AXStaticText", "Total", value: "1")])
        // The walk stopped after the first element: the others may still be there.
        var cut = Self.snap(2, [el("e1", "AXButton", "Add")], truncated: true)
        var lines = Self.lines(before, cut)
        #expect(!lines.contains { $0.hasPrefix("- ") }, "\(lines)")
        // An app that did not answer lists no windows: none of them is closed for that.
        cut = Snapshot(id: 3, app: Self.app, windows: [], elements: [], focusedRef: nil, truncated: true, unanswered: true, durationMs: 1)
        lines = Self.lines(before, cut)
        #expect(!lines.contains { $0.hasPrefix("- ") } && lines.last?.contains("did not answer") == true, "\(lines)")
        // Against a first snapshot that was cut, nothing can be called new: the whole observation is shown instead.
        #expect(ObservationDiff.report(from: Self.snap(4, [el("e1", "AXButton", "Add")], truncated: true), to: before) == nil)
    }

    @Test func aTextThatWasClearedIsToldAlthoughItHasNoLineNow() {
        let before = Self.snap(1, [el("e1", "AXButton", "Add"), el("e2", "AXStaticText", value: "Password is too short")])
        let after = Self.snap(2, [el("e1", "AXButton", "Add"), el("e2", "AXStaticText", value: "")])
        #expect(Self.lines(before, after) == ["~ e2 AXStaticText (was value=\"Password is too short\")"])
    }

    /// A view-based table: the cell shows the text of a static text inside it.
    static func viewTable(_ texts: [(row: String, cell: String, text: String, value: String)]) -> [UIElement] {
        var out = [el("e2", "AXTable", "Files")]
        for (i, r) in texts.enumerated() {
            var row = el(r.row, "AXRow")
            row.parentRef = "e2"
            row.row = i
            var cell = el(r.cell, "AXCell")
            cell.parentRef = r.row
            cell.row = i
            cell.column = 0
            var text = el(r.text, "AXStaticText", value: r.value)
            text.parentRef = r.cell
            out += [row, cell, text]
        }
        return out
    }

    @Test func aTextInsideACellThatChangedIsTold() {
        let before = Self.snap(1, Self.viewTable([("e3", "e4", "e5", "3 items")]))
        let after = Self.snap(2, Self.viewTable([("e3", "e4", "e5", "4 items")]))
        let lines = Self.lines(before, after)
        #expect(lines.count == 1 && lines[0].hasPrefix("~ e5 AXStaticText value=\"4 items\"") && lines[0].hasSuffix("(was value=\"3 items\")"), "\(lines)")
        #expect(ObservationDiff.report(from: before, to: after)?.refs.contains("e5") == true)
    }

    @Test func aRowWithNewCellsIsTheRowItWas() {
        let before = Self.snap(1, Self.viewTable([("e3", "e4", "e5", "draft.txt"), ("e6", "e7", "e8", "notes.txt")]))
        let after = Self.snap(2, Self.viewTable([("e3", "e14", "e15", "final.txt"), ("e6", "e7", "e8", "notes.txt")]))
        let lines = Self.lines(before, after)
        #expect(lines.count == 1 && lines[0].hasPrefix("~ e3 AXRow 1: ") && lines[0].contains("final.txt") && lines[0].hasSuffix("(its cells were built anew)"), "\(lines)")
        #expect(!lines.contains { $0.hasPrefix("+ ") || $0.hasPrefix("- ") }, "the row is neither new nor are its old cells news: \(lines)")
    }

    @Test func aNewControlReplacesNoneWhileOthersOfItsNameRemain() {
        let before = Self.snap(1, [el("e1", "AXButton", "Delete"), el("e2", "AXButton", "Delete"), el("e3", "AXButton", "Delete")])
        let after = Self.snap(2, [el("e2", "AXButton", "Delete"), el("e3", "AXButton", "Delete"), el("e9", "AXButton", "Delete")])
        let lines = Self.lines(before, after)
        #expect(!lines.contains { $0.contains("replaces") }, "\(lines)")
        #expect(lines.contains { $0.hasPrefix("+ e9 AXButton") } && lines.contains("- e1 AXButton \"Delete\""), "\(lines)")
    }

    @Test func whatNoLineEverShowedIsNotReportedGone() {
        // The icon beside a row's text has no line of its own.
        var rows = Self.table(rows: [("e3", "e4", "draft.txt", false)])
        var icon = el("e9", "AXImage", "Document")
        icon.parentRef = "e4"
        rows.append(icon)
        let before = Self.snap(1, rows)
        let after = Self.snap(2, Self.table(rows: [("e3", "e4", "draft.txt", false)]))
        #expect(Self.lines(before, after) == ["no change in what the app shows"])
    }

    @Test func theReportNamesTheRefsItShows() {
        let before = Self.snap(1, [el("e1", "AXButton", "Add"), el("e2", "AXStaticText", "Total", value: "0")])
        let after = Self.snap(2, [el("e1", "AXButton", "Add"), el("e2", "AXStaticText", "Total", value: "1"), el("e5", "AXButton", "Undo")])
        let report = ObservationDiff.report(from: before, to: after)
        #expect(report?.refs == ["e2", "e5"], "\(report?.refs.sorted() ?? [])")
        let rendered = ObservationRenderer().rendered(after)
        #expect(rendered.refs == ["w1", "e1", "e2", "e5"], "\(rendered.refs.sorted())")
    }

    @Test func aDocumentReadForTheFirstTimeIsNotComparedWithNothing() {
        var other = WindowInfo(ref: "w2", title: "Other", role: "AXWindow", frame: ScreenRect(x: 50, y: 50, width: 400, height: 300), windowId: 12)
        other.walked = false
        let before = Self.snap(1, windows: [Self.main, other], [el("e1", "AXButton", "Add")])
        other.walked = true
        let after = Self.snap(2, windows: [Self.main, other], [el("e1", "AXButton", "Add"), el("e5", "AXTextArea", value: "text", window: "w2")])
        let lines = Self.lines(before, after)
        #expect(lines.first?.hasPrefix("~ window w2 \"Other\"") == true && lines.first?.hasSuffix("(its elements are listed for the first time)") == true, "\(lines)")
        #expect(lines.contains { $0.hasPrefix("  e5 AXTextArea") }, "\(lines)")
    }

    static func table(rows: [(row: String, cell: String, text: String, selected: Bool)], table: String = "e2") -> [UIElement] {
        var out = [el(table, "AXTable", "Files")]
        for (i, r) in rows.enumerated() {
            var row = el(r.row, "AXRow")
            row.parentRef = table
            row.row = i
            row.selected = r.selected
            var cell = el(r.cell, "AXCell", value: r.text)
            cell.parentRef = r.row
            cell.row = i
            cell.column = 0
            cell.selected = r.selected
            out += [row, cell]
        }
        return out
    }

    @Test func aNewRowIsWrittenAsARowUnderItsTable() {
        let before = Self.snap(1, [el("e1", "AXButton", "Add")] + Self.table(rows: [("e3", "e4", "draft.txt", false)]))
        let after = Self.snap(2, [el("e1", "AXButton", "Add")] + Self.table(rows: [("e3", "e4", "draft.txt", false), ("e7", "e8", "final.txt", false)]))
        let lines = Self.lines(before, after)
        #expect(lines.count == 2 && lines[0].hasPrefix("  e2 AXTable \"Files\" 2 rows") && lines[1] == "+   e7 AXRow 2: e8=\"final.txt\"", "\(lines)")
    }

    @Test func aRowThatWasSelectedSpeaksForItsCells() {
        let before = Self.snap(1, Self.table(rows: [("e3", "e4", "draft.txt", false), ("e7", "e8", "final.txt", true)]))
        let after = Self.snap(2, Self.table(rows: [("e3", "e4", "draft.txt", true), ("e7", "e8", "final.txt", false)]))
        let lines = Self.lines(before, after)
        #expect(lines == ["~ e3 AXRow 1 [selected]: e4=\"draft.txt\"[selected] (was not selected)", "~ e7 AXRow 2: e8=\"final.txt\" (was selected)"], "\(lines)")
    }

    @Test func controlsThatAllStoppedTakingInputAreToldTogether() {
        let names = ["Back", "View", "Group", "Share", "Tags"]
        let before = Self.snap(1, names.enumerated().map { el("e\($0 + 1)", "AXButton", $1) })
        let after = Self.snap(2, names.enumerated().map { i, name in
            var e = el("e\(i + 1)", "AXButton", name)
            e.enabled = false
            return e
        })
        #expect(Self.lines(before, after) == ["~ 5 controls are disabled now: e1 e2 e3 e4 e5"])
        #expect(Self.lines(after, before) == ["~ 5 controls are enabled now: e1 e2 e3 e4 e5"])
    }

    @Test func aRebuiltTableIsToldWithWhatItHolds() {
        let before = Self.snap(1, Self.table(rows: [("e3", "e4", "old.txt", false)]))
        let after = Self.snap(2, Self.table(rows: [("e11", "e12", "draft.txt", false), ("e13", "e14", "notes.txt", false)], table: "e10"))
        let lines = Self.lines(before, after)
        #expect(lines.count == 3 && lines[0].hasPrefix("~ e10 AXTable \"Files\" 2 rows") && lines[0].hasSuffix("(replaces e2)"), "\(lines)")
        #expect(lines[1] == "+   e11 AXRow 1: e12=\"draft.txt\"" && lines[2] == "+   e13 AXRow 2: e14=\"notes.txt\"", "\(lines)")
    }

    @Test func anotherWindowsChangesFollowItsHeader() {
        var other = WindowInfo(ref: "w2", title: "Other", role: "AXWindow", frame: ScreenRect(x: 50, y: 50, width: 400, height: 300), windowId: 12)
        let before = Self.snap(1, windows: [Self.main, other], [el("e1", "AXStaticText", "Total", value: "0"), el("e5", "AXStaticText", "Free", value: "10 GB", window: "w2")])
        let after = Self.snap(2, windows: [Self.main, other], [el("e1", "AXStaticText", "Total", value: "1"), el("e5", "AXStaticText", "Free", value: "9 GB", window: "w2")])
        let lines = Self.lines(before, after)
        #expect(lines.count == 3 && lines[0].hasPrefix("~ e1 ") && lines[1] == "in window w2 \"Other\":" && lines[2].hasPrefix("~ e5 "), "\(lines)")
        // A document listed by its header alone tells nothing of what it holds.
        other.walked = false
        let unread = Self.snap(3, windows: [Self.main, other], [el("e1", "AXStaticText", "Total", value: "1")])
        #expect(Self.lines(after, unread) == ["no change in what the app shows"])
    }
}
