import Foundation
import Testing
@testable import RCUCore

/// A kind of window named by role (`@AXWindow"Title"`, `@AXDialog`) is matched among the windows, and an app that draws
/// its own interface is never said to show no change.
@Suite struct WindowTargetTests {
    static let app = AppRef(name: "Paint", bundleId: nil, pid: 1, toolkit: "qt")
    static let main = WindowInfo(ref: "w2", title: "photo.png", role: "AXWindow", subrole: "AXStandardWindow",
                                 frame: ScreenRect(x: 0, y: 33, width: 1728, height: 1020), isMain: true, windowId: 2)
    static let dialog = WindowInfo(ref: "w5", title: "Auf neue Größe skalieren – Paint", role: "AXWindow", subrole: "AXDialog",
                                   frame: ScreenRect(x: 631, y: 310, width: 490, height: 451), isFocused: true, windowId: 5)
    static let readout = WindowInfo(ref: "w4", title: "", role: "AXWindow", subrole: "AXDialog",
                                    frame: ScreenRect(x: 92, y: 203, width: 154, height: 44), windowId: 4)

    static func snap(_ windows: [WindowInfo], _ elements: [UIElement] = []) -> Snapshot {
        Snapshot(id: 1, app: app, windows: windows, elements: elements, focusedRef: nil, truncated: false, durationMs: 0)
    }

    @Test func aDialogWindowIsWhatAWindowKindNames() {
        var mainBehind = Self.main
        mainBehind.isFocused = false
        let open = Self.snap([Self.dialog, mainBehind], [el("e1", "AXButton", "OK", window: "w5")])
        let closed = Self.snap([{ var m = Self.main; m.isFocused = true; return m }()])
        for t in [Target(role: "AXWindow", label: "Auf neue Größe skalieren"), Target(role: "AXDialog"), Target(role: "AXWindow/Dialog")] {
            #expect(WaitHub.evaluateElements(.exists(t), open), "\(t)")
            #expect(!WaitHub.evaluateElements(.exists(t), closed) && WaitHub.evaluateElements(.gone(t), closed), "\(t)")
        }
    }

    @Test func aButtonIsNoWindow() {
        let s = Self.snap([{ var m = Self.main; m.isFocused = true; return m }()],
                          [el("e1", "AXButton", "Open"), el("e2", "AXButton", "Export")].map { var e = $0; e.windowRef = "w2"; return e })
        #expect(!WaitHub.evaluateElements(.exists(Target(role: "AXWindow", label: "Öffnen|Open")), s))
        #expect(WaitHub.evaluateElements(.gone(Target(role: "AXWindow", label: "Export")), s))
    }

    @Test func aKindAloneNamesOnlyTheWindowInFront() {
        // A zoom readout the toolkit reports as a dialog is no dialog anybody waits for.
        let s = Self.snap([{ var m = Self.main; m.isFocused = true; return m }(), Self.readout])
        #expect(!WaitHub.evaluateElements(.exists(Target(role: "AXDialog")), s))
    }

    @Test func aSubroleAloneAlsoNamesOnlyTheWindowInFront() {
        let s = Self.snap([{ var m = Self.main; m.isFocused = true; return m }(), Self.readout])
        #expect(!WaitHub.evaluateElements(.exists(Target(role: "AXWindow/Dialog")), s))
        #expect(WaitHub.evaluateElements(.exists(Target(role: "AXWindow/Dialog")), Self.snap([Self.dialog, Self.main, Self.readout])))
    }

    @Test func aBareWindowKindCheckIsRefusedForWhatItWouldMean() throws {
        for line in ["1 menu \"Image › Scale\" -> exists @AXWindow", "1 press e1 -> gone @AXWindow", "1 press e1 -> focused @AXWindow"] {
            #expect(throws: (any Error).self, "\(line)") { try PlanDSL.parse(line) }
        }
        for line in ["1 menu \"Image › Scale\" -> exists @AXWindow\"Scale\"", "1 menu \"Image › Scale\" -> exists @AXDialog",
                     "1 press e1 -> gone @AXSheet"] {
            _ = try PlanDSL.parse(line)
        }
    }

    static let drawnWindow = WindowInfo(ref: "w1", title: "Untitled - Blender", role: "AXWindow", subrole: "AXStandardWindow",
                                        frame: ScreenRect(x: 0, y: 33, width: 1728, height: 1020), isMain: true, isFocused: true, windowId: 9)

    static func drawn(title: String) -> Snapshot {
        var w = drawnWindow
        w.title = title
        let close = UIElement(ref: "e1", role: "AXButton", subrole: "AXCloseButton", frame: ScreenRect(x: 8, y: 41, width: 16, height: 16),
                              actions: ["AXPress"], depth: 1, windowRef: "w1")
        let itself = UIElement(ref: "e6", role: "AXWindow", subrole: "AXStandardWindow", title: title, frame: w.frame,
                               focused: true, depth: 1, windowRef: "w1")
        return Snapshot(id: 1, app: AppRef(name: "Blender", bundleId: nil, pid: 2), windows: [w], elements: [close, itself],
                        focusedRef: "e6", truncated: false, durationMs: 0)
    }

    @Test func aWindowDrawnByTheAppIsNeverSaidToShowNoChange() throws {
        let s = Self.drawn(title: "Untitled - Blender")
        #expect(ObservationRenderer.drawnWindows(s) == ["w1"])
        #expect(ObservationRenderer().render(s).contains("drawn by the app"))
        let report = try #require(ObservationDiff.report(from: s, to: Self.drawn(title: "Untitled - Blender")))
        #expect(!report.unchanged && !report.text.contains("no change in what the app shows"), "\(report.text)")
        #expect(report.text.contains("w1 is drawn by the app"), "\(report.text)")
        // A window of controls is compared as before.
        let controls = Self.snap([{ var m = Self.main; m.isFocused = true; return m }()], [{ var e = el("e1", "AXButton", "OK"); e.windowRef = "w2"; return e }()])
        #expect(ObservationRenderer.drawnWindows(controls).isEmpty)
        #expect(ObservationDiff.report(from: controls, to: controls)?.unchanged == true)
    }

    @Test func aCutSnapshotShowsNoWindowAsDrawn() {
        var s = Self.drawn(title: "Untitled - Blender")
        s.truncated = true
        #expect(ObservationRenderer.drawnWindows(s).isEmpty)
    }
}
