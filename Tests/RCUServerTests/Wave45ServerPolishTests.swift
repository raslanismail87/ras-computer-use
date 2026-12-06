import Foundation
import Testing
@testable import RCUCore
@testable import RCUServer

@Suite struct Wave45ServerPolishTests {
    private func decodeArgs(_ json: String) -> [String: JSONValue] {
        (try! JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))).object!
    }

    @Test func toolCatalogBudgetsAndDeferredBoundariesUnchanged() throws {
        let always = ToolCatalog.all.filter(\.alwaysLoad)
        let deferred = ToolCatalog.all.filter { !$0.alwaysLoad }
        #expect(Set(always.map(\.name)) == ["look", "act"])
        #expect(Set(deferred.map(\.name)) == ["do", "ask", "decompose_image", "job"])

        let alwaysBytes = try JSONEncoder().encode(always.map(\.json))
        let alwaysChars = String(decoding: alwaysBytes, as: UTF8.self).count
        #expect(alwaysChars < 4_500, "always-loaded catalog must stay < 4,500 chars (got \(alwaysChars))")

        let allBytes = try JSONEncoder().encode(ToolCatalog.all.map(\.json))
        let allChars = String(decoding: allBytes, as: UTF8.self).count
        #expect(allChars < 6_800, "full tool catalog must stay < 6,800 chars (got \(allChars))")
    }

    @Test func lookOptionsParsesCanvasRectAutoResetAndExplicitBinding() throws {
        let autoArgs = decodeArgs(#"{"overlay":"canvas","canvas_rect":"auto"}"#)
        #expect(ToolCatalog.invalidArgument("look", autoArgs) == nil)
        let autoOpts = try GoalArguments.lookOptions(autoArgs)
        #expect(autoOpts.resetCanvasRect == true)
        #expect(autoOpts.canvasRect == nil)

        let autoTrimmed = try GoalArguments.lookOptions(decodeArgs(#"{"canvas_rect":" AUTO "}"#))
        #expect(autoTrimmed.resetCanvasRect == true)
        #expect(autoTrimmed.canvasRect == nil)

        let explicitArgs = decodeArgs(#"{"overlay":"canvas","canvas_rect":"0.05,0.08,0.72,0.66"}"#)
        #expect(ToolCatalog.invalidArgument("look", explicitArgs) == nil)
        let explicitOpts = try GoalArguments.lookOptions(explicitArgs)
        #expect(explicitOpts.resetCanvasRect == false)
        #expect(explicitOpts.canvasRect == ScreenRect(x: 0.05, y: 0.08, width: 0.72, height: 0.66))

        #expect(ToolCatalog.invalidArgument("look", decodeArgs(#"{"canvas_rect":"canvas:0.1,0.1,0.5,0.5"}"#)) != nil)
        #expect(throws: GoalArguments.Problem.self) {
            _ = try GoalArguments.lookOptions(decodeArgs(#"{"canvas_rect":"0.8,0.8,0.5,0.5"}"#))
        }
    }

    @Test func goalArgumentsActAcceptsAndRejectsStandardConditionsCleanly() throws {
        let validProgram = """
        1 if !exists @AXSheet and window "Untitled" : key cmd+s -> exists @AXSheet or window "Save"
        2 click @AXButton"Save" -> gone @AXSheet and !exists @AXButton"Save"
        done: exists @AXWindow"Untitled" or file "/tmp/out.png"
        """
        let validArgs = decodeArgs("""
        {"app":"Krita","program":\(String(decoding: try JSONEncoder().encode(validProgram), as: UTF8.self))}
        """)
        #expect(ToolCatalog.invalidArgument("act", validArgs) == nil)
        let parsed = try GoalArguments.act(validArgs)
        #expect(parsed.program.steps.count == 2)
        #expect(parsed.program.doneWhen != nil)

        // Negated `changed` and `check`, malformed `if`, and held keys inside `if` must be rejected.
        let rejectedPrograms = [
            #"1 click e1 -> !changed"#,
            #"1 click e1 -> !check "done?""#,
            #"1 if : click e1"#,
            #"1 if exists @AXSheet : keydown shift"#,
            #"done: exists @AXButton"OK" trailing_junk"#,
        ]
        for bad in rejectedPrograms {
            #expect(throws: GoalArguments.Problem.self, "expected rejection for: \(bad)") {
                _ = try GoalArguments.act(program: bad, app: "Krita")
            }
        }
    }

    @Test func wave45DocsAndChangelogRecordParenthesizedConditionsAndSummary() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let planDoc = try String(contentsOf: root.appendingPathComponent("docs/plan-language.md"), encoding: .utf8)
        #expect(planDoc.contains("(cond1 or cond2) and cond3"))
        #expect(planDoc.contains("!(cond1 or cond2)"))

        let changelog = try String(contentsOf: root.appendingPathComponent("CHANGELOG.md"), encoding: .utf8)
        let unreleasedIdx = try #require(changelog.range(of: "## Unreleased")?.lowerBound)
        let v020Idx = try #require(changelog.range(of: "## 0.2.0")?.lowerBound)
        let unreleasedSection = changelog[unreleasedIdx..<v020Idx]
        #expect(unreleasedSection.contains("Wave 4.5"))
        #expect(unreleasedSection.contains("Peripheral docker exclusion"))
    }
}
