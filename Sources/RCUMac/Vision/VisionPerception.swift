import Accelerate
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import RCUCore
@preconcurrency import Vision

/// Local zero-API-key Apple Silicon ANE/GPU visual perception and overlay rendering for zero-AX, canvas, and
/// custom-drawn macOS applications (Metal/OpenGL viewports, Blender, OpenToonz, Krita canvases, hybrid panes).
enum VisionPerception {
    private final class MarkCounter: @unchecked Sendable {
        static let shared = MarkCounter()
        private let lock = NSLock()
        private var counter = 0
        func next() -> String {
            lock.withLock {
                counter += 1
                return "m\(counter)"
            }
        }
    }

    private final class WarmLatch: @unchecked Sendable {
        static let shared = WarmLatch()
        private let lock = NSLock()
        private var started = false
        func claim() -> Bool {
            lock.withLock {
                if started { return false }
                started = true
                return true
            }
        }
    }

    /// Runs a lightweight non-SCK Vision warmup on a tiny synthetic 64×32 CGImage in the background so Apple's
    /// ANE MIL compilation happens during MCP idle time rather than stalling the first `look(marks)` call (~1.9 s).
    /// Touches zero ScreenCaptureKit / replayd APIs.
    static func warmUpAsync() {
        let env = ProcessInfo.processInfo.environment
        guard env["RCU_NO_VISION_WARMUP"] != "1", env["XCTestConfigurationFilePath"] == nil,
              WarmLatch.shared.claim() else { return }
        Task.detached(priority: .utility) {
            let w = 64, h = 32
            var bytes = [UInt8](repeating: 255, count: w * h * 4)
            let cg: CGImage? = bytes.withUnsafeMutableBytes { raw in
                guard let ctx = CGContext(
                    data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                ) else { return nil }
                return ctx.makeImage()
            }
            guard let cg else { return }
            let req = OCR.makeTextRequest(accurate: false)
            try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
        }
    }

    private final class VisionBatchResults: @unchecked Sendable {
        let lock = NSLock()
        var textObservations: [VNRecognizedTextObservation] = []
        var rectObservations: [VNRectangleObservation] = []
        var contourObservations: [VNContoursObservation] = []
        var firstError: Error?
    }

    /// Runs a concurrent zero-copy `VNImageRequestHandler` batch on a native-scale window (or GPU `sourceRect`
    /// sub-region): Vision Rev 3 OCR (`.fast` for full window, `.accurate` for cropped sub-regions), rectangle
    /// panel/button detection, luma-guided polarity contour detection (`dim=384` full window / `512` cropped),
    /// and a fast (< 2 ms) RGB-chrominance + local color-step detector for flat colored swatches and borderless icons.
    static func perceive(pid: pid_t, windowId: UInt32?, normalizedRect: ScreenRect?,
                         axFrames: [ScreenRect] = [], limit: Int = 60) async throws -> VisualScene {
        let isCropped = normalizedRect != nil
        // Full-window mark/OCR scans need ~1× logical resolution (~1440 px max side), cutting GPU transfer and Vision
        // pixel decode by ~40–60%; zoomed `normalizedRect` regions stay full Retina scale.
        // Bracket the capture with host-time timestamps and stream identity so an in-flight resize, stream restart,
        // or mutation during capture can never be falsely stamped as pre-capture unchanged.
        let captureStartNs = WindowPulse.hostTimeNs()
        let preIdentity: (instanceId: UInt64, epoch: UInt64)?
        if let wid = windowId {
            preIdentity = await WindowStreamPool.shared.streamIdentity(for: wid)
        } else {
            preIdentity = nil
        }
        let native = try await Capture.windowCGImage(pid: pid, windowId: windowId,
                                                     maxSide: isCropped ? nil : 1440,
                                                     normalizedRect: normalizedRect)
        let captureEndNs = WindowPulse.hostTimeNs()
        let postIdentity: (instanceId: UInt64, epoch: UInt64)?
        if let wid = native.windowId {
            postIdentity = await WindowStreamPool.shared.streamIdentity(for: wid)
        } else {
            postIdentity = nil
        }
        let matchedIdentity: (instanceId: UInt64, epoch: UInt64)?
        if let pre = preIdentity, let post = postIdentity,
           pre.instanceId == post.instanceId, pre.epoch == post.epoch,
           windowId == native.windowId {
            matchedIdentity = pre
        } else {
            matchedIdentity = nil
        }
        let winRect = ScreenRect(
            x: Double(native.windowFrame.minX), y: Double(native.windowFrame.minY),
            width: Double(native.windowFrame.width), height: Double(native.windowFrame.height)
        )
        return try await perceive(
            cgImage: native.cgImage,
            origin: native.origin,
            scale: native.scale,
            windowId: native.windowId,
            windowFrame: winRect,
            isCropped: isCropped,
            axFrames: axFrames,
            limit: limit,
            capturedHostTime: captureStartNs,
            capturedEndHostTime: captureEndNs,
            epoch: matchedIdentity?.epoch,
            streamInstanceId: matchedIdentity?.instanceId
        )
    }

    /// Pure perception core operating directly on a `CGImage` (shared by live SCK captures and synthetic unit tests).
    static func perceive(cgImage cg: CGImage, origin: ScreenPoint, scale: Double,
                         windowId: UInt32? = nil, windowFrame winRect: ScreenRect,
                         isCropped: Bool = false, axFrames: [ScreenRect] = [], limit: Int = 60,
                         capturedHostTime: UInt64 = 0, capturedEndHostTime: UInt64? = nil,
                         epoch: UInt64? = nil, streamInstanceId: UInt64? = nil) async throws -> VisualScene {
        let safeScale = max(1e-6, scale)
        let captureFrame = ScreenRect(
            x: origin.x, y: origin.y,
            width: Double(cg.width) / safeScale,
            height: Double(cg.height) / safeScale
        )
        let accurateOCR = isCropped
        let contourDim = isCropped ? 512 : 384
        let primaryDarkOnLight = estimateMedianLuma(cg) >= 128

        // Run OCR, rectangle detection, and primary-polarity contours concurrently on separate Vision handlers.
        let batch = VisionBatchResults()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let group = DispatchGroup()
            let queue = DispatchQueue.global(qos: .userInteractive)

            group.enter()
            queue.async {
                defer { group.leave() }
                let req = OCR.makeTextRequest(accurate: accurateOCR)
                do {
                    try VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
                    batch.lock.withLock { batch.textObservations = req.results ?? [] }
                } catch {
                    batch.lock.withLock { if batch.firstError == nil { batch.firstError = error } }
                }
            }

            group.enter()
            queue.async {
                defer { group.leave() }
                let req = VNDetectRectanglesRequest()
                req.maximumObservations = 64
                req.minimumConfidence = 0.4
                req.minimumAspectRatio = 0.08
                req.maximumAspectRatio = 1.0
                req.quadratureTolerance = 15.0
                req.minimumSize = 0.015
                do {
                    try VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
                    batch.lock.withLock { batch.rectObservations = req.results ?? [] }
                } catch {
                    batch.lock.withLock { if batch.firstError == nil { batch.firstError = error } }
                }
            }

            group.enter()
            queue.async {
                defer { group.leave() }
                let req = VNDetectContoursRequest()
                req.contrastAdjustment = 1.5
                req.detectsDarkOnLight = primaryDarkOnLight
                req.maximumImageDimension = contourDim
                do {
                    try VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
                    batch.lock.withLock { batch.contourObservations = req.results ?? [] }
                } catch {
                    batch.lock.withLock { if batch.firstError == nil { batch.firstError = error } }
                }
            }

            group.notify(queue: queue) { continuation.resume() }
        }

        let (textObs, rectObs, primaryContours, batchErr) = batch.lock.withLock {
            (batch.textObservations, batch.rectObservations, batch.contourObservations, batch.firstError)
        }
        if textObs.isEmpty && rectObs.isEmpty && primaryContours.isEmpty, let batchErr {
            throw batchErr
        }

        let textBoxes = OCR.extractTextBoxes(from: textObs, frame: captureFrame, splitTokens: true)

        // Classify rectangle observations into enclosing panels vs compact control candidates.
        var panels: [ScreenRect] = []
        var candidates: [ScreenRect] = []
        for obs in rectObs {
            let r = OCR.screenRect(fromVisionBox: obs.boundingBox, in: captureFrame)
            if r.width >= 80 && r.height >= 60 {
                panels.append(r)
            }
            if r.width >= 12 && r.height >= 12 && r.width <= 260 && r.height <= 56 {
                candidates.append(r)
            }
        }

        // Extract compact icons/toggles/glyphs from the primary-polarity contour pass.
        var contourCandidates: [ScreenRect] = []
        for obs in primaryContours {
            collectContours(obs.topLevelContours, in: captureFrame, depth: 0, into: &contourCandidates)
        }
        // Only run the opposite polarity (at safe dim=320, ~3–6 ms) if the primary pass found fewer than 8 icons
        // (e.g. a light toolbar strip on a dark window or vice versa).
        if contourCandidates.count < 8 {
            let secondary = VNDetectContoursRequest()
            secondary.contrastAdjustment = 1.5
            secondary.detectsDarkOnLight = !primaryDarkOnLight
            secondary.maximumImageDimension = 320
            if (try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([secondary])) != nil {
                for obs in secondary.results ?? [] {
                    collectContours(obs.topLevelContours, in: captureFrame, depth: 0, into: &contourCandidates)
                }
            }
        }
        candidates.append(contentsOf: contourCandidates)

        // Build lightweight 1× RGBA8 proxy for patch16x16 sampling, fast RGB-chrominance swatch/icon detection,
        // and adaptive luma-gradient fallback when contour candidates are sparse.
        let rgbaImage = patchProxyImage(from: cg, origin: origin, scale: safeScale)
        candidates.append(contentsOf: chromaticControlBoxes(rgbaImage, area: captureFrame))
        if candidates.count < 4 {
            candidates.append(contentsOf: adaptiveGradientBlobs(rgbaImage, area: captureFrame, minSide: 8, maxSide: 90))
        }

        // Also include clickable compact OCR token/label rects so zero-AX text tabs/buttons receive `m#` marks too.
        for tb in textBoxes {
            let r = tb.frame
            if r.width >= 8 && r.height >= 8 && r.width <= 220 && r.height <= 40 {
                candidates.append(r)
            }
        }

        // Merge nested/overlapping boxes via containment & IoU NMS.
        var merged: [ScreenRect] = []
        for r in candidates.sorted(by: { $0.area < $1.area }) {
            let duplicate = merged.contains { existing in
                guard let hit = existing.intersection(r) else { return false }
                let minArea = min(existing.area, r.area)
                let unionArea = existing.area + r.area - hit.area
                return hit.area > 0.55 * minArea || (unionArea > 0 && hit.area / unionArea > 0.5)
            }
            if !duplicate { merged.append(r) }
        }

        // Subtract regions already covered by live interactive AX controls.
        let compactAX = axFrames.filter { $0.width <= 320 && $0.height <= 72 }
        let uncovered = merged.filter { r in
            !compactAX.contains { ax in
                guard let hit = ax.intersection(r) else { return false }
                let unionArea = ax.area + r.area - hit.area
                return (unionArea > 0 && hit.area / unionArea > 0.5) || hit.area > 0.7 * r.area
            }
        }

        // Rank compact icon/control boxes ahead of noisy strips, cap at `limit`, then sort in reading order
        // using a strict weak ordering (quantized 8 pt row buckets) so staggered toolbars never cycle.
        let ranked = uncovered.sorted { a, b in
            let ra = controlRank(a, textBoxes: textBoxes)
            let rb = controlRank(b, textBoxes: textBoxes)
            if ra != rb { return ra < rb }
            let rowA = Int((a.minY / 8.0).rounded(.down))
            let rowB = Int((b.minY / 8.0).rounded(.down))
            if rowA != rowB { return rowA < rowB }
            if a.minX != b.minX { return a.minX < b.minX }
            return a.minY < b.minY
        }
        let chosen = Array(ranked.prefix(limit)).sorted { a, b in
            let rowA = Int((a.minY / 8.0).rounded(.down))
            let rowB = Int((b.minY / 8.0).rounded(.down))
            if rowA != rowB { return rowA < rowB }
            if a.minX != b.minX { return a.minX < b.minX }
            return a.minY < b.minY
        }

        // Precompute panel OCR text for enclosing dialog/panel context (`SafetyGate`).
        let panelTexts: [(rect: ScreenRect, text: String)] = panels.compactMap { panel in
            let inside = textBoxes
                .filter { panel.contains($0.frame.center) }
                .sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
            var seen = Set<String>()
            var parts: [String] = []
            for tb in inside {
                let s = tb.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty && seen.insert(s).inserted { parts.append(s) }
            }
            let joined = parts.joined(separator: " ")
            return joined.isEmpty ? nil : (panel, String(joined.prefix(240)))
        }

        // Build perceptually anchored `VisualMark`s normalized to the FULL `winRect`.
        let safeW = max(1.0, winRect.width)
        let safeH = max(1.0, winRect.height)
        var marks: [VisualMark] = []
        marks.reserveCapacity(chosen.count)
        for r in chosen {
            let normX = max(0.0, min(1.0, (r.x - winRect.x) / safeW))
            let normY = max(0.0, min(1.0, (r.y - winRect.y) / safeH))
            let normW = max(0.001, min(1.0 - normX, r.width / safeW))
            let normH = max(0.001, min(1.0 - normY, r.height / safeH))
            let normRect = ScreenRect(x: normX, y: normY, width: normW, height: normH)

            let signature = VisualSignature.sample(from: rgbaImage, rect: r, borderPt: 4)
            let ocrLabel = bestOCRText(for: r, in: textBoxes)
            let panelContext = panelTexts
                .filter { $0.rect.contains(r.center) }
                .min { $0.rect.area < $1.rect.area }?.text

            marks.append(VisualMark(
                ref: MarkCounter.shared.next(),
                windowId: windowId,
                windowFrame: winRect,
                normalizedRect: normRect,
                patchHash: signature.lumaPatch,
                observedHostTime: capturedHostTime,
                observedEndHostTime: capturedEndHostTime,
                observedEpoch: epoch,
                streamInstanceId: streamInstanceId,
                signature: signature,
                ocrText: ocrLabel,
                enclosingPanelText: panelContext
            ))
        }

        return VisualScene(
            windowId: windowId,
            windowFrame: winRect,
            textBoxes: textBoxes,
            marks: marks,
            epoch: epoch,
            streamInstanceId: streamInstanceId,
            capturedHostTime: capturedHostTime,
            capturedEndHostTime: capturedEndHostTime
        )
    }

    private static func collectContours(_ contours: [VNContour], in frame: ScreenRect, depth: Int, into out: inout [ScreenRect]) {
        guard depth <= 1 else { return }
        for contour in contours {
            let bb = contour.normalizedPath.boundingBoxOfPath
            if !bb.isNull && !bb.isEmpty {
                let r = OCR.screenRect(fromVisionBox: bb, in: frame)
                if r.width >= 6 && r.height >= 6 && r.width <= 90 && r.height <= 90 {
                    let aspect = max(r.width, r.height) / max(1.0, min(r.width, r.height))
                    if aspect <= 4.0 {
                        out.append(r)
                    }
                }
            }
            if depth == 0 && !contour.childContours.isEmpty {
                collectContours(contour.childContours, in: frame, depth: 1, into: &out)
            }
        }
    }

    private static func controlRank(_ r: ScreenRect, textBoxes: [TextBox]) -> Int {
        let hasText = textBoxes.contains { tb in
            guard let hit = tb.frame.intersection(r) else { return false }
            return hit.area > 0.35 * min(tb.frame.area, r.area)
        }
        let compact = r.width <= 56 && r.height <= 56
        if hasText { return 0 }
        if compact { return 1 }
        return 2
    }

    private static func bestOCRText(for r: ScreenRect, in boxes: [TextBox]) -> String? {
        let expanded = ScreenRect(x: r.x - 4, y: r.y - 2, width: r.width + 8, height: r.height + 4)
        var best: (text: String, score: Double)?
        for tb in boxes {
            guard let hit = expanded.intersection(tb.frame) else { continue }
            let overlap = hit.area / max(1.0, min(r.area, tb.frame.area))
            guard overlap >= 0.35 else { continue }
            let text = tb.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            // Prefer tighter/more specific matches (higher IoU).
            let iou = hit.area / max(1.0, r.area + tb.frame.area - hit.area)
            if best == nil || iou > best!.score { best = (text, iou) }
        }
        return best?.text
    }

    /// Fast (< 2 ms) RGB-chrominance + local color-step detector for compact 12..56 pt controls on the
    /// downscaled RGBA proxy. Catches flat colored swatches (including mid-luma swatches on neutral toolbars
    /// whose grayscale Δluma is near zero) and borderless colored icons without AX nodes.
    static func chromaticControlBoxes(_ image: CapturedImage, area: ScreenRect,
                                      minSide: Double = 12, maxSide: Double = 56) -> [ScreenRect] {
        guard image.width > 4, image.height > 4, image.scale > 0,
              image.pixels.count >= image.width * image.height * 4,
              let a = area.intersection(image.frame), !a.isEmpty else { return [] }

        let x0 = max(0, Int(((a.minX - image.origin.x) * image.scale).rounded(.down)))
        let y0 = max(0, Int(((a.minY - image.origin.y) * image.scale).rounded(.down)))
        let spanW = min(image.width - x0, Int((a.width * image.scale).rounded(.up)))
        let spanH = min(image.height - y0, Int((a.height * image.scale).rounded(.up)))
        guard spanW > 4, spanH > 4 else { return [] }

        // Sample at 1–3 pt/cell (keeping max grid side <= 480) so 12..56 pt controls stay >= 4x4 cells
        // while full-window scans run in < 1 ms even in Debug builds.
        let maxGrid = minSide >= 12.0 ? 480.0 : 720.0
        let pxStep = max(1, Int(max(image.scale.rounded(), (Double(max(spanW, spanH)) / maxGrid).rounded(.up))))
        let gw = spanW / pxStep
        let gh = spanH / pxStep
        guard gw > 4, gh > 4 else { return [] }
        let ptPerCell = Double(pxStep) / image.scale
        let total = gw * gh

        var rGrid = [UInt8](repeating: 0, count: total)
        var gGrid = [UInt8](repeating: 0, count: total)
        var bGrid = [UInt8](repeating: 0, count: total)
        var cGrid = [UInt8](repeating: 0, count: total)

        let imgW = image.width
        image.pixels.withUnsafeBufferPointer { pxBuf in
            rGrid.withUnsafeMutableBufferPointer { rMBuf in
                gGrid.withUnsafeMutableBufferPointer { gMBuf in
                    bGrid.withUnsafeMutableBufferPointer { bMBuf in
                        cGrid.withUnsafeMutableBufferPointer { cMBuf in
                            let px = pxBuf.baseAddress!
                            let rBuf = rMBuf.baseAddress!
                            let gBuf = gMBuf.baseAddress!
                            let bBuf = bMBuf.baseAddress!
                            let cBuf = cMBuf.baseAddress!
                            var gy = 0
                            while gy < gh {
                                let srcRow = (y0 &+ gy &* pxStep) &* imgW &+ x0
                                let dstRow = gy &* gw
                                var gx = 0
                                while gx < gw {
                                    let si = (srcRow &+ gx &* pxStep) &* 4
                                    let r = px[si]
                                    let g = px[si &+ 1]
                                    let b = px[si &+ 2]
                                    let di = dstRow &+ gx
                                    rBuf[di] = r
                                    gBuf[di] = g
                                    bBuf[di] = b
                                    let mx = r >= g ? (r >= b ? r : b) : (g >= b ? g : b)
                                    let mn = r <= g ? (r <= b ? r : b) : (g <= b ? g : b)
                                    cBuf[di] = mx &- mn
                                    gx &+= 1
                                }
                                gy &+= 1
                            }
                        }
                    }
                }
            }
        }

        // Estimate local background RGB per ~128 pt tile (a max 56x56 pt swatch occupies < 20% of a tile).
        // Prefer low-chroma neutral toolbar pixels when present (>= 20% of tile); else dominant 4-bit RGB mode.
        let tileCells = max(32, Int((128.0 / ptPerCell).rounded()))
        let tilesX = (gw + tileCells - 1) / tileCells
        let tilesY = (gh + tileCells - 1) / tileCells
        var tileBgR = [Int](repeating: 128, count: tilesX * tilesY)
        var tileBgG = [Int](repeating: 128, count: tilesX * tilesY)
        var tileBgB = [Int](repeating: 128, count: tilesX * tilesY)
        var tileBgC = [Int](repeating: 0, count: tilesX * tilesY)

        var modeCounts = [Int](repeating: 0, count: 4096)
        var touchedBuckets: [Int] = []
        touchedBuckets.reserveCapacity(128)

        rGrid.withUnsafeBufferPointer { rPBuf in
            gGrid.withUnsafeBufferPointer { gPBuf in
                bGrid.withUnsafeBufferPointer { bPBuf in
                    cGrid.withUnsafeBufferPointer { cPBuf in
                        modeCounts.withUnsafeMutableBufferPointer { mcBuf in
                            let rBuf = rPBuf.baseAddress!
                            let gBuf = gPBuf.baseAddress!
                            let bBuf = bPBuf.baseAddress!
                            let cBuf = cPBuf.baseAddress!
                            let mc = mcBuf.baseAddress!
                            var ty = 0
                            while ty < tilesY {
                                let cy0 = ty &* tileCells
                                let cy1 = min(gh, cy0 &+ tileCells)
                                var tx = 0
                                while tx < tilesX {
                                    let cx0 = tx &* tileCells
                                    let cx1 = min(gw, cx0 &+ tileCells)
                                    var neuCount = 0
                                    var neuR = 0, neuG = 0, neuB = 0
                                    var sampled = 0
                                    var y = cy0
                                    while y < cy1 {
                                        let row = y &* gw
                                        var x = cx0
                                        while x < cx1 {
                                            let i = row &+ x
                                            sampled &+= 1
                                            let r = Int(rBuf[i]), g = Int(gBuf[i]), b = Int(bBuf[i])
                                            if cBuf[i] < 24 {
                                                neuCount &+= 1
                                                neuR &+= r; neuG &+= g; neuB &+= b
                                            }
                                            let key = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4)
                                            if mc[key] == 0 { touchedBuckets.append(key) }
                                            mc[key] &+= 1
                                            x &+= 2
                                        }
                                        y &+= 2
                                    }
                                    let ti = ty &* tilesX &+ tx
                                    if sampled > 0, neuCount &* 5 >= sampled {
                                        let br = neuR / neuCount
                                        let bg = neuG / neuCount
                                        let bb = neuB / neuCount
                                        tileBgR[ti] = br; tileBgG[ti] = bg; tileBgB[ti] = bb
                                        tileBgC[ti] = max(br, max(bg, bb)) &- min(br, min(bg, bb))
                                    } else if !touchedBuckets.isEmpty {
                                        var bestKey = touchedBuckets[0]
                                        var bestCount = 0
                                        for key in touchedBuckets {
                                            let cnt = mc[key]
                                            if cnt > bestCount { bestCount = cnt; bestKey = key }
                                        }
                                        let br = ((bestKey >> 8) & 0xF) &* 17
                                        let bg = ((bestKey >> 4) & 0xF) &* 17
                                        let bb = (bestKey & 0xF) &* 17
                                        tileBgR[ti] = br; tileBgG[ti] = bg; tileBgB[ti] = bb
                                        tileBgC[ti] = max(br, max(bg, bb)) &- min(br, min(bg, bb))
                                    }
                                    for key in touchedBuckets { mc[key] = 0 }
                                    touchedBuckets.removeAll(keepingCapacity: true)
                                    tx &+= 1
                                }
                                ty &+= 1
                            }
                        }
                    }
                }
            }
        }

        // Chromatic foreground mask: elevated chroma on neutral chrome, or clear RGB color step against
        // a tinted tile background (so mixed dark-toolbar/white-canvas tiles never hide mid-tone swatches).
        var mask = [UInt8](repeating: 0, count: total)
        var activeCount = 0
        rGrid.withUnsafeBufferPointer { rPBuf in
            gGrid.withUnsafeBufferPointer { gPBuf in
                bGrid.withUnsafeBufferPointer { bPBuf in
                    cGrid.withUnsafeBufferPointer { cPBuf in
                        mask.withUnsafeMutableBufferPointer { mMBuf in
                            tileBgR.withUnsafeBufferPointer { trBuf in
                                tileBgG.withUnsafeBufferPointer { tgBuf in
                                    tileBgB.withUnsafeBufferPointer { tbBuf in
                                        tileBgC.withUnsafeBufferPointer { tcBuf in
                                            let rBuf = rPBuf.baseAddress!
                                            let gBuf = gPBuf.baseAddress!
                                            let bBuf = bPBuf.baseAddress!
                                            let cBuf = cPBuf.baseAddress!
                                            let mBuf = mMBuf.baseAddress!
                                            let tR = trBuf.baseAddress!, tG = tgBuf.baseAddress!
                                            let tB = tbBuf.baseAddress!, tC = tcBuf.baseAddress!
                                            var gy = 0
                                            while gy < gh {
                                                let tileRow = (gy / tileCells) &* tilesX
                                                let row = gy &* gw
                                                var gx = 0
                                                while gx < gw {
                                                    let i = row &+ gx
                                                    let c = Int(cBuf[i])
                                                    let ti = tileRow &+ (gx / tileCells)
                                                    let bgC = tC[ti]
                                                    if c >= 26 || bgC >= 26 {
                                                        let l1 = abs(Int(rBuf[i]) &- tR[ti])
                                                               &+ abs(Int(gBuf[i]) &- tG[ti])
                                                               &+ abs(Int(bBuf[i]) &- tB[ti])
                                                        if (bgC < 20 && c >= 32) || (l1 >= 36 && (c >= 26 || (bgC >= 26 && l1 >= 54))) {
                                                            mBuf[i] = 1
                                                            activeCount &+= 1
                                                        }
                                                    }
                                                    gx &+= 1
                                                }
                                                gy &+= 1
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        guard activeCount >= 8 else { return [] }

        let ringOffset = max(2, Int((2.0 / ptPerCell).rounded()))
        var out: [ScreenRect] = []
        var stackBuf = [Int](repeating: 0, count: total)

        // Pass 1: Color-coherent flat swatches (4-connected within RGB L1 <= 30 of component seed).
        // Cleanly separates adjacent/touching different-colored swatches (e.g. FG/BG wells or palette strips).
        var visited1 = [UInt8](repeating: 0, count: total)
        rGrid.withUnsafeBufferPointer { rPBuf in
            gGrid.withUnsafeBufferPointer { gPBuf in
                bGrid.withUnsafeBufferPointer { bPBuf in
                    mask.withUnsafeBufferPointer { mPBuf in
                        visited1.withUnsafeMutableBufferPointer { vMBuf in
                            stackBuf.withUnsafeMutableBufferPointer { stkBuf in
                                let rBuf = rPBuf.baseAddress!
                                let gBuf = gPBuf.baseAddress!
                                let bBuf = bPBuf.baseAddress!
                                let mBuf = mPBuf.baseAddress!
                                let vBuf = vMBuf.baseAddress!
                                let stk = stkBuf.baseAddress!
                                var start = 0
                                while start < total {
                                    if mBuf[start] == 1 && vBuf[start] == 0 {
                                        vBuf[start] = 1
                                        var sp = 0
                                        stk[sp] = start; sp &+= 1
                                        let sr = Int(rBuf[start]), sg = Int(gBuf[start]), sb = Int(bBuf[start])
                                        let sy0 = start / gw
                                        let sx0 = start &- sy0 &* gw
                                        var minX = sx0, maxX = sx0, minY = sy0, maxY = sy0
                                        var count = 0
                                        var sumR = 0, sumG = 0, sumB = 0
                                        while sp > 0 {
                                            sp &-= 1
                                            let p = stk[sp]
                                            let py = p / gw
                                            let px = p &- py &* gw
                                            count &+= 1
                                            sumR &+= Int(rBuf[p]); sumG &+= Int(gBuf[p]); sumB &+= Int(bBuf[p])
                                            if px < minX { minX = px }; if px > maxX { maxX = px }
                                            if py < minY { minY = py }; if py > maxY { maxY = py }
                                            if px > 0 {
                                                let q = p &- 1
                                                if mBuf[q] == 1 && vBuf[q] == 0 &&
                                                    (abs(Int(rBuf[q]) &- sr) &+ abs(Int(gBuf[q]) &- sg) &+ abs(Int(bBuf[q]) &- sb) <= 30) {
                                                    vBuf[q] = 1; stk[sp] = q; sp &+= 1
                                                }
                                            }
                                            if px &+ 1 < gw {
                                                let q = p &+ 1
                                                if mBuf[q] == 1 && vBuf[q] == 0 &&
                                                    (abs(Int(rBuf[q]) &- sr) &+ abs(Int(gBuf[q]) &- sg) &+ abs(Int(bBuf[q]) &- sb) <= 30) {
                                                    vBuf[q] = 1; stk[sp] = q; sp &+= 1
                                                }
                                            }
                                            if py > 0 {
                                                let q = p &- gw
                                                if mBuf[q] == 1 && vBuf[q] == 0 &&
                                                    (abs(Int(rBuf[q]) &- sr) &+ abs(Int(gBuf[q]) &- sg) &+ abs(Int(bBuf[q]) &- sb) <= 30) {
                                                    vBuf[q] = 1; stk[sp] = q; sp &+= 1
                                                }
                                            }
                                            if py &+ 1 < gh {
                                                let q = p &+ gw
                                                if mBuf[q] == 1 && vBuf[q] == 0 &&
                                                    (abs(Int(rBuf[q]) &- sr) &+ abs(Int(gBuf[q]) &- sg) &+ abs(Int(bBuf[q]) &- sb) <= 30) {
                                                    vBuf[q] = 1; stk[sp] = q; sp &+= 1
                                                }
                                            }
                                        }

                                        let bwCells = maxX &- minX &+ 1
                                        let bhCells = maxY &- minY &+ 1
                                        let rw = Double(bwCells) * ptPerCell
                                        let rh = Double(bhCells) * ptPerCell
                                        if rw >= minSide - 0.5 && rh >= minSide - 0.5 && rw <= maxSide + 1.0 && rh <= maxSide + 1.0 {
                                            let aspect = max(rw, rh) / max(1.0, min(rw, rh))
                                            let fill = Double(count) / Double(max(1, bwCells &* bhCells))
                                            if aspect <= 4.0 && fill >= 0.40 {
                                                // Require a sharp RGB color step around the outer perimeter to reject slices of smooth gradients.
                                                let meanR = sumR / count, meanG = sumG / count, meanB = sumB / count
                                                var ringTotal = 0, ringStep = 0
                                                let topRow = minY >= ringOffset ? (minY &- ringOffset) : -1
                                                let botRow = maxY &+ ringOffset < gh ? (maxY &+ ringOffset) : -1
                                                let leftCol = minX >= ringOffset ? (minX &- ringOffset) : -1
                                                let rightCol = maxX &+ ringOffset < gw ? (maxX &+ ringOffset) : -1

                                                if topRow >= 0 {
                                                    let base = topRow &* gw
                                                    var x = minX
                                                    while x <= maxX {
                                                        let i = base &+ x
                                                        ringTotal &+= 1
                                                        if abs(Int(rBuf[i]) &- meanR) &+ abs(Int(gBuf[i]) &- meanG) &+ abs(Int(bBuf[i]) &- meanB) >= 38 {
                                                            ringStep &+= 1
                                                        }
                                                        x &+= 1
                                                    }
                                                }
                                                if botRow >= 0 {
                                                    let base = botRow &* gw
                                                    var x = minX
                                                    while x <= maxX {
                                                        let i = base &+ x
                                                        ringTotal &+= 1
                                                        if abs(Int(rBuf[i]) &- meanR) &+ abs(Int(gBuf[i]) &- meanG) &+ abs(Int(bBuf[i]) &- meanB) >= 38 {
                                                            ringStep &+= 1
                                                        }
                                                        x &+= 1
                                                    }
                                                }
                                                if leftCol >= 0 {
                                                    var y = minY
                                                    while y <= maxY {
                                                        let i = y &* gw &+ leftCol
                                                        ringTotal &+= 1
                                                        if abs(Int(rBuf[i]) &- meanR) &+ abs(Int(gBuf[i]) &- meanG) &+ abs(Int(bBuf[i]) &- meanB) >= 38 {
                                                            ringStep &+= 1
                                                        }
                                                        y &+= 1
                                                    }
                                                }
                                                if rightCol >= 0 {
                                                    var y = minY
                                                    while y <= maxY {
                                                        let i = y &* gw &+ rightCol
                                                        ringTotal &+= 1
                                                        if abs(Int(rBuf[i]) &- meanR) &+ abs(Int(gBuf[i]) &- meanG) &+ abs(Int(bBuf[i]) &- meanB) >= 38 {
                                                            ringStep &+= 1
                                                        }
                                                        y &+= 1
                                                    }
                                                }
                                                if ringTotal > 0 && Double(ringStep) / Double(ringTotal) >= 0.55 {
                                                    out.append(ScreenRect(
                                                        x: image.origin.x + Double(x0 &+ minX &* pxStep) / image.scale,
                                                        y: image.origin.y + Double(y0 &+ minY &* pxStep) / image.scale,
                                                        width: rw,
                                                        height: rh
                                                    ))
                                                }
                                            }
                                        }
                                    }
                                    start &+= 1
                                }
                            }
                        }
                    }
                }
            }
        }

        // Pass 2: Multi-color borderless compact icons (8-connected chromatic foreground isolated on background).
        var visited2 = [UInt8](repeating: 0, count: total)
        mask.withUnsafeBufferPointer { mPBuf in
            visited2.withUnsafeMutableBufferPointer { vMBuf in
                stackBuf.withUnsafeMutableBufferPointer { stkBuf in
                    let mBuf = mPBuf.baseAddress!
                    let vBuf = vMBuf.baseAddress!
                    let stk = stkBuf.baseAddress!
                    var start = 0
                    while start < total {
                        if mBuf[start] == 1 && vBuf[start] == 0 {
                            vBuf[start] = 1
                            var sp = 0
                            stk[sp] = start; sp &+= 1
                            let sy0 = start / gw
                            let sx0 = start &- sy0 &* gw
                            var minX = sx0, maxX = sx0, minY = sy0, maxY = sy0
                            var count = 0
                            while sp > 0 {
                                sp &-= 1
                                let p = stk[sp]
                                let py = p / gw
                                let px = p &- py &* gw
                                count &+= 1
                                if px < minX { minX = px }; if px > maxX { maxX = px }
                                if py < minY { minY = py }; if py > maxY { maxY = py }
                                let hasL = px > 0, hasR = px &+ 1 < gw
                                let hasU = py > 0, hasD = py &+ 1 < gh
                                if hasL {
                                    let q = p &- 1
                                    if mBuf[q] == 1 && vBuf[q] == 0 { vBuf[q] = 1; stk[sp] = q; sp &+= 1 }
                                }
                                if hasR {
                                    let q = p &+ 1
                                    if mBuf[q] == 1 && vBuf[q] == 0 { vBuf[q] = 1; stk[sp] = q; sp &+= 1 }
                                }
                                if hasU {
                                    let up = p &- gw
                                    if mBuf[up] == 1 && vBuf[up] == 0 { vBuf[up] = 1; stk[sp] = up; sp &+= 1 }
                                    if hasL {
                                        let q = up &- 1
                                        if mBuf[q] == 1 && vBuf[q] == 0 { vBuf[q] = 1; stk[sp] = q; sp &+= 1 }
                                    }
                                    if hasR {
                                        let q = up &+ 1
                                        if mBuf[q] == 1 && vBuf[q] == 0 { vBuf[q] = 1; stk[sp] = q; sp &+= 1 }
                                    }
                                }
                                if hasD {
                                    let dn = p &+ gw
                                    if mBuf[dn] == 1 && vBuf[dn] == 0 { vBuf[dn] = 1; stk[sp] = dn; sp &+= 1 }
                                    if hasL {
                                        let q = dn &- 1
                                        if mBuf[q] == 1 && vBuf[q] == 0 { vBuf[q] = 1; stk[sp] = q; sp &+= 1 }
                                    }
                                    if hasR {
                                        let q = dn &+ 1
                                        if mBuf[q] == 1 && vBuf[q] == 0 { vBuf[q] = 1; stk[sp] = q; sp &+= 1 }
                                    }
                                }
                            }

                            let bwCells = maxX &- minX &+ 1
                            let bhCells = maxY &- minY &+ 1
                            let rw = Double(bwCells) * ptPerCell
                            let rh = Double(bhCells) * ptPerCell
                            if rw >= minSide - 0.5 && rh >= minSide - 0.5 && rw <= maxSide + 1.0 && rh <= maxSide + 1.0 {
                                let aspect = max(rw, rh) / max(1.0, min(rw, rh))
                                let fill = Double(count) / Double(max(1, bwCells &* bhCells))
                                if aspect <= 4.0 && fill >= 0.18 {
                                    // Require an isolated background perimeter so noisy canvas artwork does not spam control marks.
                                    var ringTotal = 0, ringBg = 0
                                    let topRow = minY >= ringOffset ? (minY &- ringOffset) : -1
                                    let botRow = maxY &+ ringOffset < gh ? (maxY &+ ringOffset) : -1
                                    let leftCol = minX >= ringOffset ? (minX &- ringOffset) : -1
                                    let rightCol = maxX &+ ringOffset < gw ? (maxX &+ ringOffset) : -1
                                    if topRow >= 0 {
                                        let base = topRow &* gw
                                        var x = minX
                                        while x <= maxX { ringTotal &+= 1; if mBuf[base &+ x] == 0 { ringBg &+= 1 }; x &+= 1 }
                                    }
                                    if botRow >= 0 {
                                        let base = botRow &* gw
                                        var x = minX
                                        while x <= maxX { ringTotal &+= 1; if mBuf[base &+ x] == 0 { ringBg &+= 1 }; x &+= 1 }
                                    }
                                    if leftCol >= 0 {
                                        var y = minY
                                        while y <= maxY { ringTotal &+= 1; if mBuf[y &* gw &+ leftCol] == 0 { ringBg &+= 1 }; y &+= 1 }
                                    }
                                    if rightCol >= 0 {
                                        var y = minY
                                        while y <= maxY { ringTotal &+= 1; if mBuf[y &* gw &+ rightCol] == 0 { ringBg &+= 1 }; y &+= 1 }
                                    }
                                    if ringTotal > 0 && Double(ringBg) / Double(ringTotal) >= 0.60 {
                                        out.append(ScreenRect(
                                            x: image.origin.x + Double(x0 &+ minX &* pxStep) / image.scale,
                                            y: image.origin.y + Double(y0 &+ minY &* pxStep) / image.scale,
                                            width: rw,
                                            height: rh
                                        ))
                                    }
                                }
                            }
                        }
                        start &+= 1
                    }
                }
            }
        }

        return out
    }

    /// Tile-adaptive local gradient fallback for low-contrast dark-mode UIs when Vision contours are sparse.
    /// Computes per-tile mean + 2.0 * stddev gradient threshold instead of a fixed global threshold.
    private static func adaptiveGradientBlobs(_ image: CapturedImage, area: ScreenRect,
                                              minSide: Double, maxSide: Double) -> [ScreenRect] {
        guard let a = area.intersection(image.frame) else { return [] }
        let step = max(1, Int(image.scale.rounded()))
        let x0 = max(0, Int((a.minX - image.origin.x) * image.scale))
        let y0 = max(0, Int((a.minY - image.origin.y) * image.scale))
        let w = min(image.width - x0, Int(a.width * image.scale)) / step
        let h = min(image.height - y0, Int(a.height * image.scale)) / step
        guard w > 4, h > 4 else { return [] }

        var luma = [Float](repeating: 0, count: w * h)
        image.pixels.withUnsafeBufferPointer { px in
            for y in 0..<h {
                for x in 0..<w {
                    let i = ((y0 + y * step) * image.width + (x0 + x * step)) * 4
                    guard i + 2 < px.count else { continue }
                    luma[y * w + x] = 0.299 * Float(px[i]) + 0.587 * Float(px[i + 1]) + 0.114 * Float(px[i + 2])
                }
            }
        }

        var grad = [Float](repeating: 0, count: w * h)
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let gx = luma[y * w + x + 1] - luma[y * w + x - 1]
                let gy = luma[(y + 1) * w + x] - luma[(y - 1) * w + x]
                grad[y * w + x] = abs(gx) + abs(gy)
            }
        }

        // Tile-local adaptive thresholding (64×64 pt tiles): catches dark-on-dark Δluma ~14–20 icons cleanly.
        let tileSize = 64
        var edge = [Bool](repeating: false, count: w * h)
        for ty in stride(from: 0, to: h, by: tileSize) {
            let yEnd = min(h - 1, ty + tileSize)
            for tx in stride(from: 0, to: w, by: tileSize) {
                let xEnd = min(w - 1, tx + tileSize)
                var sum: Float = 0, sumSq: Float = 0, cnt: Float = 0
                for y in max(1, ty)..<yEnd {
                    for x in max(1, tx)..<xEnd {
                        let g = grad[y * w + x]
                        sum += g
                        sumSq += g * g
                        cnt += 1
                    }
                }
                guard cnt > 0 else { continue }
                let mean = sum / cnt
                let variance = max(0, sumSq / cnt - mean * mean)
                let thresh = max(14.0, mean + 2.0 * variance.squareRoot())
                for y in max(1, ty)..<yEnd {
                    for x in max(1, tx)..<xEnd where grad[y * w + x] > thresh {
                        edge[y * w + x] = true
                    }
                }
            }
        }

        var label = [Int32](repeating: 0, count: w * h)
        var next: Int32 = 0
        var boxes: [(Int, Int, Int, Int, Int)] = []
        var stack: [Int] = []
        for start in 0..<(w * h) where edge[start] && label[start] == 0 {
            next += 1
            label[start] = next
            stack.append(start)
            var minX = w, minY = h, maxX = 0, maxY = 0, count = 0
            while let p = stack.popLast() {
                let px = p % w, py = p / w
                count += 1
                minX = min(minX, px); maxX = max(maxX, px); minY = min(minY, py); maxY = max(maxY, py)
                for dy in -2...2 {
                    for dx in -2...2 {
                        let nx = px + dx, ny = py + dy
                        guard nx >= 0, ny >= 0, nx < w, ny < h else { continue }
                        let q = ny * w + nx
                        if edge[q] && label[q] == 0 { label[q] = next; stack.append(q) }
                    }
                }
            }
            boxes.append((minX, minY, maxX, maxY, count))
        }
        let ptPerCell = Double(step) / image.scale
        return boxes.compactMap { b in
            let rw = Double(b.2 - b.0 + 1) * ptPerCell, rh = Double(b.3 - b.1 + 1) * ptPerCell
            guard rw >= minSide, rh >= minSide, rw <= maxSide, rh <= maxSide, b.4 >= 8 else { return nil }
            return ScreenRect(x: a.minX + Double(b.0) * ptPerCell - 1, y: a.minY + Double(b.1) * ptPerCell - 1, width: rw + 2, height: rh + 2)
        }
    }

}
