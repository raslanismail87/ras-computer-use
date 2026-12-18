import Foundation
import RCUCore
@testable import RCUServer
import Testing

@Suite struct GoalPresentationVisualDiffTests {
    @Test func unmeasuredFoveaHasNoPixelClaim() throws {
        let box = ScreenRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        let diff = VisualDiffSummary(changedFraction: 0, changedPixels: 0, meanDeltaE: 0,
                                     windowBox: box, cropped: true, label: "fovea", measured: false)
        let result = GoalResult(status: .completed, summary: "ok")
        let output = GoalPresentation.structured(result, visualDiff: diff)
        let fields = try #require(output["visual_diff"]?.object)
        #expect(fields["measured"] == false)
        #expect(fields["changed_fraction"] == nil)
        #expect(fields["changed_pixels"] == nil)
        #expect(fields["mean_delta_e"] == nil)
        #expect(diff.summaryLine.contains("fovea: win=(0.10,0.20,0.30,0.40) [unmeasured]"))
        #expect(!diff.summaryLine.contains("%") && !diff.summaryLine.contains("px"))
        #expect(output["narrative"]?.string?.contains("changed=") == false)
        #expect(try JSONDecoder().decode(VisualDiffSummary.self, from: JSONEncoder().encode(diff)) == diff)
    }

    @Test func legacyMeasuredZeroStillOmitsImage() throws {
        let legacy = Data(#"{"changedFraction":0,"changedPixels":0,"meanDeltaE":0,"omittedImage":true,"cropped":false}"#.utf8)
        let diff = try JSONDecoder().decode(VisualDiffSummary.self, from: legacy)
        let result = GoalPresentation.toolResult(GoalResult(status: .completed, summary: "ok"), image: Data([1]), visualDiff: diff)
        #expect(result.content.count == 1)
        #expect(result.text.contains("visual_diff: 0.0% (0 px, dE=0.0)"))
        let fields = try #require(result.structured?["visual_diff"]?.object)
        #expect(fields["measured"] == true)
        #expect(fields["changed_pixels"] == 0)
        #expect(fields["omitted_image"] == true)
    }
}
