import Foundation
import Testing
@testable import RCUCore

@Suite struct StrokeResidualTests {
    let before = CapturedImage(width: 240, height: 100, pixels: Array(repeating: 255, count: 240 * 100 * 4),
                               origin: ScreenPoint(x: -30, y: 80), scale: 2)
    let intent = [ScreenPoint(x: -20, y: 100), ScreenPoint(x: 70, y: 100)]

    private func line(end: Int = 200, dy: Int = 0, width: Int = 8) -> StrokeResidual {
        var after = before
        for y in (40 + dy - width / 2)..<(40 + dy + width / 2) {
            for x in 20..<end { after.pixels[(240 * y + x) * 4] = 0 }
        }
        return StrokeResidualAnalyzer.analyze(before: before, after: after, intendedPoints: intent, expectedWidthPt: Double(width) / 2)
    }

    @Test func exactHorizontalMark() throws {
        let mark = line()
        #expect(mark.status == .measured)
        #expect(mark.changedPixels == 1440)
        #expect(try #require(mark.startErrorPt) < 1)
        #expect(try #require(mark.endErrorPt) < 1)
        #expect(try #require(mark.medianCrossTrackPt) < 1.5)
        #expect(mark.coverage > 0.9 && mark.overspill < 0.1)
        #expect(abs(try #require(mark.observedWidthPt) - 4) < 1.5)
        #expect(mark.expectedWidthPt == 4)
        #expect(mark.summaryLine.contains("width=4.0pt"))
    }

    @Test func signedEndpointAndCrossTrack() throws {
        let short = line(end: 180)
        #expect(abs(try #require(short.endErrorPt) - 10) < 0.5)
        let d = try #require(short.endDelta)
        #expect(abs(d.x - 10) < 0.5 && abs(d.y) < 0.5)
        let shifted = line(dy: 10, width: 4)
        #expect(abs(try #require(shifted.medianCrossTrackPt) - 5) < 0.5)
        #expect(try #require(shifted.endDelta).y < 0)
    }

    @Test func emptyMismatchedAndAmbiguous() {
        func analyze(_ after: CapturedImage) -> StrokeResidual {
            StrokeResidualAnalyzer.analyze(before: before, after: after, intendedPoints: intent)
        }
        var after = before
        after.pixels[0] -= 24
        after.pixels[3] = 0
        #expect(analyze(after).status == .noMark)
        #expect(analyze(before).changedPixels == 0)
        #expect(analyze(before).summaryLine == "mark: no_mark")
        after.pixels[0] -= 1
        #expect(analyze(after).confidence < 0.1)
        after.pixels = Array(repeating: 0, count: after.pixels.count)
        #expect(analyze(after).status == .ambiguous)
        #expect(analyze(after).confidence == 0)
        after.width -= 1
        #expect(analyze(after).status == .unaligned)
        after = before
        after.origin.x += 1
        #expect(analyze(after).status == .unaligned)
    }

    @Test func boundedIntentAndBackwardCompatibleResult() throws {
        let run = TaskEngine.Run(GoalRequest(app: nil, goal: ""), app: AppRef(name: "Paint", bundleId: nil, pid: 1), progress: nil)
        let points = (0..<500).map { ScreenPoint(x: Double($0), y: 0) }
        run.recordDraw([Stroke(points: points)])
        var result = GoalResult(status: .completed, summary: "ok")
        let old = try JSONEncoder().encode(result)
        #expect(try JSONDecoder().decode(GoalResult.self, from: old).strokeResidual == nil)
        result.execution = run.execution
        result.strokeResidual = line()
        let decoded = try JSONDecoder().decode(GoalResult.self, from: JSONEncoder().encode(result))
        #expect(decoded.lastDrawIntendedPoints?.count == 128)
        #expect(decoded.lastDrawIntendedPoints?.first == points.first && decoded.lastDrawIntendedPoints?.last == points.last)
        #expect(decoded.strokeResidual == result.strokeResidual)
    }
}
