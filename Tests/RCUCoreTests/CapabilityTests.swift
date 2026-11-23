import Foundation
import Testing
@testable import RCUCore

@Suite struct ArithmeticTests {
    @Test func expressionsAreWorkedOutExactly() {
        #expect(Arithmetic.evaluate("1234*5678-91").map(Arithmetic.format) == "7006561")
        #expect(Arithmetic.evaluate("1234 × 5678 − 91").map(Arithmetic.format) == "7006561")
        #expect(Arithmetic.evaluate("(48*12+7)/2").map(Arithmetic.format) == "291.5")
        #expect(Arithmetic.evaluate("-3+5*(2-7)").map(Arithmetic.format) == "-28")
        #expect(Arithmetic.evaluate("10/0") == nil)
        #expect(Arithmetic.evaluate("2+") == nil)
        #expect(Arithmetic.evaluate("rm -rf") == nil)
        #expect(Program.substitute("{={e}}", ["e": "48*12+7"]) == "583")
        #expect(Program.substitute("total {=x} stays", [:]) == "total {=x} stays")
    }
}

@Suite struct ColourCheckTests {
    static func image(_ c: (UInt8, UInt8, UInt8), width: Int = 100, height: Int = 100) -> CapturedImage {
        var px = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) { px[i * 4] = c.0; px[i * 4 + 1] = c.1; px[i * 4 + 2] = c.2 }
        return CapturedImage(width: width, height: height, pixels: px, origin: ScreenPoint(x: 0, y: 0), scale: 1)
    }

    @Test func aColourCheckReadsThePixelsTheElementShows() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXGroup", "ContentArea", frame: ScreenRect(x: 10, y: 10, width: 60, height: 60))] }
        d.captureImage = Self.image((0x3A, 0x7B, 0xD5))
        let hub = WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: nil)
        #expect(await hub.evaluate(.colorIs(Target(ref: "e1"), "#3A7BD5"), app: d.app))
        #expect(await hub.evaluate(.colorIs(Target(ref: "w1", relative: ScreenPoint(x: 0.05, y: 0.05)), "#3A7BD5"), app: d.app))
        #expect(!(await hub.evaluate(.colorIs(Target(ref: "e1"), "#FF0000"), app: d.app)))
        d.captureImage = Self.image((0x40, 0x80, 0xD0))
        #expect(await hub.evaluate(.colorIs(Target(ref: "e1"), "#3A7BD5"), app: d.app), "capture noise within tolerance")
    }

    @Test func colourChecksProveAnOutcomeAndBindAcrossReplans() {
        #expect(TaskEngine.provesOutcome(.colorIs(Target(ref: "e1"), "#3A7BD5")))
        #expect(TaskEngine.mergedDone(.colorIs(Target(ref: "e1"), "#3A7BD5"), .windowGone("Farbe")) == .all([.colorIs(Target(ref: "e1"), "#3A7BD5"), .windowGone("Farbe")]))
    }
}

@Suite struct RelativeTargetTests {
    static func board() -> Snapshot {
        var s = snap([
            el("e40", "AXImage", frame: ScreenRect(x: 0, y: 70, width: 1000, height: 800)),
            el("e46", "AXGroup", "Toolbar", frame: ScreenRect(x: 400, y: 80, width: 300, height: 40)),
            el("e47", "AXButton", "Preview", frame: ScreenRect(x: 420, y: 85, width: 30, height: 30)),
        ], windows: [WindowInfo(ref: "w1", title: "Board", role: "AXWindow", frame: ScreenRect(x: 0, y: 30, width: 1000, height: 840),
                                isMain: true, isFocused: true, windowId: 7)])
        s.elements[2].parentRef = "e46"
        return s
    }

    @Test func aBlankContentAreaPointResolvesFromTheLiveFrame() throws {
        let r = try Resolver.relative(Target(ref: "e40", relative: ScreenPoint(x: 0.25, y: 0.5)), in: Self.board())
        #expect(r.point == ScreenPoint(x: 250, y: 470))
    }

    @Test func aPointUnderAToolbarIsRefused() {
        #expect(throws: ResolveError.self) { try Resolver.relative(Target(ref: "e40", relative: ScreenPoint(x: 0.43, y: 0.02)), in: Self.board()) }
        #expect(throws: ResolveError.self) { try Resolver.relative(Target(ref: "e40", relative: ScreenPoint(x: 0.6, y: 0.03)), in: Self.board()) }
    }

    @Test func aDialogInFrontOrAMovedContentAreaIsRevalidated() throws {
        var s = Self.board()
        s.windows[0].isFocused = false
        s.windows.append(WindowInfo(ref: "w2", title: "", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 200, y: 300, width: 400, height: 300), isFocused: true))
        #expect(throws: ResolveError.self) { try Resolver.relative(Target(ref: "e40", relative: ScreenPoint(x: 0.3, y: 0.5)), in: s) }
        // The same fractions follow the contentArea when it moves.
        var moved = Self.board()
        moved.elements[0].frame = ScreenRect(x: 100, y: 170, width: 800, height: 600)
        #expect(try Resolver.relative(Target(ref: "e40", relative: ScreenPoint(x: 0.5, y: 0.5)), in: moved).point == ScreenPoint(x: 500, y: 470))
    }

    @Test func dragsBetweenContentAreaPointsUseLivePoints() async {
        let d = FakeDesktop()
        let s = Self.board()
        d.mutate { $0.windows = s.windows; $0.elements = s.elements }
        let program = Program(steps: [Step(id: 1, action: .drag, target: Target(ref: "e40", relative: ScreenPoint(x: 0.3, y: 0.3)),
                                           to: Target(ref: "e40", relative: ScreenPoint(x: 0.6, y: 0.6)))])
        _ = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "drag the item"))
        guard case .drag(let pts, _, _, _)? = d.performed.first(where: { if case .drag = $0 { return true }; return false }) else {
            Issue.record("no drag"); return
        }
        #expect(pts.first == ScreenPoint(x: 300, y: 310) && pts.last == ScreenPoint(x: 600, y: 550))
    }
}

@Suite struct ObservationStateTests {
    @Test func aWindowShowingAWebPageIsMarked() {
        let window = [WindowInfo(ref: "w1", title: "Board", role: "AXWindow", frame: ScreenRect(x: 0, y: 30, width: 1000, height: 840),
                                 isMain: true, isFocused: true)]
        var page = snap([el("e1", "AXWebArea", "Board", frame: ScreenRect(x: 0, y: 70, width: 1000, height: 800))], windows: window)
        page.app = AppRef(name: "Board", bundleId: "com.google.Chrome.app.abc", pid: 1)
        #expect(ObservationRenderer().render(page).hasPrefix("app: Board (com.google.Chrome.app.abc) content: web page"))
        // A native app showing a web view (definitions, an Electron window) keeps its own controls.
        var dictionary = page
        dictionary.app = AppRef(name: "Dictionary", bundleId: "com.apple.Dictionary", pid: 2)
        #expect(!ObservationRenderer().render(dictionary).contains("content: web page"))
        // A small embedded web view (help pane, ad) does not make the app a web page.
        var pane = snap([el("e1", "AXWebArea", "Help", frame: ScreenRect(x: 700, y: 70, width: 300, height: 300))], windows: window)
        pane.app = page.app
        #expect(!ObservationRenderer().render(pane).contains("content: web page"))
    }

    @Test func theBrowsersOwnControlsAreTold() {
        let window = [WindowInfo(ref: "w1", title: "Board", role: "AXWindow", frame: ScreenRect(x: 0, y: 30, width: 1000, height: 840),
                                 isMain: true, isFocused: true)]
        var s = snap([el("e1", "AXPopUpButton", "Customize and control Board", frame: ScreenRect(x: 960, y: 40, width: 24, height: 24)),
                      el("e2", "AXWebArea", "Board", frame: ScreenRect(x: 0, y: 70, width: 1000, height: 800)),
                      el("e3", "AXPopUpButton", frame: ScreenRect(x: 16, y: 87, width: 36, height: 36)),
                      el("e4", "AXSheet", "save", frame: ScreenRect(x: 300, y: 70, width: 400, height: 250)),
                      el("e5", "AXButton", "Save", frame: ScreenRect(x: 600, y: 280, width: 80, height: 26)),
                      el("e6", "AXButton", frame: ScreenRect(x: 12, y: 44, width: 16, height: 16))], windows: window)
        s.app = AppRef(name: "Board", bundleId: "com.google.Chrome.app.abc", pid: 1)
        s.elements[2].parentRef = "e2"
        s.elements[4].parentRef = "e4"
        s.elements[5].subrole = "AXCloseButton"
        #expect(ObservationRenderer.browserControls(s) == ["e1"])
        let text = ObservationRenderer().render(s)
        #expect(text.contains("\"Customize and control Board\" @960,40 24×24 [press,browser]"))
        #expect(!text.contains("Save\" @600,280 80×26 [press,browser]"))
    }

    @Test func enabledAndDisabledMenuCommandsDiffer() {
        let s = snap([el("e1", "AXButton", "OK")])
        let menu = [MenuCommand(path: ["File", "Save As"], enabled: false, shortcut: "insert"),
                    MenuCommand(path: ["File", "New"], enabled: true, shortcut: "cmd+n")]
        let current = ObservationRenderer().render(s, menu: menu)
        #expect(current.contains("File › Save As (insert) [disabled]") && current.contains("File › New (cmd+n)\n") || current.hasSuffix("File › New (cmd+n)"))
        let stale = ObservationRenderer().render(s, menu: menu, menuState: .stale)
        #expect(stale.contains("enabled states may be stale") && stale.contains("[disabled?]") && !stale.contains("[disabled]"))
    }

    @Test func aBlockingDialogIsNamedAsSuch() {
        var s = snap([el("e1", "AXButton", "OK", window: "w2")])
        s.windows = [WindowInfo(ref: "w1", title: "Doc", role: "AXWindow", isMain: true),
                     WindowInfo(ref: "w2", title: "", role: "AXWindow", subrole: "AXDialog", isFocused: true)]
        #expect(ObservationRenderer().render(s).contains("blocking"))
    }
}
