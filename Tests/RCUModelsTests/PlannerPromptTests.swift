import Foundation
import Testing
@testable import RCUModels
@testable import RCUCore

@Suite struct PlannerPromptTests {
    static let editor = """
        app: TextEdit (com.apple.TextEdit) toolkit: appkit language: en
        window w1 "Untitled" focused main
          e9 AXTextArea value="Agenda" id=First Text View [focused]
        menu:
          Format › Font › Bold (cmd+b)
        """
    static let sheet = """
        app: Sheets (com.example.sheets) toolkit: appkit language: en
        window w1 "Untitled" focused main
          e20 AXTable "Table 1" @300,200 600×300
            e21 AXCell "A1" @300,200 100×20
        """

    func request(_ goal: String, _ observation: String = editor, procedures: [String] = [], inputs: [String] = []) -> PlanRequest {
        PlanRequest(goal: goal, observation: observation, sessionId: "s", procedures: procedures, inputs: inputs)
    }

    @Test func everyRequestStartsWithTheSameCoreByteForByte() {
        let requests = [
            request("Make the title bold"),
            request("Fill the table", Self.sheet, inputs: ["rows = a\tb"]),
            request("Draw a star", "app: Sketch (com.example.sketch) toolkit: qt language: de\nwindow w1 \"x\""),
            request("Rename a.txt", "app: Finder (com.apple.finder) toolkit: appkit language: de", procedures: ["Rename {a} to {b}"]),
        ]
        let prompts = requests.map(PlannerPrompt.system(for:))
        #expect(Set(prompts).count == prompts.count, "what follows the core differs")
        for prompt in prompts {
            #expect(prompt.hasPrefix(PlannerPrompt.core + "\n"), "a cached prefix must not change with the request")
        }
        // The same request always gets the same prompt, so the rounds of one task share the whole system message.
        #expect(PlannerPrompt.system(for: requests[1]) == PlannerPrompt.system(for: requests[1]))
    }

    @Test func rulePacksFollowWhatTheObservationAndTheGoalShow() {
        func packs(_ goal: String, _ observation: String = Self.editor, procedures: [String] = [], inputs: [String] = []) -> [String] {
            PlannerPrompt.packNames(for: request(goal, observation, procedures: procedures, inputs: inputs))
        }
        #expect(packs("Make the title bold") == ["text"])
        #expect(packs("Make the title bold and save the document as /tmp/out/a.rtf") == ["text", "files"])
        #expect(packs("Save it as plain text to /tmp/out/a.txt") == ["text", "plain-text", "files"])
        #expect(packs("Set the text colour to #3A7BD5") == ["text", "colour"])
        #expect(packs("Enter the numbers", Self.sheet) == ["tables"])
        #expect(packs("Add a row to the table", "app: Notes") == ["tables"])
        // A table whose cells the observation does not list is still a table.
        #expect(packs("Enter Item and Qty starting at A1", "app: Sheets\nwindow w1 \"Untitled\"\n  e20 AXTable \"Table 1\" @300,200 600×300") == ["tables"])
        #expect(packs("Draw a house", "app: Sketch (com.example.sketch) toolkit: qt language: en") == ["toolkit", "drawing"])
        #expect(packs("Tidy up", "app: Sketch\nwindow w1 \"x\"\n  e9 AXGroup \"Stage\" @0,0 800×600 [canvas]") == ["drawing"])
        for goal in ["Circle the total in red", "Sign the form with a squiggle", "Add an arrow pointing at the chart", "Trace the outline of the logo",
                     "Annotate the screenshot", "Zeichne einen Kreis", "Dessine un cercle"] {
            #expect(packs(goal, "app: Preview") == ["drawing"], "\(goal)")
        }
        // Words that only look like drawing or tables: a drawer, signing in, lines of text.
        for goal in ["Sign in to the account", "Close the drawer", "Press the arrow keys", "Schreibe zwei Zeilen Text"] {
            #expect(packs(goal, "app: Tool") == [], "\(goal)")
        }
        #expect(packs("Read the page", "app: Safari (com.apple.Safari) toolkit: appkit language: en content: web page") == ["web"])
        #expect(packs("Move a.txt into Old", "app: Finder (com.apple.finder) toolkit: appkit language: de") == ["lists", "finder"])
        #expect(packs("Work out 2+2", "app: Rechner\n" + (0...9).map { "  e\($0) AXButton \"\($0)\" [press]" }.joined(separator: "\n")) == ["keypad"])
        #expect(packs("Add Ada", "app: Contacts", procedures: ["Create a contact named {name}"]) == ["procedures"])
        #expect(packs("Enter the rows", Self.sheet, inputs: ["rows = Item\tQty…"]) == ["inputs", "tables"])
        #expect(packs("Click OK", "app: Tool") == [])
        // A goal that asks what the app shows is answered from the observation before anything is changed.
        #expect(packs("Find the Script Console panel and report where it is. Do not type anything.", "app: Tool") == ["question"])
        #expect(packs("What is the total?", "app: Tool") == ["question"])
        #expect(packs("Save the quarterly report", "app: Tool") == ["files"], "a report as a noun asks nothing")
        // Every pack can be reached, and the full prompt holds each of them.
        #expect(PlannerPrompt.packs.allSatisfy { PlannerPrompt.everything.contains($0.rules) })
        #expect(Set(PlannerPrompt.packs.map(\.name)).count == PlannerPrompt.packs.count)
    }

    @Test func examplesAreTheOneOrTwoThatFit() {
        func examples(_ goal: String, _ observation: String = Self.editor, procedures: [String] = []) -> [String] {
            PlannerPrompt.exampleNames(for: request(goal, observation, procedures: procedures))
        }
        #expect(examples("Make the title bold") == ["text"])
        #expect(examples("Enter the numbers", Self.sheet) == ["tables"])
        #expect(examples("Draw a chart of the table", Self.sheet) == ["drawing", "tables"])
        #expect(examples("Click OK", "app: Tool") == ["text"], "one example always shows the format")
        // A table without cell elements may be a list of messages or files: it does not take an example's place.
        let list = "app: Mail\nwindow w1 \"Inbox\"\n  e20 AXTable \"Messages\"\n  e30 AXTextArea value=\"\""
        #expect(examples("Reply to the first message", list) == ["text"])
        #expect(examples("Add a row to the table", list) == ["tables", "text"])
        #expect(examples("Draw the table in the document", Self.sheet + "\n  e30 AXTextArea value=\"\"", procedures: ["Do {x}"]).count == PlannerPrompt.maxExamples)
        let prompt = PlannerPrompt.system(for: request("Make the title bold"))
        #expect(prompt.components(separatedBy: "\nExample").count - 1 == 1)
        #expect(ModelPlanner.system.components(separatedBy: "\nExample").count - 1 == PlannerPrompt.examples.count)
    }

    @Test func theCoreTeachesThePlanLanguageAsSpecified() {
        let core = PlannerPrompt.core
        for line in [
            #"draw T "<data>" [key=value ...] [with <mods>]"#,
            #"paste [T] "text"        one paste for any amount of text; tab-separated columns and line-separated rows fill a table"#,
            "from the selected cell. The pasteboard is put back afterwards.",
            #"\t and \n inside the text are the real Tab and Return keys"#,
            "(next cell / commit and next row)",
            "so one type step can fill several cells",
            "keydown <key>  /  keyup <key>     hold a key or modifier across steps",
            #"click | dclick | rclick | drag | scroll | draw ... with <mods>     e.g. "click e5 with shift", "drag e3 e9 with option+cmd""#,
            "scroll T <dy> [<dx>]    optional horizontal amount",
            #"bare window refs are targets: "draw w1 ...", "click w1" (the window's centre)"#,
            #"contains T "text""#,
            "the target or anything inside it (a table's cells, a list's rows) shows the text",
        ] {
            #expect(core.contains(line), "\(line)")
        }
        // How a figure is written is in every prompt: a goal can ask for one in words no trigger list foresees.
        for line in [
            "Strokes inside target T (an element, or a window ref such as w1). One input batch, however many strokes.",
            "data: SVG path data (M L H V C S Q T A Z, absolute and relative; each subpath is one stroke), or a point list",
            #""x,y x,y ...; x,y ..." where ";" starts a new stroke and an optional third number per point is pen pressure 0-1."#,
            "Coordinates live in a box (default 0 0 100 100) that is mapped into T's frame keeping proportions and centred.",
            "options: box=minx,miny,width,height   the coordinate box of the data",
            "fit=stretch                  map the box onto the whole frame instead of keeping proportions",
            "pressure=taper | pressure=<0..1>   draw as a pen (taper = light at both ends); default is the plain pointer",
            "speed=<points per second>    fastest pointer travel (default 2400)",
        ] {
            #expect(core.contains(line), "\(line)")
        }
        #expect(PlannerPrompt.system(for: request("Mets une croix sur la carte", "app: Tool")).contains("data: SVG path data"))
        // The advice on how to go about a drawing is paid for only where one is likely, and the syntax is not said twice.
        let drawing = PlannerPrompt.system(for: request("Draw a house", "app: Sketch"))
        #expect(drawing.contains("set the tool, colour and size through the app's controls first"))
        #expect(!core.contains("set the tool, colour and size"))
        #expect(drawing.components(separatedBy: "Strokes inside target T").count == 2)
    }

    @Test func tablesAreFilledInBulkAndTheCellByCellRecipeIsGone() {
        let everything = ModelPlanner.system
        #expect(!everything.contains("Return already moves to the cell below"))
        #expect(!everything.contains("type the next\n      value right after it"))
        let tables = PlannerPrompt.system(for: request("Enter the numbers", Self.sheet))
        #expect(tables.contains("never one step per cell") && tables.contains(#"paste "a\tb\nc\td""#))
        #expect(tables.contains(#"Verify with contains T "text""#))
        #expect(tables.contains(#"paste "Item\tQty\nApples\t3\nPears\t5" -> contains e20 "Pears""#))
    }

    @Test func inputsAreListedByNameAndUsedByReference() {
        let r = request("Fill the table with the supplied rows", Self.sheet, inputs: ["rows = Item\tQty… (120 lines)", "title = Q3"])
        let user = PlannerPrompt.user(for: r)
        #expect(user.contains("<inputs>\n- rows = Item\tQty… (120 lines)\n- title = Q3\n</inputs>"))
        #expect(user.hasSuffix("Return only the program."))
        #expect(PlannerPrompt.system(for: r).contains("Never copy, retype or shorten the value"))
        #expect(!PlannerPrompt.user(for: request("Make the title bold")).contains("<inputs>"))
    }

    @Test func aGoalWhoseSubjectIsNotOnScreenIsEscalatedInTheWordsOfTheUnknownRefCorrection() {
        let core = PlannerPrompt.core
        let shared = "and escalate when what the goal acts on is not on screen"
        #expect(core.contains("Use only refs the observation shows (an example's refs are never in it)"))
        #expect(core.contains(shared))
        #expect(core.contains("never open or choose a file or document the goal does not name"))
        #expect(core.contains("Make a new document only for a goal") && core.contains("that asks for new content"))
        #expect(ModelPlanner.words(.unknownRef("e21")).contains(shared), "the correction of a draft says what the rule says")
    }

    @Test func refsOfAnEarlierRoundAreToldToBeFromAnEarlierScreen() throws {
        var r = request("Make the title bold")
        #expect(!PlannerPrompt.user(for: r).contains("earlier screen"), "a first round has no earlier refs")
        r.previous = try PlanDSL.parse("1 click e21\n2 key cmd+b")
        r.failure = "Step 1 (click e21) failed: no element e21."
        let replan = PlannerPrompt.user(for: r)
        #expect(replan.contains("The refs in <previous_program> and <failure> were numbered on an earlier screen and may name other elements now"))
        #expect(replan.contains("look every target up again in the CURRENT observation and use only refs it shows."))
        #expect(replan.hasSuffix("Return only the program."))
        r.failure = nil
        r.continuation = "At step 1 (click e21) the screen was not what the program foresaw: a sheet opened."
        #expect(PlannerPrompt.user(for: r).contains("The refs in <previous_program> and <progress> were numbered on an earlier screen"))
        r.previous = nil
        r.failure = "A remembered procedure failed at step 2 (press e7): not found."
        #expect(PlannerPrompt.user(for: r).contains("The refs in <failure> were numbered on an earlier screen"))
    }

    @Test func aRequestCarriesFarLessPromptThanEverything() {
        let editor = PlannerPrompt.system(for: request("Make the title bold and save the document as /tmp/out/a.rtf"))
        #expect(editor.count < 10_000, "\(editor.count) characters")
        #expect(editor.count * 10 < ModelPlanner.system.count * 6)
    }
}
