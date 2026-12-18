import CoreGraphics
import Foundation
import os
import RCUCore
@testable import RCUMac
import Testing

@Suite("Natural pointer kinematics and tap handover")
struct NaturalPointerKinematicsTests {
    @Test func asymmetricGlideSkewAndFittsAndOvershoot() {
        let a = ScreenPoint(x: 100, y: 200)
        let b = ScreenPoint(x: 600, y: 200)
        let pts = EventPoster.glidePoints(from: a, to: b, seed: 3)
        #expect(pts.last == b)
        // Skewed profile: peak speed occurs before or near midpoint, and final step is gentler than initial launch.
        let steps = zip([a] + pts.dropLast(), pts).map { $0.distance(to: $1) }
        let peakIdx = steps.enumerated().max(by: { $0.element < $1.element })?.offset ?? 0
        #expect(Double(peakIdx) / Double(steps.count) <= 0.50)
        #expect(steps.last! < steps[peakIdx])

        // Fitts's Law: smaller target yields at least as many steps as a large target.
        let smallPts = EventPoster.glidePoints(from: a, to: b, seed: 3, targetSize: 6)
        let largePts = EventPoster.glidePoints(from: a, to: b, seed: 3, targetSize: 400)
        #expect(smallPts.count >= largePts.count)

        // Overshoot seed exists and always returns cleanly to exact destination `b`.
        var sawOvershoot = false
        for seed in 0..<32 {
            let candidate = EventPoster.glidePoints(from: a, to: b, seed: seed, allowOvershoot: true)
            #expect(candidate.last == b)
            if candidate.contains(where: { $0.x > b.x + 0.5 }) {
                sawOvershoot = true
                #expect(candidate.allSatisfy { $0.x <= b.x + 3.5 })
                break
            }
        }
        #expect(sawOvershoot)
    }

    @Test func clickGlidesBeforePressingModifiersAndScrollGlidesWithPhases() async throws {
        let events = OSAllocatedUnfairLock(initialState: [(CGEventType, CGEventFlags, Int64, Int64)]())
        let poster = EventPoster(sink: { e, _ in
            let ty = e.type
            let fl = e.flags
            let phase = e.getIntegerValueField(.scrollWheelEventScrollPhase)
            let dy = e.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
            events.withLock { $0.append((ty, fl, phase, dy)) }
        }, label: "test.natural.kinematics")
        poster.humanGlideEnabled = true
        poster.strokeFloorMicros = 1
        poster.modifierHeldByPerson = { false }
        poster.currentCursor = { ScreenPoint(x: 20, y: 20) }

        try await poster.run {
            try $0.click(ScreenPoint(x: 320, y: 220), button: .left, count: 1, modifiers: [.option], target: .hid)
        }
        let clickLog = events.withLock { $0 }
        let firstMoveIdx = try #require(clickLog.firstIndex(where: { $0.0 == .mouseMoved }))
        let firstModIdx = try #require(clickLog.firstIndex(where: { $0.0 == .keyDown || $0.0 == .flagsChanged || $0.1.contains(.maskAlternate) }))
        let mouseDownIdx = try #require(clickLog.firstIndex(where: { $0.0 == .leftMouseDown }))
        #expect(firstMoveIdx < firstModIdx, "cursor must glide before pressing modifiers")
        #expect(firstModIdx <= mouseDownIdx)

        events.withLock { $0.removeAll() }
        try await poster.run {
            try $0.scroll(ScreenPoint(x: 400, y: 300), dx: 0, dy: 420, modifiers: [], target: .hid)
        }
        let scrollLog = events.withLock { $0 }
        let scrollMoves = scrollLog.filter { $0.0 == .mouseMoved }
        let scrollWheels = scrollLog.filter { $0.0 == .scrollWheel }
        #expect(scrollMoves.count >= 3, "foreground scroll should glide instead of teleporting")
        #expect(scrollWheels.count >= 4)
        #expect(scrollWheels.first?.2 == 1 && scrollWheels.last?.2 == 8)

        // Exact integer sum preserved across eased scroll ticks.
        let ticks = EventPoster.scrollTicks(totalX: -137, totalY: 503)
        #expect(ticks.reduce(0) { $0 + Int($1.dx) } == -137)
        #expect(ticks.reduce(0) { $0 + Int($1.dy) } == 503)
        #expect(abs(Int(ticks.first!.dy)) >= abs(Int(ticks.last!.dy)))
    }

    @Test func interruptMonitorClassifiesTapEventsByNonce() {
        let nonce: Int64 = 0x1234_5678
        #expect(InterruptMonitor.classifyTapEvent(type: .mouseMoved, sourceUserData: nonce, ownNonce: nonce) == .ignored)
        #expect(InterruptMonitor.classifyTapEvent(type: .keyDown, sourceUserData: nonce, ownNonce: nonce) == .ignored)
        #expect(InterruptMonitor.classifyTapEvent(type: .mouseMoved, sourceUserData: 0, ownNonce: nonce) == .hardwarePointer)
        #expect(InterruptMonitor.classifyTapEvent(type: .scrollWheel, sourceUserData: 0, ownNonce: nonce) == .hardwarePointer)
        #expect(InterruptMonitor.classifyTapEvent(type: .leftMouseDown, sourceUserData: 0, ownNonce: nonce) == .hardwarePointer)
        #expect(InterruptMonitor.classifyTapEvent(type: .keyDown, sourceUserData: 0, ownNonce: nonce) == .keyDown)
    }
}
