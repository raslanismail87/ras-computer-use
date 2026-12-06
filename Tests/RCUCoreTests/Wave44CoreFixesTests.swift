import Foundation
import Testing
@testable import RCUCore

@Suite(.serialized) struct Wave44CoreFixesTests {

    /// Wrapper around `FakeDesktop` supporting live `refresh`, configurable `setValue` refusal per role,
    /// and fine-grained background vs foreground focus/key behavior.
    final class Wave44Desktop: DesktopIO, @unchecked Sendable {
        let base = FakeDesktop()
        private let lock = NSLock()
        private var _refuseSetValueRoles: Set<String> = []
        private var _refuseBackgroundFocus = false
        private var _performLog: [(action: PrimitiveAction, preference: DeliveryPreference)] = []

        var refuseSetValueRoles: Set<String> {
            get { lock.withLock { _refuseSetValueRoles } }
            set { lock.withLock { _refuseSetValueRoles = newValue } }
        }

        var refuseBackgroundFocus: Bool {
            get { lock.withLock { _refuseBackgroundFocus } }
            set { lock.withLock { _refuseBackgroundFocus = newValue } }
        }

        var performLog: [(action: PrimitiveAction, preference: DeliveryPreference)] {
            lock.withLock { _performLog }
        }

        func frontmostApp() async -> AppRef? { await base.frontmostApp() }
        func resolveApp(_ query: String?) async throws -> AppRef { try await base.resolveApp(query) }
        func launch(_ query: String) async throws -> AppRef { try await base.launch(query) }
        func activate(_ app: AppRef) async throws { try await base.activate(app) }
        func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot {
            try await base.snapshot(app, options: options)
        }
        func menuIndex(_ app: AppRef) async throws -> [MenuCommand] { try await base.menuIndex(app) }
        func capture(_ target: CaptureTarget) async throws -> CapturedImage { try await base.capture(target) }
        func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data {
            try base.encodeJPEG(image, maxSide: maxSide, quality: quality)
        }
        func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox] {
            try await base.ocr(region, in: app)
        }
        func events(for app: AppRef) async -> AsyncStream<UIEvent> { await base.events(for: app) }
        func watchRegion(_ rect: ScreenRect) async throws -> any RegionWatch { try await base.watchRegion(rect) }
        func refresh(_ handle: ElementHandle, app: AppRef) async -> UIElement? {
            base.state.elements.first { $0.ref == handle.ref }
        }
        func focusedElement(_ app: AppRef) async -> UIElement? { await base.focusedElement(app) }
        func fileExists(_ path: String) -> Bool { base.fileExists(path) }
        func fileStamp(_ path: String) -> FileStamp? { base.fileStamp(path) }
        func settle(_ app: AppRef) async { await base.settle(app) }

        func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference) async throws -> ActionOutcome {
            lock.withLock { _performLog.append((action, preference)) }
            if case .setValue(let h, _) = action {
                let role = base.state.elements.first { $0.ref == h.ref }?.role
                if let role, refuseSetValueRoles.contains(role) {
                    return ActionOutcome(mode: .accessibility, honored: false, durationMs: 0.1)
                }
            }
            if case .focus = action, preference == .backgroundFirst, refuseBackgroundFocus {
                return ActionOutcome(mode: .background, honored: false, durationMs: 0.1)
            }
            return try await base.perform(action, on: app, preference: preference)
        }
    }

    // MARK: 1. `set` on `AXPopUpButton`, `AXMenuButton` & `AXSlider`

    @Test func popUpButtonSetSelectsWebMenuListOptionWithoutHijackingSiblingSelect() async {
        let d = Wave44Desktop()
        d.refuseSetValueRoles = ["AXPopUpButton"]
        d.base.focusRefused = ["e1", "e2"]

        let webArea = el("e0", "AXWebArea", "Checkout", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), actions: [])
        var shipping = el("e1", "AXPopUpButton", "Shipping", value: "Standard", frame: ScreenRect(x: 40, y: 80, width: 180, height: 26), actions: ["AXPress", "AXShowMenu"])
        shipping.parentRef = "e0"
        var billing = el("e2", "AXPopUpButton", "Billing", value: "Standard", frame: ScreenRect(x: 40, y: 140, width: 180, height: 26), actions: ["AXPress", "AXShowMenu"])
        billing.parentRef = "e0"

        // Sibling `<select>` already exposes `AXMenuListPopup` / `AXMenuListOption` children in the AX tree.
        var billingPopup = el("e20", "AXMenuListPopup", nil, frame: ScreenRect(x: 40, y: 166, width: 180, height: 60), actions: [])
        billingPopup.parentRef = "e2"
        var billingOpt = el("e21", "AXMenuListOption", "Express", frame: ScreenRect(x: 40, y: 168, width: 180, height: 24), actions: ["AXPress"])
        billingOpt.parentRef = "e20"

        d.base.mutate { $0.elements = [webArea, shipping, billing, billingPopup, billingOpt] }
        d.base.react = { action, state in
            switch action {
            case .press(let h) where h.ref == "e1":
                var popup = el("e10", "AXMenuListPopup", nil, frame: ScreenRect(x: 40, y: 106, width: 180, height: 60), actions: [])
                popup.parentRef = "e1"
                var opt1 = el("e11", "AXMenuListOption", "Standard", frame: ScreenRect(x: 40, y: 108, width: 180, height: 24), actions: ["AXPress"])
                opt1.parentRef = "e10"
                var opt2 = el("e12", "AXMenuListOption", "Express", frame: ScreenRect(x: 40, y: 134, width: 180, height: 24), actions: ["AXPress"])
                opt2.parentRef = "e10"
                state.elements.append(contentsOf: [popup, opt1, opt2])
                return .menuOpened
            case .press(let h) where h.ref == "e12":
                if let i = state.elements.firstIndex(where: { $0.ref == "e1" }) { state.elements[i].value = "Express" }
                state.elements.removeAll { ["e10", "e11", "e12"].contains($0.ref) }
                return .valueChanged
            case .press(let h) where h.ref == "e21":
                if let i = state.elements.firstIndex(where: { $0.ref == "e2" }) { state.elements[i].value = "Express" }
                return .valueChanged
            default:
                return nil
            }
        }

        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "Express")]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true)
        )
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(d.base.state.elements.first { $0.ref == "e1" }?.value == "Express")
        #expect(d.base.state.elements.first { $0.ref == "e2" }?.value == "Standard", "must not hijack sibling <select> option")
    }

    @Test func popUpButtonAndMenuButtonSetSelectMenuItemViaChoosePopupItem() async {
        // 1. AXPopUpButton opening AXMenu -> AXMenuItem
        let d1 = Wave44Desktop()
        d1.refuseSetValueRoles = ["AXPopUpButton"]
        d1.base.focusRefused = ["e1"]
        let formatPopup = el("e1", "AXPopUpButton", "Format", value: "JPEG", frame: ScreenRect(x: 60, y: 80, width: 140, height: 26), actions: ["AXPress", "AXShowMenu"])
        d1.base.mutate { $0.elements = [formatPopup] }
        d1.base.react = { action, state in
            switch action {
            case .press(let h) where h.ref == "e1":
                var menu = el("e10", "AXMenu", nil, frame: ScreenRect(x: 60, y: 106, width: 140, height: 56), actions: [])
                menu.parentRef = "e1"
                var m1 = el("e11", "AXMenuItem", "JPEG", frame: ScreenRect(x: 60, y: 108, width: 140, height: 24), actions: ["AXPress"])
                m1.parentRef = "e10"
                var m2 = el("e12", "AXMenuItem", "PNG", frame: ScreenRect(x: 60, y: 134, width: 140, height: 24), actions: ["AXPress"])
                m2.parentRef = "e10"
                state.elements.append(contentsOf: [menu, m1, m2])
                return .menuOpened
            case .press(let h) where h.ref == "e12":
                state.elements[0].value = "PNG"
                state.elements.removeAll { ["e10", "e11", "e12"].contains($0.ref) }
                return .valueChanged
            default:
                return nil
            }
        }
        let r1 = await TaskEngine(desktop: d1, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .set, target: Target(role: "AXPopUpButton", label: "Format"), text: "PNG")]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true)
        )
        #expect(r1.status == .completed, "\(r1.compactText)")
        #expect(d1.base.state.elements.first { $0.ref == "e1" }?.value == "PNG")

        // 2. AXMenuButton opening descendant AXMenu -> AXMenuItem (reporting selection via title)
        let d2 = Wave44Desktop()
        d2.refuseSetValueRoles = ["AXMenuButton"]
        d2.base.focusRefused = ["e1"]
        let blendBtn = el("e1", "AXMenuButton", "Normal", value: nil, frame: ScreenRect(x: 60, y: 80, width: 140, height: 26), actions: ["AXPress", "AXShowMenu"])
        d2.base.mutate { $0.elements = [blendBtn] }
        d2.base.react = { action, state in
            switch action {
            case .press(let h) where h.ref == "e1":
                var menu = el("e10", "AXMenu", nil, frame: ScreenRect(x: 60, y: 106, width: 140, height: 56), actions: [])
                menu.parentRef = "e1"
                var m1 = el("e11", "AXMenuItem", "Normal", frame: ScreenRect(x: 60, y: 108, width: 140, height: 24), actions: ["AXPress"])
                m1.parentRef = "e10"
                var m2 = el("e12", "AXMenuItem", "Multiply", frame: ScreenRect(x: 60, y: 134, width: 140, height: 24), actions: ["AXPress"])
                m2.parentRef = "e10"
                state.elements.append(contentsOf: [menu, m1, m2])
                return .menuOpened
            case .press(let h) where h.ref == "e12":
                state.elements[0].title = "Multiply"
                state.elements.removeAll { ["e10", "e11", "e12"].contains($0.ref) }
                return .valueChanged
            default:
                return nil
            }
        }
        let r2 = await TaskEngine(desktop: d2, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "Multiply")]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true)
        )
        #expect(r2.status == .completed, "\(r2.compactText)")
        #expect(d2.base.state.elements.first { $0.ref == "e1" }?.title == "Multiply")
    }

    @Test func webPopUpButtonFallsBackToTypePrefixAndReturnWhenNoAXMenuOpens() async {
        let d = Wave44Desktop()
        d.refuseSetValueRoles = ["AXPopUpButton"]
        let webArea = el("e0", "AXWebArea", "Form", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), actions: [])
        var selectEl = el("e1", "AXPopUpButton", "Country", value: "Germany", frame: ScreenRect(x: 50, y: 80, width: 180, height: 26), actions: ["AXPress"])
        selectEl.parentRef = "e0"
        d.base.mutate { $0.elements = [webArea, selectEl] }

        final class PendingChoice: @unchecked Sendable {
            private let lock = NSLock()
            private var buffered = ""
            func append(_ s: String) { lock.withLock { buffered += s } }
            func take() -> String { lock.withLock { defer { buffered = "" }; return buffered } }
        }
        let pending = PendingChoice()
        d.base.react = { action, state in
            switch action {
            case .type(let t):
                if state.elements.first(where: { $0.ref == "e1" })?.focused == true {
                    pending.append(t)
                }
                return nil
            case .key(let k) where k.key == "return":
                let typed = pending.take().lowercased()
                if typed.hasPrefix("switz"), let i = state.elements.firstIndex(where: { $0.ref == "e1" }) {
                    state.elements[i].value = "Switzerland"
                    return .valueChanged
                }
                return nil
            default:
                return nil
            }
        }

        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "Switzerland")]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true)
        )
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(d.base.state.elements.first { $0.ref == "e1" }?.value == "Switzerland")
        #expect(d.base.performed.contains { if case .type(let s) = $0 { return s == "Switzerland" }; return false })
        #expect(d.base.performed.contains { if case .key(let k) = $0 { return k.key == "return" }; return false })
    }

    @Test func sliderSetUsesProportionalClickAndBoundedArrowStepsWhenSetValueUnhonored() async {
        let d = Wave44Desktop()
        d.refuseSetValueRoles = ["AXSlider"]
        d.base.focusRefused = ["e1"]
        let frame = ScreenRect(x: 100, y: 200, width: 200, height: 20)
        let slider = el("e1", "AXSlider", "Volume", value: "20", frame: frame, actions: [])
        d.base.mutate { $0.elements = [slider] }

        d.base.react = { action, state in
            guard let i = state.elements.firstIndex(where: { $0.ref == "e1" }) else { return nil }
            switch action {
            case .click(let p, _, _, _) where frame.contains(p):
                // Simulate Chromium range quantization landing 3 units short of 75.
                let frac = max(0.0, min(1.0, (p.x - frame.minX) / frame.width))
                let approx = Int((frac * 100.0).rounded()) - 3
                state.elements[i].value = "\(max(0, min(100, approx)))"
                return .valueChanged
            case .key(let k) where k.key == "right":
                let cur = Int(state.elements[i].value ?? "0") ?? 0
                state.elements[i].value = "\(min(100, cur + 1))"
                return .valueChanged
            case .key(let k) where k.key == "left":
                let cur = Int(state.elements[i].value ?? "0") ?? 0
                state.elements[i].value = "\(max(0, cur - 1))"
                return .valueChanged
            default:
                return nil
            }
        }

        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "75")]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true)
        )
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(d.base.state.elements.first { $0.ref == "e1" }?.value == "75")
        let arrowCount = d.base.performed.filter {
            if case .key(let k) = $0 { return k.key == "right" || k.key == "left" }
            return false
        }.count
        #expect(arrowCount >= 1 && arrowCount <= 8, "expected bounded arrow refinement steps, got \(arrowCount)")
    }

    @Test func sliderHelpersEnforceUnitRangeInferenceOrientationAndURLDetection() {
        #expect(TaskEngine.sliderBounds(target: 0.5, currentValue: "0.2") == (0.0, 1.0))
        #expect(TaskEngine.sliderBounds(target: 0.5, currentValue: "0,2") == (0.0, 1.0))
        #expect(TaskEngine.sliderBounds(target: 0.5, currentValue: "50") == (0.0, 100.0))
        #expect(TaskEngine.sliderBounds(target: 0.0, currentValue: "0.2") == (0.0, 100.0))
        #expect(TaskEngine.sliderBounds(target: 1.0, currentValue: "0.2") == (0.0, 100.0))
        #expect(TaskEngine.sliderBounds(target: 75.0, currentValue: "50%") == (0.0, 100.0))

        let horiz = ScreenRect(x: 100, y: 50, width: 200, height: 20)
        let p0 = TaskEngine.sliderClickPoint(frame: horiz, fraction: 0.0)
        let p50 = TaskEngine.sliderClickPoint(frame: horiz, fraction: 0.5)
        let p100 = TaskEngine.sliderClickPoint(frame: horiz, fraction: 1.0)
        #expect(horiz.contains(p0) && horiz.contains(p50) && horiz.contains(p100))
        #expect(p0.x < p50.x && p50.x < p100.x && p50.y == horiz.center.y)

        let vert = ScreenRect(x: 50, y: 100, width: 20, height: 200)
        let v0 = TaskEngine.sliderClickPoint(frame: vert, fraction: 0.0)
        let v100 = TaskEngine.sliderClickPoint(frame: vert, fraction: 1.0)
        #expect(vert.contains(v0) && vert.contains(v100) && v0.y > v100.y && v0.x == vert.center.x)

        #expect(TaskEngine.isNavigableURLInput("http://127.0.0.1:8080/form\n"))
        #expect(TaskEngine.isNavigableURLInput("https://example.com/path\n"))
        #expect(!TaskEngine.isNavigableURLInput("http://example.com"))
        #expect(!TaskEngine.isNavigableURLInput("plain text\n"))
    }

    // MARK: 2. Save/Open Panel `Cmd+Shift+G` Key-Window Isolation

    @Test func openGoToSheetRaisesUnfocusedSavePanelAndFocusesNameFieldBeforeCmdShiftG() async throws {
        let d = Wave44Desktop()
        // Main document window (`w1`) is currently focused; standalone save panel (`w2`) is NOT key yet.
        let mainWin = WindowInfo(ref: "w1", title: "Krita", role: "AXWindow", subrole: "AXStandardWindow",
                                 frame: ScreenRect(x: 0, y: 0, width: 1200, height: 800), isMain: true, isFocused: true, windowId: 1)
        let panelWin = WindowInfo(ref: "w2", title: "Export", role: "AXWindow", subrole: "AXDialog",
                                  frame: ScreenRect(x: 300, y: 200, width: 600, height: 400), isMain: false, isFocused: false, windowId: 2)
        let nameField = el("e1", "AXTextField", "Save As:", value: "out.png", id: "saveAsNameTextField",
                           frame: ScreenRect(x: 400, y: 230, width: 300, height: 22), window: "w2")
        let saveBtn = el("e2", "AXButton", "Save", id: "OKButton", frame: ScreenRect(x: 800, y: 560, width: 80, height: 26), window: "w2")
        let cancelBtn = el("e3", "AXButton", "Cancel", id: "CancelButton", frame: ScreenRect(x: 700, y: 560, width: 80, height: 26), window: "w2")
        d.base.mutate {
            $0.windows = [mainWin, panelWin]
            $0.elements = [nameField, saveBtn, cancelBtn]
        }

        final class PanelKeyState: @unchecked Sendable {
            private let lock = NSLock()
            private var _panelRaised = false
            private var _leakedToMainWindow = false
            var panelRaised: Bool {
                get { lock.withLock { _panelRaised } }
                set { lock.withLock { _panelRaised = newValue } }
            }
            var leakedToMainWindow: Bool {
                get { lock.withLock { _leakedToMainWindow } }
                set { lock.withLock { _leakedToMainWindow = newValue } }
            }
        }
        let keyState = PanelKeyState()

        d.base.react = { action, state in
            switch action {
            case .raise(let h) where h.ref == "w2":
                keyState.panelRaised = true
                for i in state.windows.indices { state.windows[i].isFocused = (state.windows[i].ref == "w2") }
                return .focusedWindowChanged
            case .key(let k) where SafetyGate.canonical(k).description == "cmd+shift+g":
                let panelFocused = state.windows.first { $0.ref == "w2" }?.isFocused == true
                let fieldFocused = state.elements.first { $0.ref == "e1" }?.focused == true
                if panelFocused && fieldFocused {
                    state.elements.append(el("e9", "AXTextField", id: "PathTextField",
                                             frame: ScreenRect(x: 420, y: 300, width: 360, height: 22), window: "w2"))
                    return .sheetCreated
                } else {
                    keyState.leakedToMainWindow = true
                    return nil
                }
            default:
                return nil
            }
        }

        let hub = WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: nil)
        let before = try await d.snapshot(d.base.app, options: SnapshotOptions())
        let (sheetField, _) = try await SystemDialogs.openGoToSheet(waits: hub, app: d.base.app, before: before)
        #expect(sheetField.ref == "e9")
        #expect(!keyState.leakedToMainWindow, "Cmd+Shift+G leaked to the main document window")
        #expect(keyState.panelRaised)

        let actions = d.performLog.map(\.action)
        let raiseIdx = actions.firstIndex { if case .raise(let h) = $0 { return h.ref == "w2" }; return false }
        let focusIdx = actions.firstIndex { if case .focus(let h) = $0 { return h.ref == "e1" }; return false }
        let keyIdx = actions.firstIndex { if case .key(let k) = $0 { return SafetyGate.canonical(k).description == "cmd+shift+g" }; return false }
        #expect(raiseIdx != nil && focusIdx != nil && keyIdx != nil, "actions: \(actions)")
        if let r = raiseIdx, let f = focusIdx, let k = keyIdx {
            #expect(r < k && f < k, "raise (\(r)) and focus (\(f)) must precede Cmd+Shift+G (\(k))")
        }
    }

    @Test func openGoToSheetRaisesUnfocusedOpenPanelBeforeCmdShiftG() async throws {
        let d = Wave44Desktop()
        let mainWin = WindowInfo(ref: "w1", title: "Krita", role: "AXWindow", subrole: "AXStandardWindow",
                                 frame: ScreenRect(x: 0, y: 0, width: 1200, height: 800), isMain: true, isFocused: true, windowId: 1)
        let openWin = WindowInfo(ref: "w2", title: "Open", role: "AXWindow", subrole: "AXDialog",
                                 frame: ScreenRect(x: 300, y: 200, width: 600, height: 400), isMain: false, isFocused: false, windowId: 2)
        d.base.mutate {
            $0.windows = [mainWin, openWin]
            $0.elements = [
                el("e1", "AXPopUpButton", "Where:", value: "Documents", id: "where popup", frame: ScreenRect(x: 400, y: 230, width: 200, height: 24), window: "w2"),
                el("e2", "AXButton", "Open", id: "OKButton", frame: ScreenRect(x: 800, y: 560, width: 80, height: 26), window: "w2"),
                el("e3", "AXButton", "Cancel", id: "CancelButton", frame: ScreenRect(x: 700, y: 560, width: 80, height: 26), window: "w2"),
            ]
        }
        d.base.react = { action, state in
            switch action {
            case .raise(let h) where h.ref == "w2":
                for i in state.windows.indices { state.windows[i].isFocused = (state.windows[i].ref == "w2") }
                return .focusedWindowChanged
            case .key(let k) where SafetyGate.canonical(k).description == "cmd+shift+g":
                guard state.windows.first(where: { $0.ref == "w2" })?.isFocused == true else { return nil }
                state.elements.append(el("e9", "AXTextField", id: "PathTextField",
                                         frame: ScreenRect(x: 420, y: 300, width: 360, height: 22), window: "w2"))
                return .sheetCreated
            default:
                return nil
            }
        }
        let hub = WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: nil)
        let before = try await d.snapshot(d.base.app, options: SnapshotOptions())
        let (sheetField, _) = try await SystemDialogs.openGoToSheet(waits: hub, app: d.base.app, before: before)
        #expect(sheetField.ref == "e9")
    }

    // MARK: 3. `launch` / `activate` `-> window "."` Idempotence & Browser `cmd+t` / URL Focus Settle

    @Test func launchAndActivateWindowDotSatisfyImmediatelyWhenWindowAlreadyExists() async {
        let d = FakeDesktop()
        d.running = true
        d.mutate {
            $0.windows = [WindowInfo(ref: "w1", title: "Krita", role: "AXWindow",
                                     frame: ScreenRect(x: 0, y: 0, width: 1200, height: 800), isMain: true, isFocused: true, windowId: 10)]
        }

        let start = DispatchTime.now()
        let launchProg = Program(steps: [
            Step(id: 1, action: .launch, text: "Krita", expect: .windowAppears("."), timeoutMs: 25_000),
            Step(id: 2, action: .activate, expect: .windowAppears("."), timeoutMs: 5_000),
        ])
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: launchProg,
            request: GoalRequest(app: "Krita", goal: "act", explicit: true)
        )
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(elapsedMs < 1500, "launch/activate -> window \".\" with pre-existing window must satisfy immediately, took \(elapsedMs) ms")

        // Verify WaitHub.windowListed directly for `.` with windows present vs absent.
        let snapWithWin = Snapshot(id: 1, app: d.app, windows: d.state.windows, elements: [], focusedRef: nil, truncated: false, durationMs: 0)
        let snapNoWin = Snapshot(id: 2, app: d.app, windows: [], elements: [], focusedRef: nil, truncated: false, durationMs: 0)
        #expect(WaitHub.windowListed(.windowAppears("."), snapWithWin))
        #expect(!WaitHub.windowListed(.windowAppears("."), snapNoWin))

        // Cold launch (`running == false`, 0 windows initially): still waits until a window appears.
        let cold = FakeDesktop()
        cold.running = false
        cold.mutate { $0.windows = [] }
        let coldTask = Task {
            try? await Task.sleep(nanoseconds: 60_000_000)
            cold.mutate {
                $0.windows = [WindowInfo(ref: "w1", title: "Krita", role: "AXWindow",
                                         frame: ScreenRect(x: 0, y: 0, width: 1200, height: 800), isMain: true, isFocused: true, windowId: 11)]
            }
            cold.emit(.windowCreated)
        }
        let coldRes = await TaskEngine(desktop: cold, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .launch, text: "Krita", expect: .windowAppears("."), timeoutMs: 3000)]),
            request: GoalRequest(app: "Krita", goal: "act", explicit: true)
        )
        await coldTask.value
        #expect(coldRes.status == .completed, "\(coldRes.compactText)")
    }

    @Test func cmdTSettlesForNewTabAndURLTypeRetriesViaCmdLAndForegroundWhenBackgroundFocusDrops() async {
        // Scenario A: `cmd+t` mounts the new tab asynchronously after 60 ms; step 2 waits event-driven before snapshotting
        // and recovers unfocused address bar via `cmd+l`.
        let d = Wave44Desktop()
        d.refuseBackgroundFocus = true
        d.base.reactionDelayMs = 15

        let oldBar = el("e1", "AXTextField", "Smart Search Field", value: "http://127.0.0.1/order-received",
                        id: "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD", frame: ScreenRect(x: 200, y: 40, width: 400, height: 26))
        let oldPage = el("e2", "AXStaticText", "Order received", value: "Order received", frame: ScreenRect(x: 100, y: 120, width: 200, height: 24))
        d.base.mutate { $0.elements = [oldBar, oldPage] }

        d.base.react = { action, state in
            switch action {
            case .key(let k) where k.modifiers == [.command] && k.key == "t":
                // Simulate Safari taking ~60 ms to switch from the previous tab to the new blank tab.
                Task {
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    d.base.mutate { s in
                        s.elements.removeAll { $0.ref == "e2" }
                        if let i = s.elements.firstIndex(where: { $0.ref == "e1" }) {
                            s.elements[i].value = ""
                            s.elements[i].focused = false
                        }
                        s.elements.append(el("e3", "AXStaticText", "Start Page", value: "Start Page", frame: ScreenRect(x: 100, y: 120, width: 200, height: 24)))
                    }
                    d.base.emit(.focusedElementChanged)
                }
                return nil
            case .key(let k) where k.modifiers == [.command] && k.key == "l":
                if let i = state.elements.firstIndex(where: { $0.ref == "e1" }) {
                    state.elements[i].focused = true
                }
                return .focusedElementChanged
            case .type(let t):
                guard let i = state.elements.firstIndex(where: { $0.ref == "e1" && $0.focused }) else { return nil }
                state.elements[i].value = t.trimmingCharacters(in: .newlines)
                if t.contains("http://127.0.0.1:8080/form") && t.hasSuffix("\n") {
                    state.elements.append(el("e50", "AXTextField", "Customer", value: "", frame: ScreenRect(x: 100, y: 200, width: 240, height: 24)))
                }
                return .valueChanged
            default:
                return nil
            }
        }

        let program = Program(steps: [
            Step(id: 1, action: .key, text: "cmd+t"),
            Step(id: 2, action: .type, target: Target(role: "AXTextField", label: "Smart Search Field|Intelligentes Suchfeld"),
                 text: "http://127.0.0.1:8080/form\n", expect: .exists(Target(role: "AXTextField", label: "Customer")), timeoutMs: 4000),
        ])
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: program,
            request: GoalRequest(app: "Safari", goal: "act", explicit: true)
        )
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(d.base.state.elements.contains { $0.ref == "e50" && $0.title == "Customer" })
        #expect(d.performLog.contains { if case .key(let k) = $0.action { return k.modifiers == [.command] && k.key == "l" }; return false },
                "expected cmd+l focus retry for unfocused browser URL field")
        // Confirm `cmd+t` settled so the old tab's element was already replaced before step 2 finished.
        #expect(!d.base.state.elements.contains { $0.ref == "e2" })
    }

    @Test func urlTypeEscalatesToForegroundFocusWhenBackgroundCmdLAndFocusBothFail() async {
        let d = Wave44Desktop()
        d.refuseBackgroundFocus = true
        d.base.reactionDelayMs = 15
        let bar = el("e1", "AXTextField", "Smart Search Field", value: "",
                     id: "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD", frame: ScreenRect(x: 200, y: 40, width: 400, height: 26))
        d.base.mutate { $0.elements = [bar] }

        // Background `cmd+l` does nothing; only `.foreground` `focus` or `.foreground` `cmd+l` actually focuses the field.
        d.base.react = { action, state in
            switch action {
            case .type(let t):
                guard let i = state.elements.firstIndex(where: { $0.ref == "e1" && $0.focused }) else { return nil }
                state.elements[i].value = t.trimmingCharacters(in: .newlines)
                return .valueChanged
            default:
                return nil
            }
        }

        let program = Program(steps: [
            Step(id: 1, action: .type, target: Target(role: "AXTextField", label: "Smart Search Field"),
                 text: "https://example.com/checkout\n",
                 expect: .valueEquals(Target(ref: "e1"), "https://example.com/checkout"), timeoutMs: 2000),
        ])
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: program,
            request: GoalRequest(app: "Safari", goal: "act", explicit: true)
        )
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(d.base.state.elements.first { $0.ref == "e1" }?.value == "https://example.com/checkout")
        #expect(d.performLog.contains { if case .focus = $0.action, $0.preference == .foreground { return true }; return false })
        #expect(d.performLog.contains { if case .type = $0.action, $0.preference == .foreground { return true }; return false })
    }
}
