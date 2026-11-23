import ApplicationServices
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

/// A synthetic accessibility tree: nodes are numbers, and every read is counted.
final class FakeAXTree: AXSource {
    var windowNodes: [Int] = []
    var focusedWindowNode: Int?
    var mainWindowNode: Int?
    var focusedNode: Int?
    var windowRecords: [Int: AXWindowRecord] = [:]
    var windowChildren: [Int: [Int]] = [:]
    var records: [Int: AXRecord<Int>] = [:]
    var actionNames: [Int: [String]] = [:]
    var rowsInView: [Int: (children: [Int], hidden: Int)] = [:]
    /// The app does not answer when asked for its windows, or for the children of these windows.
    var windowListStalls = false
    var stalledWindows: Set<Int> = []
    private(set) var read: [Int] = []
    private(set) var singleReads: [Int] = []
    private(set) var actionReads: [Int] = []
    private(set) var childListReads = 0
    private(set) var focusReads = 0

    func windows() -> [Int]? { windowListStalls ? nil : windowNodes }
    func focusedWindow(among windows: [Int]) -> Int? { focusedWindowNode }
    func mainWindow() -> Int? { mainWindowNode }
    func focusedElement() -> Int? {
        focusReads += 1
        return focusedNode
    }
    func window(_ node: Int) -> AXWindowRecord { windowRecords[node] ?? AXWindowRecord() }
    func children(ofWindow node: Int) -> [Int]? {
        childListReads += 1
        return stalledWindows.contains(node) ? nil : windowChildren[node] ?? []
    }
    func read(_ nodes: [Int]) -> [AXRecord<Int>] {
        read.append(contentsOf: nodes)
        return nodes.map { records[$0] ?? AXRecord() }
    }
    func single(_ node: Int) -> AXRecord<Int>? {
        singleReads.append(node)
        guard var r = records[node], r.answered else { return nil }
        r.parent = records.first { $0.value.children.contains(node) }?.key ?? windowChildren.first { $0.value.contains(node) }?.key
        r.children = []
        return r
    }
    func actions(_ nodes: [Int]) -> [[String]] {
        actionReads.append(contentsOf: nodes)
        return nodes.map { actionNames[$0] ?? [] }
    }
    func rowsInView(of node: Int, role: String, children: Int) -> (children: [Int], hidden: Int)? { rowsInView[node] }

    @discardableResult
    func window(_ node: Int, _ title: String, subrole: String? = "AXStandardWindow", children: [Int] = []) -> FakeAXTree {
        windowNodes.append(node)
        windowRecords[node] = AXWindowRecord(title: title, role: "AXWindow", subrole: subrole,
                                             frame: ScreenRect(x: 0, y: 0, width: 1000, height: 800), windowId: UInt32(node))
        windowChildren[node] = children
        return self
    }

    @discardableResult
    func add(_ node: Int, _ role: String, title: String? = nil, value: String? = nil, children: [Int] = [],
             _ more: (inout AXRecord<Int>) -> Void = { _ in }) -> FakeAXTree {
        var r = AXRecord<Int>()
        r.role = role
        r.title = title
        r.value = value
        r.children = children
        more(&r)
        records[node] = r
        return self
    }

    func snapshot(_ options: SnapshotOptions = SnapshotOptions()) -> (snapshot: Snapshot, registry: [String: Int]) {
        AXSnapshotter.walk(self, app: AppRef(name: "Fake", bundleId: "com.example.fake", pid: 1), id: 1, options: options)
    }
}

@Suite struct SnapshotWalkTests {
    /// A document in front, a second document behind it, and an inspector panel.
    static func threeWindows() -> FakeAXTree {
        let t = FakeAXTree()
        t.window(100, "Budget", children: [1, 2])
        t.window(200, "Notes", children: [3])
        t.window(300, "Inspector", subrole: "AXFloatingWindow", children: [4])
        t.focusedWindowNode = 100
        t.mainWindowNode = 100
        t.add(1, "AXButton", title: "Add").add(2, "AXTextArea", value: "Hello")
        t.add(3, "AXTextArea", value: "Other")
        t.add(4, "AXCheckBox", title: "Bold")
        return t
    }

    @Test func aWindowsOnlySnapshotListsEveryWindowAndReadsNothingBelowThem() {
        let t = Self.threeWindows()
        let s = t.snapshot(SnapshotOptions(allWindows: true, maxElements: 0)).snapshot
        #expect(s.windows.map(\.title) == ["Budget", "Notes", "Inspector"])
        #expect(s.windows.map(\.ref) == ["w1", "w2", "w3"])
        #expect(s.elements.isEmpty && !s.truncated)
        #expect(t.read.isEmpty && t.childListReads == 0 && t.focusReads == 0, "listing windows costs no element read")
    }

    @Test func theFocusedWindowComesFirstAndAloneWhenOnlyItIsAsked() {
        let t = Self.threeWindows()
        t.focusedWindowNode = 300
        let all = t.snapshot().snapshot
        #expect(all.windows.map(\.title) == ["Inspector", "Budget", "Notes"])
        #expect(all.windows[0].isFocused && all.windows[1].isMain)
        let one = t.snapshot(SnapshotOptions(allWindows: false)).snapshot
        #expect(one.windows.map(\.title) == ["Inspector"])
        #expect(one.elements.map(\.role) == ["AXCheckBox"])
    }

    @Test func otherDocumentsAreListedButReadOnlyOnRequest() {
        let t = Self.threeWindows()
        let s = t.snapshot().snapshot
        #expect(s.windows.map(\.walked) == [true, false, true], "the document in front and the panel are read, the document behind is not")
        #expect(s.elements.map(\.windowRef) == ["w1", "w1", "w3"])
        #expect(!t.read.contains(3))
        let everything = Self.threeWindows().snapshot(SnapshotOptions(walkAllWindows: true)).snapshot
        #expect(everything.windows.allSatisfy { $0.walked })
        #expect(everything.elements.contains { $0.windowRef == "w2" && $0.value == "Other" })
    }

    @Test func aDialogAndTheMainWindowBehindItAreBothRead() {
        let t = FakeAXTree()
        t.window(100, "Doc", children: [1]).window(200, "", subrole: "AXDialog", children: [2]).window(300, "Other", children: [3])
        t.focusedWindowNode = 200
        t.mainWindowNode = 100
        t.add(1, "AXTextArea", value: "Text").add(2, "AXButton", title: "OK").add(3, "AXTextArea", value: "More")
        let s = t.snapshot().snapshot
        #expect(s.windows.map(\.subrole) == ["AXDialog", "AXStandardWindow", "AXStandardWindow"])
        #expect(s.windows.map(\.walked) == [true, true, false])
    }

    @Test func withoutAFocusedOrMainWindowEveryWindowIsRead() {
        let t = Self.threeWindows()
        t.focusedWindowNode = nil
        t.mainWindowNode = nil
        #expect(t.snapshot().snapshot.windows.allSatisfy { $0.walked })
    }

    @Test func aTruncatedSnapshotKeepsTheFocusedElementAndListsEveryWindow() {
        let t = FakeAXTree()
        t.window(100, "Page", children: Array(1...10)).window(200, "Panel", subrole: "AXFloatingWindow", children: [50])
        t.focusedWindowNode = 100
        t.mainWindowNode = 100
        for i in 1...10 { t.add(i, "AXLink", title: "Link \(i)", children: i == 10 ? [20] : []) }
        t.add(20, "AXTextField", value: "typed").add(50, "AXButton", title: "Close")
        t.focusedNode = 20
        let (s, registry) = t.snapshot(SnapshotOptions(maxElements: 4))
        #expect(s.truncated)
        #expect(s.windows.map(\.title) == ["Page", "Panel"], "a tree cut short still lists the windows after it")
        #expect(s.windows.map(\.walked) == [true, false])
        #expect(s.elements.count == 5, "four elements of the tree and the focused one")
        let focused = s.focusedRef.flatMap { s.element($0) }
        #expect(focused?.role == "AXTextField" && focused?.value == "typed" && focused?.focused == true && focused?.windowRef == "w1")
        #expect(s.focusedRef.flatMap { registry[$0] } == 20)
    }

    @Test func aFocusedElementBeyondTheCutStaysInTheSheetItIsIn() {
        let t = FakeAXTree()
        t.window(100, "Untitled", children: Array(1...8) + [9])
        t.focusedWindowNode = 100
        t.mainWindowNode = 100
        for i in 1...8 { t.add(i, "AXButton", title: "Tool \(i)") }
        t.add(9, "AXSheet", children: [20, 21]).add(20, "AXGroup", children: [30]).add(21, "AXButton", title: "Save")
        t.add(30, "AXTextField", value: "Untitled")
        t.focusedNode = 30
        // The sheet is read; the group in it and the field in that group lie beyond the limit.
        let (s, registry) = t.snapshot(SnapshotOptions(maxElements: 9))
        #expect(s.truncated && s.elements.count == 10)
        let sheet = s.elements.first { $0.role == "AXSheet" }
        let field = s.focusedRef.flatMap { s.element($0) }
        #expect(field?.role == "AXTextField" && field?.parentRef == sheet?.ref && field?.windowRef == "w1" && field?.depth == 2)
        #expect(s.focusedRef.flatMap { registry[$0] } == 30)
        #expect(t.singleReads == [30, 20], "one read of the field, one of each parent the snapshot does not hold")
        #expect(!Resolver.blockedBySheet(s).contains(field?.ref ?? ""), "a field in the sheet is not behind it")
        #expect(field?.nearbyLabel == nil, "a window read in part does not name a field as its only one")
        let text = ObservationRenderer(tokenBudget: 60, includeFrames: false).render(s)
        #expect(text.contains("AXTextField value=\"Untitled\" [focused"), "the field in the sheet is kept before the tools behind it: \(text)")
    }

    @Test func aFocusedEditorHasTheSameRefWhetherOtherWindowsAreReadOrNot() {
        let t = FakeAXTree()
        t.window(100, "Files", children: [1, 2]).window(200, "Notes", children: [3, 4])
        t.focusedWindowNode = 100
        t.add(1, "AXOutline").add(2, "AXButton", title: "Share").add(3, "AXTextArea", value: "notes").add(4, "AXButton", title: "Done")
        t.add(40, "AXTextField", value: "New name")
        t.focusedNode = 40
        let focusedOnly = t.snapshot(SnapshotOptions(allWindows: false)).snapshot
        let every = t.snapshot(SnapshotOptions(walkAllWindows: true)).snapshot
        #expect(focusedOnly.focusedRef != nil && focusedOnly.focusedRef == every.focusedRef, "\(focusedOnly.focusedRef ?? "-") \(every.focusedRef ?? "-")")
        #expect(every.elements.filter { $0.focused }.count == 1)
        // The other window's elements follow the editor, as they follow the focused window's own elements.
        #expect(every.elements.first { $0.label == "Done" }.map { $0.ref } == "e5", "\(every.elements.map { "\($0.ref) \($0.role)" })")
    }

    @Test func aFocusedEditorThatIsInNothingGoesToTheFocusedWindow() {
        let t = FakeAXTree()
        t.window(100, "Files", children: [1]).window(200, "Inspector", subrole: "AXFloatingWindow", children: [2])
        t.focusedWindowNode = 100
        t.add(1, "AXOutline").add(2, "AXCheckBox", title: "Bold").add(40, "AXTextField", value: "New name")
        t.focusedNode = 40
        let s = t.snapshot().snapshot
        let editor = s.focusedRef.flatMap { s.element($0) }
        #expect(editor?.value == "New name" && editor?.parentRef == nil && editor?.windowRef == "w1" && editor?.depth == 1)
        t.add(40, "AXTextField") { $0.answered = false }
        #expect(t.snapshot().snapshot.focusedRef == nil, "an element that does not answer is not listed as an unknown one")
    }

    @Test func whatDidNotAnswerInTimeLeavesTheSnapshotIncomplete() {
        #expect(!Self.threeWindows().snapshot().snapshot.truncated)
        let silentApp = Self.threeWindows()
        silentApp.windowListStalls = true
        silentApp.focusedWindowNode = nil
        silentApp.mainWindowNode = nil
        let none = silentApp.snapshot(SnapshotOptions(allWindows: true, maxElements: 0)).snapshot
        #expect(none.windows.isEmpty && none.truncated, "no window listed is no proof that none is open")

        let silentWindow = Self.threeWindows()
        silentWindow.stalledWindows = [100]
        let empty = silentWindow.snapshot().snapshot
        #expect(empty.truncated && empty.unanswered && empty.windows.map(\.title) == ["Budget", "Notes", "Inspector"],
                "every window is still listed")
        #expect(empty.elements.isEmpty && silentWindow.childListReads == 1, "a busy app is asked for no other window's elements")

        let silentElement = Self.threeWindows()
        silentElement.add(2, "AXUnknown") {
            $0.answered = false
            $0.stalled = true
        }
        let partial = silentElement.snapshot().snapshot
        #expect(partial.truncated && partial.unanswered && partial.elements.map(\.role) == ["AXButton", "AXUnknown"],
                "the panel is not asked for its elements once the document did not answer")
        #expect(ObservationRenderer().render(partial).contains("tree truncated: the app did not answer in time"))

        let silentHeader = Self.threeWindows()
        silentHeader.windowRecords[200] = AXWindowRecord(stalled: true)
        let unnamed = silentHeader.snapshot(SnapshotOptions(allWindows: true, maxElements: 0)).snapshot
        #expect(unnamed.windows.map(\.title) == ["Budget", "", "Inspector"] && unnamed.truncated, "a window whose name is unknown may be the one waited for")

        let gone = Self.threeWindows()
        gone.add(2, "AXUnknown") { $0.answered = false }
        #expect(!gone.snapshot().snapshot.truncated, "an element that is gone is rightly absent")
    }

    @Test func onlyAWaitedOutTimeoutCountsAsNotAnswering() {
        #expect(AX.stalled(.cannotComplete, after: Double(AX.messagingTimeout)))
        #expect(!AX.stalled(.cannotComplete, after: 0.002), "an app that has quit refuses at once")
        #expect(!AX.stalled(.invalidUIElement, after: 1) && !AX.stalled(.success, after: 1))
    }

    @Test func aLevelIsCutToWhatStillFitsBeforeItIsRead() {
        let t = FakeAXTree()
        t.window(100, "Page", children: Array(1...200))
        t.focusedWindowNode = 100
        for i in 1...200 { t.add(i, "AXStaticText", value: "Line \(i)") }
        let s = t.snapshot(SnapshotOptions(maxElements: 30)).snapshot
        #expect(s.elements.count == 30 && s.truncated)
        #expect(t.read.count == 30, "the 170 elements beyond the limit are never fetched")
    }

    @Test func longValuesAreKeptWhole() {
        let long = String(repeating: "word ", count: 600)
        let t = FakeAXTree()
        t.window(100, "Doc", children: [1])
        t.focusedWindowNode = 100
        t.add(1, "AXTextArea", value: long)
        #expect(t.snapshot().snapshot.elements[0].value == long, "3000 characters stay as they are")
        t.add(1, "AXTextArea", value: String(repeating: "x", count: AXSnapshotter.valueCap + 50))
        let capped = t.snapshot().snapshot.elements[0].value ?? ""
        #expect(capped.count == AXSnapshotter.valueCap + 1 && capped.hasSuffix("…"))
        let line = ObservationRenderer().render(Self.threeWindowsSnapshot(value: long))
        #expect(line.contains("value=\"" + String(long.prefix(80)).replacingOccurrences(of: "\n", with: " ") + "…\""), "text for a planner is clipped on rendering")
    }

    static func threeWindowsSnapshot(value: String) -> Snapshot {
        let t = threeWindows()
        t.add(2, "AXTextArea", value: value)
        return t.snapshot().snapshot
    }

    @Test func refsAreNumberedLevelByLevel() {
        let t = FakeAXTree()
        t.window(100, "Doc", children: [1, 2])
        t.focusedWindowNode = 100
        t.add(1, "AXGroup", children: [3, 4]).add(2, "AXGroup", children: [5])
        t.add(3, "AXButton", title: "A").add(4, "AXButton", title: "B").add(5, "AXButton", title: "C")
        let s = t.snapshot().snapshot
        #expect(s.elements.map(\.ref) == ["e1", "e2", "e3", "e4", "e5"])
        #expect(s.elements.map(\.parentRef) == [nil, nil, "e1", "e1", "e2"])
        #expect(s.elements.map(\.depth) == [1, 1, 2, 2, 2])
    }

    @Test func actionsAreReadOnlyWhereTheRoleDoesNotTellThem() {
        let t = FakeAXTree()
        t.window(100, "Editor", children: [1, 2, 3, 4, 5, 7, 8])
        t.focusedWindowNode = 100
        t.add(1, "AXButton", title: "Brush")
        t.add(2, "AXUnknown")
        t.add(3, "AXGroup", children: [6])
        t.add(4, "AXImage")
        t.add(5, "AXComboBox", title: "Font")
        t.add(6, "AXStaticText", value: "Layers")
        t.add(7, "AXLink", title: "Help").add(8, "AXCell", value: "12")
        t.actionNames = [2: ["AXPress", "AXShowMenu"], 4: ["AXShowMenu", "AXScrollToVisible"], 5: ["AXConfirm", "AXShowMenu"]]
        let s = t.snapshot().snapshot
        #expect(Set(t.actionReads) == [2, 4, 5], "a button's actions are known, a group with children is a container, links and cells come by the hundred")
        #expect(s.elements[0].actions == ["AXPress"])
        #expect(AXSnapshotter.element(AXRecord<Int>(role: "AXMenuButton"), ref: "e1").actions == ["AXPress", "AXShowMenu"],
                "a menu button opens its menu like a pop-up button does")
        #expect(s.elements[5].actions == ["AXPress"] && s.elements[6].actions.isEmpty && s.elements[6].isInteractive)
        #expect(s.elements[1].actions == ["AXPress", "AXShowMenu"] && s.elements[1].isInteractive, "a custom control that can be pressed")
        #expect(s.elements[3].actions == ["AXShowMenu", "AXScrollToVisible"] && !s.elements[3].isInteractive,
                "a context menu and scrolling into view make no control of an image")
    }

    @Test func anElementThatDidNotAnswerIsAskedNothingMore() {
        let t = FakeAXTree()
        t.window(100, "Busy", children: [1, 2])
        t.focusedWindowNode = 100
        t.add(1, "AXUnknown") { $0.answered = false }
        t.add(2, "AXUnknown")
        let s = t.snapshot().snapshot
        #expect(s.elements.map(\.role) == ["AXUnknown", "AXUnknown"])
        #expect(t.actionReads == [2], "a second read of a silent element would wait out the same timeout")
    }

    @Test func aTooltipNamesAControlThatHasNoOtherName() {
        let t = FakeAXTree()
        t.window(100, "Editor", children: [1, 2, 3, 4])
        t.focusedWindowNode = 100
        t.add(1, "AXButton") { $0.help = "Freehand Brush Tool" }
        t.add(2, "AXButton", title: "Fill") { $0.help = "Fill a contiguous area" }
        t.add(3, "AXStaticText", value: "Opacity:") { $0.help = "How opaque the brush is" }
        t.add(4, "AXSlider", value: "50") {
            $0.help = "Drag to change"
            $0.minValue = 0
            $0.maxValue = 100
            $0.orientation = "horizontal"
        }
        let s = t.snapshot().snapshot
        #expect(s.elements[0].label == "Freehand Brush Tool" && s.elements[0].names.contains("Freehand Brush Tool"))
        #expect(s.elements[1].help == nil && s.elements[1].label == "Fill")
        #expect(s.elements[2].help == nil, "a text names itself")
        #expect(s.elements[3].label == "Opacity:" && s.elements[3].nearbyLabel == "Opacity:", "the text beside a control names it before its tooltip does")
        #expect(s.elements[3].minValue == 0 && s.elements[3].maxValue == 100 && s.elements[3].orientation == "horizontal")
        let text = ObservationRenderer().render(s)
        #expect(text.contains("e1 AXButton \"Freehand Brush Tool\"(tip) [press]"))
        #expect(text.contains("e4 AXSlider \"Opacity:\"(label) value=\"50\" range 0..100 horizontal [inc,dec]"))
    }

    @Test func placeholdersAndCellIndexesComeWithTheBatchedRead() {
        let t = FakeAXTree()
        t.window(100, "Sheet", children: [1, 2])
        t.focusedWindowNode = 100
        t.add(1, "AXTextField") { $0.placeholder = "Search" }
        t.add(2, "AXTable", title: "Table 1", children: [3, 4, 5]) { $0.selectedCells = [5] }
        t.add(3, "AXRow", children: []) { $0.index = 7 }
        t.add(4, "AXCell", value: "a") {
            $0.rowStart = 0
            $0.columnStart = 1
        }
        t.add(5, "AXCell", value: "b") {
            $0.rowStart = 1
            $0.columnStart = 1
        }
        let s = t.snapshot().snapshot
        #expect(s.elements[0].placeholder == "Search" && s.elements[0].label == "Search")
        #expect(s.elements[2].row == 7 && s.elements[2].column == nil, "a row carries its own index")
        #expect(s.elements[3].row == 0 && s.elements[3].column == 1 && !s.elements[3].selected)
        #expect(s.elements[4].row == 1 && s.elements[4].selected, "the table names its selected cells")
    }

    @Test func cellsWithoutIndexesGetThemFromTheirRowsOrTheirPlaceOnScreen() {
        let t = FakeAXTree()
        t.window(100, "Tables", children: [1, 2])
        t.focusedWindowNode = 100
        // A list: rows hold the cells, nothing is numbered.
        t.add(1, "AXTable", title: "Files", children: [10, 11])
        t.add(10, "AXRow", children: [20, 21]).add(11, "AXRow", children: [22, 23])
        for i in 20...23 { t.add(i, "AXCell", value: "c\(i)") }
        // A sheet: bare cells, told apart only by where they are.
        t.add(2, "AXTable", title: "Sheet", children: [30, 31, 32, 33])
        for (k, i) in (30...33).enumerated() {
            t.add(i, "AXCell", value: "s\(k)") { $0.frame = ScreenRect(x: 100 + Double(k % 2) * 80, y: 300 + Double(k / 2) * 22, width: 80, height: 22) }
        }
        let s = t.snapshot().snapshot
        func place(_ value: String) -> [Int?] { s.elements.first { $0.value == value }.map { [$0.row, $0.column] } ?? [] }
        #expect(s.elements.filter { $0.role == "AXRow" }.map(\.row) == [0, 1])
        #expect(place("c20") == [0, 0] && place("c21") == [0, 1] && place("c22") == [1, 0] && place("c23") == [1, 1])
        #expect(place("s0") == [0, 0] && place("s1") == [0, 1] && place("s2") == [1, 0] && place("s3") == [1, 1])
        let text = ObservationRenderer(includeFrames: false).render(s)
        #expect(text.contains("AXTable \"Sheet\" 2 rows × 2 columns") && text.contains("row 2: e7=\"s2\" e8=\"s3\""), "\(text)")
    }

    @Test func aLongCollectionIsWalkedThroughItsVisibleRows() {
        let t = FakeAXTree()
        t.window(100, "Files", children: [1])
        t.focusedWindowNode = 100
        t.add(1, "AXOutline", children: Array(10..<110))
        for i in 10..<110 { t.add(i, "AXRow", title: "Row \(i)") }
        t.rowsInView[1] = (Array(10..<20), 90)
        let s = t.snapshot().snapshot
        #expect(s.elements.count == 11 && s.elements[0].hiddenRows == 90 && s.elements[0].childCount == 10)
    }

    @Test func aSingleReadMergesIntoTheSnapshotsElement() {
        var known = UIElement(ref: "e7", role: "AXTextField", value: "old", actions: ["AXConfirm"], depth: 3, parentRef: "e2", windowRef: "w1",
                              nearbyLabel: "Name:", rowLabel: "Name:", childCount: 0)
        known.visibleText = "caption"
        var r = AXRecord<Int>()
        r.role = "AXTextField"
        r.value = "new"
        r.focused = true
        r.frame = ScreenRect(x: 10, y: 20, width: 100, height: 22)
        let fresh = AXSnapshotter.element(r, ref: "e7")
        #expect(fresh.value == "new" && fresh.focused && fresh.actions == ["AXConfirm"] && fresh.parentRef == nil)
        let merged = known.refreshed(from: fresh)
        #expect(merged.value == "new" && merged.focused && merged.frame == r.frame)
        #expect(merged.parentRef == "e2" && merged.depth == 3 && merged.windowRef == "w1" && merged.nearbyLabel == "Name:"
                && merged.rowLabel == "Name:" && merged.visibleText == "caption" && merged.label == "Name:")
    }

    /// A sheet whose cells are placed by where they are and whose selection only the table tells.
    static func sheetOfBareCells() -> FakeAXTree {
        let t = FakeAXTree()
        t.window(100, "Sheet", children: [1])
        t.focusedWindowNode = 100
        t.add(1, "AXTable", title: "Table 1", children: [10, 11, 12, 13]) { $0.selectedCells = [11] }
        for (k, i) in (10...13).enumerated() {
            t.add(i, "AXCell", value: "v\(k)") { $0.frame = ScreenRect(x: 100 + Double(k % 2) * 80, y: 300 + Double(k / 2) * 22, width: 80, height: 22) }
        }
        return t
    }

    @Test func aSingleReadOfACellAgreesWithTheSnapshot() {
        let t = Self.sheetOfBareCells()
        let (s, registry) = t.snapshot()
        let cell = s.elements.first { $0.value == "v1" }!
        #expect(cell.selected && cell.row == 0 && cell.column == 1)
        let fresh = AXSnapshotter.read(registry[cell.ref]!, ref: cell.ref, from: t)
        #expect(fresh?.selected == true, "the table is asked, as the walk asks it")
        #expect(t.singleReads == [11, 1], "one read of the cell, one of its table")
        let merged = cell.refreshed(from: fresh!)
        #expect(merged.selected && merged.row == 0 && merged.column == 1, "the place the walk worked out stays")

        // The selection moves on: a single read tells so without a new snapshot.
        t.add(1, "AXTable", title: "Table 1", children: [10, 11, 12, 13]) { $0.selectedCells = [12] }
        #expect(AXSnapshotter.read(11, ref: cell.ref, from: t).map { cell.refreshed(from: $0).selected } == false)
        #expect(AXSnapshotter.read(12, ref: "e4", from: t)?.selected == true)
        #expect(AXSnapshotter.read(99, ref: "e9", from: t) == nil, "an element that is gone")
    }

    @Test func aCellInARowIsLookedForInItsTableAndNoFurther() {
        let t = FakeAXTree()
        t.window(100, "List", children: [1])
        t.add(1, "AXGroup", children: [2]) { $0.selectedCells = [20] }
        t.add(2, "AXOutline", children: [10]).add(10, "AXRow", children: [20]).add(20, "AXCell", value: "a")
        #expect(AXSnapshotter.read(20, ref: "e4", from: t)?.selected == false)
        #expect(t.singleReads == [20, 10, 2], "the row, then the outline: what is around the outline is not asked")
        t.add(20, "AXCell", value: "a") { $0.selected = true }
        #expect(AXSnapshotter.read(20, ref: "e4", from: t)?.selected == true)
        #expect(t.singleReads.count == 4, "a cell that says so itself needs no second read")
    }

    @Test func onlyTheAppsNewestSnapshotNamesAnElement() {
        let older = ["w1": 100, "e1": 7, "e2": 8], windowsOnly = ["w1": 100], newest = ["w1": 100, "e1": 8, "e2": 9]
        let other = ["w1": 500, "e1": 8]
        func ref(_ node: Int, _ registries: [[String: Int]]) -> String? {
            AXSnapshotter.ref(of: node, newestFirst: registries) { $0["w1"] == 100 }
        }
        #expect(ref(8, [other, windowsOnly, newest, older]) == "e1", "another app's snapshot and one that read no element are passed over")
        #expect(ref(7, [newest, older]) == nil, "an older snapshot numbers its elements differently, so it is not asked")
        #expect(ref(7, [older]) == "e1")
        #expect(ref(100, [newest]) == nil, "a window is no element")
        #expect(ref(8, []) == nil)
    }
}

@Suite struct SnapshotDecodingTests {
    /// The values a batched read returns for `names`, as the accessibility API hands them over.
    static func values(_ names: [String], _ given: [String: Any]) -> [CFTypeRef?] { names.map { given[$0].map { $0 as CFTypeRef } } }

    static func point(_ x: CGFloat, _ y: CGFloat) -> AXValue {
        var p = CGPoint(x: x, y: y)
        return AXValueCreate(.cgPoint, &p)!
    }

    static func size(_ width: CGFloat, _ height: CGFloat) -> AXValue {
        var s = CGSize(width: width, height: height)
        return AXValueCreate(.cgSize, &s)!
    }

    static func range(_ location: Int, _ length: Int) -> AXValue {
        var r = CFRange(location: location, length: length)
        return AXValueCreate(.cfRange, &r)!
    }

    @Test func aBatchedReadIsDecodedAttributeByAttribute() {
        let child = AXUIElementCreateApplication(2_000_000_002), cell = AXUIElementCreateApplication(2_000_000_003)
        let v = Self.values(AX.batchAttributes, [
            kAXRoleAttribute: "AXSlider", kAXSubroleAttribute: "AXContentList", kAXTitleAttribute: "Opacity", kAXValueAttribute: 40,
            kAXDescriptionAttribute: "brush opacity", "AXIdentifier": "opacity", kAXPositionAttribute: Self.point(10, 20),
            kAXSizeAttribute: Self.size(200, 22), kAXEnabledAttribute: false, kAXSelectedAttribute: true,
            "AXPlaceholderValue": "none", kAXHelpAttribute: "Drag to change", kAXMinValueAttribute: 0, kAXMaxValueAttribute: 100,
            kAXOrientationAttribute: "AXHorizontalOrientation", "AXRowIndexRange": Self.range(3, 1),
            "AXColumnIndexRange": Self.range(2, 1), kAXIndexAttribute: 5,
            kAXChildrenAttribute: [child], "AXSelectedCells": [cell],
        ])
        #expect(v.count == 20 && !v.contains { $0 == nil })
        let r = LiveAXSource.record(v)
        #expect(r.role == "AXSlider" && r.subrole == "AXContentList" && r.title == "Opacity" && r.value == "40" && r.description == "brush opacity")
        #expect(r.identifier == "opacity" && r.frame == ScreenRect(x: 10, y: 20, width: 200, height: 22) && !r.enabled && r.selected)
        #expect(r.placeholder == "none" && r.help == "Drag to change" && r.minValue == 0 && r.maxValue == 100 && r.orientation == "horizontal")
        #expect(r.rowStart == 3 && r.columnStart == 2 && r.index == 5)
        #expect(r.children == [child] && r.selectedCells == [cell] && r.parent == nil && !r.focused && r.answered && !r.stalled)
        let element = AXSnapshotter.element(r, ref: "e1")
        #expect(element.minValue == 0 && element.maxValue == 100 && element.orientation == "horizontal" && element.actions == ["AXIncrement", "AXDecrement"])
    }

    @Test func aSingleReadIsDecodedWithFocusAndParent() {
        let parent = AXUIElementCreateApplication(2_000_000_004), cell = AXUIElementCreateApplication(2_000_000_005)
        let v = Self.values(AX.singleAttributes, [kAXRoleAttribute: "AXTable", kAXFocusedAttribute: true, kAXParentAttribute: parent,
                                                  "AXSelectedCells": [cell], kAXChildrenAttribute: [cell]])
        #expect(v.count == 21)
        let r = LiveAXSource.record(v, single: true)
        #expect(r.role == "AXTable" && r.focused && r.parent == parent && r.selectedCells == [cell] && r.children.isEmpty)
        let bare = LiveAXSource.record(Self.values(AX.singleAttributes, [kAXRoleAttribute: "AXButton"]), single: true)
        #expect(bare.role == "AXButton" && !bare.focused && bare.parent == nil && bare.selectedCells.isEmpty && bare.enabled && bare.frame == nil)
    }

    @Test func numbersNoTableOrScreenCanHoldAreNotTaken() {
        #expect(AX.index(7 as CFNumber) == 7 && AX.index(0 as CFNumber) == 0)
        // What indexOfObject: answers for a row no longer in its table: converting it would stop the process.
        #expect(AX.index(NSNumber(value: NSNotFound)) == nil)
        #expect(AX.index(-1 as CFNumber) == nil && AX.index(2.5 as CFNumber) == nil && AX.index(Double.infinity as CFNumber) == nil)
        #expect(AX.index("3" as CFString) == nil && AX.index(nil) == nil)
        #expect(AX.rangeStart(Self.range(4, 2)) == 4)
        #expect(AX.rangeStart(Self.range(NSNotFound, 0)) == nil)
        #expect(AX.rangeStart(Self.range(-1, 0)) == nil)
        #expect(AX.point(Self.point(-300, 40)) == CGPoint(x: -300, y: 40))
        #expect(AX.point(Self.point(CGFloat.greatestFiniteMagnitude, 0)) == nil)
        #expect(AX.point(Self.point(0, CGFloat.nan)) == nil)
        #expect(AX.size(Self.size(1e19, 20)) == nil)
        #expect(AX.frame(position: Self.point(1, 2), size: Self.size(CGFloat.infinity, 3)) == nil)
        var r = AXRecord<Int>(role: "AXRow")
        r.index = AX.index(NSNumber(value: NSNotFound))
        #expect(AXSnapshotter.element(r, ref: "e1").row == nil)
    }
}

@Suite struct SnapshotCaptureWindowTests {
    @Test func aCaptureWithoutAWindowTakesTheFocusedOneNotTheLargest() {
        let regular: [(id: UInt32, area: Double)] = [(1, 1_000_000), (2, 90_000)]
        #expect(ShareableContentCache.choice(wanted: [2, 1], listed: [1, 2], regular: regular, fresh: false) == 2,
                "a dialog in front of a larger main window")
        #expect(ShareableContentCache.choice(wanted: [9, 1], listed: [1, 2], regular: regular, fresh: false) == 1, "then the main window")
        #expect(ShareableContentCache.choice(wanted: [7], listed: [1, 2, 7], regular: regular, fresh: false) == 7,
                "a focused dialog on its own window level")
    }

    @Test func aFloatingPanelWithTheKeyboardIsNotWhatTheAppShows() {
        // The Colors panel keeps the keyboard after a hex value was typed into it: the document is what a check looks at.
        #expect(ShareableContentCache.wanted(focused: 7, subrole: "AXFloatingWindow", main: 1) == [1])
        #expect(ShareableContentCache.wanted(focused: 7, subrole: "AXSystemFloatingWindow", main: 1) == [1])
        #expect(ShareableContentCache.wanted(focused: 7, subrole: "AXFloatingWindow", main: nil) == [], "then the largest regular window, as before")
        #expect(ShareableContentCache.wanted(focused: 2, subrole: "AXDialog", main: 1) == [2, 1], "a dialog in front is what the app shows")
        #expect(ShareableContentCache.wanted(focused: 2, subrole: "AXSystemDialog", main: 1) == [2, 1])
        #expect(ShareableContentCache.wanted(focused: 1, subrole: "AXStandardWindow", main: 1) == [1, 1])
        #expect(ShareableContentCache.wanted(focused: 3, subrole: nil, main: 1) == [3, 1], "a window the app does not list is taken as it is")
        #expect(ShareableContentCache.wanted(focused: nil, subrole: nil, main: 1) == [1])
        let regular: [(id: UInt32, area: Double)] = [(1, 1_000_000), (2, 90_000)]
        let wanted = ShareableContentCache.wanted(focused: 7, subrole: "AXFloatingWindow", main: 2)
        #expect(ShareableContentCache.choice(wanted: wanted, listed: [1, 2, 7], regular: regular, fresh: false) == 2, "the main window, not the panel and not the largest")
    }

    @Test func aWindowMissingFromACachedListIsLookedForAgainBeforeSizeDecides() {
        let regular: [(id: UInt32, area: Double)] = [(1, 1_000_000), (2, 90_000)]
        #expect(ShareableContentCache.choice(wanted: [9], listed: [1, 2], regular: regular, fresh: false) == nil)
        #expect(ShareableContentCache.choice(wanted: [9], listed: [1, 2], regular: regular, fresh: true) == 1)
        #expect(ShareableContentCache.choice(wanted: [], listed: [1, 2], regular: regular, fresh: false) == 1, "nothing known about focus: the largest")
        #expect(ShareableContentCache.choice(wanted: [], listed: [], regular: [], fresh: true) == nil)
    }
}
