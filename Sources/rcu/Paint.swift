import ArgumentParser
import Foundation
import RCUCanvas
import RCUCore
import RCUMac
import RCUModels
import RCUPaint

struct Paint: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Reproduce a reference image in a painting app with brush and pen strokes.",
                                                    subcommands: [PaintRun.self, PaintPlanCmd.self, PaintProbe.self], defaultSubcommand: PaintRun.self)
}

struct PaintPlanCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "plan",
                                                    abstract: "Plan the strokes offline, predict the quality and write a preview (no app involved).")
    @Option(help: "Reference image (PNG/JPEG).") var reference: String
    @Option(help: "Output directory (default: bench/runs/paint-plan-<time>).") var out: String?
    @Flag(help: "Name layers by colour instead of asking the visual model.") var offlineLabels = false
    @Option(help: "Visible canvas area in points for the tile estimate, e.g. 1400x860.") var viewport = "1400x860"

    func run() async throws {
        let start = Date()
        let image = try RGBAImage.load(url: URL(fileURLWithPath: (reference as NSString).expandingTildeInPath))
        let labeler: any RegionLabeler
        if offlineLabels {
            labeler = ColorNameLabeler()
        } else {
            let client = try Models.client()
            labeler = JudgeRegionLabeler(judge: LunaJudge(client: client), sessionId: client.sessionId)
        }
        print("reference: \(image.width)×\(image.height) px")

        let recommendation = try await Planner.recommendScale(reference: image)
        print(String(format: "colours K=%d, min area %d px (tuned in %.1f s)", recommendation.colorCount, recommendation.minArea,
                     Date().timeIntervalSince(start)))
        for e in [recommendation.unrounded] + recommendation.evaluations {
            let where_ = e.grid.map { String(format: "%.2f pt/px origin (%.2f, %.2f)", $0.pointsPerPixel, $0.originX, $0.originY) } ?? "unrounded"
            print("  \(where_): " + describe(e.metrics) + (e.meetsTargets ? "  meets targets" : ""))
        }
        guard let scale = recommendation.recommendedPointsPerPixel,
              let grid = recommendation.evaluations.first(where: { $0.grid?.pointsPerPixel == scale })?.grid else {
            throw ValidationError("no candidate scale meets the quality targets")
        }
        print(String(format: "recommended scale: %.2f pt per image pixel", scale))

        var options = PaintPlanOptions()
        options.fixedColorCount = recommendation.colorCount
        options.minArea = recommendation.minArea
        options.brush.leftoverMinGain = recommendation.leftoverMinGain
        options.tune = false
        options.grid = grid
        let result = try await Planner.makePlan(reference: image, options: options, labeler: labeler)
        let named = result.plan.layers.filter { !$0.strokes.isEmpty }
        print("layers (bottom to top), \(named.count) with strokes:")
        for (i, layer) in result.plan.layers.enumerated() where !layer.strokes.isEmpty {
            print("  \(i + 1). \(layer.name) [\(layer.kind.rawValue)] \(layer.strokes.count) strokes")
        }
        print("predicted at the recommended scale: " + describe(result.metrics))
        let s = result.plan.stats
        print(String(format: "operations: %d strokes (brush %d, pen %d), %d points, %d size / %d colour / %d tool changes, about %.0f s of drawing",
                     s.strokes, s.brushStrokes, s.lineStrokes, s.points, s.sizeChanges, s.colorChanges, s.toolChanges, s.estimatedSeconds))
        let size = viewport.lowercased().split(separator: "x").compactMap { Double($0) }
        if size.count == 2 {
            let tiled = try Tiling.split(plan: result.plan, grid: grid, viewportWidth: size[0], viewportHeight: size[1])
            let (strategy, e) = tiled.cheapestStrategy(layerKinds: result.plan.layers.map(\.kind), weights: options.costWeights)
            print(String(format: "tiles: %d for a %@ pt viewport; cheapest order %@: %d pieces, %d pans, %d layer selections, about %.1f min",
                         tiled.tiles.count, viewport, "\(strategy)", e.strokes, e.pans, e.layerSelections, e.seconds / 60))
        }

        let dir = out ?? "bench/runs/paint-plan-\(Int(Date().timeIntervalSince1970))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try result.preview.write(to: URL(fileURLWithPath: dir + "/preview.png"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(result.plan).write(to: URL(fileURLWithPath: dir + "/plan.json"))
        try encoder.encode(recommendation).write(to: URL(fileURLWithPath: dir + "/scale.json"))
        try encoder.encode(result.groupLabels).write(to: URL(fileURLWithPath: dir + "/labels.json"))
        print("wrote \(dir)/preview.png, plan.json and scale.json (\(String(format: "%.1f", Date().timeIntervalSince(start))) s)")
    }

    private func describe(_ m: QualityMetrics) -> String {
        String(format: "SSIM %.4f, mean ΔE %.2f (P95 %.1f), IoU %.4f", m.ssim, m.meanDeltaE, m.p95DeltaE, m.iou)
            + (m.lineFScore.map { String(format: ", line F %.3f", $0) } ?? "")
    }
}

struct PaintProbe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "probe", abstract: "Developer checks of the canvas executor on the open document.")
    @Option var app = "org.krita"
    @Option(help: "Image size of the open document, e.g. 1060x1484.") var size: String
    @Option(help: "Pan by dx,dy points after calibrating and report the measured shift.") var pan: String?
    @Flag(help: "Exercise brush tool, size, colour and layer operations.") var ops = false
    @Flag(help: "Only list the layers.") var layers = false
    @Option(help: "Only save the document to this path.") var saveTo: String?
    @Option(help: "Only hide this layer.") var hide: String?
    @Option(help: "Only select this layer (scrolling the layer panel to it).") var reveal: String?
    @Flag(help: "Only create a new document of --size.") var new = false
    @Flag(help: "Create a new document of --size and check stroke width and placement at --scale (strokes are undone).") var strokeCheck = false
    @Option var scale = 2.0
    @Option(help: "Only rename a layer: old,new.") var rename: String?
    @Option(help: "Only add a layer with this name.") var addLayer: String?

    func run() async throws {
        let dims = size.lowercased().split(separator: "x").compactMap { Int($0) }
        guard dims.count == 2 else { throw ValidationError("size must be WxH") }
        let engine = EngineFactory.make()
        let target = try await desktop.resolveApp(app)
        let canvas = CanvasOps(engine: engine, desktop: desktop, app: target)
        canvas.log = { FileHandle.standardError.write(Data("· \($0)\n".utf8)) }
        if layers { print("layers in view: \(try await canvas.layerNames())\nall layers: \(try await canvas.allLayerNames())"); return }
        if let reveal { _ = try await canvas.selectLayer(reveal); print("selected \(reveal); in view: \(try await canvas.layerNames())"); return }
        if new { try await canvas.newDocument(width: dims[0], height: dims[1]); print("created"); return }
        if strokeCheck {
            try await canvas.newDocument(width: dims[0], height: dims[1])
            let blank = PaintPlan(width: dims[0], height: dims[1], palette: [], layers: [])
            let session = CanvasSession(ops: canvas, desktop: desktop, plan: blank, scale: scale) { m, _ in FileHandle.standardError.write(Data("· \(m)\n".utf8)) }
            let widths: [Double] = [2, 3, 4, 5, 6, 8, 10, 12, 16, 20]
            let checks = try await session.strokeCheck(widths: widths)
            var worst = 0.0
            for c in checks {
                let e = max(abs(c.measuredWidth - c.width), abs(c.offset))
                worst = max(worst, e)
                print(String(format: "width %5.1f px  size %5.1f  measured %6.2f px  offset %+5.2f px  %@", c.width, c.size, c.measuredWidth, c.offset, e <= 0.75 ? "ok" : "OFF"))
            }
            print(String(format: "worst error %.2f px: %@", worst, worst <= 0.75 ? "PASS (≤ 0.75 px)" : "FAIL"))
            return
        }
        if let addLayer { try await canvas.addLayer(named: addLayer); print("layers: \(try await canvas.layerNames())"); return }
        if let rename {
            let parts = rename.split(separator: ",").map(String.init)
            try await canvas.renameLayer(parts[0], to: parts[1])
            print("layers: \(try await canvas.layerNames())")
            return
        }
        if let hide { try await canvas.hideLayer(hide) }
        if let saveTo { try await canvas.save(to: saveTo); print("saved \(saveTo)"); return }
        if ops {
            try await canvas.selectBrushTool()
            try await canvas.setBrushSize(18)
            var times: [Double] = []
            for c in [SRGB8(0x33, 0x73, 0xCC), SRGB8(0xF2, 0xC7, 0x9E), SRGB8(0x1A, 0x14, 0x14), SRGB8(0xD9, 0x33, 0x59), SRGB8(0x5E, 0x8C, 0x31),
                      SRGB8(0x80, 0x80, 0x80), SRGB8(0xFF, 0xFF, 0xFF), SRGB8(0x12, 0x34, 0x56), SRGB8(0xE2, 0x43, 0x6F), SRGB8(0x3A, 0x7B, 0xD5)] {
                let t = DispatchTime.now()
                try await canvas.setColor(c)
                times.append(Double(DispatchTime.now().uptimeNanoseconds - t.uptimeNanoseconds) / 1e9)
                print(String(format: "set %@ in %.2f s (read-back passed)", c.hex, times.last!))
            }
            print(String(format: "mean %.2f s, warm mean (after the first) %.2f s", times.reduce(0, +) / Double(times.count),
                         times.dropFirst().reduce(0, +) / Double(times.count - 1)))
            return
        }
        try await canvas.fitToView()
        try await canvas.zoomTo100()
        try await Task.sleep(nanoseconds: 400_000_000)
        let cap = try await desktop.capture(.window(target, windowId: nil))
        let view = try CanvasView.measureWholePage(cap, imageWidth: dims[0], imageHeight: dims[1])
        print(String(format: "viewport %@; origin (%.2f, %.2f); %.4f pt/px; aspect error %.5f; border %@", view.viewport.compact,
                     view.mapping.origin.x, view.mapping.origin.y, view.mapping.pointsPerPixel, view.mapping.aspectError, "\(view.border)"))
        let page = ScreenRect(x: view.mapping.origin.x, y: view.mapping.origin.y, width: view.mapping.pointsPerPixel * Double(dims[0]),
                              height: view.mapping.pointsPerPixel * Double(dims[1]))
        print("edges: \(CanvasView.visibleEdges(cap, viewport: view.viewport, border: view.border, page: page))")
        if let pan {
            let d = pan.split(separator: ",").compactMap { Double($0) }
            try await canvas.pan(by: Point(x: d[0], y: d[1]), viewport: view.viewport)
            try await Task.sleep(nanoseconds: 300_000_000)
            let after = try await desktop.capture(.window(target, windowId: nil))
            let e = CanvasView.visibleEdges(after, viewport: view.viewport, border: view.border)
            print("after pan edges: \(e)")
            if let l = e.left, let t = e.top {
                print(String(format: "measured shift (%.2f, %.2f) for requested (%.0f, %.0f)", l - view.mapping.origin.x, t - view.mapping.origin.y, d[0], d[1]))
            }
        }
        if ops {
            try await canvas.selectBrushTool()
            try await canvas.setBrushSize(18)
            try await canvas.setColor(SRGB8(0xD9, 0x33, 0x59))
            try await canvas.addLayer(named: "Probe Layer")
            print("layers: \(try await canvas.layerNames())")
        }
    }
}

/// Plans (or loads a plan) and paints it in the app's open document.
enum PaintPlanning {
    static func load(dir: String) throws -> (PaintPlan, Double) {
        let plan = try JSONDecoder().decode(PaintPlan.self, from: Data(contentsOf: URL(fileURLWithPath: dir + "/plan.json")))
        let rec = try JSONDecoder().decode(ScaleRecommendation.self, from: Data(contentsOf: URL(fileURLWithPath: dir + "/scale.json")))
        guard let scale = rec.recommendedPointsPerPixel else { throw ValidationError("the saved plan has no recommended scale") }
        return (plan, scale)
    }

    /// Plan for one exact screen grid, keeping the colours, speck size and layer labels of a first plan.
    static func replanner(reference: String, labels: [RegionLabel], recommendation: ScaleRecommendation) -> @Sendable (ScreenGrid) async throws -> PaintPlan {
        { grid in
            let image = try RGBAImage.load(url: URL(fileURLWithPath: (reference as NSString).expandingTildeInPath))
            var options = PaintPlanOptions()
            options.fixedColorCount = recommendation.colorCount
            options.minArea = recommendation.minArea
            options.brush.leftoverMinGain = recommendation.leftoverMinGain
            options.tune = false
            options.grid = grid
            /// The same colour count gives the same colour groups, so the first plan's labels apply by group index.
            struct Same: RegionLabeler {
                let labels: [RegionLabel]
                func label(groups: [ColorGroupInfo], thumbnailPNG: Data, taxonomy: [String]) async throws -> [RegionLabel] { labels }
            }
            return try await Planner.makePlan(reference: image, options: options, labeler: Same(labels: labels)).plan
        }
    }

    static func make(reference: String, offlineLabels: Bool, forcedScale: Double? = nil, log: (String) -> Void) async throws -> (PaintPlan, Double, ScaleRecommendation, [RegionLabel]) {
        let image = try RGBAImage.load(url: URL(fileURLWithPath: (reference as NSString).expandingTildeInPath))
        let rec = try await Planner.recommendScale(reference: image, candidates: forcedScale.map { [$0] } ?? [0.59, 1, 2, 4])
        guard let scale = forcedScale ?? rec.recommendedPointsPerPixel,
              let grid = rec.evaluations.first(where: { $0.grid?.pointsPerPixel == scale })?.grid else {
            throw ValidationError("no scale meets the quality targets")
        }
        var options = PaintPlanOptions()
        options.fixedColorCount = rec.colorCount
        options.minArea = rec.minArea
        options.brush.leftoverMinGain = rec.leftoverMinGain
        options.tune = false
        options.grid = grid
        let labeler: any RegionLabeler
        if offlineLabels {
            labeler = ColorNameLabeler()
        } else {
            let client = try Models.client()
            labeler = JudgeRegionLabeler(judge: LunaJudge(client: client), sessionId: client.sessionId)
        }
        let result = try await Planner.makePlan(reference: image, options: options, labeler: labeler)
        log(String(format: "planned %d strokes on %d layers at %.2f pt/px (predicted SSIM %.4f, ΔE %.2f, IoU %.4f)", result.plan.stats.strokes,
                   result.plan.layers.count, scale, result.metrics.ssim, result.metrics.meanDeltaE, result.metrics.iou))
        return (result.plan, scale, rec, result.groupLabels)
    }
}

struct PaintRun: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "run", abstract: "Paint a reference image (or a saved plan) in the open document.")
    @Option var app = "org.krita"
    @Option(help: "Reference image to plan from.") var reference: String?
    @Option(help: "Directory with plan.json and scale.json from `rcu paint plan`.") var plan: String?
    @Option(help: "Save the painted document to this path (.kra).") var save: String?
    @Option(help: "Progress file for resuming.") var checkpoint: String?
    @Flag var offlineLabels = false
    @Flag(help: "Create a new document of the plan's size first.") var new = false
    @Option(help: "Paint at this scale (points per image pixel) instead of the recommended one.") var scale: Double?
    @Option(help: "Test hook: leave out these plan strokes (layer:stroke, comma separated) so the correction must repaint them.") var skip: String?
    @Option(help: "Correction passes per tile.") var correction = 2

    func run() async throws {
        let start = Date()
        @Sendable func log(_ s: String) { FileHandle.standardError.write(Data("· \(s)\n".utf8)) }
        var paintPlan: PaintPlan, scale: Double
        var replan: (@Sendable (ScreenGrid) async throws -> PaintPlan)?
        if let plan {
            (paintPlan, scale) = try PaintPlanning.load(dir: plan)
            if let reference, let rec = try? JSONDecoder().decode(ScaleRecommendation.self, from: Data(contentsOf: URL(fileURLWithPath: plan + "/scale.json"))),
               let labels = try? JSONDecoder().decode([RegionLabel].self, from: Data(contentsOf: URL(fileURLWithPath: plan + "/labels.json"))) {
                replan = PaintPlanning.replanner(reference: reference, labels: labels, recommendation: rec)
            }
        } else if let reference {
            let rec: ScaleRecommendation, labels: [RegionLabel]
            (paintPlan, scale, rec, labels) = try await PaintPlanning.make(reference: reference, offlineLabels: offlineLabels, forcedScale: self.scale, log: log)
            replan = PaintPlanning.replanner(reference: reference, labels: labels, recommendation: rec)
        } else { throw ValidationError("give --reference or --plan") }
        let engine = EngineFactory.make()
        let target = try await desktop.resolveApp(app)
        let ops = CanvasOps(engine: engine, desktop: desktop, app: target)
        ops.log = { log($0) }
        if new { try await ops.newDocument(width: paintPlan.width, height: paintPlan.height) }
        let session = CanvasSession(ops: ops, desktop: desktop, plan: paintPlan, scale: scale, replan: replan) { message, fraction in
            log((fraction.map { String(format: "[%3.0f%%] ", $0 * 100) } ?? "") + message)
        }
        var options = PaintJobOptions(savePath: save.map { ($0 as NSString).expandingTildeInPath }, checkpointPath: checkpoint)
        options.correctionPasses = correction
        options.reference = reference.flatMap { try? RGBAImage.load(url: URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath)) }
        options.skip = Set((skip ?? "").split(separator: ",").map(String.init))
        // Ctrl-C or a kill revokes the operation: input stops within one event and held keys and buttons are released.
        let operation = OperationContext()
        let interrupts = [SIGINT, SIGTERM].map { sig -> DispatchSourceSignal in
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler { operation.signal.revoke("interrupted by signal \(sig)") }
            source.resume()
            return source
        }
        defer { interrupts.forEach { $0.cancel() } }
        var report = try await OperationContext.$current.withValue(operation) { try await session.run(options) }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let save, let painted = report.plan {
            let dir = ((save as NSString).expandingTildeInPath as NSString).deletingPathExtension + ".plan"
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try JSONEncoder().encode(painted).write(to: URL(fileURLWithPath: dir + "/plan.json"))
            log("plan as painted: \(dir)/plan.json")
        }
        report.plan = nil
        print(String(decoding: try enc.encode(report), as: UTF8.self))
        print(String(format: "total %.1f s", Date().timeIntervalSince(start)))
        if !report.verified { throw ExitCode(2) }
    }
}
