import Foundation
import Testing
import RCUCore
import RCUServer

@Suite struct StrokeResidualServerTests {
    @Test func markInTextAndStructuredOutput() {
        var result = GoalResult(status: .completed, summary: "ok")
        let frame = CapturedImage(width: 5, height: 5, pixels: Array(repeating: 255, count: 100),
                                  origin: ScreenPoint(x: 0, y: 0), scale: 1)
        result.strokeResidual = StrokeResidualAnalyzer.analyze(before: frame, after: frame, intendedPoints: [frame.origin])
        let report = GoalPresentation.toolResult(result)
        #expect(report.text.contains("mark: no_mark"))
        #expect(report.structured?["stroke_residual"]?["status"] == "no_mark")
        #expect(report.structured?["stroke_residual"]?["changed_pixels"] == 0)
    }
}
