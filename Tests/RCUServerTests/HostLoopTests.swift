import Foundation
import Testing
@testable import RCUServer
@testable import RCUCore

/// What `act` takes and answers so that a host can drive an app call after call without looking in between.
@Suite struct HostLoopTests {
    @Test func stepsMayBeWrittenWithoutTheirNumbers() throws {
        let program = try GoalArguments.act(program: "menu \"File › New\"\ntype \"Agenda\\nBudget\"\nkey cmd+b\ndone: style \"Agenda\" bold", app: nil).program
        #expect(program.steps.map(\.id) == [1, 2, 3])
        #expect(program.steps.map(\.action) == [.menu, .type, .key] && program.steps[1].text == "Agenda\nBudget")
        #expect(program.doneWhen != nil)
    }

    @Test func oneStepWithoutANumberNumbersThemAllInTheOrderWritten() throws {
        let program = try GoalArguments.act(program: "7 click e3\npress e4 -> window \"Save\"\n2 key return\non window \"Replace\" : escalate \"overwrite\"", app: nil).program
        #expect(program.steps.map(\.id) == [1, 2, 3] && program.steps.map(\.action) == [.click, .press, .key])
        #expect(program.steps[1].expect == .windowAppears("Save") && program.handlers.count == 1)
    }

    @Test func aProgramThatNumbersEveryStepIsLeftAsWritten() throws {
        let text = "3 key a\n9 key b"
        #expect(PlanDSL.numbered(text) == text)
        #expect(try GoalArguments.act(program: text, app: nil).program.steps.map(\.id) == [3, 9])
    }

    @Test func aTextThatStartsWithAnActsNameInsideAQuoteStaysText() throws {
        let program = try GoalArguments.act(program: "type \"first line\nclick here to go on\"\nkey return", app: nil).program
        #expect(program.steps.count == 2 && program.steps[0].text == "first line\nclick here to go on")
    }

    @Test func aQuoteLeftOpenDoesNotTakeTheStepsAfterItForText() throws {
        // As in a numbered program, the quote ends with its line; the steps after it are steps.
        let program = try GoalArguments.act(program: "type e3 \"Hello\nkey return\nclick e9", app: nil).program
        #expect(program.steps.map(\.action) == [.type, .key, .click] && program.steps[0].text == "Hello", "\(program.steps.map(\.text))")
        // A quote mark in a trailing comment opens nothing.
        let commented = try GoalArguments.act(program: "click e12  # the 15\" option\nkey return\nclick e20", app: nil).program
        #expect(commented.steps.map(\.action) == [.click, .key, .click])
    }

    @Test func aProblemNamesTheLineAsTheCallerWroteIt() {
        let written = "```\nclick e5\ntype e3 \"hi\"\n-> value e3 \"hi\"\n```"
        #expect { try GoalArguments.act(program: written, app: nil) } throws: { "\($0)".contains("line 4: not a step") }
    }

    @Test func aToolCallReportsChangesUnlessToldOtherwise() throws {
        let call = try GoalArguments.act(args(#"{"program":"key cmd+n"}"#))
        #expect(call.request.after == .changes && call.request.refsNeedObservation)
        #expect(try GoalArguments.act(args(#"{"program":"key cmd+n","observe":"full"}"#)).request.after == .full)
        #expect(try GoalArguments.act(args(#"{"program":"key cmd+n","observe":"none"}"#)).request.after == AfterObservation.none)
        #expect { try GoalArguments.act(args(#"{"program":"key cmd+n","observe":"everything"}"#)) } throws: { "\($0)".contains("`observe` must be one of") }
        // A program run from the command line has no earlier observation: it reports nothing unless asked.
        #expect(try GoalArguments.act(program: "key cmd+n", app: nil).request.after == AfterObservation.none)
    }

    static func report(_ status: GoalStatus, summary: String = "s") -> GoalResult {
        var r = GoalResult(status: status, summary: summary, steps: [StepRecord(id: 1, description: "press e2", outcome: "ok", mode: .accessibility, ms: 12)],
                           observation: "changes since your last observation of Fake:\n~ e3 AXStaticText value=\"2\" (was value=\"1\")")
        r.timing.totalMs = 140
        r.reportsAfter = true
        return r
    }

    @Test func aReportSaysEachThingOnce() throws {
        let text = GoalPresentation.text(Self.report(.completed))
        #expect(text.components(separatedBy: "\n") == [
            "status: completed: ok 1/1 steps (140 ms)",
            "changes since your last observation of Fake:",
            "~ e3 AXStaticText value=\"2\" (was value=\"1\")",
        ])
        #expect(GoalPresentation.text(Self.report(.succeeded)).hasPrefix("status: succeeded: verified 1/1 steps (140 ms)\n"))

        // Clean multi-step runs collapse text to 1 summary line while structuredContent keeps every step & timing field.
        var multi = Self.report(.completed)
        multi.steps = (1...12).map { StepRecord(id: $0, description: "press e\($0)", outcome: "ok", mode: .accessibility, ms: 7) }
        multi.timing.totalMs = 84
        #expect(GoalPresentation.text(multi).components(separatedBy: "\n").first == "status: completed: ok 12/12 steps (84 ms)")
        let structured = try #require(GoalPresentation.structured(multi).object)
        #expect(structured["steps"]?.array?.count == 12)
        #expect(structured["timing"]?["plan_ms"] != nil && structured["timing"]?["total_ms"] == 84)

        // Non-clean outcomes (warnings, retries, unobserved) stay expanded with step detail.
        var warned = Self.report(.completed)
        warned.steps = [StepRecord(id: 1, description: "press e2", outcome: "ok (no effect seen yet)", mode: .accessibility, ms: 12)]
        #expect(GoalPresentation.text(warned).contains("  1. press e2 → ok (no effect seen yet) [accessibility] 12 ms"))

        // An answer read off the screen is not the outcome the program named: the run's own words say what it is.
        var shown = Self.report(.succeeded, summary: "the app shows 117; the plan had guessed another value")
        shown.verification = .answerShown
        #expect(GoalPresentation.text(shown).hasPrefix("status: succeeded: the app shows 117; the plan had guessed another value\n"))
        #expect(GoalPresentation.text(Self.report(.needsHelp, summary: "step 1 failed: no element matches e9")).hasPrefix("status: needs_help: step 1 failed: no element matches e9\n"))
    }

    @Test func theReasonAStepFailedIsSaidOnce() {
        let reason = "menu command not found: Ablage › Neues Finder-Fenster. Closest in the app's menus: \"Ablage › Neues Fenster\" (cmd+n)"
        var r = Self.report(.needsHelp, summary: "step 1 failed: failed: \(reason)")
        r.steps = [StepRecord(id: 1, description: "menu \"Ablage › Neues Finder-Fenster\"", outcome: "action failed: failed: \(reason)", ms: 190)]
        let lines = GoalPresentation.text(r).components(separatedBy: "\n")
        #expect(lines[0] == "status: needs_help: step 1 failed: failed: \(reason)")
        #expect(lines[1] == "  1. menu \"Ablage › Neues Finder-Fenster\" → action failed (as the status says) 190 ms")
        // A step's own short word, and one the status does not repeat, stay as they are.
        r.steps = [StepRecord(id: 1, description: "press e9", outcome: "unverified: the UI changed but e9 is still there", ms: 20)]
        #expect(GoalPresentation.text(r).components(separatedBy: "\n")[1] == "  1. press e9 → unverified: the UI changed but e9 is still there 20 ms")
    }

    @Test func aStepThatTypesSeveralLinesIsStillOneLine() {
        var r = Self.report(.needsHelp, summary: "stopped")
        r.steps = [StepRecord(id: 1, description: "type \"Agenda\nBudget\tQ3\"", outcome: "ok", mode: .accessibility, ms: 9)]
        #expect(GoalPresentation.text(r).components(separatedBy: "\n")[1] == "  1. type \"Agenda\\nBudget\\tQ3\" → ok [accessibility] 9 ms")
    }

    @Test func aReportThatSaysWhatTheAppShowsGetsNoPictureUnasked() {
        #expect(!GoalPresentation.wantsScreenshot(Self.report(.needsHelp)))
        #expect(!GoalPresentation.wantsScreenshot(Self.report(.failed)))
        #expect(GoalPresentation.wantsScreenshot(GoalResult(status: .needsHelp, summary: "s")))
        // The same facts reach a host that reads structured content.
        #expect(GoalPresentation.structured(Self.report(.completed))["observation"]?.string?.contains("~ e3") == true)
    }

    @Test func theInstructionsNameTheLoop() {
        for phrase in ["0-look", "`look`", "`act`", "what changed", "persistent", "`done:`", "`completed` only says steps ran"] {
            #expect(MCPServer.instructions.contains(phrase), "\(phrase)")
        }
        #expect(MCPServer.instructions.utf8.count <= 400, "instructions must stay compact (got \(MCPServer.instructions.utf8.count) B)")
    }
}
