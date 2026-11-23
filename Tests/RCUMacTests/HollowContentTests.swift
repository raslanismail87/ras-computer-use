import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

@Suite struct HollowContentTests {
    static func snapshot(_ elements: [UIElement]) -> Snapshot {
        Snapshot(id: 1, app: AppRef(name: "Numbers", bundleId: "com.apple.iWork.Numbers", pid: 1),
                 windows: [WindowInfo(ref: "w1", title: "Ohne Titel", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 1000, height: 800),
                                      isMain: true, isFocused: true)],
                 elements: elements, focusedRef: nil, truncated: false, durationMs: 0)
    }

    static func element(_ ref: String, _ role: String, parent: String? = nil, frame: ScreenRect, children: Int = 0) -> UIElement {
        UIElement(ref: ref, role: role, frame: frame, parentRef: parent, windowRef: "w1", childCount: children)
    }

    @Test func aContentAreaHoldingOnlyScrollBarsIsHollow() {
        let contentArea = Self.element("e1", "AXScrollArea", frame: ScreenRect(x: 0, y: 60, width: 800, height: 700), children: 2)
        let bars = [Self.element("e2", "AXScrollBar", parent: "e1", frame: ScreenRect(x: 790, y: 60, width: 10, height: 700)),
                    Self.element("e3", "AXScrollBar", parent: "e1", frame: ScreenRect(x: 0, y: 750, width: 800, height: 10))]
        #expect(MacDesktop.hollowContent(Self.snapshot([contentArea] + bars)))
        let table = Self.element("e4", "AXLayoutArea", parent: "e1", frame: ScreenRect(x: 0, y: 60, width: 780, height: 680))
        var filled = contentArea
        filled.childCount = 3
        #expect(!MacDesktop.hollowContent(Self.snapshot([filled] + bars + [table])))
        let sidebar = Self.element("e5", "AXScrollArea", frame: ScreenRect(x: 800, y: 60, width: 200, height: 300), children: 1)
        #expect(!MacDesktop.hollowContent(Self.snapshot([sidebar])), "a small empty pane is no document view")
    }
}
