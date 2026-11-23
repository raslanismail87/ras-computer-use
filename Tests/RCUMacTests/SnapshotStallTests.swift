import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

@Suite struct SnapshotStallTests {
    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Int] = []
        var made: [Int] { lock.withLock { items } }
        func note(_ i: Int) { lock.withLock { items.append(i) } }
    }

    @Test func onceOneReadStallsTheRestOfTheBatchIsNotAsked() {
        let calls = Calls()
        let results = AX.spread(Array(0..<20), workers: 1, halted: "stalled", halts: { $0 == "stalled" }) { i in
            calls.note(i)
            return i == 5 ? "stalled" : "read \(i)"
        }
        #expect(calls.made == Array(0...5), "nothing after the stalled read is requested")
        #expect(results.prefix(5) == ["read 0", "read 1", "read 2", "read 3", "read 4"])
        #expect(results.dropFirst(5).allSatisfy { $0 == "stalled" } && results.count == 20)
    }

    @Test func parallelWorkersStopAfterTheirFirstStall() {
        let calls = Calls()
        let results = AX.spread(Array(0..<40), workers: 2, halted: true, halts: { $0 }) { i in
            calls.note(i)
            return true
        }
        #expect(calls.made.count <= 2, "each worker waits out at most the one read it had begun: \(calls.made)")
        #expect(results.count == 40 && results.allSatisfy { $0 })
    }

    @Test func aReadThatAnswersKeepsTheBatchGoing() {
        let calls = Calls()
        let results = AX.spread(Array(0..<30), workers: 2, halted: -1, halts: { $0 < 0 }) { i in
            calls.note(i)
            return i
        }
        #expect(results == Array(0..<30) && calls.made.count == 30)
    }

    /// A window whose first level has a busy element (1) beside one that answered with children (2 → 3), and a panel.
    static func busyApp() -> FakeAXTree {
        let t = FakeAXTree()
        t.window(100, "Doc", children: [1, 2]).window(200, "Panel", subrole: "AXFloatingWindow", children: [4])
        t.focusedWindowNode = 100
        t.mainWindowNode = 100
        t.add(1, "AXUnknown") {
            $0.answered = false
            $0.stalled = true
        }
        t.add(2, "AXGroup", children: [3]).add(3, "AXButton", title: "Deep").add(4, "AXCheckBox", title: "Bold")
        t.add(9, "AXTextField", value: "in place")
        t.focusedNode = 9
        return t
    }

    @Test func aWalkAsksABusyAppNothingMoreAfterItsFirstStall() {
        let t = Self.busyApp()
        let s = t.snapshot().snapshot
        #expect(s.unanswered && s.truncated)
        #expect(!t.read.contains(3), "the level below the stall is not read")
        #expect(t.childListReads == 1, "the panel's elements are not asked for")
        #expect(t.singleReads.isEmpty, "the focused element is not read on its own either")
        #expect(s.windows.map(\.title) == ["Doc", "Panel"], "every window is still listed")
        #expect(s.elements.map(\.role) == ["AXUnknown", "AXGroup"])
    }

    @Test func aStalledLevelReadsNoActions() {
        let t = FakeAXTree()
        t.window(100, "Busy", children: [1, 2])
        t.focusedWindowNode = 100
        t.add(1, "AXUnknown") {
            $0.answered = false
            $0.stalled = true
        }
        t.add(2, "AXUnknown")
        _ = t.snapshot()
        #expect(t.actionReads.isEmpty, "an action read of a busy app waits out the timeout again")
    }

    @Test func aWindowListThatWasNotAnsweredIsNotAnAppWithoutWindows() {
        let t = FakeAXTree()
        t.windowListStalls = true
        let s = t.snapshot().snapshot
        #expect(s.windows.isEmpty && s.unanswered && s.truncated)
        let text = ObservationRenderer().render(s)
        #expect(text.contains("windows: not read (the app did not answer in time"))
        #expect(!text.contains("has no open window"))
    }

    @Test func anAppThatAnswersEverythingLeavesTheSnapshotWhole() {
        let t = SnapshotWalkTests.threeWindows()
        let s = t.snapshot().snapshot
        #expect(!s.unanswered && !s.truncated)
        #expect(ObservationRenderer().render(FakeAXTree().snapshot().snapshot).contains("windows: none (the app is running and has no open window)"))
    }

    @Test func childrenBelowTheDepthLimitLeaveTheSnapshotTruncated() {
        let t = FakeAXTree()
        t.window(100, "Page", children: [1]).window(200, "Find", subrole: "AXFloatingWindow", children: [5])
        t.focusedWindowNode = 100
        t.mainWindowNode = 100
        t.add(1, "AXGroup", children: [2]).add(2, "AXGroup", children: [3]).add(3, "AXTextField")
        t.add(5, "AXButton", title: "Next")
        let s = t.snapshot(SnapshotOptions(maxDepth: 2)).snapshot
        #expect(s.truncated && !s.unanswered, "what lies below the limit is not known to be absent")
        #expect(!t.read.contains(3))
        #expect(s.elements.contains { $0.windowRef == "w2" && $0.title == "Next" }, "a depth cut does not stop the next window")
        #expect(ObservationRenderer().render(s).contains("tree truncated"))

        let shallow = t.snapshot(SnapshotOptions(maxDepth: 3)).snapshot
        #expect(!shallow.truncated, "a tree that ends within the limit is whole")
    }

    @Test func aWindowCutAtTheDepthLimitDoesNotNameAFieldAsItsOnlyOne() {
        let t = FakeAXTree()
        t.window(100, "Go to Folder", subrole: "AXDialog", children: [1, 2])
        t.focusedWindowNode = 100
        t.add(1, "AXTextField").add(2, "AXGroup", children: [3]).add(3, "AXTextField")
        let whole = t.snapshot().snapshot
        #expect(whole.elements.filter { $0.role == "AXTextField" }.allSatisfy { $0.nearbyLabel == nil }, "two fields: neither is the only one")
        let cut = t.snapshot(SnapshotOptions(maxDepth: 1)).snapshot
        #expect(cut.elements.first { $0.role == "AXTextField" }?.nearbyLabel == nil, "the field below the cut may be another")
    }

    @Test func aWindowThatStalledDoesNotNameAFieldAsItsOnlyOne() {
        let t = FakeAXTree()
        t.window(100, "Go to Folder", subrole: "AXDialog", children: [1, 2])
        t.focusedWindowNode = 100
        t.add(1, "AXTextField").add(2, "AXUnknown") {
            $0.answered = false
            $0.stalled = true
        }
        let s = t.snapshot().snapshot
        #expect(s.elements.first { $0.role == "AXTextField" }?.nearbyLabel == nil)
    }

    @Test func aSnapshotEncodedWithoutTheUnansweredFlagStillDecodes() throws {
        let s = Snapshot(id: 7, app: AppRef(name: "Fake", bundleId: nil, pid: 1), windows: [], elements: [], focusedRef: nil,
                         truncated: false, unanswered: true, durationMs: 1)
        #expect(s.truncated, "a snapshot that was not answered is never whole")
        let data = try JSONEncoder().encode(s)
        #expect(try JSONDecoder().decode(Snapshot.self, from: data).unanswered)
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "unanswered")
        let older = try JSONDecoder().decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(!older.unanswered && older.truncated && older.id == 7)
    }
}
