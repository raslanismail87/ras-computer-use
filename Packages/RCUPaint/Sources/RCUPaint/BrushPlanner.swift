import Foundation

public struct BrushOptions: Codable, Sendable, Equatable {
    /// Brush diameters (image px) used for region painting, tried largest first.
    public var widths: [Double] = [2, 6, 18, 54]
    /// Ring spacing as a fraction of the brush width.
    public var stepFactor: Double = 0.75
    /// How far (px) a region may overflow onto pixels that are repainted later.
    public var overflowMargin: Double = 6
    /// RDP tolerance (px) for boundary rings, interior rings and leftover strokes.
    public var edgeTolerance: Double = 0.5
    public var interiorTolerance: Double = 1.0
    public var leftoverTolerance: Double = 0.5
    /// A pixel counts as painted when its stroke coverage reaches this value (0–255).
    public var coveredThreshold: UInt8 = 128
    /// Remaining pixels below this coverage get thin leftover strokes.
    public var leftoverThreshold: UInt8 = 96
    /// Gaussian σ (px) applied to the distance field before tracing rings (0 disables).
    public var edgeSmoothing: Double = 1.0
    /// Ring gaps shorter than this plus two brush widths are painted anyway rather than starting a new stroke.
    public var gapFill: Double = 12
    /// Paint thin leftovers that no ring reached.
    public var leftoverStrokes = true
    /// A leftover area is painted only when it lowers the summed CIEDE2000 (against what lies underneath) by
    /// at least this much (ΔE × pixels).
    public var leftoverMinGain: Double = 100
    /// Narrowest leftover stroke.
    public var detailMinWidth: Double = 1
    /// Consecutive strokes of one colour and width are joined when the straight connector stays inside the
    /// region's safe domain.
    public var joinStrokes = true

    public init() {}
}

public enum StrokeRole: String, Codable, Sendable {
    /// Pen stroke along thin line art.
    case line
    /// Brush ring whose outer edge lies on the region boundary.
    case edge
    /// Deeper pocket ring.
    case interior
    /// Rest-machining stroke for areas the rings could not reach.
    case detail
}

struct BrushStroke: Sendable {
    var color: Int
    var width: Double
    var points: [Point]
    var role: StrokeRole
}

/// Contour-parallel pocket toolpaths for one colour group, with residual-driven rest machining.
enum BrushPlanner {
    struct Input: @unchecked Sendable {
        let labels: [Int32]
        /// Paint rank per palette label (higher paints later).
        let rank: [Int]
        /// Pixels fully covered by pen strokes painted on top of everything.
        let lineCover: [Bool]
        let width: Int
        let height: Int
        let options: BrushOptions
        let grid: ScreenGrid?
        /// Reference CIELAB (over white) and palette CIELAB, for judging whether leftovers are worth painting.
        let referenceLab: (L: [Float], a: [Float], b: [Float])
        let paletteLab: [(Float, Float, Float)]
    }

    /// Rings and deep leftovers of one group, before the order-dependent leftover pass.
    struct GroupDraft: Sendable {
        let group: Int32
        let originX: Int
        let originY: Int
        let width: Int
        let height: Int
        var strokes: [BrushStroke]
        /// Local mask of target pixels still below the leftover coverage threshold.
        var uncovered: [Bool]
        let depth: [Float]
    }

    /// Plans one group in isolation (leftovers judged against a transparent canvas).
    static func strokes(for group: Int32, input: Input) -> [BrushStroke] {
        guard let draft = rings(for: group, input: input) else { return [] }
        var painted = [Int32](repeating: -1, count: input.width * input.height)
        return finish(draft, painted: &painted, input: input)
    }

    /// Paints thin leftovers whose colour gain over what lies underneath (in `painted`, the palette index of the
    /// topmost earlier paint per pixel) is worth a stroke, joins strokes, and records this group's paint.
    static func finish(_ draft: GroupDraft, painted: inout [Int32], input: Input) -> [BrushStroke] {
        let options = input.options, lw = draft.width, lh = draft.height, ox = draft.originX, oy = draft.originY
        var strokes = draft.strokes
        let g = Int(draft.group)
        func emit(_ points: [Point], width w: Double) {
            var path = Polyline.simplify(points, tolerance: options.edgeTolerance)
            if let grid = input.grid { path = grid.snap(path) }
            if !path.isEmpty { strokes.append(BrushStroke(color: g, width: w, points: path, role: .detail)) }
        }
        if options.leftoverStrokes, draft.uncovered.contains(true) {
            var keep = draft.uncovered
            let own = input.paletteLab[g]
            for component in components(draft.uncovered, width: lw, height: lh) {
                var gain: Float = 0
                for local in component {
                    let p = (oy + local / lw) * input.width + ox + local % lw
                    let under = painted[p]
                    let u = under >= 0 ? input.paletteLab[Int(under)] : (Float(100), Float(0), Float(0))
                    let (l, a, b) = (input.referenceLab.L[p], input.referenceLab.a[p], input.referenceLab.b[p])
                    gain += ColorMath.deltaE2000(l, a, b, u.0, u.1, u.2) - ColorMath.deltaE2000(l, a, b, own.0, own.1, own.2)
                }
                if Double(gain) < options.leftoverMinGain { for local in component { keep[local] = false } }
            }
            let smallest = options.widths.min() ?? 2
            for path in thinPaths(keep, width: lw, height: lh) {
                emit(path.points.map { Point($0.x + Double(ox) + 0.5, $0.y + Double(oy) + 0.5) },
                     width: max(options.detailMinWidth, min(smallest, path.width)))
            }
        }
        if options.joinStrokes, !strokes.isEmpty {
            strokes = join(strokes, depth: draft.depth, width: lw, height: lh, originX: ox, originY: oy)
        }
        let canvas = CoverageCanvas(width: lw, height: lh, originX: ox, originY: oy)
        for stroke in strokes { canvas.draw(stroke.points, width: stroke.width) }
        let coverage = canvas.values()
        for local in 0..<(lw * lh) where coverage[local] >= options.coveredThreshold {
            let x = ox + local % lw, y = oy + local / lw
            if x >= 0, y >= 0, x < input.width, y < input.height { painted[y * input.width + x] = Int32(g) }
        }
        return strokes
    }

    static func components(_ mask: [Bool], width: Int, height: Int) -> [[Int]] {
        var seen = [Bool](repeating: false, count: mask.count)
        var result: [[Int]] = []
        for start in mask.indices where mask[start] && !seen[start] {
            var stack = [start], members: [Int] = []
            seen[start] = true
            while let p = stack.popLast() {
                members.append(p)
                let x = p % width, y = p / width
                for dy in -1...1 {
                    for dx in -1...1 where dx != 0 || dy != 0 {
                        let nx = x + dx, ny = y + dy
                        guard nx >= 0, nx < width, ny >= 0, ny < height else { continue }
                        let q = ny * width + nx
                        if mask[q] && !seen[q] {
                            seen[q] = true
                            stack.append(q)
                        }
                    }
                }
            }
            result.append(members)
        }
        return result
    }

    static func rings(for group: Int32, input: Input) -> GroupDraft? {
        let width = input.width, height = input.height, options = input.options
        var bounds = PixelRect.empty
        for p in 0..<(width * height) where input.labels[p] == group && !input.lineCover[p] {
            bounds.include(x: p % width, y: p / width)
        }
        guard !bounds.isEmpty else { return nil }
        let window = bounds.expanded(by: Int(ceil(options.overflowMargin)) + 2, width: width, height: height)
        let ox = window.minX - 1, oy = window.minY - 1
        let lw = window.width + 2, lh = window.height + 2
        let n = lw * lh
        let groupRank = input.rank[Int(group)]

        var target = [Bool](repeating: false, count: n)
        var allowed = [Bool](repeating: false, count: n)
        for ly in 1..<(lh - 1) {
            for lx in 1..<(lw - 1) {
                let p = (oy + ly) * width + ox + lx
                let label = input.labels[p]
                let local = ly * lw + lx
                if label == group && !input.lineCover[p] {
                    target[local] = true
                } else if input.lineCover[p] || (label >= 0 && input.rank[Int(label)] > groupRank) {
                    allowed[local] = true
                }
            }
        }
        let toTarget = DistanceTransform.distances(features: target, width: lw, height: lh)
        let margin = Float(options.overflowMargin)
        let domain = (0..<n).map { target[$0] || (allowed[$0] && toTarget[$0] <= margin) }
        let rawDepth = DistanceTransform.distances(features: domain.map { !$0 }, width: lw, height: lh)
        // Light smoothing turns staircase iso-lines into straight edges through the staircase midline.
        var depth = options.edgeSmoothing > 0
            ? Metrics.gaussianBlur(rawDepth, width: lw, height: lh, sigma: options.edgeSmoothing) : rawDepth
        for i in 0..<n where !domain[i] { depth[i] = 0 }
        let maxDepth = Double((0..<n).reduce(Float(0)) { domain[$1] ? max($0, depth[$1]) : $0 })

        let canvas = CoverageCanvas(width: lw, height: lh, originX: ox, originY: oy)
        var uncovered = target
        var strokes: [BrushStroke] = []
        func emit(_ points: [Point], width w: Double, role: StrokeRole, tolerance: Double, closed: Bool) {
            var path = closed && points.count > 3
                ? Polyline.simplifyClosed(Array(points.dropLast()), tolerance: tolerance)
                : Polyline.simplify(points, tolerance: tolerance)
            if let grid = input.grid { path = grid.snap(path) }
            guard !path.isEmpty else { return }
            canvas.draw(path, width: w)
            strokes.append(BrushStroke(color: Int(group), width: w, points: path, role: role))
        }
        func refresh(threshold: UInt8) -> Int {
            let coverage = canvas.values()
            var remaining = 0
            for i in 0..<n {
                uncovered[i] = target[i] && coverage[i] < threshold
                if uncovered[i] { remaining += 1 }
            }
            return remaining
        }
        func local(_ p: Point) -> Point { Point(p.x + Double(ox) + 0.5, p.y + Double(oy) + 0.5) }

        var remaining = target.reduce(0) { $0 + ($1 ? 1 : 0) }
        for w in options.widths.sorted(by: >) where w / 2 + 0.5 <= maxDepth && remaining > 0 {
            let distanceToUncovered = DistanceTransform.distances(features: uncovered, width: lw, height: lh)
            let reach = Float(w / 2 + 1)
            var candidates: [Int] = []
            for j in 0..<(lh - 1) {
                for i in 0..<(lw - 1) {
                    let c = j * lw + i
                    let near = min(min(distanceToUncovered[c], distanceToUncovered[c + 1]),
                                   min(distanceToUncovered[c + lw], distanceToUncovered[c + lw + 1]))
                    if near <= reach { candidates.append(c) }
                }
            }
            var level = w / 2 + 0.5
            var ring = 0
            while level <= maxDepth {
                let l = Float(level)
                let cells = candidates.filter { c in
                    let a = depth[c], b = depth[c + 1], d = depth[c + lw], e = depth[c + lw + 1]
                    return min(min(a, b), min(d, e)) < l && max(max(a, b), max(d, e)) >= l
                }
                if !cells.isEmpty {
                    let contours = MarchingSquares.contours(values: depth, width: lw, height: lh, level: l, cells: cells)
                    for contour in contours {
                        for run in usefulRuns(contour, distance: distanceToUncovered, width: lw, height: lh,
                                              reach: Float(w / 2 + 0.5), maxGap: options.gapFill + 2 * w) {
                            emit(run.points.map(local), width: w, role: ring == 0 ? .edge : .interior,
                                 tolerance: ring == 0 ? options.edgeTolerance : options.interiorTolerance,
                                 closed: run.isClosed)
                        }
                    }
                }
                level += options.stepFactor * w
                ring += 1
            }
            remaining = refresh(threshold: options.coveredThreshold)

            // Deep leftovers between rings: medial strokes of the same width stay inside the domain.
            let deepLimit = Float(w / 2 + 0.5)
            let deep = (0..<n).map { uncovered[$0] && depth[$0] >= deepLimit }
            if deep.contains(true) {
                for points in skeletonPaths(deep, width: lw, height: lh) {
                    emit(points.map(local), width: w, role: .detail, tolerance: options.leftoverTolerance, closed: false)
                }
                remaining = refresh(threshold: options.coveredThreshold)
            }
        }

        if remaining > 0 { _ = refresh(threshold: options.leftoverThreshold) }
        return GroupDraft(group: group, originX: ox, originY: oy, width: lw, height: lh, strokes: strokes,
                          uncovered: remaining > 0 ? uncovered : [Bool](repeating: false, count: n), depth: rawDepth)
    }

    /// Orders each width's strokes by nearest neighbour and joins consecutive ones whose connecting segment keeps
    /// the whole brush inside the domain (sampled every half pixel on the unsmoothed depth).
    static func join(_ strokes: [BrushStroke], depth: [Float], width: Int, height: Int, originX: Int,
                     originY: Int) -> [BrushStroke] {
        func safe(_ a: Point, _ b: Point, brush: Double) -> Bool {
            let length = a.distance(to: b)
            let steps = max(1, Int(ceil(length / 0.5)))
            let limit = Float(brush / 2 + 0.5) - 0.05
            for k in 0...steps {
                let p = a + (b - a) * (Double(k) / Double(steps))
                let x = Int((p.x - Double(originX) - 0.5).rounded()), y = Int((p.y - Double(originY) - 0.5).rounded())
                guard x >= 0, y >= 0, x < width, y < height, depth[y * width + x] >= limit else { return false }
            }
            return true
        }
        var result: [BrushStroke] = []
        for w in Set(strokes.map(\.width)).sorted(by: >) {
            let batch = strokes.filter { $0.width == w }
            let ordered = nearestNeighbourOrder(batch, from: batch[0].points[0], ends: { ($0.points.first!, $0.points.last!) },
                                                reverse: { stroke in
                                                    var copy = stroke
                                                    copy.points.reverse()
                                                    return copy
                                                })
            var current = ordered[0]
            for next in ordered.dropFirst() {
                if safe(current.points.last!, next.points.first!, brush: w) {
                    current.points.append(contentsOf: next.points.first == current.points.last ? next.points.dropFirst() : next.points[...])
                    if next.role == .edge { current.role = .edge }
                } else {
                    result.append(current)
                    current = next
                }
            }
            result.append(current)
        }
        return result
    }

    /// Splits a contour into runs whose brush footprint touches still-uncovered pixels. Gaps shorter than
    /// `gapLength` are kept (painting a little more of the safe domain is cheaper than another stroke).
    static func usefulRuns(_ contour: MarchingSquares.Contour, distance: [Float], width: Int, height: Int,
                           reach: Float, maxGap: Double) -> [MarchingSquares.Contour] {
        let points = contour.points
        let count = contour.isClosed ? points.count - 1 : points.count
        guard count > 0 else { return [] }
        var useful = (0..<count).map { k -> Bool in
            let p = points[k]
            let x = min(width - 1, max(0, Int(p.x.rounded()))), y = min(height - 1, max(0, Int(p.y.rounded())))
            return distance[y * width + x] <= reach
        }
        guard let firstUseful = useful.firstIndex(of: true) else { return [] }
        // Fill short gaps between useful stretches (cyclically for closed contours).
        let span = contour.isClosed ? count : (useful.lastIndex(of: true)! - firstUseful + 1)
        var gapStart = -1, gap = 0.0
        for step in 1..<max(1, span + (contour.isClosed ? 1 : 0)) {
            let k = (firstUseful + step) % count, previous = (firstUseful + step - 1) % count
            let segment = points[previous].distance(to: points[k])
            if !useful[k] {
                if gapStart < 0 {
                    gapStart = step
                    gap = 0
                }
                gap += segment
            } else if gapStart >= 0 {
                if gap + segment < maxGap {
                    for fill in gapStart..<step { useful[(firstUseful + fill) % count] = true }
                }
                gapStart = -1
            }
        }
        if useful.allSatisfy({ $0 }) { return [contour] }
        var order = Array(0..<count)
        if contour.isClosed, let start = useful.firstIndex(of: false) {
            order = Array(order[start...] + order[..<start])
        }
        var runs: [MarchingSquares.Contour] = []
        var runStart = -1
        for position in 0...order.count {
            let isUseful = position < order.count && useful[order[position]]
            if isUseful, runStart < 0 { runStart = position }
            if !isUseful, runStart >= 0 {
                let first = max(0, runStart - 1), last = min(order.count - 1, position)
                runs.append(MarchingSquares.Contour(points: order[first...last].map { points[$0] }, isClosed: false))
                runStart = -1
            }
        }
        return runs
    }

    /// Skeleton polylines of a mask in local pixel-centre coordinates (relative to the window, minus 0.5).
    static func skeletonPaths(_ mask: [Bool], width: Int, height: Int) -> [[Point]] {
        let skeleton = Skeleton.thin(mask, width: width, height: height)
        return Skeleton.trace(skeleton, width: width, height: height).map { chain in
            chain.points.map { Point($0.x - 0.5, $0.y - 0.5) }
        }
    }

    struct ThinPath {
        var points: [Point]
        var width: Double
    }

    static func thinPaths(_ mask: [Bool], width: Int, height: Int) -> [ThinPath] {
        guard let bounds = BitMask(width: width, height: height, values: mask).bounds else { return [] }
        let bw = bounds.width * 2 + 2, bh = bounds.height * 2 + 2
        var fine = [Bool](repeating: false, count: bw * bh)
        for y in bounds.minY...bounds.maxY {
            for x in bounds.minX...bounds.maxX where mask[y * width + x] {
                let fx = (x - bounds.minX) * 2 + 1, fy = (y - bounds.minY) * 2 + 1
                fine[fy * bw + fx] = true
                fine[fy * bw + fx + 1] = true
                fine[(fy + 1) * bw + fx] = true
                fine[(fy + 1) * bw + fx + 1] = true
            }
        }
        let thickness = DistanceTransform.distances(features: fine.map { !$0 }, width: bw, height: bh)
        let skeleton = Skeleton.thin(fine, width: bw, height: bh)
        return Skeleton.trace(skeleton, width: bw, height: bh).map { chain in
            let values = chain.pixels.map { Double(thickness[$0]) }.sorted()
            let points = chain.points.map {
                Point(($0.x - 1) / 2 + Double(bounds.minX) - 0.5, ($0.y - 1) / 2 + Double(bounds.minY) - 0.5)
            }
            return ThinPath(points: points, width: values[values.count / 2].rounded())
        }
    }
}
