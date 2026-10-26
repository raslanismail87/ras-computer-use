import Foundation

public struct TuningCandidate: Codable, Sendable, Equatable {
    public var colors: Int
    public var minArea: Int
    public var leftoverMinGain: Double
    public var metrics: QualityMetrics
    public var stats: PlanStats
    public var meetsTargets: Bool
    public var chosen: Bool
}

public struct PlanResult: Sendable {
    public var plan: PaintPlan
    /// Predicted metrics of `preview` against the reference.
    public var metrics: QualityMetrics
    public var preview: RGBAImage
    /// Dark-line mask of the reference (for `lineFScore`).
    public var lineMask: BitMask
    public var colorCount: Int
    public var groupLabels: [RegionLabel]
    public var candidates: [TuningCandidate]
    public var seconds: Double
}

public struct ScaleEvaluation: Codable, Sendable, Equatable {
    /// nil for the unrounded (ideal input) prediction.
    public var grid: ScreenGrid?
    public var metrics: QualityMetrics
    public var meetsTargets: Bool
    public var stats: PlanStats
}

public struct ScaleRecommendation: Codable, Sendable, Equatable {
    /// Colour count and speck size held fixed across scales (tuned without rounding).
    public var colorCount: Int
    public var minArea: Int
    public var leftoverMinGain: Double
    public var evaluations: [ScaleEvaluation]
    public var unrounded: ScaleEvaluation
    /// Smallest candidate scale whose every evaluated origin meets the tightened targets, nil when none does.
    public var recommendedPointsPerPixel: Double?
}

/// Deterministic generator for reproducible sub-point origins.
struct SplitMix64 {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
}

public enum PlannerError: Error, CustomStringConvertible {
    case emptyReference

    public var description: String { "the reference has no pixels with alpha ≥ 128" }
}

public enum Planner {
    public static func makePlan(reference: RGBAImage, options: PaintPlanOptions = .init(),
                                labeler: any RegionLabeler = ColorNameLabeler()) async throws -> PlanResult {
        let start = Date()
        let analysis = Analysis(reference: reference, options: options)
        guard analysis.foreground.contains(true) else { throw PlannerError.emptyReference }

        let baseK = analysis.quantize(fixedK: options.fixedColorCount).k
        var keys = [Key(k: baseK, minArea: options.minArea)]
        var gains = [options.brush.leftoverMinGain]
        if options.tune && options.fixedColorCount == nil {
            let ks = Set([baseK, min(options.maxColors, baseK + 4), min(options.maxColors, baseK + 8)]).sorted()
            keys = ks.flatMap { k in [options.minArea, options.minArea * 2].map { Key(k: k, minArea: $0) } }
            gains = [options.brush.leftoverMinGain, options.brush.leftoverMinGain * 4]
        }
        let drafts = Parallel.map(keys.count) { i -> Draft in
            Draft(analysis: analysis, quantization: analysis.quantize(fixedK: keys[i].k), minArea: keys[i].minArea)
        }
        let configurations = keys.indices.flatMap { key in gains.map { (key: key, gain: $0) } }
        let evaluations = Parallel.map(configurations.count) { i -> (PaintPlan, QualityMetrics) in
            let draft = drafts[configurations[i].key]
            let plan = draft.buildPlan(assignment: draft.layerAssignment(labels: draft.colorNameLabels()),
                                       leftoverMinGain: configurations[i].gain)
            return (plan, analysis.metrics.compare(Simulator.render(plan: plan, grid: options.grid)))
        }
        var candidates = zip(configurations, evaluations).map { config, evaluation in
            TuningCandidate(colors: keys[config.key].k, minArea: keys[config.key].minArea, leftoverMinGain: config.gain,
                            metrics: evaluation.1, stats: evaluation.0.stats,
                            meetsTargets: options.targets.isMet(by: evaluation.1), chosen: false)
        }
        let strict = options.targets.tightened(by: options.tuningMargin)
        let passing = candidates.indices.filter { strict.isMet(by: candidates[$0].metrics) }
        let chosenIndex = passing.min { candidates[$0].stats.estimatedSeconds < candidates[$1].stats.estimatedSeconds }
            ?? candidates.indices.max { score(candidates[$0].metrics, options) < score(candidates[$1].metrics, options) }!
        candidates[chosenIndex].chosen = true
        let draft = drafts[configurations[chosenIndex].key]
        let chosenGain = configurations[chosenIndex].gain

        let groups = draft.groupInfos(maxSide: options.labelerImageMaxSide)
        let thumbnail = try reference.downscaled(maxSide: options.labelerImageMaxSide).composited(over: .white).pngData()
        let labels = try await labeler.label(groups: groups, thumbnailPNG: thumbnail, taxonomy: PartTaxonomy.standard)
        let assignment = draft.layerAssignment(labels: labels)
        var plan = evaluations[chosenIndex].0
        if assignment != draft.layerAssignment(labels: draft.colorNameLabels()) {
            plan = draft.buildPlan(assignment: assignment, leftoverMinGain: chosenGain)
        }
        let preview = Simulator.render(plan: plan, grid: options.grid)
        let metrics = analysis.metrics.compare(preview)
        return PlanResult(plan: plan, metrics: metrics, preview: preview,
                          lineMask: BitMask(width: reference.width, height: reference.height, values: analysis.lineMasks.dark),
                          colorCount: draft.quantization.k, groupLabels: labels, candidates: candidates,
                          seconds: Date().timeIntervalSince(start))
    }

    /// Plans at each candidate canvas scale with the executor's whole-point rounding at `originsPerScale` random
    /// sub-point origins (seeded) and recommends the smallest scale whose worst prediction meets
    /// `options.targets` tightened by `options.tuningMargin`. Colour count and speck size are tuned once without
    /// rounding and then held fixed.
    public static func recommendScale(reference: RGBAImage, options: PaintPlanOptions = .init(),
                                      candidates: [Double] = [0.59, 1, 2, 4], originsPerScale: Int = 2,
                                      seed: UInt64 = 1) async throws -> ScaleRecommendation {
        var base = options
        base.grid = nil
        let tuned = try await makePlan(reference: reference, options: base)
        var fixed = options
        fixed.fixedColorCount = tuned.colorCount
        let chosen = tuned.candidates.first(where: \.chosen)
        fixed.minArea = chosen?.minArea ?? options.minArea
        fixed.brush.leftoverMinGain = chosen?.leftoverMinGain ?? options.brush.leftoverMinGain
        fixed.tune = false
        let strict = options.targets.tightened(by: options.tuningMargin)
        var random = SplitMix64(seed: seed)
        var evaluations: [ScaleEvaluation] = []
        for scale in candidates.sorted() {
            for _ in 0..<max(1, originsPerScale) {
                let grid = ScreenGrid(pointsPerPixel: scale, originX: random.unit(), originY: random.unit())
                fixed.grid = grid
                let result = try await makePlan(reference: reference, options: fixed)
                evaluations.append(ScaleEvaluation(grid: grid, metrics: result.metrics,
                                                   meetsTargets: strict.isMet(by: result.metrics),
                                                   stats: result.plan.stats))
            }
        }
        let ungridded = ScaleEvaluation(grid: nil, metrics: tuned.metrics, meetsTargets: strict.isMet(by: tuned.metrics),
                                        stats: tuned.plan.stats)
        let recommended = candidates.sorted().first { scale in
            evaluations.filter { $0.grid?.pointsPerPixel == scale }.allSatisfy(\.meetsTargets)
        }
        return ScaleRecommendation(colorCount: tuned.colorCount, minArea: fixed.minArea,
                                   leftoverMinGain: fixed.brush.leftoverMinGain, evaluations: evaluations,
                                   unrounded: ungridded, recommendedPointsPerPixel: recommended)
    }

    struct Key {
        var k: Int
        var minArea: Int
    }

    /// Ranks failing candidates by how far they are from the targets.
    static func score(_ m: QualityMetrics, _ options: PaintPlanOptions) -> Double {
        let t = options.targets
        return min(0, m.ssim - t.ssim) * 100 + min(0, t.meanDeltaE - m.meanDeltaE) + min(0, m.iou - t.iou) * 100
    }
}

/// Reference-derived data shared by all tuning candidates.
struct Analysis: Sendable {
    let reference: RGBAImage
    let options: PaintPlanOptions
    let width: Int
    let height: Int
    let planes: ColorPlanes
    let foreground: [Bool]
    let lineMasks: LineMasks
    let fit: [Bool]
    let metrics: MetricsContext

    init(reference: RGBAImage, options: PaintPlanOptions) {
        self.reference = reference
        self.options = options
        width = reference.width
        height = reference.height
        planes = ColorPlanes(image: reference, over: .white)
        foreground = reference.alphaMask().values
        lineMasks = LineArt.masks(planes: planes, foreground: foreground, options: options.lineArt)
        var fit = foreground
        let w = width, h = height
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                guard fit[i] else { continue }
                if lineMasks.thin[i] || reference.pixels[i * 4 + 3] < 240 {
                    fit[i] = false
                    continue
                }
                outer: for dy in -1...1 {
                    for dx in -1...1 {
                        let nx = x + dx, ny = y + dy
                        if nx < 0 || ny < 0 || nx >= w || ny >= h || !foreground[ny * w + nx] {
                            fit[i] = false
                            break outer
                        }
                    }
                }
            }
        }
        self.fit = fit
        metrics = MetricsContext(reference: reference, lineMask: BitMask(width: w, height: h, values: lineMasks.dark),
                                 lineOptions: options.lineArt)
    }

    func quantize(fixedK: Int?) -> Quantization {
        Quantizer.quantize(planes: planes, foreground: foreground, fit: fit,
                           colorRange: options.minColors...max(options.minColors, options.maxColors),
                           target: options.targetMeanDeltaE, fixedK: fixedK)
    }
}

/// One candidate configuration: quantization plus speck-merged regions.
struct Draft: Sendable {
    let analysis: Analysis
    let quantization: Quantization
    let regions: RegionMap
    let pixelCounts: [Int]

    init(analysis: Analysis, quantization: Quantization, minArea: Int) {
        self.analysis = analysis
        self.quantization = quantization
        let options = analysis.options
        let merged = RegionMap.mergeSpecks(labels: quantization.labels, width: analysis.width, height: analysis.height,
                                           palette: quantization.palette, minArea: minArea,
                                           salientDeltaE: options.salientDeltaE, salientMinPixels: options.salientMinPixels)
        var regions = RegionMap(labels: merged, width: analysis.width, height: analysis.height)
        regions.analyzeHoles()
        self.regions = regions
        var counts = [Int](repeating: 0, count: quantization.palette.count)
        for label in merged where label >= 0 { counts[Int(label)] += 1 }
        pixelCounts = counts
    }

    var palette: [SRGB8] { quantization.palette }

    func colorNameLabels() -> [RegionLabel] {
        palette.indices.map { RegionLabel(index: $0, label: ColorNamer.name(palette[$0]), probability: 1) }
    }

    func layerAssignment(labels: [RegionLabel]) -> LayerAssignment {
        let relations = regions.holes.filter { $0.contentLabels != 0 }.map {
            LayerPlanner.HoleRelation(owner: Int($0.ownerLabel), contentMask: $0.contentLabels,
                                      weight: 4 * Double($0.area).squareRoot())
        }
        return LayerPlanner.plan(colors: palette, pixelCounts: pixelCounts, labels: labels, holes: relations,
                                 minFlatLayers: analysis.options.minLayers - 1,
                                 probabilityThreshold: analysis.options.labelProbabilityThreshold)
    }

    func groupInfos(maxSide: Int) -> [ColorGroupInfo] {
        let reference = analysis.reference.composited(over: .white)
        let small = reference.downscaled(maxSide: maxSide)
        let sx = Double(analysis.width) / Double(small.width), sy = Double(analysis.height) / Double(small.height)
        var smallLabels = [Int32](repeating: -1, count: small.pixelCount)
        for y in 0..<small.height {
            for x in 0..<small.width {
                let ox = min(analysis.width - 1, Int((Double(x) + 0.5) * sx))
                let oy = min(analysis.height - 1, Int((Double(y) + 0.5) * sy))
                smallLabels[y * small.width + x] = regions.labels[oy * analysis.width + ox]
            }
        }
        var bounds = [PixelRect](repeating: .empty, count: palette.count)
        for p in 0..<(analysis.width * analysis.height) where regions.labels[p] >= 0 {
            bounds[Int(regions.labels[p])].include(x: p % analysis.width, y: p / analysis.width)
        }
        return palette.indices.compactMap { g -> ColorGroupInfo? in
            guard pixelCounts[g] > 0 else { return nil }
            var image = small
            for i in 0..<small.pixelCount where smallLabels[i] != Int32(g) {
                for c in 0..<3 { image.pixels[i * 4 + c] = UInt8((Int(image.pixels[i * 4 + c]) + 3 * 215) / 4) }
            }
            let png = (try? image.pngData()) ?? Data()
            return ColorGroupInfo(index: g, color: palette[g], pixelCount: pixelCounts[g], bounds: bounds[g],
                                  highlightPNG: png)
        }
    }

    func buildPlan(assignment: LayerAssignment, leftoverMinGain: Double? = nil) -> PaintPlan {
        var options = analysis.options
        if let leftoverMinGain { options.brush.leftoverMinGain = leftoverMinGain }
        let w = analysis.width, h = analysis.height
        let labels = regions.labels
        let paletteLuma = palette.map { Float(ColorMath.luma($0)) }
        let underLuma = labels.map { $0 >= 0 ? paletteLuma[Int($0)] : 255 }
        let lines = LineArt.extract(planes: analysis.planes, masks: analysis.lineMasks, underLuma: underLuma,
                                    options: options.lineArt)

        // Plan palette: region colours, then line colours not already present.
        var entries = palette.map { PaletteEntry(color: $0, name: ColorNamer.name($0)) }
        let lineColorIndex = lines.palette.map { color -> Int in
            if let existing = entries.firstIndex(where: { ColorMath.deltaE2000($0.color, color) < 1 }) { return existing }
            entries.append(PaletteEntry(color: color, name: ColorNamer.name(color)))
            return entries.count - 1
        }
        var penStrokes = lines.strokes.map {
            PaintStroke(color: lineColorIndex[$0.colorIndex], width: $0.width, points: $0.points, role: .line)
        }
        if let grid = options.grid {
            for i in penStrokes.indices { penStrokes[i].points = grid.snap(penStrokes[i].points) }
        }
        let lineCanvas = CoverageCanvas(width: w, height: h, originX: 0, originY: 0)
        for stroke in penStrokes { lineCanvas.draw(stroke.points, width: stroke.width) }
        let lineCover = lineCanvas.values().map { $0 >= 250 }

        var rank = [Int](repeating: -1, count: palette.count)
        var next = 0
        for layer in assignment.layers {
            for g in layer.groups {
                rank[g] = next
                next += 1
            }
        }
        let planes = analysis.planes
        let input = BrushPlanner.Input(labels: labels, rank: rank, lineCover: lineCover, width: w, height: h,
                                       options: options.brush, grid: options.grid,
                                       referenceLab: (planes.labL, planes.labA, planes.labB),
                                       paletteLab: palette.map { let l = ColorMath.lab($0); return (Float(l.L), Float(l.a), Float(l.b)) })
        // Rings are independent per group; leftovers depend on what earlier groups painted, so they run in order.
        let groups = assignment.layers.flatMap(\.groups)
        let drafts = Parallel.map(groups.count) { i in BrushPlanner.rings(for: Int32(groups[i]), input: input) }
        var painted = [Int32](repeating: -1, count: w * h)
        var strokesOf: [Int: [BrushStroke]] = [:]
        for (g, draft) in zip(groups, drafts) {
            guard let draft else { continue }
            strokesOf[g] = BrushPlanner.finish(draft, painted: &painted, input: input)
        }

        var layers: [PaintLayer] = []
        var cursor = Point.zero
        var descending = true
        for layer in assignment.layers {
            var strokes: [PaintStroke] = []
            for g in layer.groups {
                let mine = strokesOf[g] ?? []
                guard !mine.isEmpty else { continue }
                let widths = Array(Set(mine.map(\.width))).sorted(by: descending ? (>) : (<))
                for width in widths {
                    let batch = mine.filter { $0.width == width }.map {
                        PaintStroke(color: g, width: $0.width, points: $0.points, role: $0.role)
                    }
                    let ordered = nearestNeighbourOrder(batch, from: cursor, ends: { ($0.points.first!, $0.points.last!) },
                                                        reverse: { stroke in
                                                            var copy = stroke
                                                            copy.points.reverse()
                                                            return copy
                                                        })
                    strokes.append(contentsOf: ordered)
                    cursor = ordered.last?.points.last ?? cursor
                }
                descending.toggle()
            }
            if !strokes.isEmpty { layers.append(PaintLayer(name: layer.name, kind: .region, strokes: strokes)) }
        }
        if !penStrokes.isEmpty {
            layers.append(PaintLayer(name: "Line Art", kind: .line, strokes: penStrokes))
        }
        return PaintPlan(width: w, height: h, palette: entries, layers: layers, weights: options.costWeights)
    }
}
