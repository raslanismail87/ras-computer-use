import Foundation

public enum TileOrderStrategy: String, Codable, Sendable, CaseIterable {
    /// Strategies that keep the plan's painter's order across tile seams; the others need a correction pass to repair
    /// the seams where a piece of an earlier colour lands over a later one.
    public static let exactOrder: Set<TileOrderStrategy> = [.colorMajor, .groupMajor]

    /// Visit every tile once (serpentine) and paint all layers there. Fewest pans, but layers are re-selected per
    /// tile; same-layer seams behave as in `layerMajor`.
    case tileMajor
    /// Per layer, visit tiles serpentine and paint that layer's pieces in plan order. Fewest pans; at tile seams a
    /// piece of an earlier colour can land after a later colour of the same layer was painted in the neighbour tile.
    case layerMajor
    /// Per layer and per colour run, visit tiles serpentine. Keeps painter's order exact across seams.
    case colorMajor
    /// Per layer and per run of equal colour and width, visit tiles serpentine. Fewest state changes; exact
    /// painter's order across seams except within one colour (where order does not matter).
    case groupMajor
}

/// A plan split into viewport-sized tiles for painting at a zoom where the whole canvas does not fit on screen.
public struct TiledPlan: Codable, Sendable, Equatable {
    public struct Tile: Codable, Sendable, Equatable {
        /// Position in the serpentine visiting order.
        public var index: Int
        public var row: Int
        public var column: Int
        /// Image-space area whose pieces belong to this tile.
        public var core: Rect
        /// Image-space area to show in the viewport (centred on the core, viewport-sized).
        public var viewport: Rect
    }

    public struct Piece: Codable, Sendable, Equatable {
        public var tile: Int
        public var layer: Int
        /// Index of the source stroke within its layer.
        public var stroke: Int
        public var color: Int
        public var width: Double
        public var points: [Point]
    }

    public struct Step: Codable, Sendable, Equatable {
        public var tile: Int
        public var layer: Int
        /// Indices into `pieces`, in painting order.
        public var pieces: [Int]
    }

    public var pointsPerPixel: Double
    public var viewportWidth: Double
    public var viewportHeight: Double
    public var tiles: [Tile]
    /// Every piece in plan order (layer, stroke, position along the stroke).
    public var pieces: [Piece]

    /// Execution sequence for a strategy; consecutive steps on different tiles imply a pan.
    public func steps(_ strategy: TileOrderStrategy) -> [Step] {
        let layers = Set(pieces.map(\.layer)).sorted()
        var steps: [Step] = []
        if strategy == .tileMajor {
            for tile in tiles.indices {
                for layer in layers {
                    let selected = pieces.indices.filter { pieces[$0].tile == tile && pieces[$0].layer == layer }
                    if !selected.isEmpty { steps.append(Step(tile: tile, layer: layer, pieces: selected)) }
                }
            }
            return steps
        }
        var forward = true
        for layer in layers {
            let indices = pieces.indices.filter { pieces[$0].layer == layer }
            var runs: [[Int]] = []
            switch strategy {
            case .layerMajor, .tileMajor:
                runs = [indices]
            case .colorMajor, .groupMajor:
                for i in indices {
                    if let last = runs.last?.last, pieces[last].color == pieces[i].color,
                       strategy == .colorMajor || pieces[last].width == pieces[i].width {
                        runs[runs.count - 1].append(i)
                    } else {
                        runs.append([i])
                    }
                }
            }
            for run in runs {
                let order = forward ? tiles.indices.map { $0 } : tiles.indices.reversed().map { $0 }
                for tile in order {
                    let selected = run.filter { pieces[$0].tile == tile }
                    if !selected.isEmpty { steps.append(Step(tile: tile, layer: layer, pieces: selected)) }
                }
                forward.toggle()
            }
        }
        return steps
    }

    /// Number of viewport changes a step sequence needs (including the first positioning).
    public static func pans(_ steps: [Step]) -> Int {
        var count = 0, current = -1
        for step in steps where step.tile != current {
            count += 1
            current = step.tile
        }
        return count
    }

    public struct Estimate: Codable, Sendable, Equatable {
        public var strokes = 0
        public var points = 0
        public var sizeChanges = 0
        public var colorChanges = 0
        public var layerSelections = 0
        public var pans = 0
        public var seconds = 0.0
    }

    /// The strategy with the lowest estimated execution time among `allowed` (all strategies by default).
    public func cheapestStrategy(layerKinds: [LayerKind] = [], weights: OperationCostWeights = .init(),
                                 allowed: Set<TileOrderStrategy> = Set(TileOrderStrategy.allCases))
        -> (strategy: TileOrderStrategy, estimate: Estimate) {
        let candidates = TileOrderStrategy.allCases.filter(allowed.contains)
        return (candidates.isEmpty ? [.colorMajor] : candidates).map { ($0, estimate($0, layerKinds: layerKinds, weights: weights)) }
            .min { $0.1.seconds < $1.1.seconds }!
    }

    /// The plan as a strategy paints it: per layer, its pieces in execution order, each as one stroke. Layers keep
    /// their stacking order, so only the order within a layer can differ from the plan.
    public func executed(_ strategy: TileOrderStrategy, from plan: PaintPlan) -> PaintPlan {
        var out = plan
        var strokes: [[PaintStroke]] = Array(repeating: [], count: plan.layers.count)
        for step in steps(strategy) {
            for i in step.pieces {
                let piece = pieces[i]
                guard piece.layer < plan.layers.count, piece.stroke < plan.layers[piece.layer].strokes.count else { continue }
                var s = plan.layers[piece.layer].strokes[piece.stroke]
                s.points = piece.points
                strokes[piece.layer].append(s)
            }
        }
        for i in out.layers.indices { out.layers[i].strokes = strokes[i] }
        return out
    }

    /// Execution cost of a strategy: drags, points and state changes in step order, plus pans and layer work.
    public func estimate(_ strategy: TileOrderStrategy, layerKinds: [LayerKind] = [],
                         weights: OperationCostWeights = .init()) -> Estimate {
        let steps = steps(strategy)
        var e = Estimate()
        var color: Int?, width: Double?, layer: Int?, tool: LayerKind?
        var toolChanges = 0
        var created = Set<Int>()
        for step in steps {
            if layer != step.layer {
                e.layerSelections += 1
                layer = step.layer
            }
            created.insert(step.layer)
            let kind = step.layer < layerKinds.count ? layerKinds[step.layer] : .region
            if tool != kind {
                toolChanges += 1
                tool = kind
            }
            for index in step.pieces {
                let piece = pieces[index]
                e.strokes += 1
                e.points += piece.points.count
                if color != piece.color { e.colorChanges += 1 }
                if width != piece.width { e.sizeChanges += 1 }
                color = piece.color
                width = piece.width
            }
        }
        e.pans = Self.pans(steps)
        e.seconds = Double(e.strokes) * weights.perStroke + Double(e.points) * weights.perPoint
            + Double(e.sizeChanges) * weights.sizeChange + Double(e.colorChanges) * weights.colorChange
            + Double(toolChanges) * weights.toolChange + Double(created.count) * weights.layerSetup
            + Double(max(0, e.layerSelections - created.count)) * weights.layerSwitch
            + Double(e.pans) * weights.tileChange
        return e
    }
}

public enum TilingError: Error, CustomStringConvertible {
    case viewportTooSmall

    public var description: String { "the viewport cannot hold a tile plus the brush overlap at this scale" }
}

public enum Tiling {
    /// Splits strokes at tile borders. Each piece is extended past the border by at least its brush radius along
    /// the path (round caps make the overlap seamless) and assigned to exactly one tile; tiles are numbered in
    /// serpentine order (rows top to bottom, alternating direction).
    /// - Parameter margin: extra image-space clearance between extended pieces and the viewport edge.
    public static func split(plan: PaintPlan, grid: ScreenGrid, viewportWidth: Double, viewportHeight: Double,
                             margin: Double = 2) throws -> TiledPlan {
        let s = grid.pointsPerPixel
        let maxRadius = plan.layers.flatMap(\.strokes).map(\.width).max().map { $0 / 2 } ?? 0
        let clearance = maxRadius + 0.5 + margin
        let viewW = viewportWidth / s, viewH = viewportHeight / s
        let maxCoreW = viewW - 2 * clearance, maxCoreH = viewH - 2 * clearance
        guard maxCoreW >= 1, maxCoreH >= 1 else { throw TilingError.viewportTooSmall }
        let width = Double(plan.width), height = Double(plan.height)
        let columns = max(1, Int(ceil(width / maxCoreW))), rows = max(1, Int(ceil(height / maxCoreH)))
        let coreW = width / Double(columns), coreH = height / Double(rows)

        var tileIndex = [[Int]](repeating: [Int](repeating: 0, count: columns), count: rows)
        var tiles: [TiledPlan.Tile] = []
        for row in 0..<rows {
            let cols = row % 2 == 0 ? Array(0..<columns) : Array((0..<columns).reversed())
            for column in cols {
                let core = Rect(x: Double(column) * coreW, y: Double(row) * coreH, width: coreW, height: coreH)
                let viewport = Rect(x: core.midX - viewW / 2, y: core.midY - viewH / 2, width: viewW, height: viewH)
                tileIndex[row][column] = tiles.count
                tiles.append(TiledPlan.Tile(index: tiles.count, row: row, column: column, core: core, viewport: viewport))
            }
        }
        func tile(at p: Point) -> Int {
            let column = min(columns - 1, max(0, Int(floor(p.x / coreW))))
            let row = min(rows - 1, max(0, Int(floor(p.y / coreH))))
            return tileIndex[row][column]
        }

        var pieces: [TiledPlan.Piece] = []
        for (l, layer) in plan.layers.enumerated() {
            for (k, stroke) in layer.strokes.enumerated() {
                for (t, points) in split(stroke.points, coreW: coreW, coreH: coreH, overlap: stroke.width / 2 + 0.5,
                                         tileOf: tile) {
                    pieces.append(TiledPlan.Piece(tile: t, layer: l, stroke: k, color: stroke.color, width: stroke.width,
                                                  points: points))
                }
            }
        }
        return TiledPlan(pointsPerPixel: s, viewportWidth: viewportWidth, viewportHeight: viewportHeight,
                         tiles: tiles, pieces: pieces)
    }

    static func split(_ points: [Point], coreW: Double, coreH: Double, overlap: Double,
                      tileOf: (Point) -> Int) -> [(Int, [Point])] {
        guard let first = points.first else { return [] }
        if points.count == 1 || points.allSatisfy({ $0 == first }) { return [(tileOf(first), points)] }
        // Cut every segment where it crosses a core boundary.
        var cut: [Point] = [first]
        for (a, b) in zip(points, points.dropFirst()) {
            var ts: [Double] = []
            for (pa, pb, size) in [(a.x, b.x, coreW), (a.y, b.y, coreH)] where pa != pb {
                let lo = min(pa, pb), hi = max(pa, pb)
                var k = floor(lo / size) + 1
                while k * size < hi {
                    ts.append((k * size - pa) / (pb - pa))
                    k += 1
                }
            }
            for t in ts.sorted() where t > 1e-9 && t < 1 - 1e-9 { cut.append(a + (b - a) * t) }
            cut.append(b)
        }
        // Group consecutive sub-segments by the tile of their midpoint.
        var runs: [(tile: Int, start: Int, end: Int)] = []
        for i in 0..<(cut.count - 1) {
            let t = tileOf((cut[i] + cut[i + 1]) * 0.5)
            if let last = runs.last, last.tile == t { runs[runs.count - 1].end = i + 1 } else { runs.append((t, i, i + 1)) }
        }
        guard runs.count > 1 else { return [(runs[0].tile, points)] }
        return runs.enumerated().map { r, run in
            var piece = Array(cut[run.start...run.end])
            if r > 0 { piece = walk(cut, from: run.start, length: overlap, backward: true).reversed() + piece.dropFirst() }
            if r < runs.count - 1 { piece += walk(cut, from: run.end, length: overlap, backward: false).dropFirst() }
            return (run.tile, piece)
        }
    }

    /// Points along `path` starting at index `from` (inclusive) for `length` units in one direction.
    static func walk(_ path: [Point], from index: Int, length: Double, backward: Bool) -> [Point] {
        var result = [path[index]]
        var remaining = length
        var i = index
        while remaining > 0 {
            let j = backward ? i - 1 : i + 1
            guard j >= 0, j < path.count else { break }
            let d = path[i].distance(to: path[j])
            if d >= remaining {
                result.append(path[i] + (path[j] - path[i]) * (remaining / d))
                break
            }
            result.append(path[j])
            remaining -= d
            i = j
        }
        return result
    }
}
