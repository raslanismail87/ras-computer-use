import Foundation
import Testing
@testable import RCUCore

/// Unit tests covering RCU 4.0 Wave 1 `RCUCore` changes (T1.1, T1.2, T1.3, T1.4, T1.6).
@Suite struct Wave1CoreTests {
    /// Lightweight wrapper over `FakeDesktop` exposing programmable Wave 1 `DesktopIO` seams.
    final class Wave1Desktop: DesktopIO, @unchecked Sendable {
        let base: FakeDesktop
        private let lock = NSLock()
        private var _openedFiles: [(path: String, pid: Int32)] = []
        private var _windowExistsHandler: (@Sendable (UInt32) -> Bool?)?
        private var _windowExistsCalls: [UInt32] = []
        private var _pathFieldClosedHandler: (@Sendable (Int32) -> Bool?)?
        private var _pathFieldClosedCalls = 0
        private var _observedPIDs: [Int32] = []
        private var _unobservedPIDs: [Int32] = []
        private var _windowListSnapshots = 0
        private var _fullSnapshots = 0
        private var _unansweredWindowLists = false
        private var _provideHeaderCheck = false

        init(_ base: FakeDesktop = FakeDesktop()) { self.base = base }

        var openedFiles: [(path: String, pid: Int32)] { lock.withLock { _openedFiles } }
        var windowExistsCalls: [UInt32] { lock.withLock { _windowExistsCalls } }
        var pathFieldClosedCalls: Int { lock.withLock { _pathFieldClosedCalls } }
        var observedPIDs: [Int32] { lock.withLock { _observedPIDs } }
        var unobservedPIDs: [Int32] { lock.withLock { _unobservedPIDs } }
        var windowListSnapshots: Int { lock.withLock { _windowListSnapshots } }
        var fullSnapshots: Int { lock.withLock { _fullSnapshots } }

        func setWindowExistsHandler(_ handler: (@Sendable (UInt32) -> Bool?)?) {
            lock.withLock { _windowExistsHandler = handler }
        }
        func setPathFieldClosedHandler(_ handler: (@Sendable (Int32) -> Bool?)?) {
            lock.withLock { _pathFieldClosedHandler = handler }
        }
        func setUnansweredWindowLists(_ flag: Bool) {
            lock.withLock { _unansweredWindowLists = flag }
        }
        func setProvideHeaderCheck(_ flag: Bool) {
            lock.withLock { _provideHeaderCheck = flag }
        }

        func frontmostApp() async -> AppRef? { await base.frontmostApp() }
        func resolveApp(_ query: String?) async throws -> AppRef { try await base.resolveApp(query) }
        func launch(_ query: String) async throws -> AppRef { try await base.launch(query) }
        func activate(_ app: AppRef) async throws { try await base.activate(app) }
        func menuIndex(_ app: AppRef) async throws -> [MenuCommand] { try await base.menuIndex(app) }
        func capture(_ target: CaptureTarget) async throws -> CapturedImage { try await base.capture(target) }
        func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data { try base.encodeJPEG(image, maxSide: maxSide, quality: quality) }
        func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox] { try await base.ocr(region, in: app) }
        func events(for app: AppRef) async -> AsyncStream<UIEvent> { await base.events(for: app) }
        func watchRegion(_ rect: ScreenRect) async throws -> any RegionWatch { try await base.watchRegion(rect) }
        func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference) async throws -> ActionOutcome {
            try await base.perform(action, on: app, preference: preference)
        }
        func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference, window: UInt32?) async throws -> ActionOutcome {
            try await base.perform(action, on: app, preference: preference, window: window)
        }
        func refresh(_ handle: ElementHandle, app: AppRef) async -> UIElement? {
            base.state.elements.first { $0.ref == handle.ref }
        }
        func focusedElement(_ app: AppRef) async -> UIElement? { await base.focusedElement(app) }
        func fileExists(_ path: String) -> Bool { base.fileExists(path) }
        func fileStamp(_ path: String) -> FileStamp? { base.fileStamp(path) }
        func textStyle(_ app: AppRef, element: ElementHandle?, text: String) async throws -> TextStyle {
            try await base.textStyle(app, element: element, text: text)
        }
        func settle(_ app: AppRef) async { await base.settle(app) }

        func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot {
            var s = try await base.snapshot(app, options: options)
            let isUnansweredList: Bool = lock.withLock {
                if options.maxElements == 0 {
                    _windowListSnapshots += 1
                    return _unansweredWindowLists
                }
                _fullSnapshots += 1
                return false
            }
            if isUnansweredList {
                // Specifically simulate `unanswered: true` with `truncated: false` to test the `!$0.unanswered` guard.
                s.unanswered = true
                s.truncated = false
                s.windows = []
            }
            return s
        }

        func windowHeaderCheck(_ app: AppRef) async -> WindowHeaderCheck? {
            guard lock.withLock({ _provideHeaderCheck }) else { return nil }
            let wins = base.state.windows
            let entries = wins.map {
                WindowHeaderCheck.WindowEntry(
                    windowId: $0.windowId,
                    frame: $0.frame,
                    isFocused: $0.isFocused,
                    isMain: $0.isMain,
                    isDialogOrSheet: $0.role == "AXSheet" || $0.subrole == "AXDialog" || $0.subrole == "AXSystemDialog",
                    placement: $0.placement
                )
            }
            return WindowHeaderCheck(
                windows: entries,
                hasDialogOrSheet: entries.contains(where: \.isDialogOrSheet),
                focusedWindowId: wins.first(where: \.isFocused)?.windowId,
                mainWindowId: wins.first(where: \.isMain)?.windowId
            )
        }

        func openFile(path: String, inApp app: AppRef) async throws {
            lock.withLock { _openedFiles.append((path, app.pid)) }
            let name = (path as NSString).lastPathComponent
            base.mutate { s in
                if !s.windows.isEmpty { s.windows[0].title = name }
            }
            base.emit(.titleChanged)
        }

        func windowExists(id: UInt32) async -> Bool? {
            let handler: (@Sendable (UInt32) -> Bool?)? = lock.withLock {
                _windowExistsCalls.append(id)
                return _windowExistsHandler
            }
            return handler?(id)
        }

        func pathFieldClosed(pid: Int32) async -> Bool? {
            let handler: (@Sendable (Int32) -> Bool?)? = lock.withLock {
                _pathFieldClosedCalls += 1
                return _pathFieldClosedHandler
            }
            return handler?(pid)
        }

        func observeTransientPID(_ pid: Int32) async {
            lock.withLock { _observedPIDs.append(pid) }
        }

        func unobserveTransientPID(_ pid: Int32) async {
            lock.withLock { _unobservedPIDs.append(pid) }
        }
    }

    // MARK: T1.1 — Draw `.regionChanged` Promotion

    @Test func drawRegionChangedProvesEffectAndPromotesDrawKind() {
        let canvas = el("e1", "AXGroup", "Canvas", frame: ScreenRect(x: 0, y: 0, width: 400, height: 300), actions: [])
        let before = Snapshot(
            id: 1,
            app: FakeDesktop().app,
            windows: [WindowInfo(ref: "w1", title: "Canvas", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true, isFocused: true)],
            elements: [canvas],
            focusedRef: nil,
            truncated: false,
            durationMs: 0
        )
        let drawStep = Step(id: 1, action: .draw, target: Target(ref: "e1"), text: "M 10 10 L 90 90", expect: .regionChanged(Target(ref: "e1")))
        let clickStep = Step(id: 2, action: .click, target: Target(ref: "e1"), expect: .regionChanged(Target(ref: "e1")))

        #expect(TaskEngine.provesEffect(.regionChanged(Target(ref: "e1")), for: .draw))
        #expect(!TaskEngine.provesEffect(.regionChanged(Target(ref: "e1")), for: .click))
        #expect(TaskEngine.showsEffect(.regionChanged(Target(ref: "e1")), step: drawStep, before: before, filesBefore: [:], stamp: { _ in nil }, focusCounts: false))
        #expect(!TaskEngine.showsEffect(.regionChanged(Target(ref: "e1")), step: clickStep, before: before, filesBefore: [:], stamp: { _ in nil }, focusCounts: false))
        #expect(TaskEngine.droppedKind(background: [.draw], effectShown: true, action: .draw, receipt: nil) == .draw)
    }

    @Test func verifiedForegroundDrawRetryPromotesSubsequentDraws() async {
        let d = FakeDesktop()
        let canvas = el("e1", "AXGroup", "Canvas", frame: ScreenRect(x: 100, y: 100, width: 400, height: 300), actions: [])
        d.mutate { $0.elements = [canvas] }
        d.backgroundUncertain = ["draw"]
        d.pixelWatch = true
        d.react = { action, state in
            guard case .draw = action else { return nil }
            state.image = CapturedImage(width: 4, height: 4, pixels: [UInt8](repeating: 42, count: 64), origin: ScreenPoint(x: 0, y: 0), scale: 1)
            return nil
        }
        let program = Program(steps: [
            Step(id: 1, action: .draw, target: Target(ref: "e1"), text: "M 10 10 L 80 80", expect: .regionChanged(Target(ref: "e1")), timeoutMs: 250),
            Step(id: 2, action: .draw, target: Target(ref: "e1"), text: "M 20 20 L 70 70"),
        ])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        let drawPrefs = d.performed.indices.compactMap { i -> DeliveryPreference? in
            if case .draw = d.performed[i] { return d.preferences[i] }
            return nil
        }
        #expect(drawPrefs == [.backgroundFirst, .foreground, .foreground], "\(r.compactText) prefs=\(drawPrefs)")
        #expect(r.summary.contains("did not take background strokes"), "\(r.summary)")
    }

    // MARK: T1.2 — Localized `AXIncrementor`, Async Readback & Qt `AXComboBox` `set`

    @Test func localizeNumericValueHandlesLocalesAndLeavesNonDecimalsUntouched() {
        // Live UI comma decimal wins even on English OS locale.
        #expect(TextEntryController.localizeNumericValue("3.5", fieldValue: "4,00 px", role: "AXIncrementor", localeDecimalSeparator: ".") == "3,5")
        #expect(TextEntryController.localizeNumericValue("12.25", fieldValue: "12,5%", role: "AXTextField", localeDecimalSeparator: ".") == "12,25")
        #expect(TextEntryController.localizeNumericValue("-0.75", fieldValue: "4,00 px", role: "AXIncrementor", localeDecimalSeparator: ".") == "-0,75")
        #expect(TextEntryController.localizeNumericValue("+1.5", fieldValue: "0,000", role: "AXIncrementor", localeDecimalSeparator: ".") == "+1,5")

        // Live UI dot decimal wins even on German OS locale.
        #expect(TextEntryController.localizeNumericValue("3,5", fieldValue: "4.00 px", role: "AXIncrementor", localeDecimalSeparator: ",") == "3.5")
        #expect(TextEntryController.localizeNumericValue("3.5", fieldValue: "4.00 px", role: "AXIncrementor", localeDecimalSeparator: ",") == "3.5")

        // AXIncrementor without a decimal separator in live value falls back to OS locale separator.
        #expect(TextEntryController.localizeNumericValue("3.5", fieldValue: "4 px", role: "AXIncrementor", localeDecimalSeparator: ",") == "3,5")
        #expect(TextEntryController.localizeNumericValue("3.5", fieldValue: nil, role: "AXIncrementor", localeDecimalSeparator: ",") == "3,5")
        #expect(TextEntryController.localizeNumericValue("3,5", fieldValue: "4 px", role: "AXIncrementor", localeDecimalSeparator: ".") == "3.5")

        // Non-incrementor with non-numeric live value stays untouched.
        #expect(TextEntryController.localizeNumericValue("3.5", fieldValue: "Notes", role: "AXTextField", localeDecimalSeparator: ",") == "3.5")

        // IPs, versions, paths, integers, and multi-separator strings are NEVER modified.
        for untouched in ["192.168.1.1", "1.2.3", "v1.2", "/tmp/file.txt", "~/notes.md", "42", "1,234.56", "3.5 px"] {
            #expect(TextEntryController.localizeNumericValue(untouched, fieldValue: "4,00 px", role: "AXIncrementor", localeDecimalSeparator: ",") == untouched)
        }
    }

    @Test func setSkipsIdempotentlyAndLocalizesGermanQtIncrementorWithAsyncReadback() async {
        // 1. Idempotent skip when live value already matches target (with unit + decimal equivalence).
        let skipDesktop = Wave1Desktop()
        skipDesktop.base.toolkit = "qt"
        skipDesktop.base.mutate { $0.elements = [el("e1", "AXIncrementor", "Größe", value: "4,00 px")] }
        let skipRes = await TaskEngine(desktop: skipDesktop, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "4.0")]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true)
        )
        #expect(skipRes.status == .completed, "\(skipRes.compactText)")
        #expect(skipDesktop.base.performed.isEmpty, "idempotent set should send zero input: \(skipDesktop.base.performed)")

        // 2. Non-matching string prefix must NOT idempotently skip ("Hello World" != "Hello").
        #expect(!TextEntryController.alreadyShowsExactValue("Hello World", wanted: "Hello"))
        #expect(TextEntryController.alreadyShowsExactValue("4,00 px", wanted: "4"))

        // 3. German Qt spinbox receives localized "3,5" and passes when AX flushes asynchronously 90 ms after Return.
        let d = Wave1Desktop()
        d.base.toolkit = "qt"
        d.base.reactionDelayMs = 0
        var spin = el("e1", "AXIncrementor", "Größe", value: "4,00 px")
        spin.focused = true
        d.base.mutate { $0.elements = [spin] }
        let pendingText = LockedBox<String?>(nil)
        d.base.onPerform = { [weak d] action in
            guard let d else { return }
            switch action {
            case .type(let t):
                pendingText.set(t)
                d.base.emit(.layoutChanged)
            case .key(let k) where k.key == "return":
                let typed = pendingText.get()
                Task {
                    try? await Task.sleep(nanoseconds: 90_000_000)
                    if typed == "3,5" {
                        d.base.mutate { $0.elements[0].value = "3,50 px" }
                        d.base.emit(.valueChanged)
                    }
                }
            default:
                break
            }
        }
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "3.5")]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true)
        )
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(d.base.performed.contains { if case .type("3,5") = $0 { return true }; return false }, "\(d.base.performed)")
        #expect(d.base.state.elements[0].value == "3,50 px")
    }

    @Test func nonEditableQtComboBoxSetSelectsFromPopupInsteadOfFailingFocus() async {
        let d = Wave1Desktop()
        d.base.toolkit = "qt"
        d.base.focusRefused = ["e1"]
        let combo = el("e1", "AXComboBox", "Glättung", value: "Einfach", frame: ScreenRect(x: 100, y: 100, width: 160, height: 26), actions: ["AXPress", "AXShowMenu"])
        d.base.mutate { $0.elements = [combo] }
        d.base.react = { action, state in
            switch action {
            case .click(let p, _, _, _) where combo.frame?.contains(p) == true:
                let list = el("e10", "AXList", nil, frame: ScreenRect(x: 100, y: 126, width: 160, height: 80), actions: [])
                var opt1 = el("e11", "AXRow", "Einfach", frame: ScreenRect(x: 100, y: 128, width: 160, height: 24))
                opt1.parentRef = "e10"
                var opt2 = el("e12", "AXRow", "Gewichtet", frame: ScreenRect(x: 100, y: 154, width: 160, height: 24))
                opt2.parentRef = "e10"
                state.elements.append(contentsOf: [list, opt1, opt2])
                return .menuOpened
            case .click(let p, _, _, _) where ScreenRect(x: 100, y: 154, width: 160, height: 24).contains(p):
                state.elements[0].value = "Gewichtet"
                state.elements.removeAll { ["e10", "e11", "e12"].contains($0.ref) }
                return .valueChanged
            default:
                return nil
            }
        }
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "Gewichtet")]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true)
        )
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(d.base.state.elements[0].value == "Gewichtet")
    }

    // MARK: T1.3 — Qt `needsPointerClick`, `!$0.unanswered` Fix & Zero-IPC `.windowGone`

    @Test func qtNeedsPointerClickClicksVisibleQtButtonsAndKeepsAXPressOutOfViewAndInPanels() {
        let qtApp = AppRef(name: "Krita", bundleId: "org.krita", pid: 77, toolkit: "qt")
        let appkitApp = AppRef(name: "TextEdit", bundleId: "com.apple.TextEdit", pid: 78, toolkit: "appkit")
        let win = WindowInfo(ref: "w1", title: "Krita", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true, isFocused: true)
        let okBtn = el("e1", "AXButton", "OK", frame: ScreenRect(x: 100, y: 100, width: 120, height: 24))
        let offscreenBtn = el("e2", "AXButton", "Hidden", frame: ScreenRect(x: 1200, y: 900, width: 80, height: 24))
        let snap = Snapshot(id: 1, app: qtApp, windows: [win], elements: [okBtn, offscreenBtn], focusedRef: nil, truncated: false, durationMs: 0)

        #expect(TaskEngine.needsPointerClick(okBtn, app: qtApp, in: snap))
        #expect(!TaskEngine.needsPointerClick(okBtn, app: appkitApp, in: snap))
        #expect(!TaskEngine.needsPointerClick(offscreenBtn, app: qtApp, in: snap))

        // Inside a native file panel, Qt buttons stay on AXPress.
        let saveField = el("e9", "AXTextField", "Save As", id: "saveAsNameTextField", frame: ScreenRect(x: 200, y: 200, width: 200, height: 22))
        let panelSnap = Snapshot(id: 2, app: qtApp, windows: [win], elements: [okBtn, saveField], focusedRef: nil, truncated: false, durationMs: 0)
        #expect(!TaskEngine.needsPointerClick(okBtn, app: qtApp, in: panelSnap))

        // Wide Qt AXButton clicks at its center, whereas stretched Qt AXCheckBox clicks at its leading box.
        let resolvedBtn = Resolver.resolved(okBtn, snap, via: "ref")
        #expect(TaskEngine.clickPoint(resolvedBtn, app: qtApp, in: snap) == okBtn.frame!.center)
    }

    @Test func waitHubWindowGoneRejectsUnansweredListAndUsesZeroIPCWindowExistsFastPath() async {
        // 1. `!$0.unanswered` bugfix: an unanswered window list must NEVER satisfy `.windowGone`.
        let unansweredDesktop = Wave1Desktop()
        unansweredDesktop.setUnansweredWindowLists(true)
        let hub1 = WaitHub(desktop: unansweredDesktop, resolver: Resolver(desktop: unansweredDesktop, grounder: nil), checker: nil)
        var bound: [Int: ElementHandle] = [:]
        let verdict = await hub1.look([.windowGone("Modal")], app: unansweredDesktop.base.app, bound: &bound, quick: true)
        #expect(!verdict.met, "unanswered window list must never satisfy .windowGone")

        // 2. Zero-IPC `windowExists(id:)` fast-path: while window ID 99 is still on screen in WindowServer,
        // WaitHub avoids slow AX window-list snapshots; once `windowExists(99)` flips to false and AX confirms, it finishes.
        let fastDesktop = Wave1Desktop()
        let modal = WindowInfo(ref: "w2", title: "Resize", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 200, y: 200, width: 300, height: 200), isFocused: true, windowId: 99)
        let main = WindowInfo(ref: "w1", title: "Main", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true, windowId: 1)
        fastDesktop.base.mutate { $0.windows = [modal, main] }
        let seed = try! await fastDesktop.base.snapshot(fastDesktop.base.app, options: SnapshotOptions())

        let stillOpen = LockedBox<Bool>(true)
        fastDesktop.setWindowExistsHandler { wid in
            guard wid == 99 else { return true }
            return stillOpen.get()
        }
        let hub2 = WaitHub(desktop: fastDesktop, resolver: Resolver(desktop: fastDesktop, grounder: nil), checker: nil)
        Task {
            try? await Task.sleep(nanoseconds: 75_000_000)
            stillOpen.set(false)
            fastDesktop.base.mutate { $0.windows.removeAll { $0.windowId == 99 } }
            fastDesktop.base.emit(.elementDestroyed)
        }
        let outcome = await hub2.wait(.windowGone("Resize"), app: fastDesktop.base.app, timeoutMs: 1000, from: seed)
        #expect(outcome.satisfied, "\(outcome.detail ?? "failed")")
        #expect(fastDesktop.windowExistsCalls.contains(99), "expected windowExists(99) fast-path check")
        #expect(fastDesktop.windowListSnapshots <= 2, "expected zero AX window-list polling while windowExists=true, got \(fastDesktop.windowListSnapshots)")
    }

    // MARK: T1.4 — Universal `open "/abs/path"` & `SystemDialogs` Acceleration

    @Test func openFileDSLParseFormatSafetyAndGoalContract() throws {
        // Parse & format round-trip.
        let parsed = try PlanDSL.parse("1 open \"/tmp/report.txt\" -> window \"report.txt\"")
        #expect(parsed.steps.count == 1)
        #expect(parsed.steps[0].action == .openFile)
        #expect(parsed.steps[0].text == "/tmp/report.txt")
        #expect(PlanDSL.format(parsed.steps[0]) == #"1 open "/tmp/report.txt" -> window "report.txt""#)

        // Static convenience factory matches parsed step.
        let built = Step.openFile(id: 1, path: "/tmp/report.txt", expect: .windowAppears("report.txt"))
        #expect(built == parsed.steps[0])

        // Relative paths and `..` traversal are rejected at parse/admission.
        #expect(throws: (any Error).self) { try PlanDSL.parse(#"1 open "relative/file.txt""#) }
        #expect(throws: (any Error).self) { try PlanDSL.parse(#"1 open "/tmp/../etc/passwd""#) }

        // Tainted `read` variables cannot flow into `open`.
        #expect(throws: (any Error).self) {
            try PlanDSL.parse("1 read e1 -> {p}\n2 open \"{p}\"")
        }

        // SafetyGate sensitive paths are refused unconditionally (not lifted by `allow`).
        let gate = SafetyGate()
        let app = FakeDesktop().app
        let allRisks = Set(RiskClass.allCases)
        for sensitive in ["~/.ssh/id_rsa", "/Users/alice/.aws/credentials", "/Users/alice/Library/Keychains/login.keychain-db", "/etc/sudoers", "/tmp/project/.env", "/System/Applications/Utilities/Terminal.app"] {
            let decision = gate.classify(SafetyGate.ActionIntent(step: Step.openFile(path: sensitive), app: app))
            #expect(decision?.refused == true, "expected sensitive path refused: \(sensitive)")
            #expect(decision?.isLifted(by: allRisks) == false, "sensitive refusal must never be lifted by allow: \(sensitive)")
        }

        // GoalContract & SafetyGate refuse unnamed existing files in planned runs (not lifted by `allow`).
        let contract = GoalContract.derive(goal: "open /tmp/budget.txt and add a row", criterion: nil)
        #expect(contract.allowsOpening("/tmp/budget.txt", goal: "open /tmp/budget.txt and add a row"))
        #expect(!contract.allowsOpening("/tmp/other.txt", goal: "open /tmp/budget.txt and add a row"))

        let unnamedDecision = gate.classify(SafetyGate.ActionIntent(
            step: Step.openFile(path: "/tmp/other.txt"),
            app: app,
            goal: "open /tmp/budget.txt and add a row"
        ))
        #expect(unnamedDecision?.refused == true)
        #expect(unnamedDecision?.isLifted(by: allRisks) == false)

        let namedDecision = gate.classify(SafetyGate.ActionIntent(
            step: Step.openFile(path: "/tmp/budget.txt"),
            app: app,
            goal: "open /tmp/budget.txt and add a row"
        ))
        #expect(namedDecision == nil)
    }

    @Test func openFileExecutesThroughDesktopIOAndRefusesUnnamedInPlannedRun() async {
        let d = Wave1Desktop()
        let engine = TaskEngine(desktop: d, planner: nil)

        // Explicit run opens file directly via desktop.openFile.
        let r1 = await engine.run(
            program: Program(steps: [Step.openFile(id: 1, path: "/tmp/demo.txt", expect: .windowAppears("demo.txt"))]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true)
        )
        #expect(r1.status == .completed, "\(r1.compactText)")
        #expect(d.openedFiles.map(\.path) == ["/tmp/demo.txt"])

        // Planned run refuses opening a file not named in the goal even when every RiskClass is allowed.
        let r2 = await engine.run(
            program: Program(steps: [Step.openFile(id: 1, path: "/tmp/secret_doc.txt")]),
            request: GoalRequest(app: "Fake", goal: "open /tmp/other.txt", allow: Set(RiskClass.allCases), explicit: false)
        )
        #expect(r2.status == .needsHelp, "\(r2.compactText)")
        #expect(d.openedFiles.count == 1, "refused openFile must not call desktop.openFile")
    }

    @Test func systemDialogsPathFieldClosedFastPathTransientPIDAndSameFolderSkip() async {
        let d = Wave1Desktop()
        let sheetRef = "e9"
        let sheetClosedFlag = LockedBox<Bool>(false)
        d.base.mutate { s in
            s.windows = [WindowInfo(ref: "w1", title: "Save", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 200, y: 150, width: 600, height: 400), isFocused: true, windowId: 2)]
            s.elements = [
                el("e1", "AXTextField", "Save As:", value: "Untitled", id: "saveAsNameTextField", frame: ScreenRect(x: 320, y: 190, width: 280, height: 22), window: "w1"),
                el("e5", "AXPopUpButton", "Where:", value: "Documents", id: "where popup", frame: ScreenRect(x: 320, y: 225, width: 200, height: 24), window: "w1"),
                el("e2", "AXButton", "Save", id: "OKButton", frame: ScreenRect(x: 700, y: 500, width: 80, height: 26), window: "w1"),
            ]
        }
        d.base.react = { action, state in
            switch action {
            case .key(let k) where SafetyGate.canonical(k).description == "cmd+shift+g":
                sheetClosedFlag.set(false)
                state.elements.append(el(sheetRef, "AXTextField", frame: ScreenRect(x: 340, y: 260, width: 320, height: 22), window: "w1"))
                return .sheetCreated
            case .setValue(let h, let v) where h.ref == sheetRef:
                // Update `where popup` to the navigated folder's leaf name on Return.
                if let i = state.elements.firstIndex(where: { $0.ref == "e5" }) {
                    state.elements[i].value = (v as NSString).lastPathComponent
                }
                return .valueChanged
            case .key(let k) where k.description == "return":
                state.elements.removeAll { $0.ref == sheetRef }
                sheetClosedFlag.set(true)
                return .elementDestroyed
            default:
                return nil
            }
        }
        d.setPathFieldClosedHandler { _ in sheetClosedFlag.get() }

        // Two saves to the exact same folder `/tmp/out-batch` in one run:
        // Save #1 uses Go-to-folder (`Cmd+Shift+G`), observes & unobserves transient PID, and confirms via `pathFieldClosed`.
        // Save #2 sees `where popup == "out-batch"` + same-run folder match and SKIPS `Cmd+Shift+G` completely!
        let program = Program(steps: [
            Step(id: 1, action: .set, target: Target(role: "AXTextField", identifier: "saveAsNameTextField"), text: "/tmp/out-batch/first.txt"),
            Step(id: 2, action: .set, target: Target(role: "AXTextField", identifier: "saveAsNameTextField"), text: "/tmp/out-batch/second.txt"),
        ])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(r.status == .completed, "\(r.compactText)")
        let goToKeys = d.base.performed.filter {
            if case .key(let k) = $0 { return SafetyGate.canonical(k).description == "cmd+shift+g" }
            return false
        }
        #expect(goToKeys.count == 1, "second save in same folder should skip Cmd+Shift+G; got \(goToKeys.count)")
        #expect(d.pathFieldClosedCalls >= 1, "expected pathFieldClosed fast-path to be queried")
        #expect(d.observedPIDs == [d.base.app.pid] && d.unobservedPIDs == [d.base.app.pid], "transient PID observe/unobserve must be balanced")
        #expect(d.base.state.elements.first { $0.ref == "e1" }?.value == "second.txt")
    }

    // MARK: T1.6 — Finder Key Tail (`.elementDestroyed` Split)

    @Test func elementDestroyedDoesNotInvalidateWindowStructuralTrackingForFocusArrowKeys() async {
        let d = Wave1Desktop()
        d.setProvideHeaderCheck(true)
        var outline = el("e1", "AXOutline", "Files", frame: ScreenRect(x: 20, y: 40, width: 600, height: 500))
        outline.focused = true
        d.base.mutate {
            $0.windows = [WindowInfo(ref: "w1", title: "Finder", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true, isFocused: true, windowId: 10)]
            $0.elements = [outline]
        }
        d.base.reactionDelayMs = 0
        // Simulate Finder arrow key recycling ephemeral outline children -> fires `.elementDestroyed` on every key!
        d.base.onPerform = { [weak d] action in
            if case .key = action {
                d?.base.emit(.elementDestroyed)
            }
        }

        // Direct WaitHub check: `.elementDestroyed` bumps `structuralChanged` but NOT `windowStructuralChanged`.
        let hub = WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: nil)
        await hub.listen(d.base.app)
        let mark = hub.structuralEvents(d.base.app)
        d.base.emit(.elementDestroyed)
        try? await Task.sleep(nanoseconds: 25_000_000)
        #expect(hub.structuralChanged(d.base.app, since: mark))
        #expect(!hub.windowStructuralChanged(d.base.app, since: mark))

        // `.windowCreated` MUST still invalidate `windowStructuralChanged`.
        d.base.emit(.windowCreated)
        try? await Task.sleep(nanoseconds: 25_000_000)
        #expect(hub.windowStructuralChanged(d.base.app, since: mark))

        // End-to-end 6× `key down`: targetScopedSnapshot stays engaged (<= 2 full walks instead of 7+).
        let beforeWalks = d.fullSnapshots
        let steps = (1...6).map { Step(id: $0, action: .key, text: "down") }
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: steps),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true)
        )
        #expect(r.status == .completed, "\(r.compactText)")
        let walks = d.fullSnapshots - beforeWalks
        #expect(walks <= 2, "expected targetScopedSnapshot to absorb .elementDestroyed on Finder arrow keys; got \(walks) full walks")
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ newValue: T) { lock.withLock { value = newValue } }
}
