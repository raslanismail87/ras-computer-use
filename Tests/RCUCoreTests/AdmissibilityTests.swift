import Foundation
import Testing
@testable import RCUCore

@Suite struct AdmissibilityTests {
    static let obs = "app: Editor (com.example.editor)\n  e1 AXGroup \"Draft\" @0,0 10×10\n  e2 AXGroup \"Notes\" @0,10 10×10"

    @Test func goalWordsInTheTemplateDoNotCountAsWork() throws {
        let goal = "Rename the item named Draft to Archive and the item named Notes to Inbox."
        // The short draft copies every goal word into its template and parameters but renames only one item.
        let partial = try PlanDSL.parse("""
            template: Rename the item named {a} to {b} and the item named {c} to {d}
            param a = Draft
            param b = Archive
            param c = Notes
            param d = Inbox
            1 call "Rename the item named {a} to {b}"
            done: exists @"{b}"
            """)
        let full = try PlanDSL.parse("1 call \"Rename the item named Draft to Archive\"\n2 call \"Rename the item named Notes to Inbox\"\ndone: exists @\"Archive\" and exists @\"Inbox\"")
        #expect(PlanScore.score(partial, goal: goal, observation: Self.obs) > PlanScore.score(full, goal: goal, observation: Self.obs))
        #expect(PlanScore.best([partial, full], goal: goal, observation: Self.obs) == full)
    }

    @Test func aDraftThatNeverTypesAQuotedNameIsRejected() throws {
        let goal = "In Editor, add two folders named \"Archive\" and \"Inbox\"."
        let partial = try PlanDSL.parse("""
            template: In Editor, add two folders named "{a}" and "{b}"
            param a = Archive
            param b = Inbox
            1 menu "File › New Folder"
            2 dclick e1 -> exists @AXTextField
            3 type "{a}"
            done: exists @"{a}" and exists @"{b}"
            """)
        let a = PlanScore.assess(partial, goal: goal, observation: Self.obs)
        #expect(!a.admissible && a.reasons == ["missing-name"])
        #expect(!a.id.isEmpty && !a.id.contains("Archive"))
    }

    @Test func aDraftThatNeverSavesTheRequestedFileIsRejected() throws {
        let goal = "Make the title bold and save the document to /tmp/out/report.rtf"
        let unsaved = try PlanDSL.parse("1 select e1 \"Title\"\n2 key cmd+b\ndone: style e1 \"Title\" bold and file \"/tmp/out/report.rtf\"")
        let saved = try PlanDSL.parse("1 select e1 \"Title\"\n2 key cmd+b\n3 key cmd+s\n4 set @AXTextField\"Save As\" \"/tmp/out/report.rtf\"\n5 key return\ndone: style e1 \"Title\" bold and file \"/tmp/out/report.rtf\"")
        #expect(PlanScore.assess(unsaved, goal: goal, observation: "").reasons == ["missing-output"])
        #expect(PlanScore.best([unsaved, saved], goal: goal, observation: "") == saved)
    }

    @Test func aWindowACommandWithAnEllipsisOpensIsNotExpectedByAGuessedTitle() throws {
        let obs = "app: Numbers\nwindows: none\nmenu: Ablage › Neu …"
        let guessed = try PlanDSL.parse("1 menu \"Ablage › Neu …\"\ndone: window \"Ohne Titel\"")
        #expect(PlanScore.gaps(guessed, goal: "Create a new blank spreadsheet", observation: obs) == [.guessedWindow("Ablage › Neu …")])
        let onItsStep = try PlanDSL.parse("1 menu \"File › Export...\" -> window \"Export\"\n2 click @AXButton\"Save\"\ndone: exists @AXButton\"Save\"")
        #expect(PlanScore.gaps(onItsStep, goal: "Export it", observation: obs).contains(.guessedWindow("File › Export...")))
        // Ending at the command with next: is what the planner is asked to do; a plain command opens nothing unseen.
        let continued = try PlanDSL.parse("1 menu \"Ablage › Neu …\"\nnext: choose the blank template")
        #expect(PlanScore.gaps(continued, goal: "Create a new blank spreadsheet", observation: obs).isEmpty)
        let plain = try PlanDSL.parse("1 menu \"Ablage › Neu\"\ndone: window \"Ohne Titel\"")
        #expect(!PlanScore.gaps(plain, goal: "Create a new blank spreadsheet", observation: obs).contains { if case .guessedWindow = $0 { return true }; return false })
        // A window the observation already shows is no guess.
        let shownObs = "app: Numbers\nwindow w1 \"Choose a Template\" focused\n  e1 AXButton \"Blank\""
        let known = try PlanDSL.parse("1 menu \"Ablage › Neu …\" -> window \"Choose a Template\"\n2 press e1\ndone: exists e1")
        #expect(PlanScore.guessedWindow(known, observation: shownObs) == nil)
    }

    @Test func formattingIsProvenOnTheTextNotOnTheButtonThatSetsIt() throws {
        let goal = "Make the first line bold, centred and 24 points"
        #expect(PlanScore.formats(goal) == ["bold", "centered", "24pt"])
        let byButton = try PlanDSL.parse("1 select e1 \"Report\"\n2 press e5 -> value e5 \"1\"\n3 press e6\n4 set e7 \"24\"\ndone: value e5 \"1\" and value e7 \"24\"")
        let a = PlanScore.assess(byButton, goal: goal, observation: "")
        #expect(!a.admissible && a.gaps == [.format(["bold", "centered", "24pt"])] && a.reasons == ["missing-format-check"])
        let partly = try PlanDSL.parse("1 select e1 \"Report\"\n2 press e5 -> style e1 \"Report\" bold\n3 press e6\n4 set e7 \"24\"\ndone: style e1 \"Report\" bold")
        #expect(PlanScore.gaps(partly, goal: goal, observation: "") == [.format(["centered", "24pt"])])
        let proven = try PlanDSL.parse("1 select e1 \"Report\"\n2 press e5\n3 press e6\n4 set e7 \"24\"\ndone: style e1 \"Report\" bold,centered,24pt")
        #expect(PlanScore.assess(proven, goal: goal, observation: "").admissible)
        // An app that reports no text styles is asked by eye; a check that says "not bold" proves no bold.
        let byEye = try PlanDSL.parse("1 select e1 \"Report\"\n2 press e5\n3 press e6\n4 set e7 \"24\"\ndone: check \"Is the first line bold, centred and 24 points?\"")
        #expect(PlanScore.uncheckedFormats(byEye, goal: goal).isEmpty)
        let negated = try PlanDSL.parse("1 press e5\ndone: style e1 \"Report\" !bold,centered,24pt")
        #expect(PlanScore.uncheckedFormats(negated, goal: goal) == ["bold"])
        // A program that stops at an unseen screen owes the proof later.
        let partial = try PlanDSL.parse("1 select e1 \"Report\"\nnext: format the selection")
        #expect(PlanScore.gaps(partial, goal: goal, observation: "").isEmpty)
    }

    @Test(arguments: [
        ("Make the word \"bold\" red", []), ("Type 'make it bold' into the note", []), ("Make the title not bold", []),
        ("Remove the underline from the heading", []), ("Unbold the title", []), ("Draw a star with 5 points", []),
        ("Set the stroke to 12 pt", []), ("Open the file Centered.txt", []),
        ("Mache die Überschrift fett und zentriert, Schriftgröße 18 pt", ["bold", "centered", "18pt"]),
        ("Set the font size to 10.5 pt and underline the total", ["underline", "10.5pt"]),
        ("Italicize the quote, then strikethrough the old price", ["italic", "strikethrough"]),
        ("Make the heading bold, not italic", ["bold"]), ("Center the heading and make it italic", ["italic", "centered"]),
        ("Put the logo in the center of the page", []), ("Make the title centered", ["centered"]), ("Rename it to bold.txt", []),
    ])
    func aGoalsFormattingIsReadFromItsOwnWords(_ goal: String, _ traits: [String]) {
        #expect(PlanScore.formats(goal) == traits, "\(goal)")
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
        let goal = "In Editor, create a new project named \"Intro\" and save it as /tmp/out/intro.project"
        let partial = try PlanDSL.parse("1 menu \"Ablage › Neues Projekt …\"\nnext: name the project Intro, create it and save it")
        let a = PlanScore.assess(partial, goal: goal, observation: "app: Editor")
        #expect(a.admissible, "\(a.reasons)")
        #expect(a.components["no-check"] == nil && a.components["continues"] == 2)
        // Without next: the same program leaves the output and the name out and is not admitted.
        let truncated = try PlanDSL.parse("1 menu \"Ablage › Neues Projekt …\"")
        #expect(Set(PlanScore.assess(truncated, goal: goal, observation: "app: Editor").reasons) == ["missing-output", "missing-name"])
    }

    @Test func controlsTheScreenDoesNotShowCountAsGuessesUnlessTheGoalOrTheStandardPanelsNameThem() throws {
        let goal = "In Editor, select a.txt and export it"
        let obs = "app: Editor\n  e1 AXButton \"Exportieren\" @0,0 10×10"
        func guesses(_ text: String) throws -> Double? { PlanScore.assess(try PlanDSL.parse(text + "\ndone: changed"), goal: goal, observation: obs).components["unseen-targets"] }
        #expect(try guesses("1 press @AXButton\"Projekt anlegen\"") == 3)
        #expect(try guesses("1 press @AXButton\"Exportieren\"") == nil)
        #expect(try guesses("1 press @AXButton\"Sichern|Save\"") == nil)
        #expect(try guesses("1 click @\"a.txt\"") == nil)
        #expect(try guesses("1 press e1") == nil)
    }
}
