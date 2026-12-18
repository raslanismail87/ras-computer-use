import ArgumentParser
import Darwin
import Foundation
import RCUCore
import RCUMac
import RCUModels
import RCUServer

extension RCUBackend {
    static func clampNormalizedRect(_ r: ScreenRect) -> ScreenRect {
        let x = max(0.0, min(1.0, r.x))
        let y = max(0.0, min(1.0, r.y))
        let maxW = max(0.0, 1.0 - x)
        let maxH = max(0.0, 1.0 - y)
        let w = max(min(r.width, maxW), min(0.002, maxW))
        let h = max(min(r.height, maxH), min(0.002, maxH))
        return ScreenRect(x: x, y: y, width: w, height: h)
    }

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
            return clampNormalizedRect(baseRect)
        case .canvas:
            guard let canvas else { return nil }
            return clampNormalizedRect(canvas.windowNormalized(fromCanvasRect: baseRect))
        }
    }

    private static let canvasChromeRoles: Set<String> = [
        "AXToolbar", "AXTabGroup", "AXTable", "AXOutline",
    ]
    private static let canvasPeripheralContainerRoles: Set<String> = [
        "AXScrollArea", "AXGroup",
    ]

    /// Collects live AX frames on `focusedWindow` that `detectCanvasFrame` should subtract from the
    /// candidate canvas viewport: interactive controls plus non-interactive docked toolbars, sidebars,
    /// timelines, and edge-hugging peripheral containers that do not cover the window center.
    /// Large docked panels are subdivided into compact tiles so `VisionPerception.detectCanvasFrame`'s
    /// compact-AX filter (`<= 0.35w × <= 0.20h`) excludes the full docked panel from `passiveViewport`.
    static func canvasExclusionFrames(in snap: Snapshot, focusedWindow: WindowInfo?) -> [ScreenRect] {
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

    func look(_ a: [String: JSONValue]) async throws -> ToolResult {
        let lookOpts: GoalArguments.LookOptions
        do {
            lookOpts = try GoalArguments.lookOptions(a)
        } catch {
            return .text("error: invalid arguments: \(error)", isError: true)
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
        let skipTree = need != nil
            && !(need!.contains(.controls) || need!.contains(.text))
            && a["overlay"] == nil && a["image"] != .bool(true) && a["under"] == nil
            && a["find"] == nil && a["query"] == nil
        let options = skipTree
            ? SnapshotOptions(allWindows: everyWindow, maxElements: 0, maxDepth: 0, walkAllWindows: false)
            : SnapshotOptions(allWindows: everyWindow, walkAllWindows: a["all_windows"]?.bool == true)
        var snap = try await desktop.snapshot(target, options: options)
        // An app busy with what it was just asked (a dialog opening) may not answer at once: it is asked once more.
        if snap.unanswered, snap.windows.isEmpty, let again = try? await desktop.snapshot(target, options: options) { snap = again }
        // As a run reads the app, so that what is recorded here compares with what a run reports.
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
            let axFrames = Self.canvasExclusionFrames(in: snap, focusedWindow: focusedWindow)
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
                windowRegionRect = Self.clampNormalizedRect(canvas.windowNormalized(fromCanvasRect: regionSpec.rect))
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

        var probeLines: [String] = []
        if let comparePath = lookOpts.compare {
            if let focusedId = focused {
                let compareNorm = windowRegionRect ?? activeCanvas?.normalizedRect
                do {
                    let cmp = try await desktop.compareImage(
                        windowId: focusedId,
                        normalizedRect: compareNorm,
                        referencePath: comparePath,
                        keyFiles: Models.keyFiles()
                    )
                    probeLines.append(GoalPresentation.compareLine(cmp))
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
                guard let normRect = Self.probeSamplingRect(spec, canvas: activeCanvas) else {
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

        var blocks: [ContentBlock] = []
        var usedFindPath = false
        var shownRefs: Set<String> = []
        let shownOptions = SnapshotOptions(allWindows: everyWindow, walkAllWindows: a["all_windows"]?.bool == true)
        if let query = a["query"]?.string, !query.isEmpty {
            if Models.currentCeiling.disclosure == .structural {
                return .text("error: `look(query:)` is disabled under structural disclosure policy", isError: true)
            }
            do {
                let client = try Models.client()
                Models.keepWarm()
                let full = ObservationRenderer.compact(tokenBudget: 6000).render(
                    snap, menu: try await desktop.menuIndex(target), language: TaskEngine.language,
                    visual: visualScene, canvas: canvasScene, under: under,
                    canvasFrame: canvasForRender, topology: topologyResult, atlasHint: atlasHint)
                let (answer, _) = try await ModelPlanner(client: client).answer(question: query, observation: full, sessionId: client.sessionId)
                blocks.append(.text("app: \(target.name)\nanswer: \(answer)"))
                if let canvasToPersist { engine.setCanvas(canvasToPersist, for: target) }
            } catch ModelError.keyMissing {
                // Zero-key fallback: return the rendered observation so the connected host can answer directly.
                let menu = a["menu"]?.bool == true ? (try? await desktop.menuIndex(target)) ?? [] : []
                let seen = ObservationRenderer.compact(tokenBudget: a["budget"]?.int ?? 3000).rendered(
                    snap, menu: menu, language: TaskEngine.language, visual: visualScene, canvas: canvasScene, under: under,
                    procedures: engine.procedures(for: target), canvasFrame: canvasForRender, topology: topologyResult, atlasHint: atlasHint, need: need)
                blocks.append(.text(seen.text + "\n(no model key configured for `query`: \"\(query)\" — answer directly from the observation above)"))
                shownRefs = seen.refs
                engine.noteShown(snap, refs: seen.refs, marks: seen.visualMarks, options: shownOptions, canvas: canvasToPersist)
            }
        } else if let needle = a["find"]?.string, !needle.trimmingCharacters(in: .whitespaces).isEmpty {
            // The caller is shown the lines that match: their refs are its to use, and the next `act` reports changes
            // against the app as it is now.
            usedFindPath = true
            let menu = (try? await desktop.menuIndex(target)) ?? []
            let found = ObservationRenderer.compact().rendered(snap, finding: needle, menu: menu, language: TaskEngine.language)
            blocks.append(.text(found.text))
            shownRefs = found.refs
            engine.noteShown(snap, refs: found.refs, options: shownOptions, canvas: canvasToPersist)
        } else {
            let wantMenu = (a["menu"]?.bool == true || (need != nil && need != .all && need!.contains(.menu)))
                && (need?.contains(.menu) ?? true)
            let menu = wantMenu ? try await desktop.menuIndex(target) : []
            let seen = ObservationRenderer.compact(tokenBudget: a["budget"]?.int ?? 1500).rendered(
                snap, menu: menu, language: TaskEngine.language, visual: visualScene, canvas: canvasScene, under: under,
                procedures: engine.procedures(for: target), canvasFrame: canvasForRender, topology: topologyResult, atlasHint: atlasHint, need: need)
            blocks.append(.text(seen.text))
            shownRefs = seen.refs
            // What the caller sees here is what its refs name and what the next `act` reports changes against.
            engine.noteShown(snap, refs: seen.refs, marks: seen.visualMarks, options: shownOptions, canvas: canvasToPersist)
        }

        var supplementary: [String] = []
        if usedFindPath, let topologyResult {
            supplementary.append(contentsOf: GoalPresentation.topologyLines(topologyResult))
        }
        supplementary.append(contentsOf: probeLines)
        supplementary.append(contentsOf: extraNotes)

        // `overlay: "canvas"`, `probe`, `canvas_rect`, and `topology` stay text-only (0 vision tokens) unless
        // the caller explicitly asks for `image: true`, `region`, `zoom`, or a drawn overlay (`grid`, `marks`, `canvas+grid`).
        let wantImage = a["image"]?.bool ?? (windowRegionRect != nil || lookOpts.zoom != nil || (overlay.map { $0 != .none && $0 != .canvas } ?? false))
        var attachedJPEG: Data?
        if wantImage {
            let effectiveOverlay: VisualOverlay = overlay ?? (!drawn.isEmpty ? .grid : .none)
            do {
                var cap: CapturedImage
                let appliedRegion: ScreenRect?
                if let zoom = lookOpts.zoom {
                    let cropRect = windowRegionRect ?? activeCanvas?.normalizedRect ?? ScreenRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
                    let zoomed = try await desktop.captureRegionZoom(app: target, windowId: focused, normalizedRect: cropRect, zoom: zoom, maxSide: nil)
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
                                  MacDesktop.isCompactUnlabeledControl(el) else { return false }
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
                attachedJPEG = try encodeWindowJPEG(cap)
            } catch let DesktopError.permissionMissing(detail) {
                if a["image"]?.bool == true { throw DesktopError.permissionMissing(detail) }
                supplementary.append("(no picture:\n\(await permissionMissingResult(detail: detail, appQuery: a["app"]?.string).text))")
            } catch {
                // What was read is still worth having: an app without a window has nothing to picture.
                supplementary.append("(no picture: \(error))")
            }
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
