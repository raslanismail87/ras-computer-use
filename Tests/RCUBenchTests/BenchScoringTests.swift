import Foundation
import Testing
@testable import RCUBench
@testable import RCUCore
import RCUServer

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
        #expect(throws: BenchTask.InvalidLevel.self) { try BenchTask(kind: .trace, level: 4, seed: 1) }
        #expect(throws: BenchTask.InvalidLevel.self) { try BenchTask(kind: .chase, level: 0, seed: 1) }
    }

    @Test func everythingFitsTheCanvas() throws {
        let c = BenchTask.canvas
        for seed in UInt64(1)...40 {
            for level in BenchKind.trace.levels {
                let outline = BenchScoring.outline(try #require(try BenchTask(kind: .trace, level: level, seed: seed).trace))
                #expect(!outline.isEmpty)
                #expect(outline.joined().allSatisfy { $0.x >= c.minX && $0.x <= c.maxX && $0.y >= c.minY && $0.y <= c.maxY })
            }
            for level in BenchKind.drag.levels {
                let d = try #require(try BenchTask(kind: .drag, level: level, seed: seed).drag)
                for p in [d.start, d.target] {
                    #expect(p.x - d.ringRadius >= c.minX && p.x + d.ringRadius <= c.maxX && p.y - d.ringRadius >= c.minY && p.y + d.ringRadius <= c.maxY)
                }
            }
            for level in BenchKind.scene.levels {
                let scene = try #require(try BenchTask(kind: .scene, level: level, seed: seed).scene)
                let outlines = BenchScoring.sceneOutlines(scene).flatMap { $0 }
                #expect(!outlines.isEmpty)
                #expect(outlines.joined().allSatisfy { $0.x >= c.minX && $0.x <= c.maxX && $0.y >= c.minY && $0.y <= c.maxY })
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

    @Test func resampleKeepsSpacingAcrossSegments() {
        let line = [ScreenPoint(x: 0, y: 0), ScreenPoint(x: 2.5, y: 0), ScreenPoint(x: 2.5, y: 2.5)]
        let samples = BenchScoring.resample([line])
        #expect(samples.count == 6)
        // Along the path, every sample is one point after the previous one, also across the corner.
        let expected = [ScreenPoint(x: 0, y: 0), ScreenPoint(x: 1, y: 0), ScreenPoint(x: 2, y: 0), ScreenPoint(x: 2.5, y: 0.5),
                        ScreenPoint(x: 2.5, y: 1.5), ScreenPoint(x: 2.5, y: 2.5)]
        #expect(zip(samples, expected).allSatisfy { $0.distance(to: $1) < 1e-9 })
        #expect(samples.last == line.last)
    }

    @Test func resampleGuardsAgainstNonPositiveOrNonFiniteSpacing() {
        let line = [ScreenPoint(x: 0, y: 0), ScreenPoint(x: 10, y: 0)]
        #expect(BenchScoring.resample([line], spacing: 0) == line)
        #expect(BenchScoring.resample([line], spacing: -2) == line)
        #expect(BenchScoring.resample([line], spacing: .nan) == line)
        #expect(BenchScoring.resample([line], spacing: .infinity) == line)
    }

    @Test func tracingTheOutlineItselfPasses() throws {
        for level in BenchKind.trace.levels {
            let task = try BenchTask(kind: .trace, level: level, seed: 2)
            let outline = BenchScoring.outline(try #require(task.trace))
            let events = outline.flatMap { Self.stroke($0) }
            let score = BenchScoring.score(task, events: events)
            #expect(score.passed, "\(task.name): \(score.headline)")
            #expect((score.metrics["meanError"] ?? 99) < 0.5)
        }
    }

    @Test func anOffsetTracePassesWithinToleranceAndFailsBeyond() throws {
        let task = try BenchTask(kind: .trace, level: 1, seed: 5)
        let outline = BenchScoring.outline(try #require(task.trace))
        func shifted(_ dx: Double) -> [BenchEvent] { outline.flatMap { Self.stroke($0.map { ScreenPoint(x: $0.x + dx, y: $0.y) }) } }
        #expect(BenchScoring.score(task, events: shifted(1.5)).passed)
        let far = BenchScoring.score(task, events: shifted(12))
        #expect(!far.passed)
        #expect((far.metrics["precision"] ?? 1) < 0.5)
    }

    @Test func halfAnOutlineIsPreciseButIncomplete() throws {
        let task = try BenchTask(kind: .trace, level: 1, seed: 5)
        let outline = BenchScoring.outline(try #require(task.trace))
        let all = outline.joined()
        let half = Array(all.prefix(all.count / 2))
        let score = BenchScoring.score(task, events: Self.stroke(half))
        #expect(!score.passed)
        #expect((score.metrics["precision"] ?? 0) > 0.95)
        #expect((score.metrics["coverage"] ?? 1) < 0.6)
    }

    @Test func nothingDrawnScoresZero() throws {
        let task = try BenchTask(kind: .trace, level: 2, seed: 1)
        let score = BenchScoring.score(task, events: [])
        #expect(!score.passed)
        #expect(score.metrics["f1"] == 0)
    }

    @Test func aDragFromTheHandleToTheRingPasses() throws {
        let task = try BenchTask(kind: .drag, level: 3, seed: 4)
        let d = try #require(task.drag)
        let mid = ScreenPoint(x: (d.start.x + d.target.x) / 2, y: (d.start.y + d.target.y) / 2)
        let score = BenchScoring.score(task, events: Self.stroke([d.start, mid, d.target]))
        #expect(score.passed, "\(score.headline)")
        #expect((score.metrics["error"] ?? 99) < 1e-9)
    }

    @Test func aDragKeepsTheOffsetItWasGrabbedAt() throws {
        let task = try BenchTask(kind: .drag, level: 1, seed: 4)
        let d = try #require(task.drag)
        let grab = ScreenPoint(x: d.start.x + 10, y: d.start.y - 5)
        let drop = ScreenPoint(x: d.target.x + 10, y: d.target.y - 5)
        #expect(BenchScoring.score(task, events: Self.stroke([grab, drop])).passed)
        // The same drop with the pointer at the target itself leaves the handle off by the grab offset.
        let off = BenchScoring.score(task, events: Self.stroke([grab, d.target]))
        #expect(!off.passed)
        #expect(abs((off.metrics["error"] ?? 0) - 125.0.squareRoot()) < 1e-9)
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

    @Test func foregroundCallsCountCallsThatUsedTheRealPointer() {
        #expect(BenchScoring.foregroundCalls([["background"], ["foreground", "background"], nil, ["accessibility"]]) == 1)
        #expect(BenchScoring.foregroundNote(0, oracle: true, asked: false) == nil)
        #expect(BenchScoring.foregroundNote(2, oracle: true, asked: false)?.contains("regression") == true)
        #expect(BenchScoring.foregroundNote(2, oracle: false, asked: false) == ", 2 call(s) took the real pointer")
        #expect(BenchScoring.foregroundNote(2, oracle: true, asked: true)?.contains("regression") == false)
    }

    @Test func sceneRequiresAllShapesTraced() throws {
        let task = try BenchTask(kind: .scene, level: 1, seed: 3)
        let scene = try #require(task.scene)
        let perShape = BenchScoring.sceneOutlines(scene)
        let fullEvents = perShape.flatMap { $0 }.flatMap { Self.stroke($0) }
        let fullScore = BenchScoring.score(task, events: fullEvents)
        #expect(fullScore.passed, "\(fullScore.headline)")
        #expect((fullScore.metrics["minShapeCoverage"] ?? 0) >= 0.95)
        // Missing one shape fails minShapeCoverage even if overall F1 is decent.
        let partialEvents = perShape.dropLast().flatMap { $0 }.flatMap { Self.stroke($0) }
        let partialScore = BenchScoring.score(task, events: partialEvents)
        #expect(!partialScore.passed)
        #expect((partialScore.metrics["minShapeCoverage"] ?? 1) < 0.1)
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

@Suite struct BenchDriverTests {
    @Test func oracleProgramsParse() throws {
        for kind in [BenchKind.trace, .drag, .scene] {
            for level in kind.levels {
                let task = try BenchTask(kind: kind, level: level, seed: 1)
                let program = try #require(BenchDriver.oracle(task))
                let call = try GoalArguments.act(program: program.text, app: "1", inputs: program.inputs)
                #expect(call.program.steps.count == 1, "\(task.name)")
            }
        }
        for level in BenchKind.regions.levels {
            let task = try BenchTask(kind: .regions, level: level, seed: 1)
            let program = try #require(BenchDriver.oracle(task))
            let call = try GoalArguments.act(program: program.text, app: "1", inputs: program.inputs)
            #expect(call.program.steps.count == task.regions?.targets.count, "\(task.name)")
        }
        #expect(BenchDriver.oracle(try BenchTask(kind: .chase, level: 2, seed: 1)) == nil)
        #expect(try GoalArguments.act(program: BenchDriver.click(at: ScreenPoint(x: 240, y: 180)).text, app: "1").program.steps.first?.action == .click)
    }

    @Test func pointsAreCanvasFractions() {
        #expect(BenchDriver.point(ScreenPoint(x: 120, y: 90)) == "@AXGroup\"Canvas\"@(0.250000,0.250000)")
        #expect(BenchDriver.point(ScreenPoint(x: -5, y: 400)) == "@AXGroup\"Canvas\"@(0.000000,1.000000)")
    }
}
