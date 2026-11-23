import CoreGraphics
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

/// A Qt app with a floating tool panel (a script console): the panel hides while its app is inactive, accessibility
/// still names it focused, and a window on another Space is listed by the window server alone.
@Suite struct QtToolPanelTests {
    static func window(_ id: CGWindowID, _ title: String, layer: Int = 0, _ placement: WindowServer.Placement,
                       x: Double = 0, y: Double = 33, w: Double = 1728, h: Double = 1020) -> WindowServer.Window {
        WindowServer.Window(id: id, title: title, layer: layer, bounds: CGRect(x: x, y: y, width: w, height: h), placement: placement)
    }

    @Test func aToolPanelIsNeverReactivatedIntoHiding() {
        #expect(MacDesktop.isPanel(subrole: "AXUnknown", level: 3), "Qt's tool panel sits at the floating level")
        #expect(MacDesktop.isPanel(subrole: "AXFloatingWindow", level: 0))
        #expect(!MacDesktop.isPanel(subrole: "AXDialog", level: 0), "a dialog at the normal level may still need the detour")
        #expect(!MacDesktop.isPanel(subrole: "AXStandardWindow", level: nil))
    }

    @Test func keysForAHiddenWindowAreRefusedInTheBackground() {
        #expect(MacDesktop.refusesKeys(preference: .backgroundFirst, background: true, focusWindowShown: { false }),
                "letters and End would reach the main window, where they are commands")
        #expect(!MacDesktop.refusesKeys(preference: .backgroundFirst, background: true, focusWindowShown: { true }))
        #expect(!MacDesktop.refusesKeys(preference: .backgroundFirst, background: true, focusWindowShown: { nil }), "an unknown window proves nothing")
        #expect(!MacDesktop.refusesKeys(preference: .foreground, background: true, focusWindowShown: { false }), "the foreground shows the panel first")
        #expect(!MacDesktop.refusesKeys(preference: .backgroundFirst, background: false, focusWindowShown: { false }))
        let reason = MacDesktop.hiddenFocusReason(app: "OpenToonz", window: "Script Console")
        #expect(reason.contains("\"Script Console\"") && reason.contains("nothing was sent") && reason.contains("activate"))
    }

    @Test func typingThatLeftTheFieldAsItWasIsReportedNotTrusted() async {
        let before = PasteFocus(location: 3, length: 0, characters: 3)
        let unchanged = await MacDesktop.typedTaken(after: before, inserted: 3, read: { before }, timeoutMs: 60, revoked: { false })
        #expect(unchanged == false)
        let typed = await MacDesktop.typedTaken(after: before, inserted: 3, read: { PasteFocus(location: 6, length: 0, characters: 6) },
                                                timeoutMs: 60, revoked: { false })
        #expect(typed == true)
        let gone = await MacDesktop.typedTaken(after: before, inserted: 3, read: { nil }, timeoutMs: 60, revoked: { false })
        #expect(gone == nil, "a field that closed with its dialog proves nothing either way")
    }

    @Test func aReadableFieldGetsTheFirstCharacterAloneBeforeTheRest() {
        func parts(_ text: String, probing: Bool = true) -> [String] { MacDesktop.typingParts(text, probing: probing).map { "\($0.0)|\($0.1)" } }
        #expect(parts("run(\"x\")") == ["r|1", "un(\"x\")|7"])
        #expect(parts("run(\"x\")", probing: false) == ["run(\"x\")|8"], "a field that cannot be read back is typed at once")
        #expect(parts("a") == ["a|1"])
        #expect(parts("a\nb") == ["a|1", "\nb|1"], "a line break is a key and inserts nothing countable")
        #expect(parts("\tx") == ["\tx|1"], "a leading Tab moves on first: no probe in the field it leaves")
    }

    @Test func textRecognitionReadsTheDialogsOwnWindow() {
        let dialog = Self.window(45296, "Choose Folder", .onScreen, x: 464, y: 257, w: 800, h: 628)
        let main = Self.window(44822, "Scene", .onScreen)
        let region = ScreenRect(x: 464, y: 257, width: 800, height: 628)
        #expect(MacDesktop.window(holding: region, among: [dialog, main]) == 45296)
        #expect(MacDesktop.window(holding: region, among: [main, dialog]) == 45296, "the closest frame wins whatever the order")
        var closed = dialog
        closed.placement = .notShown
        #expect(MacDesktop.window(holding: region, among: [closed, main]) == 44822, "a closed window's frame shows nothing")
        #expect(MacDesktop.window(holding: ScreenRect(x: 5000, y: 5000, width: 10, height: 10), among: [dialog, main]) == nil)
    }

    /// Accessibility keeps naming the console focused after its app went to the background and hid it.
    @Test func aListedWindowThatIsNotShownIsMarked() {
        var windows = [WindowInfo(ref: "w1", title: "Script Console", role: "AXWindow", subrole: "AXUnknown", isFocused: true, windowId: 44916),
                       WindowInfo(ref: "w2", title: "walk_cycle : OpenToonz", role: "AXWindow", isMain: true, windowId: 44822),
                       WindowInfo(ref: "w3", title: "Elsewhere", role: "AXWindow", windowId: 50000)]
        WindowServer.mark(&windows, shown: [Self.window(44916, "Script Console", layer: 3, .notShown),
                                            Self.window(44822, "walk_cycle : OpenToonz", .onScreen)])
        #expect(windows.map(\.placement) == [.hidden, nil, nil], "a window the window server does not know stays unmarked")
        WindowServer.mark(&windows, shown: [Self.window(44822, "walk_cycle : OpenToonz", .otherSpace)])
        #expect(windows[1].placement == .otherSpace)
        let text = ObservationRenderer().render(Snapshot(id: 1, app: AppRef(name: "OpenToonz", bundleId: nil, pid: 1, toolkit: "qt"),
                                                         windows: windows, elements: [], focusedRef: nil, truncated: false, durationMs: 1))
        #expect(text.contains("window w1 \"Script Console\" focused") && text.contains("not shown: hidden while its app is in the background"), "\(text)")
    }

    @Test func windowsAccessibilityDoesNotListAreTakenFromTheWindowServer() {
        let shown = [
            Self.window(44822, "walk_cycle : OpenToonz", .otherSpace),
            Self.window(44916, "Script Console", layer: 3, .otherSpace, x: 461, y: 650, w: 800, h: 300),
            Self.window(44979, "Load Scene", .notShown, x: 464, y: 257, w: 800, h: 628),
            Self.window(45001, "Palette", layer: 3, .onScreen, x: 10, y: 10, w: 200, h: 300),
        ]
        let listed = WindowServer.unlisted(shown, firstRef: 1)
        #expect(listed.map(\.title) == ["walk_cycle : OpenToonz", "Palette"], "closed windows and hidden panels stay out")
        #expect(listed.map(\.ref) == ["w1", "w2"])
        #expect(listed.map(\.placement) == [.otherSpace, .unlisted])
        #expect(listed.allSatisfy { !$0.walked && $0.windowId != nil && $0.frame != nil })
    }
}
