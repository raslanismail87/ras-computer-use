import Foundation
import Testing
@testable import RCUCore

@Suite struct SystemDialogsTests {
    static let nameField = "e1", format = "e4", sheetField = "e9"

    /// A document window with a native save panel in front of it. Cmd-Shift-G opens the panel's Go-to-folder sheet;
    /// Return closes it only when `folderExists`.
    static func savePanel(folderExists: Bool = true, formats: Bool = false) -> ProbeDesktop {
        let d = ProbeDesktop()
        d.base.mutate { s in
            s.windows = [WindowInfo(ref: "w1", title: "Sichern", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 300, y: 200, width: 600, height: 400), isFocused: true, windowId: 2),
                         WindowInfo(ref: "w2", title: "Ohne Titel", role: "AXWindow", frame: ScreenRect(x: 100, y: 100, width: 900, height: 700), isMain: true, windowId: 1)]
            s.elements = [el(nameField, "AXTextField", "Sichern unter:", value: "Ohne Titel", id: "saveAsNameTextField", frame: ScreenRect(x: 400, y: 230, width: 300, height: 22), window: "w1"),
                          el("e2", "AXButton", "Sichern", id: "OKButton", frame: ScreenRect(x: 800, y: 560, width: 80, height: 26), window: "w1"),
                          el("e3", "AXButton", "Abbrechen", id: "CancelButton", frame: ScreenRect(x: 700, y: 560, width: 80, height: 26), window: "w1")]
            if formats {
                s.elements.append(el(format, "AXPopUpButton", "Dateiformat:", value: "Rich Text ( *.rtf )", frame: ScreenRect(x: 400, y: 520, width: 300, height: 26), window: "w1"))
            }
            s.elements += (20..<60).map { el("e\($0)", "AXStaticText", value: "Line \($0)", frame: ScreenRect(x: 120, y: Double($0) * 12, width: 400, height: 12), window: "w2") }
        }
        d.base.react = { action, state in
            switch action {
            case .key(let k) where SafetyGate.canonical(k).description == "cmd+shift+g":
                state.elements.append(el(sheetField, "AXTextField", frame: ScreenRect(x: 420, y: 300, width: 360, height: 22), window: "w1"))
                return .sheetCreated
            case .key(let k) where k.description == "return" && folderExists:
                state.elements.removeAll { $0.ref == sheetField }
                return .elementDestroyed
            default:
                return nil
            }
        }
        return d
    }

    static func values(_ d: ProbeDesktop) -> [String] {
        d.base.performed.compactMap { a -> String? in if case .setValue(let h, let v) = a { return "\(h.ref)=\(v)" }; return nil }
    }

    static func enter(_ path: String, on d: ProbeDesktop) async -> GoalResult {
        let program = Program(steps: [Step(id: 1, action: .set, target: Target(role: "AXTextField", identifier: "saveAsNameTextField"), text: path)])
        return await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "save it"))
    }

    @Test func aSavePathGoesThroughTheSheetWithTwoWalks() async {
        let d = Self.savePanel()
        let r = await Self.enter("/tmp/rcu-panel/notes.txt", on: d)
        #expect(Self.values(d) == ["\(Self.sheetField)=/tmp/rcu-panel", "\(Self.nameField)=notes.txt"], "\(r.compactText)")
        // The run's own observation and the look at every window once the sheet has closed; the panel's fields before
        // the key and the sheet itself are read in the panel's window alone.
        #expect(d.walks == 2, "\(d.snapshots)")
        #expect(d.snapshots.filter { !$0.allWindows }.count >= 3)
        #expect(d.snapshots.count <= 9, "\(d.snapshots.count) snapshots")
    }

    static func moveNameField(_ d: ProbeDesktop, toY y: Double) {
        d.base.mutate { s in
            if let i = s.elements.firstIndex(where: { $0.ref == nameField }) { s.elements[i].frame = ScreenRect(x: 400, y: y, width: 300, height: 22) }
        }
    }

    @Test func aNameFieldThatMovedAfterTheStepSawItIsNotTakenForTheSheet() async {
        // The panel is still laying itself out: its name field has moved by the time the step acts, and the sheet
        // opens a while after the key.
        let d = Self.savePanel()
        d.base.reactionDelayMs = 120
        d.afterSnapshot = { count in if count == 1 { Self.moveNameField(d, toY: 260) } }
        let r = await Self.enter("/tmp/rcu-panel/notes.txt", on: d)
        #expect(Self.values(d) == ["\(Self.sheetField)=/tmp/rcu-panel", "\(Self.nameField)=notes.txt"], "\(r.compactText)")
        #expect(!r.compactText.contains("stayed open"), "\(r.compactText)")
    }

    @Test func aNameFieldThatMovesWhileTheSheetOpensIsKnownByItsIdentifier() async throws {
        let d = Self.savePanel()
        d.base.reactionDelayMs = 120
        d.base.onPerform = { action in
            if case .key(let k) = action, SafetyGate.canonical(k).description == "cmd+shift+g" { Self.moveNameField(d, toY: 290) }
        }
        let r = await Self.enter("/tmp/rcu-panel/notes.txt", on: d)
        #expect(Self.values(d) == ["\(Self.sheetField)=/tmp/rcu-panel", "\(Self.nameField)=notes.txt"], "\(r.compactText)")
        // A sheet that never opens is an error, whatever else moved: nothing is typed into the panel's own field.
        let stuck = Self.savePanel()
        stuck.base.react = nil
        stuck.base.onPerform = { action in
            if case .key(let k) = action, SafetyGate.canonical(k).description == "cmd+shift+g" { Self.moveNameField(stuck, toY: 290) }
        }
        let before = try await stuck.snapshot(stuck.app, options: SnapshotOptions())
        await #expect(throws: DesktopError.self) { _ = try await SystemDialogs.openGoToSheet(waits: WaitHub(stuck), app: stuck.app, before: before) }
        #expect(Self.values(stuck).isEmpty)
    }

    @Test func aSheetThatNeverClosesFailsTheStepBeforeAnythingIsNamed() async {
        let d = Self.savePanel(folderExists: false)
        let start = DispatchTime.now()
        let r = await Self.enter("/tmp/rcu-panel/no such folder/notes.txt", on: d)
        #expect(r.status != .succeeded && r.status != .completed, "\(r.compactText)")
        #expect(r.compactText.contains("stayed open"), "\(r.compactText)")
        #expect(Self.values(d) == ["\(Self.sheetField)=/tmp/rcu-panel/no such folder"], "the file name was not entered into a panel showing another folder")
        #expect(d.base.state.elements.first { $0.ref == Self.nameField }?.value == "Ohne Titel")
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        #expect(ms < SystemDialogs.sheetCloseMs + 2000, "bounded: \(ms) ms")
    }

    @Test func aSheetStillOpenBehindAnAlertIsNotTakenForClosed() async throws {
        // Return brings up an alert about the path, which takes focus; the sheet stays open in the panel behind it.
        let d = Self.savePanel(folderExists: false)
        let react = d.base.react
        d.base.react = { action, state in
            if case .key(let k) = action, k.description == "return" {
                for i in state.windows.indices { state.windows[i].isFocused = false }
                state.windows.insert(WindowInfo(ref: "w3", title: "", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 450, y: 350, width: 300, height: 120), isFocused: true, windowId: 3), at: 0)
                state.elements.append(el("e70", "AXStaticText", value: "The folder can’t be found.", window: "w3"))
                return .windowCreated
            }
            return react?(action, &state)
        }
        let hub = WaitHub(d)
        let before = try await d.snapshot(d.app, options: SnapshotOptions())
        let (field, snap) = try await SystemDialogs.openGoToSheet(waits: hub, app: d.app, before: before)
        #expect(field.ref == Self.sheetField)
        await #expect(throws: DesktopError.self) {
            _ = try await SystemDialogs.submitGoTo("/tmp/rcu-panel/missing", field: field, snap: snap, waits: hub, app: d.app)
        }
    }

    @Test func theNameFieldIsNamedByTheSnapshotThatLastShowedIt() async {
        // The panel rewrites the name's extension a while after the format was chosen, without any notification, and
        // the desktop keeps only its latest snapshots readable.
        let d = Self.savePanel(formats: true)
        d.retained = 2
        d.base.onPerform = { action in
            guard case .setValue(let h, "*.txt") = action, h.ref == Self.format else { return }
            Task {
                try? await Task.sleep(nanoseconds: 350_000_000)
                d.base.mutate { s in
                    if let i = s.elements.firstIndex(where: { $0.ref == Self.nameField }) { s.elements[i].value = "notes.txt" }
                }
            }
        }
        let r = await Self.enter("/tmp/rcu-panel/notes.txt", on: d)
        #expect(Self.values(d) == ["\(Self.sheetField)=/tmp/rcu-panel", "\(Self.nameField)=notes.rtf", "\(Self.format)=*.txt", "\(Self.nameField)=notes.txt"],
                "\(r.compactText)")
        #expect(!r.compactText.contains("no longer"), "\(r.compactText)")
    }

    @Test func aFormatThatNeverShowsStillGetsTheNameThroughAFreshRead() async {
        let d = Self.savePanel(formats: true)
        d.retained = 4
        let r = await Self.enter("/tmp/rcu-panel/notes.txt", on: d)
        #expect(Self.values(d).last == "\(Self.nameField)=notes.txt", "\(r.compactText)")
        #expect(!r.compactText.contains("no longer"), "\(r.compactText)")
    }

    @Test func aFileOpensFromAnOpenPanelWithoutPollingEveryWindow() async {
        let d = ProbeDesktop(FilePanelPathTests.openPanel())
        let program = Program(steps: [Step(id: 1, action: .set, target: Target(role: "AXTextField"), text: "/tmp/rcu/notes.txt")])
        _ = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "open notes.txt"))
        #expect(d.base.state.windows.first?.title == "notes.txt")
        #expect(Self.values(d) == ["e9=/tmp/rcu/notes.txt"])
        #expect(d.walks <= 5, "\(d.walks) walks of every window")
    }
}
