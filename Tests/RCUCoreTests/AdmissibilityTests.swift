import Foundation
import Testing
@testable import RCUCore

@Suite struct AdmissibilityTests {
    static let obs = "app: Krita (org.krita)\n  e1 AXGroup \"Wolke\" @0,0 10×10\n  e2 AXGroup \"Malebene 2\" @0,10 10×10"

    @Test func goalWordsInTheTemplateDoNotCountAsWork() throws {
        let goal = "Rename the layer named Wolke to Sky and the layer named Malebene 2 to Ground."
        // The short draft copies every goal word into its template and parameters but renames only one layer.
        let partial = try PlanDSL.parse("""
            template: Rename the layer named {a} to {b} and the layer named {c} to {d}
            param a = Wolke
            param b = Sky
            param c = Malebene 2
            param d = Ground
            1 call "Rename the layer named {a} to {b}"
            done: exists @"{b}"
            """)
        let full = try PlanDSL.parse("1 call \"Rename the layer named Wolke to Sky\"\n2 call \"Rename the layer named Malebene 2 to Ground\"\ndone: exists @\"Sky\" and exists @\"Ground\"")
        #expect(PlanScore.score(partial, goal: goal, observation: Self.obs) > PlanScore.score(full, goal: goal, observation: Self.obs))
        #expect(PlanScore.best([partial, full], goal: goal, observation: Self.obs) == full)
    }

    @Test func aDraftThatNeverTypesAQuotedNameIsRejected() throws {
        let goal = "In Krita, add two paint layers named \"Sky\" and \"Ground\"."
        let partial = try PlanDSL.parse("""
            template: In Krita, add two paint layers named "{a}" and "{b}"
            param a = Sky
            param b = Ground
            1 menu "Ebene › Neu › Malebene hinzufügen"
            2 dclick e1 -> exists @AXTextField
            3 type "{a}"
            done: exists @"{a}" and exists @"{b}"
            """)
        let a = PlanScore.assess(partial, goal: goal, observation: Self.obs)
        #expect(!a.admissible && a.reasons == ["missing-name"])
        #expect(!a.id.isEmpty && !a.id.contains("Sky"))
    }

    @Test func aDraftThatNeverSavesTheRequestedFileIsRejected() throws {
        let goal = "Make the title bold and save the document to /tmp/out/report.rtf"
        let unsaved = try PlanDSL.parse("1 select e1 \"Title\"\n2 key cmd+b\ndone: file \"/tmp/out/report.rtf\"")
        let saved = try PlanDSL.parse("1 select e1 \"Title\"\n2 key cmd+b\n3 key cmd+s\n4 set @AXTextField\"Save As\" \"/tmp/out/report.rtf\"\n5 key return\ndone: file \"/tmp/out/report.rtf\"")
        #expect(PlanScore.assess(unsaved, goal: goal, observation: "").reasons == ["missing-output"])
        #expect(PlanScore.best([unsaved, saved], goal: goal, observation: "") == saved)
    }

    @Test func coloursAndSizesMustBeEntered() throws {
        let goal = "Create a new 800×600 document and set the colour to #3A7BD5"
        let p = try PlanDSL.parse("1 menu \"Datei › Neu …\"\n2 set @AXTextField\"Breite\" \"800\"\ndone: window \"Unbenannt\"")
        #expect(Set(PlanScore.assess(p, goal: goal, observation: "").reasons) == ["missing-colour", "missing-size"])
        let q = try PlanDSL.parse("1 menu \"Datei › Neu …\"\n2 set @AXTextField\"Breite\" \"800\"\n3 set @AXTextField\"Höhe\" \"600\"\n4 type \"3A7BD5\"\ndone: window \"Unbenannt\"")
        #expect(PlanScore.assess(q, goal: goal, observation: "").admissible)
    }

    @Test func noAdmissibleDraftMeansPlanningFailsWithoutInput() async throws {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Go")] }
        let goal = "Save the notes to /tmp/rcu-adm/notes.txt"
        let selection = PlanScore.select([try PlanDSL.parse("1 press e1\ndone: exists e1")], goal: goal, observation: "")
        #expect(selection.best == nil && selection.assessments.first?.reasons == ["missing-output"])
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.failure(ModelError.invalidResponse("no admissible plan"))]))
            .run(GoalRequest(app: "Fake", goal: goal))
        #expect(r.status == .needsHelp && d.performed.isEmpty)
    }

    @Test func aProgramThatStopsAtANewScreenOwesTheRestOfTheGoalToLaterRounds() throws {
        let goal = "In Studio, create a new project named \"Intro\" and save it as /tmp/out/intro.studio"
        let partial = try PlanDSL.parse("1 menu \"Ablage › Neues Projekt …\"\nnext: name the project Intro, create it and save it")
        let a = PlanScore.assess(partial, goal: goal, observation: "app: Studio")
        #expect(a.admissible, "\(a.reasons)")
        #expect(a.components["no-check"] == nil && a.components["continues"] == 2)
        // Without next: the same program leaves the output and the name out and is not admitted.
        let truncated = try PlanDSL.parse("1 menu \"Ablage › Neues Projekt …\"")
        #expect(Set(PlanScore.assess(truncated, goal: goal, observation: "app: Studio").reasons) == ["missing-output", "missing-name"])
    }

    @Test func controlsTheScreenDoesNotShowCountAsGuessesUnlessTheGoalOrTheStandardPanelsNameThem() throws {
        let goal = "In Studio, select a.txt and export it"
        let obs = "app: Studio\n  e1 AXButton \"Exportieren\" @0,0 10×10"
        func guesses(_ text: String) throws -> Double? { PlanScore.assess(try PlanDSL.parse(text + "\ndone: changed"), goal: goal, observation: obs).components["unseen-targets"] }
        #expect(try guesses("1 press @AXButton\"Projekt anlegen\"") == 3)
        #expect(try guesses("1 press @AXButton\"Exportieren\"") == nil)
        #expect(try guesses("1 press @AXButton\"Sichern|Save\"") == nil)
        #expect(try guesses("1 click @\"a.txt\"") == nil)
        #expect(try guesses("1 press e1") == nil)
    }
}
