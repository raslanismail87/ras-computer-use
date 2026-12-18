import Foundation
import RCUCore

/// Shared window-picture and post-action visual-diff helpers used by both the portable `rcu` backend and `RCU.app`.
/// Keeps `RCUServer` free of AppKit/CoreGraphics imports by accepting platform diff capture as a closure.
public enum SharedPictureCapture {
    /// The longest a result waits for its picture.
    public static let defaultTimeoutMs = 4_000

    public struct Outcome: Sendable {
        public var image: Data?
        public var visualDiff: VisualDiffSummary?

        public init(image: Data? = nil, visualDiff: VisualDiffSummary? = nil) {
            self.image = image
            self.visualDiff = visualDiff
        }
    }

    public typealias VisualDiffCapture = @Sendable (
        _ app: AppRef,
        _ windowId: UInt32?,
        _ canvasFrame: CanvasFrame?,
        _ mode: ImageMode,
        _ roi: ScreenRect?,
        _ quality: Double
    ) async throws -> (summary: VisualDiffSummary, jpeg: Data?)

    public static func clampNormalizedRect(_ r: ScreenRect) -> ScreenRect {
        let x = max(0.0, min(1.0, r.x))
        let y = max(0.0, min(1.0, r.y))
        let maxW = max(0.0, 1.0 - x)
        let maxH = max(0.0, 1.0 - y)
        let w = max(min(r.width, maxW), min(0.002, maxW))
        let h = max(min(r.height, maxH), min(0.002, maxH))
        return ScreenRect(x: x, y: y, width: w, height: h)
    }

    /// Extracts a `permission missing:` detail from a failed/needs-help `GoalResult`, if present.
    public static func permissionMissingDetail(in result: GoalResult) -> String? {
        guard result.status == .failed || result.status == .needsHelp else { return nil }
        if let range = result.summary.range(of: "permission missing:") {
            return String(result.summary[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        for step in result.steps {
            if let range = step.outcome.range(of: "permission missing:") {
                return String(step.outcome[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    /// The window the app currently has focused (sheet, alert, or panel in front), returning ID and screen frame.
    public static func focusedWindow(desktop: any DesktopIO, app: AppRef) async -> (id: UInt32?, frame: ScreenRect?) {
        let head = try? await desktop.snapshot(app, options: SnapshotOptions(allWindows: false, maxElements: 0, maxDepth: 0))
        let win = head?.windows.first(where: \.isFocused) ?? head?.windows.first
        return (win?.windowId, win?.frame)
    }

    /// The window the app currently has focused (sheet, alert, or panel in front).
    public static func focusedWindowId(desktop: any DesktopIO, app: AppRef) async -> UInt32? {
        await focusedWindow(desktop: desktop, app: app).id
    }

    /// Encodes a captured image as a JPEG capped to about 1.2 megapixels unless `maxSide` is provided.
    public static func encodeWindowJPEG(desktop: any DesktopIO, cap: CapturedImage, maxSide: Int? = nil) throws -> Data {
        let scale = min(1, (1_200_000 / Double(max(1, cap.width * cap.height))).squareRoot())
        let side = maxSide ?? Int(Double(max(cap.width, cap.height)) * scale)
        return try desktop.encodeJPEG(cap, maxSide: side, quality: 0.8)
    }

    /// Captures and encodes a JPEG of the app's focused window (or `windowId` when specified).
    public static func windowJPEG(desktop: any DesktopIO, app: AppRef, windowId: UInt32? = nil, maxSide: Int? = nil) async throws -> Data {
        let id: UInt32?
        if let windowId { id = windowId } else { id = await focusedWindowId(desktop: desktop, app: app) }
        let cap = try await desktop.capture(.window(app, windowId: id))
        return try encodeWindowJPEG(desktop: desktop, cap: cap, maxSide: maxSide)
    }

    /// Computes a padded window-normalized `0..1` fovea crop around screen-point `actionBounds` inside `windowFrame`.
    public static func foveaNormalizedRect(actionBounds: ScreenRect, in windowFrame: ScreenRect,
                                           minPadPt: Double = 48.0, minSidePt: Double = 120.0) -> ScreenRect? {
        guard windowFrame.width > 1, windowFrame.height > 1 else { return nil }
        guard let clipped = actionBounds.intersection(windowFrame) ?? (windowFrame.contains(actionBounds.center) ? actionBounds : nil) else {
            return nil
        }
        let pad = max(minPadPt, 0.25 * max(clipped.width, clipped.height))
        var w = max(minSidePt, clipped.width + pad * 2)
        var h = max(minSidePt, clipped.height + pad * 2)
        let cx = clipped.center.x, cy = clipped.center.y
        w = min(w, windowFrame.width)
        h = min(h, windowFrame.height)
        let x0 = max(windowFrame.minX, min(windowFrame.maxX - w, cx - w * 0.5))
        let y0 = max(windowFrame.minY, min(windowFrame.maxY - h, cy - h * 0.5))
        return clampNormalizedRect(ScreenRect(
            x: (x0 - windowFrame.minX) / windowFrame.width,
            y: (y0 - windowFrame.minY) / windowFrame.height,
            width: w / windowFrame.width,
            height: h / windowFrame.height
        ))
    }

    public static func criticROI(result: GoalResult, picture: Outcome, windowFrame: ScreenRect?) -> ScreenRect? {
        if picture.visualDiff?.label == "fovea", let roi = picture.visualDiff?.windowBox { return roi }
        guard let bounds = result.lastStrokeBounds ?? result.strokeBounds ?? result.pointerBounds,
              let windowFrame else { return nil }
        return foveaNormalizedRect(actionBounds: bounds, in: windowFrame)
    }

    /// Captures a bounded post-action screenshot or visual diff respecting `engine.safety` and `allowanceMs`.
    public static func captureAfterPicture(
        desktop: any DesktopIO,
        appName: String?,
        mode: ImageMode,
        roi: ToolCatalog.RegionSpec?,
        baselineWindowId: UInt32?,
        allowanceMs: Int,
        engine: TaskEngine,
        actionBounds: ScreenRect? = nil,
        captureVisualDiff: @escaping VisualDiffCapture
    ) async -> Outcome {
        let safety = engine.safety
        let outcome: Outcome? = await bounded(ms: allowanceMs) {
            guard let target = try? await desktop.resolveApp(appName),
                  AppAccess.refusal(target, safety: safety) == nil else {
                return Outcome()
            }
            let activeCanvas = engine.lastCanvas(target)
            switch mode {
            case .none:
                return Outcome()
            case .full:
                let jpeg = try? await windowJPEG(desktop: desktop, app: target)
                return Outcome(image: jpeg, visualDiff: nil)
            case .diff, .canvas, .roi, .fovea:
                let focused = await focusedWindow(desktop: desktop, app: target)
                let afterWindowId = focused.id ?? baselineWindowId
                // Never crop a newly focused dialog/popup window using the parent window's cached canvas rectangle.
                let matchingCanvas: CanvasFrame? = activeCanvas.flatMap { cf in
                    guard let afterWindowId else { return cf }
                    return cf.windowId == afterWindowId ? cf : nil
                }
                var windowROI: ScreenRect? = roi.flatMap { spec in
                    if spec.inCanvas {
                        guard let canvas = matchingCanvas else { return nil }
                        return clampNormalizedRect(canvas.windowNormalized(fromCanvasRect: spec.rect))
                    }
                    return spec.rect
                }
                if mode == .fovea, windowROI == nil {
                    let refFrame = focused.frame ?? matchingCanvas?.windowFrame
                    if let bounds = actionBounds, let wf = refFrame,
                       let auto = foveaNormalizedRect(actionBounds: bounds, in: wf) {
                        windowROI = auto
                    } else if let cf = matchingCanvas {
                        windowROI = cf.normalizedRect
                    }
                }
                if let diffOut = try? await captureVisualDiff(target, afterWindowId, matchingCanvas, mode, windowROI, 0.8) {
                    let summary: VisualDiffSummary? = (mode == .diff || mode == .fovea) ? diffOut.summary : nil
                    let jpeg: Data? = (summary?.omittedImage == true) ? nil : diffOut.jpeg
                    return Outcome(image: jpeg, visualDiff: summary)
                }
                return Outcome()
            }
        }
        return outcome ?? Outcome()
    }
}

/// Shared `look` tool execution used by both the portable `rcu` backend and `RCU.app` XPC kernel.
public enum SharedLookExecutor {
    public typealias RegionZoomCapture = @Sendable (
        _ app: AppRef,
        _ windowId: UInt32?,
        _ normalizedRect: ScreenRect,
        _ zoom: Int,
        _ maxSide: Int?
    ) async throws -> (image: CapturedImage, windowFrame: ScreenRect, normalizedRect: ScreenRect)

    /// Returns the model's answer, or `nil` when no model/key is configured (triggers zero-key observation fallback).
    public typealias QueryAnswerer = @Sendable (
        _ query: String,
        _ buildObservation: @Sendable () async throws -> String
    ) async throws -> String?

    public struct Options: Sendable {
        public var allowCompare: Bool
        public var keyFiles: @Sendable () -> [String]
        public var disclosure: DisclosurePolicy
        public var answerQuery: QueryAnswerer?
        public var captureRegionZoom: RegionZoomCapture
        public var permissionMissing: @Sendable (_ detail: String, _ appQuery: String?) async -> ToolResult
        public var budgetRange: ClosedRange<Int>?

        public init(
            allowCompare: Bool,
            keyFiles: @escaping @Sendable () -> [String],
            disclosure: DisclosurePolicy,
            answerQuery: QueryAnswerer? = nil,
            captureRegionZoom: @escaping RegionZoomCapture,
            permissionMissing: @escaping @Sendable (_ detail: String, _ appQuery: String?) async -> ToolResult,
            budgetRange: ClosedRange<Int>? = nil
        ) {
            self.allowCompare = allowCompare
            self.keyFiles = keyFiles
            self.disclosure = disclosure
            self.answerQuery = answerQuery
            self.captureRegionZoom = captureRegionZoom
            self.permissionMissing = permissionMissing
            self.budgetRange = budgetRange
        }

        fileprivate func resolveBudget(_ requested: Int?, default fallback: Int) -> Int {
            let value = requested ?? fallback
            guard let range = budgetRange else { return value }
            return max(range.lowerBound, min(range.upperBound, value))
        }
    }

    private static let canvasChromeRoles: Set<String> = [
        "AXToolbar", "AXTabGroup", "AXTable", "AXOutline",
    ]
    private static let canvasPeripheralContainerRoles: Set<String> = [
        "AXScrollArea", "AXGroup",
    ]

    private static func probeSamplingRect(_ spec: GoalArguments.ProbeSpec, canvas: CanvasFrame?) -> ScreenRect? {
        let baseRect: ScreenRect
        if spec.isPoint {
            let half = 0.002
            let x0 = max(0.0, min(1.0 - 2 * half, spec.rect.x - half))
            let y0 = max(0.0, min(1.0 - 2 * half, spec.rect.y - half))
            baseRect = ScreenRect(x: x0, y: y0, width: 2 * half, height: 2 * half)
        } else {
            baseRect = spec.rect
        }
        switch spec.space {
        case .window:
            return SharedPictureCapture.clampNormalizedRect(baseRect)
        case .canvas:
            guard let canvas else { return nil }
            return SharedPictureCapture.clampNormalizedRect(canvas.windowNormalized(fromCanvasRect: baseRect))
        }
    }

    /// Collects live AX frames on `focusedWindow` that `detectCanvasFrame` should subtract from the
    /// candidate canvas viewport: interactive controls plus non-interactive docked toolbars, sidebars,
    /// timelines, and edge-hugging peripheral containers that do not cover the window center.
    public static func canvasExclusionFrames(in snap: Snapshot, focusedWindow: WindowInfo?) -> [ScreenRect] {
        let focusedRef = focusedWindow?.ref
        let windowFrame: ScreenRect? = {
            guard let wf = focusedWindow?.frame, wf.width > 0, wf.height > 0 else { return nil }
            return wf
        }()
        let center = windowFrame?.center
        let edgeMarginX = windowFrame.map { min(0.12 * $0.width, max(24.0, 0.06 * $0.width)) } ?? 0
        let edgeMarginY = windowFrame.map { min(0.18 * $0.height, max(36.0, 0.08 * $0.height)) } ?? 0
        let maxTileW = windowFrame.map { $0.width * 0.28 } ?? 0
        let maxTileH = windowFrame.map { $0.height * 0.16 } ?? 0

        var seen: Set<ScreenRect> = []
        var out: [ScreenRect] = []
        out.reserveCapacity(snap.elements.count)

        func appendUnique(_ r: ScreenRect) {
            if seen.insert(r).inserted { out.append(r) }
        }

        func appendTiled(_ r: ScreenRect) {
            guard maxTileW > 0, maxTileH > 0, (r.width > maxTileW || r.height > maxTileH) else {
                appendUnique(r)
                return
            }
            let cols = max(1, Int(ceil(r.width / maxTileW)))
            let rows = max(1, Int(ceil(r.height / maxTileH)))
            let tileW = r.width / Double(cols)
            let tileH = r.height / Double(rows)
            for row in 0..<rows {
                for col in 0..<cols {
                    appendUnique(ScreenRect(
                        x: r.x + Double(col) * tileW,
                        y: r.y + Double(row) * tileH,
                        width: tileW,
                        height: tileH
                    ))
                }
            }
        }

        for el in snap.elements {
            guard let f = el.frame, f.width > 0, f.height > 0 else { continue }
            if let focusedRef, let wRef = el.windowRef, wRef != focusedRef { continue }

            if let wf = windowFrame, let center,
               let clipped = f.intersection(wf), !clipped.isEmpty,
               !clipped.contains(center) {
                if canvasChromeRoles.contains(el.role) {
                    appendTiled(clipped)
                    continue
                }
                if canvasPeripheralContainerRoles.contains(el.role) {
                    let hugsLeft = (clipped.minX - wf.minX) <= edgeMarginX && clipped.width <= 0.42 * wf.width
                    let hugsRight = (wf.maxX - clipped.maxX) <= edgeMarginX && clipped.width <= 0.42 * wf.width
                    let hugsTop = (clipped.minY - wf.minY) <= edgeMarginY && clipped.height <= 0.36 * wf.height
                    let hugsBottom = (wf.maxY - clipped.maxY) <= edgeMarginY && clipped.height <= 0.36 * wf.height
                    if hugsLeft || hugsRight || hugsTop || hugsBottom {
                        appendTiled(clipped)
                        continue
                    }
                }
            }

            if el.isInteractive {
                appendUnique(f)
            }
        }
        return out
    }

    public static func run(
        desktop: any DesktopIO,
        engine: TaskEngine,
        arguments a: [String: JSONValue],
        options execOpts: Options
    ) async throws -> ToolResult {
        let lookOpts: GoalArguments.LookOptions
        do {
            lookOpts = try GoalArguments.lookOptions(a)
        } catch {
            return .text("error: invalid arguments: \(error)", isError: true)
        }
        if lookOpts.compare != nil, !execOpts.allowCompare {
            return .text("error: `look(compare:)` is not supported in RCU_KERNEL=app mode (host-scoped file exclusion applies); use RCU_KERNEL=portable", isError: true)
        }
        let need: ObservationRenderer.Projection?
        if let rawNeed = a["need"]?.string {
            guard let parsed = ObservationRenderer.parseNeed(rawNeed) else {
                return .text("error: invalid `need` \"\(rawNeed)\" (use controls, text, windows, menu, all)", isError: true)
            }
            need = parsed
        } else {
            need = nil
        }
        let target = try await desktop.resolveApp(a["app"]?.string)
        if let refusal = AppAccess.refusal(target, safety: engine.safety) { return refusal }
        let everyWindow = a["focused_only"]?.bool != true
        let walkAll = a["all_windows"]?.bool == true
        let skipTree = need != nil
            && !(need!.contains(.controls) || need!.contains(.text))
            && a["overlay"] == nil && a["image"] != .bool(true) && a["under"] == nil
            && a["find"] == nil && a["query"] == nil
        let snapOpts = skipTree
            ? SnapshotOptions(allWindows: everyWindow, maxElements: 0, maxDepth: 0, walkAllWindows: false)
            : SnapshotOptions(allWindows: everyWindow, walkAllWindows: walkAll)
        var snap = try await desktop.snapshot(target, options: snapOpts)
        // An app busy with what it was just asked (a dialog opening) may not answer at once: ask once more.
        if snap.unanswered, snap.windows.isEmpty, let again = try? await desktop.snapshot(target, options: snapOpts) { snap = again }
        // Match how a run reads the app so what is recorded compares with what a run reports.
        snap = engine.shownForm(snap)

        let overlay = a["overlay"]?.string.flatMap(VisualOverlay.init(rawValue:))
        let under = a["under"]?.string
        let focusedWindow = snap.windows.first(where: \.isFocused) ?? snap.windows.first
        let focused = focusedWindow?.windowId
        let drawn = ObservationRenderer.drawnWindows(snap)
        let wantMarks = overlay == .marks || overlay == .gridAndMarks

        let explicitCanvasDemand = overlay == .canvas || overlay == .canvasAndGrid || lookOpts.canvasRect != nil || lookOpts.resetCanvasRect || lookOpts.topology != nil
        let needsCanvasCoords = (lookOpts.region?.inCanvas == true)
            || lookOpts.probes.contains(where: { $0.space == .canvas })
            || (lookOpts.topology?.previewFill?.space == .canvas)

        let existingCanvas: CanvasFrame? = engine.lastCanvas(target).flatMap { cached in
            guard let focused, cached.windowId == focused else { return nil }
            return cached
        }

        var activeCanvas: CanvasFrame? = existingCanvas
        var detectedNewCanvas = false
        var preserveExplicitCanvas = false
        if let focusedId = focused,
           lookOpts.canvasRect == nil,
           !lookOpts.resetCanvasRect,
           let existing = existingCanvas,
           existing.kind == .explicit {
            let sizeMatches: Bool = {
                guard let liveFrame = focusedWindow?.frame else { return true }
                return abs(liveFrame.width - existing.windowFrame.width) <= 2.0
                    && abs(liveFrame.height - existing.windowFrame.height) <= 2.0
            }()
            if sizeMatches, await desktop.verifyCanvasBorder(windowId: focusedId, frame: existing) {
                preserveExplicitCanvas = true
            }
        }
        if let focusedId = focused, !preserveExplicitCanvas, explicitCanvasDemand || (needsCanvasCoords && activeCanvas == nil) {
            let axFrames = canvasExclusionFrames(in: snap, focusedWindow: focusedWindow)
            do {
                if let detected = try await desktop.detectCanvasFrame(windowId: focusedId, axFrames: axFrames, explicitRect: lookOpts.canvasRect) {
                    activeCanvas = detected
                    detectedNewCanvas = true
                }
            } catch let DesktopError.permissionMissing(detail) {
                throw DesktopError.permissionMissing(detail)
            } catch {
                // Keep any previously bound canvas frame if detection transiently fails.
            }
        }

        var topologyResult: CanvasTopologyResult?
        var extraNotes: [String] = []
        if let topoReq = lookOpts.topology {
            if let focusedId = focused, let frame = activeCanvas {
                let previewPoint: ScreenPoint? = topoReq.previewFill.map { spec in
                    spec.space == .canvas ? spec.point : frame.canvasNormalized(fromWindowNormalized: spec.point)
                }
                do {
                    if let topo = try await desktop.analyzeCanvasTopology(windowId: focusedId, frame: frame, gapPx: topoReq.gapPx, previewFill: previewPoint) {
                        topologyResult = topo
                        if !topo.regions.isEmpty {
                            activeCanvas?.regions = topo.regions
                            detectedNewCanvas = true
                        }
                    }
                } catch let DesktopError.permissionMissing(detail) {
                    throw DesktopError.permissionMissing(detail)
                } catch {
                    extraNotes.append("(topology unavailable: \(error))")
                }
            } else {
                extraNotes.append("(topology unavailable: no active canvas frame)")
            }
        }

        let windowRegionRect: ScreenRect?
        let canvasRegionRect: ScreenRect?
        if let regionSpec = lookOpts.region {
            if regionSpec.inCanvas {
                guard let canvas = activeCanvas else {
                    return .text("error: no active canvas frame for region \"\(a["region"]?.string ?? "")\"; run look with overlay:\"canvas\" or canvas_rect first", isError: true)
                }
                windowRegionRect = SharedPictureCapture.clampNormalizedRect(canvas.windowNormalized(fromCanvasRect: regionSpec.rect))
                canvasRegionRect = regionSpec.rect
            } else {
                windowRegionRect = regionSpec.rect
                canvasRegionRect = nil
            }
        } else {
            windowRegionRect = nil
            canvasRegionRect = nil
        }

        let visualScene: VisualScene?
        if !drawn.isEmpty || wantMarks {
            visualScene = try? await desktop.visualScene(target, windowId: focused, normalizedRect: windowRegionRect)
        } else {
            visualScene = nil
        }
        let canvasScene: CanvasScene?
        if overlay == .canvas && activeCanvas == nil {
            do {
                canvasScene = try await desktop.canvasScene(target, windowId: focused, normalizedRect: windowRegionRect)
            } catch let DesktopError.permissionMissing(detail) {
                throw DesktopError.permissionMissing(detail)
            } catch {
                canvasScene = nil
            }
        } else {
            canvasScene = nil
        }

        var attachedJPEG: Data?
        var probeLines: [String] = []
        if let comparePath = lookOpts.compare {
            if let focusedId = focused {
                let compareNorm = windowRegionRect ?? activeCanvas?.normalizedRect
                do {
                    let cmp = try await desktop.comparePreview(
                        windowId: focusedId,
                        normalizedRect: compareNorm,
                        referencePath: comparePath,
                        keyFiles: execOpts.keyFiles(), referenceROI: canvasRegionRect,
                        grid: overlay == .canvasAndGrid || lookOpts.region != nil, flipHorizontal: lookOpts.flipHorizontal
                    )
                    probeLines.append(GoalPresentation.compareLine(cmp.comparison))
                    attachedJPEG = cmp.jpeg
                    if attachedJPEG != nil {
                        probeLines.append("REF | LIVE" + (lookOpts.flipHorizontal ? " (both flipped horizontally, coordinates unchanged)" : ""))
                        if let windowRegionRect {
                            probeLines.append(GoalPresentation.zoomRegionHeader(windowRect: windowRegionRect, canvasRect: canvasRegionRect, zoom: nil))
                        }
                    }
                } catch let DesktopError.permissionMissing(detail) {
                    throw DesktopError.permissionMissing(detail)
                } catch {
                    extraNotes.append("(compare unavailable: \(error))")
                }
            } else {
                extraNotes.append("(compare unavailable: no visible window)")
            }
        }
        if !lookOpts.probes.isEmpty {
            for spec in lookOpts.probes {
                let probeWindowId: UInt32? = spec.windowRef.flatMap { snap.window($0)?.windowId } ?? focused
                guard let wid = probeWindowId else {
                    probeLines.append("probe: \(spec.raw) (no window)")
                    continue
                }
                guard let normRect = probeSamplingRect(spec, canvas: activeCanvas) else {
                    probeLines.append("probe: \(spec.raw) (no active canvas frame)")
                    continue
                }
                do {
                    if var sample = try await desktop.sampleColor(windowId: wid, normalizedRect: normRect) {
                        sample.location = spec.raw
                        probeLines.append(sample.summaryLine)
                    } else {
                        probeLines.append("probe: \(spec.raw) (unavailable)")
                    }
                } catch let DesktopError.permissionMissing(detail) {
                    throw DesktopError.permissionMissing(detail)
                } catch {
                    probeLines.append("probe: \(spec.raw) (error: \(error))")
                }
            }
        }

        let canvasToPersist: CanvasFrame? = (detectedNewCanvas || explicitCanvasDemand) ? activeCanvas : nil
        let canvasForRender: CanvasFrame? = (explicitCanvasDemand || detectedNewCanvas || topologyResult != nil) ? activeCanvas : nil
        let atlasHint: String? = engine.atlas?.advertise(for: target.bundleId ?? target.name)

        enum PendingShown {
            case none
            case canvasOnly(CanvasFrame)
            case recorded(refs: Set<String>, marks: [VisualMark])
        }

        var blocks: [ContentBlock] = []
        var usedFindPath = false
        var shownRefs: Set<String> = []
        var pendingShown: PendingShown = .none
        // Never persist `maxElements: 0` as the execution snapshot option (P1-07).
        let shownOptions = SnapshotOptions(allWindows: everyWindow, walkAllWindows: walkAll)
        let capturedSnap = snap
        let capturedTopology = topologyResult
        let language = TaskEngine.language

        if let query = a["query"]?.string, !query.isEmpty {
            if execOpts.disclosure == .structural {
                return .text("error: `look(query:)` is disabled under structural disclosure policy", isError: true)
            }
            let answer: String?
            if let answerQuery = execOpts.answerQuery {
                answer = try await answerQuery(query) {
                    let menu = try await desktop.menuIndex(target)
                    return ObservationRenderer.compact(tokenBudget: 6000).render(
                        capturedSnap, menu: menu, language: language,
                        visual: visualScene, canvas: canvasScene, under: under,
                        canvasFrame: canvasForRender, topology: capturedTopology, atlasHint: atlasHint)
                }
            } else {
                answer = nil
            }
            if let answer {
                blocks.append(.text("app: \(target.name)\nanswer: \(answer)"))
                if let canvasToPersist { pendingShown = .canvasOnly(canvasToPersist) }
            } else {
                // Zero-key fallback: return the rendered observation so the connected host can answer directly.
                let menu = a["menu"]?.bool == true ? (try? await desktop.menuIndex(target)) ?? [] : []
                let budget = execOpts.resolveBudget(a["budget"]?.int, default: 3000)
                let seen = ObservationRenderer.compact(tokenBudget: budget).rendered(
                    snap, menu: menu, language: language, visual: visualScene, canvas: canvasScene, under: under,
                    procedures: engine.procedures(for: target), canvasFrame: canvasForRender, topology: topologyResult, atlasHint: atlasHint, need: need)
                blocks.append(.text(seen.text + "\n(no model key configured for `query`: \"\(query)\" — answer directly from the observation above)"))
                shownRefs = seen.refs
                pendingShown = .recorded(refs: seen.refs, marks: seen.visualMarks)
            }
        } else if let needle = a["find"]?.string, !needle.trimmingCharacters(in: .whitespaces).isEmpty {
            usedFindPath = true
            let menu = (try? await desktop.menuIndex(target)) ?? []
            let found = ObservationRenderer.compact().rendered(snap, finding: needle, menu: menu, language: language)
            blocks.append(.text(found.text))
            shownRefs = found.refs
            pendingShown = .recorded(refs: found.refs, marks: [])
        } else {
            let wantMenu = (a["menu"]?.bool == true || (need != nil && need != .all && need!.contains(.menu)))
                && (need?.contains(.menu) ?? true)
            let menu = wantMenu ? try await desktop.menuIndex(target) : []
            let budget = execOpts.resolveBudget(a["budget"]?.int, default: 1500)
            let seen = ObservationRenderer.compact(tokenBudget: budget).rendered(
                snap, menu: menu, language: language, visual: visualScene, canvas: canvasScene, under: under,
                procedures: engine.procedures(for: target), canvasFrame: canvasForRender, topology: topologyResult, atlasHint: atlasHint, need: need)
            blocks.append(.text(seen.text))
            shownRefs = seen.refs
            pendingShown = .recorded(refs: seen.refs, marks: seen.visualMarks)
        }

        var supplementary: [String] = []
        if usedFindPath, let topologyResult {
            supplementary.append(contentsOf: GoalPresentation.topologyLines(topologyResult))
        }
        supplementary.append(contentsOf: probeLines)
        supplementary.append(contentsOf: extraNotes)

        // `overlay: "canvas"`, `probe`, `canvas_rect`, and `topology` stay text-only unless the caller asks for
        // `image: true`, `region`, `zoom`, or a drawn overlay (`grid`, `marks`, `canvas+grid`).
        let wantImage = a["image"]?.bool ?? (windowRegionRect != nil || lookOpts.zoom != nil || lookOpts.flipHorizontal || (overlay.map { $0 != .none && $0 != .canvas } ?? false))
        if wantImage && attachedJPEG == nil {
            let effectiveOverlay: VisualOverlay = overlay ?? (!drawn.isEmpty ? .grid : .none)
            do {
                var cap: CapturedImage
                let appliedRegion: ScreenRect?
                if let zoom = lookOpts.zoom {
                    let cropRect = windowRegionRect ?? activeCanvas?.normalizedRect ?? ScreenRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
                    let zoomed = try await execOpts.captureRegionZoom(target, focused, cropRect, zoom, nil)
                    cap = zoomed.image
                    appliedRegion = zoomed.normalizedRect
                    let unzoomedCanvas = canvasRegionRect ?? activeCanvas.map { $0.canvasNormalized(fromWindowNormalizedRect: zoomed.normalizedRect) }
                    supplementary.append(GoalPresentation.zoomRegionHeader(windowRect: zoomed.normalizedRect, canvasRect: unzoomedCanvas, zoom: zoom))
                } else {
                    let captureTarget: CaptureTarget = if let windowRegionRect {
                        .windowRegion(target, windowId: focused, normalizedRect: windowRegionRect)
                    } else {
                        .window(target, windowId: focused)
                    }
                    cap = try await desktop.capture(captureTarget)
                    appliedRegion = windowRegionRect
                    if let windowRegionRect, canvasRegionRect != nil {
                        supplementary.append(GoalPresentation.zoomRegionHeader(windowRect: windowRegionRect, canvasRect: canvasRegionRect, zoom: nil))
                    }
                }
                if effectiveOverlay != .none {
                    let unlabeledForOverlay: [UIElement]
                    if effectiveOverlay == .marks || effectiveOverlay == .gridAndMarks {
                        let capturedWindowRef = focusedWindow?.ref
                        unlabeledForOverlay = snap.elements.filter { el in
                            guard shownRefs.contains(el.ref),
                                  el.isCompactUnlabeledControl else { return false }
                            if let capturedWindowRef, let wRef = el.windowRef, wRef != capturedWindowRef { return false }
                            return true
                        }
                    } else {
                        unlabeledForOverlay = []
                    }
                    cap = desktop.renderOverlay(cap, overlay: effectiveOverlay, marks: visualScene?.marks ?? [],
                                                normalizedRegion: appliedRegion, canvasFrame: activeCanvas,
                                                unlabeledElements: unlabeledForOverlay)
                }
                if lookOpts.flipHorizontal {
                    cap = cap.flippedHorizontally()
                    supplementary.append("flip: horizontal (display only; coords remain unflipped)")
                }
                attachedJPEG = try SharedPictureCapture.encodeWindowJPEG(desktop: desktop, cap: cap)
            } catch let DesktopError.permissionMissing(detail) {
                if a["image"]?.bool == true { throw DesktopError.permissionMissing(detail) }
                supplementary.append("(no picture:\n\(await execOpts.permissionMissing(detail, a["app"]?.string).text))")
            } catch {
                supplementary.append("(no picture: \(error))")
            }
        }

        // Record shown state only after explicit-image capture succeeds so a failing call never advances `ShownStates` (P0-06).
        switch pendingShown {
        case .none:
            break
        case .canvasOnly(let canvas):
            engine.setCanvas(canvas, for: target)
        case .recorded(let refs, let marks):
            engine.noteShown(snap, refs: refs, marks: marks, options: shownOptions, canvas: canvasToPersist)
        }

        if !supplementary.isEmpty {
            let extra = supplementary.joined(separator: "\n")
            if case .text(let existing) = blocks.first {
                blocks[0] = .text(existing + "\n" + extra)
            } else {
                blocks.append(.text(extra))
            }
        }
        if let attachedJPEG {
            blocks.append(.image(attachedJPEG, mimeType: "image/jpeg"))
        }
        return ToolResult(blocks)
    }
}
