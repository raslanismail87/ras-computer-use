import Testing
@testable import RCUModels
@testable import RCUCore

@Test func parsesFullProgram() throws {
    let text = """
    template: Resize the window to {width} x {height} pixels
    param width = 1060
    param height = 1484
    1 press e1 -> window "Neues Dokument|New Document"
    2 focus @AXIncrementor"Breite|Width"
    3 key cmd+a
    4 type "{width}"
    5 menu "Datei › Neu …" -> exists @AXButton"Erstellen|Create"#OKButton
    6 drag (10,20) (30,40)
    7 scroll e9 -5
    8 press @AXButton"OK|Create" -> gone window "Neues Dokument|New Document" within 2500ms
    on window "Ersetzen|Replace" : escalate "would overwrite"
    done: window "Editor" and check "Is the document visible?"
    """
    let p = try PlanDSL.parse(text)
    #expect(p.params == ["width": "1060", "height": "1484"])
    #expect(p.steps.count == 8)
    #expect(p.steps[0].target?.ref == "e1")
    #expect(p.steps[0].expect == .windowAppears("Neues Dokument|New Document"))
    #expect(p.steps[1].target == Target(role: "AXIncrementor", label: "Breite|Width"))
    #expect(p.steps[2].text == "cmd+a")
    #expect(p.steps[4].menu == ["Datei", "Neu …"])
    #expect(p.steps[4].expect == .exists(Target(role: "AXButton", label: "Erstellen|Create", identifier: "OKButton")))
    #expect(p.steps[5].target?.point == ScreenPoint(x: 10, y: 20) && p.steps[5].to?.point == ScreenPoint(x: 30, y: 40))
    #expect(p.steps[6].amount == -5)
    #expect(p.steps[7].timeoutMs == 2500)
    #expect(p.handlers.count == 1 && p.handlers[0].steps[0].action == .escalate)
    #expect(p.doneWhen == .all([.windowAppears("Editor"), .check("Is the document visible?")]))
    #expect(p.resolved.steps[3].text == "1060")
}

@Test func repairsMissingQuoteAfterRole() throws {
    let p = try PlanDSL.parse("1 type @AXPopUpButtonFormat|Format|Dateityp\" \"RTF\"\n")
    #expect(p.steps[0].target?.role == "AXPopUpButton")
    #expect(p.steps[0].target?.label == "Format|Format|Dateityp")
    #expect(p.steps[0].text == "RTF")
}

@Test func roleWithSubroleAsRendered() throws {
    let p = try PlanDSL.parse("1 press @AXCheckBox/Segment\"Fett|Bold\" -> changed @AXButton/CloseButton\n")
    #expect(p.steps[0].target?.role == "AXCheckBox/Segment")
    #expect(p.steps[0].target?.label == "Fett|Bold")
    if case .regionChanged(let t) = p.steps[0].expect { #expect(t?.role == "AXButton/CloseButton") } else { Issue.record("expect") }
}

@Test(arguments: ["mark", "@mark", "@MARK"])
func visualMarkTargetsParseAndRoundTrip(_ spelling: String) throws {
    let p = try PlanDSL.parse("""
    1 click \(spelling)"contentArea area" -> exists \(spelling)"menu icon in toolbar"
    2 drag \(spelling)"start handle" \(spelling)"end handle"
    done: gone \(spelling)"loading indicator"
    """)
    #expect(p.steps[0].target == Target(mark: "contentArea area"))
    #expect(p.steps[0].expect == .exists(Target(mark: "menu icon in toolbar")))
    #expect(p.steps[1].target == Target(mark: "start handle"))
    #expect(p.steps[1].to == Target(mark: "end handle"))
    #expect(p.doneWhen == .gone(Target(mark: "loading indicator")))
    #expect(!PlanDSL.serialize(p).contains("@mark"))
    #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
}

@Test func visualMarkRepairPreservesAccessibilityTargets() throws {
    let p = try PlanDSL.parse("""
    1 click @AXButton"mark"
    2 click @Markup"contentArea area"
    3 click @"mark"
    """)
    #expect(p.steps[0].target == Target(role: "AXButton", label: "mark"))
    #expect(p.steps[1].target == Target(role: "Markup", label: "contentArea area"))
    #expect(p.steps[2].target == Target(label: "mark"))
}

@Test func quotedEscapesRoundTrip() throws {
    let p = try PlanDSL.parse("1 type e9 \"A\\nB \\\"q\\\" C:\\\\x\"\n2 select e9 \"A\"\n")
    #expect(p.steps[0].text == "A\nB \"q\" C:\\x")
    #expect(p.steps[1].action == .select && p.steps[1].target?.ref == "e9")
    #expect(try PlanDSL.parse(PlanDSL.serialize(p)).steps == p.steps)
}

@Test func styleConditionsParseAndRoundTrip() throws {
    let p = try PlanDSL.parse("1 key cmd+s\ndone: file \"/tmp/a.rtf\" and style e9 \"Agenda\" bold, !italic and style \"Body\" regular")
    guard case .all(let cs) = p.doneWhen else { Issue.record("expected all"); return }
    #expect(cs[1] == .styled(Target(ref: "e9"), "Agenda", ["bold", "!italic"]))
    #expect(cs[2] == .styled(nil, "Body", ["regular"]))
    #expect(try PlanDSL.parse(PlanDSL.serialize(p)).doneWhen == p.doneWhen)
    #expect(throws: (any Error).self) { try PlanDSL.parse("1 press e1 -> style e9 \"x\"") }
}

@Test func gluedTextAndLineBreaksInsideQuotesAreRepaired() throws {
    let p = try PlanDSL.parse("1 type @AXTextArea\"{first}\n{second}\"\n2 select @AXTextArea\"{first}\"\n3 type \"unterminated\n4 key return")
    #expect(p.steps.count == 4)
    #expect(p.steps[0].target?.role == "AXTextArea" && p.steps[0].target?.label == nil && p.steps[0].text == "{first}\n{second}")
    #expect(p.steps[1].action == .select && p.steps[1].text == "{first}")
    #expect(p.steps[2].text == "unterminated" && p.steps[3].action == .key)
}

@Test func placeholderChecksAreDropped() throws {
    let p = try PlanDSL.parse("1 press e4 -> check \"yes\"\ndone: check \"done\"")
    #expect(p.steps[0].expect == nil)
    #expect(p.doneWhen == nil)
}

@Test func unknownActsAreRejected() {
    #expect(throws: PlanDSL.ParseError.self) { try PlanDSL.parse("1 frobnicate e1\n2 press e2") }
    #expect(throws: PlanDSL.ParseError.self) { try PlanDSL.parse("no steps here") }
    #expect(throws: PlanDSL.ParseError.self) { try PlanDSL.parse("1 key cmd+hyper+q") }
}

@Test func toleratesCodeFencesAndAliases() throws {
    let p = try PlanDSL.parse("```\n1 double_click e3\n2 press_key escape\n```")
    #expect(p.steps.map(\.action) == [.dclick, .key])
}

@Test func serializationRoundTrips() throws {
    let text = """
    template: Set colour to {hex}
    param hex = #E2436F
    1 click mark"status indicator" -> window "Farbe|Color"
    2 type @AXTextField"Farbname|Hex" "{hex}" -> value @AXTextField"Farbname|Hex" "{hex}"
    3 key return
    on window "Ersetzen" : escalate "overwrite"
    done: check "The indicator shows {hex}"
    """
    let p = try PlanDSL.parse(text)
    let again = try PlanDSL.parse(PlanDSL.serialize(p))
    #expect(again == p)
}

@Test(arguments: [
    "1 press e1\ndone: exits @AXButton\"OK\"",
    "1 press e1\ndone: style \"x\"",
    "1 press e1\non window \"Replace\" : flap e2",
    "1 press e1\non window \"Replace\"",
    "1 press e1\non none : escalate \"x\"",
    "1 press e1\n2 bogus e2",
    "1 press e1 -> sometimes @AXButton\"OK\"",
])
func malformedContractsRejectTheWholeCandidate(_ text: String) {
    #expect(throws: PlanDSL.ParseError.self) { try PlanDSL.parse(text) }
}

@Test func proseAroundTheProgramIsSkippedLosslessly() throws {
    let p = try PlanDSL.parse("Here is the plan:\n1 press e1 -> exists @AXButton\"OK\"\ndone: exists @AXButton\"OK\"")
    #expect(p.steps.count == 1 && p.doneWhen == .exists(Target(role: "AXButton", label: "OK")))
}

@Test func adversarialTextAndCoordinatesRoundTrip() throws {
    let tricky = #"say \"hi\" -> now ; then \\ back"# + " 🙂 Ünïcode ›"
    let program = Program(template: "write {t}", params: ["t": " spaced \"quoted\" "], steps: [
        Step(id: 1, action: .type, target: Target(role: "AXTextArea", label: "Body \"main\"", window: "Doc \"1\""), text: tricky,
             expect: .valueEquals(Target(role: "AXTextArea"), tricky)),
        Step(id: 2, action: .drag, target: Target(point: ScreenPoint(x: 10.5, y: 20)), to: Target(point: ScreenPoint(x: 300, y: 400.25))),
        Step(id: 3, action: .click, target: Target(point: ScreenPoint(x: 12, y: 34)), expect: .check("Is \"Plan\" -> shown?")),
        Step(id: 4, action: .scroll, target: Target(ref: "e3"), amount: -2.5),
        Step(id: 5, action: .wait, amount: 150),
    ], handlers: [Handler(when: .windowAppears("Replace \"x\""), steps: [Step(id: 1, action: .type, text: "a ; b"), Step(id: 2, action: .key, text: "return")])],
    doneWhen: .all([.styled(Target(role: "AXTextArea"), tricky, ["bold"]), .fileExists("/tmp/a \"b\".rtf")]))
    let text = PlanDSL.serialize(program)
    let back = try PlanDSL.parse(text)
    #expect(back == program, "\(text)")
}

@Test(arguments: ["(10,20)", "point(10,20)", "(10, 20)"])
func everyPointSpellingIsTheSamePoint(_ spelling: String) throws {
    let p = try PlanDSL.parse("1 click \(spelling)")
    #expect(p.steps[0].target?.point == ScreenPoint(x: 10, y: 20))
}

@Test func aProgramWithOnlyItsCompletionCheckParsesButNotOneWithNeither() throws {
    let check = try PlanDSL.parse(#"done: value e38 "Order received: 3 x Atlas""#)
    #expect(check.steps.isEmpty && check.doneWhen != nil)
    #expect((try? PlanDSL.parse("template: nothing")) == nil)
    let partial = try PlanDSL.parse("1 menu \"Ablage › Neu\"\nnext: fill in the dialog")
    #expect(partial.next == "fill in the dialog" && partial.doneWhen == nil)
    #expect(try PlanDSL.parse(PlanDSL.serialize(partial)) == partial)
}

@Test func aShortcutCopiedIntoAMenuPathIsDropped() throws {
    #expect(try PlanDSL.parse(#"1 menu "Datei › Neu ... (cmd+n)""#).steps[0].menu == ["Datei", "Neu ..."])
    #expect(try PlanDSL.parse(#"1 menu "Datei › Neu ... (cmd:n""#).steps[0].menu == ["Datei", "Neu ..."])
    #expect(try PlanDSL.parse(#"1 menu "Format › Rich Text (RTF)""#).steps[0].menu == ["Format", "Rich Text (RTF)"])
}

@Test func malformedProgramsSendNoInput() async throws {
    let text = "1 press e1\ndone: exits @AXButton\"OK\""
    #expect((try? PlanDSL.parse(text)) == nil)
}

/// Every example the planner is taught is parsed, assessed and checked exactly as runtime plans are.
@Test func everyShippedExampleSatisfiesTheRuntimeContracts() throws {
    let blocks = ModelPlanner.system.components(separatedBy: "\nExample").dropFirst()
    #expect(!blocks.isEmpty)
    for block in blocks {
        let lines = block.components(separatedBy: "\n")
        let goal = try #require(lines.first { $0.hasPrefix("GOAL: ") }).dropFirst(6)
        let start = try #require(lines.firstIndex { $0.hasPrefix("template:") })
        let obsStart = try #require(lines.firstIndex { $0.hasPrefix("OBSERVATION: ") })
        let observation = lines[obsStart..<start].joined(separator: "\n").replacingOccurrences(of: "OBSERVATION: ", with: "")
        let text = lines[start...].prefix { !$0.isEmpty }.joined(separator: "\n")
        let program = try PlanDSL.parse(text)
        let contract = GoalContract.derive(goal: String(goal), criterion: nil)
        let assessment = PlanScore.assess(program, goal: String(goal), observation: observation, contract: contract)
        #expect(assessment.admissible, "\(goal): \(assessment.reasons)")
        #expect(assessment.components["unseen-targets"] == nil, "\(goal) names controls its observation does not show")
        #expect((program.doneWhen == nil) != (program.next == nil), "\(goal) needs exactly one of done: and next:")
        if let done = program.doneWhen {
            #expect(TaskEngine.provesOutcome(TaskEngine.completion(done, contract: contract)!, contract: contract), "\(goal): \(done)")
        }
        #expect(try PlanDSL.parse(PlanDSL.serialize(program)) == program, "\(goal) does not round-trip")
    }
}

@Test func relativeTargetsAndColourChecksParse() throws {
    let p = try PlanDSL.parse("""
        1 drag e40@(0.35,0.35) e40@(0.6, 0.6)
        2 click @AXImage"ContentArea"@(0.5,0.5)
        3 click w1@(0.1,0.9)
        done: color w1@(0.5,0.5) "#3A7BD5" and value e3 "{=1234*5678-91}"
        """)
    #expect(p.steps[0].target == Target(ref: "e40", relative: ScreenPoint(x: 0.35, y: 0.35)))
    #expect(p.steps[0].to == Target(ref: "e40", relative: ScreenPoint(x: 0.6, y: 0.6)))
    #expect(p.steps[1].target == Target(role: "AXImage", label: "ContentArea", relative: ScreenPoint(x: 0.5, y: 0.5)))
    #expect(p.steps[2].target == Target(ref: "w1", relative: ScreenPoint(x: 0.1, y: 0.9)))
    #expect(p.resolved.doneWhen == .all([.colorIs(Target(ref: "w1", relative: ScreenPoint(x: 0.5, y: 0.5)), "#3A7BD5"),
                                         .valueEquals(Target(ref: "e3"), "7006561")]))
    #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
    #expect(throws: PlanDSL.ParseError.self) { try PlanDSL.parse("1 click e4@(1.5,0.2)") }
}

@Test func everyActAndExpectationWritesWhatItReads() throws {
    let canvas = Target(role: "AXLayoutArea", label: "Canvas \"A\"", window: "Doc 1", relative: ScreenPoint(x: 0.25, y: 0.75))
    let program = Program(template: "draw {shape} and fill {rows}", params: ["shape": "M0 0 L 10 10", "rows": "a\tb\n1\t2"], steps: [
        Step(id: 1, action: .draw, target: Target(ref: "w1"), text: "{shape}", expect: .regionChanged(Target(ref: "w1")),
             modifiers: [.shift, .option], options: ["box": "0 0 10 10", "fit": "stretch", "pressure": "0.5", "speed": "{=600*2}"]),
        Step(id: 2, action: .draw, target: Target(ref: "e7"), text: "10,10 20,20,0.5; 30,30"),
        Step(id: 3, action: .paste, target: Target(role: "AXTable"), text: "{rows}", expect: .contains(Target(role: "AXTable"), "b"), timeoutMs: 4000),
        Step(id: 4, action: .paste, text: "plain \"text\""),
        Step(id: 5, action: .keydown, text: "cmd+option"),
        Step(id: 6, action: .drag, target: canvas, to: Target(mark: "bin", relative: ScreenPoint(x: 0.5, y: 0.5)), modifiers: [.command]),
        Step(id: 7, action: .keyup, text: "cmd+option"),
        Step(id: 8, action: .click, target: Target(text: "Layer 1", relative: ScreenPoint(x: 1, y: 0)), modifiers: [.control, .function]),
        Step(id: 9, action: .dclick, target: Target(ref: "w2", relative: ScreenPoint(x: 0.5, y: 0.5)), modifiers: [.shift]),
        Step(id: 10, action: .rclick, target: Target(ref: "w2")),
        Step(id: 11, action: .scroll, target: Target(ref: "e3"), amount: -2.5, modifiers: [.option], amountX: 4),
        Step(id: 12, action: .scroll, amount: 3, amountX: 0),
        Step(id: 13, action: .key, text: "cmd+plus"),
        Step(id: 14, action: .type, text: "x\ty\n"),
        Step(id: 15, action: .menu, menu: ["View", "Zoom > 100%"]),
        Step(id: 16, action: .menu, menu: ["Zoom > 100%"]),
        Step(id: 17, action: .wait, amount: 2000, expect: .exists(Target(ref: "e2")), timeoutMs: 1500),
    ], doneWhen: .all([.contains(Target(ref: "e1"), "x \"y\""), .contains(canvas.container, "1"), .colorIs(canvas, "#102030"),
                       .colorIs(Target(ref: "w1"), "#FFFFFF")]))
    let text = PlanDSL.serialize(program)
    #expect(try PlanDSL.parse(text) == program, "\(text)")
    #expect(program.resolved.steps[0].text == "M0 0 L 10 10" && program.resolved.steps[0].options?["speed"] == "1200")
    #expect(program.resolved.steps[2].text == "a\tb\n1\t2")
}

@Test func newActsHaveTheirNaturalAliases() throws {
    let p = try PlanDSL.parse("1 stroke e1 \"M0 0 L1 1\"\n2 sketch e1 \"0,0 1,1\"\n3 hold shift\n4 release shift\n5 key_down a\n6 key_up a")
    #expect(p.steps.map(\.action) == [.draw, .draw, .keydown, .keyup, .keydown, .keyup])
}
