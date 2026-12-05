import Foundation
import Testing
@testable import RCUCore
@testable import RCUServer

@Suite struct Wave3ServerTests {
    private func decodeArgs(_ json: String) -> [String: JSONValue] {
        (try! JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))).object!
    }

    @Test func decomposeImageIsDeferredReadOnlyAndValidatesSchema() throws {
        let tool = try #require(ToolCatalog.named("decompose_image"))
        #expect(!tool.alwaysLoad, "decompose_image must be deferred (alwaysLoad: false)")
        #expect(tool.readOnly, "decompose_image must be readOnly")
        #expect(Set(ToolCatalog.all.filter(\.alwaysLoad).map(\.name)) == ["look", "act"])

        #expect(ToolCatalog.invalidArgument("decompose_image", decodeArgs(#"{"path":"/tmp/ref.png"}"#)) == nil)
        #expect(ToolCatalog.invalidArgument("decompose_image", decodeArgs(#"{"path":"/tmp/ref.png","mode":"contours","max_colors":8,"max_strokes":100,"min_area":0.01}"#)) == nil)
        #expect(ToolCatalog.invalidArgument("decompose_image", decodeArgs(#"{}"#))?.contains("`path` is required") == true)
        #expect(ToolCatalog.invalidArgument("decompose_image", decodeArgs(#"{"path":"/tmp/ref.png","mode":"vector"}"#))?.contains("must be one of") == true)
        #expect(ToolCatalog.invalidArgument("decompose_image", decodeArgs(#"{"path":"/tmp/ref.png","max_colors":32}"#))?.contains("at most 16") == true)
        #expect(ToolCatalog.invalidArgument("decompose_image", decodeArgs(#"{"path":"/tmp/ref.png","min_area":0.9}"#))?.contains("at most") == true)
    }

    @Test func actHealArgumentDefaultsOffAndValidatesEnum() throws {
        let defaultCall = try GoalArguments.act(decodeArgs(#"{"program":"1 key cmd+n"}"#))
        #expect(defaultCall.request.heal == .off)

        let safeCall = try GoalArguments.act(decodeArgs(#"{"program":"1 key cmd+n","heal":"safe"}"#))
        #expect(safeCall.request.heal == .safe)

        #expect(ToolCatalog.invalidArgument("act", decodeArgs(#"{"program":"1 key a","heal":"safe"}"#)) == nil)
        #expect(ToolCatalog.invalidArgument("act", decodeArgs(#"{"program":"1 key a","heal":"off"}"#)) == nil)
        #expect(ToolCatalog.invalidArgument("act", decodeArgs(#"{"program":"1 key a","heal":"aggressive"}"#))?.contains("must be one of") == true)
        #expect(throws: GoalArguments.Problem.self) {
            _ = try GoalArguments.act(decodeArgs(#"{"program":"1 key a","heal":"aggressive"}"#))
        }
    }

    @Test func programLinesAcceptsExportDefDirective() throws {
        let src = """
        export def set_hex(hex)
        set @field"Hex" "{hex}"
        end
        use set_hex("#3366CC")
        """
        let call = try GoalArguments.act(program: src, app: nil)
        #expect(call.program.steps.count == 1)
        #expect(call.program.exportedMacros.count == 1)
        #expect(call.program.exportedMacros[0].name == "set_hex")
    }

    @Test func actToolResultIncludesCompactBehaviorNarrative() throws {
        var r = GoalResult(
            status: .succeeded,
            summary: "goal completed in 2 step(s)",
            steps: [
                StepRecord(id: 1, description: "click e12", outcome: "ok", mode: .accessibility, ms: 12),
                StepRecord(id: 2, description: "draw canvas \"line 0 0 100 100\"", outcome: "ok", mode: .foreground, ms: 40),
            ],
            timing: Timing(),
            observation: "changes since your last observation of Krita:\n~ e12 AXButton",
            app: "Krita"
        )
        r.reportsAfter = true
        let diff = VisualDiffSummary(changedFraction: 0.082, changedPixels: 8200, meanDeltaE: 14.5, omittedImage: true, cropped: false)
        let toolRes = GoalPresentation.toolResult(r, visualDiff: diff)

        #expect(toolRes.text.contains("narrative: "))
        #expect(toolRes.text.contains("outcome=succeeded"))
        #expect(toolRes.text.contains("changed=8.2%"))
        let narrative = try #require(toolRes.structured?["narrative"]?.string)
        #expect(narrative.contains("1. click e12") && narrative.contains("outcome=succeeded"))
    }
}
