import Foundation
import Testing
@testable import RCUCore

/// A Qt app driven in the background: windows on another Space, a modal dialog that disables the menus, a tool panel
/// that hides while the app is inactive, and drawn text that no element carries.
@Suite struct QtAppReportTests {
    static let main = WindowInfo(ref: "w1", title: "walk_cycle : OpenToonz", role: "AXWindow", subrole: "AXStandardWindow",
                                 frame: ScreenRect(x: 0, y: 33, width: 1728, height: 1020), isMain: true, windowId: 1)

    @Test func windowsOnAnotherSpaceAreListedNotReportedMissing() {
        var w = Self.main
        w.walked = false
        w.placement = .otherSpace
        let text = ObservationRenderer().render(Snapshot(id: 1, app: AppRef(name: "OpenToonz", bundleId: nil, pid: 1, toolkit: "qt"), windows: [w],
                                                         elements: [], focusedRef: nil, truncated: false, durationMs: 1))
        #expect(!text.contains("windows: none"), "\(text)")
        #expect(text.contains("window w1 \"walk_cycle : OpenToonz\"") && text.contains("on another Space") && text.contains("activate"), "\(text)")
    }

    @Test func aMenuDisabledByABlockingDialogNamesTheDialog() async {
        let d = FakeDesktop()
        d.toolkit = "qt"
        var main = Self.main
        main.isFocused = false
        d.mutate {
            $0.windows = [WindowInfo(ref: "w2", title: "Load Scene", role: "AXWindow", subrole: "AXDialog",
                                     frame: ScreenRect(x: 464, y: 257, width: 800, height: 628), isFocused: true, windowId: 2), main]
            $0.menu = [MenuCommand(path: ["File", "Load Scene..."], enabled: false)]
        }
        let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .menu, menu: ["File", "Load Scene..."])]),
                                                            request: GoalRequest(app: "Fake", goal: "load a scene", explicit: true))
        #expect(r.status != .succeeded && r.status != .completed, "\(r.compactText)")
        #expect(r.compactText.contains("the dialog \"Load Scene\" is open"), "\(r.compactText)")
        #expect(!r.compactText.contains("nothing is selected"), "\(r.compactText)")
    }

    /// In the background the item still reads enabled (stale): the press goes out and nothing shows.
    @Test func aBackgroundMenuPressThatShowsNothingBehindABlockingDialogNamesTheDialog() async {
        let d = FakeDesktop()
        d.toolkit = "qt"
        var main = Self.main
        main.isFocused = false
        d.mutate {
            $0.windows = [WindowInfo(ref: "w2", title: "Load Scene", role: "AXWindow", subrole: "AXDialog",
                                     frame: ScreenRect(x: 464, y: 257, width: 800, height: 628), isFocused: true, windowId: 2), main]
            $0.menu = [MenuCommand(path: ["File", "Load Scene..."])]
        }
        d.backgroundUncertain = ["menu"]
        let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .menu, menu: ["File", "Load Scene..."])]),
                                                            request: GoalRequest(app: "Fake", goal: "load a scene", explicit: true))
        #expect(r.status != .succeeded && r.status != .completed, "\(r.compactText)")
        #expect(r.compactText.contains("the dialog \"Load Scene\" is open"), "\(r.compactText)")
    }

    @Test func aMenuDisabledWithoutADialogKeepsItsOwnReason() {
        let s = snap([], windows: [Self.main])
        #expect(TaskEngine.blockedMenuReason(["Edit", "Copy"], in: s) == nil)
    }

    @Test func drawnTextThatIsNotFoundPointsToAVisualTarget() async {
        let d = FakeDesktop()
        d.ocrBoxes = [TextBox(text: "drawings", frame: ScreenRect(x: 600, y: 780, width: 60, height: 14), confidence: 0.9)]
        let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .click, target: Target(text: "walk_cycle.tnz"))]),
                                                            request: GoalRequest(app: "Fake", goal: "open walk_cycle.tnz", explicit: true))
        #expect(r.status != .succeeded && r.status != .completed, "\(r.compactText)")
        #expect(r.compactText.contains("mark\"…\""), "\(r.compactText)")
    }

    /// The console's text area is clicked, then End: the app takes End as a shortcut and the keyboard leaves the field
    /// (accessibility then names the console window itself as focused). The text that follows is not typed.
    /// A Qt file list exposes no elements; text recognition reads the name with its underscore as a space.
    @Test func drawnTextIsFoundWhenRecognitionReadsAnUnderscoreAsASpace() async {
        let d = FakeDesktop()
        d.ocrBoxes = [TextBox(text: "walk cycle.tnz", frame: ScreenRect(x: 753, y: 410, width: 84, height: 9), confidence: 0.5),
                      TextBox(text: "TNZ", frame: ScreenRect(x: 952, y: 410, width: 23, height: 9), confidence: 0.5)]
        let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .click, target: Target(text: "walk_cycle.tnz"))]),
                                                            request: GoalRequest(app: "Fake", goal: "select walk_cycle.tnz", explicit: true))
        #expect(d.performed.contains(.click(ScreenPoint(x: 795, y: 414.5))), "\(r.compactText)")
    }

    @Test func typingAfterAShortcutTookTheKeyboardFromTheClickedFieldIsRefused() async {
        let d = FakeDesktop()
        d.toolkit = "qt"
        var console = el("e1", "AXTextArea", "Script Console", value: ">> ", frame: ScreenRect(x: 469, y: 432, width: 790, height: 271))
        console.windowRef = "w2"
        d.mutate {
            $0.windows = [WindowInfo(ref: "w2", title: "Script Console", role: "AXWindow", subrole: "AXUnknown",
                                     frame: ScreenRect(x: 464, y: 408, width: 800, height: 300), isFocused: true, windowId: 2), Self.main]
            $0.elements = [console]
        }
        d.react = { action, state in
            switch action {
            case .click:
                state.elements[0].focused = true
                return .focusedElementChanged
            case .key(let k) where k.key == "end":
                state.elements[0].focused = false
                var window = el("e9", "AXWindow", "Script Console", frame: ScreenRect(x: 464, y: 408, width: 800, height: 300))
                window.focused = true
                state.elements.append(window)
                return .focusedElementChanged
            default:
                return nil
            }
        }
        let program = Program(steps: [Step(id: 1, action: .click, target: Target(ref: "e1")), Step(id: 2, action: .key, text: "end"),
                                      Step(id: 3, action: .type, text: "abc")])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "type abc into the console", explicit: true))
        #expect(!d.performed.contains(.type("abc")), "\(r.compactText)")
        #expect(r.compactText.contains("no control has keyboard focus"), "\(r.compactText)")
    }

    @Test func keysThatMoveWithinAFieldKeepItTheTypingTarget() {
        #expect(TaskEngine.staysInField(Step(id: 1, action: .key, text: "end")))
        #expect(TaskEngine.staysInField(Step(id: 1, action: .wait, amount: 300)))
        #expect(!TaskEngine.staysInField(Step(id: 1, action: .key, text: "tab")), "Tab moves on to another field")
        #expect(!TaskEngine.staysInField(Step(id: 1, action: .key, text: "cmd+end")))
        #expect(!TaskEngine.staysInField(Step(id: 1, action: .key, target: Target(ref: "e2"), text: "end")))
    }

    @Test func typingIntoAPanelThatIsNotShownFailsInsteadOfReportingOk() async {
        let d = FakeDesktop()
        d.toolkit = "qt"
        var console = el("e1", "AXTextArea", "Script Console", value: ">> ", frame: ScreenRect(x: 469, y: 432, width: 790, height: 271))
        console.windowRef = "w2"
        console.focused = true
        d.mutate {
            $0.windows = [WindowInfo(ref: "w2", title: "Script Console", role: "AXWindow", subrole: "AXUnknown",
                                     frame: ScreenRect(x: 464, y: 408, width: 800, height: 300), isFocused: true, windowId: 2), Self.main]
            $0.elements = [console]
        }
        d.offscreenWindows = [2]
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .type, target: Target(ref: "e1"), text: "run(\"make_scene.js\")")]),
            request: GoalRequest(app: "Fake", goal: "run the build script in the console", explicit: true))
        #expect(!d.performed.contains(.type("run(\"make_scene.js\")")), "\(r.compactText)")
        #expect(r.status != .succeeded && r.status != .completed, "\(r.compactText)")
    }
}
