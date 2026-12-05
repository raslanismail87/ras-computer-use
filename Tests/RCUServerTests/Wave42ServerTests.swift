import Foundation
import Testing
@testable import RCUCore
@testable import RCUServer

@Suite struct Wave42ServerTests {
    private func decodeArgs(_ json: String) -> [String: JSONValue] {
        (try! JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))).object!
    }

    @Test func lookArgumentsParsesCompareAndRejectsEmptyPath() throws {
        let valid = try GoalArguments.lookOptions(decodeArgs(#"{"app":"Krita","compare":"/tmp/ref.png"}"#))
        #expect(valid.compare == "/tmp/ref.png")

        #expect(throws: GoalArguments.Problem.self) {
            _ = try GoalArguments.lookOptions(decodeArgs(#"{"compare":"   "}"#))
        }

        // Schema validation accepts compare string and rejects non-string.
        #expect(ToolCatalog.invalidArgument("look", decodeArgs(#"{"compare":"/tmp/ref.png"}"#)) == nil)
        #expect(ToolCatalog.invalidArgument("look", decodeArgs(#"{"compare":123}"#)) != nil)
    }

    @Test func presentationFormatsVisualComparisonSummary() {
        let cmp = VisualComparison(
            score: 0.84,
            ssim: 0.87,
            edgeF1: 0.79,
            meanDeltaE: 4.8,
            worstRegions: [
                VisualComparison.RegionError(name: "top-right", deltaE: 14.2),
                VisualComparison.RegionError(name: "mid-center", deltaE: 5.1),
            ]
        )
        let line = GoalPresentation.compareLine(cmp)
        #expect(line.hasPrefix("compare: score=0.84"))
        #expect(line.contains("ssim=0.87"))
        #expect(line.contains("edge_f1=0.79"))
        #expect(line.contains("dE=4.8"))
        #expect(line.contains("top-right"))
    }
}
