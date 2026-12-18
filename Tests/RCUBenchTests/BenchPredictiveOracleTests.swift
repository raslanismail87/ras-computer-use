import Testing
@testable import RCUBench
import RCUCore

@Suite struct BenchPredictiveOracleTests {
    @Test func predictiveClicksUseLagAndReflectAtWalls() throws {
        let task = try BenchTask(kind: .chase, level: 4, seed: 5)
        #expect(BenchDriver.oracle(task) == nil)
        var chase = try #require(task.chase)
        chase.velocity = ScreenPoint(x: 100, y: 0)
        chase.start = ScreenPoint(x: BenchTask.canvas.maxX - chase.radius - 12, y: 200)
        let raw = BenchDriver.click(at: chase.position(at: 0))
        var predictor = BenchDriver.PredictiveOracle(estimatedLagSec: 0.05)
        #expect(predictor.click(chase, at: 0) != raw)
        #expect(predictor.click(chase, at: 0) == BenchDriver.click(at: chase.position(at: 0.05)))
        predictor.observe(plannedAt: 0, downAt: 0.15)
        #expect(abs(predictor.lagSec - 0.085) < 1e-9)
        #expect(predictor.click(chase, at: 0.1) == BenchDriver.click(at: chase.position(at: 0.185)))
        #expect(raw == BenchDriver.click(at: chase.start))
    }
}
