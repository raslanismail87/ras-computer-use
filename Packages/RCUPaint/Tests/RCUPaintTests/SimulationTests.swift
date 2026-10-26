import Foundation
import Testing
@testable import RCUPaint

func samplePlan() -> PaintPlan {
    let palette = [SRGB8(200, 40, 40), SRGB8(40, 40, 200), SRGB8(20, 20, 20)].map { PaletteEntry(color: $0, name: "c") }
    return PaintPlan(width: 120, height: 80, palette: palette, layers: [
        PaintLayer(name: "Red", kind: .region, strokes: [
            PaintStroke(color: 0, width: 20, points: [Point(10, 20), Point(110, 20)], role: .edge),
            PaintStroke(color: 0, width: 6, points: [Point(60, 60)], role: .detail),
        ]),
        PaintLayer(name: "Blue", kind: .region, strokes: [
            PaintStroke(color: 1, width: 10, points: [Point(60, 5), Point(60, 75)], role: .edge),
        ]),
        PaintLayer(name: "Line Art", kind: .line, strokes: [
            PaintStroke(color: 2, width: 2, points: [Point(5, 40), Point(115, 40)], role: .line),
        ]),
    ])
}

@Suite struct SimulationTests {
    @Test func rendersLayersInOrder() {
        let plan = samplePlan()
        let all = Simulator.render(plan: plan)
        #expect(all.color(x: 60, y: 20) == SRGB8(40, 40, 200) && all.alpha(x: 60, y: 20) == 255)
        #expect(all.color(x: 20, y: 20) == SRGB8(200, 40, 40))
        #expect(all.color(x: 30, y: 40) == SRGB8(20, 20, 20))
        #expect(all.alpha(x: 5, y: 70) == 0)
        let first = Simulator.render(plan: plan, throughLayer: 0, background: .white)
        #expect(first.color(x: 60, y: 20) == SRGB8(200, 40, 40))
        #expect(first.color(x: 60, y: 60) == SRGB8(200, 40, 40))
        #expect(first.color(x: 30, y: 40) == .white && first.alpha(x: 30, y: 40) == 255)
        // A round cap reaches half the width past the endpoint; edges are hard (one anti-aliased pixel).
        #expect(all.alpha(x: 0, y: 20) >= 128)
        #expect(all.alpha(x: 30, y: 9) == 0 && all.alpha(x: 30, y: 10) == 255)
    }

    @Test func statsCountStateChanges() {
        let stats = samplePlan().stats
        #expect(stats.strokes == 4 && stats.lineStrokes == 1 && stats.brushStrokes == 3)
        #expect(stats.points == 7)
        #expect(stats.colorChanges == 3 && stats.sizeChanges == 4 && stats.toolChanges == 2)
        #expect(abs(stats.pathLength - (100 + 70 + 110)) < 1e-9)
        let w = OperationCostWeights()
        let expected = 4 * w.perStroke + 7 * w.perPoint + 4 * w.sizeChange + 3 * w.colorChange + 2 * w.toolChange
            + 3 * w.layerSetup
        #expect(abs(stats.estimatedSeconds - expected) < 1e-9)
    }

    @Test func screenGridRoundsToWholePoints() {
        let grid = ScreenGrid(pointsPerPixel: 0.5, originX: 10.3, originY: 4.6)
        #expect(grid.screenPoint(Point(3, 3)) == Point(12, 6))
        #expect(grid.snap(Point(3, 3)) == Point((12 - 10.3) / 0.5, (6 - 4.6) / 0.5))
        #expect(grid.snap([Point(3, 3), Point(3.2, 3.1), Point(9, 9)]).count == 2)
        let fine = ScreenGrid(pointsPerPixel: 4, originX: 0.25, originY: 0.75)
        for p in [Point(1.3, 7.9), Point(100.01, 0.49)] {
            let q = fine.snap(p)
            #expect(abs(q.x - p.x) <= 0.125 + 1e-9 && abs(q.y - p.y) <= 0.125 + 1e-9)
        }
        let plan = samplePlan()
        #expect(Simulator.render(plan: plan, grid: grid) == Simulator.render(plan: plan.snapped(to: grid)))
        #expect(Simulator.render(plan: plan, grid: grid) != Simulator.render(plan: plan))
    }

    @Test func tilingSplitsStrokesSeamlesslyInSerpentineOrder() throws {
        let plan = samplePlan()
        let grid = ScreenGrid(pointsPerPixel: 2)
        let tiled = try Tiling.split(plan: plan, grid: grid, viewportWidth: 120, viewportHeight: 110)
        #expect(tiled.tiles.count > 2)
        // Serpentine: consecutive tiles are neighbours.
        for (a, b) in zip(tiled.tiles, tiled.tiles.dropFirst()) {
            #expect(abs(a.row - b.row) + abs(a.column - b.column) == 1)
        }
        for piece in tiled.pieces {
            let viewport = tiled.tiles[piece.tile].viewport
            for p in piece.points {
                #expect(p.x >= viewport.minX && p.x <= viewport.maxX && p.y >= viewport.minY && p.y <= viewport.maxY)
            }
        }
        // Painting the pieces in plan order reproduces the plan exactly.
        var pieces = plan
        for l in pieces.layers.indices {
            pieces.layers[l].strokes = tiled.pieces.filter { $0.layer == l }.map {
                PaintStroke(color: $0.color, width: $0.width, points: $0.points, role: .edge)
            }
        }
        let original = Simulator.render(plan: plan), split = Simulator.render(plan: pieces)
        var maxDifference = 0
        for i in 0..<original.pixels.count { maxDifference = max(maxDifference, abs(Int(original.pixels[i]) - Int(split.pixels[i]))) }
        #expect(maxDifference <= 2)
        #expect(tiled.pieces.count > plan.stats.strokes)
        let layerSteps = tiled.steps(.layerMajor), colorSteps = tiled.steps(.colorMajor)
        #expect(Set(layerSteps.flatMap(\.pieces)) == Set(tiled.pieces.indices))
        #expect(Set(colorSteps.flatMap(\.pieces)) == Set(tiled.pieces.indices))
        #expect(TiledPlan.pans(layerSteps) <= TiledPlan.pans(colorSteps))
        #expect(throws: TilingError.self) {
            try Tiling.split(plan: plan, grid: grid, viewportWidth: 30, viewportHeight: 30)
        }
    }
}

@Suite struct PainterOrderTests {
    /// One layer: a wide red stroke, then a blue stroke crossing it, both spanning a tile seam.
    static func seamPlan() -> PaintPlan {
        let palette = [SRGB8(220, 30, 30), SRGB8(30, 30, 220)].map { PaletteEntry(color: $0, name: "c") }
        return PaintPlan(width: 120, height: 80, palette: palette, layers: [
            PaintLayer(name: "Paint", kind: .region, strokes: [
                PaintStroke(color: 0, width: 16, points: [Point(5, 40), Point(115, 40)], role: .edge),
                PaintStroke(color: 1, width: 16, points: [Point(5, 30), Point(115, 50)], role: .edge),
            ]),
        ])
    }

    static func maxDifference(_ a: RGBAImage, _ b: RGBAImage) -> Int {
        zip(a.pixels, b.pixels).map { abs(Int($0) - Int($1)) }.max() ?? 0
    }

    @Test func exactOrderStrategiesRenderThePlanInTheirActualExecutionOrder() throws {
        let plan = Self.seamPlan()
        let tiled = try Tiling.split(plan: plan, grid: ScreenGrid(pointsPerPixel: 2), viewportWidth: 140, viewportHeight: 200)
        #expect(tiled.tiles.count >= 2)
        // The same pieces painted in plan order are the reference: overlapping pieces of one stroke darken its
        // antialiased edge a little wherever they meet, whatever the order. Over white, as the quality metrics see it.
        var inPlanOrder = plan
        inPlanOrder.layers[0].strokes = tiled.pieces.map { PaintStroke(color: $0.color, width: $0.width, points: $0.points, role: .edge) }
        let expected = Simulator.render(plan: inPlanOrder, background: .white)
        for strategy in TileOrderStrategy.exactOrder {
            #expect(Self.maxDifference(Simulator.render(plan: tiled.executed(strategy, from: plan), background: .white), expected) <= 3, "\(strategy)")
        }
        // Tile-by-tile painting lands the red stroke's later pieces over the blue stroke near a seam.
        #expect(Self.maxDifference(Simulator.render(plan: tiled.executed(.tileMajor, from: plan), background: .white), expected) > 50)
    }

    @Test func theCheapestStrategyComesOnlyFromTheAllowedOnes() throws {
        let plan = Self.seamPlan()
        let tiled = try Tiling.split(plan: plan, grid: ScreenGrid(pointsPerPixel: 2), viewportWidth: 140, viewportHeight: 200)
        var w = OperationCostWeights()
        w.tileChange = 100
        #expect(tiled.cheapestStrategy(weights: w).strategy == .tileMajor || tiled.cheapestStrategy(weights: w).strategy == .layerMajor)
        #expect(TileOrderStrategy.exactOrder.contains(tiled.cheapestStrategy(weights: w, allowed: TileOrderStrategy.exactOrder).strategy))
    }
}
