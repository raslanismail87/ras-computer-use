import Foundation
import Testing
@testable import RCUCore

func parseIssue(_ text: String) -> String? {
    do {
        _ = try PlanDSL.parse(text)
        return nil
    } catch {
        return "\(error)"
    }
}

/// The suites of the plan language, its stroke geometry and its targets. They run one test at a time: started all at
/// once, these synchronous cases crowd the scheduler that the engine's timing tests run on.
@Suite(.serialized) enum PlanLanguageSuite {
    @Suite struct PlanLanguageActsTests {
        @Test func drawTakesPathDataSettingsAndModifiers() throws {
            let p = try PlanDSL.parse("""
                1 draw e7 "M 10 80 C 40 10 65 10 95 80 S 150 150 180 80" box=0,0,200,160 pressure=taper speed=900 with shift
                2 stroke w1 "10,10 90,10; 10,90,0.3 90,90,1" fit=stretch -> changed w1
                3 sketch @AXImage"Canvas" "M0 0 L 100 100" box="0 0 24 24"
                4 draw e7 "M0 0 L5 5" with option+cmd speed=300
                """)
            #expect(p.steps.allSatisfy { $0.action == .draw })
            #expect(p.steps[0].target == Target(ref: "e7") && p.steps[0].text == "M 10 80 C 40 10 65 10 95 80 S 150 150 180 80")
            #expect(p.steps[0].options == ["box": "0,0,200,160", "pressure": "taper", "speed": "900"] && p.steps[0].modifiers == [.shift])
            #expect(p.steps[1].target == Target(ref: "w1") && p.steps[1].options == ["fit": "stretch"] && p.steps[1].expect == .regionChanged(Target(ref: "w1")))
            #expect(p.steps[2].target == Target(role: "AXImage", label: "Canvas") && p.steps[2].options == ["box": "0 0 24 24"] && p.steps[2].modifiers == nil)
            #expect(p.steps[3].modifiers == [.option, .command] && p.steps[3].options == ["speed": "300"])
            #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
            #expect(PlanDSL.serialize(p.steps[0]) == #"1 draw e7 "M 10 80 C 40 10 65 10 95 80 S 150 150 180 80" box=0,0,200,160 pressure=taper speed=900 with shift"#)
            #expect(PlanDSL.serialize(p.steps[2]).hasSuffix(#"box="0 0 24 24""#))
        }

        @Test(arguments: [
            ("1 draw e7", "path data"),
            ("1 draw \"M0 0 L5 5\"", "target"),
            ("1 draw e7 \"M0 0 L\"", "L needs a number"),
            ("1 draw e7 \"L 5 5\"", "starts with M"),
            ("1 draw e7 \"M0 0 L1 1\" colour=red", "colour"),
            ("1 draw e7 \"M0 0 L1 1\" speed=fast", "speed"),
            ("1 draw e7 \"M0 0 L1 1\" box=1,2,3", "box"),
            ("1 draw e7 \"M0 0 L1 1\" fit=cover", "fit"),
            ("1 draw e7 \"M0 0 L1 1\" pressure=2", "pressure"),
            ("1 draw e7 \"M0 0 L1 1\" speed=1 speed=2", "twice"),
            ("1 draw e7 \"M0 0 L1 1\" with hyper", "hyper"),
            ("1 draw e7 \"M0 0 L1 1\" with shift with cmd", "twice"),
            ("1 draw e7 \"M0 0 L1 1\" e9", "unexpected e9"),
            ("1 press e1\non window \"Tools\" : draw e7 \"M0 0 Q 1\"", "Q needs a number"),
        ])
        func aMalformedDrawStepRejectsThePlan(_ text: String, _ reason: String) {
            #expect(parseIssue(text)?.contains(reason) == true, "\(parseIssue(text) ?? "accepted")")
        }

        @Test func pathDataAndSettingsFromParamsAreReadOnceFilledIn() throws {
            #expect(parseIssue("param outline = M0 0 L 10\n1 draw e7 \"{outline}\"")?.contains("L needs a number") == true)
            #expect(parseIssue("param pace = quick\n1 draw e7 \"M0 0 L1 1\" speed={pace}")?.contains("speed") == true)
            let p = try PlanDSL.parse("param outline = M0 0 L 10 10\nparam pace = 900\n1 draw e7 \"{outline}\" speed={pace}")
            #expect(p.resolved.steps[0].text == "M0 0 L 10 10" && p.resolved.steps[0].options == ["speed": "900"])
            #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
            // A named input is filled in by the caller: the plan only refers to it.
            let input = try PlanDSL.parse("1 draw e7 \"{signature}\" box={frame}")
            #expect(input.steps[0].text == "{signature}" && input.steps[0].options == ["box": "{frame}"])
            var filled = input
            filled.params = ["signature": "10,10 20,30; 40,40", "frame": "0,0,50,50"]
            #expect(filled.resolved.steps[0].text == "10,10 20,30; 40,40" && filled.resolved.steps[0].options == ["box": "0,0,50,50"])
        }

        @Test func pasteAndHeldKeysParseAndRoundTrip() throws {
            let p = try PlanDSL.parse("""
                1 paste e12 "Name\\tAge\\nAda\\t36" -> contains e12 "Ada"
                2 paste "{rows}"
                3 keydown shift
                4 click e5
                5 keyup shift
                6 keydown space
                7 keyup space
                8 hold Option+⌘
                9 release option+cmd
                10 key_down a
                11 key_up a
                """)
            #expect(p.steps[0].action == .paste && p.steps[0].target == Target(ref: "e12") && p.steps[0].text == "Name\tAge\nAda\t36")
            #expect(p.steps[0].expect == .contains(Target(ref: "e12"), "Ada"))
            #expect(p.steps[1].action == .paste && p.steps[1].target == nil && p.steps[1].text == "{rows}")
            #expect(p.steps.map(\.action)[2...] == [.keydown, .click, .keyup, .keydown, .keyup, .keydown, .keyup, .keydown, .keyup])
            #expect(p.steps[2].text == "shift" && p.steps[5].text == "space" && p.steps[9].text == "a")
            #expect(p.steps[7].text == "cmd+option" && p.steps[8].text == "cmd+option", "held modifiers are stored in one order")
            #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
            #expect(parseIssue("1 paste e12") != nil && parseIssue("1 keydown") != nil && parseIssue("1 keydown hyper") != nil)
            #expect(parseIssue("1 key shift")?.contains("bad key combo") == true, "a modifier alone is held, not pressed")
        }

        @Test func tabsAndLineBreaksInTypedTextAreWrittenAsEscapes() throws {
            let p = try PlanDSL.parse(#"1 type e3 "Ada\t36\nAlan\t41\n""#)
            #expect(p.steps[0].text == "Ada\t36\nAlan\t41\n")
            #expect(PlanDSL.serialize(p) == #"1 type e3 "Ada\t36\nAlan\t41\n""#)
        }

        @Test func pointerActsTakeModifiers() throws {
            let p = try PlanDSL.parse("""
                1 click e5 with shift
                2 dclick e5 with cmd
                3 rclick (10,20) with ctrl
                4 drag e3 e9 with option+cmd -> exists e9
                5 scroll e9 -5 2 with cmd
                6 scroll e9 3
                7 scroll 4 with shift
                8 click e5 with ⌘+Alt+shift+shift
                9 scroll e9 0 -6
                """)
            #expect(p.steps[0].modifiers == [.shift] && p.steps[1].modifiers == [.command] && p.steps[2].modifiers == [.control])
            #expect(p.steps[3].modifiers == [.option, .command] && p.steps[3].to == Target(ref: "e9") && p.steps[3].expect == .exists(Target(ref: "e9")))
            #expect(p.steps[4].amount == -5 && p.steps[4].amountX == 2 && p.steps[4].modifiers == [.command])
            #expect(p.steps[5].amount == 3 && p.steps[5].amountX == nil && p.steps[5].modifiers == nil)
            #expect(p.steps[6].target == nil && p.steps[6].amount == 4 && p.steps[6].modifiers == [.shift])
            #expect(p.steps[7].modifiers == [.command, .option, .shift])
            #expect(p.steps[8].amount == 0 && p.steps[8].amountX == -6)
            #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
            #expect(PlanDSL.serialize(p.steps[3]) == "4 drag e3 e9 with option+cmd -> exists e9")
            #expect(PlanDSL.serialize(p.steps[4]) == "5 scroll e9 -5 2 with cmd")
            #expect(PlanDSL.serialize(p.steps[7]) == "8 click e5 with cmd+option+shift")
        }

        @Test(arguments: [("1 click e5 with hyper", "hyper"), ("1 click e5 with", "with needs"), ("1 press e5 with shift", "unexpected with"),
                          ("1 hover e5 with shift", "unexpected with"), ("1 click e5 with shift cmd", "unexpected cmd"), ("1 drag e3 with shift", "target")])
        func modifiersAreCheckedWhenThePlanIsRead(_ text: String, _ reason: String) {
            #expect(parseIssue(text)?.contains(reason) == true, "\(parseIssue(text) ?? "accepted")")
        }

        @Test func aBareWindowRefIsATarget() throws {
            let p = try PlanDSL.parse("""
                1 click w1
                2 draw w2 "M0 0 L1 1"
                3 scroll w1 -3 -> changed w1
                done: changed w2 and color w1 "#FFFFFF" and color w2@(0.5,0.5) "#000000"
                """)
            #expect(p.steps.map(\.target) == [Target(ref: "w1"), Target(ref: "w2"), Target(ref: "w1")])
            #expect(p.doneWhen == .all([.regionChanged(Target(ref: "w2")), .colorIs(Target(ref: "w1"), "#FFFFFF"),
                                        .colorIs(Target(ref: "w2", relative: ScreenPoint(x: 0.5, y: 0.5)), "#000000")]))
            #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
        }

        /// A value or a style is read from an element, and a point in a window is neither an element nor a window.
        @Test(arguments: [
            ("value w1 \"Ada\"", "takes an element, not the window w1: name the element that shows it"),
            ("style w1 \"Ada\" bold", "takes an element, not the window w1: name the element that shows it"),
            ("exists w1@(0.5,0.5)", "takes an element or a window, not a point in the window w1"),
            ("gone w12@(0.1, 0.2)", "takes an element or a window, not a point in the window w12"),
            ("contains w1@(0.5,0.5) \"Ada\"", "not a point in the window w1"), ("focused w2@(0.5,0.5)", "not a point in the window w2"),
        ])
        func aWindowRefIsNoElementToRead(_ check: String, _ advice: String) throws {
            for text in ["1 key cmd+w -> \(check)", "1 press e1\ndone: \(check)", "1 press e1\non \(check) : press e2"] {
                let issue = try #require(parseIssue(text), "\(text) was accepted")
                #expect(issue.contains(advice), "\(issue)")
            }
        }

        /// A window keeps its ref for as long as it is open, so a check can name it as it names an element.
        @Test func aWindowRefNamesAWindowToCheck() throws {
            let p = try PlanDSL.parse("""
                1 press e9 -> gone w2
                2 key cmd+n -> exists w3
                done: contains w1 "Ada" and focused w1
                """)
            #expect(p.steps.map(\.expect) == [.gone(Target(ref: "w2")), .exists(Target(ref: "w3"))])
            #expect(p.doneWhen == .all([.contains(Target(ref: "w1"), "Ada"), .focused(Target(ref: "w1"))]))
            #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
        }

        @Test func containsNamesATargetAndAText() throws {
            let p = try PlanDSL.parse("""
                1 paste e3 "a\\tb" -> contains e3 "a"
                done: contains @AXTable "Ada \\"Countess\\"" and shows @AXOutline"Files" in "Finder" "report.txt" and contains mark"the chart" "Q3"
                """)
            #expect(p.steps[0].expect == .contains(Target(ref: "e3"), "a"))
            #expect(p.doneWhen == .all([.contains(Target(role: "AXTable"), "Ada \"Countess\""),
                                        .contains(Target(role: "AXOutline", label: "Files", window: "Finder"), "report.txt"),
                                        .contains(Target(mark: "the chart"), "Q3")]))
            #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
            #expect(p.doneWhen?.isDeterministic == false && p.steps[0].expect?.isDeterministic == true)
            #expect(p.resolved.steps[0].expect == p.steps[0].expect)
            let named = try PlanDSL.parse("param who = Ada\n1 press e1\ndone: contains e3 \"{who}\"")
            #expect(named.resolved.doneWhen == .contains(Target(ref: "e3"), "Ada"))
            #expect(parseIssue("1 press e1 -> contains e3") != nil && parseIssue("1 press e1 -> contains \"x\"") != nil)
            #expect(parseIssue("1 press e1 -> contains e3 \"\"") != nil)
        }
    }

    @Suite struct PlanLanguageInputTests {
        @Test func aValueIsInsertedAsItIsWhateverTheOrder() {
            #expect(Program.substitute("{a} and {b}", ["a": "{b}", "b": "x"]) == "{b} and x")
            #expect(Program.substitute("{path:name} in {path}", ["path": "/tmp/report.pdf"]) == "report.pdf in /tmp/report.pdf")
            #expect(Program.substitute("{missing} {=1+2} {n}{n}", ["n": "7"]) == "{missing} 3 77")
            #expect(Program.substitute("{={n}*2} {=n+1}", ["n": "7"]) == "14 8")
            #expect(Program.substitute("no braces", ["n": "7"]) == "no braces")
        }

        @Test func aParamMayReferToAnotherButAnInputIsData() throws {
            let p = try PlanDSL.parse("param folder = /tmp/out\nparam path = {folder}/{file}\nparam file = report.pdf\n1 type \"{path}\" -> value e1 \"{path:name}\"")
            #expect(p.resolved.steps[0].text == "/tmp/out/report.pdf" && p.resolved.steps[0].expect == .valueEquals(Target(ref: "e1"), "report.pdf"))
            #expect(p.resolved(with: ["folder": "/Users/ada"]).steps[0].text == "/Users/ada/report.pdf", "an input takes the place of the param of its name")
            #expect(p.resolved(with: ["folder": "{file}"]).steps[0].text == "{file}/report.pdf", "an input is inserted as it is, braces and all")
            #expect(p.resolved(with: ["path": "{folder}/x"]).steps[0].text == "{folder}/x")
            let outside = try PlanDSL.parse("param path = {folder}/notes.txt\n1 type \"{path}\"")
            #expect(outside.resolved(with: ["folder": "/Users/ada"]).steps[0].text == "/Users/ada/notes.txt", "a param may build on an input")
            let loop = try PlanDSL.parse("param a = {b}\nparam b = {a}\n1 type \"{a}\"")
            #expect(loop.resolved.steps[0].text?.contains("{") == true, "a cycle ends unresolved")
        }

        @Test func namedInputsFillInWithoutBecomingPartOfTheProgram() throws {
            let p = try PlanDSL.parse("param rows = old\n1 paste e3 \"{rows}\" -> contains e3 \"{first}\"\n2 draw e7 \"{outline}\" speed={pace}\ndone: contains e3 \"{first}\"")
            let filled = p.resolved(with: ["rows": "Ada\t36\nAlan\t{41}", "first": "Ada", "outline": "M0 0 L 9 9", "pace": "600"])
            #expect(filled.steps[0].text == "Ada\t36\nAlan\t{41}" && filled.steps[0].expect == .contains(Target(ref: "e3"), "Ada"))
            #expect(filled.steps[1].text == "M0 0 L 9 9" && filled.steps[1].options == ["speed": "600"])
            #expect(filled.doneWhen == .contains(Target(ref: "e3"), "Ada"))
            #expect(filled.params == ["rows": "old"] && p.resolved.steps[0].text == "old", "an input wins for one run; the program keeps its own")
            #expect(!PlanDSL.serialize(p).contains("Alan"))
        }

        @Test func nothingInsideAnInputIsWorkedOut() {
            let p = Program(params: ["note": "Sum {=2*3}: {rows}"], steps: [
                Step(id: 1, action: .paste, target: Target(ref: "e3"), text: "{rows}", expect: .contains(Target(ref: "e3"), "{=n}")),
                Step(id: 2, action: .type, text: "{note}"),
                Step(id: 3, action: .type, text: "{={n}*2} and {=n+1} and {={rows}}"),
            ], doneWhen: .valueEquals(Target(ref: "e4"), "{rows:name}"), next: "check {rows}")
            let rows = "a\t{=1+2}\nb\t{=n}\t{n}"
            let filled = p.resolved(with: ["rows": rows, "n": "7"])
            #expect(filled.steps[0].text == rows, "an expression in a caller's table is text")
            #expect(filled.steps[0].expect == .contains(Target(ref: "e3"), "7"), "the plan's own expression may name a numeric input")
            #expect(filled.steps[1].text == "Sum 6: " + rows, "a param that takes in an input is not read again either")
            #expect(filled.steps[2].text == "14 and 8 and {=" + rows + "}")
            #expect(filled.doneWhen == .valueEquals(Target(ref: "e4"), rows) && filled.next == "check " + rows)
            // A param is the plan's own text: an expression in it is worked out, as before.
            #expect(Program.substitute("{={s}}", ["s": "{=12+30+7}"]) == "49")
            #expect(Program(params: ["s": "{=12+30+7}"], steps: [Step(id: 1, action: .type, text: "{s} {={s}+1}")]).resolved.steps[0].text == "49 50")
        }

        @Test func aBriefStepDoesNotRepeatLongData() {
            let data = "M0 0 " + (1...400).map { "L \($0) \($0 * 2)" }.joined(separator: " ")
            let step = Step(id: 3, action: .draw, target: Target(ref: "e7"), text: data, expect: .regionChanged(nil), timeoutMs: 900,
                            modifiers: [.shift], options: ["speed": "900"])
            let brief = PlanDSL.brief(step)
            #expect(brief.hasPrefix("draw e7 \"M0 0 L 1 2") && brief.contains("(\(data.count) characters)") && brief.hasSuffix("speed=900 with shift"))
            #expect(brief.count < 220)
            #expect(PlanDSL.brief(Step(id: 1, action: .keydown, text: "shift")) == "keydown shift")
            #expect(PlanDSL.brief(Step(id: 1, action: .paste, target: Target(ref: "e3"), text: "a\tb", expect: .exists(Target(ref: "e3")))) == "paste e3 \"a\\tb\"")
        }

        /// Every program the plan-language document shows is one the parser reads and writes back unchanged.
        @Test func everyExampleInTheDocumentationParses() throws {
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let text = try String(contentsOf: root.appendingPathComponent("docs/plan-language.md"), encoding: .utf8)
            let blocks = text.components(separatedBy: "```").enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
            let programs = blocks.filter { !$0.contains("<n>") }
            #expect(programs.count >= 8)
            for block in programs {
                let program = try PlanDSL.parse(block)
                #expect(try PlanDSL.parse(PlanDSL.serialize(program)) == program, "\(block)")
            }
        }
    }

    @Suite struct PlanLanguageStrictnessTests {
        @Test(arguments: [
            ("1 drag e40@(0.1,0.1) e40@(0.5,0.9) e40@(0.9,0.1)", "unexpected e40@(0.9,0.1)"),
            ("1 scroll e9 down 5", "unexpected down"),
            ("1 click e5 shift", "unexpected shift"),
            ("1 press e5 \"Save\"", "unexpected \"Save\""),
            ("1 key cmd+a cmd+c", "unexpected cmd+c"),
            ("1 activate now", "unexpected now"),
            ("1 wait 300 400", "unexpected 400"),
            ("1 menu \"File › Save\" e3", "unexpected e3"),
            ("1 type e3 \"a\" \"b\"", "unexpected \"b\""),
            ("1 call \"Save as {name}\" e3", "unexpected e3"),
            ("1 press e1 -> exists e2 e3", "unexpected e3"),
            ("1 press e1 -> focused e2 \"x\"", "unexpected \"x\""),
            ("1 press e1 -> window \"Save\" soon", "unexpected soon"),
            ("1 press e1 -> file \"/tmp/a.txt\" exists", "unexpected exists"),
            ("1 press e1 -> color e2 \"#FF0000\" exactly", "unexpected exactly"),
            ("1 press e1\ndone: value e2 \"x\" \"y\"", "unexpected \"y\""),
            ("1 press e1\ndone: changed window e3", "unexpected e3"),
            ("1 press e1\ndone: \"Saved\"", "expected an expectation"),
            ("1 press e1\non exists e2 e3 : press e2", "unexpected e3"),
        ])
        func whatAStepWouldNotDoIsAnErrorNamingIt(_ text: String, _ reason: String) {
            #expect(parseIssue(text)?.contains(reason) == true, "\(parseIssue(text) ?? "accepted")")
        }

        @Test func aRepeatedOrTooHighStepNumberIsAnErrorNamingIt() {
            let twice = parseIssue("1 click @AXButton\"Bold\"\n1 click @AXButton\"Italic\"\ndone: exists e1")
            #expect(twice?.contains("step 1 is numbered twice: give every step its own number") == true, "\(twice ?? "accepted")")
            let thrice = parseIssue("1. press e1\n2. press e2\n1. press e3\n1. press e4\n2. press e5")
            #expect(thrice?.contains("step 1 is numbered 3 times") == true && thrice?.contains("step 2 is numbered twice") == true,
                    "\(thrice ?? "accepted")")
            #expect(parseIssue("2 press e1\n1 press e2\n5 press e3\n2000 press e4") == nil, "numbers need not be in order or consecutive")
            let high = parseIssue("1 press e1\n10000 press e2")
            #expect(high?.contains("step 10000 is numbered too high: number the steps 1, 2, 3 … up to 9999") == true, "\(high ?? "accepted")")
            #expect(parseIssue("1 press e1\non exists e2 : press e3 ; press e4\ndone: exists e1") == nil, "handler steps are numbered on their own")
        }

        @Test func theDocumentedFormsStillRead() throws {
            let p = try PlanDSL.parse("""
                1. press @AXButton"OK" in "Dialog" -> gone window "Dialog" within 2500ms
                2) wait 500ms
                3 launch Google Chrome
                4 escalate "would overwrite"
                5 press e1 -> changed window
                6 press e1 -> value e5 42
                7 press e1 -> window Untitled 2
                done: front TextEdit and check Is the document visible?
                """)
            #expect(p.steps.map(\.id) == [1, 2, 3, 4, 5, 6, 7])
            #expect(p.steps[0].target == Target(role: "AXButton", label: "OK", window: "Dialog") && p.steps[0].timeoutMs == 2500)
            #expect(p.steps[1].amount == 500 && p.steps[2].text == "Google Chrome" && p.steps[3].text == "would overwrite")
            #expect(p.steps[4].expect == .regionChanged(nil) && p.steps[5].expect == .valueEquals(Target(ref: "e5"), "42"))
            #expect(p.steps[6].expect == .windowAppears("Untitled 2"))
            #expect(p.doneWhen == .all([.frontmost("TextEdit"), .check("Is the document visible?")]))
            #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
        }

        /// Forms close to the documented ones, among them the way the executor itself describes a step ("wait 500 ms").
        @Test func aTimeMayCarryItsUnitApartOrInSeconds() throws {
            let p = try PlanDSL.parse("""
                1 wait 500 ms
                2 wait 2s -> exists e6 within 2000 ms
                3 press e1 -> exists e6 within 2s
                4 press e1 -> check Is the total within 5 minutes? within 1.5 s
                5 wait 0.25s
                6 wait
                7 press e1 -> window "Totals within 2s" within 250
                """)
            #expect(p.steps.map(\.amount) == [500, 2000, nil, nil, 250, 300, nil])
            #expect(p.steps.map(\.timeoutMs) == [nil, 2000, 2000, 1500, nil, nil, 250])
            #expect(p.steps[3].expect == .check("Is the total within 5 minutes?") && p.steps[6].expect == .windowAppears("Totals within 2s"))
            #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
            #expect(PlanDSL.serialize(p.steps[1]) == "2 wait 2000 -> exists e6 within 2000ms")
        }

        /// The executor counts a wait in whole nanoseconds: a time it cannot count never reaches it.
        @Test(arguments: ["wait infms", "wait inf", "wait nan", "wait 1e30", "wait 1e30ms", "wait 600001", "wait 601s", "wait -1",
                          "press e1 -> exists e2 within 1e30ms", "press e1 -> exists e2 within infs", "press e1 -> exists e2 within -5ms",
                          "press e1 -> exists e2 within 11 minutes"])
        func aTimeOutOfRangeRejectsThePlan(_ step: String) {
            let issue = parseIssue("1 \(step)")
            #expect(issue?.contains("takes a time from 0 to 600000 ms") == true || issue?.contains("unexpected") == true, "\(issue ?? "accepted")")
            #expect((try? PlanDSL.parse("1 wait 600000 -> exists e2 within 600s")) != nil)
        }

        @Test func aCommentMayFollowAStatement() throws {
            let p = try PlanDSL.parse("""
                # the whole line
                1 key cmd+b // bold
                2 type e5 "x # not a comment // either"  # name
                3 press @AXButton"Save"#saveButton -> color e2 #FF0000 // red
                4 launch Google Chrome #
                5 type "see http://example.com/a#b" //
                on window "Replace" : escalate "overwrite" # ask first
                done: value e5 "x # not a comment // either" and file "/tmp/a//b.txt" // written
                """)
            #expect(p.steps.map(\.text) == ["cmd+b", "x # not a comment // either", nil, "Google Chrome", "see http://example.com/a#b"])
            #expect(p.steps[2].target == Target(role: "AXButton", label: "Save", identifier: "saveButton") && p.steps[2].expect == .colorIs(Target(ref: "e2"), "#FF0000"))
            #expect(p.handlers.first?.steps.first?.text == "overwrite")
            #expect(p.doneWhen == .all([.valueEquals(Target(ref: "e5"), "x # not a comment // either"), .fileExists("/tmp/a//b.txt")]))
            // A value is text to its end; a mark without spaces around it is no comment.
            #expect(try PlanDSL.parse("param note = a # b // c\n1 type \"{note}\"").params["note"] == "a # b // c")
            #expect(parseIssue("1 key cmd+b //bold")?.contains("unexpected //bold") == true)
        }

        @Test func aKeyMayBeNamedByAParamOrAnInput() throws {
            let p = try PlanDSL.parse("""
                template: Press {shortcut} in the editor
                param shortcut = Shift+⌘+B
                param letter = k
                1 key {shortcut}
                2 key cmd+{letter}
                3 keydown {held}
                4 click e5
                5 keyup {held}
                6 key {
                """)
            #expect(p.steps.map(\.text) == ["{shortcut}", "cmd+{letter}", "{held}", nil, "{held}", "{"])
            #expect(p.resolved.steps.map(\.text) == ["cmd+shift+b", "cmd+k", "{held}", nil, "{held}", "{"])
            #expect(p.resolved(with: ["held": "Alt", "shortcut": "enter"]).steps.map(\.text) == ["return", "cmd+k", "option", nil, "option", "{"])
            #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
            // What a param names is read as a written key is: an unknown one rejects the plan before any step runs.
            #expect(parseIssue("param shortcut = cmd+hyper+q\n1 press e1\n2 key {shortcut}")?.contains("step 2: bad key combo 'cmd+hyper+q'") == true)
            #expect(parseIssue("param k = shift\n1 key {k}")?.contains("bad key combo 'shift'") == true, "a modifier alone is held, not pressed")
            #expect(parseIssue("param k = shift\n1 keydown {k}\n2 click e1\n3 keyup {k}") == nil)
            #expect(parseIssue("1 press e1\non window \"Find\" : key {missing}+x") == nil, "an input's key is read when it is filled in")
            let waiting = try PlanDSL.parse("1 key {shortcut}\n2 draw e7 \"{outline}\"")
            #expect(PlanDSL.stepIssues(waiting.resolved(with: ["shortcut": "cmd+s", "outline": "M0 0 L9 9"])).isEmpty)
            let issues = PlanDSL.stepIssues(waiting.resolved(with: ["shortcut": "cmd+hyper", "outline": "M0 0 L"]))
            #expect(issues.count == 2 && issues[0].contains("step 1: bad key combo 'cmd+hyper'") && issues[1].contains("step 2: draw: "), "\(issues)")
        }

        /// The gate looks a shortcut up by its spelling: every order of its modifiers is that one spelling.
        @Test func aRiskyShortcutIsGatedInEveryOrderOfItsModifiers() throws {
            func orders(_ items: [String]) -> [[String]] {
                items.count < 2 ? [items] : items.indices.flatMap { i in orders(Array(items[..<i] + items[(i + 1)...])).map { [items[i]] + $0 } }
            }
            let finder = AppRef(name: "Finder", bundleId: "com.apple.finder", pid: 1)
            #expect(SafetyGate.riskyCombos.count >= 7)
            for (spelling, risk) in SafetyGate.riskyCombos {
                let combo = try #require(PlanDSL.keyCombo(spelling))
                #expect(combo.text == spelling, "\(spelling) is not how the parser spells it")
                for order in orders(combo.combo.modifiers.compactMap { PlanDSL.modifierSpelling[$0] }) {
                    let written = (order + [combo.combo.key]).joined(separator: "+")
                    let program = try PlanDSL.parse("param shortcut = \(written.uppercased())\n1 key \(written)\n2 key {shortcut}")
                    for step in program.resolved.steps {
                        #expect(step.text == spelling, "\(written)")
                        #expect(SafetyGate().classify(step: step, elementNames: [], dialogText: nil, app: finder)?.risk == risk, "\(written)")
                    }
                }
            }
            // A stored step (a learned skill) is spelled the same way when its placeholders are filled in.
            #expect(Step(id: 1, action: .key, text: "option+shift+cmd+backspace").substituting([:]).text == "cmd+shift+option+backspace")
        }

        @Test(arguments: [
            ("1 keydown cmd\n2 key backspace\n3 keyup cmd", "step 2: key runs while cmd is held (keydown in step 1): write the shortcut as one step (key cmd+backspace)"),
            ("1 keydown cmd\n2 key q\n3 keyup cmd", "key cmd+q"),
            ("1 hold option+cmd\n2 key shift+backspace\n3 release cmd+option", "key cmd+shift+option+backspace"),
            ("1 keydown option\n2 type \"q\"\n3 keyup option", "step 2: type runs while option is held (keydown in step 1): release it first (keyup option)"),
            ("1 keydown shift\n2 paste \"a\\tb\"\n3 keyup shift", "paste runs while shift is held"),
            ("1 keydown cmd\n2 call \"Delete the selected file\"\n3 keyup cmd", "call runs while cmd is held (keydown in step 1): release it first (keyup cmd)"),
            ("1 keydown shift\n2 click e5", "shift is still held when the program ends (keydown in step 1): add keyup shift"),
            ("1 keydown space\n2 drag e7@(0.2,0.2) e7@(0.6,0.6)\nnext: release the key", "space is still held"),
            ("1 keydown shift+a\n2 click e5\n3 keyup a", "shift is still held"),
            ("1 keydown cmd\n2 click e5\n3 keyup cmd\non window \"Delete\" : key return", "a handler's key step could run while a modifier is held"),
            ("param k = cmd\n1 keydown {k}\n2 key q\n3 keyup {k}", "key cmd+q"),
            ("1 keydown {held}\n2 key q\n3 keyup {held}", "key runs while {held} is held"),
            ("1 keydown shift\n2 set e12 \"100\"\n3 keyup shift", "step 2: set runs while shift is held (keydown in step 1): release it first (keyup shift)"),
            ("1 keydown option\n2 menu \"File › Close\"\n3 keyup option", "step 2: menu runs while option is held (keydown in step 1): release it first (keyup option)"),
            ("1 keydown cmd\n2 click e5\n3 keyup cmd\non window \"Save\" : set e3 \"a\"", "a handler's set step could run while a modifier is held"),
        ])
        func aHeldModifierNeverChangesWhatAKeyboardStepSends(_ text: String, _ reason: String) {
            #expect(parseIssue(text)?.contains(reason) == true, "\(parseIssue(text) ?? "accepted")")
        }

        @Test func aKeyIsHeldOverPointerStepsAndReleased() throws {
            let p = try PlanDSL.parse("""
                1 keydown shift
                2 click e5
                3 click e9 with cmd
                4 scroll e3 -4
                5 draw e7 "M0 0 L5 5"
                6 keyup shift
                7 key cmd+c
                8 keydown space
                9 drag e7@(0.2,0.2) e7@(0.6,0.6)
                10 key cmd+plus
                11 type "x"
                12 keyup space
                on window "Replace" : press @AXButton"Cancel"
                done: exists e9
                """)
            #expect(p.steps.count == 12)
            #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
            #expect(parseIssue("1 keydown space\n2 click e5\n3 keyup space\non window \"Replace\" : key escape") == nil, "a key that is no modifier changes no shortcut")
            #expect(parseIssue("1 keyup shift\n2 key cmd+c") == nil, "a release without a hold holds nothing")
        }

        @Test func escapesInAParamWrittenWithoutQuotesAreRead() throws {
            let p = try PlanDSL.parse("param rows = Name\\tAge\\nAda\\t36\nparam path = C:\\\\tmp\n1 type \"{rows}\"\n2 type \"{path}\"")
            #expect(p.params["rows"] == "Name\tAge\nAda\t36" && p.params["path"] == "C:\\tmp")
            #expect(p.resolved.steps[0].text == "Name\tAge\nAda\t36")
            let quoted = try PlanDSL.parse("param rows = \"Name\\tAge\\nAda\\t36\"\n1 type \"{rows}\"")
            #expect(quoted.params == ["rows": "Name\tAge\nAda\t36"])
            #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
        }

        @Test func aMenuItemMayHoldAnAngleBracket() throws {
            #expect(try PlanDSL.parse(#"1 menu "View › Zoom > 100%""#).steps[0].menu == ["View", "Zoom > 100%"])
            #expect(try PlanDSL.parse(#"1 menu "Table›Convert > to Table""#).steps[0].menu == ["Table", "Convert > to Table"])
            #expect(try PlanDSL.parse(#"1 menu "File > Export > PDF""#).steps[0].menu == ["File", "Export", "PDF"])
            #expect(try PlanDSL.parse(#"1 menu "Insert › Chart>Bar""#).steps[0].menu == ["Insert", "Chart>Bar"])
            #expect(try PlanDSL.parse(#"1 menu "Arrange>Front""#).steps[0].menu == ["Arrange>Front"], "only a spaced > divides a path")
            let p = try PlanDSL.parse(#"1 menu "View › Zoom > 100%""#)
            #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
            // One item whose title holds the spaced bracket is written so that it reads back as one.
            let single = Program(steps: [Step(id: 1, action: .menu, menu: ["Zoom > 100%"]), Step(id: 2, action: .menu, menu: ["Zoom"])])
            #expect(PlanDSL.serialize(single) == "1 menu \"› Zoom > 100%\"\n2 menu \"Zoom\"")
            #expect(try PlanDSL.parse(PlanDSL.serialize(single)) == single)
        }

        @Test(arguments: [
            ("cmd++", "cmd+plus", KeyCombo(key: "+", modifiers: [.command])),
            ("cmd+plus", "cmd+plus", KeyCombo(key: "+", modifiers: [.command])),
            ("+", "plus", KeyCombo(key: "+")),
            ("cmd+minus", "cmd+-", KeyCombo(key: "-", modifiers: [.command])),
            ("cmd+-", "cmd+-", KeyCombo(key: "-", modifiers: [.command])),
            ("ctrl+comma", "ctrl+,", KeyCombo(key: ",", modifiers: [.control])),
            ("⌘+Shift+Z", "cmd+shift+z", KeyCombo(key: "z", modifiers: [.command, .shift])),
            ("shift+cmd+right", "cmd+shift+right", KeyCombo(key: "right", modifiers: [.command, .shift])),
            ("fn+ctrl+option+shift+cmd+cmd+a", "cmd+shift+option+ctrl+fn+a", KeyCombo(key: "a", modifiers: [.command, .shift, .option, .control, .function])),
            ("arrowdown", "down", KeyCombo(key: "down")),
            ("shift+Left_Arrow", "shift+left", KeyCombo(key: "left", modifiers: [.shift])),
            ("page_down", "pagedown", KeyCombo(key: "pagedown")),
            ("Enter", "return", KeyCombo(key: "return")),
            ("fn+delete", "fn+backspace", KeyCombo(key: "backspace", modifiers: [.function])),
            ("forward_delete", "forward_delete", KeyCombo(key: "forward_delete")),
            ("f5", "f5", KeyCombo(key: "f5")),
            ("alt+ä", "option+ä", KeyCombo(key: "ä", modifiers: [.option])),
        ])
        func keysAreReadToOneSpelling(_ written: String, _ text: String, _ combo: KeyCombo) throws {
            let step = try #require(try PlanDSL.parse("1 key \(written)").steps.first)
            #expect(step.text == text)
            #expect(PlanDSL.keyCombo(written)?.combo == combo && PlanDSL.keyCombo(text)?.combo == combo)
            // Every spelling the parser writes is one `KeyCombo` reads the same way; only "plus" still needs its name there.
            #expect(text.hasSuffix("plus") || KeyCombo(parsing: text) == combo)
            #expect(try PlanDSL.parse(PlanDSL.serialize(step)).steps == [step])
        }

        @Test(arguments: ["shift+click", "cmd+shift", "cmd+hyper+q", "arrowdownn", "cmd+", "+a", "keypadenter", "f13", "cmd+plus+minus", "return+a"])
        func unknownKeysRejectThePlanBeforeAnyStepRuns(_ written: String) {
            #expect(parseIssue("1 press e1\n2 key \(written)")?.contains("bad key combo") == true, "\(written)")
        }

        @Test func aComboMayBeSpacedOrQuoted() throws {
            #expect(try PlanDSL.parse("1 key cmd + s\n2 key \"shift+tab\"\n3 key cmd + +").steps.map(\.text) == ["cmd+s", "shift+tab", "cmd+plus"])
            #expect(PlanDSL.keyCombo("shift", holding: true)?.combo == KeyCombo(key: "shift"))
            #expect(PlanDSL.keyCombo("alt+command", holding: true)?.text == "cmd+option")
            #expect(PlanDSL.keyCombo("alt+command", holding: true)?.combo == KeyCombo(key: "option", modifiers: [.command]))
            #expect(PlanDSL.keyCombo("cmd+cmd", holding: true)?.text == "cmd" && PlanDSL.keyCombo("fn+shift+a", holding: true)?.text == "shift+fn+a")
            #expect(PlanDSL.keyCombo("shift") == nil)
        }

        @Test func aRoleThatExtendsAKnownRoleIsOneRole() throws {
            let p = try PlanDSL.parse("""
                1 click @AXRulerMarker
                2 press @AXOutlineRow"Documents"
                3 press @AXOutlineRow"Documents"#row3@(0.1,0.5)
                4 press @AXButtonSave|Sichern
                5 press @AXButtonSave"
                6 press @AXTable@(0.5,0.1) -> exists @AXTabPanel
                """)
            #expect(p.steps[0].target == Target(role: "AXRulerMarker"))
            #expect(p.steps[1].target == Target(role: "AXOutlineRow", label: "Documents"))
            #expect(p.steps[2].target == Target(role: "AXOutlineRow", label: "Documents", identifier: "row3", relative: ScreenPoint(x: 0.1, y: 0.5)))
            #expect(p.steps[3].target == Target(role: "AXButton", label: "Save|Sichern"), "a label without quotes still reads as one")
            #expect(p.steps[4].target == Target(role: "AXButton", label: "Save"), "the quote closes a label whose opening quote is missing")
            #expect(p.steps[5].target == Target(role: "AXTable", relative: ScreenPoint(x: 0.5, y: 0.1)) && p.steps[5].expect == .exists(Target(role: "AXTabPanel")))
            #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
        }

        @Test func aLabelMayStartWithWhatFollowsAGluedOne() throws {
            let targets = [Target(role: "AXOutlineRow", label: "#general"), Target(role: "AXRulerMarker", label: " Tab stop"),
                           Target(role: "AXListMarker", label: "@home"), Target(role: "AXOutlineRow", label: "#general", identifier: "row1"),
                           Target(role: "AXTabPanel", label: " ", relative: ScreenPoint(x: 0.5, y: 0.5)), Target(role: "AXOutlineRow", label: "@(0.5,0.5)")]
            for target in targets {
                let program = Program(steps: [Step(id: 1, action: .press, target: target, expect: .exists(target)),
                                              Step(id: 2, action: .type, target: target, text: "a \"b\" -> c"),
                                              Step(id: 3, action: .drag, target: target, to: target)], doneWhen: .valueEquals(target, "x"))
                let text = PlanDSL.serialize(program)
                #expect(try PlanDSL.parse(text) == program, "\(text)")
            }
        }

        /// The quote that closes a label written without its opening quote opens nothing: `->`, `:` and `;` after it divide
        /// the line as they do after any target.
        @Test func aRepairedLabelLeavesTheRestOfItsLineAsWritten() throws {
            let p = try PlanDSL.parse("""
                1 press @AXButtonSave" -> exists e2 within 500 ms
                2 type @AXTextFieldName" "Ada -> Bob" -> value @AXTextFieldName" "Ada -> Bob" and exists @AXButtonOK"
                3 press @AXButtonSave"#saveButton -> gone @AXSheetExport"
                on exists @AXSheetExport" : press @AXButtonCancel" ; press @AXButtonOK"
                done: gone @AXSheetExport" and exists @AXButtonSave"
                """)
            let save = Target(role: "AXButton", label: "Save"), name = Target(role: "AXTextField", label: "Name"), sheet = Target(role: "AXSheet", label: "Export")
            #expect(p.steps[0].target == save && p.steps[0].expect == .exists(Target(ref: "e2")) && p.steps[0].timeoutMs == 500)
            #expect(p.steps[1].target == name && p.steps[1].text == "Ada -> Bob")
            #expect(p.steps[1].expect == .all([.valueEquals(name, "Ada -> Bob"), .exists(Target(role: "AXButton", label: "OK"))]))
            #expect(p.steps[2].target == Target(role: "AXButton", label: "Save", identifier: "saveButton") && p.steps[2].expect == .gone(sheet))
            #expect(p.handlers == [Handler(when: .exists(sheet), steps: [Step(id: 1, action: .press, target: Target(role: "AXButton", label: "Cancel")),
                                                                         Step(id: 2, action: .press, target: Target(role: "AXButton", label: "OK"))])])
            #expect(p.doneWhen == .all([.gone(sheet), .exists(save)]))
            #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
        }

        @Test func aPointInsideATargetInAWindowRoundTrips() throws {
            let target = Target(role: "AXImage", label: "Canvas", window: "Doc", relative: ScreenPoint(x: 0.5, y: 0.25))
            #expect(target.description == #"@AXImage"Canvas"@(0.5,0.25) in "Doc""#)
            let p = try PlanDSL.parse(#"1 drag @AXImage"Canvas"@(0.5,0.25) in "Doc" @AXImage"Canvas"@(0.8,0.8) in "Doc""# + "\ndone: color " + target.description + " \"#FF0000\"")
            #expect(p.steps[0].target == target && p.steps[0].to?.relative == ScreenPoint(x: 0.8, y: 0.8) && p.steps[0].to?.window == "Doc")
            #expect(p.doneWhen == .colorIs(target, "#FF0000"))
            #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
        }

        @Test func aPointInsideATextOrMarkHit() throws {
            let p = try PlanDSL.parse("""
                1 click mark"volume knob"@(0.2,0.5)
                2 drag text"Layer 1"@(0.9,0.5) text"Layer 3"@(0.9, 0.5)
                3 click @mark"playhead"@(0.5,1)
                """)
            #expect(p.steps[0].target == Target(mark: "volume knob", relative: ScreenPoint(x: 0.2, y: 0.5)))
            #expect(p.steps[1].target == Target(text: "Layer 1", relative: ScreenPoint(x: 0.9, y: 0.5)))
            #expect(p.steps[1].to == Target(text: "Layer 3", relative: ScreenPoint(x: 0.9, y: 0.5)))
            #expect(p.steps[2].target == Target(mark: "playhead", relative: ScreenPoint(x: 0.5, y: 1)))
            #expect(try PlanDSL.parse(PlanDSL.serialize(p)) == p)
            // A point outside the target is an error, never its centre.
            #expect(parseIssue("1 click mark\"knob\"@(1.2,0.5)")?.contains("relative point") == true)
            #expect(parseIssue("1 click @AXImage\"Preview\"@(1.5,0.2)")?.contains("relative point") == true)
            #expect(parseIssue("1 click text\"Layer 1\" @(0.2,0.5)") != nil, "a point apart from its target belongs to nothing")
        }

        @Test func tableRowsInsideAnOpenQuoteStayText() throws {
            let rows = try PlanDSL.parse("1 type e9 \"Scores:\n1 Ada 90\n2 Alan 85\"\n2 key return")
            #expect(rows.steps.count == 2 && rows.steps[0].text == "Scores:\n1 Ada 90\n2 Alan 85" && rows.steps[1].action == .key)
            let tabbed = try PlanDSL.parse("1 paste e9 \"Step\tAct\n1\ttype\n2 press\tdone: yes\"\ndone: contains e9 \"type\"")
            #expect(tabbed.steps.count == 1 && tabbed.steps[0].text == "Step\tAct\n1\ttype\n2 press\tdone: yes")
            let data = try PlanDSL.parse("1 draw e7 \"M 10 10\n20 20 L 30 30\n40,40\"")
            #expect(data.steps[0].text == "M 10 10\n20 20 L 30 30\n40,40")
            // A line that reads as a statement still ends an unterminated quote.
            let cut = try PlanDSL.parse("1 type \"unterminated\n2 key return\non window \"Replace\" : escalate \"overwrite\"\ndone: exists e1")
            #expect(cut.steps.map(\.text) == ["unterminated", "return"] && cut.handlers.count == 1 && cut.doneWhen == .exists(Target(ref: "e1")))
            #expect(parseIssue("1 type \"unterminated\n2 tap e5\n3 key return")?.contains("unknown action 'tap'") == true,
                    "a numbered line is a row only inside a quote that closes")
            #expect(parseIssue("1 type \"unterminated\n2\tpress e5\n3\tkey return") == nil, "steps set off with tabs are steps")
            let prose = try PlanDSL.parse("1 type e9 \"Agenda\non Monday we meet\"")
            #expect(prose.steps[0].text == "Agenda\non Monday we meet", "a line starting with on is a handler only with its colon")
        }

        @Test func aSeparatorInANumberIsReadOnlyWhereItIsCertain() {
            func value(_ s: String) -> String? { Arithmetic.evaluate(s).map(Arithmetic.format) }
            #expect(value("1,234,567+1") == "1234568")
            #expect(value("1,234.5*2") == "2469")
            #expect(value("1.234,5*2") == "2469")
            #expect(value("1.234.567") == "1234567")
            #expect(value("1,5*2") == "3" && value("0,125*8") == "1" && value("1234,567") == "1234.567" && value("12,34") == "12.34")
            #expect(value("1.5*2") == "3" && value("1.234*5") == "6.17")
            #expect(value("1,234*5") == nil && value("12,345") == nil && value("123,456+1") == nil, "1234 or 1.234: not for the executor to guess")
            #expect(value("1,23,456") == nil && value("1,2345.6") == nil && value("1.2.3") == nil && value("1,234,56") == nil && value(",5") == nil)
            let issue = parseIssue("param expression = 1,234*5\n1 type \"{expression}=\"\ndone: value e34 \"{={expression}}\"")
            #expect(issue?.contains("{=1,234*5}") == true && issue?.contains("thousands") == true)
        }
    }
}
