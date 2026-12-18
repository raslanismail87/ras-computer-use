import Foundation
import RCUCore
@testable import RCUMac
import Testing

struct PostedCursorHistoryTests {
    private func point(_ x: Double, _ y: Double = 0) -> ScreenPoint { ScreenPoint(x: x, y: y) }

    private func straight() -> PostedCursorHistory {
        var history = PostedCursorHistory()
        for i in 0...5 { history.record(point(Double(i) * 18), at: Double(i) * 0.01) }
        return history
    }

    @Test func confirmedInputWinsEvenOnPath() {
        let history = straight()
        #expect(history.classify(cursor: point(36), at: 0.05, lateralLimit: 6,
                                 tapHardwareDetected: true, foreignKeyDetected: true) == .foreignHardware)
        #expect(history.classify(cursor: point(36), at: 0.05, lateralLimit: 6,
                                 tapHardwareDetected: false, foreignKeyDetected: true) == .foreignKey)
    }

    @Test func fastStrokeAcceptsThreeFramesOfLag() {
        #expect(straight().classify(cursor: point(36), at: 0.05, lateralLimit: 0,
                                    tapHardwareDetected: false, foreignKeyDetected: false) == .onPath)
    }

    @Test func glideDownDragCornerKeepsBothLegs() {
        var history = PostedCursorHistory()
        for (i, p) in [point(0), point(18), point(36), point(36), point(36, 18), point(36, 36)].enumerated() {
            history.record(p, at: Double(i) * 0.01)
        }
        for p in [point(9), point(36, 9), point(36, 36)] {
            #expect(history.classify(cursor: p, at: 0.055, lateralLimit: 3,
                                     tapHardwareDetected: false, foreignKeyDetected: false) == .onPath)
        }
        guard case .diverged = history.classify(cursor: point(18, 18), at: 0.055, lateralLimit: 3,
                                                tapHardwareDetected: false, foreignKeyDetected: false) else {
            Issue.record("A diagonal shortcut cut across the corner")
            return
        }
    }

    @Test func divergenceSeparatesLateralLagAndAge() {
        let result = straight().classify(cursor: point(45, 8), at: 0.05, lateralLimit: 6,
                                         tapHardwareDetected: false, foreignKeyDetected: false)
        guard case let .diverged(lateral, lag, age) = result else {
            Issue.record("Expected divergence")
            return
        }
        #expect(abs(lateral - 8) < 0.001)
        #expect(abs(lag - hypot(45, 8)) < 0.001)
        #expect(abs(age - 25) < 0.001)
    }

    @Test func expiredEmptyAndEvictedSamplesFailClosed() {
        var history = PostedCursorHistory()
        func check(_ cursor: ScreenPoint, at time: Double) {
            guard case .diverged = history.classify(cursor: cursor, at: time, lateralLimit: 6,
                                                    tapHardwareDetected: false, foreignKeyDetected: false) else {
                Issue.record("Expected divergence without a recent matching sample")
                return
            }
        }
        check(point(0), at: 0)
        history.record(point(0), at: 0)
        check(point(0), at: 0.25)
        history.record(point(100), at: 0.25)
        check(point(0), at: 0.25)
        check(point(50), at: 0.25)
        for i in 1...24 { history.record(point(200), at: 0.25 + Double(i) * 0.001) }
        check(point(100), at: 0.28)
    }
}
