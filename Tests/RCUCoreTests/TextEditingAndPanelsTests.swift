import Foundation
import Testing
@testable import RCUCore

@Suite struct ReplaceGatingTests {
    let gate = SafetyGate()
    let app = AppRef(name: "TextEdit", bundleId: "com.apple.TextEdit", pid: 1)

    func menu(_ path: [String]) -> RiskClass? {
        gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: .menu, menu: path), app: app))?.risk
    }

    func press(_ name: String, besideSearch: Bool = false, dialog: String? = nil) -> RiskClass? {
        gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: .press, target: Target(label: name)), app: app, targetNames: [name],
                                              dialogText: dialog, besideSearchField: besideSearch))?.risk
    }

    @Test func findAndReplaceIsAnEditNotAnOverwrite() {
        #expect(menu(["Bearbeiten", "Suchen", "Suchen und Ersetzen …"]) == nil)
        #expect(menu(["Edit", "Find", "Find and Replace…"]) == nil)
        #expect(press("Alle ersetzen", besideSearch: true) == nil)
        #expect(press("Replace All", besideSearch: true) == nil)
    }

    @Test func replacingAnExistingItemStillNeedsConfirmation() {
        #expect(press("Ersetzen") == .overwrite, "a bare Replace button may confirm a web page's own dialog")
        #expect(press("Replace", besideSearch: true, dialog: "“notes.txt” already exists. Do you want to replace it?") == .overwrite)
        #expect(press("Overwrite", besideSearch: true) == .overwrite)
        #expect(menu(["Datei", "Löschen und ersetzen"]) != nil, "replacing that also deletes stays gated")
    }
}

@Suite struct FilePanelPathTests {
    /// A native open panel: a search field and another text field (both match an unlabelled @AXTextField), Open and Cancel.
    static func openPanel() -> FakeDesktop {
        let d = FakeDesktop()
        d.mutate {
            $0.windows = [WindowInfo(ref: "w1", title: "Öffnen", role: "AXWindow", subrole: "AXDialog",
                                     frame: ScreenRect(x: 300, y: 200, width: 800, height: 500), isMain: true, isFocused: true)]
            var search = el("e1", "AXTextField", frame: ScreenRect(x: 900, y: 220, width: 180, height: 22))
            search.subrole = "AXSearchField"
            $0.elements = [search, el("e2", "AXTextField", frame: ScreenRect(x: 320, y: 600, width: 200, height: 22)),
                           el("e3", "AXButton", "Öffnen", id: "OKButton", frame: ScreenRect(x: 1000, y: 660, width: 80, height: 26)),
                           el("e4", "AXButton", "Abbrechen", id: "CancelButton", frame: ScreenRect(x: 900, y: 660, width: 80, height: 26)),
                           el("e5", "AXPopUpButton", "Ort", id: "where popup", frame: ScreenRect(x: 500, y: 220, width: 200, height: 26))]
        }
        d.react = { action, state in
            switch action {
            case .key(let k) where k.description == "cmd+shift+g":
                state.elements.append(el("e9", "AXTextField", frame: ScreenRect(x: 500, y: 300, width: 400, height: 22)))
                return .sheetCreated
            case .key(let k) where k.description == "return":
                state.elements.removeAll { $0.ref == "e9" }
                return .elementDestroyed
            case .press(let h) where h.ref == "e3":
                state.windows = [WindowInfo(ref: "w1", title: "notes.txt", role: "AXWindow", frame: ScreenRect(x: 300, y: 200, width: 800, height: 500),
                                            isMain: true, isFocused: true)]
                state.elements = [el("e1", "AXTextArea", value: "The fox")]
                return .windowCreated
            default:
                return nil
            }
        }
        return d
    }

    @Test func aFullPathOpensThroughThePanelWhicheverFieldThePlanNamed() async {
        let d = Self.openPanel()
        let program = Program(steps: [Step(id: 1, action: .set, target: Target(role: "AXTextField"), text: "/tmp/rcu/notes.txt",
                                           expect: .windowAppears("notes\\.txt"))],
                              doneWhen: .windowAppears("notes\\.txt"))
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "open notes.txt"))
        let typed = d.performed.compactMap { a -> String? in if case .setValue(let h, let v) = a { return "\(h.ref)=\(v)" }; return nil }
        #expect(typed == ["e9=/tmp/rcu/notes.txt"], "the path goes into the Go-to-folder field, never the search field")
        #expect(d.state.windows.first?.title == "notes.txt", "\(r.compactText)")
    }
}

@Suite struct ExpressionValidityTests {
    @Test func onlyArithmeticExpressionsAreAccepted() throws {
        #expect(throws: PlanDSL.ParseError.self) {
            try PlanDSL.parse("1 key return -> window \"{=path.split('/').pop()}\"\ndone: file \"/tmp/a.txt\"")
        }
        do {
            _ = try PlanDSL.parse("1 type \"x\"\ndone: value e9 \"{=value(e9).replace(find,replace)}\"")
            Issue.record("a method call is no arithmetic")
        } catch let e as PlanDSL.ParseError {
            #expect(e.description.contains("not arithmetic"))
        }
        let ok = try PlanDSL.parse("param n = 12\n1 type \"{n}+30+7=\"\ndone: value e1 \"{={n}+30+7}\"")
        #expect(ok.resolved.doneWhen == .valueEquals(Target(ref: "e1"), "49"))
    }
}

extension FilePanelPathTests {
    @Test func aReturnMeantForThePanelIsNotTypedIntoTheOpenedDocument() async {
        let d = Self.openPanel()
        let program = Program(steps: [Step(id: 1, action: .set, target: Target(role: "AXTextField"), text: "/tmp/rcu/notes.txt"),
                                      Step(id: 2, action: .key, text: "return")])
        _ = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "open notes.txt"))
        let returns = d.performed.filter { if case .key(let k) = $0 { return k.description == "return" }; return false }
        #expect(returns.count == 1, "only the Go-to-folder sheet's own Return")
        #expect(d.state.windows.first?.title == "notes.txt")
    }
}

@Suite struct ValueWhitespaceTests {
    @Test func aOneLineExpectationMatchesTextThatBreaksLines() {
        let shown = "The quick brown cat jumps over the lazy dog.\nA cat is quick; the cat is brown.\n"
        #expect(WaitHub.shows(shown, "The quick brown cat jumps over the lazy dog. A cat is quick; the cat is brown. "))
        #expect(!WaitHub.shows(shown, "The quick brown fox jumps over the lazy dog. A cat is quick"))
        #expect(!WaitHub.shows("Quarterly report Revenue", "Quarterly report\nRevenue"), "an expectation with its own line break stays exact")
        #expect(TaskEngine.mentionsSearch("replace every \"fox\" with \"cat\"") && TaskEngine.mentionsSearch("ersetze alle Vorkommen"))
    }
}

@Suite struct UIWordTests {
    @Test func aGuessedWordMatchesItsTranslation() {
        #expect(Resolver.labelScore(pattern: "Unbenannt|Untitled", names: ["Ohne Titel"]) == 4)
        #expect(Resolver.labelScore(pattern: "Untitled.*", names: ["Ohne Titel 2"]) == 4)
        #expect(Resolver.labelScore(pattern: "Speichern|Save", names: ["Sichern"]) == 4)
        #expect(Resolver.labelScore(pattern: "Speichern unter:?", names: ["Sichern unter:"]) != nil)
        #expect(Resolver.labelScore(pattern: "Replace All", names: ["Alle ersetzen"]) == 4)
        #expect(Resolver.labelScore(pattern: "Öffnen", names: ["Open"]) == 4)
    }

    @Test func translationsMatchOnlyWholeWords() {
        #expect(Resolver.labelScore(pattern: "New", names: ["Erneut senden"]) == nil)
        #expect(Resolver.labelScore(pattern: "Done", names: ["Define"]) == nil)
        #expect(Resolver.labelScore(pattern: "Quarterly", names: ["Ohne Titel"]) == nil, "words outside the table are unchanged")
    }
}

@Suite struct NestedArithmeticTests {
    @Test func expressionsInsideParametersAndExpressionsAreWorkedOut() throws {
        #expect(Program.substitute("{={s}}", ["s": "{=12+30+7}"]) == "49")
        #expect(Arithmetic.substitute("{={=12+30}*2}") == "84")
        #expect(Arithmetic.substitute("{=1+1} and {=foo}") == "2 and {=foo}")
        let p = try PlanDSL.parse("param sum = {=12+30+7}\n1 type \"{sum}\"\ndone: value e1 \"{={sum}}\"")
        #expect(p.resolved.doneWhen == .valueEquals(Target(ref: "e1"), "49"))
    }
}

@Suite struct SpreadsheetCellTests {
    static func cell(_ ref: String, _ label: String, selected: Bool = false, x: Double, y: Double) -> UIElement {
        var c = el(ref, "AXCell", label, frame: ScreenRect(x: x, y: y, width: 123, height: 25))
        c.selected = selected
        return c
    }

    @Test func aCellShowsWhatItsLabelLeadsWith() {
        let filled = Self.cell("e1", "12, Tabelle 1, Zeile: 2, Spalte: 2", x: 397, y: 232)
        let empty = Self.cell("e2", "Tabelle 1, Zeile: 2, Spalte: 3", x: 519, y: 232)
        let s = snap([filled, empty])
        #expect(WaitHub.evaluateElements(.valueEquals(Target(ref: "e1"), "12"), s))
        #expect(!WaitHub.evaluateElements(.valueEquals(Target(ref: "e2"), "2"), s), "row and column numbers are not content")
        #expect(!WaitHub.evaluateElements(.valueEquals(Target(ref: "e1"), "1"), s))
    }

    @Test func cellsOfAToolkitThatReportsSelectionNeedNoHighlightCheck() async throws {
        let cells = (0..<5).map { Self.cell("e\($0 + 1)", "Tabelle 1, Zeile: \($0 + 2), Spalte: 1", selected: $0 == 4, x: 274, y: 232 + Double($0) * 25) }
        let s = snap(cells)
        let d = FakeDesktop()
        var reclicks = 0
        let r = try await VerifiedOps.confirmRowSelected(cells[0], in: s, app: d.app, desktop: d) { reclicks += 1 }
        #expect(r == .unreadable && reclicks == 0)
    }
}

extension SpreadsheetCellTests {
    static func sheet() -> FakeDesktop {
        let d = FakeDesktop()
        d.mutate { $0.elements = (0..<3).map { i in Self.cell("e\(i + 1)", "Tabelle 1, Zeile: \(i + 2), Spalte: 2", selected: i == 2, x: 397, y: 232 + Double(i) * 25) } }
        d.focusRefused = ["e1", "e2", "e3"]
        d.react = { action, state in
            switch action {
            case .click(let p, _, _, _):
                for i in state.elements.indices { state.elements[i].selected = state.elements[i].frame?.contains(p) == true }
                return .selectionChanged
            case .type:
                return .valueChanged
            case .key(let k) where k.description == "return":
                if let i = state.elements.firstIndex(where: \.selected) { state.elements[i].title = "12, " + (state.elements[i].title ?? "") }
                return .valueChanged
            default:
                return nil
            }
        }
        return d
    }

    @Test func typingIntoACellGoesToTheSelectedCellWithoutSelectingEverything() async {
        let d = Self.sheet()
        let program = Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "12"), Step(id: 2, action: .key, text: "return")],
                              doneWhen: .valueEquals(Target(ref: "e1"), "12"))
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "enter 12"))
        #expect(d.performed.contains(.type("12")))
        #expect(!d.performed.contains { if case .key(let k) = $0 { return k.description == "cmd+a" }; return false }, "Cmd+A would select every cell")
        #expect(r.status == .succeeded, "\(r.compactText)")
    }

    @Test func returnThatCommitsAnEditFollowsAnUnmetExpectation() async {
        let d = Self.sheet()
        let program = Program(steps: [Step(id: 1, action: .click, target: Target(ref: "e1")),
                                      Step(id: 2, action: .type, text: "12", expect: .valueEquals(Target(ref: "e1"), "12")),
                                      Step(id: 3, action: .key, text: "return")],
                              doneWhen: .valueEquals(Target(ref: "e1"), "12"))
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "enter 12"))
        #expect(r.status == .succeeded, "\(r.compactText)")
    }
}

@Test func existsWindowReadsAsTheWindowCheck() throws {
    let p = try PlanDSL.parse("1 menu \"Ablage › Neu …\" -> exists window \"Ohne Titel\"\ndone: gone window \"Vorlage\"")
    #expect(p.steps[0].expect == .windowAppears("Ohne Titel"))
}

@Suite struct DeferredCheckTests {
    static func program() -> Program {
        Program(steps: [Step(id: 1, action: .click, target: Target(ref: "e1")),
                        Step(id: 2, action: .type, text: "12", expect: .valueEquals(Target(ref: "e1"), "12")),
                        Step(id: 3, action: .key, text: "return")])
    }

    @Test func aCheckOnTypedTextWaitsForTheCommitKey() async {
        let d = SpreadsheetCellTests.sheet()
        let react = d.react
        d.react = { action, state in if case .type = action { return nil }; return react?(action, &state) }
        let r = await TaskEngine(desktop: d, planner: nil).run(program: Self.program(), request: GoalRequest(app: "Fake", goal: "enter 12"))
        #expect(!r.compactText.contains("failed"), "\(r.compactText)")
        #expect(r.steps.first { $0.id == 2 }?.outcome.contains("checked after the next key") == true)
    }

    @Test func anEditThatNeverShowsStillFailsAfterTheCommit() async {
        let d = SpreadsheetCellTests.sheet()
        d.react = { action, state in
            if case .click(let p, _, _, _) = action {
                for i in state.elements.indices { state.elements[i].selected = state.elements[i].frame?.contains(p) == true }
                return .selectionChanged
            }
            return nil
        }
        let r = await TaskEngine(desktop: d, planner: nil).run(program: Self.program(), request: GoalRequest(app: "Fake", goal: "enter 12"))
        #expect(r.summary.contains("after committing"), "\(r.compactText)")
    }
}

@Test func styleTextGluedToARoleIsTheText() throws {
    let p = try PlanDSL.parse("1 type \"x\"\ndone: style @AXTextArea\"{heading}\" bold")
    #expect(p.doneWhen == .styled(Target(role: "AXTextArea"), "{heading}", ["bold"]))
}

@Test func aStyleCheckReadsTheTextAreaThatShowsItsText() {
    let s = snap([el("e1", "AXTextArea", "Links Kopfzeile", frame: ScreenRect(x: 400, y: 140, width: 1, height: 17)),
                  el("e2", "AXTextArea", "Text", value: "Quarterly Plan\nRevenue", frame: ScreenRect(x: 400, y: 170, width: 600, height: 900))])
    #expect(WaitHub.styleSubject(Target(role: "AXTextArea"), text: "Quarterly Plan", s)?.ref == "e2")
    #expect(WaitHub.styleSubject(Target(ref: "e1"), text: "Quarterly Plan", s)?.ref == "e1", "a named element is taken as named")
}

@Test func selectingTextFindsTheTextAreaThatShowsIt() async {
    let d = FakeDesktop()
    d.mutate { $0.elements = [el("e1", "AXTextArea", "Links Kopfzeile", frame: ScreenRect(x: 400, y: 140, width: 10, height: 17)),
                              el("e2", "AXTextArea", "Text", value: "Quarterly Plan", frame: ScreenRect(x: 400, y: 170, width: 600, height: 300))] }
    let program = Program(steps: [Step(id: 1, action: .select, target: Target(role: "AXTextArea"), text: "Quarterly Plan")])
    _ = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "select the heading"))
    #expect(d.performed.contains { if case .selectText(let h, let t) = $0 { return h?.ref == "e2" && t == "Quarterly Plan" }; return false })
}

@Test func labelsMatchWhateverSpaceSeparatesTheEllipsis() {
    #expect(Resolver.labelScore(pattern: "Sichern …", names: ["Sichern\u{00A0}…"]) == 4)
    #expect(Resolver.labelScore(pattern: "Sichern…", names: ["Sichern …"]) == 4)
    #expect(Resolver.labelScore(pattern: "Export to PNG", names: ["Export\u{202F}to PNG"]) == 4)
}

@Suite struct PanelConfirmTests {
    static func exportPanel() -> FakeDesktop {
        let d = FakeDesktop()
        d.mutate {
            $0.elements = [el("e1", "AXSheet", "sichern", id: "save-panel", frame: ScreenRect(x: 600, y: 450, width: 400, height: 180)),
                           el("e2", "AXTextField", "Sichern unter:", value: "Ohne Titel.pdf", id: "saveAsNameTextField", frame: ScreenRect(x: 780, y: 470, width: 230, height: 26)),
                           el("e3", "AXButton", "Abbrechen", id: "CancelButton", frame: ScreenRect(x: 820, y: 590, width: 100, height: 26)),
                           el("e4", "AXButton", "Exportieren", id: "OKButton", frame: ScreenRect(x: 930, y: 590, width: 100, height: 26))]
        }
        return d
    }

    @Test func aContainerIsNoButtonEvenUnderItsFullName() {
        let s = snap(Self.exportPanel().state.elements)
        #expect(!Resolver.candidates(for: Target(role: "AXButton", label: "Speichern|Save"), in: s).contains { $0.element.ref == "e1" })
    }

    @Test func confirmWordsAreRecognised() {
        #expect(UIWords.confirms("Speichern|Save") && UIWords.confirms("Sichern …") && UIWords.confirms("OK"))
        #expect(!UIWords.confirms("Abbrechen") && !UIWords.confirms("Save|Delete"))
    }

    @Test func saveInAFilePanelPressesItsDefaultButtonWhateverItsLabel() async {
        let d = Self.exportPanel()
        _ = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .press, target: Target(role: "AXButton", label: "Speichern|Save"))]),
                                                       request: GoalRequest(app: "Fake", goal: "export"))
        #expect(d.performed.contains { if case .press(let h) = $0 { return h.ref == "e4" }; return false })
    }
}

@Suite struct OutputContentTests {
    @Test func aTextOutputMustHoldTheNamesTheGoalQuotes() {
        let c = GoalContract.derive(goal: "In Editor, type \"Idea\" and save the document as HTML to /tmp/document/idea.html.", criterion: nil)
        #expect(c.contents == ["/tmp/document/idea.html": ["Idea"]])
        let done = TaskEngine.completion(nil, contract: c)
        #expect(done == .all([.fileExists("/tmp/document/idea.html"), .fileContains("/tmp/document/idea.html", "Idea")]))
        #expect(GoalContract.derive(goal: "Type \"Plan\" and export the document as PDF to /tmp/plan.pdf", criterion: nil).contents == nil,
                "binary outputs are not read")
        #expect(GoalContract.contains("<text>Idea &amp; Plan</text>", "idea & plan"))
        #expect(!GoalContract.contains("<svg><text>Plan</text></svg>", "Idea"))
    }

    @Test func aNameInsideTheOutputPathIsNotDocumentContent() {
        let goal = "In Editor, type \"Idea\" and save the document as HTML to /tmp/document/idea.html."
        let lazy = Program(steps: [Step(id: 1, action: .set, target: Target(role: "AXTextField"), text: "/tmp/document/idea.html")], doneWhen: .fileExists("/tmp/document/idea.html"))
        #expect(PlanScore.assess(lazy, goal: goal, observation: "app: Editor").reasons.contains("missing-name"))
    }

    @Test func fileContainsParsesAndRoundTrips() throws {
        let p = try PlanDSL.parse("1 key cmd+s\ndone: file \"/tmp/a.svg\" contains \"Idea\"")
        #expect(p.doneWhen == .fileContains("/tmp/a.svg", "Idea"))
        #expect(try PlanDSL.parse(PlanDSL.serialize(p)).doneWhen == p.doneWhen)
    }
}

@Test func aTargetStillRenderingIsFoundOnceTheUISettles() async {
    let d = FakeDesktop()
    d.reactionDelayMs = 150
    d.mutate { $0.elements = [el("e1", "AXButton", "Close dialog", frame: ScreenRect(x: 10, y: 10, width: 80, height: 24))] }
    d.react = { action, state in
        guard case .press = action, state.elements.count == 1 else { return nil }
        state.elements = [el("e2", "AXPopUpButton", "Main menu", frame: ScreenRect(x: 10, y: 40, width: 36, height: 36))]
        return .layoutChanged
    }
    // Closing the dialog re-renders the page: it keeps reporting changes until the page's menu appears.
    d.onPerform = { _ in Task { for _ in 0..<5 { try? await Task.sleep(nanoseconds: 30_000_000); d.emit(.layoutChanged) } } }
    let program = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1")),
                                  Step(id: 2, action: .press, target: Target(role: "AXPopUpButton", label: "Main menu"))])
    _ = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "open the menu"))
    #expect(d.performed.filter { if case .press = $0 { return true }; return false }.count == 2)
}

@Test func typingIsRefusedIntoTheOldDocumentOnceANewOneTookFocus() async {
    let d = FakeDesktop()
    d.mutate {
        $0.windows = [WindowInfo(ref: "w1", title: "notes.txt", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 600, height: 400), isMain: true, isFocused: true, windowId: 1)]
        $0.elements = [el("e8", "AXTextArea", value: "The quick brown cat", id: "First Text View", frame: ScreenRect(x: 0, y: 40, width: 600, height: 360))]
        $0.menu = [MenuCommand(path: ["Ablage", "Neu"], enabled: true, shortcut: "cmd+n")]
    }
    d.react = { action, state in
        guard case .menu = action else { return nil }
        state.windows[0].isFocused = false
        state.windows.insert(WindowInfo(ref: "w1", title: "Unbenannt", role: "AXWindow", frame: ScreenRect(x: 40, y: 40, width: 600, height: 400),
                                        isMain: true, isFocused: true, windowId: 2), at: 0)
        state.windows[1].ref = "w2"
        state.elements = [el("e8", "AXTextArea", value: "", id: "First Text View", frame: ScreenRect(x: 40, y: 80, width: 600, height: 360)),
                          el("e9", "AXTextArea", value: "The quick brown cat", id: "First Text View", frame: ScreenRect(x: 0, y: 40, width: 600, height: 360), window: "w2")]
        return .windowCreated
    }
    let program = Program(steps: [Step(id: 1, action: .menu, menu: ["Ablage", "Neu"], expect: .windowAppears("Unbenannt")),
                                  Step(id: 2, action: .type, target: Target(ref: "e8"), text: "apples")])
    let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "type apples into a new document"))
    #expect(d.state.elements.first { $0.ref == "e9" }?.value == "The quick brown cat", "the old document is untouched")
    #expect(!d.performed.contains(.type("apples")), "\(r.compactText)")
}

@Test func aLearnedStepNamingTheFileByItsNameFollowsTheParameter() {
    let step = Step(id: 1, action: .menu, menu: ["Ablage", "Benutzte Dokumente", "notes.txt"], expect: .windowAppears("notes\\.txt"))
    let general = TaskEngine.namingFiles(step, params: ["path": "/tmp/a/notes.txt"], template: "In TextEdit, open {path} and save it")
    #expect(general.menu == ["Ablage", "Benutzte Dokumente", "{path:name}"])
    let replay = general.substituting(["path": "/tmp/b/letter.rtf"])
    #expect(replay.menu == ["Ablage", "Benutzte Dokumente", "letter.rtf"] && replay.expect == .windowAppears("letter.rtf"))
}

@Suite struct ColourWellTests {
    static func editor() -> FakeDesktop {
        let d = FakeDesktop()
        d.mutate {
            $0.windows = [WindowInfo(ref: "w1", title: "letter.rtf", role: "AXWindow", frame: ScreenRect(x: 300, y: 100, width: 600, height: 500), isMain: true, isFocused: true, windowId: 1)]
            $0.elements = [el("e1", "AXTextArea", value: "Please read this urgent note", frame: ScreenRect(x: 300, y: 200, width: 600, height: 400)),
                           el("e2", "AXColorWell", "Text colour", value: "rgb 0 0 0 1", frame: ScreenRect(x: 400, y: 140, width: 22, height: 22))]
        }
        d.react = { action, state in
            func focus(_ ref: String?) { for i in state.elements.indices { state.elements[i].focused = state.elements[i].ref == ref } }
            switch action {
            case .press(let h) where h.ref == "e2":
                state.elements.append(el("e10", "AXButton", "Show Colors…", frame: ScreenRect(x: 400, y: 300, width: 120, height: 22)))
                return .windowCreated
            case .press(let h) where h.ref == "e10":
                state.elements.removeAll { $0.ref == "e10" }
                state.windows.append(WindowInfo(ref: "w2", title: "Colors", role: "AXWindow", subrole: "AXFloatingWindow", frame: ScreenRect(x: 0, y: 600, width: 250, height: 400)))
                state.elements += [el("e20", "AXSlider", id: "opacity", frame: ScreenRect(x: 20, y: 940, width: 150, height: 20), window: "w2"),
                                   el("e21", "AXTextField", value: "0 %", id: "opacity", frame: ScreenRect(x: 180, y: 940, width: 50, height: 24), window: "w2"),
                                   el("e22", "AXTextField", value: "000000", id: "hex", frame: ScreenRect(x: 170, y: 910, width: 60, height: 24), window: "w2")]
                return .windowCreated
            case .click(let p, _, _, _):
                focus(state.elements.first { $0.role == "AXTextField" && $0.frame?.contains(p) == true }?.ref)
                return .focusedElementChanged
            case .type(let t):
                if let i = state.elements.firstIndex(where: \.focused) { state.elements[i].value = t }
                return .valueChanged
            case .key(let k) where k.description == "return":
                let opacity = Double(state.elements.first { $0.ref == "e21" }?.value?.split(separator: " ").first ?? "0") ?? 0
                if let hex = state.elements.first(where: { $0.ref == "e22" })?.value, let c = ColourSample.parse(hex),
                   state.elements.first(where: \.focused)?.ref == "e22", let w = state.elements.firstIndex(where: { $0.ref == "e2" }) {
                    state.elements[w].value = "rgb \(Double(c.r) / 255) \(Double(c.g) / 255) \(Double(c.b) / 255) \(opacity / 100)"
                }
                return .valueChanged
            default:
                return nil
            }
        }
        return d
    }

    @Test func aColourWellIsSetExactlyThroughTheColorsPanel() async {
        let d = Self.editor()
        let program = Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e2"), text: "#FF0000")], doneWhen: .valueEquals(Target(ref: "e2"), "#FF0000"))
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "make the text red (#FF0000)"))
        #expect(d.state.elements.first { $0.ref == "e2" }?.value == "rgb 1.0 0.0 0.0 1.0", "\(r.compactText)")
        #expect(r.status == .succeeded, "\(r.compactText)")
        #expect(d.state.elements.first { $0.ref == "e1" }?.value == "Please read this urgent note", "nothing was typed into the document")
    }
}

extension ColourWellTests {
    @Test func pressingAWellForTheGoalsColourSetsItExactly() async {
        let d = Self.editor()
        let program = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e2"))], doneWhen: .valueEquals(Target(ref: "e2"), "#FF0000"))
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "make the word red (#FF0000)"))
        #expect(r.status == .succeeded, "\(r.compactText)")
        #expect(TaskEngine.goalColour("red #FF0000 and blue #0000FF") == nil, "two colours leave the choice to the plan")
    }
}

@Test func escalatingHandlersAreForDialogsOnly() {
    #expect(TaskEngine.handlerApplies(Handler(when: .windowAppears("Ersetzen|Replace"), steps: [Step(id: 1, action: .escalate, text: "would replace")])))
    #expect(TaskEngine.handlerApplies(Handler(when: .exists(Target(role: "AXButton", label: "Ersetzen")), steps: [Step(id: 1, action: .escalate, text: "x")])))
    #expect(!TaskEngine.handlerApplies(Handler(when: .exists(Target(text: "urgent")), steps: [Step(id: 1, action: .escalate, text: "the word was found")])))
    #expect(TaskEngine.handlerApplies(Handler(when: .exists(Target(text: "urgent")), steps: [Step(id: 1, action: .key, text: "escape")])), "other handlers are unaffected")
}

@Test func valuesAndColoursGluedToARoleAreTheValue() throws {
    let p = try PlanDSL.parse("param hex = #FF0000\n1 set @AXColorWell\"{hex}\" -> color @AXColorWell\"{hex}\"\ndone: value @AXTextArea\"urgent\" and color @AXColorWell\"{hex}\"")
    #expect(p.steps[0].expect == .colorIs(Target(role: "AXColorWell"), "{hex}"))
    #expect(p.doneWhen == .all([.valueEquals(Target(role: "AXTextArea"), "urgent"), .colorIs(Target(role: "AXColorWell"), "{hex}")]))
}

extension ColourWellTests {
    @Test func aPanelThatIsNotOnScreenIsOpenedAgainBeforeAnyInput() async {
        let d = Self.editor()
        // A Colors panel from earlier is still listed but no longer shown.
        d.mutate {
            $0.windows.append(WindowInfo(ref: "w2", title: "Colors", role: "AXWindow", subrole: "AXFloatingWindow", frame: ScreenRect(x: 0, y: 600, width: 250, height: 400), windowId: 9))
            $0.elements += [el("e20", "AXSlider", id: "opacity", frame: ScreenRect(x: 20, y: 940, width: 150, height: 20), window: "w2"),
                            el("e21", "AXTextField", value: "100 %", id: "opacity", frame: ScreenRect(x: 180, y: 940, width: 50, height: 24), window: "w2"),
                            el("e22", "AXTextField", value: "000000", id: "hex", frame: ScreenRect(x: 170, y: 910, width: 60, height: 24), window: "w2")]
        }
        d.offscreenWindows = [9]
        let react = d.react
        d.react = { action, state in
            if case .press(let h) = action, h.ref == "e10" {
                // Showing the panel again brings it on screen.
                state.elements.removeAll { $0.ref == "e10" || $0.windowRef == "w2" }
                state.windows.removeAll { $0.ref == "w2" }
            }
            return react?(action, &state)
        }
        let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e2"), text: "#FF0000")]),
                                                           request: GoalRequest(app: "Fake", goal: "make the text red (#FF0000)"))
        #expect(d.state.elements.first { $0.ref == "e2" }?.value == "rgb 1.0 0.0 0.0 1.0", "\(r.compactText)")
        #expect(!d.performed.contains { if case .click(let p, _, _, _) = $0 { return p == ScreenPoint(x: 200, y: 922) && d.state.windows.contains { $0.windowId == 9 } }; return false })
    }
}

@Suite struct VisualUnavailableTests {
    @Test func plansNeedingTheJudgeAreNotAdmittedWhileItIsUnavailable() {
        let goal = "In TextEdit, make the word \"urgent\" red (#FF0000)"
        let marked = Program(steps: [Step(id: 1, action: .click, target: Target(mark: "text colour button")),
                                     Step(id: 2, action: .set, target: Target(ref: "e3"), text: "#FF0000")], doneWhen: .check("Is urgent red?"))
        #expect(PlanScore.assess(marked, goal: goal, observation: "app: TextEdit", visualUnavailable: true).reasons.contains("visual-unavailable"))
        #expect(!PlanScore.assess(marked, goal: goal, observation: "app: TextEdit").reasons.contains("visual-unavailable"))
        let plain = Program(steps: [Step(id: 1, action: .select, target: Target(ref: "e1"), text: "urgent"),
                                    Step(id: 2, action: .set, target: Target(ref: "e3"), text: "#FF0000")], doneWhen: .valueEquals(Target(ref: "e3"), "#FF0000"))
        #expect(PlanScore.assess(plain, goal: goal, observation: "app: TextEdit", visualUnavailable: true).admissible)
    }

    @Test func aFailingJudgeMarksTheRunForReplans() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Go")] }
        let grounder = FakeGrounder()
        let checker = FakeChecker([], error: ModelError.unauthorized)
        let planner = FakePlanner([.success(Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"))], doneWhen: .check("Is it done?"))),
                                   .success(Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"))], doneWhen: .exists(Target(label: "Go"))))])
        _ = await TaskEngine(desktop: d, planner: planner, grounder: grounder, checker: checker).run(GoalRequest(app: "Fake", goal: "press go"))
        #expect(planner.requests.count == 2)
        #expect(planner.requests.first?.visualUnavailable == false && planner.requests.last?.visualUnavailable == true)
    }
}

@Test func aFormattingToggleIsNotRepeatedOnTextThatAlreadyHasTheStyle() async {
    let d = FakeDesktop()
    d.mutate {
        $0.elements = [el("e1", "AXTextArea", value: "Please read this urgent note")]
        $0.menu = [MenuCommand(path: ["Format", "Schrift", "Fett"], enabled: true, shortcut: "cmd+b")]
    }
    d.styles = ["urgent": TextStyle(bold: true, fontName: "Helvetica-Bold")]
    let program = Program(steps: [Step(id: 1, action: .select, target: Target(ref: "e1"), text: "urgent"),
                                  Step(id: 2, action: .menu, menu: ["Format", "Schrift", "Fett"], expect: .styled(Target(ref: "e1"), "urgent", ["bold"]))],
                          doneWhen: .styled(Target(ref: "e1"), "urgent", ["bold"]))
    let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "make \"urgent\" bold"))
    #expect(!d.performed.contains(.menu(["Format", "Schrift", "Fett"])), "Bold again would remove it")
    #expect(r.status == .succeeded, "\(r.compactText)")
}

@Test func typingAWordTheGoalActsOnIntoTextThatHasItIsRefused() async {
    #expect(TaskEngine.duplicatesNamedText("urgent", goal: "make the word \"urgent\" bold and red (#FF0000)"))
    #expect(!TaskEngine.duplicatesNamedText("urgent", goal: "type the word \"urgent\" at the end"))
    let d = FakeDesktop()
    d.mutate { $0.elements = [el("e1", "AXTextArea", value: "Please read this urgent note")] }
    let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .type, target: Target(ref: "e1"), text: "urgent")]),
                                                       request: GoalRequest(app: "Fake", goal: "make the word \"urgent\" bold"))
    #expect(!d.performed.contains(.type("urgent")) && r.summary.contains("select it"), "\(r.compactText)")
}

@Test func aColourCheckOnAWellReadsItsStatedColour() async {
    let d = FakeDesktop()
    d.mutate { $0.elements = [el("e3", "AXColorWell", "Textfarbe", value: "rgb 1 0 0 1", frame: ScreenRect(x: 10, y: 10, width: 22, height: 22))] }
    let hub = WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: nil)
    #expect(await hub.evaluate(.colorIs(Target(ref: "e3"), "#FF0000"), app: d.app), "the fake's white capture would say otherwise")
    #expect(!(await hub.evaluate(.colorIs(Target(ref: "e3"), "#0000FF"), app: d.app)))
}

@Test func searchingForTextTheGoalQuotesIsAllowed() async {
    let d = FakeDesktop()
    var find = el("e1", "AXTextField", "Find", frame: ScreenRect(x: 10, y: 10, width: 150, height: 22))
    find.subrole = "AXSearchField"
    find.focused = true
    d.mutate { $0.elements = [find] }
    _ = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .type, text: "DEBUG = False")]),
                                                    request: GoalRequest(app: "Fake", goal: "change \"DEBUG = False\" to \"DEBUG = True\" and save"))
    #expect(d.performed.contains(.type("DEBUG = False")))
    let d2 = FakeDesktop()
    d2.mutate { $0.elements = [find] }
    _ = await TaskEngine(desktop: d2, planner: nil).run(program: Program(steps: [Step(id: 1, action: .type, text: "hello")]),
                                                     request: GoalRequest(app: "Fake", goal: "change \"DEBUG = False\" to \"DEBUG = True\" and save"))
    #expect(!d2.performed.contains(.type("hello")), "other text still stays out of a search field")
}

@Test func aReplaceFieldMayTakeTheTextItAlreadyShows() async {
    let d = FakeDesktop()
    var replace = el("e1", "AXTextArea", "Replace", value: "DEBUG = True", frame: ScreenRect(x: 10, y: 10, width: 150, height: 22))
    replace.focused = true
    d.mutate { $0.elements = [replace] }
    _ = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .type, target: Target(ref: "e1"), text: "DEBUG = True")]),
                                                    request: GoalRequest(app: "Fake", goal: "change \"DEBUG = False\" to \"DEBUG = True\""))
    #expect(d.performed.contains(.type("DEBUG = True")))
}

@Test func aFieldFocusedByTheClickTakesTypingEvenWhenTheFocusWriteIsRefused() async {
    let d = FakeDesktop()
    d.mutate { $0.elements = [el("e1", "AXTextArea", "Find", frame: ScreenRect(x: 10, y: 10, width: 150, height: 22))] }
    d.focusRefused = ["e1"]
    d.react = { action, state in
        if case .click = action { state.elements[0].focused = true; return .focusedElementChanged }
        return nil
    }
    _ = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .type, target: Target(ref: "e1"), text: "DEBUG")]),
                                                    request: GoalRequest(app: "Fake", goal: "find \"DEBUG\""))
    #expect(d.performed.contains(.type("DEBUG")))
}

@Test func aLabelWithAShortcutHintStillMatches() {
    #expect(Resolver.labelScore(pattern: "Replace All", names: ["Replace All (⌘Enter)"]) != nil)
    let s = snap([el("e1", "AXButton", "Replace All (⌘Enter)", frame: ScreenRect(x: 10, y: 10, width: 22, height: 22))])
    #expect(Resolver.candidates(for: Target(role: "AXButton", label: "Replace All"), in: s).first?.element.ref == "e1")
}

@Test func aRoleThatExtendsAnotherIsReadWhole() throws {
    let p = try PlanDSL.parse("1 press e5 -> exists @AXTable\ndone: exists @AXTabGroup")
    #expect(p.steps[0].expect == .exists(Target(role: "AXTable")) && p.doneWhen == .exists(Target(role: "AXTabGroup")))
    #expect(try PlanDSL.parse("1 press @AXTabGlued\"").steps[0].target?.role == "AXTab", "a glued label still repairs")
}

@Test func aUrlTheGoalGivesMayBeTypedIntoAnAddressField() {
    #expect(TaskEngine.statedInGoal("file:///tmp/order.html", "In Safari, open file:///tmp/order.html and press Place order"))
    #expect(!TaskEngine.statedInGoal("cats", "In Safari, open file:///tmp/order.html"))
}

@Test func typingAfterAClickThatDidNotMoveFocusIsRefused() async {
    let d = FakeDesktop()
    var product = el("e1", "AXTextField", "Product", value: "Atlas", frame: ScreenRect(x: 10, y: 10, width: 150, height: 22))
    product.focused = true
    d.mutate { $0.elements = [product, el("e2", "AXTextField", "Quantity", frame: ScreenRect(x: 200, y: 10, width: 150, height: 22))] }
    // The click lands but keyboard focus stays in Product.
    let program = Program(steps: [Step(id: 1, action: .click, target: Target(ref: "e2")), Step(id: 2, action: .type, text: "3")])
    let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "enter 3 as the quantity"))
    #expect(!d.performed.contains(.type("3")), "\(r.compactText)")
    #expect(r.summary.contains("stayed in Product"))
}

@Test func aPageFieldWhoseFocusCannotBeConfirmedTakesTheTextAsAValue() async {
    let d = FakeDesktop()
    var field = el("e2", "AXTextField", "Product", frame: ScreenRect(x: 100, y: 100, width: 150, height: 22))
    field.parentRef = "e1"
    d.mutate { $0.elements = [el("e1", "AXWebArea", "Order form", frame: ScreenRect(x: 0, y: 50, width: 800, height: 600)), field] }
    d.focusRefused = ["e2"]
    _ = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .type, target: Target(ref: "e2"), text: "Atlas")]),
                                                    request: GoalRequest(app: "Fake", goal: "enter Atlas as the product"))
    #expect(d.state.elements.first { $0.ref == "e2" }?.value == "Atlas")
    #expect(!d.performed.contains(.type("Atlas")), "no keystrokes were sent blind")
}

@Suite struct InformationGoalTests {
    @Test func anAnswerNoCheckComparedIsShownNotVerified() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXTextField", "Search", value: "ephemeral"), el("e2", "AXStaticText", value: "lasting a very short time")] }
        let program = Program(steps: [Step(id: 1, action: .focus, target: Target(ref: "e1"))], doneWhen: .valueEquals(Target(ref: "e1"), "ephemeral"))
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "Look up \"ephemeral\" and tell me its first definition"))
        #expect(r.status == .succeeded && r.verification == .answerShown, "\(r.compactText)")
        #expect(r.observation?.contains("lasting a very short time") == true)
    }

    @Test func aComputedAnswerThatHoldsIsVerified() {
        #expect(TaskEngine.checksAnswer(.valueEquals(Target(ref: "e34"), "7006561"), goal: "In Calculator, compute 1234 × 5678 − 91 and tell me the result."))
        #expect(!TaskEngine.checksAnswer(.valueEquals(Target(ref: "e1"), "ephemeral"), goal: "look up \"ephemeral\" and tell me"))
    }
}

@Suite struct NumericFieldTests {
    /// A Qt spin box: it refuses value writes, typing inserts at the caret, Cmd+A selects its text.
    static func dialog() -> FakeDesktop {
        let d = FakeDesktop()
        var width = el("e1", "AXIncrementor", "Breite:", value: "1500", frame: ScreenRect(x: 100, y: 100, width: 100, height: 22))
        width.focused = true
        d.mutate { $0.elements = [width, el("e2", "AXComboBox", nil, value: "Pixel (px)", frame: ScreenRect(x: 210, y: 100, width: 90, height: 22))] }
        let selectedAll = LockedFlag()
        d.react = { action, state in
            guard let i = state.elements.firstIndex(where: \.focused) else { return nil }
            switch action {
            case .key(let k) where k.description == "cmd+a":
                selectedAll.set(true)
                return nil
            case .type(let t):
                state.elements[i].value = selectedAll.get() ? t : (state.elements[i].value ?? "") + t
                selectedAll.set(false)
                return .valueChanged
            default:
                return nil
            }
        }
        return d
    }

    @Test func aNumberTypedIntoASpinBoxReplacesItsNumber() async {
        let d = Self.dialog()
        let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .type, text: "640")]),
                                                               request: GoalRequest(app: "Fake", goal: "make the image 640 pixels wide"))
        #expect(d.state.elements[0].value == "640", "\(r.compactText)")
    }

    @Test func aReturnTypedAfterANumberIsAKeyNotPartOfTheValue() async {
        let d = Self.dialog()
        let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .type, text: "640\n")]),
                                                               request: GoalRequest(app: "Fake", goal: "make the image 640 pixels wide", explicit: true))
        #expect(d.state.elements[0].value == "640", "\(r.compactText) \(d.performed)")
        let keys = d.performed.compactMap { a -> String? in if case .key(let k) = a { return k.description }; return nil }
        #expect(keys.last == "return", "\(keys)")
        #expect(TaskEngine.trailingKeys("5\n\t").map(\.key) == ["return", "tab"] && TaskEngine.trailingKeys("5").isEmpty)
    }

    @Test func aNumberAndItsReturnGoToAFieldThatHasTheKeyboard() async {
        // An inspector field beside a table that holds the keyboard: written without focus, the number would only
        // show, and the Return would move the table's selection.
        let d = FakeDesktop()
        var table = el("e1", "AXTable", "Table 1")
        table.focused = true
        d.mutate { $0.elements = [table, el("e2", "AXTextField", "Columns", value: "7", frame: ScreenRect(x: 300, y: 100, width: 60, height: 22))] }
        let focusedAtReturn = LockedFlag()
        d.onPerform = { action in
            if case .key(let k) = action, k.description == "return" { focusedAtReturn.set(d.state.elements.first { $0.ref == "e2" }?.focused == true) }
        }
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .type, target: Target(ref: "e2"), text: "3\n")]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(d.state.elements.first { $0.ref == "e2" }?.value == "3", "\(d.performed)")
        #expect(focusedAtReturn.get(), "the Return was sent while the field did not have the keyboard: \(d.performed)")
        // A field that will not take the keyboard gets neither the number nor the key.
        let refused = FakeDesktop()
        refused.mutate { $0.elements = [table, el("e2", "AXTextField", "Columns", value: "7", frame: ScreenRect(x: 300, y: 100, width: 60, height: 22))] }
        refused.focusRefused = ["e2"]
        let failed = await TaskEngine(desktop: refused, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .type, target: Target(ref: "e2"), text: "3\n")]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(failed.status == .needsHelp && failed.summary.contains("did not take keyboard focus"), "\(failed.summary)")
        #expect(refused.state.elements.first { $0.ref == "e2" }?.value == "7")
        #expect(!refused.performed.contains { if case .key(let k) = $0 { return k.description == "return" }; return false })
    }

    @Test func aSaveFollowsAnEditNoSoonerThanAPersonCouldIssueIt() async {
        let d = FakeDesktop()
        var area = el("e1", "AXTextArea", nil, value: "")
        area.focused = true
        d.mutate { $0.elements = [area] }
        let times = LockedTimes()
        d.onPerform = { action in
            switch action {
            case .key(let k): times.add("key " + k.description)
            default: break
            }
        }
        _ = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .key, text: "a"), Step(id: 2, action: .key, text: "cmd+s"), Step(id: 3, action: .key, text: "tab")]),
            request: GoalRequest(app: "Fake", goal: "type and save", explicit: true))
        let stamps = times.all
        let save = stamps.first { $0.name == "key cmd+s" }
        #expect(stamps.count >= 2 && save != nil, "\(stamps.map(\.name))")
        if let first = stamps.first, let save {
            #expect(save.ms - first.ms >= TaskEngine.commandPacingMs - 20, "the save went out \(Int(save.ms - first.ms)) ms after the key before it")
        }
        #expect(TaskEngine.isCommand(Step(id: 1, action: .menu, text: "File › Save")) && TaskEngine.isCommand(Step(id: 1, action: .key, text: "cmd+s")))
        #expect(!TaskEngine.isCommand(Step(id: 1, action: .key, text: "tab")) && !TaskEngine.isCommand(Step(id: 1, action: .type, text: "x")))
        // The commands that act on the document are those of the application's menu and the one after it, in any language.
        let menu = [MenuCommand(path: ["Editor", "Einstellungen …"], shortcut: "cmd+,"), MenuCommand(path: ["Ablage", "Sichern …"], shortcut: "cmd+s"),
                    MenuCommand(path: ["Ablage", "Neu"], shortcut: "cmd+n"), MenuCommand(path: ["Bearbeiten", "Alles auswählen"], shortcut: "cmd+a"),
                    MenuCommand(path: ["Format", "Schrift", "Fett"], shortcut: "cmd+b")]
        func document(_ s: Step) -> Bool { TaskEngine.isDocumentCommand(s, menu: menu) }
        #expect(document(Step(id: 1, action: .key, text: "cmd+s")) && document(Step(id: 1, action: .menu, menu: ["Ablage", "Sichern …"])))
        #expect(!document(Step(id: 1, action: .key, text: "cmd+b")) && !document(Step(id: 1, action: .key, text: "cmd+a")))
        #expect(!document(Step(id: 1, action: .menu, menu: ["Format", "Schrift", "Fett"])) && !document(Step(id: 1, action: .type, text: "x")))
        // What the menus do not tell may act on the document.
        #expect(document(Step(id: 1, action: .key, text: "cmd+shift+e")) && TaskEngine.isDocumentCommand(Step(id: 1, action: .key, text: "cmd+b"), menu: []))
    }

    @Test func textTypedAfterACommandWaitsForTheFieldItOpens() async {
        // A file list: a command adds a row whose name field takes the keyboard a moment later.
        let d = FakeDesktop()
        var list = el("e1", "AXOutline", "Files")
        list.focused = true
        d.mutate { $0.elements = [list, el("e2", "AXTextField", "Name", value: "untitled folder")] }
        let typedInto = LockedFlag()
        d.onPerform = { action in
            switch action {
            case .type:
                typedInto.set(d.state.elements[1].focused)
            case .key(let k) where k.description == "cmd+shift+n":
                Task {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    d.mutate { $0.elements[0].focused = false; $0.elements[1].focused = true }
                    d.emit(.focusedElementChanged)
                }
            default:
                break
            }
        }
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .key, text: "cmd+shift+n"), Step(id: 2, action: .type, text: "Invoices 2026\n")]),
            request: GoalRequest(app: "Fake", goal: "new folder", explicit: true))
        #expect(typedInto.get(), "the text went out before the name field had the keyboard: \(d.performed) \(r.compactText)")
        #expect(TaskEngine.mayOpenField(Step(id: 1, action: .key, text: "return")) && TaskEngine.mayOpenField(Step(id: 1, action: .menu, text: "File › New Folder")))
        #expect(!TaskEngine.mayOpenField(Step(id: 1, action: .key, text: "tab")) && !TaskEngine.mayOpenField(Step(id: 1, action: .click, target: Target(ref: "e1"))))
    }

    @Test func keysWaitBehindInputThatMovesTheKeyboard() {
        #expect(TaskEngine.mayMoveKeyboard(Step(id: 1, action: .key, text: "cmd+shift+g")))
        #expect(TaskEngine.mayMoveKeyboard(Step(id: 1, action: .key, text: "return")) && TaskEngine.mayMoveKeyboard(Step(id: 1, action: .click, target: Target(ref: "e1"))))
        #expect(!TaskEngine.mayMoveKeyboard(Step(id: 1, action: .key, text: "tab")) && !TaskEngine.mayMoveKeyboard(Step(id: 1, action: .key, text: "shift+right")))
        #expect(!TaskEngine.mayMoveKeyboard(Step(id: 1, action: .scroll, target: Target(ref: "e1"))))
    }

    @Test func aTargetedNumberReplacesToo() async {
        let d = Self.dialog()
        d.mutate { $0.elements[0].focused = false }
        let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .type, target: Target(ref: "e1"), text: "640")]),
                                                               request: GoalRequest(app: "Fake", goal: "make the image 640 pixels wide"))
        #expect(d.state.elements[0].value == "640", "\(r.compactText)")
    }

    @Test func textAndTextFieldsKeepInsertingAtTheCaret() {
        #expect(!TaskEngine.replacesNumber("640", in: el("e1", "AXTextArea", nil, value: "12")))
        #expect(!TaskEngine.replacesNumber("Jr.", in: el("e1", "AXTextField", nil, value: "12")))
        #expect(!TaskEngine.replacesNumber("3", in: el("e1", "AXTextField", nil, value: "Atlas")))
        #expect(TaskEngine.replacesNumber("3", in: el("e1", "AXTextField", "Quantity", value: "1")))
        #expect(TaskEngine.replacesNumber("20", in: el("e1", "AXIncrementor", nil, value: "1,00 px")))
        #expect(!TaskEngine.replacesNumber("640", in: el("e1", "AXIncrementor", nil, value: "")))
    }
}

/// When each of the actions a fake desktop received arrived.
final class LockedTimes: @unchecked Sendable {
    private let lock = NSLock()
    private let start = DispatchTime.now()
    private var stamps: [(name: String, ms: Double)] = []
    func add(_ name: String) {
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        lock.withLock { stamps.append((name, ms)) }
    }
    var all: [(name: String, ms: Double)] { lock.withLock { stamps } }
}

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func get() -> Bool { lock.withLock { value } }
    func set(_ v: Bool) { lock.withLock { value = v } }
}

@Suite struct SheetTests {
    /// A main window whose New Document dialog is attached as a sheet.
    static func window() -> Snapshot {
        var sheet = el("e2", "AXSheet", frame: ScreenRect(x: 300, y: 200, width: 400, height: 300))
        sheet.childCount = 2
        var width = el("e3", "AXIncrementor", "Breite:", value: "1500", frame: ScreenRect(x: 400, y: 250, width: 100, height: 22))
        width.parentRef = "e2"
        var create = el("e4", "AXButton", "Erstellen", frame: ScreenRect(x: 600, y: 450, width: 80, height: 24))
        create.parentRef = "e2"
        return snap([el("e1", "AXButton", "Neues Dokument", frame: ScreenRect(x: 20, y: 100, width: 120, height: 40)), sheet, width, create])
    }

    @Test func anElementBehindASheetIsNoTarget() async throws {
        let s = Self.window()
        let r = Resolver(desktop: FakeDesktop(), grounder: nil)
        await #expect(throws: ResolveError.self) { try await r.resolve(Target(ref: "e1"), in: s, app: FakeDesktop().app) }
        #expect(Resolver.candidates(for: Target(role: "AXButton", label: "Neues Dokument"), in: s).isEmpty)
        #expect(try await r.resolve(Target(role: "AXIncrementor", label: "Breite"), in: s, app: FakeDesktop().app).0.element?.ref == "e3")
        #expect(throws: ResolveError.self) { try Resolver.relative(Target(ref: "w1", relative: ScreenPoint(x: 0.1, y: 0.9)), in: s) }
    }

    @Test func theSheetIsListedFirstAndFlagged() {
        let text = ObservationRenderer().render(Self.window())
        #expect(text.contains("with sheet e2"))
        let first = text.range(of: "e3 AXIncrementor")!.lowerBound, behind = text.range(of: "e1 AXButton")!.lowerBound
        #expect(first < behind)
    }

    @Test func returnInASheetIsJudgedByTheSheetsButtons() {
        var s = Self.window()
        s.elements.append(el("e5", "AXButton", "Ebene entfernen", frame: ScreenRect(x: 760, y: 500, width: 24, height: 24)))
        let dialog = TaskEngine.dialogContext("w1", in: s)
        #expect(dialog?.buttons == ["Erstellen"], "\(String(describing: dialog))")
    }

    @Test func pressingBehindASheetOpensNoSecondDialog() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = Self.window().elements }
        let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"))]),
                                                               request: GoalRequest(app: "Fake", goal: "create a new document"))
        #expect(!d.performed.contains { if case .press = $0 { return true }; return false }, "\(r.compactText)")
        #expect(r.summary.contains("behind the sheet e2"), "\(r.summary)")
    }
}

@Test func aParameterNamedInAnExpressionStandsForItsNumber() throws {
    let p = try PlanDSL.parse("param width = 500\nparam name = Notes\n1 type \"{=width}\"\n2 type \"{=width*2}\"\n3 type \"{name}\"")
    #expect(p.resolved.steps.map(\.text) == ["500", "1000", "Notes"])
    #expect(throws: PlanDSL.ParseError.self) { try PlanDSL.parse("param name = Notes\n1 type \"{=name}\"") }
}

@Test func typingIntoAFocusedButtonIsRefused() async {
    let d = FakeDesktop()
    var button = el("e1", "AXButton", "500 x 500 (1,0 MiB)", frame: ScreenRect(x: 10, y: 10, width: 120, height: 22))
    button.focused = true
    d.mutate { $0.elements = [button] }
    let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .type, text: "Notes")]),
                                                           request: GoalRequest(app: "Fake", goal: "name the folder Notes"))
    #expect(!d.performed.contains(.type("Notes")), "\(r.compactText)")
    #expect(r.summary.contains("takes no text"))
}

@Test func aBackgroundDoubleClickWithNoEffectGoesAgainAsRealInput() async {
    let d = FakeDesktop()
    d.mutate { $0.elements = [el("e1", "AXGroup", "Notes", frame: ScreenRect(x: 10, y: 10, width: 200, height: 27), actions: ["AXPress"])] }
    d.backgroundUncertain = ["click"]
    let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .dclick, target: Target(ref: "e1"))]),
                                                           request: GoalRequest(app: "Fake", goal: "edit the folder name"))
    let clicks = d.performed.indices.filter { if case .click = d.performed[$0] { return true }; return false }
    #expect(clicks.count == 2, "\(r.compactText)")
    #expect(clicks.last.map { d.preferences[$0] } == .foreground)
}

@Test func aNameTypedOntoAContentAreaIsRefusedButKeypadInputIsNot() async {
    func desktop() -> FakeDesktop {
        let d = FakeDesktop()
        var contentArea = el("e1", "AXGroup", nil, frame: ScreenRect(x: 0, y: 0, width: 700, height: 500), actions: [])
        contentArea.focused = true
        d.mutate { $0.elements = [contentArea] }
        return d
    }
    let d = desktop()
    let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .type, text: "Notes")]),
                                                           request: GoalRequest(app: "Fake", goal: #"create a folder named "Notes""#))
    #expect(!d.performed.contains(.type("Notes")), "\(r.compactText)")
    let keypad = desktop()
    _ = await TaskEngine(desktop: keypad, planner: nil).run(program: Program(steps: [Step(id: 1, action: .type, text: "48*12+7=")]),
                                                            request: GoalRequest(app: "Fake", goal: "work out 48 × 12 + 7"))
    #expect(keypad.performed.contains(.type("48*12+7=")))
}

@Test func aSearchFieldIsNotNamedByAWordInItsSentence() async {
    let d = FakeDesktop()
    d.mutate { $0.elements = [el("e1", "AXTextField", "<p>Enter search terms to filter by name</p>", value: "", frame: ScreenRect(x: 10, y: 10, width: 160, height: 22))] }
    let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .set, target: Target(role: "AXTextField", label: "Name|Folder name"), text: "Notes")]),
                                                           request: GoalRequest(app: "Fake", goal: #"create a folder named "Notes""#))
    #expect(d.state.elements[0].value == "", "\(r.compactText)")
    #expect(r.summary.contains("search or filter field"))
}

@Test func aNameTheGoalGivesIsNotTypedIntoAFocusedFilterField() async {
    let d = FakeDesktop()
    var filter = el("e1", "AXTextField", "<p>Enter search terms to filter by name</p>", value: "", frame: ScreenRect(x: 10, y: 10, width: 160, height: 22))
    filter.focused = true
    d.mutate { $0.elements = [filter] }
    _ = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .type, text: "Notes")]),
                                                       request: GoalRequest(app: "Fake", goal: #"create a folder named "Notes""#))
    #expect(!d.performed.contains(.type("Notes")))
    #expect(TaskEngine.isAddress("file:///tmp/order.html") && TaskEngine.isAddress("example.com/a") && !TaskEngine.isAddress("Notes"))
}

@Test func aSavePanelFormatFollowsTheNamesExtension() {
    var format = el("e2", "AXPopUpButton", nil, value: "PNG-Bild ( *.png )", frame: ScreenRect(x: 10, y: 60, width: 250, height: 26))
    format.windowRef = "w2"
    var whereButton = el("e3", "AXPopUpButton", "Where:", value: "k3", id: "where popup", frame: ScreenRect(x: 10, y: 20, width: 200, height: 26))
    whereButton.windowRef = "w2"
    let s = snap([whereButton, format])
    #expect(SystemDialogs.formatChange(for: "report.rtf", in: s, panel: "w2")?.pattern == "*.rtf")
    #expect(SystemDialogs.formatChange(for: "report.rtf", in: s, panel: "w2")?.shown == "png")
    #expect(SystemDialogs.formatChange(for: "rotated.png", in: s, panel: "w2") == nil)
    #expect(SystemDialogs.formatChange(for: "notes", in: s, panel: "w2") == nil)
    var appKit = format
    appKit.value = "Rich Text Document"
    #expect(SystemDialogs.formatChange(for: "a.txt", in: snap([appKit]), panel: "w2") == nil, "AppKit names list no patterns")
}

@Test func partialLabelsMatchWholeWordsAndOtherRolesNeedTheFullName() {
    #expect(Resolver.labelScore(pattern: "OK", names: ["Neues Dokument erstellen"]) == nil)
    #expect(Resolver.labelScore(pattern: "Item", names: ["Item 2"]) != nil)
    let s = snap([el("e1", "AXCheckBox", "Metadaten speichern", frame: ScreenRect(x: 10, y: 10, width: 150, height: 20)),
                  el("e2", "AXButton", "Bold (⌘B)", frame: ScreenRect(x: 10, y: 40, width: 60, height: 20)),
                  el("e3", "AXButton", "Neu", frame: ScreenRect(x: 10, y: 70, width: 30, height: 30))])
    #expect(Resolver.candidates(for: Target(role: "AXButton", label: "Sichern|Save"), in: s).isEmpty)
    #expect(Resolver.candidates(for: Target(role: "AXCheckBox", label: "Bold"), in: s).first?.element.ref == "e2")
}

@Test func aProcedureThatFailedIsNotOfferedOrRunAgainInTheRun() async throws {
    var skill = Skill(id: "size", app: "com.example.fake", appVersion: "1.0", language: TaskEngine.language, template: "Set the font size to {size} pt",
                      program: Program(params: ["size": "5"], steps: [Step(id: 1, action: .press, target: Target(role: "AXButton", label: "Gone"))],
                                       doneWhen: .valueEquals(Target(ref: "e1"), "{size}")),
                      fingerprints: [:], uses: 3, successes: 3, created: Date(), lastUsed: Date())
    skill.version = SkillMemory.currentVersion
    let dir = tempDir()
    SkillMemory(directory: dir).save(skill)
    let d = FakeDesktop()
    d.mutate { $0.elements = [el("e1", "AXIncrementor", "Size", value: "600", frame: ScreenRect(x: 10, y: 10, width: 100, height: 22))] }
    let call = try PlanDSL.parse("1 call \"Set the font size to 10 pt\"")
    let planner = FakePlanner([.success(call), .success(call)])
    _ = await TaskEngine(desktop: d, planner: planner, memory: SkillMemory(directory: dir))
        .run(GoalRequest(app: "Fake", goal: "Make the font 10 pt"))
    #expect(planner.requests.first?.procedures.contains("Set the font size to {size} pt") == true)
    #expect(planner.requests.count >= 2 && planner.requests[1].procedures.isEmpty, "\(planner.requests.map(\.procedures))")
}

@Test func aSpinBoxIsFocusedNotClickedBeforeTypingAndChecksAfterReturn() async {
    let d = FakeDesktop()
    let committed = LockedFlag()
    d.mutate { $0.elements = [el("e1", "AXIncrementor", "Größe", value: "600", frame: ScreenRect(x: 10, y: 10, width: 200, height: 30))] }
    d.react = { action, state in
        switch action {
        case .click: state.elements[0].value = "156.83"; return .valueChanged
        case .key(let k) where k.description == "return": committed.set(true); state.elements[0].value = "10"; return .valueChanged
        default: return nil
        }
    }
    let program = Program(steps: [Step(id: 1, action: .click, target: Target(ref: "e1")), Step(id: 2, action: .type, text: "10"),
                                  Step(id: 3, action: .key, text: "return")], doneWhen: .valueEquals(Target(ref: "e1"), "10"))
    let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "set the size to 10"))
    #expect(!d.performed.contains { if case .click = $0 { return true }; return false }, "\(r.compactText)")
    #expect(committed.get() && r.status == .succeeded, "\(r.compactText)")
}

@Test func aTypedSpinBoxNumberIsCommitted() async {
    let d = FakeDesktop()
    var width = el("e1", "AXIncrementor", "Breite:", value: "400", frame: ScreenRect(x: 10, y: 10, width: 100, height: 22))
    width.focused = true
    d.mutate { $0.elements = [width] }
    _ = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "300")]),
                                                       request: GoalRequest(app: "Fake", goal: "make the width 300"))
    let keys = d.performed.compactMap { if case .key(let k) = $0 { return k.description }; return nil }
    // In a document window Return commits the number and leaves the keyboard where it is; Tab would move on.
    #expect(keys.contains("return") && !keys.contains("tab"), "\(keys)")
}

@Test func aTypedSpinBoxNumberInADialogIsCommittedWithoutPressingItsDefaultButton() async {
    let d = FakeDesktop()
    var width = el("e1", "AXIncrementor", "Breite:", value: "400", frame: ScreenRect(x: 10, y: 10, width: 100, height: 22))
    width.focused = true
    d.mutate {
        $0.windows = [WindowInfo(ref: "w1", title: "Neues Dokument", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 0, y: 0, width: 300, height: 200), isFocused: true)]
        $0.elements = [width, el("e2", "AXButton", "Erstellen")]
    }
    _ = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "300")]),
                                                       request: GoalRequest(app: "Fake", goal: "make the width 300"))
    let keys = d.performed.compactMap { if case .key(let k) = $0 { return k.description }; return nil }
    #expect(keys.contains("tab") && !keys.contains("return"), "\(keys)")
}

@Test func aFocusedDialogThatCallsItselfMainStillBlocksTheDocument() {
    let windows = [WindowInfo(ref: "w1", title: "Datei öffnen", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 400, y: 200, width: 880, height: 448), isMain: true, isFocused: true),
                   WindowInfo(ref: "w2", title: "export.png", role: "AXWindow", subrole: "AXStandardWindow", frame: ScreenRect(x: 0, y: 33, width: 1728, height: 1021), isMain: false, isFocused: false)]
    let s = snap([el("e1", "AXButton", "Open", frame: ScreenRect(x: 1200, y: 600, width: 60, height: 24)),
                  el("e2", "AXButton", "Öffnen", frame: ScreenRect(x: 35, y: 67, width: 32, height: 32), window: "w2")], windows: windows)
    #expect(Resolver.blockingDialog(s) == "w1")
    #expect(Resolver.candidates(for: Target(role: "AXButton", label: "Open"), in: s).map(\.element.ref) == ["e1"])
}

@Test func aGuessedAnswerGivesWayToWhatTheAppShows() async {
    let d = FakeDesktop()
    d.mutate { $0.elements = [el("e1", "AXButton", "123 x 77 (56 KiB)", frame: ScreenRect(x: 1200, y: 1000, width: 120, height: 24))] }
    let program = Program(steps: [Step(id: 1, action: .wait, amount: 1)], doneWhen: .valueEquals(Target(ref: "e1"), "300 x 200"))
    let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "Tell me the image size in pixels."))
    #expect(r.status == .succeeded && r.verification == .answerShown, "\(r.compactText)")
    #expect(r.summary.contains("123 x 77"))
}

@Test func aPageFieldIsClickedNotFocusedByWriteSoTypingCannotLandInTheLastField() async {
    let d = FakeDesktop()
    var product = el("e2", "AXTextField", "Product", value: "Atlas", frame: ScreenRect(x: 100, y: 100, width: 150, height: 22))
    product.parentRef = "e1"
    product.focused = true
    var quantity = el("e3", "AXTextField", "Quantity", value: "", frame: ScreenRect(x: 100, y: 140, width: 150, height: 22))
    quantity.parentRef = "e1"
    d.mutate { $0.elements = [el("e1", "AXWebArea", "Order form", frame: ScreenRect(x: 0, y: 50, width: 800, height: 600)), product, quantity] }
    d.react = { action, state in
        switch action {
        case .click(let p, _, _, _):
            for i in state.elements.indices { state.elements[i].focused = state.elements[i].frame?.contains(p) == true && state.elements[i].role == "AXTextField" }
            return .focusedElementChanged
        case .type(let t):
            if let i = state.elements.firstIndex(where: \.focused) { state.elements[i].value = t }
            return .valueChanged
        default: return nil
        }
    }
    // The page refuses value writes on the quantity field, as WebKit did.
    d.failActions = []
    let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e3"), text: "3")]),
                                                           request: GoalRequest(app: "Fake", goal: "enter 3 as the quantity"))
    #expect(!d.performed.contains { if case .focus = $0 { return true }; return false }, "\(r.compactText)")
    #expect(d.state.elements[1].value == "Atlas" && d.state.elements[2].value == "3", "\(d.state.elements.map { $0.value ?? "-" })")
}

@Test func anExpectedValueBuiltFromTheGoalStillFails() async {
    let d = FakeDesktop()
    d.mutate { $0.elements = [el("e1", "AXStaticText", nil, value: "Order received: 3 x 3", frame: ScreenRect(x: 10, y: 10, width: 200, height: 20))] }
    let program = Program(steps: [Step(id: 1, action: .wait, amount: 1)], doneWhen: .valueEquals(Target(ref: "e1"), "Order received: 3 x Atlas"))
    let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "Enter \"Atlas\" and 3, press Place order, and tell me the confirmation text."))
    #expect(r.status != .succeeded, "\(r.compactText)")
}

@Test func aFileItemIsFoundByItsNameNeverByItsPlace() {
    var cell = el("e2", "AXCell", nil, frame: ScreenRect(x: 200, y: 100, width: 300, height: 20))
    cell.windowRef = "w1"
    var photo = el("e3", "AXTextField", nil, value: "report.rtf", frame: ScreenRect(x: 210, y: 100, width: 200, height: 20))
    photo.parentRef = "e2"
    let recorded = snap([cell, photo])
    let fp = Resolver.fingerprint(of: photo, in: recorded)
    #expect(fp.item == "report.rtf")
    var other = photo
    other.value = "blank.rtf"
    #expect(Resolver.find(fp, in: snap([cell, other])) == nil, "another file in the same place is not the recorded one")
    var old = fp
    old.item = nil
    #expect(Resolver.find(old, in: recorded) == nil, "a list item recorded without its name is no identity")
    #expect(TaskEngine.parameterNaming(fp, params: ["file": "/tmp/input/report.rtf"], template: "open {file}") == "file:name")
}

@Test func aFileTheGoalOpensMustShowInAWindow() {
    let goal = "In Editor, open /tmp/input/report.rtf, edit the title, and save it as /tmp/output/edited.rtf."
    let contract = GoalContract.derive(goal: goal, criterion: nil)
    #expect(contract.inputs == ["/tmp/input/report.rtf"] && contract.outputs == ["/tmp/output/edited.rtf"])
    #expect(TaskEngine.unopenedInput(contract, titles: ["other.rtf (640 KiB)", "edited.rtf"]) == "/tmp/input/report.rtf")
    #expect(TaskEngine.unopenedInput(contract, titles: ["report.rtf (400,0 KiB) *"]) == nil)
    #expect(TaskEngine.unopenedInput(contract, titles: ["report.rtf (640,0 KiB) *"], initial: ["report.rtf (640,0 KiB) *"]) != nil,
            "a document open with unsaved changes before the run is not the file")
    #expect(TaskEngine.unopenedInput(contract, titles: ["report.rtf (400,0 KiB) "], initial: ["report.rtf (400,0 KiB) "]) == nil)
    let savedDocument = GoalContract.derive(goal: "In TextEdit, open /tmp/document/letter.rtf, make it bold, and save the file.", criterion: nil)
    #expect(savedDocument.outputs == ["/tmp/document/letter.rtf"])
    #expect(TaskEngine.completion(.fileExists("letter.rtf"), contract: savedDocument) == .fileExists("/tmp/document/letter.rtf"))
}

extension ColourWellTests {
    @Test func theColorsPanelIsReadWhenTheAppReportsAChangeNotInALoop() async {
        let d = Self.editor()
        let program = Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e2"), text: "#FF0000")])
        _ = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "make the text red (#FF0000)"))
        #expect(d.state.elements.first { $0.ref == "e2" }?.value == "rgb 1.0 0.0 0.0 1.0")
        // Six waits on the panel, each a read at once and one after the app's notification.
        #expect(d.snapshotCount <= 30, "\(d.snapshotCount) snapshots")
    }
}
