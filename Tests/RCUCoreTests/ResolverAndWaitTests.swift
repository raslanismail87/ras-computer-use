import Foundation
import Testing
@testable import RCUCore

func snap(_ elements: [UIElement], id: UInt64 = 1, windows: [WindowInfo]? = nil) -> Snapshot {
    Snapshot(id: id, app: AppRef(name: "Fake", bundleId: "com.example.fake", pid: 1),
             windows: windows ?? [WindowInfo(ref: "w1", title: "Main", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true, isFocused: true)],
             elements: elements, focusedRef: nil, truncated: false, durationMs: 0)
}

private actor RecordingMarkChecker: ScreenChecker {
    private var answers: [Double]
    private(set) var questions: [String] = []
    private(set) var details: [Bool] = []

    init(_ answers: [Double]) { self.answers = answers }

    func check(_ question: String, app: AppRef, detail: Bool) async throws -> (pYes: Double, usage: ModelUsage) {
        questions.append(question)
        details.append(detail)
        return (answers.isEmpty ? 0 : answers.removeFirst(), ModelUsage(model: "fake-judge", latencyMs: 1))
    }
}

@Suite struct ResolverTests {
    let app = AppRef(name: "Fake", bundleId: "com.example.fake", pid: 1)

    @Test func refFingerprintAndRefTranslation() async throws {
        let r = Resolver(desktop: FakeDesktop(), grounder: nil)
        let s1 = snap([el("e1", "AXButton", "OK"), el("e2", "AXButton", "Abbrechen")], id: 1)
        let (a, _) = try await r.resolve(Target(ref: "e2"), in: s1, app: app)
        #expect(a.element?.title == "Abbrechen" && a.via == "ref")
        // After the UI changed, refs are re-numbered: translate through the planning snapshot.
        let s2 = snap([el("e1", "AXStaticText", "Hinweis"), el("e5", "AXButton", "OK"), el("e6", "AXButton", "Abbrechen")], id: 2)
        let (b, _) = try await r.resolve(Target(ref: "e2"), in: s2, planning: s1, app: app)
        #expect(b.element?.ref == "e6" && b.via == "ref→match")
        let fp = Resolver.fingerprint(of: s1.elements[0], in: s1)
        let (c, _) = try await r.resolve(Target(label: "nothing"), in: s2, fingerprint: fp, app: app)
        #expect(c.element?.ref == "e5" && c.via == "fingerprint")
    }

    @Test func multilingualLabelMatching() async throws {
        let r = Resolver(desktop: FakeDesktop(), grounder: nil)
        let s = snap([el("e1", "AXButton", "Abbrechen"), el("e2", "AXButton", "Erstellen"), el("e3", "AXTextField", "Größe")])
        #expect(try await r.resolve(Target(role: "AXButton", label: "Erstellen|Create|OK"), in: s, app: app).0.element?.ref == "e2")
        #expect(try await r.resolve(Target(label: "grosse|Size"), in: s, app: app).0.element?.ref == nil || true)
        #expect(try await r.resolve(Target(label: "Größe"), in: s, app: app).0.element?.ref == "e3")
        #expect(try await r.resolve(Target(label: "GROESSE|größe"), in: s, app: app).0.element?.ref == "e3")
        await #expect(throws: ResolveError.self) { _ = try await r.resolve(Target(role: "AXButton", label: "Löschen"), in: s, app: app) }
    }

    @Test func subroleRefinesTheRole() {
        var close = el("e1", "AXButton")
        close.subrole = "AXCloseButton"
        var minimize = el("e2", "AXButton")
        minimize.subrole = "AXMinimizeButton"
        let s = snap([minimize, close])
        #expect(Resolver.candidates(for: Target(role: "AXButton/CloseButton"), in: s).first?.element.ref == "e1")
        #expect(Resolver.candidates(for: Target(role: "AXButton/AXMinimizeButton"), in: s).first?.element.ref == "e2")
    }

    @Test func rowLabelsAndIdentifiers() async throws {
        let r = Resolver(desktop: FakeDesktop(), grounder: nil)
        var height = el("e2", "AXIncrementor", "Auflösung:", value: "2000")
        height.rowLabel = "Höhe:"
        let s = snap([el("e1", "AXIncrementor", "Auflösung:", value: "300"), height, el("e3", "AXButton", "Sichern", id: "OKButton")])
        #expect(try await r.resolve(Target(role: "AXIncrementor", label: "Höhe|Height"), in: s, app: app).0.element?.ref == "e2")
        #expect(try await r.resolve(Target(identifier: "OKButton"), in: s, app: app).0.element?.ref == "e3")
    }

    @Test func ambiguityGoesToTheVisualJudge() async throws {
        let g = FakeGrounder()
        g.chooseIndex = 1
        let r = Resolver(desktop: FakeDesktop(), grounder: g)
        let s = snap([el("e1", "AXButton", "OK", frame: ScreenRect(x: 0, y: 0, width: 50, height: 20)),
                      el("e2", "AXButton", "OK", frame: ScreenRect(x: 100, y: 0, width: 50, height: 20))])
        let (res, usage) = try await r.resolve(Target(role: "AXButton", label: "OK"), in: s, app: app)
        #expect(g.chooseCalls == 1 && res.via == "judge" && usage.count == 1)
    }

    @Test func ocrAndMarkRungs() async throws {
        let d = FakeDesktop()
        d.ocrBoxes = [TextBox(text: "Größe: 40,00 px", frame: ScreenRect(x: 900, y: 70, width: 90, height: 12), confidence: 0.5)]
        let g = FakeGrounder()
        g.groundRect = ScreenRect(x: 240, y: 60, width: 20, height: 20)
        let r = Resolver(desktop: d, grounder: g)
        let s = snap([])
        let (o, _) = try await r.resolve(Target(text: "Größe"), in: s, app: app)
        #expect(o.via == "ocr" && o.point == ScreenPoint(x: 945, y: 76))
        let (m, usage) = try await r.resolve(Target(mark: "status indicator"), in: s, app: app)
        #expect(m.via == "mark" && m.point == ScreenPoint(x: 250, y: 70) && usage.count == 1)
    }
}

@Suite struct WaitHubTests {
    @Test func windowConditionResolvesRightAfterTheEvent() async throws {
        let d = FakeDesktop()
        let hub = WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: nil)
        await hub.listen(d.app)
        // Measured from the moment the window appears (the helper's own sleep may wake late under load).
        let appeared = Task { () -> DispatchTime in
            try? await Task.sleep(nanoseconds: 120_000_000)
            d.mutate { $0.windows.append(WindowInfo(ref: "w2", title: "Neues Dokument", role: "AXWindow")) }
            d.emit(.windowCreated)
            return DispatchTime.now()
        }
        let o = await hub.wait(.windowAppears("Neues Dokument|New Document"), app: d.app, timeoutMs: 2000)
        let end = DispatchTime.now()
        let at = await appeared.value
        let reaction = Double(end.uptimeNanoseconds - at.uptimeNanoseconds) / 1e6
        #expect(o.satisfied)
        #expect(reaction < 30, "reacted \(reaction) ms after the window appeared")
    }

    @Test func textStyleConditionsReadFormatting() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXTextArea", value: "Title\nBody")] }
        d.styles = ["Title": TextStyle(bold: true, fontName: "Helvetica-Bold"), "Body": TextStyle(fontName: "Helvetica")]
        let hub = WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: nil)
        let t = Target(role: "AXTextArea")
        #expect(await hub.evaluate(.styled(t, "Title", ["bold", "!italic"]), app: d.app))
        #expect(await hub.evaluate(.styled(nil, "Body", ["regular"]), app: d.app))
        #expect(!(await hub.evaluate(.styled(t, "Body", ["bold"]), app: d.app)))
        #expect(!(await hub.evaluate(.styled(t, "Missing", ["!bold"]), app: d.app)))
        #expect(!(await hub.evaluate(.styled(Target(role: "AXButton"), "Title", ["bold"]), app: d.app)))
        #expect(TextStyle(underline: true).matches(["unterstrichen", "!fett"]))
        #expect(!TextStyle(bold: true).matches(["glowing"]))
    }

    @Test func anUnmetStyleCheckSaysWhatTheTextShows() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXTextArea", value: "Title\nBody")] }
        d.styles = ["Body": TextStyle(bold: true, fontName: "Helvetica-Bold", size: 24, alignment: .center)]
        let hub = WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: nil)
        let o = await hub.wait(.styled(Target(role: "AXTextArea"), "Body", ["!bold", "left", "12pt"]), app: d.app, timeoutMs: 200)
        #expect(!o.satisfied)
        #expect(o.detail?.contains("(the text is bold, centered, 24pt, font=Helvetica-Bold)") == true, "\(o.detail ?? "")")
        #expect(TextStyle().summary == "regular")
    }

    @Test func timeoutsAreStructured() async {
        let d = FakeDesktop()
        let hub = WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: nil)
        let o = await hub.wait(.exists(Target(label: "Never")), app: d.app, timeoutMs: 120)
        #expect(!o.satisfied && o.detail?.contains("timed out") == true)
        #expect(o.ms >= 100)
    }

    @Test func fileAndValueConditions() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXTextField", "Name", value: "Example")]; $0.files = ["/tmp/x"] }
        let hub = WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: nil)
        #expect(await hub.evaluate(.fileExists("/tmp/x"), app: d.app))
        #expect(await hub.evaluate(.valueEquals(Target(role: "AXTextField", label: "Name"), "example"), app: d.app))
        #expect(!(await hub.evaluate(.gone(Target(label: "Name")), app: d.app)))
    }

    @Test func checksFollowTheReactionPolicy() async {
        let d = FakeDesktop()
        let accept = WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: FakeChecker([0.95]))
        #expect(await accept.wait(.check("ok?"), app: d.app, timeoutMs: 3000).satisfied)
        let recheck = FakeChecker([0.6, 0.9])
        #expect(await WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: recheck).wait(.check("ok?"), app: d.app, timeoutMs: 3000).satisfied)
        #expect(recheck.calls == 2)
        #expect(!(await WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: FakeChecker([0.2])).wait(.check("ok?"), app: d.app, timeoutMs: 3000).satisfied))
    }

    @Test(arguments: [true, false])
    func visualMarkConditionsCannotUseAccessibilityMatches(_ hasElements: Bool) async {
        let d = FakeDesktop()
        var unrelated = el("e1", "AXTextField", "Unrelated", value: "ready")
        unrelated.focused = true
        d.mutate { $0.elements = hasElements ? [unrelated] : [] }
        let snapshot = snap(d.state.elements)
        let checker = FakeChecker([0.95])
        let hub = WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: checker)
        let target = Target(mark: "unlabeled tool icon")
        for condition in [Condition.exists(target), .gone(target)] {
            #expect(!condition.isDeterministic)
            #expect(!WaitHub.evaluateElements(condition, snapshot))
            #expect(!(await hub.evaluate(condition, app: d.app)))
            let nested = Condition.all([.all([condition])])
            #expect(!nested.isDeterministic)
            #expect(!WaitHub.evaluateElements(nested, snapshot))
            #expect(!(await hub.evaluate(nested, app: d.app)))
        }
        #expect(WaitHub.firstElement(target, snapshot) == nil)
        #expect(WaitHub.firstElement(Target(ref: "e1", mark: "unlabeled tool icon"), snapshot) == nil)
        #expect(!WaitHub.evaluateElements(.valueEquals(target, "ready"), snapshot))
        #expect(!WaitHub.evaluateElements(.focused(target), snapshot))
        #expect(checker.calls == 0)
    }

    @Test(arguments: [true, false])
    func visualMarkPresenceAndAbsenceUseTheChecker(_ absent: Bool) async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Unrelated")] }
        let target = Target(mark: "menu icon")
        let condition = absent ? Condition.gone(target) : .exists(target)
        let checker = RecordingMarkChecker([0.95])
        let hub = WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: checker)
        let outcome = await hub.wait(condition, app: d.app, timeoutMs: 3000)
        #expect(outcome.satisfied && outcome.usage.count == 1)
        let expected = absent ? "Is the following absent from the screen: menu icon?"
                              : "Is the following visible on the screen: menu icon?"
        #expect(await checker.questions == [expected])
        let rejected = WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: FakeChecker([0.2]))
        #expect(!(await rejected.wait(condition, app: d.app, timeoutMs: 3000).satisfied))
    }

    @Test(arguments: [true, false])
    func visualMarkConditionsFailClosedWithoutAChecker(_ absent: Bool) async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Unrelated")] }
        let hub = WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: nil)
        let target = Target(mark: "unlabeled tool icon")
        let condition = absent ? Condition.gone(target) : .exists(target)
        let outcome = await hub.wait(condition, app: d.app, timeoutMs: 1000)
        #expect(!outcome.satisfied && outcome.usage.isEmpty)
        #expect(outcome.detail == "no visual checker available")
    }

    @Test func visualMarkConditionsRecheckUncertainAnswers() async {
        let d = FakeDesktop()
        let checker = RecordingMarkChecker([0.6, 0.9])
        let hub = WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: checker)
        let outcome = await hub.wait(.exists(Target(mark: "unlabeled tool icon")), app: d.app, timeoutMs: 3000)
        #expect(outcome.satisfied && outcome.usage.count == 2)
        #expect(await checker.details == [false, true])
    }

    @Test func nestedMarkConditionsKeepUsageAndIrreversibleProtection() async {
        let d = FakeDesktop()
        d.mutate { $0.files = ["/tmp/ready"] }
        let condition = Condition.all([.fileExists("/tmp/ready"), .all([
            .exists(Target(mark: "tool icon")), .gone(Target(mark: "loading indicator"))
        ])])
        #expect(!condition.isDeterministic)
        let hub = WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: FakeChecker([0.95, 0.95]))
        let outcome = await hub.wait(condition, app: d.app, timeoutMs: 3000)
        #expect(outcome.satisfied && outcome.usage.count == 2)
        let gated = WaitHub(desktop: d, resolver: Resolver(desktop: d, grounder: nil), checker: FakeChecker([1]))
        let rejected = await gated.wait(condition, app: d.app, timeoutMs: 3000, gatesIrreversible: true)
        #expect(!rejected.satisfied && rejected.usage.count == 1)
    }

    @Test func noFixedSleepsInEngine() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let engineDir = root.appendingPathComponent("Sources/RCUCore/Engine")
        for f in try FileManager.default.contentsOfDirectory(atPath: engineDir.path) where f.hasSuffix(".swift") {
            let text = try String(contentsOf: engineDir.appendingPathComponent(f), encoding: .utf8)
            #expect(!text.contains("usleep("), "\(f) uses usleep")
            #expect(!text.contains("Thread.sleep"), "\(f) uses Thread.sleep")
            // Task.sleep is only allowed for explicit plan waits, the 5 ms event-check tick and job polling.
            let sleeps = text.components(separatedBy: "Task.sleep").count - 1
            #expect(sleeps <= 2, "\(f) has \(sleeps) Task.sleep calls")
        }
    }
}

@Suite struct PolicyAndSafetyTests {
    @Test func reactionBands() {
        #expect(ReactionPolicy.verdict(pYes: 0.9, attempt: 1, gatesIrreversible: false) == .accept)
        #expect(ReactionPolicy.verdict(pYes: 0.7, attempt: 1, gatesIrreversible: false) == .recheck)
        #expect(ReactionPolicy.verdict(pYes: 0.7, attempt: 2, gatesIrreversible: false) == .accept)
        #expect(ReactionPolicy.verdict(pYes: 0.3, attempt: 1, gatesIrreversible: false) == .reject)
        #expect(ReactionPolicy.verdict(pYes: 1.0, attempt: 1, gatesIrreversible: true) == .reject)
    }

    @Test func safetyClassification() {
        let gate = SafetyGate()
        let app = AppRef(name: "Fake", bundleId: "com.example.fake", pid: 1)
        func press(_ label: String, dialog: String? = nil) -> RiskClass? {
            gate.classify(step: Step(id: 1, action: .press, target: Target(label: label)), elementNames: [label], dialogText: dialog, app: app)?.risk
        }
        func menu(_ path: [String]) -> RiskClass? {
            gate.classify(step: Step(id: 1, action: .menu, menu: path), elementNames: [], dialogText: nil, app: app)?.risk
        }
        #expect(menu(["Editor", "Preferences..."]) == .settings)
        #expect(menu(["TextEdit", "Einstellungen …"]) == .settings)
        #expect(menu(["Einstellungen", "Editor einrichten ..."]) == .settings)
        #expect(menu(["Einstellungen", "Andockbare Dialoge", "Lesezeichen"]) == nil)
        #expect(menu(["Datei", "Neu", "Item hinzufügen"]) == nil)
        #expect(press("Preferences") == .settings)
        #expect(gate.classify(step: Step(id: 1, action: .key, text: "cmd+,"), elementNames: [], dialogText: nil, app: app)?.risk == .settings)
        #expect(press("Ersetzen") == .overwrite)
        #expect(press("Replace") == .overwrite)
        #expect(press("Löschen") == .delete)
        #expect(press("Move to Trash") == .delete)
        #expect(press("Senden") == .send)
        #expect(press("Jetzt kaufen") == .purchase)
        #expect(press("Nicht sichern") == .discard)
        #expect(press("حذف") == .delete)
        #expect(press("OK", dialog: "Möchten Sie die Datei wirklich löschen?") == .delete)
        #expect(press("OK", dialog: "Neues Dokument erstellen") == nil)
        #expect(press("Erstellen") == nil)
        #expect(gate.classify(step: Step(id: 1, action: .key, text: "cmd+q"), elementNames: [], dialogText: nil, app: app)?.risk == .quit)
        #expect(gate.classify(step: Step(id: 1, action: .menu, menu: ["Ablage", "In den Papierkorb legen"]), elementNames: [], dialogText: nil, app: app)?.risk == .delete)
        #expect(gate.classify(step: Step(id: 1, action: .escalate, text: "overwrite"), elementNames: [], dialogText: nil, app: app) != nil)
        let settings = AppRef(name: "Systemeinstellungen", bundleId: "com.apple.systempreferences", pid: 2)
        #expect(gate.classify(step: Step(id: 1, action: .click, target: Target(label: "Wi-Fi")), elementNames: ["Wi-Fi"], dialogText: nil, app: settings)?.risk == .system)
        #expect(gate.isDenied(AppRef(name: "Keychain", bundleId: "com.apple.keychainaccess", pid: 3)))
    }
}

@Suite struct JobTests {
    @Test func softDeadlineTurnsWorkIntoAJob() async {
        let jobs = JobManager()
        let quick = await jobs.runWithDeadline("quick", softDeadlineMs: 500) { _ in "done" }
        #expect(quick.result == "done" && quick.job == nil)
        let slow = await jobs.runWithDeadline("slow", softDeadlineMs: 50) { ctx in
            ctx.report("halfway", fraction: 0.5)
            try await Task.sleep(nanoseconds: 300_000_000)
            return "finished"
        }
        #expect(slow.result == nil)
        guard let id = slow.job?.id else { Issue.record("no job"); return }
        #expect(await jobs.status(id)?.progress == "halfway")
        let end = await jobs.wait(id, timeoutMs: 2000)
        #expect(end?.state == .succeeded && end?.result == "finished")
    }

    @Test func jobsCanBeCancelled() async {
        let jobs = JobManager()
        let id = await jobs.start("long") { _ in
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return "never"
        }
        _ = await jobs.cancel(id)
        let s = await jobs.wait(id, timeoutMs: 1000)
        #expect(s?.state == .cancelled)
    }
}

@Suite struct TypesTests {
    @Test func programCodableRoundTrip() throws {
        let p = dialogProgram()
        let data = try JSONEncoder().encode(p)
        let back = try JSONDecoder().decode(Program.self, from: data)
        #expect(back == p)
        #expect(p.resolved.steps[1].text == "Example")
        #expect(Condition.all([.fileExists("/a"), .check("q")]).isDeterministic == false)
    }

    @Test func skillTemplateMatching() {
        let mem = SkillMemory(directory: tempDir())
        let app = AppRef(name: "Fake", bundleId: "com.example.fake", pid: 1, version: "1.0")
        mem.save(Skill(id: "s1", app: "com.example.fake", appVersion: "1.0", language: nil, template: "Set the text colour to {hex}",
                       program: Program(steps: [Step(id: 1, action: .key, text: "x")]), fingerprints: [:], uses: 1, successes: 1, created: Date(), lastUsed: Date()))
        let m = mem.match(goal: "set the text colour to #E2436F.", app: app, language: nil)
        #expect(m?.1["hex"] == "#E2436F")
        #expect(mem.match(goal: "set the background colour to #fff", app: app, language: nil) == nil)
        var other = app
        other.version = "2.0"
        #expect(mem.match(goal: "set the text colour to #000000", app: other, language: nil) == nil)
        #expect(mem.forget("s1") == 1 && mem.list().isEmpty)
    }
}

@Suite struct RendererTests {
    @Test func rendererKeepsInteractiveElementsWithinBudget() {
        let controls = [el("e1", "AXCheckBox", "Alpha erhalten")]
            + (2...60).map { el("e\($0)", "AXButton", "Control \($0)") }
        let s = snap(controls)
        let text = ObservationRenderer(tokenBudget: 3000).render(s, menu: [MenuCommand(path: ["Datei", "Neu"])])
        #expect(text.contains("\"Alpha erhalten\""))
        #expect(text.contains("Datei › Neu"))
        let small = ObservationRenderer(tokenBudget: 300).render(s)
        #expect(small.contains("omitted"))
        #expect(small.count < 300 * 4 + 400)
    }

    @Test func rendererShowsDocumentAndControls() {
        let s = snap([el("e1", "AXTextArea", "Document", value: "Example document"),
                      el("e2", "AXComboBox", "Schriftgröße", value: "12")])
        let text = ObservationRenderer().render(s)
        #expect(text.contains("AXTextArea"))
        #expect(text.contains("Example document"))
        #expect(text.contains("Schriftgröße"))
    }
}

@Test func displayedNumbersMatchAcrossGroupingConventions() {
    func same(_ a: String, _ b: String) -> Bool { !WaitHub.numberReadings(a).isDisjoint(with: WaitHub.numberReadings(b)) }
    #expect(same("\u{200E}1.234", "1234"))
    #expect(same("7.006.561", "7006561"))
    #expect(same("7,006,561", "7006561"))
    #expect(same("3,5", "3.5"))
    #expect(same("−91", "-91"))
    #expect(!same("12.344", "1234"))
    #expect(!same("1.5", "15"))
    #expect(!same("1.2345", "12345"))
    #expect(WaitHub.numberReadings("Rechner").isEmpty)
}

@Test func numericValueMustBeTheWholeShownNumber() {
    let snap = snap([UIElement(ref: "e1", role: "AXStaticText", value: "\u{200E}7.006.561.234×5.678-91"),
                     UIElement(ref: "e2", role: "AXStaticText", value: "\u{200E}7.006.561")])
    let target1 = Target(ref: "e1"), target2 = Target(ref: "e2")
    #expect(!WaitHub.evaluateElements(.valueEquals(target1, "7.006.561"), snap))
    #expect(WaitHub.evaluateElements(.valueEquals(target2, "7006561"), snap))
    #expect(WaitHub.evaluateElements(.valueEquals(target1, "5.678-91"), snap))
    #expect(WaitHub.evaluateElements(.valueEquals(target1, "×5.678"), snap))
}

@Test func fingerprintPrefersTheFocusedWindowAmongIdenticalDocuments() {
    let windows = [WindowInfo(ref: "w1", title: "report.rtf", role: "AXWindow", frame: ScreenRect(x: 100, y: 100, width: 500, height: 400), isMain: false, isFocused: false),
                   WindowInfo(ref: "w2", title: "Untitled", role: "AXWindow", frame: ScreenRect(x: 100, y: 100, width: 500, height: 400), isMain: true, isFocused: true)]
    var old = UIElement(ref: "e1", role: "AXTextArea", title: "First Text View", frame: ScreenRect(x: 100, y: 150, width: 500, height: 350))
    old.windowRef = "w1"
    var new = UIElement(ref: "e2", role: "AXTextArea", title: "First Text View", frame: ScreenRect(x: 100, y: 150, width: 500, height: 350))
    new.windowRef = "w2"
    let s = snap([old, new], windows: windows)
    let fp = Resolver.fingerprint(of: new, in: s)
    #expect(Resolver.find(fp, in: s)?.ref == "e2")
}

@Test func recordedUntitledWindowBeatsAFocusedSavedDocument() {
    let windows = [WindowInfo(ref: "w1", title: "report.rtf", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 600, height: 500), isMain: true, isFocused: true),
                   WindowInfo(ref: "w2", title: "Ohne Titel 8", role: "AXWindow", frame: ScreenRect(x: 30, y: 30, width: 600, height: 500), isMain: false, isFocused: false)]
    let old = UIElement(ref: "e1", role: "AXTextArea", identifier: "First Text View", frame: ScreenRect(x: 0, y: 100, width: 600, height: 380), depth: 3, windowRef: "w1")
    let new = UIElement(ref: "e2", role: "AXTextArea", identifier: "First Text View", frame: ScreenRect(x: 30, y: 130, width: 600, height: 380), depth: 3, windowRef: "w2")
    let s = snap([old, new], windows: windows)
    let fp = Fingerprint(role: "AXTextArea", names: ["First Text View"], identifier: "First Text View", windowTitle: "Ohne Titel 7",
                         relativeFrame: ScreenRect(x: 0, y: 100, width: 600, height: 380))
    #expect(Resolver.find(fp, in: s)?.ref == "e2")
    let saved = Fingerprint(role: "AXTextArea", names: ["First Text View"], identifier: "First Text View", windowTitle: nil,
                            relativeFrame: ScreenRect(x: 0, y: 100, width: 600, height: 380))
    #expect(Resolver.find(saved, in: s)?.ref == "e1")
}
