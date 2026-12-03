import Foundation
import Testing
@testable import RCUCore

/// A native save or open panel: found as the sheet it is, shown without its places and file list, and filled through
/// its Go-to-folder field wherever that field already stands open.
@Suite struct FilePanelTests {
    static let app = AppRef(name: "Fake", bundleId: "com.example.fake", pid: 1)

    /// A document window with a save panel that accessibility lists twice: as a sheet of the document's window and as
    /// a window of its own, which holds the panel's controls.
    static func saving() -> Snapshot {
        let frame = ScreenRect(x: 100, y: 120, width: 600, height: 400)
        let panel = WindowInfo(ref: "w2", title: "", role: "AXWindow", frame: frame, isFocused: true, windowId: 22)
        let document = WindowInfo(ref: "w1", title: "Untitled", role: "AXWindow", subrole: "AXStandardWindow",
                                  frame: ScreenRect(x: 50, y: 50, width: 700, height: 500), isMain: true, windowId: 11)
        var sheet = el("e30", "AXSheet", "save", id: "save-panel", frame: frame, window: "w1")
        sheet.childCount = 0
        var places = el("e40", "AXOutline", "Sidebar", frame: ScreenRect(x: 100, y: 120, width: 150, height: 400), window: "w2")
        places.childCount = 2
        var row1 = el("e41", "AXRow", value: "Documents", window: "w2")
        row1.parentRef = "e40"
        var row2 = el("e42", "AXRow", value: "Desktop", window: "w2")
        row2.parentRef = "e40"
        let elements = [
            el("e1", "AXTextArea", value: "text", frame: ScreenRect(x: 50, y: 80, width: 700, height: 470)), sheet,
            el("e31", "AXTextField", "Save As:", value: "Untitled.rtf", id: "saveAsNameTextField", frame: ScreenRect(x: 300, y: 140, width: 200, height: 24), window: "w2"),
            el("e32", "AXPopUpButton", "Where:", value: "Documents", id: "where popup", frame: ScreenRect(x: 300, y: 180, width: 200, height: 24), window: "w2"),
            places, row1, row2,
            el("e43", "AXScrollBar", value: "0", frame: ScreenRect(x: 250, y: 120, width: 15, height: 400), window: "w2"),
            el("e33", "AXButton", "Cancel", id: "CancelButton", frame: ScreenRect(x: 500, y: 480, width: 80, height: 24), window: "w2"),
            el("e34", "AXButton", "Save", id: "OKButton", frame: ScreenRect(x: 600, y: 480, width: 80, height: 24), window: "w2"),
        ]
        return Snapshot(id: 1, app: app, windows: [panel, document], elements: elements, focusedRef: nil, truncated: false, durationMs: 1)
    }

    @Test func theSheetAPanelIsListedAsIsNotBehindThePanel() {
        let s = Self.saving()
        #expect(Resolver.blockingDialog(s) == "w2")
        #expect(Resolver.candidates(for: Target(role: "AXSheet"), in: s).first?.element.ref == "e30")
        #expect(WaitHub.evaluateElements(.exists(Target(role: "AXSheet")), s))
        #expect(Resolver.blockedBy(s.element("e30")!, in: s) == nil)
        // What really lies behind the panel still takes no input.
        #expect(Resolver.candidates(for: Target(role: "AXTextArea"), in: s).isEmpty)
        #expect(Resolver.blockedBy(s.element("e1")!, in: s) != nil)
        var closed = s
        closed.windows.removeFirst()
        closed.windows[0].isFocused = true
        closed.elements.removeAll { $0.windowRef == "w2" || $0.ref == "e30" }
        #expect(WaitHub.evaluateElements(.gone(Target(role: "AXSheet")), closed))
    }

    @Test func aSheetOfAnotherSizeThanTheDialogStaysBehindIt() {
        var s = Self.saving()
        let i = s.elements.firstIndex { $0.ref == "e30" }!
        s.elements[i].frame = ScreenRect(x: 60, y: 60, width: 300, height: 200)
        #expect(Resolver.candidates(for: Target(role: "AXSheet"), in: s).isEmpty)
    }

    @Test func aFilePanelIsShownWithoutItsPlacesAndFileListAndSaysHowItIsUsed() {
        let text = ObservationRenderer().render(Self.saving())
        #expect(text.contains("(a file panel: `type \"/folder/name.ext\"` enters the folder and the name through the panel"), "\(text)")
        for kept in ["e31 AXTextField \"Save As:\"", "e32 AXPopUpButton \"Where:\"", "e34 AXButton \"Save\"", "e33 AXButton \"Cancel\""] {
            #expect(text.contains(kept), "\(kept) in \(text)")
        }
        for left in ["e40", "e41", "Documents\" @", "e43 AXScrollBar"] { #expect(!text.contains(left), "\(left) in \(text)") }
        // The document behind keeps its own lists: only the panel's are left out.
        var listed = Self.saving()
        var table = el("e50", "AXOutline", "Chapters", frame: ScreenRect(x: 50, y: 80, width: 100, height: 400))
        table.childCount = 1
        var chapter = el("e51", "AXRow", value: "One")
        chapter.parentRef = "e50"
        listed.elements += [table, chapter]
        #expect(ObservationRenderer().render(listed).contains("e50 AXOutline \"Chapters\""))
    }

    @Test func anOpenPanelSaysThatAPathOpensTheFile() {
        var s = Self.saving()
        s.elements.removeAll { $0.ref == "e31" }
        #expect(SystemDialogs.openPanelWindow(in: s) == "w2")
        let text = ObservationRenderer().render(s)
        #expect(text.contains("(a file panel: `type \"/folder/file\"` opens that file"), "\(text)")
        #expect(!text.contains("e40"))
    }

    @Test func aStepThatConfirmsAPanelIsKnown() {
        #expect(TaskEngine.confirmsPanel(Step(id: 1, action: .key, text: "return")))
        #expect(TaskEngine.confirmsPanel(Step(id: 1, action: .press, target: Target(role: "AXButton", label: "Open"))))
        #expect(TaskEngine.confirmsPanel(Step(id: 1, action: .click, target: Target(label: "Öffnen|Open"))))
        #expect(!TaskEngine.confirmsPanel(Step(id: 1, action: .press, target: Target(ref: "e9"))), "a ref names one element, whatever it is called")
        #expect(!TaskEngine.confirmsPanel(Step(id: 1, action: .press, target: Target(role: "AXButton", label: "Cancel"))))
        #expect(!TaskEngine.confirmsPanel(Step(id: 1, action: .key, text: "cmd+return")) && !TaskEngine.confirmsPanel(Step(id: 1, action: .type, text: "x")))
    }

    @Test func aWindowThatIsNoFilePanelListsEverything() {
        var s = Self.saving()
        s.elements.removeAll { ["e31", "e33", "e34"].contains($0.ref) }
        let text = ObservationRenderer().render(s)
        #expect(!text.contains("a file panel") && text.contains("e40 AXOutline"), "\(text)")
    }

    @Test func theGoToFolderFieldIsKnownByItsIdentifier() {
        #expect(SystemDialogs.isGoToField(el("e9", "AXTextField", id: "PathTextField")))
        #expect(!SystemDialogs.isGoToField(el("e9", "AXTextField", id: "saveAsNameTextField")) && !SystemDialogs.isGoToField(nil))
    }

    /// The caller opened the Go-to-folder sheet itself: the path a later step enters goes into that sheet's field, and
    /// the key that opens the sheet is not pressed a second time.
    @Test func anOpenGoToFolderSheetIsFilledInsteadOfOpenedAgain() async throws {
        let d = FakeDesktop()
        d.mutate { state in
            state.windows = Self.saving().windows
            state.elements = Self.saving().elements + [el("e60", "AXTextField", value: "", id: "PathTextField", frame: ScreenRect(x: 250, y: 200, width: 300, height: 24), window: "w2")]
        }
        let engine = TaskEngine(desktop: d, planner: nil)
        let (field, _) = try await SystemDialogs.openGoToSheet(waits: engine.waits, app: d.app, before: try await d.snapshot(d.app, options: SnapshotOptions()))
        #expect(field.ref == "e60")
        #expect(!d.performed.contains { if case .key = $0 { return true }; return false })
    }

    /// A path aimed at the Go-to-folder field itself is that field's text: it is not taken for the file to save.
    @Test func aPathTypedIntoTheGoToFolderFieldIsEnteredAsWritten() async throws {
        let d = FakeDesktop()
        d.mutate { state in
            state.windows = Self.saving().windows
            state.elements = Self.saving().elements + [el("e60", "AXTextField", value: "", id: "PathTextField", frame: ScreenRect(x: 250, y: 200, width: 300, height: 24), window: "w2")]
        }
        let program = Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e60"), text: "/tmp/reports")])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        // The text reaches the field as text (typed, since a panel's fields take a written value for no edit).
        let entered = d.performed.contains { action in
            switch action {
            case .type(let text): return text == "/tmp/reports"
            case .setValue(let h, let text): return h.ref == "e60" && text == "/tmp/reports"
            default: return false
            }
        }
        #expect(entered, "\(r.compactText) \(d.performed)")
        // Nothing went the panel's own way: no Go-to-folder key, no file name written, no word of a sheet that did not open.
        #expect(!d.performed.contains { if case .key(let c) = $0 { return c.key == "g" }; return false })
        #expect(d.state.elements.first { $0.ref == "e31" }?.value == "Untitled.rtf" && !r.summary.contains("Go-to-folder"), "\(r.summary)")
    }

    /// So is a path typed without a target while that field has the keyboard: the caller opened the sheet itself.
    @Test func aPathTypedWhileTheGoToFieldHasTheKeyboardIsEnteredAsWritten() async throws {
        let d = FakeDesktop()
        d.mutate { state in
            state.windows = Self.saving().windows
            var field = el("e60", "AXTextField", value: "", id: "PathTextField", frame: ScreenRect(x: 250, y: 200, width: 300, height: 24), window: "w2")
            field.focused = true
            state.elements = Self.saving().elements.map { e in var e = e; e.focused = false; return e } + [field]
        }
        let program = Program(steps: [Step(id: 1, action: .type, text: "/tmp/reports/2026")])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(d.performed.contains { if case .type(let text) = $0 { return text == "/tmp/reports/2026" }; return false }, "\(r.compactText) \(d.performed)")
        // The folder was not split into a place to go to and a file name to save under.
        #expect(d.state.elements.first { $0.ref == "e31" }?.value == "Untitled.rtf", "\(d.state.elements.first { $0.ref == "e31" }?.value ?? "")")
        #expect(!d.performed.contains { if case .key(let c) = $0 { return c.key == "g" }; return false })
    }
}

/// A file a program checks is the one this call wrote, also when the check reads its text.
@Suite struct FreshFileCheckTests {
    /// A save panel whose Save button brings up the question whether to replace the file, and whose Replace button
    /// writes it.
    static func replacing(_ path: String) -> FakeDesktop {
        let d = FakeDesktop()
        d.mutate {
            $0.elements = [
                el("e31", "AXTextField", "Save As:", value: "a.txt", id: "saveAsNameTextField", frame: ScreenRect(x: 300, y: 140, width: 200, height: 24)),
                el("e32", "AXButton", "Save", frame: ScreenRect(x: 520, y: 300, width: 80, height: 24)),
            ]
            $0.files = [path]
        }
        d.react = { action, state in
            guard case .press(let h) = action else { return nil }
            if h.ref == "e32" {
                state.elements.append(el("e40", "AXStaticText", nil, value: "“a.txt” already exists. Do you want to replace it?"))
                state.elements.append(el("e41", "AXButton", "Cancel", frame: ScreenRect(x: 420, y: 200, width: 80, height: 24)))
                state.elements.append(el("e42", "AXButton", "Replace", frame: ScreenRect(x: 520, y: 200, width: 80, height: 24)))
                return .sheetCreated
            }
            if h.ref == "e42" {
                state.elements = []
                state.writes[path] = (state.writes[path] ?? 0) + 1
                state.writtenAt[path] = Date()
                return .windowDestroyed
            }
            return nil
        }
        return d
    }

    @Test func aPanelThatAsksWhetherToReplaceStopsTheRun() async {
        let path = "/tmp/rcu-test/a.txt"
        let d = Self.replacing(path)
        let program = Program(steps: [Step(id: 1, action: .press, target: Target(role: "AXButton", label: "Save"))])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(r.status == .needsConfirmation, "\(r.compactText)")
        #expect(r.pending?.contains("asks whether to replace the file") == true && r.pending?.contains("allow: [\"overwrite\"]") == true, "\(r.pending ?? "")")
        let pressed = d.performed.compactMap { a -> String? in if case .press(let h) = a { return h.ref }; return nil }
        #expect(pressed == ["e32"], "the question was not answered: \(pressed)")
        #expect(SystemDialogs.replaceButton(in: FilePanelTests.saving()) == nil, "a panel that asks nothing has no such button")
    }

    @Test func aPanelThatAsksWhetherToReplaceIsAnsweredWhenTheCallerAllowedIt() async {
        let path = "/tmp/rcu-test/a.txt"
        let d = Self.replacing(path)
        let program = Program(steps: [Step(id: 1, action: .press, target: Target(role: "AXButton", label: "Save"))])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program,
                                                               request: GoalRequest(app: "Fake", goal: "act", allow: [.overwrite], explicit: true))
        #expect(r.status == .completed, "\(r.compactText)")
        let pressed = d.performed.compactMap { a -> String? in if case .press(let h) = a { return h.ref }; return nil }
        #expect(pressed == ["e32", "e42"], "\(pressed)")
    }

    @Test func theTextOfAnOlderCopyProvesNothing() async {
        let d = FakeDesktop()
        d.mutate { state in
            state.elements = [el("e1", "AXButton", "Export")]
            state.write("/tmp/table.csv")
        }
        final class Texts: @unchecked Sendable { var text = "Item;Qty\nFigs;7" }
        let program = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"))], doneWhen: .fileContains("/tmp/table.csv", "Figs"))
        #expect(TaskEngine.filePaths(program) == ["/tmp/table.csv"])
        let stale = await TaskEngine(desktop: FileTextDesktop(d, text: "Item;Qty\nFigs;7"), planner: nil).run(
            program: program, request: GoalRequest(app: "Fake", goal: "act", timeBudgetMs: 3000, explicit: true))
        #expect(stale.status == .failed, "\(stale.compactText)")
        #expect(stale.summary.contains("the file exists, but this call has not written it"), "\(stale.summary)")
    }

    @Test func aFileWrittenByTheCallIsReadForItsText() async {
        let d = FakeDesktop()
        d.mutate { state in
            state.elements = [el("e1", "AXButton", "Export")]
            state.write("/tmp/table.csv")
        }
        d.react = { action, state in
            guard case .press = action else { return nil }
            state.write("/tmp/table.csv")
            return .valueChanged
        }
        let program = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"))], doneWhen: .fileContains("/tmp/table.csv", "Figs"))
        let fresh = await TaskEngine(desktop: FileTextDesktop(d, text: "Item;Qty\nFigs;7"), planner: nil).run(
            program: program, request: GoalRequest(app: "Fake", goal: "act", timeBudgetMs: 5000, explicit: true))
        #expect(fresh.status == .succeeded, "\(fresh.compactText)")
    }
}

/// A desktop whose files hold a given text; everything else is the wrapped desktop's.
final class FileTextDesktop: DesktopIO, @unchecked Sendable {
    let base: FakeDesktop
    let text: String
    init(_ base: FakeDesktop, text: String) {
        self.base = base
        self.text = text
    }

    func fileText(_ path: String) -> String? { base.fileExists(path) ? text : nil }
    func frontmostApp() async -> AppRef? { await base.frontmostApp() }
    func resolveApp(_ query: String?) async throws -> AppRef { try await base.resolveApp(query) }
    func launch(_ query: String) async throws -> AppRef { try await base.launch(query) }
    func activate(_ app: AppRef) async throws { try await base.activate(app) }
    func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot { try await base.snapshot(app, options: options) }
    func menuIndex(_ app: AppRef) async throws -> [MenuCommand] { try await base.menuIndex(app) }
    func capture(_ target: CaptureTarget) async throws -> CapturedImage { try await base.capture(target) }
    func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data { try base.encodeJPEG(image, maxSide: maxSide, quality: quality) }
    func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox] { try await base.ocr(region, in: app) }
    func events(for app: AppRef) async -> AsyncStream<UIEvent> { await base.events(for: app) }
    func watchRegion(_ rect: ScreenRect) async throws -> any RegionWatch { try await base.watchRegion(rect) }
    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference) async throws -> ActionOutcome {
        try await base.perform(action, on: app, preference: preference)
    }
    func fileExists(_ path: String) -> Bool { base.fileExists(path) }
    func fileStamp(_ path: String) -> FileStamp? { base.fileStamp(path) }
}
