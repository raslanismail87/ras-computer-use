import Foundation
import Testing
@testable import RCUCore

@Suite struct PlanScoreTests {
    static let canvas = """
        app: Sketch (com.example.sketch) toolkit: appkit language: en
        window w1 "Untitled" focused main @0,0 1000×700
          e5 AXRadioButton "Pencil" value="0" @10,40 28×28 [press]
          e9 AXGroup "Canvas" @100,50 800×400
        """
    static let sheet = """
        app: Sheets (com.example.sheets) toolkit: appkit language: en
        window w1 "Untitled" focused main
          e20 AXTable "Table 1" @300,200 600×300
            e21 AXCell "A1" @300,200 100×20
        """

    // MARK: Partial programs

    @Test func aShortPartialProgramDoesNotOutrankACompletePlan() throws {
        let goal = "In Sketch, pick the pencil and draw a line"
        let complete = try PlanDSL.parse("""
            1 press e5 -> value e5 "1"
            2 click e9@(0.2,0.2)
            3 drag e9@(0.2,0.2) e9@(0.6,0.2)
            4 click e9@(0.9,0.9)
            5 key escape
            done: check "Is there a line on the canvas?"
            """)
        let partial = try PlanDSL.parse("1 press e5\nnext: draw the line")
        let (best, assessments) = PlanScore.select([partial, complete], goal: goal, observation: Self.canvas)
        #expect(assessments[0].score < assessments[1].score, "shorter on paper")
        #expect(assessments[0].partial && !assessments[0].isClean && assessments[1].isClean)
        #expect(best == complete, "the complete plan finishes in this round; the partial one costs another")

        // A complete plan that guesses at controls it has not seen does not push the careful partial one aside.
        let guessing = try PlanDSL.parse("""
            1 press e5
            2 press @AXButton"Stroke options"
            3 press @AXButton"Apply stroke"
            done: check "Is there a line on the canvas?"
            """)
        #expect(PlanScore.select([partial, guessing], goal: goal, observation: Self.canvas).best == partial)
        #expect(PlanScore.select([guessing, partial, complete], goal: goal, observation: Self.canvas).best == complete)
    }

    // MARK: Sizes

    @Test func aDragOrDrawAcrossTheSizeMeetsIt() throws {
        let goal = "Draw a 200x100 rectangle on the canvas"
        func reasons(_ steps: [Step]) -> [String] {
            PlanScore.assess(Program(steps: steps, doneWhen: .check("Is there a rectangle?")), goal: goal, observation: Self.canvas).reasons
        }
        let e9 = Target(ref: "e9")
        func at(_ x: Double, _ y: Double) -> Target { Target(ref: "e9", relative: ScreenPoint(x: x, y: y)) }
        // The canvas is 800×400 points: a quarter of its width and of its height is 200×100.
        #expect(reasons([Step(id: 1, action: .drag, target: at(0.25, 0.25), to: at(0.5, 0.5))]).isEmpty)
        #expect(reasons([Step(id: 1, action: .drag, target: at(0.25, 0.25), to: at(0.3, 0.3))]) == ["missing-size"])
        #expect(reasons([Step(id: 1, action: .drag, target: Target(point: ScreenPoint(x: 300, y: 120)), to: Target(point: ScreenPoint(x: 500, y: 220)))]).isEmpty)
        // Path data in the default 0 0 100 100 box, stretched over the frame: 25 units are 200 points wide and 100 high.
        #expect(reasons([Step(id: 1, action: .draw, target: e9, text: "M 25 25 L 50 25 L 50 50 L 25 50 Z", options: ["fit": "stretch"])]).isEmpty)
        // Keeping proportions the box maps to 400×400 in the middle: 50×25 units are 200×100 points.
        #expect(reasons([Step(id: 1, action: .draw, target: e9, text: "M 20 30 h 50 v 25 h -50 z")]).isEmpty)
        #expect(reasons([Step(id: 1, action: .draw, target: e9, text: "20,30 70,30 70,55 20,55 20,30")]).isEmpty)
        // A box in the canvas's own points: the data's units are the size.
        #expect(reasons([Step(id: 1, action: .draw, target: e9, text: "M 310 40 L 510 40 L 510 140 L 310 140 Z", options: ["box": "0,0,800,400"])]).isEmpty)
        #expect(reasons([Step(id: 1, action: .draw, target: e9, text: "M 20 30 h 60 v 60 h -60 z")]) == ["missing-size"])
        #expect(reasons([Step(id: 1, action: .click, target: e9)]) == ["missing-size"])
    }

    @Test func aDrawingIsMeasuredAsItLandsOnScreen() throws {
        let goal = "Draw a 200x100 rectangle on the canvas"
        func reasons(_ target: Target, _ data: String, _ options: [String: String]? = nil, observation: String = Self.canvas) -> [String] {
            PlanScore.assess(Program(steps: [Step(id: 1, action: .draw, target: target, text: data, options: options)], doneWhen: .check("Is there a rectangle?")),
                             goal: goal, observation: observation).reasons
        }
        let e9 = Target(ref: "e9")
        // 200×100 in the data's units, but the default box of 100 maps to four points a unit on this canvas: the figure
        // would be 800×400 and lies outside its own box.
        #expect(reasons(e9, "M 10 10 h 200 v 100 h -200 z") == ["missing-size"])
        // Inside its box and 200×100 in units, yet 400×200 on a canvas twice the box.
        #expect(reasons(e9, "M 0 0 h 200 v 100 h -200 z", ["box": "0,0,400,200"]) == ["missing-size"])
        #expect(reasons(e9, "M 0 0 h 100 v 50 h -100 z", ["box": "0,0,400,200"]).isEmpty)
        // The numbers of a figure are coordinates, not sizes entered somewhere.
        #expect(reasons(e9, "M 1200 1100 L 1201 1101", ["box": "0,0,2000,2000"]) == ["missing-size"])
        #expect(reasons(e9, "M 200 100 L 210 110", ["box": "0,0,800,400"]) == ["missing-size"])
        // Only where the observation gives no frame for the target do the data's own units have to do.
        let unframed = "app: Sketch (com.example.sketch) toolkit: appkit language: en\nwindow w1 \"Untitled\" focused main\n  e9 AXGroup \"Canvas\""
        #expect(reasons(e9, "M 300 150 h 200 v 100 h -200 z", ["box": "0,0,800,400"], observation: unframed).isEmpty)
        #expect(reasons(Target(role: "AXGroup", label: "Canvas"), "M 300 150 h 200 v 100 h -200 z", ["box": "0,0,800,400"]).isEmpty)
        #expect(reasons(e9, "M 300 150 h 200 v 100 h -200 z", observation: unframed) == ["missing-size"], "outside the default box")
        // A window is a target with a frame too.
        #expect(reasons(Target(ref: "w1"), "M 400 300 h 200 v 100 h -200 z", ["box": "0,0,1000,700"]).isEmpty)
    }

    @Test func roundFiguresAreAsLargeAsTheirCurves() throws {
        func reasons(_ goal: String, _ data: String) -> [String] {
            let draw = Step(id: 1, action: .draw, target: Target(ref: "e9"), text: data, options: ["box": "0,0,800,400"])
            return PlanScore.assess(Program(steps: [draw], doneWhen: .check("Is the figure there?")), goal: goal, observation: Self.canvas).reasons
        }
        // Two arcs or two curves that end on the same horizontal line: all the height is in the bulge.
        #expect(reasons("Draw a 300x200 ellipse on the canvas", "M 250 200 A 150 100 0 1 1 550 200 A 150 100 0 1 1 250 200").isEmpty)
        #expect(reasons("Draw a 300x300 circle on the canvas", "M 250 200 A 150 150 0 1 1 550 200 A 150 150 0 1 1 250 200").isEmpty)
        #expect(reasons("Draw a 300x300 circle on the canvas", "M 250 200 a 150 150 0 1 0 300 0 a 150 150 0 1 0 -300 0").isEmpty)
        #expect(reasons("Draw a 300x200 ellipse on the canvas", "M 250 200 C 250 67 550 67 550 200 C 550 333 250 333 250 200").isEmpty)
        #expect(reasons("Draw a 300x200 ellipse on the canvas", "M 250 200 A 150 150 0 1 1 550 200 A 150 150 0 1 1 250 200") == ["missing-size"])
        // Half of the circle is half as high.
        #expect(reasons("Draw a 300x150 arch on the canvas", "M 250 200 A 150 150 0 0 1 550 200").isEmpty)
        #expect(reasons("Draw a 300x300 circle on the canvas", "M 250 200 A 150 150 0 0 1 550 200") == ["missing-size"])
    }

    @Test func pathDataExtentFollowsEveryCommandForm() throws {
        func extent(_ data: String) -> [Double]? { PlanScore.bounds(ofPathData: data).map { [$0.width, $0.height] } }
        #expect(extent("M10 10 L 60 10 60 35") == [50, 25])
        #expect(extent("m 10,10 l 50,0 0,25 z") == [50, 25])
        #expect(extent("M0 0 H 40 V 30 h -10 v -5") == [40, 30])
        // A curve reaches three quarters of the way to control points level with each other; the smooth forms mirror
        // the control point before them.
        #expect(extent("M 0 0 C 10 90 20 90 30 0 S 50 -90 60 0") == [60, 135])
        #expect(extent("M 0 0 Q 50 80 100 0 T 200 0") == [200, 80])
        #expect(extent("M 0 0 C 0 40 60 40 60 0") == [60, 30])
        // A quarter circle stays within its ends; the other three quarters of it do not.
        #expect(near(extent("M 10 0 A 10 10 0 0 1 20 10"), [10, 10]))
        #expect(near(extent("M 10 0 A 10 10 0 1 0 20 10"), [20, 20]))
        // Radii too short to join the ends grow until they do: half a circle over the chord.
        #expect(near(extent("M 0 0 A 1 1 0 0 1 20 0"), [20, 10]))
        // An ellipse turned by a right angle swaps its width and height.
        #expect(near(extent("M 0 0 A 30 10 90 1 1 0 0.001 Z"), [20, 60], within: 0.01))
        #expect(near(extent("M0 0a5 5 0 015 5"), [5, 5]), "arc flags may touch the number after them")
        #expect(extent("M 5 5 l 10 0 M 50 50 l 0 20") == [45, 65])
        #expect(extent("1,2 3,4,0.5; 11,22") == [10, 20])
        #expect(extent("M1e1 0 L 2.5e1 .5") == [15, 0.5])
        #expect(extent("M-5-5L5,5") == [10, 10])
        #expect(extent("") == nil && extent("{outline}") == nil)
        let box = try #require(PlanScore.bounds(ofPathData: "M 30 40 h 20 v -10"))
        #expect(box == ScreenRect(x: 30, y: 30, width: 20, height: 10))
    }

    func near(_ a: [Double]?, _ b: [Double], within tolerance: Double = 1e-6) -> Bool {
        guard let a, a.count == b.count else { return false }
        return zip(a, b).allSatisfy { abs($0 - $1) <= tolerance }
    }

    @Test func dataThatLivesInAnInputIsNotExpectedInTheProgram() throws {
        let goal = "In Sheets, create a 12x30 table from the supplied rows with the header \"Item\""
        let program = try PlanDSL.parse("1 click e21 -> changed e20\n2 paste \"{rows}\" -> contains e20 \"Item\"\ndone: contains e20 \"Item\"")
        #expect(Set(PlanScore.assess(program, goal: goal, observation: "app: Sheets").reasons) == ["missing-size", "missing-name"])
        let withInput = PlanScore.assess(program, goal: goal, observation: "app: Sheets", inputs: ["rows = Item\\tQty\\tPrice… (30 lines)"])
        #expect(withInput.admissible, "\(withInput.reasons)")
        // An input the program never uses covers nothing.
        let unused = try PlanDSL.parse("1 click e21\ndone: exists e21")
        #expect(Set(PlanScore.assess(unused, goal: goal, observation: "app: Sheets", inputs: ["rows = Item\\tQty"]).reasons) == ["missing-size", "missing-name"])
        // Only what the preview shows counts for names: the data may not hold a name it does not show.
        #expect(PlanScore.assess(program, goal: goal, observation: "app: Sheets", inputs: ["rows = 1\\t2\\t3…"]).reasons == ["missing-name"])
        #expect(PlanScore.inputName("{rows}: 30 lines") == "rows" && PlanScore.inputName("- path_data = M 0 0") == "path_data")
    }

    @Test func anInputCoversOnlyWhatItsOwnDataCanHold() throws {
        // The caption is typed; the canvas is never resized.
        let resize = "Resize the canvas to 800x600 and type the supplied caption"
        let typed = try PlanDSL.parse("1 type \"{caption}\"\ndone: exists e9")
        #expect(PlanScore.assess(typed, goal: resize, observation: Self.canvas, inputs: ["caption = Hello world"]).reasons == ["missing-size"])
        let pasted = try PlanDSL.parse("1 paste \"{caption}\"\ndone: exists e9")
        #expect(PlanScore.assess(pasted, goal: resize, observation: Self.canvas, inputs: ["caption = Hello world"]).reasons == ["missing-size"])
        // A table or a figure that comes as an input has its size in the data.
        let table = try PlanDSL.parse("1 click e21\n2 type \"{rows}\"\ndone: exists e21")
        #expect(PlanScore.assess(table, goal: "Fill a 12x30 table with the supplied rows", observation: Self.sheet, inputs: ["rows = a\tb\tc… (30 lines)"]).admissible)
        let figure = try PlanDSL.parse("1 draw e9 \"{outline}\" -> changed e9\ndone: check \"Is the outline drawn?\"")
        #expect(PlanScore.assess(figure, goal: "Draw the supplied 300x200 outline", observation: Self.canvas, inputs: ["outline = M 0 0 L 5 5… (40 points)"]).admissible)

        // What an entry says about the value (its name, its count) is not something the program enters.
        let brush = "Set the brush size to 30 px and draw the supplied outline"
        #expect(PlanScore.assess(figure, goal: brush, observation: Self.canvas, inputs: ["outline = M 0 0 L 5 5… (30 points)"]).reasons == ["missing-number"])
        #expect(PlanScore.assess(figure, goal: brush, observation: Self.canvas, inputs: ["outline = M 0 0 L 5 5… (31 points)"]).reasons == ["missing-number"])
        let named = PlanScore.assess(figure, goal: "Draw the supplied figure and name the layer \"outline\"", observation: Self.canvas, inputs: ["outline = M 0 0 L 5 5…"])
        #expect(named.reasons == ["missing-name"])
        #expect(PlanScore.inputValue("rows = Item\tQty… (120 lines)") == "Item\tQty…")
        #expect(PlanScore.inputValue("- {title}: Q3 (draft)") == "Q3 (draft)" && PlanScore.inputValue("") == "")
    }

    @Test func aNumberCheckedInATableMustComeFromTheGoalTheScreenOrAnInput() throws {
        let program = try PlanDSL.parse("1 click e21\n2 paste \"{rows}\"\ndone: contains e20 \"4711\"")
        func selfComputed(_ inputs: [String]) -> Double? {
            PlanScore.assess(program, goal: "Fill the table with the supplied rows", observation: Self.sheet, inputs: inputs).components["self-computed"]
        }
        #expect(selfComputed([]) == 10, "a number from nowhere is the model's own arithmetic")
        #expect(selfComputed(["rows = Item\t4711…"]) == nil)
        let marked = try PlanDSL.parse("1 click e21\ndone: contains mark\"the grid\" \"x\"")
        #expect(PlanScore.usesVisualJudge(marked))
    }

    // MARK: What a program executes

    @Test func executedTextCoversPastedAndDrawnDataAndTheWindowsItActsOn() throws {
        let program = Program(steps: [
            Step(id: 1, action: .paste, target: Target(ref: "e21"), text: "Item\tQty\nApples\t3"),
            Step(id: 2, action: .draw, target: Target(ref: "w1"), text: "M 0 0 H 640 V 480 H 0 Z", options: ["box": "0,0,640,480", "pressure": "taper"]),
            Step(id: 3, action: .type, text: "Pears\t5\n"),
        ])
        let text = PlanScore.executedText(program, observation: Self.sheet)
        for part in ["apples\t3", "m 0 0 h 640 v 480 h 0 z", "box=0,0,640,480", "pressure=taper", "pears\t5", "axcell \"a1\"", "window w1 \"untitled\""] {
            #expect(text.contains(part), "\(part)")
        }
        // So a pasted table covers the names the goal quotes, and a drawn frame the size it gives.
        let goal = "Enter \"Apples\" and \"Pears\" into the table and sketch a 640x480 frame"
        #expect(PlanScore.assess(program, goal: goal, observation: Self.sheet).reasons.isEmpty)
    }

    @Test func aStepCountsOnceWhateverItCarries() throws {
        let goal = "Draw a spiral on the canvas"
        let longPath = "M 50 50 " + (1...400).map { "L \($0 % 100) \(($0 * 7) % 100)" }.joined(separator: " ")
        let rows = (1...200).map { "row \($0)\tvalue \($0)" }.joined(separator: "\n")
        let draw = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e5")), Step(id: 2, action: .draw, target: Target(ref: "e9"), text: longPath)],
                           doneWhen: .check("Is there a spiral?"))
        let short = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e5")), Step(id: 2, action: .draw, target: Target(ref: "e9"), text: "M 0 0 L 9 9")],
                            doneWhen: .check("Is there a spiral?"))
        let a = PlanScore.assess(draw, goal: goal, observation: Self.canvas), b = PlanScore.assess(short, goal: goal, observation: Self.canvas)
        #expect(a.components == ["steps": 2] && a.score == b.score && a.isClean)
        let paste = Program(steps: [Step(id: 1, action: .click, target: Target(ref: "e21")), Step(id: 2, action: .paste, text: rows)],
                            doneWhen: .contains(Target(ref: "e20"), "row 200"))
        #expect(PlanScore.assess(paste, goal: "Fill the table", observation: Self.sheet).components == ["steps": 2])
        // One draw step beats the same figure spread over a step per stroke.
        let perStroke = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e5"))]
                                + (2...9).map { Step(id: $0, action: .draw, target: Target(ref: "e9"), text: "M 0 \($0) L 9 \($0)") },
                                doneWhen: .check("Is there a spiral?"))
        #expect(PlanScore.select([perStroke, draw], goal: goal, observation: Self.canvas).best == draw)
    }

    @Test func typingIntoASelectedCellIsNotTypingIntoNothing() throws {
        let typed = try PlanDSL.parse("1 type e21 \"Item\\tQty\\n\"\ndone: contains e20 \"Item\"")
        #expect(PlanScore.assess(typed, goal: "Enter the header", observation: Self.sheet).components["typing-into-non-text"] == nil)
        let intoTable = try PlanDSL.parse("1 type e20 \"Item\"\ndone: contains e20 \"Item\"")
        #expect(PlanScore.assess(intoTable, goal: "Enter the header", observation: Self.sheet).components["typing-into-non-text"] == 5)
    }

    @Test func settingAColourWellIsNotTypingIntoNothing() throws {
        let observation = """
            app: Editor (com.example.editor) toolkit: appkit language: en
            window w1 "Untitled" focused main
              e12 AXColorWell "Text colour" @10,40 40×20
              e14 AXTextArea value="Hello" @60,40 600×400
            """
        let set = try PlanDSL.parse("1 set e12 \"#FF0000\"\ndone: color e14 \"#FF0000\"")
        let a = PlanScore.assess(set, goal: "Make the text #FF0000", observation: observation)
        #expect(a.components["typing-into-non-text"] == nil && a.isClean, "\(a.components)")
        let typed = try PlanDSL.parse("1 type e12 \"#FF0000\"\ndone: color e14 \"#FF0000\"")
        #expect(PlanScore.assess(typed, goal: "Make the text #FF0000", observation: observation).components["typing-into-non-text"] == 5)
    }

    // MARK: Refs

    static let table = """
        app: Sheets (com.example.sheets) toolkit: appkit language: en
        window w1 "Untitled" focused main with sheet e60 "Export" in front (listed first; the rest of the window takes no input until it closes)
          e20 AXTable "Table 1" 4 rows × 6 columns @300,200 600×300
            e30 AXRow 1: e21"A1"="Item" e22"B1" e23"C1"..e26"F1" empty
            rows 2-4 empty: first cells e31 e37 e43 (6 cells per row, refs in column order)
          e9 AXButton "OK" @10,10 80×20
          e50 AXStaticText "say \\"e77\\" e78 now" @10,40 80×20
        window w2 "Inspector"
        """

    @Test(arguments: [
        "1 click e21", "1 click e24", "1 click e26", "1 click e40", "1 click e48", "1 press e60", "1 drag e21 e9",
        "1 click w1@(0.5,0.5)", "1 click e9@(0.1,0.1)", "1 press w2", "1 press e9 -> gone e60",
        "1 press e9\non exists e60 : press e9", "1 press e9\ndone: contains e20 \"Item\" and focused e21",
    ])
    func aRefTheObservationShowsIsAdmitted(_ text: String) throws {
        let p = try PlanDSL.parse(text)
        #expect(!PlanScore.gaps(p, goal: "Fill the table", observation: Self.table).contains { $0.reason == "unknown-ref" })
    }

    @Test(arguments: [
        ("1 click e99", "e99"), ("1 click e27", "e27"), ("1 click e49", "e49"), ("1 drag e21 e98", "e98"),
        ("1 click e97@(0.5,0.5)", "e97"), ("1 click w3@(0.5,0.5)", "w3"), ("1 press w4", "w4"),
        ("1 press e9 -> exists e96", "e96"), ("1 press e9\non exists e95 : press e9", "e95"),
        ("1 press e9\non window \"Replace\" : press e94", "e94"), ("1 press e9\ndone: contains e93 \"Item\"", "e93"),
        ("1 press e9\ndone: exists e9 and style e92 \"Item\" bold", "e92"), ("1 press e9 -> changed e91", "e91"),
        ("1 click e77", "e77"), ("1 click e78", "e78"), ("1 click e2", "e2"), ("1 click e99\nnext: fill the rows", "e99"),
    ])
    func aRefTheObservationDoesNotShowIsAGap(_ text: String, _ ref: String) throws {
        let p = try PlanDSL.parse(text)
        #expect(PlanScore.gaps(p, goal: "Fill the table", observation: Self.table).filter { $0.reason == "unknown-ref" } == [.unknownRef(ref)])
        #expect(!PlanScore.assess(p, goal: "Fill the table", observation: Self.table).admissible)
    }

    @Test func aRefIsToldOnceAndOnlyAgainstAWholeObservation() throws {
        let twice = try PlanDSL.parse("1 click e99 -> exists e99\n2 click e98\ndone: exists e99")
        #expect(PlanScore.gaps(twice, goal: "Fill the table", observation: Self.table) == [.unknownRef("e99"), .unknownRef("e98")])
        #expect(PlanScore.gaps(twice, goal: "Fill the table", observation: "app: Sheets\nwindows: none (the app is running and has no open window)")
                == [.unknownRef("e99"), .unknownRef("e98")])
        // Without its window headers an observation does not tell which refs exist.
        for fragment in ["", " \n", "app: Sheets", "e36 AXStaticText value=\"0\""] {
            #expect(PlanScore.gaps(twice, goal: "Fill the table", observation: fragment).isEmpty)
        }
        // A list of first cells cut short leaves out rows it does not tell: the refs after its first cell may be theirs.
        let cut = Self.table.replacingOccurrences(of: "first cells e31 e37 e43 (6", with: "first cells e31 e37 … (6")
        #expect(PlanScore.gaps(try PlanDSL.parse("1 click e300"), goal: "Fill the table", observation: cut).isEmpty)
        // Without the number of cells per row, the table's columns tell how many refs follow each first cell.
        let bare = Self.table.replacingOccurrences(of: " (6 cells per row, refs in column order)", with: "")
        #expect(PlanScore.gaps(try PlanDSL.parse("1 click e42"), goal: "Fill the table", observation: bare).isEmpty)
        #expect(PlanScore.gaps(try PlanDSL.parse("1 click e49"), goal: "Fill the table", observation: bare) == [.unknownRef("e49")])
    }

    // MARK: One account of admission

    @Test func reasonsAndGapsAreTheSameFindings() throws {
        let goal = "Name the layer \"Logo\", set its size to 640×480 at 12 pt in #3A7BD5 and export it to /tmp/out/logo.png"
        let draft = try PlanDSL.parse("1 menu \"File › Export…\"\n2 type \"/tmp/out/LOGO.png\"\ndone: check \"exported?\"")
        let gaps = PlanScore.gaps(draft, goal: goal, observation: "app: Editor", visualUnavailable: true)
        #expect(gaps == [.name("Logo"), .colour("#3A7BD5"), .size(["640", "480"]), .number("12", unit: "pt"), .visualUnavailable])
        let a = PlanScore.assess(draft, goal: goal, observation: "app: Editor", visualUnavailable: true)
        #expect(a.gaps == gaps && a.reasons == gaps.map(\.reason) && !a.admissible)
        #expect(a.reasons == ["missing-name", "missing-colour", "missing-size", "missing-number", "visual-unavailable"])
        // A program that stops at an unseen screen owes none of the goal yet, but still cannot use what is unavailable.
        let partial = try PlanDSL.parse("1 click mark\"export icon\"\nnext: choose the format")
        #expect(PlanScore.gaps(partial, goal: goal, observation: "app: Editor", visualUnavailable: true) == [.visualUnavailable])
        #expect(PlanScore.gaps(partial, goal: goal, observation: "app: Editor").isEmpty)
    }

    @Test func drawingOrPastingAfterASavingProcedureLeavesTheFileStale() throws {
        let goal = "Draw a circle and save the picture as /tmp/out/circle.png"
        let contract = GoalContract.derive(goal: goal, criterion: nil)
        for change in ["draw e9 \"M 10 50 A 40 40 0 1 1 90 50 A 40 40 0 1 1 10 50\"", "paste \"caption\""] {
            let stale = try PlanDSL.parse("1 call \"Save the picture as /tmp/out/circle.png\"\n2 \(change)\ndone: file \"/tmp/out/circle.png\"")
            #expect(PlanScore.gaps(stale, goal: goal, observation: Self.canvas, contract: contract) == [.savesBeforeChange(step: 1)])
            let fresh = try PlanDSL.parse("1 \(change)\n2 call \"Save the picture as /tmp/out/circle.png\"\ndone: file \"/tmp/out/circle.png\"")
            #expect(PlanScore.gaps(fresh, goal: goal, observation: Self.canvas, contract: contract).isEmpty)
        }
    }
}
