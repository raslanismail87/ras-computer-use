import Foundation
import Testing
@testable import RCUCore

@Suite struct GoalTextTests {
    static let replaceGoal = "Replace the document's text with two lines: 'Quarterly report' and 'Revenue grew 12 percent.' Then make the first line bold, centred and 24 points."

    @Test func singleQuotesQuoteButApostrophesDoNot() {
        #expect(PlanScore.goalQuotes(Self.replaceGoal) == ["Quarterly report", "Revenue grew 12 percent."])
        #expect(PlanScore.goalQuotes("Don't touch the user's files; type \"Hello\" and 'World'") == ["Hello", "World"])
        #expect(PlanScore.goalQuotes("It's Ada's turn") == [])
    }

    @Test func aDraftThatMistypesSingleQuotedGoalTextIsSentBack() throws {
        let obs = "app: TextEdit\nwindow w1 \"Notes\" focused\n  e18 AXTextArea value=\"Draft notes\""
        let typo = try PlanDSL.parse("1 set e18 \"Quarterlyly report\\nRevenue grew 12 percent.\"\n2 select e18 \"Quarterlyly report\"\n3 press e22\ndone: style e18 \"Quarterlyly report\" bold,centered,24pt")
        #expect(PlanScore.gaps(typo, goal: Self.replaceGoal, observation: obs).contains(.name("Quarterly report")))
        let right = try PlanDSL.parse("1 set e18 \"Quarterly report\\nRevenue grew 12 percent.\"\n2 select e18 \"Quarterly report\"\n3 press e22\ndone: style e18 \"Quarterly report\" bold,centered,24pt")
        #expect(!PlanScore.gaps(right, goal: Self.replaceGoal, observation: obs).contains { if case .name = $0 { return true }; return false })
    }

    @Test func aReplacedTextMustBeExactlyTheNewLines() {
        #expect(GoalContract.replacementLines(in: Self.replaceGoal) == ["Quarterly report", "Revenue grew 12 percent."])
        #expect(GoalContract.derive(goal: Self.replaceGoal, criterion: nil).replacement == ["Quarterly report", "Revenue grew 12 percent."])
        #expect(GoalContract.replacementLines(in: "Replace the text \"foo\" with \"bar\"") == nil, "a find-and-replace of part of the text")
        #expect(GoalContract.replacementLines(in: "Replace \"foo\" with \"bar\" in the note") == nil)
        #expect(GoalContract.replacementLines(in: "Replace the content of the note with \"Done\".") == ["Done"])
        #expect(GoalContract.replacementLines(in: "Type 'Hello' into the note") == nil)

        func area(_ value: String, focused: Bool = true) -> Snapshot {
            snap([UIElement(ref: "e18", role: "AXTextArea", value: value, focused: focused, depth: 1, windowRef: "w1")])
        }
        let lines = ["Quarterly report", "Revenue grew 12 percent."]
        #expect(TaskEngine.replacementMissing(lines, in: area("Quarterly report\nRevenue grew 12 percent.\n")) == nil)
        #expect(TaskEngine.replacementMissing(lines, in: area("Quarterly report\nRevenue grew 12 percent.Draft notes")) == "Quarterly report\nRevenue grew 12 percent.Draft notes")
        #expect(TaskEngine.replacementMissing(lines, in: area("Quarterlyly report\nRevenue grew 12 percent.")) != nil)
    }

    @Test func formattingOneLineLeavesTheOtherLinesItEntersUnformatted() {
        #expect(GoalContract.unformattedLines(in: Self.replaceGoal) == ["Revenue grew 12 percent.": ["!bold", "!centered"]])
        let note = "Make a new TextEdit document whose first line is 'Agenda' and second line is 'Budget review', bold only the first line, and save it as rich text to /tmp/notes.rtf"
        #expect(GoalContract.unformattedLines(in: note) == ["Budget review": ["!bold"]])
        #expect(GoalContract.unformattedLines(in: "Type 'Hello' and 'World', then make 'Hello' italic and underlined") == ["World": ["!italic", "!underline"]])
        #expect(GoalContract.unformattedLines(in: "Write 'Title' and 'Body text', then make the last line bold") == ["Title": ["!bold"]])
        // Nothing is left alone when the formatting names all of the text, several lines, no line, or only a size.
        #expect(GoalContract.unformattedLines(in: "Type 'Hello' and 'World', then make everything bold") == nil)
        #expect(GoalContract.unformattedLines(in: "Type 'Hello' and 'World', make the first line bold and the second line italic") == nil)
        #expect(GoalContract.unformattedLines(in: "Type 'Hello' and 'World' in bold") == nil)
        #expect(GoalContract.unformattedLines(in: "Type 'Hello' and 'World', then make the first line 24 points") == nil)
        #expect(GoalContract.unformattedLines(in: "Type 'Hello', then make the first line bold") == nil)
        #expect(GoalContract.unformattedLines(in: "Type 'Hello' and 'World', then make the third line bold") == nil)
    }

    @Test func completionReadsTheOtherLinesWhereThePlanReadsTheFormattedOne() {
        let contract = GoalContract.derive(goal: Self.replaceGoal, criterion: nil)
        let proven = Condition.styled(Target(ref: "e18"), "Quarterly report", ["bold", "centered", "24pt"])
        #expect(TaskEngine.completion(proven, contract: contract)?.parts.contains(.styled(Target(ref: "e18"), "Revenue grew 12 percent.", ["!bold", "!centered"])) == true)
        let byEye = Condition.check("Is the first line bold, centred and 24 points?")
        #expect(TaskEngine.completion(byEye, contract: contract)?.parts.contains { if case .styled = $0 { return true }; return false } == false)
        // Formatting the text had before the run is not spread by it: the line may keep it.
        let wasBold = TaskEngine.completion(proven, contract: contract, styledBefore: TextStyle(bold: true, size: 12, alignment: .left))
        #expect(wasBold?.parts.contains(.styled(Target(ref: "e18"), "Revenue grew 12 percent.", ["!centered"])) == true)
        let wasAll = TaskEngine.completion(proven, contract: contract, styledBefore: TextStyle(bold: true, size: 24, alignment: .center))
        #expect(wasAll?.parts.contains { if case .styled(_, "Revenue grew 12 percent.", _) = $0 { return true }; return false } == false)
        let hint = TaskEngine.unformattedHint("the UI settled without style e18 \"Revenue grew 12 percent.\" !bold,!centered", contract: contract)
        #expect(hint.contains("select that text alone") && hint.contains("bold, centered"))
        #expect(TaskEngine.unformattedHint("the UI settled without style e18 \"Quarterly report\" bold", contract: contract).isEmpty)
        #expect(TextStyle(bold: false, size: 12, alignment: .left).matches(["!bold", "!centered"]))
        #expect(!TextStyle(bold: true, size: 24, alignment: .center).matches(["!bold", "!centered"]))
    }

    @Test func aGoalThatAsksForANewDocumentGetsOne() throws {
        let goal = "Make a new TextEdit document whose first line is 'Agenda' and second line is 'Budget review', bold only the first line, and save it as rich text to /tmp/notes.rtf"
        #expect(PlanScore.asksForNewDocument(goal) && PlanScore.asksForNewDocument("Create a new blank spreadsheet document."))
        #expect(!PlanScore.asksForNewDocument(Self.replaceGoal) && !PlanScore.asksForNewDocument("Open the new report and print it"))
        let obs = "app: TextEdit\nwindow w1 \"Ohne Titel 8\" focused main\n  e18 AXTextArea value=\"Old text\"\n  e22 AXCheckBox \"Fett\"\n  e5 AXButton \"Neues Dokument\""
        let into = try PlanDSL.parse("1 type e18 \"Agenda\\nBudget review\"\n2 select e18 \"Agenda\"\n3 press e22\n4 menu \"Ablage › Sichern unter …\"\n5 set @AXTextField\"Sichern unter\" \"/tmp/notes.rtf\"\n6 press @AXButton\"Sichern\"\ndone: file \"/tmp/notes.rtf\" and style e18 \"Agenda\" bold")
        #expect(PlanScore.gaps(into, goal: goal, observation: obs).contains(.newDocument))
        for first in ["1 menu \"Ablage › Neu\"", "1 key cmd+n", "1 press e5", "1 press @AXButton\"Neues Dokument|New Document\""] {
            let made = try PlanDSL.parse(first + "\n2 type \"Agenda\\nBudget review\"\n3 select @AXTextArea \"Agenda\"\n4 key cmd+b\n5 menu \"Ablage › Sichern unter …\"\n6 set @AXTextField\"Sichern unter\" \"/tmp/notes.rtf\"\n7 press @AXButton\"Sichern\"\ndone: file \"/tmp/notes.rtf\" and style @AXTextArea \"Agenda\" bold")
            #expect(!PlanScore.gaps(made, goal: goal, observation: obs).contains(.newDocument), "\(first)")
        }
        // A later round continues in the document an earlier one made.
        #expect(!PlanScore.gaps(into, goal: goal, observation: obs, done: ["menu \"Ablage › Neu\""]).contains(.newDocument))
        #expect(PlanScore.gaps(into, goal: goal, observation: obs, done: ["type e18 \"a new line\""]).contains(.newDocument))
    }

    @Test func aGoalThatReplacesTheTextIsNotMetByTypingBesideIt() throws {
        let obs = "app: TextEdit\nwindow w1 \"Notes\" focused main\n  e18 AXTextArea value=\"Draft notes\"\n  e22 AXCheckBox \"Fett\""
        let tail = "\n3 select e18 \"Quarterly report\"\n4 press e22\ndone: style e18 \"Quarterly report\" bold,centered,24pt"
        func gap(_ head: String) throws -> Int? {
            PlanScore.gaps(try PlanDSL.parse(head + tail), goal: Self.replaceGoal, observation: obs)
                .compactMap { if case .insertsInsteadOfReplacing(let s) = $0 { return s }; return nil }.first
        }
        #expect(try gap("1 click e18\n2 type e18 \"Quarterly report\\nRevenue grew 12 percent.\"") == 2)
        #expect(try gap("1 key cmd+a\n2 type e18 \"Quarterly report\\nRevenue grew 12 percent.\"") == nil)
        #expect(try gap("1 set e18 \"Quarterly report\\nRevenue grew 12 percent.\"\n2 key cmd+up") == nil)
        #expect(try gap("1 key cmd+a\n2 type e18 \"Quarterly report\\n\"\n3 type e18 \"Revenue grew 12 percent.\"".replacingOccurrences(of: "\n3 type", with: "\n9 type")) == nil)
        let hint = TaskEngine.replacementHint("\(TaskEngine.notExactly); it shows \"…\"", contract: GoalContract.derive(goal: Self.replaceGoal, criterion: nil))
        #expect(hint.contains("set T \"Quarterly report\\nRevenue grew 12 percent.\""))
    }

    @Test func aReadoutIsFoundAgainAfterItsNumberGrew() {
        // A calculator after Escape shows one readout; after a calculation the expression appears above the result, both
        // right-aligned, and the result's ref moves on.
        let window = WindowInfo(ref: "w1", title: "Rechner", role: "AXWindow", frame: ScreenRect(x: 1440, y: 520, width: 230, height: 408), isMain: true, isFocused: true)
        let before = snap([el("e34", "AXStaticText", nil, value: "0", frame: ScreenRect(x: 1641, y: 609, width: 19, height: 36))], windows: [window])
        let anchor = Resolver.anchor("e34", in: before)!
        let expression = el("e35", "AXStaticText", nil, value: "1.234×5.678-91", frame: ScreenRect(x: 1505.5, y: 579, width: 154.5, height: 26))
        let result = el("e36", "AXStaticText", nil, value: "7.006.561", frame: ScreenRect(x: 1508, y: 609, width: 152, height: 36))
        let after = snap([expression, result], id: 2, windows: [window])
        #expect(Resolver.locate(anchor, ref: "e34", in: after) == "e36")
        #expect(WaitHub.evaluateElements(.valueEquals(Target(ref: "e34", anchor: anchor), "7006561"), after))
        // Without the row and edge it kept, the two texts are equally far and neither is the readout.
        var moved = result
        moved.frame = ScreenRect(x: 1508, y: 640, width: 152, height: 36)
        #expect(Resolver.locate(anchor, ref: "e34", in: snap([expression, moved], id: 3, windows: [window])) == nil)
    }

    @Test func cellsTypedInOneStepAreLearnedAsTheirParameters() throws {
        let params = ["v1": "7", "v2": "8", "v3": "9"]
        let template = "In the table, enter {v1}, {v2} and {v3} into cells B2, B3 and B4."
        #expect(TaskEngine.namingCells("7\n8\n9\n", params: params, template: template) == "{v1}\n{v2}\n{v3}\n")
        #expect(TaskEngine.namingCells("7\t18\n9", params: params, template: template) == "{v1}\t18\n{v3}")
        let p = try PlanDSL.parse("1 click e177\n2 type \"7\\n8\\n9\\n\"\ndone: contains e98 \"9\"")
        #expect(TaskEngine.literalParameterValues(p, params: params, template: template) == ["v1", "v2", "v3"])
        var learned = p
        learned.steps = p.steps.map { TaskEngine.namingValues($0, params: params, template: template) }
        #expect(learned.steps[1].text == "{v1}\n{v2}\n{v3}\n")
        #expect(TaskEngine.literalParameterValues(learned, params: params, template: template).isEmpty)
        // A value inside a longer number is no use of it, and placeholders are no values.
        let other = try PlanDSL.parse("1 type \"78\\n{v1}1\"")
        #expect(TaskEngine.literalParameterValues(other, params: params, template: template).isEmpty)
    }

    @Test func aReplaceDialogNamesTheRunsOwnFileByNameAndFolder() {
        let text = "„notes-1.rtf“ existiert bereits. Möchtest du das Objekt ersetzen? Es existiert bereits eine Datei mit demselben Namen im Ordner „out“."
        #expect(TaskEngine.namesFileAndFolder(text, "/tmp/exports/out/notes-1.rtf"))
        #expect(!TaskEngine.namesFileAndFolder(text, "/tmp/exports/other/notes-1.rtf"))
        #expect(!TaskEngine.namesFileAndFolder("„notes-1.rtf“ already exists. Replace it without asking?", "/tmp/exports/out/notes-1.rtf"))
        #expect(!TaskEngine.namesFileAndFolder("„notes-2.rtf“ existiert bereits im Ordner „out“.", "/tmp/exports/out/notes-1.rtf"))
    }

    @Test func aCalculationTheGoalDoesNotQuoteIsNoValue() {
        #expect(SkillMemory.extract(template: "What is {a} times {b}?", goal: "What is 12 times 34?") == ["a": "12", "b": "34"])
        #expect(SkillMemory.extract(template: "What is {a} times {b}?", goal: "What is 1234 times 5678 minus 91?") == nil)
        #expect(SkillMemory.extract(template: "What is {a} times {b}?", goal: "What is 1234 times 5678 - 91?") == nil)
        #expect(SkillMemory.extract(template: "Open the log of {day}", goal: "Open the log of 2026-12-02") == ["day": "2026-12-02"])
        #expect(SkillMemory.extract(template: "Export it to {path}", goal: "Export it to /tmp/a-1-2.csv") == ["path": "/tmp/a-1-2.csv"])
        #expect(SkillMemory.extract(template: "Name the layer {name}", goal: "Name the layer 2024 summary") == ["name": "2024 summary"])
        #expect(SkillMemory.extract(template: "Type {text}", goal: "Type \"3 + 4\"") == ["text": "\"3 + 4\""], "a quoted value is what it says")
    }

    @Test func aLearnedValueEqualToAParameterBecomesThatParameter() throws {
        let p = try PlanDSL.parse("param size = 25\n1 focus e93\n2 key cmd+a\n3 type \"25\"\n4 key return -> value e93 \"25\"\ndone: value e93 \"25\" and value e94 \"1\"")
        let template = "Change the brush size to {size} pixels."
        let steps = p.steps.map { TaskEngine.namingValues($0, params: p.params, template: template) }
        #expect(steps[2].text == "{size}" && steps[3].expect == .valueEquals(Target(ref: "e93"), "{size}"))
        #expect(steps[1].text == "cmd+a", "a key is no value")
        let done = p.doneWhen.map { TaskEngine.namingValues($0, params: p.params, template: template) }
        #expect(done == .all([.valueEquals(Target(ref: "e93"), "{size}"), .valueEquals(Target(ref: "e94"), "1")]))
        // A value two parameters share is ambiguous and stays as recorded.
        #expect(TaskEngine.parameter(for: "5", params: ["a": "5", "b": "5"], template: "{a} by {b}") == nil)
        #expect(TaskEngine.parameter(for: "5", params: ["a": "5"], template: "no placeholder") == nil)
    }
}
