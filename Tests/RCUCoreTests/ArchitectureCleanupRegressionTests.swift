import Foundation
import Testing
@testable import RCUCore

@Suite struct ArchitectureCleanupRegressionTests {
    private func sampleApp(pid: Int32 = 4242, name: String = "Numbers", bundleId: String = "com.apple.iWork.Numbers") -> AppRef {
        AppRef(name: name, bundleId: bundleId, pid: pid)
    }

    @Test func compactObservationPreservesFieldFlagAndPlanScoreCatchesUncommittedCell() throws {
        let app = sampleApp()
        let w = WindowInfo(ref: "w1", title: "Budget", role: "AXWindow", subrole: "AXStandardWindow", frame: ScreenRect(x: 0, y: 0, width: 900, height: 600), isMain: true, isFocused: true, windowId: 101)
        let table = UIElement(ref: "e1", role: "AXTable", title: "Table 1", frame: ScreenRect(x: 20, y: 60, width: 600, height: 300), depth: 1, windowRef: "w1")
        let row = UIElement(ref: "e2", role: "AXRow", frame: ScreenRect(x: 20, y: 60, width: 600, height: 28), depth: 2, parentRef: "e1", windowRef: "w1")
        let cell = UIElement(ref: "e3", role: "AXCell", value: "100", frame: ScreenRect(x: 20, y: 60, width: 150, height: 28), depth: 3, parentRef: "e2", windowRef: "w1")
        let cell2 = UIElement(ref: "e4", role: "AXCell", frame: ScreenRect(x: 170, y: 60, width: 150, height: 28), depth: 3, parentRef: "e2", windowRef: "w1")
        let field = UIElement(ref: "e5", role: "AXTextField", value: "200", frame: ScreenRect(x: 172, y: 62, width: 146, height: 24), depth: 4, parentRef: "e4", windowRef: "w1")
        let snap = Snapshot(id: 1, app: app, windows: [w], elements: [table, row, cell, cell2, field], focusedRef: nil, truncated: false, durationMs: 1)

        let compact = ObservationRenderer.compact().render(snap)
        #expect(compact.contains("e2 r1:"))
        #expect(compact.contains("[field]"))

        // Plain cell e3 requires commit (\n or \t) on ObsV3 compact output.
        let badProgram = try PlanDSL.parse("1 click e3\n2 type \"250\"\ndone: value e3 \"250\"")
        #expect(PlanScore.uncommittedCell(badProgram, observation: compact) == 2)

        let goodProgram = try PlanDSL.parse("1 click e3\n2 type \"250\\n\"\ndone: value e3 \"250\"")
        #expect(PlanScore.uncommittedCell(goodProgram, observation: compact) == nil)

        // [field] cell e5 takes text directly as typed and must NOT be flagged as an uncommitted cell.
        let fieldProgram = try PlanDSL.parse("1 click e5\n2 type \"250\"\ndone: value e5 \"250\"")
        #expect(PlanScore.uncommittedCell(fieldProgram, observation: compact) == nil)
    }

    @Test func planDSLRejectsMalformedStepsInsideBlocksAndPreservesCommasInMacroVars() throws {
        // Malformed lines inside repeat/foreach/def/export def must fail rather than be silently dropped.
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("repeat 2:\n  not_a_real_verb e1\nend")
        }
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("foreach {x} in [\"a\", \"b\"]:\n  bogus_step {x}\nend")
        }
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("def helper(x):\n  frobnicate {x}\nend\nuse helper(\"ok\")")
        }
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("export def bad_macro(x):\n  nonexistent_op {x}\nend\nuse bad_macro(\"ok\")")
        }

        // Commas inside an expanded {var} passed to a macro must not split into extra macro arguments.
        let program = try PlanDSL.parse(
            """
            def enter(msg):
              type @AXTextField"Notes" "{msg}"
            end
            foreach {item} in ["alpha, beta, gamma"]:
              use enter({item})
            end
            """
        )
        #expect(program.resolved.steps.count == 1)
        #expect(program.resolved.steps[0].action == .type)
        #expect(program.resolved.steps[0].text == "alpha, beta, gamma")
    }

    @Test func nativePanelInFrontDistinguishesAppKitSavePanelFromQtSaveDialog() {
        let app = sampleApp(name: "Krita", bundleId: "org.krita")

        // Native AppKit NSSavePanel
        let nativeWin = WindowInfo(ref: "w1", title: "Save", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 100, y: 100, width: 640, height: 420), isMain: false, isFocused: true, windowId: 201)
        let nativePanel = UIElement(ref: "e1", role: "AXSheet", identifier: "save-panel", frame: nativeWin.frame, windowRef: "w1")
        let nativeName = UIElement(ref: "e2", role: "AXTextField", identifier: "saveAsNameTextField", frame: ScreenRect(x: 200, y: 140, width: 300, height: 24), windowRef: "w1")
        let nativeSnap = Snapshot(id: 1, app: app, windows: [nativeWin], elements: [nativePanel, nativeName], focusedRef: nil, truncated: false, durationMs: 1)
        #expect(TaskEngine.nativePanelInFront(nativeSnap) == true)
        #expect(TaskEngine.panelInFront(nativeSnap) == true)

        // Non-native Qt Save QDialog: blocking dialog titled Save with field + Save button, no AppKit panel identifiers
        let mainWin = WindowInfo(ref: "w1", title: "Untitled", role: "AXWindow", subrole: "AXStandardWindow", frame: ScreenRect(x: 0, y: 0, width: 1200, height: 800), isMain: true, isFocused: false, windowId: 301)
        let qtDialog = WindowInfo(ref: "w2", title: "Save Image", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 200, y: 150, width: 520, height: 340), isMain: false, isFocused: true, windowId: 302)
        let qtField = UIElement(ref: "e10", role: "AXTextField", title: "File name", frame: ScreenRect(x: 240, y: 200, width: 320, height: 24), windowRef: "w2")
        let qtSave = UIElement(ref: "e11", role: "AXButton", title: "Save", frame: ScreenRect(x: 620, y: 440, width: 80, height: 28), windowRef: "w2")
        let qtSnap = Snapshot(id: 2, app: app, windows: [mainWin, qtDialog], elements: [qtField, qtSave], focusedRef: nil, truncated: false, durationMs: 1)
        #expect(TaskEngine.nativePanelInFront(qtSnap) == false)
        #expect(TaskEngine.panelInFront(qtSnap) == true)
    }

    @Test func isSavePanelFieldRejectsSearchPathTagAndOpenPanelFields() {
        let app = sampleApp(name: "TextEdit", bundleId: "com.apple.TextEdit")
        let saveWin = WindowInfo(ref: "w1", title: "Save", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 0, y: 0, width: 700, height: 500), isFocused: true, windowId: 401)
        let savePanel = UIElement(ref: "e1", role: "AXSheet", identifier: "save-panel", frame: saveWin.frame, windowRef: "w1")
        let nameField = UIElement(ref: "e2", role: "AXTextField", identifier: "saveAsNameTextField", frame: ScreenRect(x: 100, y: 60, width: 300, height: 24), windowRef: "w1")
        let searchField = UIElement(ref: "e3", role: "AXTextField", subrole: "AXSearchField", frame: ScreenRect(x: 480, y: 60, width: 180, height: 24), windowRef: "w1")
        let gotoField = UIElement(ref: "e4", role: "AXTextField", identifier: "PathTextField", frame: ScreenRect(x: 100, y: 120, width: 300, height: 24), windowRef: "w1")
        let tagField = UIElement(ref: "e5", role: "AXTextField", identifier: "TagField", frame: ScreenRect(x: 100, y: 92, width: 300, height: 24), windowRef: "w1")
        let saveSnap = Snapshot(id: 1, app: app, windows: [saveWin], elements: [savePanel, nameField, searchField, gotoField, tagField], focusedRef: nil, truncated: false, durationMs: 1)

        #expect(SystemDialogs.isSavePanelField(nameField, in: saveSnap) == true)
        #expect(SystemDialogs.isSavePanelField(searchField, in: saveSnap) == false)
        #expect(SystemDialogs.isSavePanelField(gotoField, in: saveSnap) == false)
        #expect(SystemDialogs.isSavePanelField(tagField, in: saveSnap) == false)

        // Open panel fields must NOT be classified as Save-As filename fields.
        let openWin = WindowInfo(ref: "w2", title: "Open", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 0, y: 0, width: 700, height: 500), isFocused: true, windowId: 402)
        let openPanel = UIElement(ref: "e10", role: "AXSheet", identifier: "open-panel", frame: openWin.frame, windowRef: "w2")
        let openText = UIElement(ref: "e11", role: "AXTextField", title: "Filter", frame: ScreenRect(x: 100, y: 60, width: 220, height: 24), windowRef: "w2")
        let openSnap = Snapshot(id: 2, app: app, windows: [openWin], elements: [openPanel, openText], focusedRef: nil, truncated: false, durationMs: 1)
        #expect(SystemDialogs.isSavePanelField(openText, in: openSnap) == false)
    }

    @Test func safeFileStandardizesPathsAndRefusesSymlinksAndDirectories() throws {
        #expect(SafeFile.standardize("/tmp/a/./b/../c") == "/tmp/a/c")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-safefile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let regular = dir.appendingPathComponent("note.txt")
        try "hello".write(to: regular, atomically: true, encoding: .utf8)
        let link = dir.appendingPathComponent("note-link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: regular)

        #expect(try SafeFile.readUTF8(at: regular.path, maxBytes: 1 << 16) == "hello")

        do {
            _ = try SafeFile.readUTF8(at: link.path, maxBytes: 1 << 16)
            Issue.record("expected SafeFileError.symlink")
        } catch let err as SafeFileError {
            guard case .symlink = err else {
                Issue.record("expected .symlink, got \(err)")
                return
            }
        }

        do {
            _ = try SafeFile.readUTF8(at: dir.path, maxBytes: 1 << 16)
            Issue.record("expected SafeFileError.notRegularFile")
        } catch let err as SafeFileError {
            guard case .notRegularFile = err else {
                Issue.record("expected .notRegularFile, got \(err)")
                return
            }
        }
    }

    @Test func visibleTextMemoryEvictsCaptionsWhenPIDIsReusedByAnotherApp() {
        let memory = TaskEngine.VisibleTextMemory()
        let frame = ScreenRect(x: 40, y: 80, width: 120, height: 28)

        let appA = AppRef(name: "AppA", bundleId: "com.example.appa", pid: 7777)
        var btnA = UIElement(ref: "e1", role: "AXButton", frame: frame, windowRef: "w1")
        btnA.visibleText = "Brush Size: 12"
        let winA = WindowInfo(ref: "w1", title: "A", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 500, height: 400), isMain: true, isFocused: true, windowId: 1)
        let snapA = Snapshot(id: 1, app: appA, windows: [winA], elements: [btnA], focusedRef: nil, truncated: false, durationMs: 1)
        memory.remember(snapA)

        // Same PID + same bundleId receives remembered caption (with stale number stripped).
        var snapA2 = Snapshot(
            id: 2,
            app: appA,
            windows: [winA],
            elements: [UIElement(ref: "e1", role: "AXButton", frame: frame, windowRef: "w1")],
            focusedRef: nil,
            truncated: false,
            durationMs: 1
        )
        memory.apply(&snapA2)
        #expect(snapA2.elements[0].visibleText == "Brush Size:")

        // Same PID reused by a different bundleId must NOT inherit AppA's captions.
        let appB = AppRef(name: "AppB", bundleId: "com.example.appb", pid: 7777)
        let winB = WindowInfo(ref: "w1", title: "B", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 500, height: 400), isMain: true, isFocused: true, windowId: 2)
        var snapB = Snapshot(
            id: 3,
            app: appB,
            windows: [winB],
            elements: [UIElement(ref: "e1", role: "AXButton", frame: frame, windowRef: "w1")],
            focusedRef: nil,
            truncated: false,
            durationMs: 1
        )
        memory.apply(&snapB)
        #expect(snapB.elements[0].visibleText == nil)
    }

    @Test func rowHighlightMeanReturnsNilSafelyOnTruncatedPixelBuffer() {
        let truncated = CapturedImage(
            width: 100,
            height: 100,
            pixels: [UInt8](repeating: 128, count: 16), // far smaller than 100 * 100 * 4
            origin: ScreenPoint(x: 0, y: 0),
            scale: 1
        )
        let row = ScreenRect(x: 20, y: 40, width: 60, height: 20)
        #expect(RowHighlight.mean(row, truncated) == nil)
    }
}
