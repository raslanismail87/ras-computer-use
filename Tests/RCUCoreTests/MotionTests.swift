import Testing
@testable import RCUCore

@Suite struct MotionTests {
    private let a = ScreenPoint(x: 0, y: 0)
    private let b = ScreenPoint(x: 720, y: 0)

    @Test func approachSlowsForPrecisionAndLandsExactly() throws {
        let fine = Motion.approach(from: a, to: b, width: 7)
        let wide = Motion.approach(from: a, to: b, width: 66)
        #expect(fine.last?.point == b)
        #expect(try #require(fine.last?.time) > #require(wide.last?.time))
        let middle = fine.count / 2
        let peak = fine[middle].point.distance(to: fine[middle-1].point)
        #expect(peak > fine[0].point.distance(to: a))
        #expect(peak > fine[fine.count-2].point.distance(to: b))
    }

    @Test(arguments: [60.0, 90.0, 120.0])
    func redundantPointsDoNotChangeTiming(hz: Double) throws {
        let plain = try Motion.drag([a, b], durationMs: nil, hz: hz)
        let repeated = try Motion.drag([a, a, .init(x: 100, y: 0), .init(x: 400, y: 0), b], durationMs: nil, hz: hz)
        #expect(plain.count == repeated.count)
        for (lhs, rhs) in zip(plain, repeated) {
            #expect(abs(lhs.time - rhs.time) < 1e-8)
            #expect(lhs.point.distance(to: rhs.point) < 1e-6)
        }
    }

    @Test func slowCornersRemainExact() throws {
        let c = ScreenPoint(x: 720, y: 320)
        let samples = try Motion.drag([a, b, c], durationMs: 1200, hz: 120)
        #expect(samples.contains { $0.point == b })
        #expect(samples.allSatisfy { $0.point.x == 720 || $0.point.y == 0 })
        #expect(samples.last?.point == c)
        #expect(samples.last?.time == 1.2)
        #expect(throws: DesktopError.self) { try Motion.drag([a, a], durationMs: nil, hz: 120) }
    }

    @Test func bendDoesNotOvershootOrReverse() throws {
        let c = ScreenPoint(x: 350, y: 140)
        let samples = try Motion.drag([a, c, b], durationMs: 760, hz: 120)
        #expect(samples.allSatisfy { (0...140).contains($0.point.y) })
        #expect(zip(samples, samples.dropFirst()).allSatisfy { $0.time < $1.time && $0.point.x <= $1.point.x })
        #expect(samples.contains { (172...185).contains($0.point.x) && $0.point.y > 80 })
    }
}

@Suite struct PrecisionTests {
    @Test(arguments: [30.0,60.0,90.0,120.0])
    func visitsBendsAndBoundsSpatialGaps(rate: Double) throws {
        let points = [ScreenPoint(x: -64,y: 12), .init(x: 21,y: 37), .init(x: 80,y: 32), .init(x: 520,y: 58)]
        let samples = try Motion.drag(points, durationMs: 180, hz: rate)
        let visited = samples.map(\.point).filter { points.contains($0) }
        #expect(visited == points)
        for (a,b) in zip(samples,samples.dropFirst()) {
            #expect(b.point.distance(to: a.point) <= 10.00001)
            #expect(b.time > a.time)
        }
        #expect(samples.last?.time == 0.18)
    }

    @Test func wheelTotalsAndMonotonicity() {
        for delta in [1,23,24,25,48,95,241,1060,8000,-1,-8000] {
            let steps = WheelPlan(dx: -delta/3, dy: delta).steps
            #expect(steps.reduce(0) { $0 + $1.dx } == -delta/3)
            #expect(steps.reduce(0) { $0 + $1.dy } == delta)
            #expect(steps.allSatisfy { abs($0.dy) <= 36 && $0.dy * delta >= 0 && $0.dx * delta <= 0 })
            #expect(steps.allSatisfy { $0.dy != 0 || $0.dx != 0 })
        }
    }

    @Test func regionUsesLatestZoomAndNegativeOrigin() throws {
        let view = LiveView(bounds: .init(x: -200,y: -100,width: 200,height: 100), width: 400, height: 200)
        #expect(try view.screen(.init(x: 20,y: 80,width: 380,height: 120)) == ScreenRect(x: -190,y: -60,width: 190,height: 60))
        #expect(throws: DesktopError.self) { try view.screen(.init(x: 12,y: 0,width: 389,height: 1)) }
    }

    @Test func checkpointPreservesEarlierTurns() throws {
        let points = [ScreenPoint(x:30,y:20), .init(x:420,y:120), .init(x:410,y:30), .init(x:260,y:210)]
        let samples = try Motion.drag(points, durationMs: nil, hz: 60)
        let stop = Motion.approachCheckpoint(samples, waypoints: points)
        #expect(stop < samples.count - 1)
        #expect(points.dropLast().allSatisfy { p in samples[0...stop].contains { $0.point == p } })
        #expect(Motion.length(samples[0...stop]) > Motion.length(samples[stop...]))
    }
}
