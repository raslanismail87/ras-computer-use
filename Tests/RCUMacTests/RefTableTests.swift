import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

/// Refs that keep naming the same element and window from one snapshot of an app to the next.
@Suite struct RefTableFirstReadTests {
    @Test func aTableNobodyWasGivenRefsFromNumbersAgainFromTheStart() {
        let table = RefTable<Int>()
        #expect(table.isUnused)
        // A first read that found the tree hollow: a toolbar and scroll bars.
        #expect(table.element(100) == "e1" && table.element(200) == "e2" && table.window(1, id: 7) == "w1")
        table.endWalk()
        #expect(!table.isUnused)
        // The read that follows it numbers the whole tree in reading order, as a first read does.
        table.reset()
        #expect(table.isUnused)
        #expect(table.element(50) == "e1" && table.element(100) == "e2" && table.window(1, id: 7) == "w1")
    }
}

@Suite struct RefTableTests {
    static func tree() -> FakeAXTree {
        let t = FakeAXTree()
        t.window(100, "Main", children: [1, 2]).add(1, "AXButton", title: "Add").add(2, "AXGroup", children: [3]).add(3, "AXStaticText", title: "Total", value: "1")
        t.focusedWindowNode = 100
        t.mainWindowNode = 100
        return t
    }

    static let app = AppRef(name: "Fake", bundleId: nil, pid: 1)

    static func walk(_ t: FakeAXTree, _ refs: RefTable<Int>?, id: UInt64 = 1) -> Snapshot {
        AXSnapshotter.walk(t, app: app, id: id, options: SnapshotOptions(), refs: refs).snapshot
    }

    static func ref(_ s: Snapshot, _ title: String) -> String? { s.elements.first { $0.title == title }?.ref }

    @Test func anElementKeepsItsRefWhenOthersComeAndGo() {
        let t = Self.tree()
        let refs = RefTable<Int>()
        let first = Self.walk(t, refs)
        // A new button is listed before the old ones, and "Add" is gone.
        t.windowChildren[100] = [9, 2]
        t.add(9, "AXButton", title: "New")
        let second = Self.walk(t, refs, id: 2)
        #expect(Self.ref(second, "Total") == Self.ref(first, "Total") && Self.ref(first, "Total") != nil)
        let new = Self.ref(second, "New")
        #expect(new != nil && !first.elements.map(\.ref).contains(new!), "a number is never given twice")
        // "Add" comes back as the element it was.
        t.windowChildren[100] = [9, 1, 2]
        #expect(Self.ref(Self.walk(t, refs, id: 3), "Add") == Self.ref(first, "Add"))
    }

    @Test func aParentIsNamedByTheRefItKeeps() {
        let t = Self.tree()
        let refs = RefTable<Int>()
        _ = Self.walk(t, refs)
        t.windowChildren[100] = [9, 1, 2]
        t.add(9, "AXButton", title: "New")
        let s = Self.walk(t, refs, id: 2)
        let total = s.elements.first { $0.title == "Total" }
        #expect(total?.parentRef == s.elements.first { $0.role == "AXGroup" }?.ref && total?.parentRef != nil)
    }

    @Test func aWindowKeepsItsRefWhenAnotherTakesTheFocus() {
        let t = Self.tree()
        t.window(200, "Other", children: [5]).add(5, "AXButton", title: "Close")
        let refs = RefTable<Int>()
        let first = Self.walk(t, refs)
        let main = first.windows.first { $0.title == "Main" }?.ref, other = first.windows.first { $0.title == "Other" }?.ref
        #expect(main != nil && other != nil && main != other)
        t.focusedWindowNode = 200
        let second = Self.walk(t, refs, id: 2)
        // The focused window is listed first; each window is still named as before.
        #expect(second.windows.first?.title == "Other" && second.windows.first?.ref == other)
        #expect(second.windows.first { $0.title == "Main" }?.ref == main)
        #expect(second.elements.first { $0.title == "Add" }?.windowRef == main)
    }

    @Test func aWindowIsTheOneTheWindowServerKnowsByItsId() {
        let refs = RefTable<Int>()
        let listed = refs.window(100, id: 7)
        // The same window, taken from the window server while the app lists none, and handed out again as another element.
        #expect(refs.window(nil, id: 7) == listed && refs.window(300, id: 7) == listed)
        #expect(refs.window(400, id: 8) != listed && refs.window(500, id: nil) != listed)
    }

    /// A panel listed as a window of its own and as a sheet of its document's window: what it holds is listed once,
    /// where it is reached first.
    @Test func whatIsReachedThroughTwoWindowsIsListedOnce() {
        let t = FakeAXTree()
        t.window(200, "", children: [20, 21]).window(100, "Document", children: [1, 30])
        t.add(20, "AXTextField", title: "Save As:").add(21, "AXButton", title: "Save")
        t.add(1, "AXTextArea", value: "text").add(30, "AXSheet", title: "save", children: [20, 21])
        t.focusedWindowNode = 200
        t.mainWindowNode = 100
        let s = Self.walk(t, RefTable<Int>())
        #expect(s.elements.filter { $0.title == "Save" }.count == 1 && s.elements.filter { $0.title == "Save As:" }.count == 1)
        let panel = s.windows.first { $0.title.isEmpty }?.ref
        #expect(s.elements.first { $0.title == "Save" }?.windowRef == panel && panel != nil)
        #expect(s.elements.contains { $0.role == "AXSheet" } && Set(s.elements.map(\.ref)).count == s.elements.count)
        #expect(Self.walk(t, nil, id: 2).elements.count == s.elements.count, "also without kept refs")
    }

    @Test func withoutATableEveryWalkNumbersAfresh() {
        let t = Self.tree()
        let first = Self.walk(t, nil)
        t.windowChildren[100] = [9, 1, 2]
        t.add(9, "AXButton", title: "New")
        #expect(Self.ref(Self.walk(t, nil, id: 2), "New") == Self.ref(first, "Add"), "the first element read is e1 in both")
    }

    @Test func elementsNoWalkMeetsAnyMoreAreForgottenOnceTheTableIsLarge() {
        let refs = RefTable<Int>(capacity: 4)
        let old = refs.element(1)
        for _ in 0..<20 {
            for node in 10..<16 { _ = refs.element(node) }
            refs.endWalk()
        }
        #expect(refs.element(1) != old, "its number stays unused")
        #expect(refs.element(10) == "e2")
    }

    @Test func refTableSeedsAndSyncsHotReloadCounters() {
        let pid: Int32 = 942_157
        defer { TaskEngine.ShownStates.RefCounterStore.shared.clear(pid: pid) }
        TaskEngine.ShownStates.RefCounterStore.shared.clear(pid: pid)

        let preReload = RefTable<Int>(pid: pid)
        #expect(preReload.element(1) == "e1")
        #expect(preReload.element(2) == "e2")
        #expect(preReload.window(10, id: 777) == "w1")
        preReload.endWalk()

        let seed = TaskEngine.ShownStates.RefCounterStore.shared.counters(for: pid)
        #expect(seed.lastElement == 2)
        #expect(seed.lastWindow == 1)
        #expect(seed.windowIds[777] == 1)

        let postReload = RefTable<Int>(pid: pid, seed: seed)
        #expect(!postReload.isUnused, "seeded post-reload table must not be reset on first hollow walk")
        #expect(postReload.element(1) == "e3", "reloaded elements must continue strictly above prior numbers")
        #expect(postReload.window(99, id: 777) == "w1", "known window IDs keep their prior window ref")
        #expect(postReload.window(100, id: 888) == "w2", "new windows continue strictly above prior window numbers")
        postReload.endWalk()

        let updated = TaskEngine.ShownStates.RefCounterStore.shared.counters(for: pid)
        #expect(updated.lastElement == 3)
        #expect(updated.lastWindow == 2)
        #expect(updated.windowIds[888] == 2)
    }
}
