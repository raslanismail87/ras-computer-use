import Foundation
import Testing
@testable import RCUPaint

private let scratch = TestResources.scratch

private var isOptimized: Bool {
    #if DEBUG
    false
    #else
    true
    #endif
}

/// Full planner run on the reference artwork. Release builds only: `swift test -c release --filter referencePlan`.
@Test(.enabled(if: TestResources.reference != nil && (isOptimized || ProcessInfo.processInfo.environment["RCUPAINT_REFERENCE_DEBUG"] != nil)))
func referencePlan() async throws {
    let reference = try RGBAImage.load(url: URL(fileURLWithPath: TestResources.reference!))
    var options = try optionsWithOverrides()
    if ProcessInfo.processInfo.environment["RCUPAINT_NO_TUNE"] != nil { options.tune = false }
    let start = Date()
    let result = try await Planner.makePlan(reference: reference, options: options)
    let seconds = Date().timeIntervalSince(start)
    let stats = result.plan.stats
    let m = result.metrics
    print("""
    referencePlan: K=\(result.colorCount) palette=\(result.plan.palette.count) time=\(String(format: "%.2f", seconds))s
      layers (bottom→top): \(result.plan.layers.map { "\($0.name)[\($0.strokes.count)]" }.joined(separator: ", "))
      strokes=\(stats.strokes) (brush \(stats.brushStrokes), pen \(stats.lineStrokes)) points=\(stats.points) \
    length=\(Int(stats.pathLength))px sizeChanges=\(stats.sizeChanges) colorChanges=\(stats.colorChanges) \
    toolChanges=\(stats.toolChanges) est=\(Int(stats.estimatedSeconds))s
      byRole=\(stats.strokesByRole.sorted { $0.key < $1.key }) byWidth=\(stats.strokesByWidth.sorted { Double($0.key)! < Double($1.key)! })
      metrics: ssim=\(m.ssim) (white \(m.ssimWhite), gray \(m.ssimGray)) meanΔE=\(m.meanDeltaE) p95ΔE=\(m.p95DeltaE) \
    iou=\(m.iou) lineF=\(m.lineFScore ?? -1)
    """)
    for c in result.candidates {
        print("  candidate K=\(c.colors) minArea=\(c.minArea) gain=\(Int(c.leftoverMinGain)) ssim=\(String(format: "%.4f", c.metrics.ssim)) " +
              "ΔE=\(String(format: "%.3f", c.metrics.meanDeltaE)) iou=\(String(format: "%.4f", c.metrics.iou)) " +
              "strokes=\(c.stats.strokes) points=\(c.stats.points) est=\(Int(c.stats.estimatedSeconds))s" +
              "\(c.meetsTargets ? " ok" : "")\(c.chosen ? " CHOSEN" : "")")
    }
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    try result.preview.write(to: scratch.appendingPathComponent("preview.png"))
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    try encoder.encode(result.plan).write(to: scratch.appendingPathComponent("plan.json"))
    #expect(m.ssim >= 0.975)
    #expect(m.meanDeltaE <= 2.5)
    #expect(m.iou >= 0.995)
    #expect(result.plan.nonEmptyLayerIndices.count >= 8)
    if isOptimized { #expect(seconds < 15) }
}

/// Applies a JSON object from RCUPAINT_OPTIONS (deep-merged over the defaults) for parameter experiments.
func optionsWithOverrides() throws -> PaintPlanOptions {
    guard let json = ProcessInfo.processInfo.environment["RCUPAINT_OPTIONS"] else { return PaintPlanOptions() }
    func merge(_ base: Any, _ patch: Any) -> Any {
        guard var dict = base as? [String: Any], let patchDict = patch as? [String: Any] else { return patch }
        for (key, value) in patchDict { dict[key] = dict[key].map { merge($0, value) } ?? value }
        return dict
    }
    let base = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PaintPlanOptions()))
    let patch = try JSONSerialization.jsonObject(with: Data(json.utf8))
    let merged = try JSONSerialization.data(withJSONObject: merge(base, patch))
    return try JSONDecoder().decode(PaintPlanOptions.self, from: merged)
}

/// Scale recommendation and tiling for the reference. Release builds only: `swift test -c release --filter referenceScale`.
@Test(.enabled(if: TestResources.reference != nil && (isOptimized || ProcessInfo.processInfo.environment["RCUPAINT_REFERENCE_DEBUG"] != nil)))
func referenceScale() async throws {
    let reference = try RGBAImage.load(url: URL(fileURLWithPath: TestResources.reference!))
    let options = try optionsWithOverrides()
    let start = Date()
    let recommendation = try await Planner.recommendScale(reference: reference, options: options)
    print("referenceScale: \(String(format: "%.1f", Date().timeIntervalSince(start)))s K=\(recommendation.colorCount) " +
          "minArea=\(recommendation.minArea)")
    for e in [recommendation.unrounded] + recommendation.evaluations {
        let m = e.metrics
        let label = e.grid.map { String(format: "%.2f pt/px origin (%.3f, %.3f)", $0.pointsPerPixel, $0.originX, $0.originY) }
            ?? "unrounded"
        print("  \(label): ssim=\(String(format: "%.4f", m.ssim)) ΔE=\(String(format: "%.3f", m.meanDeltaE)) " +
              "iou=\(String(format: "%.4f", m.iou)) strokes=\(e.stats.strokes) points=\(e.stats.points) " +
              "est=\(Int(e.stats.estimatedSeconds))s\(e.meetsTargets ? " ok" : "")")
    }
    print("  recommended pointsPerPixel: \(recommendation.recommendedPointsPerPixel.map { "\($0)" } ?? "none")")
    let scale = try #require(recommendation.recommendedPointsPerPixel)
    var fixed = options
    fixed.fixedColorCount = recommendation.colorCount
    fixed.minArea = recommendation.minArea
    fixed.brush.leftoverMinGain = recommendation.leftoverMinGain
    fixed.tune = false
    fixed.grid = recommendation.evaluations.first { $0.grid?.pointsPerPixel == scale }?.grid
    let result = try await Planner.makePlan(reference: reference, options: fixed)
    let tiled = try Tiling.split(plan: result.plan, grid: fixed.grid!, viewportWidth: 1290, viewportHeight: 877)
    print("  tiles: \(tiled.tiles.count) (\(Set(tiled.tiles.map(\.row)).count) rows × " +
          "\(Set(tiled.tiles.map(\.column)).count) columns), pieces \(tiled.pieces.count) from \(result.plan.stats.strokes) strokes")
    print("  untiled plan estimate: \(Int(result.plan.stats.estimatedSeconds))s")
    for strategy in TileOrderStrategy.allCases {
        let e = tiled.estimate(strategy, layerKinds: result.plan.layers.map(\.kind))
        print("  \(strategy): strokes=\(e.strokes) points=\(e.points) sizeChanges=\(e.sizeChanges) " +
              "colorChanges=\(e.colorChanges) layerSelections=\(e.layerSelections) pans=\(e.pans) " +
              "est=\(Int(e.seconds))s (\(String(format: "%.1f", e.seconds / 60)) min)")
    }
    #expect(recommendation.evaluations.contains { $0.meetsTargets })
}
