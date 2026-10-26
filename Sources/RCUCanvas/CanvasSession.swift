import Foundation
import RCUCore
import RCUPaint

public struct PaintJobOptions: Sendable {
    /// Where the painted document is saved at the end (nil: not saved).
    public var savePath: String?
    /// Progress file for resuming a stopped job.
    public var checkpointPath: String?
    /// Costs used to pick the execution order (seconds per operation, measured on Krita).
    public var weights: OperationCostWeights
    /// Margin between the planned viewport and the edge of the visible canvas, in points.
    public var margin: Double = 24
    /// Hide the document's own background layer at the end, so unpainted areas stay transparent like the reference.
    public var transparentBackground = true
    /// Closed-loop passes per tile: compare the canvas with the simulation and repaint strokes under error blobs.
    public var correctionPasses = 2
    /// Test hook: plan strokes ("layer:stroke") left out on purpose, to prove the correction repaints them.
    public var skip: Set<String> = []
    /// The quality the saved result must reach (against `reference` when given, else the plan's own simulation).
    public var quality = QualityTargets(ssim: 0.97, meanDeltaE: 3.0, iou: 0.99)
    public var reference: RGBAImage?

    public init(savePath: String? = nil, checkpointPath: String? = nil) {
        self.savePath = savePath
        self.checkpointPath = checkpointPath
        // Measured on Krita (October 2026): colour via the colour dialog, size via the toolbar slider, a pan plus its
        // edge check, and drags at one point per display refresh including per-call overhead.
        var w = OperationCostWeights()
        w.colorChange = 2.3
        w.sizeChange = 0.4
        w.layerSwitch = 0.3
        w.tileChange = 2.5
        w.perPoint = 0.009
        w.perStroke = 0.03
        weights = w
    }
}

public struct PaintReport: Codable, Sendable {
    public var strategy: String
    public var tiles: Int
    public var pieces: Int
    public var points: Int
    public var colorChanges = 0
    public var sizeChanges = 0
    public var layerSelections = 0
    public var pans = 0
    public var interruptions = 0
    /// Strokes repainted by the closed-loop correction.
    public var corrected = 0
    public var maxEdgeCorrection = 0.0
    public var calibrationErrorPx: Double?
    /// Measured stroke width = a · brush size + b (image px), from probe strokes.
    public var brushWidthFit: [Double]?
    public var seconds: [String: Double] = [:]
    public var saved: String?
    /// The plan as painted (after re-planning for the measured grid).
    public var plan: PaintPlan?
    /// Quality of the saved document, measured from the file itself.
    public var quality: PaintQuality?
    /// True only when the document was saved by this job and its quality met the targets; otherwise `unmet` says what
    /// is missing and the checkpoint is kept for recovery.
    public var verified = false
    public var unmet: [String] = []
}

public struct PaintQuality: Codable, Sendable {
    /// "reference" or "simulation": what the saved document was compared with.
    public var against: String
    public var metrics: QualityMetrics
    public var passed: Bool
}

/// Progress that survives a stopped job. Version 2 identifies the work completely: the requested plan's full content,
/// the re-planned plan actually painted, the document (by the file it was saved as, which its title shows), the
/// execution order and the geometry that produced it. A checkpoint that does not match on all of them never resumes.
struct PaintCheckpoint: Codable {
    static let currentVersion = 2
    var version: Int?
    /// Version 1's partial identity (dimensions, counts and layer names), kept so old files stay readable.
    var planHash: Int
    var planDigest: String?
    var paintedDigest: String?
    /// The file the document was saved as at the start: its identity. Nil when the job saves nowhere (no resume).
    var document: String?
    var strategy: String?
    var sequenceDigest: String?
    var layersReady: Bool
    var stepsDone: Int
    /// The canvas as first calibrated: a resumed job finds its painted page against this border.
    var viewport: ScreenRect?
    var border: [UInt8]?
}

/// Reproduces a paint plan in a painting app through its GUI: calibrates the view from the page's own edges, zooms,
/// creates the layers, and paints every piece with mouse drags, tile by tile, keeping the image↔screen mapping exact.
public final class CanvasSession: @unchecked Sendable {
    let ops: CanvasCapabilities
    let desktop: DesktopIO
    private(set) var plan: PaintPlan
    /// Re-plans for the screen grid actually measured (scale and sub-point origin), so rounding matches the prediction.
    let replan: (@Sendable (ScreenGrid) async throws -> PaintPlan)?
    let scale: Double
    let progress: @Sendable (String, Double?) -> Void
    private var viewport = ScreenRect(x: 0, y: 0, width: 0, height: 0)
    private var border: [UInt8] = [128, 128, 128]
    private var origin = Point(x: 0, y: 0)
    private var pointsPerPixel = 0.0
    private var needsHover = true
    /// Measured (size, width) pairs, increasing; sizes are chosen by inverting this curve so strokes come out as planned.
    private var widthCurve: [(size: Double, width: Double)] = []
    private var report: PaintReport

    public init(ops: CanvasCapabilities, desktop: DesktopIO, plan: PaintPlan, scale: Double,
                replan: (@Sendable (ScreenGrid) async throws -> PaintPlan)? = nil,
                progress: @escaping @Sendable (String, Double?) -> Void) {
        self.ops = ops
        self.desktop = desktop
        self.plan = plan
        self.replan = replan
        self.scale = scale
        self.progress = progress
        report = PaintReport(strategy: "", tiles: 0, pieces: 0, points: 0)
    }

    var app: AppRef { ops.app }

    static let debugSelection = ProcessInfo.processInfo.environment["RCU_DEBUG_SELECTION"] == "1"

    func timed<T>(_ phase: String, _ work: () async throws -> T) async rethrows -> T {
        let t = Date()
        defer { report.seconds[phase, default: 0] += Date().timeIntervalSince(t) }
        let r = try await work()
        if Self.debugSelection, let cmds = try? await desktop.menuIndex(app),
           let deselect = cmds.first(where: { ($0.path.last ?? "").range(of: "Auswahl aufheben|Deselect", options: .regularExpression) != nil }) {
            progress("debug after \(phase): selection \(deselect.enabled ? "PRESENT" : "none")", nil)
        }
        return r
    }

    // MARK: Job

    public func run(_ options: PaintJobOptions) async throws -> PaintReport {
        let digest = Self.digest(of: plan)
        var checkpoint = try resumable(options.checkpointPath, digest: digest)
            ?? PaintCheckpoint(version: PaintCheckpoint.currentVersion, planHash: legacyHash(), planDigest: digest, layersReady: false, stepsDone: 0)
        // A resumed job continues only in its own document, which shows the file it was saved as in its title.
        if checkpoint.layersReady, let document = checkpoint.document { try await requireDocument(document) }

        progress("calibrating the canvas", 0)
        let known = checkpoint.layersReady ? checkpoint.viewport.flatMap { v in checkpoint.border.map { (v, $0) } } : nil
        try await timed("calibrate") { try await calibrateAt100(known: known) }
        checkpoint.viewport = viewport
        checkpoint.border = border
        save(checkpoint, options.checkpointPath)
        try await timed("tools") { try await ops.selectBrushTool() }
        do { try await timed("tools") { try await ops.setSmoothingOff() } } catch { progress("could not turn smoothing off (\(error)); continuing", nil) }
        progress("zooming to \(scale) pt per pixel", 0.02)
        try await timed("zoom") { try await zoomToScale() }

        let inner = viewport.insetBy(options.margin)
        var tiled = try Tiling.split(plan: plan, grid: ScreenGrid(pointsPerPixel: pointsPerPixel, originX: origin.x, originY: origin.y),
                                     viewportWidth: inner.width, viewportHeight: inner.height)
        // The first tile's page edges fix the sub-point origin; pans move by whole points, so this grid holds throughout.
        let paintedPath = options.checkpointPath.map { $0 + ".plan.json" }
        if checkpoint.layersReady {
            // Resuming continues the plan that was being painted (the re-planned one), and only that exact plan.
            guard let path = paintedPath, let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let painted = try? JSONDecoder().decode(PaintPlan.self, from: data), Self.digest(of: painted) == checkpoint.paintedDigest else {
                throw CanvasError.checkpoint("the plan painted so far is missing or changed next to the checkpoint; it cannot be resumed")
            }
            plan = painted
            tiled = try Tiling.split(plan: plan, grid: ScreenGrid(pointsPerPixel: pointsPerPixel, originX: origin.x, originY: origin.y),
                                     viewportWidth: inner.width, viewportHeight: inner.height)
            progress("resuming at step \(checkpoint.stepsDone + 1)", 0.03)
        } else if let replan {
            try await timed("pan") { try await show(tiled.tiles[0], inner: inner) }
            progress(String(format: "re-planning for the measured grid (origin %.2f, %.2f)", origin.x, origin.y), 0.025)
            let grid = ScreenGrid(pointsPerPixel: pointsPerPixel, originX: origin.x, originY: origin.y)
            plan = try await timed("replan") { try await replan(grid) }
            tiled = try Tiling.split(plan: plan, grid: grid, viewportWidth: inner.width, viewportHeight: inner.height)
        }
        if !checkpoint.layersReady, let path = paintedPath { try? JSONEncoder().encode(plan).write(to: URL(fileURLWithPath: path), options: .atomic) }
        checkpoint.paintedDigest = Self.digest(of: plan)
        let expected = CanvasOps.ExpectedDocument(width: plan.width, height: plan.height, layers: plan.layers.map(\.name))
        if !checkpoint.layersReady {
            progress("creating \(plan.layers.count) layers", 0.028)
            try await timed("layers") { try await createLayers() }
            // Saving now gives the document its identity (its file name in the title): a stopped job resumes only there.
            if let path = options.savePath {
                try await timed("save") { try await ops.save(to: path, document: expected) }
                checkpoint.document = path
            }
            checkpoint.layersReady = true
            save(checkpoint, options.checkpointPath)
        }
        let (strategy, estimate) = tiled.cheapestStrategy(layerKinds: plan.layers.map(\.kind), weights: options.weights,
                                                          allowed: Self.allowedStrategies(correctionPasses: options.correctionPasses))
        let steps = tiled.steps(strategy)
        let sequence = Self.digest(of: steps, pieces: tiled.pieces)
        if checkpoint.stepsDone > 0, checkpoint.strategy != strategy.rawValue || checkpoint.sequenceDigest != sequence {
            // A different view (window size, zoom) splits the work differently: a step index would skip or repeat pieces.
            throw CanvasError.checkpoint("the view no longer reproduces the painting order of the checkpoint (window size or zoom changed)")
        }
        checkpoint.strategy = strategy.rawValue
        checkpoint.sequenceDigest = sequence
        save(checkpoint, options.checkpointPath)
        report.strategy = "\(strategy)"
        report.tiles = tiled.tiles.count
        report.pieces = tiled.pieces.count
        report.points = tiled.pieces.reduce(0) { $0 + $1.points.count }
        progress(String(format: "painting %d pieces in %d tiles (%@ order, about %.0f min)", tiled.pieces.count, tiled.tiles.count,
                        "\(strategy)", estimate.seconds / 60), 0.03)

        var currentTile: Int?
        var calibrated = false
        for (i, step) in steps.enumerated() where i >= checkpoint.stepsDone {
            if currentTile != step.tile {
                try await timed("pan") { try await show(tiled.tiles[step.tile], inner: inner) }
                currentTile = step.tile
                if !calibrated {
                    report.calibrationErrorPx = try await timed("calibrate") { try await calibrationDot() }
                    widthCurve = try await timed("calibrate") { try await calibrateBrushWidth() }
                    report.brushWidthFit = widthCurve.flatMap { [$0.size, $0.width] }
                    calibrated = true
                }
            }
            try await timed("layers") { try await select(layer: step.layer) }
            for index in step.pieces where !options.skip.contains("\(tiled.pieces[index].layer):\(tiled.pieces[index].stroke)") {
                try await paint(tiled.pieces[index], tile: tiled.tiles[step.tile], inner: inner)
            }
            // Tile-major order finishes a tile here: check it against the simulation while it is on screen.
            let tileDone = strategy == .tileMajor && (i + 1 == steps.count || steps[i + 1].tile != step.tile)
            if tileDone, options.correctionPasses > 0 {
                try await timed("correct") { try await correct(tile: step.tile, tiled: tiled, inner: inner, passes: options.correctionPasses) }
            }
            checkpoint.stepsDone = i + 1
            save(checkpoint, options.checkpointPath)
            progress("painted step \(i + 1) of \(steps.count)", 0.03 + 0.92 * Double(i + 1) / Double(steps.count))
        }
        // Other orders finish tiles only at the end: every tile is checked and repaired then.
        if strategy != .tileMajor, options.correctionPasses > 0 {
            for tile in tiled.tiles.indices where tiled.pieces.contains(where: { $0.tile == tile }) {
                try await timed("pan") { try await show(tiled.tiles[tile], inner: inner) }
                try await timed("correct") { try await correct(tile: tile, tiled: tiled, inner: inner, passes: options.correctionPasses) }
            }
        }
        if options.transparentBackground {
            let names = try await ops.allLayerNames()
            for name in names where Self.backgroundNames.contains(name.lowercased()) {
                try await timed("layers") { try await ops.hideLayer(name) }
            }
        }
        // Completion needs the saved file itself: written by this job, readable, and of the required quality.
        if let path = options.savePath {
            progress("saving \(path)", 0.97)
            try await timed("save") {
                if checkpoint.document == path { try await ops.saveAgain(path, document: expected) } else { try await ops.save(to: path, document: expected) }
            }
            report.saved = path
            do {
                let q = try assessQuality(path, options)
                report.quality = q
                if !q.passed {
                    report.unmet.append(String(format: "quality against the %@: SSIM %.4f (≥ %.2f), ΔE %.2f (≤ %.1f), IoU %.4f (≥ %.3f)", q.against,
                                               q.metrics.ssim, options.quality.ssim, q.metrics.meanDeltaE, options.quality.meanDeltaE, q.metrics.iou, options.quality.iou))
                }
            } catch {
                report.unmet.append("the saved document could not be read: \(error)")
            }
        } else {
            report.unmet.append("the document was not saved, so its quality is unmeasured")
        }
        report.verified = report.unmet.isEmpty
        if report.verified, let path = options.checkpointPath {
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(atPath: path + ".plan.json")
        } else if !report.verified {
            progress("not verified: \(report.unmet.joined(separator: "; "))\(options.checkpointPath == nil ? "" : "; the checkpoint is kept")", nil)
        }
        progress("done", 1)
        report.plan = plan
        return report
    }

    /// Orders that keep painter's order; any order when correction passes repair the seams the others leave.
    static func allowedStrategies(correctionPasses: Int) -> Set<TileOrderStrategy> {
        correctionPasses > 0 ? Set(TileOrderStrategy.allCases) : TileOrderStrategy.exactOrder
    }

    /// Measures the saved document (its stored projection) against the reference, or the plan's simulation.
    func assessQuality(_ path: String, _ options: PaintJobOptions) throws -> PaintQuality {
        let merged = try KraDocument.open(URL(fileURLWithPath: path)).mergedImage()
        let target = options.reference ?? Simulator.render(plan: plan, background: options.transparentBackground ? nil : .white)
        let m = Metrics.compare(result: merged, reference: target)
        let q = options.quality
        return PaintQuality(against: options.reference == nil ? "simulation" : "reference", metrics: m,
                            passed: m.ssim >= q.ssim && m.meanDeltaE <= q.meanDeltaE && m.iou >= q.iou)
    }

    /// The checkpoint to resume, nil when there is none. One that exists but cannot identify this exact work (an older
    /// format, another plan, no document identity) stops the job before any input, and its file is left in place.
    func resumable(_ path: String?, digest: String) throws -> PaintCheckpoint? {
        guard let path, FileManager.default.fileExists(atPath: path) else { return nil }
        guard let c = loadCheckpoint(path) else { throw CanvasError.checkpoint("\(path) is not a readable checkpoint; move it away to start over") }
        guard c.version == PaintCheckpoint.currentVersion else {
            throw CanvasError.checkpoint("\(path) is an older checkpoint without plan and document identity; move it away to start over")
        }
        guard c.planDigest == digest else { throw CanvasError.checkpoint("\(path) belongs to another plan; move it away to start over") }
        guard c.layersReady, c.document != nil else {
            throw CanvasError.checkpoint("\(path) has no identified document (the job was not saving, or stopped while creating layers); start over")
        }
        return c
    }

    /// The document must show the file the job saved it as (its title carries the file name).
    func requireDocument(_ path: String) async throws {
        let name = (path as NSString).lastPathComponent, stem = (name as NSString).deletingPathExtension
        let snap = try await desktop.snapshot(app, options: SnapshotOptions(allWindows: true, maxElements: 0))
        let titles = snap.windows.map(\.title)
        guard titles.contains(where: { $0.contains(name) || (!stem.isEmpty && $0.contains(stem)) }) else {
            throw CanvasError.checkpoint("the open document is not \(name) (windows: \(titles.joined(separator: ", "))); open it before resuming")
        }
    }

    // MARK: Calibration and view

    /// At 100% the whole page is visible: its edges give the scale and position exactly. A blank page is found by
    /// itself; a page already painted (a resumed job) is found by its edges against the canvas border measured before.
    func calibrateAt100(known: (viewport: ScreenRect, border: [UInt8])? = nil) async throws {
        try await ops.deselect()
        try await ops.fitToView()
        try await ops.zoomTo100()
        let cap = try await settledCapture()
        let state: CanvasViewState
        do {
            state = try CanvasView.measureWholePage(cap, imageWidth: plan.width, imageHeight: plan.height)
        } catch {
            if let known, let measured = CanvasView.paintedPage(cap, viewport: known.viewport, border: known.border,
                                                                 imageWidth: plan.width, imageHeight: plan.height) {
                state = measured
            } else if let fitted = try await measureFitted() {
                state = fitted
            } else {
                throw error
            }
        }
        guard state.mapping.aspectError < 0.01 else {
            throw CanvasError.calibration(String(format: "the open document does not have the plan's aspect ratio (error %.3f)", state.mapping.aspectError))
        }
        viewport = state.viewport
        border = state.border
        origin = state.mapping.origin
        pointsPerPixel = state.mapping.pointsPerPixel
    }

    /// A page larger than the view at 100 % is measured whole where it fits (the app's fit-to-view zoom). The scale at
    /// 100 % follows from the zoom the app shows, and the origin from zooming about the view's centre; the first tile's
    /// page corner then makes the origin exact.
    func measureFitted() async throws -> CanvasViewState? {
        try await ops.fitToView()
        let cap = try await settledCapture()
        guard let fitted = try? CanvasView.measureWholePage(cap, imageWidth: plan.width, imageHeight: plan.height) else { return nil }
        try await ops.zoomTo100()
        let at100 = try await settledCapture()
        let e = CanvasView.visibleEdges(at100, viewport: fitted.viewport, border: fitted.border)
        // The scale at 100 % from two opposite edges in view (exact), else from the zoom the fitted view showed (its reading
        // can lag the zoom, so it is only the last resort).
        var ppp: Double
        if let l = e.left, let r = e.right, r - l > 60 {
            ppp = (r - l) / Double(plan.width)
        } else if let t = e.top, let b = e.bottom, b - t > 60 {
            ppp = (b - t) / Double(plan.height)
        } else {
            let window = try await desktop.snapshot(app, options: SnapshotOptions(allWindows: false, maxElements: 0)).windows.first?.frame ?? fitted.viewport
            try await ops.fitToView()
            _ = try await settledCapture()
            guard let z = await CanvasView.zoomPercent(desktop: desktop, app: app, window: window), z > 1, abs(z - 100) > 0.5 else { return nil }
            ppp = fitted.mapping.pointsPerPixel * 100 / z
            try await ops.zoomTo100()
            _ = try await settledCapture()
        }
        let k = ppp / fitted.mapping.pointsPerPixel, c = fitted.viewport.center
        var origin = Point(x: c.x + (fitted.mapping.origin.x - c.x) * k, y: c.y + (fitted.mapping.origin.y - c.y) * k)
        var edges = e
        // An axis with no edge in view is only guessed, and the guess grows with the zoom: the page (a little larger than
        // the view at 100 %) is panned until one of that axis's edges shows.
        let w = ppp * Double(plan.width), h = ppp * Double(plan.height), view = fitted.viewport
        if edges.top == nil && edges.bottom == nil || edges.left == nil && edges.right == nil {
            let dx = edges.left == nil && edges.right == nil ? max(40, (w - view.width) / 2 + 40) : 0
            let dy = edges.top == nil && edges.bottom == nil ? max(40, (h - view.height) / 2 + 40) : 0
            try await ops.pan(by: Point(x: dx, y: dy), viewport: view)
            report.pans += 1
            origin = Point(x: origin.x + dx, y: origin.y + dy)
            edges = CanvasView.visibleEdges(try await settledCapture(), viewport: view, border: fitted.border)
            if Self.debugSelection { progress("debug panned (\(dx), \(dy)) at 100%: edges \(edges)", nil) }
        }
        if let l = edges.left { origin.x = l } else if let r = edges.right { origin.x = r - w }
        if let t = edges.top { origin.y = t } else if let b = edges.bottom { origin.y = b - h }
        progress(String(format: "the page does not fit the view at 100%%: scale %.4f pt per pixel from %@", ppp,
                        e.left != nil && e.right != nil || e.top != nil && e.bottom != nil ? "its edges at 100%" : "the fitted zoom"), nil)
        if Self.debugSelection { progress("debug page at 100%: edges \(edges), origin \(origin)", nil) }
        var state = fitted
        state.mapping.pointsPerPixel = ppp
        state.mapping.origin = origin
        return state
    }

    /// Zooms in with the app's own command until it shows the planned scale. The view zooms about the viewport
    /// centre, which predicts the new origin; the first tile's page edges then make it exact.
    func zoomToScale() async throws {
        let s100 = pointsPerPixel
        let target = scale / s100 * 100
        let window = try await desktop.snapshot(app, options: SnapshotOptions(allWindows: false, maxElements: 0)).windows.first?.frame
            ?? viewport
        var percent = 100.0
        // Some apps zoom about the pointer: resting it at the view's centre keeps the zoom where it is predicted.
        try await hover(viewport.center)
        for _ in 0..<16 where percent < target - 0.5 {
            try await ops.zoomIn()
            // The zoom reading changes once the app applied the step.
            let asked = DispatchTime.now()
            var shown: Double?
            repeat {
                shown = await CanvasView.zoomPercent(desktop: desktop, app: app, window: window)
            } while (shown ?? 0) <= percent + 0.1 && Self.ms(since: asked) < 1500
            guard let p = shown else { continue }
            percent = p
            if Self.debugSelection { progress(String(format: "debug zoom reads %.1f%% (target %.1f%%)", p, target), nil) }
        }
        // Apps zoom in fixed steps; the first step at or above the planned scale only adds precision (the plan is made
        // again for the measured grid).
        guard percent >= target - 0.5 else {
            throw CanvasError.calibration(String(format: "zoom reached %.1f%%, not the planned %.1f%%", percent, target))
        }
        if percent > target + 0.5 { progress(String(format: "zoomed to %.0f%% (the nearest step above the planned %.0f%%)", percent, target), nil) }
        let k = percent / 100 * s100 / pointsPerPixel
        let c = viewport.center
        origin = Point(x: c.x + (origin.x - c.x) * k, y: c.y + (origin.y - c.y) * k)
        pointsPerPixel = percent / 100 * s100
        try await anchorOnPageCorner()
    }

    /// Zoomed in, the page usually fills the view with no edge in sight, and the point the app zoomed about is only a
    /// guess. The page's top-left corner is panned into view and measured there, so the origin is exact before any
    /// stroke depends on it.
    func anchorOnPageCorner() async throws {
        // A page that fits in the view is measured whole, like the calibration at 100%.
        let w = pointsPerPixel * Double(plan.width), h = pointsPerPixel * Double(plan.height)
        if w <= viewport.width - 40, h <= viewport.height - 40 {
            let cap = try await settledCapture()
            if let whole = (try? CanvasView.measureWholePage(cap, imageWidth: plan.width, imageHeight: plan.height))
                ?? CanvasView.paintedPage(cap, viewport: viewport, border: border, imageWidth: plan.width, imageHeight: plan.height),
               abs(whole.mapping.pointsPerPixel - pointsPerPixel) / pointsPerPixel < 0.02 {
                origin = whole.mapping.origin
                if Self.debugSelection { progress(String(format: "debug whole page at (%.2f, %.2f)", origin.x, origin.y), nil) }
                return
            }
        }
        let target = viewport.insetBy(60)
        var lastMeasured: Point?
        var lastDelta = Point(x: 0, y: 0)
        if Self.debugSelection { progress("debug corner search from origin \(origin) at \(pointsPerPixel) pt per pixel, viewport \(viewport)", nil) }
        for _ in 0..<6 {
            let delta = Point(x: (target.x - origin.x).rounded(), y: (target.y - origin.y).rounded())
            // Farther than the page itself is large can only be a wrong prediction (a misread zoom): stop before panning.
            let span = 2 * max(w, h) + max(viewport.width, viewport.height)
            if abs(delta.x) > span || abs(delta.y) > span {
                throw CanvasError.calibration(String(format: "the page's predicted corner is %.0f×%.0f pt away, farther than the page is large", delta.x, delta.y))
            }
            lastDelta = delta
            if abs(delta.x) >= 1 || abs(delta.y) >= 1 {
                try await ops.pan(by: delta, viewport: viewport)
                origin = Point(x: origin.x + delta.x, y: origin.y + delta.y)
                report.pans += 1
                needsHover = true
            }
            let cap = try await settledCapture()
            // Scan lines run through where the page should be (a small page is missed by lines spread over the view),
            // and over the whole view when that finds nothing.
            let predicted = ScreenRect(x: origin.x, y: origin.y, width: pointsPerPixel * Double(plan.width), height: pointsPerPixel * Double(plan.height))
            var e = CanvasView.visibleEdges(cap, viewport: viewport, border: border, page: predicted)
            if e.left == nil && e.right == nil && e.top == nil && e.bottom == nil {
                e = CanvasView.visibleEdges(cap, viewport: viewport, border: border)
            }
            if Self.debugSelection { progress("debug corner edges \(e)", nil) }
            if let l = e.left { origin.x = l } else if let r = e.right { origin.x = r - pointsPerPixel * Double(plan.width) }
            if let t = e.top { origin.y = t } else if let b = e.bottom { origin.y = b - pointsPerPixel * Double(plan.height) }
            // Measured and where it was meant to be: later steps can rely on the page filling the view from there. A page
            // the app keeps in place (small pages stay centred) is accepted where it is once both edges are measured.
            if e.left != nil, e.top != nil {
                if abs(origin.x - target.x) <= 3, abs(origin.y - target.y) <= 3 { return }
                if let last = lastMeasured, abs(origin.x - last.x) < max(2, abs(lastDelta.x) / 2), abs(origin.y - last.y) < max(2, abs(lastDelta.y) / 2) { return }
                lastMeasured = origin
            }
            // An edge out of sight on a side the page covers lies beyond that side: guess further out and pan again.
            let s = cap.scale
            func page(_ x: Double, _ y: Double) -> Bool {
                !CanvasView.isBorder(cap, Int(((x - cap.origin.x) * s).rounded(.down)), Int(((y - cap.origin.y) * s).rounded(.down)), border)
            }
            if e.left == nil, e.right == nil, page(viewport.x + 4, viewport.center.y) { origin.x -= viewport.width * 0.6 }
            if e.top == nil, e.bottom == nil, page(viewport.center.x, viewport.y + 4) { origin.y -= viewport.height * 0.6 }
        }
        throw CanvasError.calibration("the page's corner did not come into view after zooming")
    }

    func screen(_ p: Point) -> ScreenPoint {
        ScreenPoint(x: (origin.x + pointsPerPixel * p.x).rounded(), y: (origin.y + pointsPerPixel * p.y).rounded())
    }

    /// Pans so the tile's planned viewport sits inside the visible canvas, then corrects the origin from visible page edges.
    func show(_ tile: TiledPlan.Tile, inner: ScreenRect) async throws {
        let want = Point(x: inner.x - pointsPerPixel * tile.viewport.x, y: inner.y - pointsPerPixel * tile.viewport.y)
        var delta = Point(x: (want.x - origin.x).rounded(), y: (want.y - origin.y).rounded())
        // A page that already lies wholly inside the view needs no pan (apps keep small pages centred anyway).
        let page = ScreenRect(x: origin.x, y: origin.y, width: pointsPerPixel * Double(plan.width), height: pointsPerPixel * Double(plan.height))
        if page.minX >= inner.minX, page.maxX <= inner.maxX, page.minY >= inner.minY, page.maxY <= inner.maxY { delta = Point(x: 0, y: 0) }
        if abs(delta.x) >= 1 || abs(delta.y) >= 1 {
            try await ops.pan(by: delta, viewport: viewport)
            origin = Point(x: origin.x + delta.x, y: origin.y + delta.y)
            report.pans += 1
            needsHover = true
        }
        try await verifyOrigin()
    }

    func verifyOrigin() async throws {
        let cap = try await settledCapture()
        let page = ScreenRect(x: origin.x, y: origin.y, width: pointsPerPixel * Double(plan.width), height: pointsPerPixel * Double(plan.height))
        let edges = CanvasView.visibleEdges(cap, viewport: viewport, border: border, page: page)
        let mapping = CanvasMapping(imageWidth: plan.width, imageHeight: plan.height, origin: origin, pointsPerPixel: pointsPerPixel,
                                    orientation: .identity, aspectError: 0)
        let (refined, _) = CanvasView.refine(mapping, with: edges)
        if Self.debugSelection { progress(String(format: "debug edges %@ → origin (%.2f, %.2f) from (%.2f, %.2f)", edges.description, refined.origin.x, refined.origin.y, origin.x, origin.y), nil) }
        let correction = max(abs(refined.origin.x - origin.x), abs(refined.origin.y - origin.y))
        report.maxEdgeCorrection = max(report.maxEdgeCorrection, correction)
        if correction > 40 { throw CanvasError.calibration(String(format: "the view is %.0f pt away from where panning should have put it", correction)) }
        origin = refined.origin
    }

    /// A dot at a known image position must land within half an image pixel; it is undone afterwards.
    func calibrationDot() async throws -> Double {
        // Two probe colours: a colour the app kept from an earlier session cannot pass both by coincidence.
        do { _ = try await probeDot(ink: SRGB8(0, 255, 255)); return try await probeDot(ink: SRGB8(255, 0, 255)) } catch CanvasError.wrongInk {
            // The dialog confirmed the colour, yet the brush painted another one: the swatch that was clicked is not the
            // brush colour (the other of the two squares). Locate it again and probe once more.
            progress("the probe dot had the wrong colour; locating the colour swatch again", nil)
            ops.forgetVisualTargets()
            _ = try await probeDot(ink: SRGB8(0, 255, 255))
            return try await probeDot(ink: SRGB8(255, 0, 255))
        }
    }

    func probeDot(ink probe: SRGB8) async throws -> Double {
        let cx = (viewport.center.x - origin.x) / pointsPerPixel, cy = (viewport.center.y - origin.y) / pointsPerPixel
        let p = Point(x: max(4, min(Double(plan.width) - 4, cx.rounded())), y: max(4, min(Double(plan.height) - 4, cy.rounded())))
        let at = screen(p)
        try await ops.setColor(probe)
        try await ops.setBrushSize(6)
        try await hover(at)
        let region = ScreenRect(x: at.x - 30, y: at.y - 30, width: 60, height: 60)
        let before = try await crop(region)
        _ = try await desktop.perform(.drag([at, at]), on: app, preference: .foreground)
        let after = try await shownChange(region, from: before.0)
        try await ops.undo()
        needsHover = true
        guard let bounds = CalibrationMath.changedBounds(before: before.0, after: after.0, pixelsPerPoint: before.1,
                                                         captureOrigin: Point(x: region.x, y: region.y)) else {
            throw CanvasError.calibration("a probe dot did not appear on the canvas (layer locked, wrong tool or alpha protection?)")
        }
        // The dot must be magenta: a confirmed colour that does not reach the brush means the wrong swatch was used.
        let ink = Self.meanChange(before: before.0, after: after.0)
        // Close to the probe colour also means an opaque brush, which makes repainting an interrupted stroke harmless.
        if let ink, abs(ink.r - Double(probe.r)) > 30 || abs(ink.g - Double(probe.g)) > 30 || abs(ink.b - Double(probe.b)) > 30 {
            throw CanvasError.wrongInk
        }
        let centre = Point(x: bounds.x + bounds.width / 2, y: bounds.y + bounds.height / 2)
        let expected = Point(x: at.x, y: at.y)
        let errorPx = hypot(centre.x - expected.x, centre.y - expected.y) / pointsPerPixel
        guard errorPx <= 1.5 else {
            throw CanvasError.calibration(String(format: "a probe dot landed %.2f image px from its target", errorPx))
        }
        return errorPx
    }

    /// The brush size that paints a stroke `width` image pixels wide (piecewise-linear inverse of the measured curve,
    /// extrapolated from its end segments), rounded to the app's 0.1 px steps.
    func brushSize(for width: Double) -> Double {
        guard widthCurve.count >= 2 else { return max(1, (width * 10).rounded() / 10) }
        // Below the smallest measured size the app's brush is unknown.
        if width <= widthCurve[0].width { return widthCurve[0].size }
        var i = 0
        while i < widthCurve.count - 2, width > widthCurve[i + 1].width { i += 1 }
        let a = widthCurve[i], b = widthCurve[i + 1]
        let t = b.width != a.width ? (width - a.width) / (b.width - a.width) : 0
        let s = a.size + t * (b.size - a.size)
        return max(1, (s * 10).rounded() / 10)
    }

    /// Probe strokes at several sizes (dense where line art lives), each measured from a capture and undone.
    func calibrateBrushWidth() async throws -> [(size: Double, width: Double)] {
        let cx = ((viewport.center.x - origin.x) / pointsPerPixel).rounded(), cy = ((viewport.center.y - origin.y) / pointsPerPixel).rounded()
        var samples: [(Double, Double)] = []
        for size in [1.0, 1.5, 2.5, 4.0, 8.0, 18.0] {
            try await ops.setBrushSize(size)
            let length = max(30, size * 4)
            let a = Point(x: cx - length / 2, y: cy), b = Point(x: cx + length / 2, y: cy)
            let pa = screen(a), pb = screen(b)
            let pad = max(12, size * pointsPerPixel * 2)
            let region = ScreenRect(x: pa.x - pad, y: pa.y - pad, width: pb.x - pa.x + 2 * pad, height: 2 * pad)
            try await hover(pa)
            let before = try await crop(region)
            let n = max(2, Int((pb.x - pa.x) / 6))
            let path = (0...n).map { i in ScreenPoint(x: pa.x + (pb.x - pa.x) * Double(i) / Double(n), y: pa.y) }
            _ = try await desktop.perform(.drag(path), on: app, preference: .foreground)
            let after = try await shownChange(region, from: before.0)
            try await ops.undo()
            needsHover = true
            guard let w = Self.strokeThickness(before: before.0, after: after.0, ink: ops.color) else { continue }
            samples.append((size, w / before.1 / pointsPerPixel))
        }
        guard samples.count >= 3 else { throw CanvasError.calibration("probe strokes did not show up on the canvas") }
        // Widths must grow with size; a sample that breaks that (a capture glitch) is dropped.
        var curve: [(size: Double, width: Double)] = []
        for s in samples.sorted(by: { $0.0 < $1.0 }) where curve.last.map({ s.1 > $0.width }) ?? true { curve.append((s.0, s.1)) }
        progress("brush width (size → measured px): " + curve.map { String(format: "%.1f→%.2f", $0.size, $0.width) }.joined(separator: ", "), nil)
        guard curve.count >= 3, let last = curve.last, last.width / last.size > 0.7, last.width / last.size < 1.4 else {
            throw CanvasError.calibration("brush widths are not proportional to the size setting")
        }
        return curve
    }

    /// Sub-pixel thickness (capture pixels) of a horizontal stroke: summed colour change down the middle column.
    public struct StrokeCheck: Codable, Sendable {
        public var width: Double
        public var size: Double
        public var measuredWidth: Double
        /// Measured centre line minus the planned one, in image px (positive = lower on the page).
        public var offset: Double
    }

    /// Width and placement check of the executor: horizontal strokes of the given widths at known image rows, each
    /// captured, measured across its middle and undone, so the document ends unchanged.
    public func strokeCheck(widths: [Double]) async throws -> [StrokeCheck] {
        try await calibrateAt100()
        try await ops.selectBrushTool()
        try? await ops.setSmoothingOff()
        try await zoomToScale()
        report.calibrationErrorPx = try await calibrationDot()
        widthCurve = try await calibrateBrushWidth()
        try await ops.setColor(SRGB8(0x20, 0x20, 0x20))
        let cx = ((viewport.center.x - origin.x) / pointsPerPixel).rounded()
        var row = max(6, ((viewport.y + 40 - origin.y) / pointsPerPixel).rounded())
        var out: [StrokeCheck] = []
        for w in widths {
            row += (w / 2 + 8).rounded(.up)
            let y = row + 0.5
            let a = Point(x: cx - 40, y: y), b = Point(x: cx + 40, y: y)
            let size = brushSize(for: w)
            try await ops.setBrushSize(size)
            let pa = screen(a), pb = screen(b)
            let pad = max(12, w * pointsPerPixel * 1.5)
            let region = ScreenRect(x: pa.x - pad, y: pa.y - pad, width: pb.x - pa.x + 2 * pad, height: 2 * pad)
            try await hover(pa)
            let before = try await crop(region)
            let n = max(2, Int((pb.x - pa.x) / 6))
            _ = try await desktop.perform(.drag((0...n).map { ScreenPoint(x: pa.x + (pb.x - pa.x) * Double($0) / Double(n), y: pa.y) }),
                                          on: app, preference: .foreground)
            let after = try await shownChange(region, from: before.0)
            try await ops.undo()
            needsHover = true
            if let dir = ProcessInfo.processInfo.environment["RCU_DEBUG_STROKES"] {
                try? before.0.write(to: URL(fileURLWithPath: dir + "/stroke-\(w)-before.png"))
                try? after.0.write(to: URL(fileURLWithPath: dir + "/stroke-\(w)-after.png"))
            }
            guard let (thickness, centre) = Self.profile(before: before.0, after: after.0, ink: ops.color) else {
                throw CanvasError.calibration(String(format: "the %.1f px test stroke did not show up", w))
            }
            let scale = before.1
            let measuredY = region.y + centre / scale
            let plannedY = origin.y + pointsPerPixel * y
            out.append(StrokeCheck(width: w, size: size, measuredWidth: thickness / scale / pointsPerPixel,
                                   offset: (measuredY - plannedY) / pointsPerPixel))
            row += (w / 2).rounded(.up)
        }
        return out
    }

    /// Thickness (capture px) and centre row (capture px from the top) of a horizontal stroke, from the change profile
    /// of its middle columns.
    static func profile(before: RGBAImage, after: RGBAImage, ink: SRGB8? = nil) -> (Double, Double)? {
        guard before.width == after.width, before.height == after.height, before.width > 4 else { return nil }
        let full = contrast(ink, against: before)
        var thick: [Double] = [], centres: [Double] = []
        for x in [before.width * 2 / 5, before.width / 2, before.width * 3 / 5] {
            let diffs = (0..<before.height).map { y -> Double in
                let i = (y * before.width + x) * 4
                return (0..<3).map { abs(Double(after.pixels[i + $0]) - Double(before.pixels[i + $0])) }.max() ?? 0
            }
            guard let peak = diffs.max(), peak > 30 else { continue }
            let weights = diffs.map { min(1, $0 / (full ?? peak)) }
            let total = weights.reduce(0, +)
            thick.append(total)
            centres.append(weights.enumerated().map { (Double($0.offset) + 0.5) * $0.element }.reduce(0, +) / total)
        }
        guard !thick.isEmpty else { return nil }
        return (thick.sorted()[thick.count / 2], centres.sorted()[centres.count / 2])
    }

    /// Mean colour of the pixels that changed most between two captures.
    static func meanChange(before: RGBAImage, after: RGBAImage) -> (r: Double, g: Double, b: Double)? {
        guard before.width == after.width, before.height == after.height else { return nil }
        var sum = (0.0, 0.0, 0.0), n = 0.0
        for i in Swift.stride(from: 0, to: after.pixels.count, by: 4) {
            let d = (0..<3).map { abs(Int(after.pixels[i + $0]) - Int(before.pixels[i + $0])) }.max() ?? 0
            guard d > 80 else { continue }
            sum.0 += Double(after.pixels[i]); sum.1 += Double(after.pixels[i + 1]); sum.2 += Double(after.pixels[i + 2]); n += 1
        }
        guard n >= 4 else { return nil }
        return (sum.0 / n, sum.1 / n, sum.2 / n)
    }

    static func strokeThickness(before: RGBAImage, after: RGBAImage, ink: SRGB8? = nil) -> Double? {
        profile(before: before, after: after, ink: ink)?.0
    }

    /// Full-opacity contrast of the ink against the background, the unit of the change profile: a thin stroke never
    /// reaches full opacity, and dividing by its own peak would overstate its width.
    static func contrast(_ ink: SRGB8?, against before: RGBAImage) -> Double? {
        guard let ink else { return nil }
        let i = (before.height / 2 * before.width + before.width / 2) * 4
        let bg = (0..<3).map { Double(before.pixels[i + $0]) }
        let c = [Double(ink.r), Double(ink.g), Double(ink.b)]
        let d = zip(c, bg).map { abs($0 - $1) }.max() ?? 0
        return d > 60 ? d : nil
    }

    static func ms(since t: DispatchTime) -> Double { Double(DispatchTime.now().uptimeNanoseconds - t.uptimeNanoseconds) / 1e6 }

    /// The window once its view stopped changing (after a zoom, pan or menu command): captures until two in a row agree,
    /// at most `timeoutMs`.
    func settledCapture(timeoutMs: Double = 1500) async throws -> CapturedImage {
        let start = DispatchTime.now()
        var last = try await desktop.capture(.window(app, windowId: nil))
        while Self.ms(since: start) < timeoutMs {
            let next = try await desktop.capture(.window(app, windowId: nil))
            if Self.sameView(last, next) { return next }
            last = next
        }
        return last
    }

    /// Two captures show the same view: equal size and a 64×64 luma grid within rounding.
    static func sameView(_ a: CapturedImage, _ b: CapturedImage) -> Bool {
        guard a.width == b.width, a.height == b.height, a.width >= 64, a.height >= 64 else { return a.pixels == b.pixels }
        for gy in 0..<64 {
            for gx in 0..<64 {
                let i = ((gy * a.height / 64) * a.width + gx * a.width / 64) * 4
                let la = 299 * Int(a.pixels[i]) + 587 * Int(a.pixels[i + 1]) + 114 * Int(a.pixels[i + 2])
                let lb = 299 * Int(b.pixels[i]) + 587 * Int(b.pixels[i + 1]) + 114 * Int(b.pixels[i + 2])
                if abs(la - lb) > 2000 { return false }
            }
        }
        return true
    }

    /// The region once the stroke just drawn shows in it and holds still (at most `timeoutMs`).
    func shownChange(_ region: ScreenRect, from before: RGBAImage, timeoutMs: Double = 1000) async throws -> (RGBAImage, Double) {
        let start = DispatchTime.now()
        var last = try await crop(region)
        while Self.ms(since: start) < timeoutMs {
            let next = try await crop(region)
            if next.0.pixels != before.pixels, next.0.pixels == last.0.pixels { return next }
            last = next
        }
        return last
    }

    func crop(_ r: ScreenRect) async throws -> (RGBAImage, Double) {
        let cap = try await desktop.capture(.window(app, windowId: nil))
        let s = cap.scale
        let x0 = max(0, Int(((r.x - cap.origin.x) * s).rounded(.down))), y0 = max(0, Int(((r.y - cap.origin.y) * s).rounded(.down)))
        let x1 = min(cap.width, Int(((r.x + r.width - cap.origin.x) * s).rounded(.up))), y1 = min(cap.height, Int(((r.y + r.height - cap.origin.y) * s).rounded(.up)))
        var px = [UInt8](repeating: 0, count: max(0, x1 - x0) * max(0, y1 - y0) * 4)
        for y in y0..<y1 {
            let src = (y * cap.width + x0) * 4, dst = (y - y0) * (x1 - x0) * 4
            px.replaceSubrange(dst..<(dst + (x1 - x0) * 4), with: cap.pixels[src..<(src + (x1 - x0) * 4)])
        }
        return (RGBAImage(width: x1 - x0, height: y1 - y0, pixels: px), s)
    }

    // MARK: Layers and painting

    /// The fresh document's own layer becomes the bottom plan layer; the others are added above it in order.
    func createLayers() async throws {
        let existing = try await ops.layerNames()
        let names = plan.layers.map(\.name)
        guard let first = existing.first(where: { !Self.backgroundNames.contains($0.lowercased()) }) else {
            throw CanvasError.capability("the document has no paint layer to start from")
        }
        try await ops.renameLayer(first, to: names[0])
        for name in names.dropFirst() { try await ops.addLayer(named: name) }
        // A stray selection would clip every stroke and its floating toolbar would cover the canvas.
        try await ops.deselect()
        let now = try await ops.allLayerNames()
        let missing = names.filter { !now.contains($0) }
        guard missing.isEmpty else { throw CanvasError.capability("layers missing after setup: \(missing.joined(separator: ", "))") }
    }

    static let backgroundNames: Set<String> = ["background", "hintergrund", "arrière-plan", "fondo", "sfondo"]

    func select(layer index: Int) async throws {
        let before = report.layerSelections
        try await ops.selectLayer(plan.layers[index].name)
        if ops.layer == plan.layers[index].name { report.layerSelections = before + 1 }
        needsHover = true
    }

    func hover(_ p: ScreenPoint) async throws {
        _ = try await desktop.perform(.hover(p, dwellMs: 300), on: app, preference: .foreground)
        needsHover = false
    }

    func paint(_ piece: TiledPlan.Piece, tile: TiledPlan.Tile, inner: ScreenRect) async throws {
        for attempt in 1...4 {
            do {
                // Every attempt establishes the whole stroke state; after an interruption no cached state is trusted.
                try await establish(for: piece)
                var points = piece.points.map(screen)
                if points.count == 1 { points.append(points[0]) }
                if needsHover { try await hover(points[0]) }
                try await timed("strokes") { _ = try await desktop.perform(.drag(points), on: app, preference: .foreground) }
                return
            } catch DesktopError.userBusy(let reason) {
                report.interruptions += 1
                progress("paused while you use the Mac (\(reason)); resuming afterwards", nil)
                guard attempt < 4 else { throw DesktopError.userBusy(reason) }
                // The stroke may have landed in part. It is painted again whole with the same verified layer, colour and
                // size and an opaque brush (the probe dot checks the ink), which gives the same pixels: nothing doubles.
                try await recover(tile: tile, inner: inner)
            }
        }
    }

    /// Layer, colour and size for a piece, each set (and verified) unless already verified in place.
    func establish(for piece: TiledPlan.Piece) async throws {
        if !ops.isSelected(plan.layers[piece.layer].name) {
            try await timed("layers") { try await select(layer: piece.layer) }
        }
        let color = plan.palette[piece.color].color
        if ops.color != color {
            try await timed("color") { try await ops.setColor(color) }
            report.colorChanges += 1
            needsHover = true
        }
        let size = brushSize(for: piece.width)
        if ops.size != size {
            try await timed("size") { try await ops.setBrushSize(size) }
            report.sizeChanges += 1
            needsHover = true
        }
    }

    /// After an interruption the person may have moved the view, changed tools, the layer, colour or size: everything is
    /// invalidated and the view re-established before the piece is painted again (input waits for them to pause).
    func recover(tile: TiledPlan.Tile, inner: ScreenRect) async throws {
        ops.invalidate()
        needsHover = true
        try await calibrateAt100()
        try await ops.selectBrushTool()
        try await zoomToScale()
        try await show(tile, inner: inner)
    }

    // MARK: Closed-loop correction

    private var expected: RGBAImage?

    /// Captures the tile, compares it with the plan's simulation in image space, and repaints the strokes that own
    /// error blobs. Blobs must have an interior: thin edge slivers (antialiasing differences) cannot be fixed by
    /// repainting and are ignored.
    func correct(tile index: Int, tiled: TiledPlan, inner: ScreenRect, passes: Int) async throws {
        if expected == nil { expected = Simulator.render(plan: plan, background: .white) }
        guard let expected else { return }
        let tile = tiled.tiles[index]
        for pass in 1...passes {
            let cap = try await desktop.capture(.window(app, windowId: nil))
            // The part of the tile core that is visible, in whole image pixels.
            let x0 = max(0, Int(max(tile.core.x, (viewport.x - origin.x) / pointsPerPixel).rounded(.up)))
            let y0 = max(0, Int(max(tile.core.y, (viewport.y - origin.y) / pointsPerPixel).rounded(.up)))
            let x1 = min(plan.width, Int(min(tile.core.x + tile.core.width, (viewport.x + viewport.width - origin.x) / pointsPerPixel).rounded(.down)))
            let y1 = min(plan.height, Int(min(tile.core.y + tile.core.height, (viewport.y + viewport.height - origin.y) / pointsPerPixel).rounded(.down)))
            guard x1 - x0 > 4, y1 - y0 > 4 else { return }
            let w = x1 - x0, h = y1 - y0
            var actual = [UInt8](repeating: 255, count: w * h * 4), wanted = [UInt8](repeating: 255, count: w * h * 4)
            for y in 0..<h {
                for x in 0..<w {
                    let sx = Int(((origin.x + pointsPerPixel * (Double(x0 + x) + 0.5) - cap.origin.x) * cap.scale).rounded(.down))
                    let sy = Int(((origin.y + pointsPerPixel * (Double(y0 + y) + 0.5) - cap.origin.y) * cap.scale).rounded(.down))
                    let d = (y * w + x) * 4
                    if sx >= 0, sy >= 0, sx < cap.width, sy < cap.height {
                        let c = (sy * cap.width + sx) * 4
                        actual[d] = cap.pixels[c]; actual[d + 1] = cap.pixels[c + 1]; actual[d + 2] = cap.pixels[c + 2]
                    }
                    let e = ((y0 + y) * plan.width + (x0 + x)) * 4
                    wanted[d] = expected.pixels[e]; wanted[d + 1] = expected.pixels[e + 1]; wanted[d + 2] = expected.pixels[e + 2]
                }
            }
            let blobs = ResidualAnalysis.errorBlobs(expected: RGBAImage(width: w, height: h, pixels: wanted),
                                                    actual: RGBAImage(width: w, height: h, pixels: actual), deltaEThreshold: 10, minArea: 12)
                // Missing or wrong paint, not edge rendering: a solid interior and a strong error. Repainting a stroke
                // that did land only darkens its antialiased edges.
                .filter { Self.interior(of: $0.mask) >= 10 && $0.meanDeltaE >= 15 }
                .map { b -> ErrorBlob in
                    var g = b
                    g.bounds = PixelRect(minX: b.bounds.minX + x0, minY: b.bounds.minY + y0, maxX: b.bounds.maxX + x0, maxY: b.bounds.maxY + y0)
                    g.centroid = Point(x: b.centroid.x + Double(x0), y: b.centroid.y + Double(y0))
                    return g
                }
            guard !blobs.isEmpty else { return }
            let refs = Set(ResidualAnalysis.strokesToRepaint(blobs: blobs, plan: plan).filter { $0.pixels >= 8 }.map { "\($0.layer):\($0.stroke)" })
            let pieces = tiled.pieces.filter { $0.tile == index && refs.contains("\($0.layer):\($0.stroke)") }
            progress("correction pass \(pass): \(blobs.count) error blob(s), repainting \(pieces.count) piece(s)", nil)
            guard !pieces.isEmpty else { return }
            for layerIndex in Set(pieces.map(\.layer)).sorted() {
                try await select(layer: layerIndex)
                for piece in pieces where piece.layer == layerIndex {
                    try await paint(piece, tile: tile, inner: inner)
                    report.corrected += 1
                }
            }
        }
    }

    /// Mask pixels whose four neighbours are all in the mask.
    static func interior(of m: BitMask) -> Int {
        var n = 0
        guard m.width > 2, m.height > 2 else { return 0 }
        for y in 1..<(m.height - 1) {
            for x in 1..<(m.width - 1) where m.values[y * m.width + x] && m.values[y * m.width + x - 1] && m.values[y * m.width + x + 1]
                && m.values[(y - 1) * m.width + x] && m.values[(y + 1) * m.width + x] { n += 1 }
        }
        return n
    }

    // MARK: Checkpoints

    /// FNV-1a over canonical JSON: stable across processes, and changed by any colour, coordinate, width or order.
    static func digest<T: Encodable>(_ value: T) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        var h: UInt64 = 0xcbf29ce484222325
        for b in (try? enc.encode(value)) ?? Data() { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    static func digest(of plan: PaintPlan) -> String { digest(plan) }

    /// The execution sequence: which pieces (with their geometry) are painted in which step, in order.
    static func digest(of steps: [TiledPlan.Step], pieces: [TiledPlan.Piece]) -> String {
        struct Sequence: Encodable { var steps: [TiledPlan.Step]; var pieces: [TiledPlan.Piece] }
        return digest(Sequence(steps: steps, pieces: pieces))
    }

    /// Version 1's partial hash (dimensions, counts, layer names), kept for reading old checkpoints.
    func legacyHash() -> Int { planHash() }

    /// Stable across processes (Swift's Hasher is seeded per process), so a checkpoint matches its plan after a restart.
    func planHash() -> Int {
        let key = "\(plan.width)x\(plan.height)|\(plan.stats.strokes)|\(plan.stats.points)|\(plan.layers.map(\.name).joined(separator: ","))"
        var h: UInt64 = 0xcbf29ce484222325
        for b in key.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return Int(truncatingIfNeeded: h)
    }

    func loadCheckpoint(_ path: String) -> PaintCheckpoint? {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONDecoder().decode(PaintCheckpoint.self, from: d)
    }

    func save(_ c: PaintCheckpoint, _ path: String?) {
        guard let path, let d = try? JSONEncoder().encode(c) else { return }
        try? d.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}
