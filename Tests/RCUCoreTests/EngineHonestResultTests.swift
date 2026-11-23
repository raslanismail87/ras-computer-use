import Foundation
import Testing
@testable import RCUCore

/// A result claims only what the run proved: a file written before a later change does not hold that change.
@Suite struct EngineHonestResultTests {
    static func canvas(_ d: FakeDesktop, path: String) {
        d.mutate {
            $0.elements = [el("e1", "AXGroup", "Canvas", frame: ScreenRect(x: 100, y: 100, width: 400, height: 300)),
                           el("e2", "AXTextArea", "Notes", value: "")]
            $0.elements[1].focused = true
        }
        d.react = { action, state in
            if case .key(let k) = action, k.key == "s", k.modifiers == [.command] {
                state.write(path)
                return .valueChanged
            }
            return nil
        }
    }

    static func savedThenChanged(_ change: Step) async -> GoalResult {
        let path = "/tmp/rcu-honest-\(UUID().uuidString).png"
        let d = FakeDesktop()
        Self.canvas(d, path: path)
        let program = Program(steps: [Step(id: 1, action: .key, text: "cmd+s", expect: .fileExists(path)), change], doneWhen: .fileExists(path))
        return await TaskEngine(desktop: d, planner: FakePlanner([.success(program)]))
            .run(GoalRequest(app: "Fake", goal: "Draw a circle and save the picture to \(path)"))
    }

    @Test func aDrawingAfterTheSaveIsNotInTheSavedFile() async {
        let r = await Self.savedThenChanged(Step(id: 2, action: .draw, target: Target(ref: "e1"), text: "0,0 10,10"))
        #expect(r.status != .succeeded, "\(r.compactText)")
        #expect(r.summary.contains("written before step 2"), "\(r.summary)")
    }

    @Test func aPasteAfterTheSaveIsNotInTheSavedFile() async {
        let r = await Self.savedThenChanged(Step(id: 2, action: .paste, text: "a caption"))
        #expect(r.status != .succeeded, "\(r.compactText)")
        #expect(r.summary.contains("written before step 2"), "\(r.summary)")
    }

    @Test func aKeyHeldDownChangesTheDocumentUnlessItIsAModifier() {
        #expect(TaskEngine.changesDocument(Step(id: 1, action: .keydown, text: "x")))
        #expect(!TaskEngine.changesDocument(Step(id: 1, action: .keydown, text: "shift")))
        #expect(!TaskEngine.changesDocument(Step(id: 1, action: .keyup, text: "shift")))
    }

    @Test func aStepRepeatedInTheForegroundAfterTheSaveIsNotInTheSavedFile() async {
        let path = "/tmp/rcu-honest-\(UUID().uuidString).png"
        let d = FakeDesktop()
        Self.canvas(d, path: path)
        // The background double click reaches nothing; the same click sent as real input does.
        d.backgroundUncertain = ["click"]
        let program = Program(steps: [Step(id: 1, action: .key, text: "cmd+s", expect: .fileExists(path)),
                                      Step(id: 2, action: .dclick, target: Target(ref: "e1"))], doneWhen: .fileExists(path))
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(program)]))
            .run(GoalRequest(app: "Fake", goal: "Draw a circle and save the picture to \(path)"))
        #expect(d.performed.filter { if case .click = $0 { return true }; return false }.count == 2, "\(d.performed)")
        #expect(r.status != .succeeded, "\(r.compactText)")
        #expect(r.summary.contains("written before step 2"), "\(r.summary)")
    }

    @Test func aGoalAsksForInformationOnlyOutsideItsQuotesAndWithReportAsAVerb() {
        let formatting = "Replace the document's text with two lines: 'Quarterly report' and 'Revenue grew 12 percent.' Then make the first line bold, centred and 24 points."
        #expect(!TaskEngine.asksForInformation(formatting))
        #expect(!TaskEngine.asksForInformation("Type \"What is new?\" into the note"))
        #expect(!TaskEngine.asksForInformation("Open the report on sales and make its title bold"))
        #expect(!TaskEngine.asksForInformation("Save the quarterly report as PDF"))
        #expect(TaskEngine.asksForInformation("Report the total the invoice shows"))
        #expect(TaskEngine.asksForInformation("Open the settings and report which version is installed"))
        #expect(TaskEngine.asksForInformation("Open the file, then report back"))
        #expect(TaskEngine.asksForInformation("What is the 'Total' of the invoice?"))
        #expect(TaskEngine.asksForInformation("Tell me the window's title"))
    }

    @Test func aGoalWhoseLeadingClauseNamesNoAppIsLearnedAndMatchedWithThatClause() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXTextField", "B2", value: "")] }
        let goal = "In cell B2, type 5"
        let program = Program(template: "in cell {cell}, type {value}", params: ["cell": "B2", "value": "5"],
                              steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "{value}")],
                              doneWhen: .valueEquals(Target(ref: "e1"), "{value}"))
        let memory = SkillMemory(directory: tempDir())
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(program)]), memory: memory).run(GoalRequest(app: "Fake", goal: goal))
        #expect(r.status == .succeeded, "\(r.compactText)")
        #expect(r.skill?.learned == true, "\(r.compactText)")
        #expect(memory.match(goal: "In cell C7, type 9", app: d.app, language: TaskEngine.language)?.1 == ["cell": "C7", "value": "9"])
    }
}
