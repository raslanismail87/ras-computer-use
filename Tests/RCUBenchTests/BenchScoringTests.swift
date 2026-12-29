import Foundation
import Testing
@testable import RCUBench
@testable import RCUCore
@Suite struct BenchTaskTests {
    @Test func sameSeedSameTask() throws {
        for kind in BenchKind.allCases {
            for level in kind.levels {
                #expect(try BenchTask(kind: kind, level: level, seed: 7) == BenchTask(kind: kind, level: level, seed: 7))
                #expect(try BenchTask(kind: kind, level: level, seed: 7) != BenchTask(kind: kind, level: level, seed: 8))
            }
        }
    }

    @Test func unknownLevelIsRefused() {
        #expect(throws: BenchTask.InvalidLevel.self) { try BenchTask(kind: .chase, level: 0, seed: 1) }
    }

    @Test func everythingFitsTheCanvas() throws {
        let c = BenchTask.canvas
        for seed in UInt64(1)...40 {
            for level in BenchKind.drag.levels {
                let d = try #require(try BenchTask(kind: .drag, level: level, seed: seed).drag)
                for p in [d.start, d.target] {
                    #expect(p.x - d.ringRadius >= c.minX && p.x + d.ringRadius <= c.maxX && p.y - d.ringRadius >= c.minY && p.y + d.ringRadius <= c.maxY)
                }
            }
            for level in BenchKind.regions.levels {
                let regions = try #require(try BenchTask(kind: .regions, level: level, seed: seed).regions)
                #expect(!regions.targets.isEmpty)
                for target in regions.targets {
                    #expect(target.polygon.allSatisfy { $0.x >= c.minX && $0.x <= c.maxX && $0.y >= c.minY && $0.y <= c.maxY })
                    #expect(BenchScoring.pointInPolygon(target.seedPoint, target.polygon))
                }
            }
        }
    }

    @Test func theDotBouncesInsideTheCanvasAtItsSpeed() throws {
        let chase = try #require(try BenchTask(kind: .chase, level: 4, seed: 3).chase)
        #expect(abs(chase.speed - 400) < 1e-9)
        let c = BenchTask.canvas
        var previous = chase.position(at: 0)
        for i in 1...2000 {
            let p = chase.position(at: Double(i) / 200)
            #expect(p.x >= c.minX + chase.radius - 1e-9 && p.x <= c.maxX - chase.radius + 1e-9)
            #expect(p.y >= c.minY + chase.radius - 1e-9 && p.y <= c.maxY - chase.radius + 1e-9)
            // Folding at a wall only shortens a step.
            #expect(p.distance(to: previous) <= chase.speed / 200 + 1e-9)
            previous = p
        }
        let still = try #require(try BenchTask(kind: .chase, level: 1, seed: 3).chase)
        #expect(still.position(at: 0) == still.position(at: 30))
    }
}

@Suite struct BenchScoringTests {
    static func stroke(_ points: [ScreenPoint], from t: Double = 0) -> [BenchEvent] {
        points.enumerated().map { i, p in
            BenchEvent(kind: i == 0 ? .down : (i == points.count - 1 ? .up : .drag), t: t + Double(i) * 0.01, x: p.x, y: p.y)
        }
    }

    static func click(_ p: ScreenPoint, at t: Double) -> [BenchEvent] {
        [BenchEvent(kind: .down, t: t, x: p.x, y: p.y), BenchEvent(kind: .up, t: t + 0.05, x: p.x, y: p.y)]
    }

    @Test func aDragFromTheHandleToTheRingPasses() throws {
        let task = try BenchTask(kind: .drag, level: 3, seed: 4)
        let d = try #require(task.drag)
        let mid = ScreenPoint(x: (d.start.x + d.target.x) / 2, y: (d.start.y + d.target.y) / 2)
        let score = BenchScoring.score(task, events: Self.stroke([d.start, mid, d.target, d.target]))
        #expect(score.passed, "\(score.headline)")
        #expect((score.metrics["error"] ?? 99) < 1e-9)
    }

    @Test func aDragKeepsTheOffsetItWasGrabbedAt() throws {
        let task = try BenchTask(kind: .drag, level: 1, seed: 4)
        let d = try #require(task.drag)
        let grab = ScreenPoint(x: d.start.x + 10, y: d.start.y - 5)
        let drop = ScreenPoint(x: d.target.x + 10, y: d.target.y - 5)
        #expect(BenchScoring.score(task, events: Self.stroke([grab, drop, drop])).passed)
        #expect(!BenchScoring.score(task, events: Self.stroke([grab, drop])).passed)
        #expect(!BenchScoring.score(task, events: Self.stroke([grab, grab, drop])).passed)
        // The same drop with the pointer at the target itself leaves the handle off by the grab offset.
        let off = BenchScoring.score(task, events: Self.stroke([grab, d.target, d.target]))
        #expect(!off.passed)
        #expect(abs((off.metrics["error"] ?? 0) - 125.0.squareRoot()) < 1e-9)
    }

    @Test func aDragNeedsOneCompleteContact() throws {
        let task = try BenchTask(kind: .drag, level: 2, seed: 8)
        let drag = try #require(task.drag)
        let events = Self.stroke([drag.start, drag.target, drag.target])
        let interrupted = BenchScoring.score(task, events: Array(events.dropLast()))
        #expect(!interrupted.passed)
        #expect(interrupted.metrics["error"] == 0)
        #expect(interrupted.metrics["releases"] == 0)
        #expect(!BenchScoring.score(task, events: events + Self.click(drag.target, at: 1)).passed)
        #expect(!BenchScoring.score(task, events: [events[1]] + events).passed)
        var wrongButton = events
        wrongButton[2].button = 1
        #expect(!BenchScoring.score(task, events: wrongButton).passed)
    }

    @Test func regionsRequireExactlyOneMatchedPressAndReleaseInsideEachTarget() throws {
        let task = try BenchTask(kind: .regions, level: 1, seed: 4)
        let points = try #require(task.regions).targets.map(\.seedPoint)
        let clicks = points.enumerated().flatMap { Self.click($1, at: Double($0)) }
        #expect(BenchScoring.score(task, events: clicks).passed)
        #expect(!BenchScoring.score(task, events: clicks + Self.click(points[0], at: 4)).passed)
        #expect(!BenchScoring.score(task, events: Array(clicks.dropLast())).passed)
        var mismatched = clicks
        mismatched[1] = Self.click(points[1], at: 0)[1]
        #expect(!BenchScoring.score(task, events: mismatched).passed)
        var crossed = clicks
        crossed.swapAt(1, 2)
        #expect(!BenchScoring.score(task, events: crossed).passed)
    }

    @Test func aPressBesideTheHandleMovesNothing() throws {
        let task = try BenchTask(kind: .drag, level: 3, seed: 4)
        let d = try #require(task.drag)
        let beside = ScreenPoint(x: d.start.x + d.side, y: d.start.y)
        let score = BenchScoring.score(task, events: Self.stroke([beside, d.target]))
        #expect(!score.passed)
        #expect(score.metrics["grabs"] == 0)
        #expect(score.headline.hasPrefix("handle not moved"))
    }

    @Test func chaseClicksAreJudgedWhereTheDotWasWhenTheyArrived() throws {
        let task = try BenchTask(kind: .chase, level: 3, seed: 9)
        let chase = try #require(task.chase)
        let onTime = (1...5).flatMap { i in Self.click(chase.position(at: Double(i)), at: Double(i)) }
        let score = BenchScoring.score(task, events: onTime)
        #expect(score.passed)
        #expect(score.metrics["hits"] == 5)
        #expect(score.metrics["doneAt"] == 5)
        // Aimed where the dot was 0.3 s before the click arrived: 54 pt behind at 180 pt/s, beyond its 14 pt radius.
        let late = (1...5).flatMap { i in Self.click(chase.position(at: Double(i)), at: Double(i) + 0.3) }
        let missed = BenchScoring.score(task, events: late)
        #expect(missed.metrics["hits"] ?? 0 < 5)
        #expect(missed.metrics["hitRate"] ?? 1 < 1)
    }

    @Test func eventsRoundTripAsJSONLines() throws {
        let e = BenchEvent(kind: .ready, t: 0, pid: 42, window: 7, uptime: 1234.5)
        #expect(try JSONDecoder().decode(BenchEvent.self, from: JSONEncoder().encode(e)) == e)
    }

    @Test func findNeedsOneNumberedExactName() {
        let native = "frame 19 · Example\n@1 Button Mirror options [3,20]\nHint · Mirror [8,6]"
        let custom = "\n@2 Text Mirror [120,34]"
        #expect(BenchScoring.exactMatches("Mirror", in: native) == 0)
        #expect(BenchScoring.exactMatches("MIRROR", in: native + custom) == 1)
        #expect(BenchScoring.exactMatches("Mirror", in: native + custom + "\n@3* Button Mirror [22,44]") == 2)
    }

    @Test func findRequiresTheRequestedControlToReceiveOneClick() throws {
        for seed in UInt64(1)...10 {
            let task = try BenchTask(kind: .find, level: 1, seed: seed)
            let find = try #require(task.find)
            let target = try #require(find.buttons.first { $0.title == find.requested })
            let other = try #require(find.buttons.first { $0.title != find.requested })
            let hit = Self.click(target.bounds.center, at: 1)
            let wrong = Self.click(other.bounds.center, at: 2)
            #expect(BenchScoring.score(task, events: hit).passed)
            #expect(!BenchScoring.score(task, events: []).passed)
            #expect(!BenchScoring.score(task, events: wrong).passed)
            #expect(!BenchScoring.score(task, events: [hit[0], wrong[1]]).passed)
            #expect(!BenchScoring.score(task, events: hit + wrong).passed)
        }
    }

    @Test func regionsScoreConcavePolygonInteriorAndRejectMisses() throws {
        let task = try BenchTask(kind: .regions, level: 2, seed: 2)
        let regions = try #require(task.regions)
        // Verify level 2's L-shape seed is inside while its bounding-box centroid is outside.
        let lShape = try #require(regions.targets.first { $0.label == "l-shape" })
        let xs = lShape.polygon.map(\.x), ys = lShape.polygon.map(\.y)
        let bboxCenter = ScreenPoint(x: ((xs.min() ?? 0) + (xs.max() ?? 0)) / 2,
                                     y: ((ys.min() ?? 0) + (ys.max() ?? 0)) / 2)
        #expect(BenchScoring.pointInPolygon(lShape.seedPoint, lShape.polygon))
        #expect(!BenchScoring.pointInPolygon(bboxCenter, lShape.polygon))
        // Clicking every seed passes.
        let hits = regions.targets.enumerated().flatMap { i, t in Self.click(t.seedPoint, at: Double(i + 1)) }
        let pass = BenchScoring.score(task, events: hits)
        #expect(pass.passed, "\(pass.headline)")
        #expect(pass.metrics["misses"] == 0)
        // Clicking bounding-box center instead of L-shape seed misses.
        let badClicks = [Self.click(bboxCenter, at: 1)] + regions.targets.dropFirst().enumerated().map { i, t in
            Self.click(t.seedPoint, at: Double(i + 2))
        }
        let fail = BenchScoring.score(task, events: badClicks.flatMap { $0 })
        #expect(!fail.passed)
        #expect(fail.metrics["misses"] == 1)
    }
}
