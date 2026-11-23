import Foundation
import Testing
@testable import RCUCore

@Suite struct ObservationStallTests {
    static func snapshot(windows: [WindowInfo] = [], truncated: Bool = false, unanswered: Bool = false) -> Snapshot {
        Snapshot(id: 1, app: AppRef(name: "Busy", bundleId: "com.example.busy", pid: 1), windows: windows, elements: [],
                 focusedRef: nil, truncated: truncated, unanswered: unanswered, durationMs: 1)
    }

    @Test func aWindowListThatWasNotAnsweredIsNotRenderedAsNoWindow() {
        let text = ObservationRenderer().render(Self.snapshot(unanswered: true))
        #expect(text.contains("windows: not read (the app did not answer in time; look again)"))
        #expect(!text.contains("no open window"))
        #expect(text.contains("the app did not answer in time, so what is missing may still be there"))
    }

    @Test func anEmptyWindowListOfASnapshotThatIsNotWholeIsNotRenderedAsNoWindow() {
        #expect(!ObservationRenderer().render(Self.snapshot(truncated: true)).contains("no open window"))
    }

    @Test func anAppThatAnsweredWithNoWindowHasNone() {
        let text = ObservationRenderer().render(Self.snapshot())
        #expect(text.contains("windows: none (the app is running and has no open window)"))
        #expect(!text.contains("truncated"))
    }

    @Test func aTreeCutAtALimitIsNotBlamedOnTheApp() {
        let text = ObservationRenderer().render(Self.snapshot(windows: [WindowInfo(ref: "w1", title: "Doc", role: "AXWindow")], truncated: true))
        #expect(text.contains("; tree truncated)") && !text.contains("did not answer"))
    }
}
