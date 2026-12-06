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

    /// Estimates median luma (`0...255`) by sampling an 8×8 grid of pixels (<0.1 ms, zero full-frame copy).
    /// Guides primary contour polarity (`detectsDarkOnLight = medianLuma >= 128`) so light UIs do not hit Vision's
    /// O(N²) inverted-polygon autotrace cliff.
    static func estimateMedianLuma(_ cg: CGImage) -> UInt8 {
        let w = cg.width, h = cg.height
        guard w > 0, h > 0 else { return 128 }
        var samples: [UInt8] = []
        samples.reserveCapacity(64)
        if cg.bitsPerPixel == 32, cg.bitsPerComponent == 8,
           let data = cg.dataProvider?.data, let ptr = CFDataGetBytePtr(data) {
            let bpr = cg.bytesPerRow
            let little = cg.bitmapInfo.contains(.byteOrder32Little)
            let alpha = cg.alphaInfo
            let alphaFirst = alpha == .premultipliedFirst || alpha == .first || alpha == .noneSkipFirst
            let rOff: Int, gOff: Int, bOff: Int
            switch (little, alphaFirst) {
            case (true, true): (rOff, gOff, bOff) = (2, 1, 0)    // BGRA
            case (false, true): (rOff, gOff, bOff) = (1, 2, 3)   // ARGB
            case (true, false): (rOff, gOff, bOff) = (3, 2, 1)   // ABGR
            case (false, false): (rOff, gOff, bOff) = (0, 1, 2)  // RGBA
            }
            let len = CFDataGetLength(data)
            for gy in 0..<8 {
                let y = min(h - 1, (gy * 2 + 1) * h / 16)
                for gx in 0..<8 {
                    let x = min(w - 1, (gx * 2 + 1) * w / 16)
                    let idx = y * bpr + x * 4
                    guard idx + 3 < len else { continue }
                    let l = 0.299 * Double(ptr[idx + rOff]) + 0.587 * Double(ptr[idx + gOff]) + 0.114 * Double(ptr[idx + bOff])
                    samples.append(UInt8(min(255, max(0, Int(l.rounded())))))
                }
            }
        }
        if samples.isEmpty {
            var buf = [UInt8](repeating: 128, count: 8 * 8 * 4)
            buf.withUnsafeMutableBytes { raw in
                if let ctx = CGContext(data: raw.baseAddress, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                       bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
                    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 8, height: 8))
                }
            }
            for i in stride(from: 0, to: buf.count, by: 4) {
                let l = 0.299 * Double(buf[i]) + 0.587 * Double(buf[i + 1]) + 0.114 * Double(buf[i + 2])
                samples.append(UInt8(min(255, max(0, Int(l.rounded())))))
            }
        }
        samples.sort()
        return samples[samples.count / 2]
    }

    /// Builds a lightweight 1×-scale RGBA8 proxy for 16×16 luma patch sampling (avoiding a 28 MB Retina copy).
    private static func patchProxyImage(from cg: CGImage, origin: ScreenPoint, scale: Double) -> CapturedImage {
        if scale <= 1.25 || max(cg.width, cg.height) <= 1280 {
            return Capture.pixels(from: cg, origin: origin, scale: scale)
        }
        let targetScale = 1.0
        let f = targetScale / scale
        let w = max(1, Int((Double(cg.width) * f).rounded()))
        let h = max(1, Int((Double(cg.height) * f).rounded()))
        var buf = [UInt8](repeating: 255, count: w * h * 4)
        buf.withUnsafeMutableBytes { raw in
            if let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) {
                ctx.interpolationQuality = .low
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        buf.withUnsafeMutableBufferPointer { bBuf in
            let ptr = bBuf.baseAddress!
            let cnt = bBuf.count
            var i = 3
            while i < cnt {
                ptr[i] = 255
                i &+= 4
            }
        }
        return CapturedImage(width: w, height: h, pixels: buf, origin: origin, scale: Double(w) / (Double(cg.width) / scale))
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
        let native = try await Capture.windowCGImage(pid: pid, windowId: windowId,
                                                     maxSide: isCropped ? nil : 1440,
                                                     normalizedRect: normalizedRect)
        let capturedHostTime = WindowPulse.hostTimeNs()
        let epoch: UInt64?
        if let wid = native.windowId {
            epoch = await WindowStreamPool.shared.epoch(for: wid)
        } else {
            epoch = nil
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
            capturedHostTime: capturedHostTime,
            epoch: epoch
        )
    }

    /// Pure perception core operating directly on a `CGImage` (shared by live SCK captures and synthetic unit tests).
    static func perceive(cgImage cg: CGImage, origin: ScreenPoint, scale: Double,
                         windowId: UInt32? = nil, windowFrame winRect: ScreenRect,
                         isCropped: Bool = false, axFrames: [ScreenRect] = [], limit: Int = 60,
                         capturedHostTime: UInt64 = 0, epoch: UInt64? = nil) async throws -> VisualScene {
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

            let patch = VisualMark.patch16x16(from: rgbaImage, rect: r, borderPt: 4)
            let ocrLabel = bestOCRText(for: r, in: textBoxes)
            let panelContext = panelTexts
                .filter { $0.rect.contains(r.center) }
                .min { $0.rect.area < $1.rect.area }?.text

            marks.append(VisualMark(
                ref: MarkCounter.shared.next(),
                windowId: windowId,
                windowFrame: winRect,
                normalizedRect: normRect,
                patchHash: patch,
                observedHostTime: capturedHostTime,
                observedEpoch: epoch,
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
            capturedHostTime: capturedHostTime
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

    /// Composites optional parent-window fractional coordinate grid (10% major / 5% minor ticks), hybrid
    /// Set-of-Marks (`[m#]` red visual marks + `[e#]` amber unlabeled AX controls with anti-overlap badge nudging),
    /// and/or a magenta `CanvasFrame`-calibrated sheet border + `0..1000 × 0..H` ruler grid directly in CoreGraphics.
    static func renderOverlay(_ image: CapturedImage, overlay: VisualOverlay, marks: [VisualMark],
                              normalizedRegion: ScreenRect?, canvasFrame: CanvasFrame? = nil,
                              unlabeledElements: [UIElement] = []) -> CapturedImage {
        guard overlay != .none, image.width > 0, image.height > 0, image.scale > 0,
              let baseCG = Capture.cgImage(image, opaque: true) else { return image }

        let w = image.width, h = image.height
        var out = [UInt8](repeating: 0, count: w * h * 4)
        let drew: Bool = out.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }

            ctx.interpolationQuality = .high
            ctx.draw(baseCG, in: CGRect(x: 0, y: 0, width: w, height: h))

            let s = max(1.0, image.scale)
            let isCanvasOverlay = overlay == .canvas || overlay == .canvasAndGrid
            let drawWindowGrid = overlay == .grid || overlay == .gridAndMarks || (isCanvasOverlay && canvasFrame == nil)
            let drawMarks = overlay == .marks || overlay == .gridAndMarks
            let reg = normalizedRegion ?? ScreenRect(x: 0, y: 0, width: 1, height: 1)
            let regW = max(1e-6, reg.width)
            let regH = max(1e-6, reg.height)

            if drawWindowGrid {
                let gridFont = CTFontCreateWithName("Helvetica-Bold" as CFString, max(10, 8.5 * s), nil)

                // Draw 5% minor lines and 10% major lines in parent-window fractional coordinates (0.05..0.95).
                for step in 1..<20 {
                    let frac = Double(step) * 0.05
                    let isMajor = (step % 2 == 0)

                    // Vertical grid line at window-fraction `frac`.
                    if frac > reg.minX + 1e-4 && frac < reg.maxX - 1e-4 {
                        let px = ((frac - reg.minX) / regW) * Double(w)
                        ctx.setStrokeColor(CGColor(red: 0.1, green: 0.85, blue: 1.0, alpha: isMajor ? 0.38 : 0.15))
                        ctx.setLineWidth(isMajor ? max(1.0, 0.75 * s) : max(0.5, 0.4 * s))
                        ctx.move(to: CGPoint(x: px, y: 0))
                        ctx.addLine(to: CGPoint(x: px, y: Double(h)))
                        ctx.strokePath()
                        if isMajor {
                            let label = String(format: "%.1f", frac)
                            drawBadge(label, at: CGPoint(x: px + 2, y: Double(h) - 14 * s), font: gridFont,
                                      bg: CGColor(red: 0.05, green: 0.15, blue: 0.25, alpha: 0.82),
                                      fg: CGColor(red: 0.85, green: 0.98, blue: 1.0, alpha: 1.0),
                                      in: ctx, bounds: CGSize(width: w, height: h))
                        }
                    }

                    // Horizontal grid line at window-fraction `frac` (0 = top, 1 = bottom).
                    if frac > reg.minY + 1e-4 && frac < reg.maxY - 1e-4 {
                        let pyTopDown = ((frac - reg.minY) / regH) * Double(h)
                        let pyCG = Double(h) - pyTopDown
                        ctx.setStrokeColor(CGColor(red: 0.1, green: 0.85, blue: 1.0, alpha: isMajor ? 0.38 : 0.15))
                        ctx.setLineWidth(isMajor ? max(1.0, 0.75 * s) : max(0.5, 0.4 * s))
                        ctx.move(to: CGPoint(x: 0, y: pyCG))
                        ctx.addLine(to: CGPoint(x: Double(w), y: pyCG))
                        ctx.strokePath()
                        if isMajor {
                            let label = String(format: "%.1f", frac)
                            drawBadge(label, at: CGPoint(x: 3 * s, y: pyCG + 2), font: gridFont,
                                      bg: CGColor(red: 0.05, green: 0.15, blue: 0.25, alpha: 0.82),
                                      fg: CGColor(red: 0.85, green: 0.98, blue: 1.0, alpha: 1.0),
                                      in: ctx, bounds: CGSize(width: w, height: h))
                        }
                    }
                }
            }

            if isCanvasOverlay, let cf = canvasFrame {
                let nr = cf.normalizedRect
                let sx0 = ((nr.minX - reg.minX) / regW) * Double(w)
                let sx1 = ((nr.maxX - reg.minX) / regW) * Double(w)
                let sy0Top = ((nr.minY - reg.minY) / regH) * Double(h)
                let sy1Top = ((nr.maxY - reg.minY) / regH) * Double(h)
                let yBottomCG = Double(h) - sy1Top
                let yTopCG = Double(h) - sy0Top
                let sheetW = sx1 - sx0
                let sheetH = yTopCG - yBottomCG

                if sheetW > 4 && sheetH > 4 {
                    let sheetCG = CGRect(x: sx0, y: yBottomCG, width: sheetW, height: sheetH)
                    let magenta = CGColor(red: 1.0, green: 0.12, blue: 0.78, alpha: 0.92)
                    let badgeBg = CGColor(red: 0.28, green: 0.04, blue: 0.22, alpha: 0.86)
                    let badgeFg = CGColor(red: 1.0, green: 0.90, blue: 0.98, alpha: 1.0)
                    let rulerFont = CTFontCreateWithName("Helvetica-Bold" as CFString, max(9.5, 8.0 * s), nil)
                    let unitsW = max(1, cf.unitsWidth)
                    let unitsH = max(1, cf.unitsHeight)
                    let fullGrid = (overlay == .canvasAndGrid)
                    let tickLen = max(6.0, 6.0 * s)

                    ctx.saveGState()
                    ctx.clip(to: sheetCG)

                    // Vertical ruler ticks & grid lines in `0...unitsWidth` canvas units.
                    let xStep = 50
                    var u = xStep
                    while u < unitsW {
                        let frac = Double(u) / Double(unitsW)
                        let px = sx0 + frac * sheetW
                        if px >= 0 && px <= Double(w) {
                            let isMajor = (u % 100 == 0)
                            if fullGrid {
                                ctx.setStrokeColor(CGColor(red: 1.0, green: 0.22, blue: 0.80, alpha: isMajor ? 0.36 : 0.14))
                                ctx.setLineWidth(isMajor ? max(1.0, 0.75 * s) : max(0.5, 0.4 * s))
                                ctx.move(to: CGPoint(x: px, y: yBottomCG))
                                ctx.addLine(to: CGPoint(x: px, y: yTopCG))
                                ctx.strokePath()
                            } else {
                                if u % 200 == 0 {
                                    ctx.setStrokeColor(CGColor(red: 1.0, green: 0.22, blue: 0.80, alpha: 0.18))
                                    ctx.setLineWidth(max(0.75, 0.55 * s))
                                    ctx.move(to: CGPoint(x: px, y: yBottomCG))
                                    ctx.addLine(to: CGPoint(x: px, y: yTopCG))
                                    ctx.strokePath()
                                }
                                ctx.setStrokeColor(magenta)
                                ctx.setLineWidth(isMajor ? max(1.2, 0.85 * s) : max(0.7, 0.5 * s))
                                let len = isMajor ? tickLen : tickLen * 0.55
                                ctx.move(to: CGPoint(x: px, y: yTopCG))
                                ctx.addLine(to: CGPoint(x: px, y: yTopCG - len))
                                ctx.strokePath()
                            }
                            if isMajor && px > sx0 + 24 && px < sx1 - 24 {
                                let labelY = min(Double(h) - 14 * s, yTopCG - 14 * s)
                                drawBadge("\(u)", at: CGPoint(x: px + 2, y: labelY), font: rulerFont,
                                          bg: badgeBg, fg: badgeFg, in: ctx, bounds: CGSize(width: w, height: h))
                            }
                        }
                        u += xStep
                    }

                    // Horizontal ruler ticks & grid lines in `0...unitsHeight` canvas units (0 = top).
                    let yStep = 50
                    var v = yStep
                    while v < unitsH {
                        let frac = Double(v) / Double(unitsH)
                        let pyCG = yTopCG - frac * sheetH
                        if pyCG >= 0 && pyCG <= Double(h) {
                            let isMajor = (v % 100 == 0)
                            if fullGrid {
                                ctx.setStrokeColor(CGColor(red: 1.0, green: 0.22, blue: 0.80, alpha: isMajor ? 0.36 : 0.14))
                                ctx.setLineWidth(isMajor ? max(1.0, 0.75 * s) : max(0.5, 0.4 * s))
                                ctx.move(to: CGPoint(x: sx0, y: pyCG))
                                ctx.addLine(to: CGPoint(x: sx1, y: pyCG))
                                ctx.strokePath()
                            } else {
                                if v % 200 == 0 {
                                    ctx.setStrokeColor(CGColor(red: 1.0, green: 0.22, blue: 0.80, alpha: 0.18))
                                    ctx.setLineWidth(max(0.75, 0.55 * s))
                                    ctx.move(to: CGPoint(x: sx0, y: pyCG))
                                    ctx.addLine(to: CGPoint(x: sx1, y: pyCG))
                                    ctx.strokePath()
                                }
                                ctx.setStrokeColor(magenta)
                                ctx.setLineWidth(isMajor ? max(1.2, 0.85 * s) : max(0.7, 0.5 * s))
                                let len = isMajor ? tickLen : tickLen * 0.55
                                ctx.move(to: CGPoint(x: sx0, y: pyCG))
                                ctx.addLine(to: CGPoint(x: sx0 + len, y: pyCG))
                                ctx.strokePath()
                            }
                            if isMajor && pyCG > yBottomCG + 18 && pyCG < yTopCG - 18 {
                                let labelX = max(2.0, sx0 + 3 * s)
                                drawBadge("\(v)", at: CGPoint(x: labelX, y: pyCG + 2), font: rulerFont,
                                          bg: badgeBg, fg: badgeFg, in: ctx, bounds: CGSize(width: w, height: h))
                            }
                        }
                        v += yStep
                    }

                    ctx.restoreGState()

                    // Crisp magenta sheet frame outline + corner tag (`0,0` / `W×H`).
                    ctx.setStrokeColor(magenta)
                    ctx.setLineWidth(max(2.0, 1.2 * s))
                    ctx.stroke(sheetCG)
                    let tag = "canvas \(unitsW)x\(unitsH)"
                    drawBadge(tag, at: CGPoint(x: max(2.0, sx0 + 2), y: min(Double(h) - 16 * s, yTopCG + 2)),
                              font: rulerFont, bg: magenta, fg: CGColor(red: 1, green: 1, blue: 1, alpha: 1),
                              in: ctx, bounds: CGSize(width: w, height: h))
                }
            }

            if drawMarks && (!marks.isEmpty || !unlabeledElements.isEmpty) {
                struct OverlayBadgeItem {
                    var text: String
                    var boxCG: CGRect
                    var anchorCG: CGRect
                    var outlineColor: CGColor
                    var badgeBg: CGColor
                    var badgeFg: CGColor
                    var badgeBorder: CGColor?
                    var sortY: Double
                    var sortX: Double
                }

                let badgeScale = min(2.5, s)
                let markFont = CTFontCreateWithName("Helvetica-Bold" as CFString, max(11, 8.5 * badgeScale), nil)
                let redColor = CGColor(red: 1.0, green: 0.18, blue: 0.22, alpha: 0.95)
                let white = CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
                let amberOutline = CGColor(red: 0.98, green: 0.70, blue: 0.06, alpha: 0.96)
                let amberBg = CGColor(red: 0.99, green: 0.75, blue: 0.08, alpha: 0.96)
                let amberFg = CGColor(red: 0.08, green: 0.05, blue: 0.01, alpha: 1.0)
                let amberBorder = CGColor(red: 0.36, green: 0.22, blue: 0.0, alpha: 0.92)

                let imgFrame = image.frame
                let bounds = CGSize(width: w, height: h)
                let boundsRect = CGRect(origin: .zero, size: bounds)
                var items: [OverlayBadgeItem] = []
                items.reserveCapacity(marks.count + unlabeledElements.count)

                for el in unlabeledElements {
                    guard !el.ref.isEmpty, let screenR = el.frame, screenR.width > 0, screenR.height > 0 else { continue }
                    guard let hit = screenR.intersection(imgFrame), hit.width > 0, hit.height > 0 else { continue }
                    let rx = (screenR.minX - image.origin.x) * image.scale
                    let ryCG = Double(h) - (screenR.maxY - image.origin.y) * image.scale
                    let rw = screenR.width * image.scale
                    let rh = screenR.height * image.scale
                    let cgRect = CGRect(x: rx, y: ryCG, width: rw, height: rh)
                    let visibleCG = cgRect.intersection(boundsRect)
                    guard !visibleCG.isNull, visibleCG.width >= 1, visibleCG.height >= 1 else { continue }
                    items.append(OverlayBadgeItem(
                        text: el.ref,
                        boxCG: cgRect,
                        anchorCG: visibleCG,
                        outlineColor: amberOutline,
                        badgeBg: amberBg,
                        badgeFg: amberFg,
                        badgeBorder: amberBorder,
                        sortY: hit.minY,
                        sortX: hit.minX
                    ))
                }

                for m in marks {
                    let screenR = ScreenRect(
                        x: m.windowFrame.x + m.normalizedRect.x * m.windowFrame.width,
                        y: m.windowFrame.y + m.normalizedRect.y * m.windowFrame.height,
                        width: m.normalizedRect.width * m.windowFrame.width,
                        height: m.normalizedRect.height * m.windowFrame.height
                    )
                    guard let hit = screenR.intersection(imgFrame), hit.width > 0, hit.height > 0 else { continue }
                    let rx = (screenR.minX - image.origin.x) * image.scale
                    let ryCG = Double(h) - (screenR.maxY - image.origin.y) * image.scale
                    let rw = screenR.width * image.scale
                    let rh = screenR.height * image.scale
                    let cgRect = CGRect(x: rx, y: ryCG, width: rw, height: rh)
                    let visibleCG = cgRect.intersection(boundsRect)
                    guard !visibleCG.isNull, visibleCG.width >= 1, visibleCG.height >= 1 else { continue }
                    items.append(OverlayBadgeItem(
                        text: m.ref,
                        boxCG: cgRect,
                        anchorCG: visibleCG,
                        outlineColor: redColor,
                        badgeBg: redColor,
                        badgeFg: white,
                        badgeBorder: nil,
                        sortY: hit.minY,
                        sortX: hit.minX
                    ))
                }

                items.sort { a, b in
                    let ra = Int((a.sortY / 8.0).rounded(.down))
                    let rb = Int((b.sortY / 8.0).rounded(.down))
                    if ra != rb { return ra < rb }
                    if a.sortX != b.sortX { return a.sortX < b.sortX }
                    if a.sortY != b.sortY { return a.sortY < b.sortY }
                    return a.text < b.text
                }

                // Draw all box outlines first so pill badges placed on top remain unobstructed.
                let lineW = max(1.5, 0.9 * badgeScale)
                for item in items {
                    ctx.setStrokeColor(item.outlineColor)
                    ctx.setLineWidth(lineW)
                    ctx.stroke(item.boxCG)
                }

                var placedBadges: [CGRect] = []
                placedBadges.reserveCapacity(items.count)
                for item in items {
                    let rect = drawPillBadge(
                        item.text, anchor: item.anchorCG, font: markFont,
                        bg: item.badgeBg, fg: item.badgeFg, border: item.badgeBorder,
                        leaderColor: item.outlineColor, in: ctx, bounds: bounds, placed: placedBadges
                    )
                    placedBadges.append(rect)
                }
            }

            // Force opaque alpha byte = 255 for straight-alpha RGBA8 consistency.
            for i in stride(from: 3, to: raw.count, by: 4) { raw[i] = 255 }
            return true
        }
        guard drew else { return image }
        return CapturedImage(width: w, height: h, pixels: out, origin: image.origin, scale: image.scale)
    }

    /// Selects a clamped, non-overlapping (or minimum-overlap) badge rect around `anchor` within `bounds`.
    static func placeBadgeRect(size: CGSize, anchor: CGRect, bounds: CGSize, placed: [CGRect]) -> CGRect {
        let bw = min(size.width, bounds.width)
        let bh = min(size.height, bounds.height)
        let maxX = max(0, bounds.width - bw)
        let maxY = max(0, bounds.height - bh)
        func clamped(_ x: CGFloat, _ y: CGFloat) -> CGRect {
            CGRect(x: max(0, min(maxX, x)), y: max(0, min(maxY, y)), width: bw, height: bh)
        }

        let gap: CGFloat = 1.5
        let stepY = bh + 2.0
        let stepX = max(8.0, bw * 0.55)

        let candidates: [CGPoint] = [
            CGPoint(x: anchor.minX, y: anchor.maxY + gap),
            CGPoint(x: anchor.minX, y: anchor.minY - bh - gap),
            CGPoint(x: anchor.maxX - bw, y: anchor.maxY + gap),
            CGPoint(x: anchor.maxX - bw, y: anchor.minY - bh - gap),
            CGPoint(x: anchor.midX - bw * 0.5, y: anchor.maxY + gap),
            CGPoint(x: anchor.midX - bw * 0.5, y: anchor.minY - bh - gap),
            CGPoint(x: anchor.minX, y: anchor.maxY + gap + stepY),
            CGPoint(x: anchor.minX, y: anchor.minY - bh - gap - stepY),
            CGPoint(x: anchor.maxX + gap, y: anchor.midY - bh * 0.5),
            CGPoint(x: anchor.minX - bw - gap, y: anchor.midY - bh * 0.5),
            CGPoint(x: anchor.minX + stepX, y: anchor.maxY + gap + stepY),
            CGPoint(x: anchor.minX - stepX, y: anchor.maxY + gap + stepY),
            CGPoint(x: anchor.minX + stepX, y: anchor.minY - bh - gap - stepY),
            CGPoint(x: anchor.minX - stepX, y: anchor.minY - bh - gap - stepY),
            CGPoint(x: anchor.minX, y: anchor.maxY + gap + stepY * 2),
            CGPoint(x: anchor.minX, y: anchor.minY - bh - gap - stepY * 2),
            CGPoint(x: anchor.minX, y: anchor.maxY - bh),
            CGPoint(x: anchor.minX, y: anchor.minY),
        ]

        var bestRect = clamped(anchor.minX, anchor.maxY + gap)
        var bestOverlap = CGFloat.greatestFiniteMagnitude
        for pt in candidates {
            let rect = clamped(pt.x, pt.y)
            let padded = rect.insetBy(dx: -1.0, dy: -1.0)
            var overlap: CGFloat = 0
            for other in placed {
                let inter = padded.intersection(other)
                if !inter.isNull && !inter.isEmpty {
                    overlap += inter.width * inter.height
                }
            }
            if overlap == 0 {
                return rect
            }
            if overlap < bestOverlap {
                bestOverlap = overlap
                bestRect = rect
            }
        }
        return bestRect
    }

    private static func drawPillBadge(_ text: String, anchor: CGRect, font: CTFont,
                                      bg: CGColor, fg: CGColor, border: CGColor?, leaderColor: CGColor,
                                      in ctx: CGContext, bounds: CGSize, placed: [CGRect]) -> CGRect {
        let attr = NSAttributedString(
            string: text,
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): fg,
            ]
        )
        let line = CTLineCreateWithAttributedString(attr as CFAttributedString)
        let tb = CTLineGetBoundsWithOptions(line, [])
        let padX: CGFloat = 3.5
        let padY: CGFloat = 1.5
        let size = CGSize(width: tb.width + padX * 2, height: tb.height + padY * 2)
        let tag = placeBadgeRect(size: size, anchor: anchor, bounds: bounds, placed: placed)

        // Draw a crisp 1 px leader line if collision avoidance nudged the pill away from its box.
        let vGap = max(0, max(tag.minY - anchor.maxY, anchor.minY - tag.maxY))
        let hGap = max(0, max(tag.minX - anchor.maxX, anchor.minX - tag.maxX))
        if vGap > 4.0 || hGap > 4.0 {
            let startX = max(tag.minX, min(tag.maxX, anchor.midX))
            let startY = max(tag.minY, min(tag.maxY, anchor.midY))
            let endX = max(anchor.minX, min(anchor.maxX, startX))
            let endY = max(anchor.minY, min(anchor.maxY, startY))
            ctx.setStrokeColor(leaderColor)
            ctx.setLineWidth(1.0)
            ctx.move(to: CGPoint(x: startX, y: startY))
            ctx.addLine(to: CGPoint(x: endX, y: endY))
            ctx.strokePath()
        }

        let radius = min(3.5, min(tag.width, tag.height) * 0.35)
        let pill = CGPath(roundedRect: tag, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.addPath(pill)
        ctx.setFillColor(bg)
        ctx.fillPath()
        if let border {
            ctx.addPath(pill)
            ctx.setStrokeColor(border)
            ctx.setLineWidth(0.9)
            ctx.strokePath()
        }
        ctx.textPosition = CGPoint(x: tag.minX + padX - tb.minX, y: tag.minY + padY - tb.minY)
        CTLineDraw(line, ctx)
        return tag
    }

    private static func drawBadge(_ text: String, at origin: CGPoint, font: CTFont,
                                  bg: CGColor, fg: CGColor, in ctx: CGContext, bounds: CGSize) {
        let attr = NSAttributedString(
            string: text,
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): fg,
            ]
        )
        let line = CTLineCreateWithAttributedString(attr as CFAttributedString)
        let tb = CTLineGetBoundsWithOptions(line, [])
        let padX: CGFloat = 3.0
        let padY: CGFloat = 1.5
        let bw = min(tb.width + padX * 2, bounds.width)
        let bh = min(tb.height + padY * 2, bounds.height)
        let clampedX = max(0, min(max(0, bounds.width - bw), origin.x))
        let clampedY = max(0, min(max(0, bounds.height - bh), origin.y))
        let tag = CGRect(x: clampedX, y: clampedY, width: bw, height: bh)
        ctx.setFillColor(bg)
        ctx.fill(tag)
        ctx.textPosition = CGPoint(x: tag.minX + padX - tb.minX, y: tag.minY + padY - tb.minY)
        CTLineDraw(line, ctx)
    }

    // MARK: - Native Apple Silicon Canvas Geometry (`CanvasScene`)

    /// General-purpose native visual geometry analysis for any drawing, diagram, or viewport window (~35–55 ms):
    /// detects the primary canvas viewport (`VNDetectRectanglesRequest`), dominant background color, ink bounds,
    /// largest unobstructed blank `openSpaces` (128×128 grid maximal rectangles), and closed regions with simplified
    /// polygons + guaranteed interior seed points (`VNDetectContoursRequest` + `polygonApproximation`).
    static func analyzeCanvas(pid: pid_t, windowId: UInt32?, normalizedRect: ScreenRect?,
                              axFrames: [ScreenRect] = [], limit: Int = 24) async throws -> CanvasScene {
        let start = DispatchTime.now()
        let native = try await Capture.windowCGImage(
            pid: pid, windowId: windowId,
            maxSide: normalizedRect == nil ? 1280 : 1024,
            normalizedRect: normalizedRect
        )
        let winRect = ScreenRect(
            x: Double(native.windowFrame.minX), y: Double(native.windowFrame.minY),
            width: Double(native.windowFrame.width), height: Double(native.windowFrame.height)
        )
        var scene = try analyzeCanvas(
            cgImage: native.cgImage,
            captureFrame: native.frame,
            windowId: native.windowId,
            windowFrame: winRect,
            normalizedRect: normalizedRect,
            axFrames: axFrames,
            limit: limit
        )
        scene.durationMs = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        return scene
    }

    /// Pure deterministic core of `analyzeCanvas` operating directly on a `CGImage` (also used in synthetic unit tests).
    static func analyzeCanvas(cgImage cg: CGImage, captureFrame: ScreenRect, windowId: UInt32?,
                              windowFrame winRect: ScreenRect, normalizedRect: ScreenRect?,
                              axFrames: [ScreenRect] = [], limit: Int = 24) throws -> CanvasScene {
        let start = DispatchTime.now()
        let safeWinW = max(1.0, winRect.width)
        let safeWinH = max(1.0, winRect.height)
        let capNorm = ScreenRect(
            x: max(0.0, min(1.0, (captureFrame.x - winRect.x) / safeWinW)),
            y: max(0.0, min(1.0, (captureFrame.y - winRect.y) / safeWinH)),
            width: max(0.001, min(1.0, captureFrame.width / safeWinW)),
            height: max(0.001, min(1.0, captureFrame.height / safeWinH))
        )

        // 1. Detect main canvas viewport in `cg`-local normalized coords (`0..1`), then map to window-normalized `0..1`.
        let localViewport: ScreenRect
        if normalizedRect != nil {
            localViewport = ScreenRect(x: 0, y: 0, width: 1, height: 1)
        } else {
            localViewport = detectViewport(in: cg, captureFrame: captureFrame, axFrames: axFrames)
        }
        let windowViewport = ScreenRect(
            x: capNorm.x + localViewport.x * capNorm.width,
            y: capNorm.y + localViewport.y * capNorm.height,
            width: max(0.001, localViewport.width * capNorm.width),
            height: max(0.001, localViewport.height * capNorm.height)
        )

        // 2. Zero-copy crop `cg` to `localViewport` (in top-down pixel coordinates).
        let cropX = max(0, min(cg.width - 1, Int((localViewport.x * Double(cg.width)).rounded())))
        let cropY = max(0, min(cg.height - 1, Int((localViewport.y * Double(cg.height)).rounded())))
        let cropW = max(1, min(cg.width - cropX, Int((localViewport.width * Double(cg.width)).rounded())))
        let cropH = max(1, min(cg.height - cropY, Int((localViewport.height * Double(cg.height)).rounded())))
        let viewportCG = cg.cropping(to: CGRect(x: cropX, y: cropY, width: cropW, height: cropH)) ?? cg

        // 3. Downsample viewport into a 128×128 RGBA8 grid (~1 ms) for dominant background, inkBounds & openSpaces.
        let gridSize = 128
        let gridRGBA = downsampleRGBA(viewportCG, width: gridSize, height: gridSize)
        let bg = dominantBackgroundRGB(gridRGBA, width: gridSize, height: gridSize)
        let bgHex = hexRGB(bg.r, bg.g, bg.b)
        let bgLuma = 0.299 * Double(bg.r) + 0.587 * Double(bg.g) + 0.114 * Double(bg.b)

        var isInk = [Bool](repeating: false, count: gridSize * gridSize)
        var minIX = gridSize, minIY = gridSize, maxIX = -1, maxIY = -1
        var inkCount = 0
        for y in 0..<gridSize {
            for x in 0..<gridSize {
                let idx = (y * gridSize + x) * 4
                let dr = abs(Int(gridRGBA[idx]) - Int(bg.r))
                let dg = abs(Int(gridRGBA[idx + 1]) - Int(bg.g))
                let db = abs(Int(gridRGBA[idx + 2]) - Int(bg.b))
                if dr + dg + db > 28 {
                    isInk[y * gridSize + x] = true
                    inkCount += 1
                    if x < minIX { minIX = x }
                    if y < minIY { minIY = y }
                    if x > maxIX { maxIX = x }
                    if y > maxIY { maxIY = y }
                }
            }
        }

        let inkBounds: ScreenRect?
        if inkCount >= 4 && maxIX >= minIX && maxIY >= minIY {
            let ix0 = Double(minIX) / Double(gridSize)
            let iy0 = Double(minIY) / Double(gridSize)
            let iw = Double(maxIX - minIX + 1) / Double(gridSize)
            let ih = Double(maxIY - minIY + 1) / Double(gridSize)
            inkBounds = ScreenRect(
                x: windowViewport.x + ix0 * windowViewport.width,
                y: windowViewport.y + iy0 * windowViewport.height,
                width: iw * windowViewport.width,
                height: ih * windowViewport.height
            )
        } else {
            inkBounds = nil
        }

        let localOpen = findOpenSpaces(isInk: isInk, width: gridSize, height: gridSize, maxCount: 3)
        let openSpaces = localOpen.map { r in
            ScreenRect(
                x: windowViewport.x + r.x * windowViewport.width,
                y: windowViewport.y + r.y * windowViewport.height,
                width: r.width * windowViewport.width,
                height: r.height * windowViewport.height
            )
        }

        // 4. Native Vision contour extraction + polygon approximation on the cropped viewport (~15–25 ms).
        let contourReq = VNDetectContoursRequest()
        contourReq.contrastAdjustment = 1.5
        contourReq.detectsDarkOnLight = bgLuma >= 128
        contourReq.maximumImageDimension = 512
        try VNImageRequestHandler(cgImage: viewportCG, options: [:]).perform([contourReq])

        struct RawRegion {
            var bounds: ScreenRect
            var areaFraction: Double
            var seed: ScreenPoint
            var avgRGB: String
            var vertices: [ScreenPoint]
        }

        var rawRegions: [RawRegion] = []
        func visit(_ contours: [VNContour], depth: Int) {
            guard depth <= 2 else { return }
            for contour in contours {
                let approx = (try? contour.polygonApproximation(epsilon: 0.005)) ?? contour
                let pts = approx.normalizedPoints
                if pts.count >= 3 {
                    // Convert Vision bottom-left viewport coords -> top-down viewport coords [0..1].
                    var vpPoly: [ScreenPoint] = []
                    vpPoly.reserveCapacity(pts.count)
                    var minX = 1.0, minY = 1.0, maxX = 0.0, maxY = 0.0
                    for p in pts {
                        let vx = max(0.0, min(1.0, Double(p.x)))
                        let vy = max(0.0, min(1.0, 1.0 - Double(p.y)))
                        vpPoly.append(ScreenPoint(x: vx, y: vy))
                        if vx < minX { minX = vx }
                        if vy < minY { minY = vy }
                        if vx > maxX { maxX = vx }
                        if vy > maxY { maxY = vy }
                    }
                    let area = polygonArea(vpPoly)
                    let vpBounds = ScreenRect(x: minX, y: minY, width: max(1e-4, maxX - minX), height: max(1e-4, maxY - minY))
                    if area >= 0.002 && area <= 0.92 && vpBounds.width >= 0.015 && vpBounds.height >= 0.015 {
                        let vpSeed = interiorSeed(of: vpPoly, bounds: vpBounds)
                        let rgb = sampleRGB(gridRGBA, width: gridSize, height: gridSize, normPoint: vpSeed)
                        let cappedVP = capVertices(vpPoly, maxVertices: 12)
                        let winPoly = cappedVP.map { p in
                            ScreenPoint(x: windowViewport.x + p.x * windowViewport.width,
                                        y: windowViewport.y + p.y * windowViewport.height)
                        }
                        let winBounds = ScreenRect(
                            x: windowViewport.x + vpBounds.x * windowViewport.width,
                            y: windowViewport.y + vpBounds.y * windowViewport.height,
                            width: vpBounds.width * windowViewport.width,
                            height: vpBounds.height * windowViewport.height
                        )
                        let winSeed = ScreenPoint(
                            x: windowViewport.x + vpSeed.x * windowViewport.width,
                            y: windowViewport.y + vpSeed.y * windowViewport.height
                        )
                        rawRegions.append(RawRegion(bounds: winBounds, areaFraction: area, seed: winSeed,
                                                    avgRGB: hexRGB(rgb.r, rgb.g, rgb.b), vertices: winPoly))
                    }
                }
                if depth < 2 && !contour.childContours.isEmpty {
                    visit(contour.childContours, depth: depth + 1)
                }
            }
        }
        for obs in contourReq.results ?? [] {
            visit(obs.topLevelContours, depth: 0)
        }

        // Deduplicate near-identical overlapping contours (keeping the tighter/higher-area representation), sort by area.
        var deduped: [RawRegion] = []
        for cand in rawRegions.sorted(by: { $0.areaFraction > $1.areaFraction }) {
            let duplicate = deduped.contains { existing in
                guard let hit = existing.bounds.intersection(cand.bounds) else { return false }
                let unionArea = existing.bounds.area + cand.bounds.area - hit.area
                let iou = unionArea > 0 ? hit.area / unionArea : 0
                return iou > 0.80 && abs(existing.areaFraction - cand.areaFraction) < 0.05
            }
            if !duplicate {
                deduped.append(cand)
                if deduped.count >= limit { break }
            }
        }

        let regions = deduped.enumerated().map { idx, r in
            CanvasRegion(
                id: "r\(idx + 1)",
                bounds: r.bounds,
                areaFraction: r.areaFraction,
                interiorSeed: r.seed,
                avgRGB: r.avgRGB,
                vertices: r.vertices
            )
        }

        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        return CanvasScene(
            windowId: windowId,
            windowFrame: winRect,
            viewport: windowViewport,
            backgroundRGB: bgHex,
            inkBounds: inkBounds,
            openSpaces: openSpaces,
            regions: regions,
            durationMs: ms
        )
    }

    private static func detectViewport(in cg: CGImage, captureFrame: ScreenRect, axFrames: [ScreenRect]) -> ScreenRect {
        let req = VNDetectRectanglesRequest()
        req.maximumObservations = 16
        req.minimumConfidence = 0.4
        req.minimumSize = 0.20
        req.minimumAspectRatio = 0.15
        req.maximumAspectRatio = 1.0
        req.quadratureTolerance = 12.0
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])

        let compactAX = axFrames.filter { $0.width <= 260 && $0.height <= 56 }
        var best: (rect: ScreenRect, score: Double)?
        for obs in req.results ?? [] {
            let b = obs.boundingBox
            let local = ScreenRect(x: Double(b.minX), y: 1.0 - Double(b.maxY), width: Double(b.width), height: Double(b.height))
            guard local.area >= 0.15 else { continue }
            let screenR = ScreenRect(
                x: captureFrame.x + local.x * captureFrame.width,
                y: captureFrame.y + local.y * captureFrame.height,
                width: local.width * captureFrame.width,
                height: local.height * captureFrame.height
            )
            // Penalize rectangles that swallow many interactive toolbar/dock AX buttons.
            let coveredControls = compactAX.reduce(0) { count, ax in
                count + (screenR.contains(ax.center) ? 1 : 0)
            }
            let score = local.area * Double(obs.confidence) / Double(1 + coveredControls)
            if best == nil || score > best!.score { best = (local, score) }
        }
        if let best { return best.rect }
        return ScreenRect(x: 0, y: 0, width: 1, height: 1)
    }

    private static func downsampleRGBA(_ cg: CGImage, width w: Int, height h: Int) -> [UInt8] {
        var buf = [UInt8](repeating: 255, count: w * h * 4)
        buf.withUnsafeMutableBytes { raw in
            if let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) {
                ctx.interpolationQuality = .low
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        return buf
    }

    private static func dominantBackgroundRGB(_ rgba: [UInt8], width w: Int, height h: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        // 5-bit per channel quantized histogram (32^3 = 32768 buckets stored sparsely).
        var buckets: [Int: (count: Int, sumR: Int, sumG: Int, sumB: Int)] = [:]
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
                let key = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3)
                var e = buckets[key] ?? (0, 0, 0, 0)
                e.count += 1
                e.sumR += r; e.sumG += g; e.sumB += b
                buckets[key] = e
            }
        }
        guard let top = buckets.values.max(by: { $0.count < $1.count }), top.count > 0 else {
            return (255, 255, 255)
        }
        return (UInt8(top.sumR / top.count), UInt8(top.sumG / top.count), UInt8(top.sumB / top.count))
    }

    private static func sampleRGB(_ rgba: [UInt8], width w: Int, height h: Int, normPoint p: ScreenPoint) -> (r: UInt8, g: UInt8, b: UInt8) {
        let cx = max(0, min(w - 1, Int((p.x * Double(w)).rounded())))
        let cy = max(0, min(h - 1, Int((p.y * Double(h)).rounded())))
        var sr = 0, sg = 0, sb = 0, n = 0
        for dy in -1...1 {
            let y = cy + dy
            guard y >= 0 && y < h else { continue }
            for dx in -1...1 {
                let x = cx + dx
                guard x >= 0 && x < w else { continue }
                let i = (y * w + x) * 4
                sr += Int(rgba[i]); sg += Int(rgba[i + 1]); sb += Int(rgba[i + 2])
                n += 1
            }
        }
        guard n > 0 else { return (128, 128, 128) }
        return (UInt8(sr / n), UInt8(sg / n), UInt8(sb / n))
    }

    private static func hexRGB(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> String {
        String(format: "#%02x%02x%02x", r, g, b)
    }

    /// Shoelace area of a polygon in normalized viewport coordinates.
    static func polygonArea(_ poly: [ScreenPoint]) -> Double {
        guard poly.count >= 3 else { return 0 }
        var sum = 0.0
        for i in 0..<poly.count {
            let a = poly[i]
            let b = poly[(i + 1) % poly.count]
            sum += a.x * b.y - b.x * a.y
        }
        return abs(sum) * 0.5
    }

    /// Even-odd ray-casting point-in-polygon check.
    static func pointInPolygon(_ p: ScreenPoint, _ poly: [ScreenPoint]) -> Bool {
        guard poly.count >= 3 else { return false }
        var inside = false
        var j = poly.count - 1
        for i in 0..<poly.count {
            let pi = poly[i], pj = poly[j]
            if (pi.y > p.y) != (pj.y > p.y) {
                let xIntersect = pj.x + (p.y - pj.y) * (pi.x - pj.x) / (pi.y - pj.y)
                if p.x < xIntersect { inside.toggle() }
            }
            j = i
        }
        return inside
    }

    /// Computes a guaranteed interior seed point for any simple polygon (including concave L, C, U, and crescent shapes
    /// where the bounding-box center lies outside) via multi-scanline widest interior interval selection.
    static func interiorSeed(of poly: [ScreenPoint], bounds: ScreenRect) -> ScreenPoint {
        guard poly.count >= 3 else { return bounds.center }
        var bestPoint: ScreenPoint?
        var bestScore = -1.0

        func evaluateScanline(y: Double) {
            var xs: [Double] = []
            var j = poly.count - 1
            for i in 0..<poly.count {
                let a = poly[j], b = poly[i]
                j = i
                if (a.y <= y && b.y > y) || (b.y <= y && a.y > y) {
                    let t = (y - a.y) / (b.y - a.y)
                    xs.append(a.x + t * (b.x - a.x))
                }
            }
            xs.sort()
            var k = 0
            while k + 1 < xs.count {
                let x0 = xs[k], x1 = xs[k + 1]
                let width = x1 - x0
                if width > 1e-6 {
                    let mid = ScreenPoint(x: (x0 + x1) * 0.5, y: y)
                    if pointInPolygon(mid, poly) {
                        // Prefer points far from every polygon edge (approximate pole of inaccessibility).
                        let clearance = minEdgeDistance(mid, poly: poly)
                        let score = clearance * 2.0 + width * 0.25
                        if score > bestScore {
                            bestScore = score
                            bestPoint = mid
                        }
                    }
                }
                k += 2
            }
        }

        for step in 1...9 {
            let frac = Double(step) / 10.0
            evaluateScanline(y: bounds.minY + frac * bounds.height)
        }
        if let bestPoint { return bestPoint }
        // Fallback: check centroid, then midpoint of first edge nudged inward, then bounds center.
        let cx = poly.reduce(0.0) { $0 + $1.x } / Double(poly.count)
        let cy = poly.reduce(0.0) { $0 + $1.y } / Double(poly.count)
        let centroid = ScreenPoint(x: cx, y: cy)
        if pointInPolygon(centroid, poly) { return centroid }
        return bounds.center
    }

    private static func minEdgeDistance(_ p: ScreenPoint, poly: [ScreenPoint]) -> Double {
        var best = Double.greatestFiniteMagnitude
        for i in 0..<poly.count {
            let a = poly[i]
            let b = poly[(i + 1) % poly.count]
            let dx = b.x - a.x, dy = b.y - a.y
            let len2 = dx * dx + dy * dy
            let t = len2 > 0 ? max(0.0, min(1.0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2)) : 0.0
            let d = hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
            if d < best { best = d }
        }
        return best
    }

    private static func capVertices(_ poly: [ScreenPoint], maxVertices: Int) -> [ScreenPoint] {
        guard poly.count > maxVertices, maxVertices >= 3 else { return poly }
        var out: [ScreenPoint] = []
        out.reserveCapacity(maxVertices)
        let step = Double(poly.count) / Double(maxVertices)
        for i in 0..<maxVertices {
            out.append(poly[min(poly.count - 1, Int((Double(i) * step).rounded(.down)))])
        }
        return out
    }

    /// Finds up to `maxCount` non-overlapping maximal blank rectangles (`!isInk`) in a 128×128 occupancy grid.
    static func findOpenSpaces(isInk: [Bool], width w: Int, height h: Int, maxCount: Int = 3) -> [ScreenRect] {
        var blocked = isInk
        var results: [ScreenRect] = []
        let minCells = max(16, (w * h) * 3 / 100) // >= 3% of viewport area
        var heights = [Int](repeating: 0, count: w + 1)

        for _ in 0..<maxCount {
            for i in 0..<heights.count { heights[i] = 0 }
            var bestArea = 0
            var bestRect = (x0: 0, y0: 0, x1: 0, y1: 0)
            var stack: [Int] = []
            stack.reserveCapacity(w + 1)

            for y in 0..<h {
                for x in 0..<w {
                    heights[x] = blocked[y * w + x] ? 0 : heights[x] + 1
                }
                heights[w] = 0
                stack.removeAll(keepingCapacity: true)
                for x in 0...w {
                    while let top = stack.last, heights[x] < heights[top] {
                        stack.removeLast()
                        let rectH = heights[top]
                        let left = stack.last.map { $0 + 1 } ?? 0
                        let rectW = x - left
                        let area = rectW * rectH
                        if area > bestArea {
                            bestArea = area
                            bestRect = (left, y - rectH + 1, x, y + 1)
                        }
                    }
                    stack.append(x)
                }
            }
            guard bestArea >= minCells else { break }
            results.append(ScreenRect(
                x: Double(bestRect.x0) / Double(w),
                y: Double(bestRect.y0) / Double(h),
                width: Double(bestRect.x1 - bestRect.x0) / Double(w),
                height: Double(bestRect.y1 - bestRect.y0) / Double(h)
            ))
            for y in bestRect.y0..<bestRect.y1 {
                for x in bestRect.x0..<bestRect.x1 {
                    blocked[y * w + x] = true
                }
            }
        }
        return results
    }

    // MARK: - Wave 2: Two-Stage General Paper/Artboard `CanvasFrame` Detector & Live Border Guard

    private final class CanvasBorderCache: @unchecked Sendable {
        struct Entry {
            var normalizedRect: ScreenRect
            var borderHash: [UInt8]
            var hostTimeNs: UInt64
            var epoch: UInt64?
        }

        static let shared = CanvasBorderCache()
        private let lock = NSLock()
        private var entries: [UInt32: Entry] = [:]

        func store(windowId: UInt32, rect: ScreenRect, hash: [UInt8], hostTimeNs: UInt64, epoch: UInt64?) {
            lock.withLock {
                if entries.count > 32 { entries.removeAll(keepingCapacity: true) }
                entries[windowId] = Entry(normalizedRect: rect, borderHash: hash, hostTimeNs: hostTimeNs, epoch: epoch)
            }
        }

        func entry(for windowId: UInt32) -> Entry? {
            lock.withLock { entries[windowId] }
        }
    }

    /// Two-stage general paper/artboard/viewport detector for any live macOS window:
    /// (1) subtracts live interactive `axFrames` to isolate the central passive viewport;
    /// (2) runs `VNDetectDocumentSegmentationRequest` (ANE) in parallel with a `256×256` luma/chroma
    ///     border-projection step detector (handling dark artboards, Preview pages, Keynote slides, and
    ///     2-color transparency checkerboards). Falls back cleanly to `.viewport` (`borderVisible: false`)
    ///     on borderless/zoomed infinite canvases.
    static func detectCanvasFrame(windowId: UInt32, axFrames: [ScreenRect] = [],
                                  explicitRect: ScreenRect? = nil) async throws -> CanvasFrame {
        let native = try await Capture.windowCGImage(windowId: windowId, maxSide: 1280, compositePopups: false)
        let hostTime = WindowPulse.hostTimeNs()
        let epoch = await WindowStreamPool.shared.epoch(for: CGWindowID(windowId))
        let winRect = ScreenRect(
            x: Double(native.windowFrame.minX), y: Double(native.windowFrame.minY),
            width: Double(native.windowFrame.width), height: Double(native.windowFrame.height)
        )
        let targetId = native.windowId ?? windowId
        let frame = await withCheckedContinuation { (continuation: CheckedContinuation<CanvasFrame, Never>) in
            DispatchQueue.global(qos: .userInteractive).async {
                continuation.resume(returning: detectCanvasFrame(
                    cgImage: native.cgImage,
                    windowId: targetId,
                    windowFrame: winRect,
                    axFrames: axFrames,
                    explicitRect: explicitRect
                ))
            }
        }
        CanvasBorderCache.shared.store(
            windowId: frame.windowId, rect: frame.normalizedRect, hash: frame.borderHash,
            hostTimeNs: hostTime, epoch: epoch
        )
        return frame
    }

    /// Pure deterministic core of `detectCanvasFrame` operating directly on a `CGImage` (for unit testing).
    static func detectCanvasFrame(cgImage cg: CGImage, windowId: UInt32, windowFrame: ScreenRect,
                                  axFrames: [ScreenRect] = [], explicitRect: ScreenRect? = nil) -> CanvasFrame {
        if let exp = explicitRect {
            let clamped = clampNormalizedRect(exp)
            let hash = extractBorderHash(from: cg, normalizedRect: clamped)
            return CanvasFrame(
                kind: .explicit,
                windowId: windowId,
                windowFrame: windowFrame,
                normalizedRect: clamped,
                borderHash: hash,
                borderVisible: true
            )
        }

        // Normalize live interactive `axFrames` into window-normalized `0..1` coordinates.
        let normAX = normalizeAXFrames(axFrames, windowFrame: windowFrame)
        let compactAX = normAX.filter { $0.width <= 0.35 && $0.height <= 0.20 && $0.area > 0 }

        // Stage 1: Subtract interactive AX chrome on a 64×64 grid to isolate the central passive viewport.
        let passiveViewport = computePassiveViewport(interactiveAX: compactAX)

        // Crop `cg` to `passiveViewport` so sidebars/toolbars cannot distract document segmentation or border projection.
        let cropX = max(0, min(cg.width - 1, Int((passiveViewport.x * Double(cg.width)).rounded())))
        let cropY = max(0, min(cg.height - 1, Int((passiveViewport.y * Double(cg.height)).rounded())))
        let cropW = max(1, min(cg.width - cropX, Int((passiveViewport.width * Double(cg.width)).rounded())))
        let cropH = max(1, min(cg.height - cropY, Int((passiveViewport.height * Double(cg.height)).rounded())))
        let vpCG = cg.cropping(to: CGRect(x: cropX, y: cropY, width: cropW, height: cropH)) ?? cg

        // Precompute `128×128` RGBA8 buffer once for both the border-projection detector and document-seg contrast verification
        // (16,384 cells = ±0.004 normalized precision, 4× faster than 256×256 while preserving 0.6% small-sheet detection).
        let gridN = 128
        let vpRGBA = downsampleRGBA(vpCG, width: gridN, height: gridN)

        // Stage 2: Run `< 1 ms` border-projection step detector first. Skip Vision document segmentation when
        // border-projection already bound a crisp sheet surrounded on its non-flush sides by uniform pasteboard
        // (including `< 8%` small sheets that doc-seg ignores), or when the viewport has zero contrast.
        let projCand: (rect: ScreenRect, score: Double, crispUniformHalo: Bool)?
        let docCand: (rect: ScreenRect, score: Double)?
        if !hasMinimumViewportContrast(vpRGBA, threshold: 22) {
            projCand = nil
            docCand = nil
        } else {
            projCand = detectSheetViaBorderProjection(
                vpRGBA: vpRGBA, gridN: gridN,
                windowFrame: windowFrame,
                passiveViewport: passiveViewport, compactAX: compactAX
            )
            if let p = projCand, p.crispUniformHalo || p.rect.area < 0.08 {
                docCand = nil
            } else {
                docCand = detectSheetViaDocumentSegmentation(
                    cg: vpCG, vpRGBA: vpRGBA, gridN: gridN,
                    passiveViewport: passiveViewport, compactAX: compactAX
                )
            }
        }
        let winner: (rect: ScreenRect, score: Double)?
        switch (docCand, projCand) {
        case let (d?, p?):
            winner = d.score >= p.score ? d : (p.rect, p.score)
        case let (d?, nil):
            winner = d
        case let (nil, p?):
            winner = (p.rect, p.score)
        case (nil, nil):
            winner = nil
        }

        if let best = winner {
            let winNorm = ScreenRect(
                x: max(0.0, min(1.0, passiveViewport.x + best.rect.x * passiveViewport.width)),
                y: max(0.0, min(1.0, passiveViewport.y + best.rect.y * passiveViewport.height)),
                width: max(0.01, min(1.0, best.rect.width * passiveViewport.width)),
                height: max(0.01, min(1.0, best.rect.height * passiveViewport.height))
            )
            let clamped = clampNormalizedRect(winNorm)
            let hash = extractBorderHash(from: cg, normalizedRect: clamped)
            return CanvasFrame(
                kind: .sheet,
                windowId: windowId,
                windowFrame: windowFrame,
                normalizedRect: clamped,
                borderHash: hash,
                borderVisible: true
            )
        }

        // Borderless or zoomed-in infinite canvas: fall back cleanly to `.viewport` with `borderVisible: false`
        // and no corner border hash so toolbar/timeline spinbox edits never falsely invalidate the viewport frame.
        return CanvasFrame(
            kind: .viewport,
            windowId: windowId,
            windowFrame: windowFrame,
            normalizedRect: passiveViewport,
            borderHash: [],
            borderVisible: false
        )
    }

    /// True when `frame` is a viewport fallback without a crisp paper border (or carries an empty/all-zero border hash).
    /// Such frames stay valid across toolbar/timeline spinbox edits as long as the window itself does not resize (`<= 2 pt`).
    static func isUnborderedFallback(_ frame: CanvasFrame) -> Bool {
        frame.kind == .viewport
            || !frame.borderVisible
            || frame.borderHash.isEmpty
            || frame.borderHash.allSatisfy { $0 == 0 }
    }

    /// Live pan/zoom/resize guard for an active `CanvasFrame`: checks window size (±2 pt), fast 0-ms
    /// `WindowStreamPool.isRegionUnchanged`, and 4-corner 16×16 grayscale `borderHash` NCC (`>= 0.80`).
    static func verifyCanvasBorder(windowId: UInt32, frame: CanvasFrame) async -> Bool {
        if let live = Background.window(CGWindowID(windowId)) {
            if abs(Double(live.bounds.width) - frame.windowFrame.width) > 2.0
                || abs(Double(live.bounds.height) - frame.windowFrame.height) > 2.0 {
                return false
            }
            if isUnborderedFallback(frame) { return true }
        }
        // Fast 0-ms check when the window's warm monitoring stream confirms zero pixel diffs since detection.
        if !isUnborderedFallback(frame),
           let cached = CanvasBorderCache.shared.entry(for: windowId),
           cached.borderHash == frame.borderHash,
           abs(cached.normalizedRect.x - frame.normalizedRect.x) < 1e-4,
           abs(cached.normalizedRect.y - frame.normalizedRect.y) < 1e-4,
           abs(cached.normalizedRect.width - frame.normalizedRect.width) < 1e-4,
           abs(cached.normalizedRect.height - frame.normalizedRect.height) < 1e-4 {
            let unchanged = await WindowStreamPool.shared.isRegionUnchanged(
                windowId: CGWindowID(windowId),
                normalizedRect: frame.normalizedRect,
                sinceHostTime: cached.hostTimeNs,
                epoch: cached.epoch
            )
            if unchanged { return true }
        }

        guard let native = try? await Capture.windowCGImage(windowId: windowId, maxSide: 1024, compositePopups: false) else {
            return false
        }
        let liveFrame = ScreenRect(
            x: Double(native.windowFrame.minX), y: Double(native.windowFrame.minY),
            width: Double(native.windowFrame.width), height: Double(native.windowFrame.height)
        )
        return verifyCanvasBorder(cgImage: native.cgImage, frame: frame, liveWindowFrame: liveFrame)
    }

    /// Pure deterministic 4-corner `borderHash` verification (NCC >= 0.80 average across corners, >= 3 corners >= 0.70).
    /// Viewport fallbacks without a crisp paper border (or empty/zero `borderHash`) fail only if `liveWindowFrame` resized by `> 2 pt`.
    static func verifyCanvasBorder(cgImage cg: CGImage, frame: CanvasFrame, liveWindowFrame: ScreenRect? = nil) -> Bool {
        if let live = liveWindowFrame {
            if abs(live.width - frame.windowFrame.width) > 2.0
                || abs(live.height - frame.windowFrame.height) > 2.0 {
                return false
            }
        }
        guard !isUnborderedFallback(frame) else { return true }
        let liveHash = extractBorderHash(from: cg, normalizedRect: frame.normalizedRect)
        guard liveHash.count == frame.borderHash.count else { return false }
        if frame.borderHash.count == 1024 {
            var sumNCC = 0.0
            var passingCorners = 0
            for c in 0..<4 {
                let start = c * 256
                let a = Array(frame.borderHash[start..<(start + 256)])
                let b = Array(liveHash[start..<(start + 256)])
                let r = VisualMark.ncc(a, b)
                sumNCC += r
                if r >= 0.70 { passingCorners += 1 }
            }
            return (sumNCC / 4.0) >= 0.80 && passingCorners >= 3
        }
        return VisualMark.ncc(frame.borderHash, liveHash) >= 0.80
    }

    /// Refreshes `frame`'s `borderHash` and `CanvasBorderCache` from the live window if its size is unchanged (±2 pt).
    static func refreshCanvasBorder(windowId: UInt32, frame: CanvasFrame) async -> CanvasFrame {
        guard frame.kind != .viewport, frame.borderVisible else { return frame }
        guard let native = try? await Capture.windowCGImage(windowId: windowId, maxSide: 1024, compositePopups: false) else {
            return frame
        }
        guard abs(Double(native.windowFrame.width) - frame.windowFrame.width) <= 2.0,
              abs(Double(native.windowFrame.height) - frame.windowFrame.height) <= 2.0 else {
            return frame
        }
        var updated = frame
        updated.borderHash = extractBorderHash(from: native.cgImage, normalizedRect: frame.normalizedRect)
        let hostTimeNs = WindowPulse.hostTimeNs()
        let epoch = await WindowStreamPool.shared.epoch(for: CGWindowID(windowId))
        CanvasBorderCache.shared.store(
            windowId: windowId,
            rect: updated.normalizedRect,
            hash: updated.borderHash,
            hostTimeNs: hostTimeNs,
            epoch: epoch
        )
        return updated
    }

    /// Extracts a 1024-byte (4 × 16×16) polarity-invariant corner border fingerprint at the 4 corners of `normalizedRect`.
    /// Uses unsigned gradient magnitude (`|dx| + |dy|`) with deep interior canvas pixels zeroed out, so flipping the
    /// canvas from white (`255`) to pure black (`0`) or painting dark colors right up to the edges on a flat gray
    /// pasteboard keeps the exact same positive L-shaped border ridge (NCC ≈ 1.0), while pan/zoom/resize/tab-switch
    /// shifts the border seam off center and invalidates immediately.
    static func extractBorderHash(from cg: CGImage, normalizedRect: ScreenRect) -> [UInt8] {
        let proxy = patchProxyImage(from: cg, origin: ScreenPoint(x: 0, y: 0), scale: 1.0)
        let pw = Double(max(1, proxy.width))
        let ph = Double(max(1, proxy.height))
        let sx = normalizedRect.x * pw
        let sy = normalizedRect.y * ph
        let sw = normalizedRect.width * pw
        let sh = normalizedRect.height * ph
        let radius = max(8.0, min(24.0, 0.06 * min(sw, sh)))
        let corners: [ScreenPoint] = [
            ScreenPoint(x: sx, y: sy),
            ScreenPoint(x: sx + sw, y: sy),
            ScreenPoint(x: sx, y: sy + sh),
            ScreenPoint(x: sx + sw, y: sy + sh),
        ]
        var hash: [UInt8] = []
        hash.reserveCapacity(1024)
        for (cornerIdx, pt) in corners.enumerated() {
            let patchRect = ScreenRect(x: pt.x - radius, y: pt.y - radius, width: radius * 2, height: radius * 2)
            var edge = unsignedRGBEdgePatch16x16(from: proxy, rect: patchRect)
            // Zero out the deep interior canvas quadrant (>= 2.5 patch cells inside the corner) so interior
            // brushwork never disturbs the seam+exterior fingerprint.
            for y in 0..<16 {
                for x in 0..<16 {
                    let deepInterior: Bool
                    switch cornerIdx {
                    case 0: deepInterior = (x >= 9 && y >= 9) // top-left
                    case 1: deepInterior = (x <= 5 && y >= 9) // top-right
                    case 2: deepInterior = (x >= 9 && y <= 5) // bottom-left
                    default: deepInterior = (x <= 5 && y <= 5) // bottom-right
                    }
                    if deepInterior { edge[y * 16 + x] = 0 }
                }
            }
            hash.append(contentsOf: edge)
        }
        return hash
    }

    /// Computes a polarity-invariant `16×16` L-infinity RGB edge magnitude patch (`max(|dR|,|dG|,|dB|)` across X and Y)
    /// so mid-luminance saturated paints (e.g. sky blue `#2E8AD8` against `#808080` pasteboard) preserve strong border
    /// ridges just like white or black sheets.
    private static func unsignedRGBEdgePatch16x16(from image: CapturedImage, rect: ScreenRect) -> [UInt8] {
        guard image.width > 0, image.height > 0, image.pixels.count >= image.width * image.height * 4 else {
            return [UInt8](repeating: 0, count: 256)
        }
        var rgb = [UInt8](repeating: 0, count: 256 * 3)
        let w = image.width, h = image.height
        for py in 0..<16 {
            let sy = rect.minY + (Double(py) + 0.5) * rect.height / 16.0
            let iy = max(0, min(h - 1, Int(sy.rounded(.down))))
            for px in 0..<16 {
                let sx = rect.minX + (Double(px) + 0.5) * rect.width / 16.0
                let ix = max(0, min(w - 1, Int(sx.rounded(.down))))
                let src = (iy * w + ix) * 4
                let dst = (py * 16 + px) * 3
                rgb[dst] = image.pixels[src]
                rgb[dst + 1] = image.pixels[src + 1]
                rgb[dst + 2] = image.pixels[src + 2]
            }
        }
        var out = [UInt8](repeating: 0, count: 256)
        for y in 0..<16 {
            let ym = max(0, y - 1), yp = min(15, y + 1)
            for x in 0..<16 {
                let xm = max(0, x - 1), xp = min(15, x + 1)
                let lx = (y * 16 + xm) * 3, rx = (y * 16 + xp) * 3
                let uy = (ym * 16 + x) * 3, dy = (yp * 16 + x) * 3
                let gx = max(
                    abs(Int(rgb[rx]) - Int(rgb[lx])),
                    max(abs(Int(rgb[rx + 1]) - Int(rgb[lx + 1])), abs(Int(rgb[rx + 2]) - Int(rgb[lx + 2])))
                )
                let gy = max(
                    abs(Int(rgb[dy]) - Int(rgb[uy])),
                    max(abs(Int(rgb[dy + 1]) - Int(rgb[uy + 1])), abs(Int(rgb[dy + 2]) - Int(rgb[uy + 2])))
                )
                let mag = gx + gy
                out[y * 16 + x] = mag < 8 ? 0 : UInt8(min(255, mag * 4))
            }
        }
        return out
    }

    // MARK: - Zero-Key Visual Comparison (SSIM + Sobel Edge F1 + 3x3 CIELAB ΔE2000)

    /// Captures `windowId` (cropped to `normalizedRect` when given), safely loads `referencePath`,
    /// and returns structural/perceptual similarity telemetry (`score`, `ssim`, `edgeF1`, `meanDeltaE`, `worstRegions`).
    static func compareImage(windowId: UInt32, normalizedRect: ScreenRect?, referencePath: String, keyFiles: [String]) async throws -> VisualComparison {
        let refData = try ReferenceDecomposer.loadSafeImageData(at: referencePath, keyFiles: keyFiles)
        guard let src = CGImageSourceCreateWithData(refData as CFData, nil),
              let refCG = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw DesktopError.failed("compare: could not decode reference image at \(referencePath)")
        }
        let live = try await Capture.windowCGImage(windowId: windowId, maxSide: 1024, normalizedRect: normalizedRect)
        return compareImages(live: live.cgImage, reference: refCG)
    }

    /// Deterministic pure-CoreGraphics structural and perceptual comparison between two `CGImage`s (`128×128` grid).
    static func compareImages(live: CGImage, reference: CGImage) -> VisualComparison {
        let dim = 128
        let a = resampleRGBA8(live, width: dim, height: dim)
        let b = resampleRGBA8(reference, width: dim, height: dim)
        let count = dim * dim

        var lumaA = [Double](repeating: 0, count: count)
        var lumaB = [Double](repeating: 0, count: count)
        a.withUnsafeBufferPointer { aBuf in
            b.withUnsafeBufferPointer { bBuf in
                lumaA.withUnsafeMutableBufferPointer { laBuf in
                    lumaB.withUnsafeMutableBufferPointer { lbBuf in
                        let ap = aBuf.baseAddress!, bp = bBuf.baseAddress!
                        let la = laBuf.baseAddress!, lb = lbBuf.baseAddress!
                        var i = 0
                        while i < count {
                            let o = i &* 4
                            la[i] = 0.299 * Double(ap[o]) + 0.587 * Double(ap[o &+ 1]) + 0.114 * Double(ap[o &+ 2])
                            lb[i] = 0.299 * Double(bp[o]) + 0.587 * Double(bp[o &+ 1]) + 0.114 * Double(bp[o &+ 2])
                            i &+= 1
                        }
                    }
                }
            }
        }

        // 1. 8x8 block luminance SSIM across the 16x16 block grid.
        let c1 = 6.5025
        let c2 = 58.5225
        var ssimSum = 0.0
        var blockCount = 0
        lumaA.withUnsafeBufferPointer { laBuf in
            lumaB.withUnsafeBufferPointer { lbBuf in
                let la = laBuf.baseAddress!, lb = lbBuf.baseAddress!
                var by = 0
                while by < dim {
                    var bx = 0
                    while bx < dim {
                        var meanA = 0.0, meanB = 0.0
                        var dy = 0
                        while dy < 8 {
                            let row = (by &+ dy) &* dim &+ bx
                            var dx = 0
                            while dx < 8 {
                                meanA += la[row &+ dx]
                                meanB += lb[row &+ dx]
                                dx &+= 1
                            }
                            dy &+= 1
                        }
                        meanA /= 64.0
                        meanB /= 64.0
                        var varA = 0.0, varB = 0.0, cov = 0.0
                        dy = 0
                        while dy < 8 {
                            let row = (by &+ dy) &* dim &+ bx
                            var dx = 0
                            while dx < 8 {
                                let da = la[row &+ dx] - meanA
                                let db = lb[row &+ dx] - meanB
                                varA += da * da
                                varB += db * db
                                cov += da * db
                                dx &+= 1
                            }
                            dy &+= 1
                        }
                        varA /= 64.0
                        varB /= 64.0
                        cov /= 64.0
                        let num = (2.0 * meanA * meanB + c1) * (2.0 * cov + c2)
                        let den = (meanA * meanA + meanB * meanB + c1) * (varA + varB + c2)
                        let s = den > 1e-12 ? (num / den) : 1.0
                        ssimSum += max(0.0, min(1.0, s))
                        blockCount &+= 1
                        bx &+= 8
                    }
                    by &+= 8
                }
            }
        }
        let ssim = blockCount > 0 ? ssimSum / Double(blockCount) : 1.0

        // 2. Sobel edge structure F1 with +/-1 px tolerance dilation.
        func edgeMask(_ luma: [Double]) -> [UInt8] {
            var mag = [Double](repeating: 0, count: count)
            var sum = 0.0
            luma.withUnsafeBufferPointer { lBuf in
                mag.withUnsafeMutableBufferPointer { mBuf in
                    let lp = lBuf.baseAddress!, mp = mBuf.baseAddress!
                    var y = 1
                    while y < dim &- 1 {
                        let upRow = (y &- 1) &* dim
                        let midRow = y &* dim
                        let dnRow = (y &+ 1) &* dim
                        var x = 1
                        while x < dim &- 1 {
                            let tl = lp[upRow &+ x &- 1], tc = lp[upRow &+ x], tr = lp[upRow &+ x &+ 1]
                            let ml = lp[midRow &+ x &- 1], mr = lp[midRow &+ x &+ 1]
                            let bl = lp[dnRow &+ x &- 1], bc = lp[dnRow &+ x], br = lp[dnRow &+ x &+ 1]
                            let gx = -tl + tr - 2.0 * ml + 2.0 * mr - bl + br
                            let gy = -tl - 2.0 * tc - tr + bl + 2.0 * bc + br
                            let m = hypot(gx, gy) * 0.25
                            mp[midRow &+ x] = m
                            sum += m
                            x &+= 1
                        }
                        y &+= 1
                    }
                }
            }
            let mean = sum / Double((dim - 2) * (dim - 2))
            let thresh = max(18.0, mean * 1.35)
            var mask = [UInt8](repeating: 0, count: count)
            mag.withUnsafeBufferPointer { mBuf in
                mask.withUnsafeMutableBufferPointer { mkBuf in
                    let mp = mBuf.baseAddress!, mk = mkBuf.baseAddress!
                    var i = 0
                    while i < count {
                        if mp[i] >= thresh { mk[i] = 1 }
                        i &+= 1
                    }
                }
            }
            return mask
        }
        func dilate1(_ mask: [UInt8]) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: count)
            mask.withUnsafeBufferPointer { mBuf in
                out.withUnsafeMutableBufferPointer { oBuf in
                    let mp = mBuf.baseAddress!, op = oBuf.baseAddress!
                    var y = 1
                    while y < dim &- 1 {
                        let upRow = (y &- 1) &* dim
                        let midRow = y &* dim
                        let dnRow = (y &+ 1) &* dim
                        var x = 1
                        while x < dim &- 1 {
                            if mp[midRow &+ x] == 1 {
                                op[upRow &+ x &- 1] = 1; op[upRow &+ x] = 1; op[upRow &+ x &+ 1] = 1
                                op[midRow &+ x &- 1] = 1; op[midRow &+ x] = 1; op[midRow &+ x &+ 1] = 1
                                op[dnRow &+ x &- 1] = 1; op[dnRow &+ x] = 1; op[dnRow &+ x &+ 1] = 1
                            }
                            x &+= 1
                        }
                        y &+= 1
                    }
                }
            }
            return out
        }
        let edgesA = edgeMask(lumaA)
        let edgesB = edgeMask(lumaB)
        let dilA = dilate1(edgesA)
        let dilB = dilate1(edgesB)
        var countA = 0, countB = 0, hitA = 0, hitB = 0
        edgesA.withUnsafeBufferPointer { eaBuf in
            edgesB.withUnsafeBufferPointer { ebBuf in
                dilA.withUnsafeBufferPointer { daBuf in
                    dilB.withUnsafeBufferPointer { dbBuf in
                        let ea = eaBuf.baseAddress!, eb = ebBuf.baseAddress!
                        let da = daBuf.baseAddress!, db = dbBuf.baseAddress!
                        var i = 0
                        while i < count {
                            if ea[i] == 1 {
                                countA &+= 1
                                if db[i] == 1 { hitA &+= 1 }
                            }
                            if eb[i] == 1 {
                                countB &+= 1
                                if da[i] == 1 { hitB &+= 1 }
                            }
                            i &+= 1
                        }
                    }
                }
            }
        }
        let edgeF1: Double
        if countA == 0 && countB == 0 {
            edgeF1 = 1.0
        } else if countA == 0 || countB == 0 {
            edgeF1 = 0.0
        } else {
            let prec = Double(hitA) / Double(countA)
            let rec = Double(hitB) / Double(countB)
            edgeF1 = (prec + rec) > 1e-9 ? (2.0 * prec * rec / (prec + rec)) : 0.0
        }

        // 3. 3x3 grid regional CIELAB ΔE2000 perceptual color error (per-pixel mean inside each region).
        let regionNames = [
            "top-left", "top", "top-right",
            "left", "center", "right",
            "bottom-left", "bottom", "bottom-right",
        ]
        var regionErrors: [VisualComparison.RegionError] = []
        var totalDE = 0.0
        var totalSamples = 0
        a.withUnsafeBufferPointer { aBuf in
            b.withUnsafeBufferPointer { bBuf in
                let ap = aBuf.baseAddress!, bp = bBuf.baseAddress!
                var gy = 0
                while gy < 3 {
                    let y0 = gy &* dim / 3
                    let y1 = (gy &+ 1) &* dim / 3
                    var gx = 0
                    while gx < 3 {
                        let x0 = gx &* dim / 3
                        let x1 = (gx &+ 1) &* dim / 3
                        var cellDE = 0.0
                        var cellN = 0
                        var y = y0
                        while y < y1 {
                            let row = y &* dim
                            var x = x0
                            while x < x1 {
                                let o = (row &+ x) &* 4
                                let ar = ap[o], ag = ap[o &+ 1], ab = ap[o &+ 2]
                                let br = bp[o], bg = bp[o &+ 1], bb = bp[o &+ 2]
                                if ar != br || ag != bg || ab != bb {
                                    cellDE += ColourSample.deltaE2000(
                                        (r: Int(ar), g: Int(ag), b: Int(ab)),
                                        (r: Int(br), g: Int(bg), b: Int(bb))
                                    )
                                }
                                cellN &+= 1
                                x &+= 2
                            }
                            y &+= 2
                        }
                        let meanCell = cellN > 0 ? cellDE / Double(cellN) : 0.0
                        totalDE += cellDE
                        totalSamples &+= cellN
                        if meanCell >= 3.0 {
                            regionErrors.append(VisualComparison.RegionError(name: regionNames[gy &* 3 &+ gx], deltaE: meanCell))
                        }
                        gx &+= 1
                    }
                    gy &+= 1
                }
            }
        }
        let meanDeltaE = totalSamples > 0 ? totalDE / Double(totalSamples) : 0.0
        regionErrors.sort { $0.deltaE > $1.deltaE }
        let colorSim = max(0.0, 1.0 - meanDeltaE / 35.0)
        let score = max(0.0, min(1.0, 0.45 * ssim + 0.35 * edgeF1 + 0.20 * colorSim))
        return VisualComparison(
            score: score,
            ssim: ssim,
            edgeF1: edgeF1,
            meanDeltaE: meanDeltaE,
            worstRegions: Array(regionErrors.prefix(3))
        )
    }

    private static func resampleRGBA8(_ cg: CGImage, width: Int, height: Int) -> [UInt8] {
        var buf = [UInt8](repeating: 255, count: width * height * 4)
        buf.withUnsafeMutableBytes { raw in
            if let ctx = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                ctx.interpolationQuality = .high
                ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
        }
        return buf
    }

    private static func clampNormalizedRect(_ r: ScreenRect) -> ScreenRect {
        let x0 = max(0.0, min(0.99, r.x))
        let y0 = max(0.0, min(0.99, r.y))
        let x1 = max(x0 + 0.01, min(1.0, r.x + max(0.01, r.width)))
        let y1 = max(y0 + 0.01, min(1.0, r.y + max(0.01, r.height)))
        return ScreenRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    private static func normalizeAXFrames(_ axFrames: [ScreenRect], windowFrame: ScreenRect) -> [ScreenRect] {
        let wfW = max(1.0, windowFrame.width)
        let wfH = max(1.0, windowFrame.height)
        return axFrames.compactMap { ax in
            guard ax.width > 0 && ax.height > 0 else { return nil }
            if ax.minX >= -0.01 && ax.minY >= -0.01 && ax.maxX <= 1.01 && ax.maxY <= 1.01 && wfW > 2.0 && wfH > 2.0 {
                return ScreenRect(
                    x: max(0.0, min(1.0, ax.x)), y: max(0.0, min(1.0, ax.y)),
                    width: max(0.0, min(1.0, ax.width)), height: max(0.0, min(1.0, ax.height))
                )
            }
            let nx = (ax.x - windowFrame.x) / wfW
            let ny = (ax.y - windowFrame.y) / wfH
            let nw = ax.width / wfW
            let nh = ax.height / wfH
            let x0 = max(0.0, min(1.0, nx))
            let y0 = max(0.0, min(1.0, ny))
            let x1 = max(x0, min(1.0, nx + nw))
            let y1 = max(y0, min(1.0, ny + nh))
            guard x1 > x0 && y1 > y0 else { return nil }
            return ScreenRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        }
    }

    private static func computePassiveViewport(interactiveAX: [ScreenRect]) -> ScreenRect {
        guard !interactiveAX.isEmpty else { return ScreenRect(x: 0, y: 0, width: 1, height: 1) }
        let n = 64
        var blocked = [Bool](repeating: false, count: n * n)
        for ax in interactiveAX {
            let x0 = max(0, min(n - 1, Int((ax.minX * Double(n)).rounded(.down))))
            let y0 = max(0, min(n - 1, Int((ax.minY * Double(n)).rounded(.down))))
            let x1 = max(x0 + 1, min(n, Int((ax.maxX * Double(n)).rounded(.up))))
            let y1 = max(y0 + 1, min(n, Int((ax.maxY * Double(n)).rounded(.up))))
            for y in y0..<y1 {
                for x in x0..<x1 { blocked[y * n + x] = true }
            }
        }
        if let largest = findOpenSpaces(isInk: blocked, width: n, height: n, maxCount: 1).first,
           largest.area >= 0.12 {
            return largest
        }
        return ScreenRect(x: 0, y: 0, width: 1, height: 1)
    }

    private static func coveredAXCount(_ localRect: ScreenRect, in passiveViewport: ScreenRect, compactAX: [ScreenRect]) -> Int {
        guard !compactAX.isEmpty else { return 0 }
        let winRect = ScreenRect(
            x: passiveViewport.x + localRect.x * passiveViewport.width,
            y: passiveViewport.y + localRect.y * passiveViewport.height,
            width: localRect.width * passiveViewport.width,
            height: localRect.height * passiveViewport.height
        )
        return compactAX.reduce(0) { count, ax in count + (winRect.contains(ax.center) ? 1 : 0) }
    }

    private static func hasMinimumViewportContrast(_ rgba: [UInt8], threshold: Int) -> Bool {
        guard rgba.count >= 4 else { return false }
        var minR = 255, maxR = 0, minG = 255, maxG = 0, minB = 255, maxB = 0
        var i = 0
        while i + 2 < rgba.count {
            let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
            if r < minR { minR = r }; if r > maxR { maxR = r }
            if g < minG { minG = g }; if g > maxG { maxG = g }
            if b < minB { minB = b }; if b > maxB { maxB = b }
            if (maxR - minR) + (maxG - minG) + (maxB - minB) >= threshold { return true }
            i += 16 // sample every 4th pixel across 256×256 grid
        }
        return false
    }

    private static func detectSheetViaDocumentSegmentation(
        cg: CGImage, vpRGBA: [UInt8], gridN: Int,
        passiveViewport: ScreenRect, compactAX: [ScreenRect]
    ) -> (rect: ScreenRect, score: Double)? {
        let req = VNDetectDocumentSegmentationRequest()
        guard (try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])) != nil,
              let results = req.results, !results.isEmpty else { return nil }

        var best: (rect: ScreenRect, score: Double)?
        for obs in results {
            // Require axis-aligned rectangular quadrature (<= 3° deviation from 90° at every corner).
            let pts: [CGPoint] = [obs.topLeft, obs.topRight, obs.bottomRight, obs.bottomLeft]
            guard isQuadratureWithin(pts, maxDeviationDeg: 3.0) else { continue }
            // Also require edges to be nearly horizontal/vertical (<= 3° tilt).
            let topAngle = abs(atan2(Double(obs.topRight.y - obs.topLeft.y), Double(obs.topRight.x - obs.topLeft.x))) * 180.0 / .pi
            let leftAngle = abs(atan2(Double(obs.topLeft.x - obs.bottomLeft.x), Double(obs.topLeft.y - obs.bottomLeft.y))) * 180.0 / .pi
            guard topAngle <= 3.0 && leftAngle <= 3.0 else { continue }

            let bb = obs.boundingBox
            let local = ScreenRect(
                x: max(0.0, min(1.0, Double(bb.minX))),
                y: max(0.0, min(1.0, 1.0 - Double(bb.maxY))),
                width: max(0.0, min(1.0, Double(bb.width))),
                height: max(0.0, min(1.0, Double(bb.height)))
            )
            let area = local.area
            guard area >= 0.08 && area <= 0.95 && local.width >= 0.15 && local.height >= 0.15 else { continue }
            guard coveredAXCount(local, in: passiveViewport, compactAX: compactAX) == 0 else { continue }

            let step = evaluateRectBorderStep(local, rgba: vpRGBA, n: gridN)
            guard acceptsSheetBorder(step, rect: local, minConsistency3: 0.65) else { continue }
            let score = Double(obs.confidence) * step.consistency * min(1.0, step.meanStep / 50.0) * (0.45 + 0.55 * area)
            if best == nil || score > best!.score {
                best = (local, score)
            }
        }
        return best
    }

    private static func isQuadratureWithin(_ quad: [CGPoint], maxDeviationDeg: Double) -> Bool {
        guard quad.count == 4 else { return false }
        for i in 0..<4 {
            let prev = quad[(i + 3) % 4]
            let curr = quad[i]
            let next = quad[(i + 1) % 4]
            let ux = Double(prev.x - curr.x), uy = Double(prev.y - curr.y)
            let vx = Double(next.x - curr.x), vy = Double(next.y - curr.y)
            let lu = hypot(ux, uy), lv = hypot(vx, vy)
            guard lu > 1e-4 && lv > 1e-4 else { return false }
            let cosVal = max(-1.0, min(1.0, (ux * vx + uy * vy) / (lu * lv)))
            let deg = acos(cosVal) * 180.0 / .pi
            if abs(deg - 90.0) > maxDeviationDeg { return false }
        }
        return true
    }

    /// Fast `< 1 ms` `128×128` luma/chroma border-projection step detector handling dark artboards, Preview pages,
    /// Keynote slides, 2-color transparency checkerboards, and small crisp paper rectangles down to `0.6%` of window
    /// area when surrounded by uniform neutral pasteboard.
    private static func detectSheetViaBorderProjection(
        vpRGBA: [UInt8], gridN n: Int,
        windowFrame: ScreenRect,
        passiveViewport: ScreenRect, compactAX: [ScreenRect]
    ) -> (rect: ScreenRect, score: Double, crispUniformHalo: Bool)? {
        guard vpRGBA.count >= n * n * 4, n >= 32 else { return nil }

        // Precompute block texture variance once (2×2 blocks on 128×128, 4×4 on 256×256; catches 2-color checkerboards).
        let blockSize = n >= 256 ? 4 : 2
        let blockShift = blockSize == 4 ? 2 : 1
        let bn = n / blockSize
        var blockContrast = [Int](repeating: 0, count: bn * bn)
        var pbBlockContrasts: [Int] = []
        pbBlockContrasts.reserveCapacity(bn * 4)
        vpRGBA.withUnsafeBufferPointer { pxBuf in
            blockContrast.withUnsafeMutableBufferPointer { bcBuf in
                let px = pxBuf.baseAddress!
                let bc = bcBuf.baseAddress!
                var by = 0
                while by < bn {
                    let yBase = by &* blockSize
                    let bcRow = by &* bn
                    var bx = 0
                    while bx < bn {
                        let xBase = bx &* blockSize
                        var minL = 255, maxL = 0
                        var dy = 0
                        while dy < blockSize {
                            let row = (yBase &+ dy) &* n &+ xBase
                            var dx = 0
                            while dx < blockSize {
                                let i = (row &+ dx) &* 4
                                let l = (Int(px[i]) &* 77 &+ Int(px[i &+ 1]) &* 150 &+ Int(px[i &+ 2]) &* 29) >> 8
                                if l < minL { minL = l }
                                if l > maxL { maxL = l }
                                dx &+= 1
                            }
                            dy &+= 1
                        }
                        let c = maxL &- minL
                        bc[bcRow &+ bx] = c
                        if bx == 0 || bx == bn &- 1 || by == 0 || by == bn &- 1 {
                            pbBlockContrasts.append(c)
                        }
                        bx &+= 1
                    }
                    by &+= 1
                }
            }
        }
        pbBlockContrasts.sort()
        let ringTexture = pbBlockContrasts.isEmpty ? 0 : pbBlockContrasts[pbBlockContrasts.count / 2]

        func samplePasteboard(bands: [(x0: Int, x1: Int, y0: Int, y1: Int)]) -> (r: Int, g: Int, b: Int, thresh: Int)? {
            var br: [UInt8] = [], bg: [UInt8] = [], bb: [UInt8] = []
            br.reserveCapacity(n * 8); bg.reserveCapacity(n * 8); bb.reserveCapacity(n * 8)
            vpRGBA.withUnsafeBufferPointer { pxBuf in
                let px = pxBuf.baseAddress!
                for b in bands where b.x0 <= b.x1 && b.y0 <= b.y1 {
                    var y = b.y0
                    while y <= b.y1 {
                        let row = y &* n
                        var x = b.x0
                        while x <= b.x1 {
                            let i = (row &+ x) &* 4
                            br.append(px[i]); bg.append(px[i &+ 1]); bb.append(px[i &+ 2])
                            x &+= 1
                        }
                        y &+= 1
                    }
                }
            }
            guard !br.isEmpty else { return nil }
            br.sort(); bg.sort(); bb.sort()
            let pbR = Int(br[br.count / 2])
            let pbG = Int(bg[bg.count / 2])
            let pbB = Int(bb[bb.count / 2])

            var pbDists: [Int] = []
            pbDists.reserveCapacity(br.count)
            vpRGBA.withUnsafeBufferPointer { pxBuf in
                let px = pxBuf.baseAddress!
                for b in bands where b.x0 <= b.x1 && b.y0 <= b.y1 {
                    var y = b.y0
                    while y <= b.y1 {
                        let row = y &* n
                        var x = b.x0
                        while x <= b.x1 {
                            let i = (row &+ x) &* 4
                            pbDists.append(abs(Int(px[i]) &- pbR) &+ abs(Int(px[i &+ 1]) &- pbG) &+ abs(Int(px[i &+ 2]) &- pbB))
                            x &+= 1
                        }
                        y &+= 1
                    }
                }
            }
            pbDists.sort()
            let pbSpread = pbDists[min(pbDists.count - 1, (pbDists.count * 85) / 100)]
            let distThresh = max(24, min(90, pbSpread * 2 + 16))
            return (pbR, pbG, pbB, distThresh)
        }

        func projectSheet(pbR: Int, pbG: Int, pbB: Int, distThresh: Int, pbTexture: Int,
                          maxRowFrac: Double, maxColFrac: Double) -> (rect: ScreenRect, score: Double)? {
            var isSheet = [UInt8](repeating: 0, count: n * n)
            var rowFrac = [Double](repeating: 0, count: n)
            let fullSpan = Double(max(1, n))
            let allowTex = pbTexture <= 8
            let bnMax = bn &- 1
            vpRGBA.withUnsafeBufferPointer { pxBuf in
                blockContrast.withUnsafeBufferPointer { bcBuf in
                    isSheet.withUnsafeMutableBufferPointer { shBuf in
                        let px = pxBuf.baseAddress!, bc = bcBuf.baseAddress!, sh = shBuf.baseAddress!
                        var y = 0
                        while y < n {
                            let by = y >> blockShift
                            let byRow = (by < bnMax ? by : bnMax) &* bn
                            let row = y &* n
                            var count = 0
                            var x = 0
                            while x < n {
                                let i = (row &+ x) &* 4
                                let d = abs(Int(px[i]) &- pbR) &+ abs(Int(px[i &+ 1]) &- pbG) &+ abs(Int(px[i &+ 2]) &- pbB)
                                let bx = x >> blockShift
                                if d > distThresh || (allowTex && bc[byRow &+ (bx < bnMax ? bx : bnMax)] >= 20) {
                                    sh[row &+ x] = 1
                                    count &+= 1
                                }
                                x &+= 1
                            }
                            let frac = Double(count) / fullSpan
                            rowFrac[y] = frac <= maxRowFrac ? frac : 0.0
                            y &+= 1
                        }
                    }
                }
            }
            guard let (rawY0, rawY1) = longestRun(rowFrac, threshold: 0.16, range: 0..<n) else { return nil }

            var colFrac = [Double](repeating: 0, count: n)
            let ySpan = Double(max(1, rawY1 - rawY0 + 1))
            isSheet.withUnsafeBufferPointer { shBuf in
                let sh = shBuf.baseAddress!
                var x = 0
                while x < n {
                    var count = 0
                    var y = rawY0
                    while y <= rawY1 {
                        if sh[y &* n &+ x] == 1 { count &+= 1 }
                        y &+= 1
                    }
                    let frac = Double(count) / ySpan
                    colFrac[x] = frac <= maxColFrac ? frac : 0.0
                    x &+= 1
                }
            }
            guard let (rawX0, rawX1) = longestRun(colFrac, threshold: 0.16, range: 0..<n) else { return nil }

            let snapRadius = max(2, n / 64)
            let edgeMargin = max(2, n / 85)
            // 4. Snap each non-flush edge within ±snapRadius to the maximum 1D border gradient projection.
            func snapX(_ xInit: Int) -> Int {
                var bestX = xInit, bestVal = -1
                let lo = max(1, xInit - snapRadius), hi = min(n - 2, xInit + snapRadius)
                vpRGBA.withUnsafeBufferPointer { pxBuf in
                    let px = pxBuf.baseAddress!
                    var x = lo
                    while x <= hi {
                        var sum = 0
                        var y = rawY0
                        while y <= rawY1 {
                            let row = y &* n
                            let iL = (row &+ x &- 1) &* 4
                            let iR = (row &+ x &+ 1) &* 4
                            sum &+= abs(Int(px[iR]) &- Int(px[iL]))
                                &+ abs(Int(px[iR &+ 1]) &- Int(px[iL &+ 1]))
                                &+ abs(Int(px[iR &+ 2]) &- Int(px[iL &+ 2]))
                            y &+= 1
                        }
                        if sum > bestVal { bestVal = sum; bestX = x }
                        x &+= 1
                    }
                }
                return bestX
            }
            func snapY(_ yInit: Int) -> Int {
                var bestY = yInit, bestVal = -1
                let lo = max(1, yInit - snapRadius), hi = min(n - 2, yInit + snapRadius)
                vpRGBA.withUnsafeBufferPointer { pxBuf in
                    let px = pxBuf.baseAddress!
                    var y = lo
                    while y <= hi {
                        var sum = 0
                        let uRow = (y &- 1) &* n
                        let dRow = (y &+ 1) &* n
                        var x = rawX0
                        while x <= rawX1 {
                            let iU = (uRow &+ x) &* 4
                            let iD = (dRow &+ x) &* 4
                            sum &+= abs(Int(px[iD]) &- Int(px[iU]))
                                &+ abs(Int(px[iD &+ 1]) &- Int(px[iU &+ 1]))
                                &+ abs(Int(px[iD &+ 2]) &- Int(px[iU &+ 2]))
                            x &+= 1
                        }
                        if sum > bestVal { bestVal = sum; bestY = y }
                        y &+= 1
                    }
                }
                return bestY
            }

            let x0 = rawX0 >= edgeMargin ? snapX(rawX0) : 0
            let x1 = rawX1 <= n - 1 - edgeMargin ? snapX(rawX1) : (n - 1)
            let y0 = rawY0 >= edgeMargin ? snapY(rawY0) : 0
            let y1 = rawY1 <= n - 1 - edgeMargin ? snapY(rawY1) : (n - 1)
            let minGridSpan = max(10, n / 10)
            guard x1 > x0 + minGridSpan && y1 > y0 + minGridSpan else { return nil }

            let local = ScreenRect(
                x: Double(x0) / Double(n),
                y: Double(y0) / Double(n),
                width: Double(x1 - x0 + 1) / Double(n),
                height: Double(y1 - y0 + 1) / Double(n)
            )
            let area = local.area
            guard area >= 0.08 && area <= 0.92 && local.width >= 0.15 && local.height >= 0.15 else { return nil }
            guard coveredAXCount(local, in: passiveViewport, compactAX: compactAX) == 0 else { return nil }

            // 5. Verify straight high-contrast step across non-flush interior sides (handles both 3/4-sided sheets and
            //    2-opposing-sided Fit-View sheets while rejecting blobs and full-bleed infinite canvases).
            let step = evaluateRectBorderStep(local, rgba: vpRGBA, n: n)
            guard acceptsSheetBorder(step, rect: local, minConsistency3: 0.68) else { return nil }

            // Confirm interior occupancy is reasonably sheet-like (either filled or crisp 4-edge frame).
            let totalInside = max(1, (x1 - x0 + 1) * (y1 - y0 + 1))
            let insideCount: Int = isSheet.withUnsafeBufferPointer { shBuf in
                let sh = shBuf.baseAddress!
                var cnt = 0
                var y = y0
                while y <= y1 {
                    let row = y &* n
                    var x = x0
                    while x <= x1 {
                        if sh[row &+ x] == 1 { cnt &+= 1 }
                        x &+= 1
                    }
                    y &+= 1
                }
                return cnt
            }
            let fillRatio = Double(insideCount) / Double(totalInside)
            guard fillRatio >= 0.65 || (step.strongEdges == 4 && step.consistency >= 0.80) else { return nil }

            let edgeBonus = step.strongEdges >= 3 ? 1.0 : 0.65
            let score = edgeBonus * step.consistency * min(1.0, step.meanStep / 50.0) * (0.45 + 0.55 * area) * (0.7 + 0.3 * fillRatio)
            return (local, score)
        }

        var best: (rect: ScreenRect, score: Double)?
        func consider(_ cand: (rect: ScreenRect, score: Double)?) {
            guard let cand else { return }
            if best == nil || cand.score > best!.score { best = cand }
        }

        // Helper: measures how uniformly the surrounding pasteboard halo matches `(pbR, pbG, pbB)` across non-flush sides.
        // Skip at least 3 downscaled grid cells outside the candidate paper bbox so 1–4 px canvas borders and soft
        // drop shadows (including adjacent 2×2 block-contrast cells) never contaminate the surrounding pasteboard halo.
        let haloInnerGap = max(3, n / 42)
        let haloOuterBand = max(haloInnerGap + 4, n / 18)
        let haloMargin = max(haloInnerGap + 1, n / 32)
        func haloUniformity(
            minX: Int, maxX: Int, minY: Int, maxY: Int,
            pbR: Int, pbG: Int, pbB: Int, requireAllFourSides: Bool
        ) -> (overall: Double, minSide: Double, sidesMeasured: Int) {
            let innerGap = haloInnerGap
            let outerBand = haloOuterBand
            let bands: [(x0: Int, x1: Int, y0: Int, y1: Int, marginOK: Bool)] = [
                (max(0, minX - innerGap), min(n - 1, maxX + innerGap), max(0, minY - outerBand), minY - innerGap - 1, minY >= haloMargin),
                (max(0, minX - innerGap), min(n - 1, maxX + innerGap), maxY + innerGap + 1, min(n - 1, maxY + outerBand), maxY <= n - 1 - haloMargin),
                (max(0, minX - outerBand), minX - innerGap - 1, max(0, minY - innerGap), min(n - 1, maxY + innerGap), minX >= haloMargin),
                (maxX + innerGap + 1, min(n - 1, maxX + outerBand), max(0, minY - innerGap), min(n - 1, maxY + innerGap), maxX <= n - 1 - haloMargin),
            ]
            var allTotal = 0, allMatch = 0
            var minSideFrac = 1.0
            var measured = 0
            let bnMax = bn &- 1
            let earlyAbort: Bool = vpRGBA.withUnsafeBufferPointer { pxBuf in
                blockContrast.withUnsafeBufferPointer { bcBuf in
                    let px = pxBuf.baseAddress!, bc = bcBuf.baseAddress!
                    for band in bands {
                        guard band.marginOK, band.x0 <= band.x1, band.y0 <= band.y1 else {
                            if requireAllFourSides { return true }
                            continue
                        }
                        var sideTotal = 0, sideMatch = 0
                        var y = band.y0
                        while y <= band.y1 {
                            let row = y &* n
                            let by = y >> blockShift
                            let byRow = (by < bnMax ? by : bnMax) &* bn
                            var x = band.x0
                            while x <= band.x1 {
                                let i = (row &+ x) &* 4
                                let d = abs(Int(px[i]) &- pbR) &+ abs(Int(px[i &+ 1]) &- pbG) &+ abs(Int(px[i &+ 2]) &- pbB)
                                sideTotal &+= 1
                                let bx = x >> blockShift
                                if d <= 20 && bc[byRow &+ (bx < bnMax ? bx : bnMax)] <= 12 { sideMatch &+= 1 }
                                x &+= 1
                            }
                            y &+= 1
                        }
                        guard sideTotal > 0 else {
                            if requireAllFourSides { return true }
                            continue
                        }
                        let frac = Double(sideMatch) / Double(sideTotal)
                        if frac < minSideFrac { minSideFrac = frac }
                        allTotal &+= sideTotal
                        allMatch &+= sideMatch
                        measured &+= 1
                    }
                    return false
                }
            }
            if earlyAbort { return (0, 0, 0) }
            guard measured > 0, allTotal > 0 else { return (0, 0, 0) }
            if requireAllFourSides && measured < 4 { return (0, 0, measured) }
            return (Double(allMatch) / Double(allTotal), minSideFrac, measured)
        }

        func hasUniformHalo(_ cand: (rect: ScreenRect, score: Double)?, requireAllFourSides: Bool = false) -> Bool {
            guard let existing = cand else { return false }
            let bx0 = max(0, min(n - 1, Int((existing.rect.minX * Double(n)).rounded())))
            let by0 = max(0, min(n - 1, Int((existing.rect.minY * Double(n)).rounded())))
            let bx1 = max(bx0 + 1, min(n - 1, Int((existing.rect.maxX * Double(n)).rounded()) - 1))
            let by1 = max(by0 + 1, min(n - 1, Int((existing.rect.maxY * Double(n)).rounded()) - 1))
            let haloBands: [(x0: Int, x1: Int, y0: Int, y1: Int)] = [
                (bx0, bx1, max(0, by0 - haloOuterBand), by0 - haloInnerGap - 1),
                (bx0, bx1, by1 + haloInnerGap + 1, min(n - 1, by1 + haloOuterBand)),
                (max(0, bx0 - haloOuterBand), bx0 - haloInnerGap - 1, by0, by1),
                (bx1 + haloInnerGap + 1, min(n - 1, bx1 + haloOuterBand), by0, by1),
            ]
            guard let pb = samplePasteboard(bands: haloBands) else { return false }
            let h = haloUniformity(
                minX: bx0, maxX: bx1, minY: by0, maxY: by1,
                pbR: pb.r, pbG: pb.g, pbB: pb.b,
                requireAllFourSides: requireAllFourSides
            )
            return h.sidesMeasured >= (requireAllFourSides ? 4 : 2) && h.overall >= 0.85 && h.minSide >= 0.78
        }

        // Pass 1: standard 4-side outer ring median.
        let ringW = max(2, n / 85)
        let outerRingBands: [(x0: Int, x1: Int, y0: Int, y1: Int)] = [
            (0, n - 1, 0, ringW - 1),
            (0, n - 1, n - ringW, n - 1),
            (0, ringW - 1, ringW, n - 1 - ringW),
            (n - ringW, n - 1, ringW, n - 1 - ringW),
        ]
        let outerPB = samplePasteboard(bands: outerRingBands)
        if let pb = outerPB {
            consider(projectSheet(pbR: pb.r, pbG: pb.g, pbB: pb.b, distThresh: pb.thresh, pbTexture: ringTexture,
                                  maxRowFrac: 1.0, maxColFrac: 1.0))
        }
        // Fast-exit when Pass 1 already bound a crisp 4-sided sheet surrounded cleanly by uniform pasteboard
        // (2-sided flush strips still run Pass 2A/2B to detect sheets framed by full-width tab/status bars).
        if let hit = best, hasUniformHalo(hit, requireAllFourSides: true) {
            return (hit.rect, hit.score, true)
        }

        // Pass 2A: portrait sheet flanked by left+right pasteboard with full-width top/bottom chrome bars (tab/status bars).
        let sideW = max(2, n / 64)
        let yMargin = n / 6
        if let pb = samplePasteboard(bands: [
            (0, sideW - 1, yMargin, n - yMargin - 1),
            (n - sideW, n - 1, yMargin, n - yMargin - 1),
        ]) {
            consider(projectSheet(pbR: pb.r, pbG: pb.g, pbB: pb.b, distThresh: pb.thresh, pbTexture: ringTexture,
                                  maxRowFrac: 0.94, maxColFrac: 1.0))
        }

        // Pass 2B: landscape sheet flanked by top+bottom pasteboard with full-height left/right chrome bars.
        let xMargin = n / 6
        if let pb = samplePasteboard(bands: [
            (xMargin, n - xMargin - 1, 0, sideW - 1),
            (xMargin, n - xMargin - 1, n - sideW, n - 1),
        ]) {
            consider(projectSheet(pbR: pb.r, pbG: pb.g, pbB: pb.b, distThresh: pb.thresh, pbTexture: ringTexture,
                                  maxRowFrac: 1.0, maxColFrac: 0.94))
        }

        let bestHasUniformHalo = hasUniformHalo(best)

        // Pass 3: Crisp small paper rectangles down to 0.6% of window area surrounded by uniform neutral pasteboard
        // (e.g. 256×256 or 128×128 pt animation canvases centered inside a 1728×1020 workspace).
        if best == nil || !bestHasUniformHalo {
            let enclosingRect = best?.rect
            let totalCells = n * n
            let smallMargin = max(2, n / 64)
            let smallMinSpan = max(6, n / 25)
            var isSheet = [UInt8](repeating: 0, count: totalCells)
            var visited = [UInt8](repeating: 0, count: totalCells)
            var stackBuf = [Int](repeating: 0, count: totalCells)

            func findSmallSheet(for pb: (r: Int, g: Int, b: Int)) -> (rect: ScreenRect, score: Double)? {
                // Skip pure-white background so small dark drawings on a borderless white canvas never bind as sheets.
                guard !(pb.r >= 248 && pb.g >= 248 && pb.b >= 248) else { return nil }
                var sheetPx = 0
                let bnMax = bn &- 1
                vpRGBA.withUnsafeBufferPointer { pxBuf in
                    blockContrast.withUnsafeBufferPointer { bcBuf in
                        isSheet.withUnsafeMutableBufferPointer { shBuf in
                            let px = pxBuf.baseAddress!, bc = bcBuf.baseAddress!, sh = shBuf.baseAddress!
                            var y = 0
                            while y < n {
                                let by = y >> blockShift
                                let byRow = (by < bnMax ? by : bnMax) &* bn
                                let row = y &* n
                                var x = 0
                                while x < n {
                                    let idx = row &+ x
                                    let i = idx &* 4
                                    let d = abs(Int(px[i]) &- pb.r) &+ abs(Int(px[i &+ 1]) &- pb.g) &+ abs(Int(px[i &+ 2]) &- pb.b)
                                    let bx = x >> blockShift
                                    if d > 24 || bc[byRow &+ (bx < bnMax ? bx : bnMax)] >= 20 {
                                        sh[idx] = 1
                                        sheetPx &+= 1
                                    } else {
                                        sh[idx] = 0
                                    }
                                    x &+= 1
                                }
                                y &+= 1
                            }
                        }
                    }
                }
                guard sheetPx > 0, Double(sheetPx) / Double(totalCells) <= 0.85 else { return nil }

                var candidateBoxes: [(minX: Int, maxX: Int, minY: Int, maxY: Int)] = []
                visited.withUnsafeMutableBufferPointer { visBuf in
                    visBuf.initialize(repeating: 0)
                    isSheet.withUnsafeBufferPointer { shBuf in
                        stackBuf.withUnsafeMutableBufferPointer { stkBuf in
                            vpRGBA.withUnsafeBufferPointer { pxBuf in
                                let vis = visBuf.baseAddress!, sh = shBuf.baseAddress!
                                let stk = stkBuf.baseAddress!, px = pxBuf.baseAddress!
                                let nMinusMargin = n &- smallMargin
                                var start = 0
                                while start < totalCells {
                                    if sh[start] == 1 && vis[start] == 0 {
                                        vis[start] = 1
                                        var sp = 0
                                        stk[sp] = start; sp &+= 1
                                        let sy0 = start / n
                                        let sx0 = start &- sy0 &* n
                                        var minX = sx0, maxX = sx0, minY = sy0, maxY = sy0
                                        var touchesEdge = false
                                        while sp > 0 {
                                            sp &-= 1
                                            let p = stk[sp]
                                            let cy = p / n
                                            let cx = p &- cy &* n
                                            if cx < minX { minX = cx }; if cx > maxX { maxX = cx }
                                            if cy < minY { minY = cy }; if cy > maxY { maxY = cy }
                                            if cx < smallMargin || cx >= nMinusMargin || cy < smallMargin || cy >= nMinusMargin { touchesEdge = true }
                                            if cx > 0 {
                                                let q = p &- 1
                                                if sh[q] == 1 && vis[q] == 0 { vis[q] = 1; stk[sp] = q; sp &+= 1 }
                                            }
                                            if cx &+ 1 < n {
                                                let q = p &+ 1
                                                if sh[q] == 1 && vis[q] == 0 { vis[q] = 1; stk[sp] = q; sp &+= 1 }
                                            }
                                            if cy > 0 {
                                                let q = p &- n
                                                if sh[q] == 1 && vis[q] == 0 { vis[q] = 1; stk[sp] = q; sp &+= 1 }
                                            }
                                            if cy &+ 1 < n {
                                                let q = p &+ n
                                                if sh[q] == 1 && vis[q] == 0 { vis[q] = 1; stk[sp] = q; sp &+= 1 }
                                            }
                                        }
                                        if !touchesEdge {
                                            // Trim block-contrast bleed on outer edges so bounds snap to exact pixel edges
                                            // (a 2-color transparency checkerboard still has ~50% contrasting pixels per row/col).
                                            func rowColorFrac(_ y: Int, _ x0: Int, _ x1: Int) -> Double {
                                                var hits = 0
                                                let row = y &* n
                                                var x = x0
                                                while x <= x1 {
                                                    let i = (row &+ x) &* 4
                                                    let d = abs(Int(px[i]) &- pb.r) &+ abs(Int(px[i &+ 1]) &- pb.g) &+ abs(Int(px[i &+ 2]) &- pb.b)
                                                    if d > 24 { hits &+= 1 }
                                                    x &+= 1
                                                }
                                                return Double(hits) / Double(max(1, x1 &- x0 &+ 1))
                                            }
                                            func colColorFrac(_ x: Int, _ y0: Int, _ y1: Int) -> Double {
                                                var hits = 0
                                                var y = y0
                                                while y <= y1 {
                                                    let i = (y &* n &+ x) &* 4
                                                    let d = abs(Int(px[i]) &- pb.r) &+ abs(Int(px[i &+ 1]) &- pb.g) &+ abs(Int(px[i &+ 2]) &- pb.b)
                                                    if d > 24 { hits &+= 1 }
                                                    y &+= 1
                                                }
                                                return Double(hits) / Double(max(1, y1 &- y0 &+ 1))
                                            }
                                            while minY < maxY && rowColorFrac(minY, minX, maxX) < 0.35 { minY &+= 1 }
                                            while maxY > minY && rowColorFrac(maxY, minX, maxX) < 0.35 { maxY &-= 1 }
                                            while minX < maxX && colColorFrac(minX, minY, maxY) < 0.35 { minX &+= 1 }
                                            while maxX > minX && colColorFrac(maxX, minY, maxY) < 0.35 { maxX &-= 1 }
                                            if (maxX &- minX &+ 1) >= smallMinSpan && (maxY &- minY &+ 1) >= smallMinSpan {
                                                candidateBoxes.append((minX, maxX, minY, maxY))
                                            }
                                        }
                                    }
                                    start &+= 1
                                }
                            }
                        }
                    }
                }

                var found: (rect: ScreenRect, score: Double)?
                for box in candidateBoxes {
                    let minX = box.minX, maxX = box.maxX, minY = box.minY, maxY = box.maxY
                    let bw = maxX - minX + 1
                    let bh = maxY - minY + 1
                    let local = ScreenRect(
                        x: Double(minX) / Double(n),
                        y: Double(minY) / Double(n),
                        width: Double(bw) / Double(n),
                        height: Double(bh) / Double(n)
                    )
                    if let enclosing = enclosingRect {
                        // When refining a cluttered-exterior pasteboard rect, require the crisp paper to sit inside it.
                        guard local.minX >= enclosing.minX - 0.01 && local.maxX <= enclosing.maxX + 0.01
                            && local.minY >= enclosing.minY - 0.01 && local.maxY <= enclosing.maxY + 0.01
                            && local.area < enclosing.area * 0.9 else { continue }
                    }
                    let winAreaFrac = local.area * passiveViewport.area
                    guard winAreaFrac >= 0.006 && local.area <= 0.92 else { continue }
                    let physW = local.width * passiveViewport.width * max(1.0, windowFrame.width)
                    let physH = local.height * passiveViewport.height * max(1.0, windowFrame.height)
                    let aspect = max(physW, physH) / max(1.0, min(physW, physH))
                    guard aspect <= 5.0 else { continue }
                    guard coveredAXCount(local, in: passiveViewport, compactAX: compactAX) == 0 else { continue }

                    // Require filled axis-aligned rectangle (corners filled, rejecting circles/diagonal strokes).
                    let cornerInset = max(1, min(2, min(bw, bh) / 4))
                    let (insideCount, cornersFilled): (Int, Bool) = isSheet.withUnsafeBufferPointer { shBuf in
                        let sh = shBuf.baseAddress!
                        let cOK = sh[(minY &+ cornerInset) &* n &+ (minX &+ cornerInset)] == 1
                            && sh[(minY &+ cornerInset) &* n &+ (maxX &- cornerInset)] == 1
                            && sh[(maxY &- cornerInset) &* n &+ (minX &+ cornerInset)] == 1
                            && sh[(maxY &- cornerInset) &* n &+ (maxX &- cornerInset)] == 1
                        guard cOK else { return (0, false) }
                        var cnt = 0
                        var y = minY
                        while y <= maxY {
                            let row = y &* n
                            var x = minX
                            while x <= maxX {
                                if sh[row &+ x] == 1 { cnt &+= 1 }
                                x &+= 1
                            }
                            y &+= 1
                        }
                        return (cnt, true)
                    }
                    let fillRatio = Double(insideCount) / Double(max(1, bw * bh))
                    guard cornersFilled, fillRatio >= 0.78 else { continue }

                    let step = evaluateRectBorderStep(local, rgba: vpRGBA, n: n)
                    guard step.measuredEdges == 4 && step.strongEdges == 4
                        && step.consistency >= 0.85 && step.meanStep >= 28 else { continue }

                    let halo = haloUniformity(
                        minX: minX, maxX: maxX, minY: minY, maxY: maxY,
                        pbR: pb.r, pbG: pb.g, pbB: pb.b, requireAllFourSides: true
                    )
                    guard halo.overall >= 0.88 && halo.minSide >= 0.80 else { continue }

                    let score = step.consistency * min(1.0, step.meanStep / 50.0) * halo.overall
                        * (0.45 + 0.55 * min(1.0, local.area)) * (0.7 + 0.3 * fillRatio)
                    if found == nil || score > found!.score {
                        found = (local, score)
                    }
                }
                return found
            }

            // Try outer-ring pasteboard first; if it already yields a strong crisp sheet, skip central histogram.
            var smallBest: (rect: ScreenRect, score: Double)?
            var triedOuter: (r: Int, g: Int, b: Int)?
            if let outerPB,
               ringTexture <= 8,
               max(outerPB.r, max(outerPB.g, outerPB.b)) - min(outerPB.r, min(outerPB.g, outerPB.b)) <= 32 {
                triedOuter = (outerPB.r, outerPB.g, outerPB.b)
                smallBest = findSmallSheet(for: (outerPB.r, outerPB.g, outerPB.b))
            }

            // Fallback: dominant flat neutral color in central viewport (handles unsubtracted dark docks/toolbars).
            if smallBest == nil {
                var bucketCount = [Int](repeating: 0, count: 4096)
                var bucketSumR = [Int](repeating: 0, count: 4096)
                var bucketSumG = [Int](repeating: 0, count: 4096)
                var bucketSumB = [Int](repeating: 0, count: 4096)
                var bestBucket = -1, bestBucketCount = 0
                let yLo = n / 8, yHi = n - yLo
                let xLo = n / 8, xHi = n - xLo
                let sampleStride = n >= 256 ? 2 : 1
                let minBucketSamples = n >= 256 ? 256 : 192
                let bnMax = bn &- 1
                vpRGBA.withUnsafeBufferPointer { pxBuf in
                    blockContrast.withUnsafeBufferPointer { bcBuf in
                        bucketCount.withUnsafeMutableBufferPointer { cntBuf in
                            bucketSumR.withUnsafeMutableBufferPointer { sRBuf in
                                bucketSumG.withUnsafeMutableBufferPointer { sGBuf in
                                    bucketSumB.withUnsafeMutableBufferPointer { sBBuf in
                                        let px = pxBuf.baseAddress!, bc = bcBuf.baseAddress!
                                        let cnt = cntBuf.baseAddress!, sR = sRBuf.baseAddress!
                                        let sG = sGBuf.baseAddress!, sB = sBBuf.baseAddress!
                                        var sy = yLo
                                        while sy < yHi {
                                            let by = sy >> blockShift
                                            let byRow = (by < bnMax ? by : bnMax) &* bn
                                            let row = sy &* n
                                            var sx = xLo
                                            while sx < xHi {
                                                let bx = sx >> blockShift
                                                if bc[byRow &+ (bx < bnMax ? bx : bnMax)] <= 8 {
                                                    let i = (row &+ sx) &* 4
                                                    let r = Int(px[i]), g = Int(px[i &+ 1]), b = Int(px[i &+ 2])
                                                    let mx = r >= g ? (r >= b ? r : b) : (g >= b ? g : b)
                                                    let mn = r <= g ? (r <= b ? r : b) : (g <= b ? g : b)
                                                    if mx &- mn <= 32 {
                                                        let key = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4)
                                                        let c = cnt[key] &+ 1
                                                        cnt[key] = c
                                                        sR[key] &+= r; sG[key] &+= g; sB[key] &+= b
                                                        if c > bestBucketCount {
                                                            bestBucketCount = c
                                                            bestBucket = key
                                                        }
                                                    }
                                                }
                                                sx &+= sampleStride
                                            }
                                            sy &+= sampleStride
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                if bestBucket >= 0, bestBucketCount >= minBucketSamples {
                    let cr = bucketSumR[bestBucket] / bestBucketCount
                    let cg = bucketSumG[bestBucket] / bestBucketCount
                    let cb = bucketSumB[bestBucket] / bestBucketCount
                    let isDup = triedOuter.map { abs($0.r - cr) + abs($0.g - cg) + abs($0.b - cb) <= 12 } ?? false
                    if !isDup {
                        smallBest = findSmallSheet(for: (cr, cg, cb))
                    }
                }
            }

            if let smallBest {
                return (smallBest.rect, smallBest.score, true)
            }
        }

        return best.map { ($0.rect, $0.score, bestHasUniformHalo) }
    }

    private static func longestRun(_ values: [Double], threshold: Double, range: Range<Int>) -> (Int, Int)? {
        var bestStart = -1, bestEnd = -1
        var curStart = -1
        for i in range {
            if values[i] >= threshold {
                if curStart < 0 { curStart = i }
                if i - curStart > bestEnd - bestStart {
                    bestStart = curStart
                    bestEnd = i
                }
            } else {
                curStart = -1
            }
        }
        guard bestStart >= 0, bestEnd > bestStart else { return nil }
        return (bestStart, bestEnd)
    }

    private struct RectBorderStep {
        let strongEdges: Int
        let measuredEdges: Int
        let opposingPair: Bool
        let consistency: Double
        let meanStep: Double
    }

    private static func acceptsSheetBorder(_ step: RectBorderStep, rect: ScreenRect, minConsistency3: Double) -> Bool {
        guard (1.0 - rect.area) >= 0.08 else { return false }
        if step.measuredEdges >= 3 {
            return step.strongEdges >= 3 && step.consistency >= minConsistency3
        }
        if step.measuredEdges == 2 {
            return step.strongEdges == 2 && step.opposingPair && step.consistency >= 0.75
        }
        return false
    }

    /// Evaluates how strongly and consistently the non-flush interior edges of `rect` exhibit a straight pasteboard→sheet contrast step.
    private static func evaluateRectBorderStep(_ rect: ScreenRect, rgba: [UInt8], n: Int) -> RectBorderStep {
        let x0 = max(0, min(n - 1, Int((rect.minX * Double(n)).rounded())))
        let y0 = max(0, min(n - 1, Int((rect.minY * Double(n)).rounded())))
        let x1 = max(x0 + 1, min(n - 1, Int((rect.maxX * Double(n)).rounded()) - 1))
        let y1 = max(y0 + 1, min(n - 1, Int((rect.maxY * Double(n)).rounded()) - 1))
        let probeOffset = n >= 256 ? 3 : 2
        let opposingMargin = n >= 256 ? 8 : 4

        return rgba.withUnsafeBufferPointer { px in
            func pixelDiff(_ ax: Int, _ ay: Int, _ bx: Int, _ by: Int) -> Int {
                let cx0 = max(0, min(n - 1, ax)), cy0 = max(0, min(n - 1, ay))
                let cx1 = max(0, min(n - 1, bx)), cy1 = max(0, min(n - 1, by))
                let i0 = (cy0 * n + cx0) * 4, i1 = (cy1 * n + cx1) * 4
                return abs(Int(px[i1]) - Int(px[i0]))
                    + abs(Int(px[i1 + 1]) - Int(px[i0 + 1]))
                    + abs(Int(px[i1 + 2]) - Int(px[i0 + 2]))
            }

            // Also check 3×3 local luma spread jump (catches checkerboard sheet borders).
            func localSpread(_ cx: Int, _ cy: Int) -> Int {
                var minL = 255, maxL = 0
                for dy in -1...1 {
                    let y = max(0, min(n - 1, cy + dy))
                    let row = y * n
                    for dx in -1...1 {
                        let x = max(0, min(n - 1, cx + dx))
                        let i = (row + x) * 4
                        let l = (Int(px[i]) * 77 + Int(px[i + 1]) * 150 + Int(px[i + 2]) * 29) >> 8
                        if l < minL { minL = l }
                        if l > maxL { maxL = l }
                    }
                }
                return maxL - minL
            }

            var strongEdges = 0
            var consistencySum = 0.0
            var stepSum = 0.0
            var measuredEdges = 0
            var topStrong = false, bottomStrong = false, leftStrong = false, rightStrong = false

            // Top edge
            if y0 >= probeOffset {
                var hits = 0, total = 0, sumD = 0
                let inset = max(1, (x1 - x0) / 10)
                for x in (x0 + inset)...max(x0 + inset, x1 - inset) {
                    let d = pixelDiff(x, y0 - probeOffset, x, min(n - 1, y0 + probeOffset))
                    let texJump = abs(localSpread(x, min(n - 1, y0 + probeOffset)) - localSpread(x, y0 - probeOffset))
                    let eff = max(d, texJump * 2)
                    if eff >= 22 { hits += 1 }
                    sumD += eff; total += 1
                }
                if total > 0 {
                    let c = Double(hits) / Double(total)
                    consistencySum += c; stepSum += Double(sumD) / Double(total); measuredEdges += 1
                    if c >= 0.65 { strongEdges += 1; topStrong = true }
                }
            }
            // Bottom edge
            if y1 <= n - 1 - probeOffset {
                var hits = 0, total = 0, sumD = 0
                let inset = max(1, (x1 - x0) / 10)
                for x in (x0 + inset)...max(x0 + inset, x1 - inset) {
                    let d = pixelDiff(x, y1 + probeOffset, x, max(0, y1 - probeOffset))
                    let texJump = abs(localSpread(x, max(0, y1 - probeOffset)) - localSpread(x, y1 + probeOffset))
                    let eff = max(d, texJump * 2)
                    if eff >= 22 { hits += 1 }
                    sumD += eff; total += 1
                }
                if total > 0 {
                    let c = Double(hits) / Double(total)
                    consistencySum += c; stepSum += Double(sumD) / Double(total); measuredEdges += 1
                    if c >= 0.65 { strongEdges += 1; bottomStrong = true }
                }
            }
            // Left edge
            if x0 >= probeOffset {
                var hits = 0, total = 0, sumD = 0
                let inset = max(1, (y1 - y0) / 10)
                for y in (y0 + inset)...max(y0 + inset, y1 - inset) {
                    let d = pixelDiff(x0 - probeOffset, y, min(n - 1, x0 + probeOffset), y)
                    let texJump = abs(localSpread(min(n - 1, x0 + probeOffset), y) - localSpread(x0 - probeOffset, y))
                    let eff = max(d, texJump * 2)
                    if eff >= 22 { hits += 1 }
                    sumD += eff; total += 1
                }
                if total > 0 {
                    let c = Double(hits) / Double(total)
                    consistencySum += c; stepSum += Double(sumD) / Double(total); measuredEdges += 1
                    if c >= 0.65 { strongEdges += 1; leftStrong = true }
                }
            }
            // Right edge
            if x1 <= n - 1 - probeOffset {
                var hits = 0, total = 0, sumD = 0
                let inset = max(1, (y1 - y0) / 10)
                for y in (y0 + inset)...max(y0 + inset, y1 - inset) {
                    let d = pixelDiff(x1 + probeOffset, y, max(0, x1 - probeOffset), y)
                    let texJump = abs(localSpread(max(0, x1 - probeOffset), y) - localSpread(x1 + probeOffset, y))
                    let eff = max(d, texJump * 2)
                    if eff >= 22 { hits += 1 }
                    sumD += eff; total += 1
                }
                if total > 0 {
                    let c = Double(hits) / Double(total)
                    consistencySum += c; stepSum += Double(sumD) / Double(total); measuredEdges += 1
                    if c >= 0.65 { strongEdges += 1; rightStrong = true }
                }
            }

            guard measuredEdges > 0 else {
                return RectBorderStep(strongEdges: 0, measuredEdges: 0, opposingPair: false, consistency: 0, meanStep: 0)
            }
            let opposing = (leftStrong && rightStrong && x0 >= opposingMargin && x1 <= n - 1 - opposingMargin)
                || (topStrong && bottomStrong && y0 >= opposingMargin && y1 <= n - 1 - opposingMargin)
            return RectBorderStep(
                strongEdges: strongEdges,
                measuredEdges: measuredEdges,
                opposingPair: opposing,
                consistency: consistencySum / Double(measuredEdges),
                meanStep: stepSum / Double(measuredEdges)
            )
        }
    }

    // MARK: - Wave 2: ~50 ms `CanvasTopology` Gap/Leak Analyzer + Felzenszwalb DT Seeds

    /// Read-only Apple Silicon pixel topology analyzer on a live window's `CanvasFrame`:
    /// GPU-crops `frame.normalizedRect` up to `1440 px`, extracts dual-cue barrier mask, finds lineart leak gaps
    /// via `Accelerate`/`vImage` morphological closing, computes exact Felzenszwalb-Huttenlocher Euclidean DT
    /// pole-of-inaccessibility seeds, and optionally simulates flood-fill at `previewFill` (`canvas@(u,v)`).
    static func analyzeCanvasTopology(windowId: UInt32, frame: CanvasFrame, gapPx: Int = 6,
                                      previewFill: ScreenPoint? = nil) async throws -> CanvasTopologyResult {
        let native = try await Capture.windowCGImage(
            windowId: windowId, maxSide: 1440, normalizedRect: frame.normalizedRect
        )
        return analyzeCanvasTopology(
            cgImage: native.cgImage, frame: frame, alreadyCropped: true,
            gapPx: gapPx, previewFill: previewFill
        )
    }

    /// Pure deterministic `CapturedImage` entry point for `analyzeCanvasTopology`.
    static func analyzeCanvasTopology(image: CapturedImage, frame: CanvasFrame, gapPx: Int = 6,
                                      previewFill: ScreenPoint? = nil) -> CanvasTopologyResult {
        guard let cg = Capture.cgImage(image, opaque: true) else { return CanvasTopologyResult() }
        return analyzeCanvasTopology(cgImage: cg, frame: frame, alreadyCropped: false, gapPx: gapPx, previewFill: previewFill)
    }

    /// Pure deterministic `CGImage` entry point for `analyzeCanvasTopology` (used in unit tests and live wrapper).
    static func analyzeCanvasTopology(cgImage cg: CGImage, frame: CanvasFrame, alreadyCropped: Bool = false,
                                      gapPx: Int = 6, previewFill: ScreenPoint? = nil) -> CanvasTopologyResult {
        // 1. Crop to `frame.normalizedRect` (if full window) and cap working resolution to `1440 px`.
        let sheetCG: CGImage
        if !alreadyCropped && frame.normalizedRect.area < 0.995 {
            let cx = max(0, min(cg.width - 1, Int((frame.normalizedRect.x * Double(cg.width)).rounded())))
            let cy = max(0, min(cg.height - 1, Int((frame.normalizedRect.y * Double(cg.height)).rounded())))
            let cw = max(1, min(cg.width - cx, Int((frame.normalizedRect.width * Double(cg.width)).rounded())))
            let ch = max(1, min(cg.height - cy, Int((frame.normalizedRect.height * Double(cg.height)).rounded())))
            sheetCG = cg.cropping(to: CGRect(x: cx, y: cy, width: cw, height: ch)) ?? cg
        } else {
            sheetCG = cg
        }

        let maxDim = 1440
        let w: Int
        let h: Int
        let scaleDown: Double
        if max(sheetCG.width, sheetCG.height) > maxDim {
            scaleDown = Double(maxDim) / Double(max(sheetCG.width, sheetCG.height))
            w = max(1, Int((Double(sheetCG.width) * scaleDown).rounded()))
            h = max(1, Int((Double(sheetCG.height) * scaleDown).rounded()))
        } else {
            scaleDown = 1.0
            w = sheetCG.width
            h = sheetCG.height
        }
        guard w >= 4 && h >= 4 else { return CanvasTopologyResult() }

        let rgba: [UInt8]
        if w == sheetCG.width && h == sheetCG.height {
            rgba = Capture.pixels(from: sheetCG, origin: ScreenPoint(x: 0, y: 0), scale: 1.0).pixels
        } else {
            rgba = downsampleRGBA(sheetCG, width: w, height: h)
        }
        let nPix = w * h

        // Build dual-cue barrier mask `B` (0 = open interior, 255 = ink/edge wall).
        // Edges are placed on the higher-`bgDist` side of each transition so boundaries never bleed into
        // background pixels and 1–4 px lineart gaps keep their exact pixel width.
        let bg = dominantBackgroundRGBSampled(rgba, width: w, height: h)
        var bgDist = [Int](repeating: 0, count: nPix)
        var edgeMask = [UInt8](repeating: 0, count: nPix)
        var bgDiffMask = [UInt8](repeating: 0, count: nPix)

        let bgR = Int(bg.r), bgG = Int(bg.g), bgB = Int(bg.b)
        rgba.withUnsafeBufferPointer { pxBuf in
            let px = pxBuf.baseAddress!
            bgDist.withUnsafeMutableBufferPointer { distBuf in
                let dist = distBuf.baseAddress!
                bgDiffMask.withUnsafeMutableBufferPointer { diffBuf in
                    let diff = diffBuf.baseAddress!
                    edgeMask.withUnsafeMutableBufferPointer { edgeBuf in
                        let edge = edgeBuf.baseAddress!
                        var p = 0
                        while p < nPix {
                            let i = p &* 4
                            let d = abs(Int(px[i]) &- bgR) &+ abs(Int(px[i &+ 1]) &- bgG) &+ abs(Int(px[i &+ 2]) &- bgB)
                            dist[p] = d
                            if d > 42 { diff[p] = 255 }
                            p &+= 1
                        }
                        var y = 0
                        while y < h {
                            let row = y &* w
                            var x = 0
                            while x < w {
                                let p = row &+ x
                                let dp = dist[p]
                                // By L1 triangle inequality, since we only test neighbors with dq <= dp,
                                // |p - q|_1 <= dp + dq <= 2*dp, so dp <= 24 can never exceed 48.
                                if dp > 24 {
                                    let i = p &* 4
                                    let r = Int(px[i]), g = Int(px[i &+ 1]), b = Int(px[i &+ 2])
                                    var isEdge = false
                                    if x > 0 {
                                        let q = p &- 1
                                        if dp >= dist[q] {
                                            let j = q &* 4
                                            if abs(r &- Int(px[j])) &+ abs(g &- Int(px[j &+ 1])) &+ abs(b &- Int(px[j &+ 2])) > 48 { isEdge = true }
                                        }
                                    }
                                    if !isEdge && x &+ 1 < w {
                                        let q = p &+ 1
                                        if dp >= dist[q] {
                                            let j = q &* 4
                                            if abs(r &- Int(px[j])) &+ abs(g &- Int(px[j &+ 1])) &+ abs(b &- Int(px[j &+ 2])) > 48 { isEdge = true }
                                        }
                                    }
                                    if !isEdge && y > 0 {
                                        let q = p &- w
                                        if dp >= dist[q] {
                                            let j = q &* 4
                                            if abs(r &- Int(px[j])) &+ abs(g &- Int(px[j &+ 1])) &+ abs(b &- Int(px[j &+ 2])) > 48 { isEdge = true }
                                        }
                                    }
                                    if !isEdge && y &+ 1 < h {
                                        let q = p &+ w
                                        if dp >= dist[q] {
                                            let j = q &* 4
                                            if abs(r &- Int(px[j])) &+ abs(g &- Int(px[j &+ 1])) &+ abs(b &- Int(px[j &+ 2])) > 48 { isEdge = true }
                                        }
                                    }
                                    if isEdge { edge[p] = 255 }
                                }
                                x &+= 1
                            }
                            y &+= 1
                        }
                    }
                }
            }
        }

        // Dilate edges by 8 px via vImage so strokes up to 17 px wide become solid barriers while large
        // flat-filled shapes retain open interiors bounded by their perimeter edges.
        var nearEdge = [UInt8](repeating: 0, count: nPix)
        edgeMask.withUnsafeMutableBufferPointer { srcPtr in
            nearEdge.withUnsafeMutableBufferPointer { dstPtr in
                var sBuf = vImage_Buffer(data: srcPtr.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                var dBuf = vImage_Buffer(data: dstPtr.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                vImageMax_Planar8(&sBuf, &dBuf, nil, 0, 0, 17, 17, vImage_Flags(kvImageEdgeExtend))
            }
        }

        var barrier = [UInt8](repeating: 0, count: nPix)
        edgeMask.withUnsafeBufferPointer { eBuf in
            bgDiffMask.withUnsafeBufferPointer { dBuf in
                nearEdge.withUnsafeBufferPointer { nBuf in
                    barrier.withUnsafeMutableBufferPointer { bBuf in
                        let ep = eBuf.baseAddress!, dp = dBuf.baseAddress!, np = nBuf.baseAddress!, bp = bBuf.baseAddress!
                        var p = 0
                        while p < nPix {
                            if ep[p] == 255 || (dp[p] == 255 && np[p] == 255) {
                                bp[p] = 255
                            }
                            p &+= 1
                        }
                    }
                }
            }
        }

        // 2. Raw 4-connected component labeling on `~B` -> `rawLabels` & exterior `rawExterior`.
        let rawCC = labelOpenComponents4(barrier: barrier, width: w, height: h)

        // 3. Morphological closing on `B` via Accelerate/vImage (`dilate` by `ceil(gapPx/2)` -> `erode`) -> `B_closed`.
        let scaledGap = max(2, min(40, Int((Double(max(2, gapPx)) * scaleDown).rounded())))
        let closeRadius = (scaledGap + 1) / 2
        let kernelSize = vImagePixelCount(closeRadius * 2 + 1)
        var dilated = [UInt8](repeating: 0, count: nPix)
        var closedBarrier = [UInt8](repeating: 0, count: nPix)
        barrier.withUnsafeMutableBufferPointer { bPtr in
            dilated.withUnsafeMutableBufferPointer { dilPtr in
                closedBarrier.withUnsafeMutableBufferPointer { clPtr in
                    var bBuf = vImage_Buffer(data: bPtr.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                    var dBuf = vImage_Buffer(data: dilPtr.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                    var cBuf = vImage_Buffer(data: clPtr.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                    vImageMax_Planar8(&bBuf, &dBuf, nil, 0, 0, kernelSize, kernelSize, vImage_Flags(kvImageEdgeExtend))
                    vImageMin_Planar8(&dBuf, &cBuf, nil, 0, 0, kernelSize, kernelSize, vImage_Flags(kvImageEdgeExtend))
                }
            }
        }

        let closedCC = labelOpenComponents4(barrier: closedBarrier, width: w, height: h)

        // 4. 1-pass O(N) Felzenszwalb-Huttenlocher 2D Euclidean Distance Transform on `~B`.
        let dtSq = euclideanDistanceTransform2D(barrier: barrier, width: w, height: h)

        // Gather stats & exact deepest DT seed for every non-exterior closed component.
        let closedCount = closedCC.count
        var minX = [Int](repeating: w, count: closedCount + 1)
        var minY = [Int](repeating: h, count: closedCount + 1)
        var maxX = [Int](repeating: -1, count: closedCount + 1)
        var maxY = [Int](repeating: -1, count: closedCount + 1)
        var bestDT = [Float](repeating: -1, count: closedCount + 1)
        var bestSeedIdx = [Int](repeating: -1, count: closedCount + 1)
        var sumR = [Int](repeating: 0, count: closedCount + 1)
        var sumG = [Int](repeating: 0, count: closedCount + 1)
        var sumB = [Int](repeating: 0, count: closedCount + 1)
        var closedToRaw = [Int32](repeating: 0, count: closedCount + 1)

        rgba.withUnsafeBufferPointer { pxBuf in
            let px = pxBuf.baseAddress!
            closedCC.labels.withUnsafeBufferPointer { cLabBuf in
                let cLab = cLabBuf.baseAddress!
                closedCC.isExterior.withUnsafeBufferPointer { extBuf in
                    let isExt = extBuf.baseAddress!
                    rawCC.labels.withUnsafeBufferPointer { rLabBuf in
                        let rLab = rLabBuf.baseAddress!
                        dtSq.withUnsafeBufferPointer { dtBuf in
                            let dt = dtBuf.baseAddress!
                            minX.withUnsafeMutableBufferPointer { minXB in
                                maxX.withUnsafeMutableBufferPointer { maxXB in
                                    minY.withUnsafeMutableBufferPointer { minYB in
                                        maxY.withUnsafeMutableBufferPointer { maxYB in
                                            bestDT.withUnsafeMutableBufferPointer { bDTB in
                                                bestSeedIdx.withUnsafeMutableBufferPointer { bSeedB in
                                                    sumR.withUnsafeMutableBufferPointer { sRB in
                                                        sumG.withUnsafeMutableBufferPointer { sGB in
                                                            sumB.withUnsafeMutableBufferPointer { sBB in
                                                                closedToRaw.withUnsafeMutableBufferPointer { c2rB in
                                                                    let mnX = minXB.baseAddress!, mxX = maxXB.baseAddress!
                                                                    let mnY = minYB.baseAddress!, mxY = maxYB.baseAddress!
                                                                    let bDT = bDTB.baseAddress!, bSeed = bSeedB.baseAddress!
                                                                    let sR = sRB.baseAddress!, sG = sGB.baseAddress!, sB = sBB.baseAddress!
                                                                    let c2r = c2rB.baseAddress!
                                                                    var y = 0
                                                                    while y < h {
                                                                        let row = y &* w
                                                                        var x = 0
                                                                        while x < w {
                                                                            let p = row &+ x
                                                                            let cid = Int(cLab[p])
                                                                            if cid != 0 && !isExt[cid] {
                                                                                if c2r[cid] == 0 { c2r[cid] = rLab[p] }
                                                                                if x < mnX[cid] { mnX[cid] = x }
                                                                                if x > mxX[cid] { mxX[cid] = x }
                                                                                if y < mnY[cid] { mnY[cid] = y }
                                                                                if y > mxY[cid] { mxY[cid] = y }
                                                                                let d = dt[p]
                                                                                if d > bDT[cid] {
                                                                                    bDT[cid] = d
                                                                                    bSeed[cid] = p
                                                                                }
                                                                                let i = p &* 4
                                                                                sR[cid] &+= Int(px[i]); sG[cid] &+= Int(px[i &+ 1]); sB[cid] &+= Int(px[i &+ 2])
                                                                            }
                                                                            x &+= 1
                                                                        }
                                                                        y &+= 1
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
                            }
                        }
                    }
                }
            }
        }

        let minRegionPixels = max(25, nPix / 4000)
        var rankedClosed: [Int] = []
        if closedCount > 0 {
            for cid in 1...closedCount {
                guard !closedCC.isExterior[cid], closedCC.areas[cid] >= minRegionPixels, bestSeedIdx[cid] >= 0 else { continue }
                rankedClosed.append(cid)
            }
        }
        rankedClosed.sort { closedCC.areas[$0] > closedCC.areas[$1] }
        let keptClosed = Array(rankedClosed.prefix(24))

        var closedToRegionId: [Int32: String] = [:]
        var regions: [CanvasRegion] = []
        regions.reserveCapacity(keptClosed.count)
        // Map rawId -> list of tracked closed region IDs merged inside it.
        var rawToTrackedClosed: [Int32: [Int32]] = [:]

        for (idx, cid) in keptClosed.enumerated() {
            let rid = "r\(idx + 1)"
            let cid32 = Int32(cid)
            closedToRegionId[cid32] = rid
            let rawId = closedToRaw[cid]
            if rawId > 0 { rawToTrackedClosed[rawId, default: []].append(cid32) }

            let seedP = bestSeedIdx[cid]
            let seedX = (Double(seedP % w) + 0.5) / Double(w)
            let seedY = (Double(seedP / w) + 0.5) / Double(h)
            let clearance = Double(max(0, bestDT[cid]).squareRoot()) / max(1e-6, scaleDown)
            let area = closedCC.areas[cid]
            let avgHex = hexRGB(
                UInt8(min(255, sumR[cid] / max(1, area))),
                UInt8(min(255, sumG[cid] / max(1, area))),
                UInt8(min(255, sumB[cid] / max(1, area)))
            )
            let normRect = ScreenRect(
                x: Double(minX[cid]) / Double(w),
                y: Double(minY[cid]) / Double(h),
                width: Double(maxX[cid] - minX[cid] + 1) / Double(w),
                height: Double(maxY[cid] - minY[cid] + 1) / Double(h)
            )
            regions.append(CanvasRegion(
                id: rid,
                normalizedRect: normRect,
                interiorSeed: ScreenPoint(x: seedX, y: seedY),
                clearancePx: clearance,
                areaFraction: Double(area) / Double(nPix),
                avgRGB: avgHex
            ))
        }

        // 5. Cluster `bridge = B_closed & ~B` bordering a leaking region and its leaked neighbor/exterior into `CanvasGap`s.
        var bridgeMask = [UInt8](repeating: 0, count: nPix)
        var bridgePixels: [Int] = []
        closedBarrier.withUnsafeBufferPointer { cbBuf in
            barrier.withUnsafeBufferPointer { bBuf in
                bridgeMask.withUnsafeMutableBufferPointer { mBuf in
                    let cb = cbBuf.baseAddress!, b = bBuf.baseAddress!, m = mBuf.baseAddress!
                    var p = 0
                    while p < nPix {
                        if cb[p] == 255 && b[p] == 0 {
                            m[p] = 1
                            bridgePixels.append(p)
                        }
                        p &+= 1
                    }
                }
            }
        }

        struct RawGap {
            var point: ScreenPoint
            var widthPx: Double
            var repair: String
            var leaksTo: String?
            var adjClosed: Set<Int32>
            var rawId: Int32
        }

        var rawGaps: [RawGap] = []
        var bVisited = [UInt8](repeating: 0, count: nPix)
        var stack: [Int] = []
        var cluster: [Int] = []
        stack.reserveCapacity(128)
        cluster.reserveCapacity(128)

        for start in bridgePixels where bVisited[start] == 0 {
            bVisited[start] = 1
            stack.removeAll(keepingCapacity: true)
            cluster.removeAll(keepingCapacity: true)
            stack.append(start)
            while let cur = stack.popLast() {
                cluster.append(cur)
                let cx = cur % w, cy = cur / w
                let y0 = max(0, cy - 1), y1 = min(h - 1, cy + 1)
                let x0 = max(0, cx - 1), x1 = min(w - 1, cx + 1)
                for ny in y0...y1 {
                    let row = ny * w
                    for nx in x0...x1 {
                        let q = row + nx
                        if bridgeMask[q] == 1 && bVisited[q] == 0 {
                            bVisited[q] = 1
                            stack.append(q)
                        }
                    }
                }
            }

            let bridgeRawId = rawCC.labels[start]
            guard bridgeRawId > 0 else { continue }

            // Collect adjacent closed components (sharing `bridgeRawId`) and adjacent barrier wall pixels.
            var adjClosed = Set<Int32>()
            var adjClosedPoints: [Int32: (sumX: Double, sumY: Double, count: Int)] = [:]
            var wallPixels: [(x: Double, y: Double)] = []
            var touchesBorder = false

            for p in cluster {
                let cx = p % w, cy = p / w
                if cx == 0 || cx == w - 1 || cy == 0 || cy == h - 1 { touchesBorder = true }
                let y0 = max(0, cy - 1), y1 = min(h - 1, cy + 1)
                let x0 = max(0, cx - 1), x1 = min(w - 1, cx + 1)
                for ny in y0...y1 {
                    let row = ny * w
                    for nx in x0...x1 {
                        let q = row + nx
                        let cl = closedCC.labels[q]
                        if cl > 0 && rawCC.labels[q] == bridgeRawId {
                            adjClosed.insert(cl)
                            var acc = adjClosedPoints[cl] ?? (0, 0, 0)
                            acc.sumX += Double(nx); acc.sumY += Double(ny); acc.count += 1
                            adjClosedPoints[cl] = acc
                        } else if barrier[q] == 255 {
                            wallPixels.append((Double(nx), Double(ny)))
                        }
                    }
                }
            }

            // A genuine leak gap must separate at least one tracked non-exterior region from either exterior or another region.
            let trackedAdj = adjClosed.filter { closedToRegionId[$0] != nil }
            let exteriorAdj = touchesBorder || adjClosed.contains { closedCC.isExterior[Int($0)] }
            guard !trackedAdj.isEmpty && (exteriorAdj || trackedAdj.count >= 2) else { continue }

            let leaksTo: String?
            if exteriorAdj {
                leaksTo = "exterior"
            } else {
                let sortedIds = trackedAdj.compactMap { closedToRegionId[$0] }.sorted()
                leaksTo = sortedIds.count >= 2 ? sortedIds[1] : sortedIds.first
            }

            // Compute gap midpoint in canvas-normalized coords.
            var midX = 0.0, midY = 0.0
            for p in cluster {
                midX += Double(p % w)
                midY += Double(p / w)
            }
            midX /= Double(cluster.count)
            midY /= Double(cluster.count)
            let gapPoint = ScreenPoint(x: (midX + 0.5) / Double(w), y: (midY + 0.5) / Double(h))

            // Estimate the two wall tip endpoints bordering the gap to measure width & build advisory `line` repair.
            let (end1, end2, widthPx) = gapEndpoints(
                cluster: cluster, width: w, adjClosedPoints: adjClosedPoints,
                wallPixels: wallPixels, scaleDown: scaleDown
            )
            let u1Pt = frame.unitsPoint(fromCanvas: ScreenPoint(x: (end1.x + 0.5) / Double(w), y: (end1.y + 0.5) / Double(h)))
            let u2Pt = frame.unitsPoint(fromCanvas: ScreenPoint(x: (end2.x + 0.5) / Double(w), y: (end2.y + 0.5) / Double(h)))
            let repair = "line \(Int(u1Pt.x.rounded())) \(Int(u1Pt.y.rounded())) \(Int(u2Pt.x.rounded())) \(Int(u2Pt.y.rounded()))"

            rawGaps.append(RawGap(
                point: gapPoint, widthPx: widthPx, repair: repair,
                leaksTo: leaksTo, adjClosed: adjClosed, rawId: bridgeRawId
            ))
        }

        // Sort gaps top-to-bottom, left-to-right and assign stable `g1..gK` ids.
        rawGaps.sort { a, b in
            if abs(a.point.y - b.point.y) > 0.01 { return a.point.y < b.point.y }
            return a.point.x < b.point.x
        }
        let cappedGaps = Array(rawGaps.prefix(24))
        let gaps: [CanvasGap] = cappedGaps.enumerated().map { idx, g in
            CanvasGap(id: "g\(idx + 1)", point: g.point, widthPx: g.widthPx, repair: g.repair, leaksTo: g.leaksTo)
        }

        // 6. Optional `< 3 ms` flood-fill preview at `previewFill` (`canvas@(u,v)`).
        var previewEnclosed: Bool? = nil
        var previewLeaksTo: String? = nil
        var previewAreaFraction: Double? = nil
        var previewSeed: ScreenPoint? = nil
        var previewGapIds: [String] = []

        if let pf = previewFill {
            let px = max(0, min(w - 1, Int((pf.x * Double(w)).rounded(.down))))
            let py = max(0, min(h - 1, Int((pf.y * Double(h)).rounded(.down))))
            let idx = py * w + px
            if barrier[idx] == 255 {
                previewEnclosed = false
                previewLeaksTo = "barrier"
                previewAreaFraction = 0.0
            } else {
                let rawId = rawCC.labels[idx]
                let closedId = closedCC.labels[idx]
                previewAreaFraction = rawId > 0 ? Double(rawCC.areas[Int(rawId)]) / Double(nPix) : 0.0

                if rawId > 0 && rawCC.isExterior[Int(rawId)] {
                    previewEnclosed = false
                    previewLeaksTo = "exterior"
                } else if rawId > 0, let peers = rawToTrackedClosed[rawId], peers.count > 1 {
                    previewEnclosed = false
                    let other = peers.first { $0 != closedId } ?? peers[0]
                    previewLeaksTo = closedToRegionId[other] ?? "neighbor"
                } else {
                    previewEnclosed = true
                    previewLeaksTo = nil
                }

                // Collect gap IDs bordering this region (or sharing its raw flood-fill component).
                for (i, rg) in cappedGaps.enumerated() {
                    if (closedId > 0 && rg.adjClosed.contains(closedId)) || (rawId > 0 && rg.rawId == rawId) {
                        previewGapIds.append("g\(i + 1)")
                    }
                }

                // Deepest DT seed inside the clicked closed region (or raw component if on a bridge pixel).
                if closedId > 0, bestSeedIdx[Int(closedId)] >= 0 {
                    let sp = bestSeedIdx[Int(closedId)]
                    previewSeed = ScreenPoint(x: (Double(sp % w) + 0.5) / Double(w), y: (Double(sp / w) + 0.5) / Double(h))
                } else if rawId > 0 {
                    var bestD: Float = -1
                    var bestP = idx
                    for p in 0..<nPix where rawCC.labels[p] == rawId && dtSq[p] > bestD {
                        bestD = dtSq[p]; bestP = p
                    }
                    previewSeed = ScreenPoint(x: (Double(bestP % w) + 0.5) / Double(w), y: (Double(bestP / w) + 0.5) / Double(h))
                }
            }
        }

        return CanvasTopologyResult(
            regions: regions,
            gaps: gaps,
            previewEnclosed: previewEnclosed,
            previewLeaksTo: previewLeaksTo,
            previewAreaFraction: previewAreaFraction,
            previewSeed: previewSeed,
            previewGapIds: previewGapIds
        )
    }

    private struct OpenComponents {
        var labels: [Int32]
        var areas: [Int]
        var isExterior: [Bool]
        var count: Int
    }

    /// Fast two-pass Union-Find 4-connected component labeling on open pixels (`barrier[p] == 0`).
    private static func labelOpenComponents4(barrier: [UInt8], width w: Int, height h: Int) -> OpenComponents {
        let n = w &* h
        var labels = [Int32](repeating: 0, count: n)
        var parent: [Int32] = [0]
        parent.reserveCapacity(1024)
        var nextRaw: Int32 = 0

        @inline(__always)
        func findRoot(_ p: inout [Int32], _ x: Int32) -> Int32 {
            var r = x
            while p[Int(r)] != r {
                r = p[Int(r)]
            }
            var cur = x
            while p[Int(cur)] != r {
                let nxt = p[Int(cur)]
                p[Int(cur)] = r
                cur = nxt
            }
            return r
        }

        barrier.withUnsafeBufferPointer { bBuf in
            let b = bBuf.baseAddress!
            labels.withUnsafeMutableBufferPointer { lBuf in
                let lab = lBuf.baseAddress!
                // Pass 1: single linear scan assigning provisional labels and uniting left/up neighbors.
                var y = 0
                while y < h {
                    let row = y &* w
                    var x = 0
                    while x < w {
                        let p = row &+ x
                        if b[p] == 0 {
                            let left = x > 0 ? lab[p &- 1] : 0
                            let up = y > 0 ? lab[p &- w] : 0
                            if left == 0 && up == 0 {
                                nextRaw &+= 1
                                parent.append(nextRaw)
                                lab[p] = nextRaw
                            } else if left != 0 && up == 0 {
                                lab[p] = left
                            } else if left == 0 && up != 0 {
                                lab[p] = up
                            } else if left == up {
                                lab[p] = left
                            } else {
                                let rl = findRoot(&parent, left)
                                let ru = findRoot(&parent, up)
                                if rl == ru {
                                    lab[p] = rl
                                } else if rl < ru {
                                    parent[Int(ru)] = rl
                                    lab[p] = rl
                                } else {
                                    parent[Int(rl)] = ru
                                    lab[p] = ru
                                }
                            }
                        }
                        x &+= 1
                    }
                    y &+= 1
                }
            }
        }

        // Compress provisional labels into contiguous 1...finalCount IDs.
        let rawCount = Int(nextRaw)
        var remap = [Int32](repeating: 0, count: rawCount + 1)
        var finalCount: Int32 = 0
        if rawCount > 0 {
            for i in 1...rawCount {
                let r = Int(findRoot(&parent, Int32(i)))
                if remap[r] == 0 {
                    finalCount &+= 1
                    remap[r] = finalCount
                }
                remap[i] = remap[r]
            }
        }

        let count = Int(finalCount)
        var areas = [Int](repeating: 0, count: count + 1)
        var isExterior = [Bool](repeating: false, count: count + 1)

        // Pass 2: remap labels in-place and accumulate area + exterior flags.
        labels.withUnsafeMutableBufferPointer { lBuf in
            let lab = lBuf.baseAddress!
            remap.withUnsafeBufferPointer { rBuf in
                let rm = rBuf.baseAddress!
                areas.withUnsafeMutableBufferPointer { aBuf in
                    let ar = aBuf.baseAddress!
                    isExterior.withUnsafeMutableBufferPointer { eBuf in
                        let ext = eBuf.baseAddress!
                        var y = 0
                        while y < h {
                            let row = y &* w
                            let yEdge = (y == 0 || y == h &- 1)
                            var x = 0
                            while x < w {
                                let p = row &+ x
                                let raw = Int(lab[p])
                                if raw != 0 {
                                    let cid = rm[raw]
                                    lab[p] = cid
                                    let ci = Int(cid)
                                    ar[ci] &+= 1
                                    if yEdge || x == 0 || x == w &- 1 {
                                        ext[ci] = true
                                    }
                                }
                                x &+= 1
                            }
                            y &+= 1
                        }
                    }
                }
            }
        }

        return OpenComponents(labels: labels, areas: areas, isExterior: isExterior, count: count)
    }

    /// 1-pass O(N) Felzenszwalb-Huttenlocher exact 2D squared Euclidean Distance Transform on `~barrier`.
    static func euclideanDistanceTransform2D(barrier: [UInt8], width w: Int, height h: Int) -> [Float] {
        let inf: Float = 1e12
        let n = w &* h
        var dt = [Float](repeating: inf, count: n)
        barrier.withUnsafeBufferPointer { bBuf in
            dt.withUnsafeMutableBufferPointer { dtBuf in
                let b = bBuf.baseAddress!, d = dtBuf.baseAddress!
                var p = 0
                while p < n {
                    if b[p] == 255 { d[p] = 0 }
                    p &+= 1
                }
            }
        }

        let maxDim = max(w, h)
        var f = [Float](repeating: inf, count: maxDim)
        var out = [Float](repeating: inf, count: maxDim)
        var v = [Int](repeating: 0, count: maxDim)
        var z = [Float](repeating: 0, count: maxDim + 1)

        dt.withUnsafeMutableBufferPointer { dtBuf in
            let d = dtBuf.baseAddress!
            f.withUnsafeMutableBufferPointer { fBuf in
                let fp = fBuf.baseAddress!
                out.withUnsafeMutableBufferPointer { oBuf in
                    let op = oBuf.baseAddress!
                    v.withUnsafeMutableBufferPointer { vBuf in
                        let vp = vBuf.baseAddress!
                        z.withUnsafeMutableBufferPointer { zBuf in
                            let zp = zBuf.baseAddress!
                            // Pass 1: transform each column.
                            var x = 0
                            while x < w {
                                var idx = x
                                var y = 0
                                while y < h {
                                    fp[y] = d[idx]
                                    idx &+= w
                                    y &+= 1
                                }
                                dt1D(fp, count: h, inf: inf, out: op, v: vp, z: zp)
                                idx = x
                                y = 0
                                while y < h {
                                    d[idx] = op[y]
                                    idx &+= w
                                    y &+= 1
                                }
                                x &+= 1
                            }

                            // Pass 2: transform each row.
                            var y = 0
                            while y < h {
                                let rowPtr = d.advanced(by: y &* w)
                                dt1D(rowPtr, count: w, inf: inf, out: op, v: vp, z: zp)
                                var rx = 0
                                while rx < w {
                                    rowPtr[rx] = op[rx]
                                    rx &+= 1
                                }
                                y &+= 1
                            }
                        }
                    }
                }
            }
        }

        return dt
    }

    private static func dt1D(
        _ f: UnsafePointer<Float>, count n: Int, inf: Float,
        out: UnsafeMutablePointer<Float>, v: UnsafeMutablePointer<Int>, z: UnsafeMutablePointer<Float>
    ) {
        let halfInf = inf * 0.5
        var first = -1
        var q = 0
        while q < n {
            if f[q] < halfInf {
                first = q
                break
            }
            q &+= 1
        }
        guard first >= 0 else {
            var i = 0
            while i < n { out[i] = inf; i &+= 1 }
            return
        }
        var k = 0
        v[0] = first
        z[0] = -Float.infinity
        z[1] = Float.infinity

        q = first &+ 1
        while q < n {
            let fq = f[q]
            if fq < halfInf {
                let qf = Float(q)
                let q2 = fq + qf * qf
                var s: Float
                while true {
                    let vk = v[k]
                    let vkf = Float(vk)
                    s = (q2 - (f[vk] + vkf * vkf)) / (2.0 * (qf - vkf))
                    if s > z[k] { break }
                    k &-= 1
                }
                k &+= 1
                v[k] = q
                z[k] = s
                z[k &+ 1] = Float.infinity
            }
            q &+= 1
        }

        k = 0
        q = 0
        while q < n {
            let qf = Float(q)
            while z[k &+ 1] < qf { k &+= 1 }
            let dq = qf - Float(v[k])
            out[q] = dq * dq + f[v[k]]
            q &+= 1
        }
    }

    /// Estimates the two wall-tip endpoints and opening width (in original canvas px) of a clustered gap bridge.
    private static func gapEndpoints(
        cluster: [Int], width w: Int,
        adjClosedPoints: [Int32: (sumX: Double, sumY: Double, count: Int)],
        wallPixels: [(x: Double, y: Double)],
        scaleDown: Double
    ) -> (end1: (x: Double, y: Double), end2: (x: Double, y: Double), widthPx: Double) {
        // Tangent direction along the broken wall is perpendicular to the vector joining the two leaked regions.
        let sideCentroids: [(x: Double, y: Double)] = adjClosedPoints.values
            .sorted { $0.count > $1.count }
            .prefix(2)
            .map { ($0.sumX / Double(max(1, $0.count)), $0.sumY / Double(max(1, $0.count))) }
        var tx = 1.0, ty = 0.0
        if sideCentroids.count >= 2 {
            let dx = sideCentroids[1].x - sideCentroids[0].x
            let dy = sideCentroids[1].y - sideCentroids[0].y
            let len = hypot(dx, dy)
            if len > 1e-4 {
                tx = -dy / len
                ty = dx / len
            }
        }

        if wallPixels.count >= 2 {
            var minP = Double.greatestFiniteMagnitude
            var maxP = -Double.greatestFiniteMagnitude
            for wp in wallPixels {
                let proj = wp.x * tx + wp.y * ty
                if proj < minP { minP = proj }
                if proj > maxP { maxP = proj }
            }
            let midP = 0.5 * (minP + maxP)
            var s1x = 0.0, s1y = 0.0, c1 = 0
            var s2x = 0.0, s2y = 0.0, c2 = 0
            for wp in wallPixels {
                let proj = wp.x * tx + wp.y * ty
                if proj <= midP {
                    s1x += wp.x; s1y += wp.y; c1 += 1
                } else {
                    s2x += wp.x; s2y += wp.y; c2 += 1
                }
            }
            if c1 > 0 && c2 > 0 {
                let p1 = (x: s1x / Double(c1), y: s1y / Double(c1))
                let p2 = (x: s2x / Double(c2), y: s2y / Double(c2))
                let dist = hypot(p2.x - p1.x, p2.y - p1.y)
                let widthPx = max(1.0, (dist - 1.0) / max(1e-6, scaleDown))
                // Extend 1 px into each wall tip so the advisory repair stroke cleanly closes the gap.
                let ux = dist > 1e-4 ? (p2.x - p1.x) / dist : tx
                let uy = dist > 1e-4 ? (p2.y - p1.y) / dist : ty
                let e1 = (x: p1.x - ux, y: p1.y - uy)
                let e2 = (x: p2.x + ux, y: p2.y + uy)
                return (e1, e2, widthPx)
            }
        }

        // Fallback: min/max of cluster pixels projected onto tangent axis.
        var minX = Double(w), minY = Double(w), maxX = 0.0, maxY = 0.0
        for p in cluster {
            let x = Double(p % w), y = Double(p / w)
            if x < minX { minX = x }; if x > maxX { maxX = x }
            if y < minY { minY = y }; if y > maxY { maxY = y }
        }
        let span = max(1.0, hypot(maxX - minX, maxY - minY) / max(1e-6, scaleDown))
        return ((minX, minY), (maxX, maxY), span)
    }

    private static func dominantBackgroundRGBSampled(_ rgba: [UInt8], width w: Int, height h: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        let step = max(1, min(w, h) / 128)
        var buckets: [Int: (count: Int, sumR: Int, sumG: Int, sumB: Int)] = [:]
        var y = 0
        while y < h {
            let row = y * w
            var x = 0
            while x < w {
                let i = (row + x) * 4
                let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
                let key = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3)
                var e = buckets[key] ?? (0, 0, 0, 0)
                e.count += 1; e.sumR += r; e.sumG += g; e.sumB += b
                buckets[key] = e
                x += step
            }
            y += step
        }
        guard let top = buckets.values.max(by: { $0.count < $1.count }), top.count > 0 else {
            return (255, 255, 255)
        }
        return (UInt8(top.sumR / top.count), UInt8(top.sumG / top.count), UInt8(top.sumB / top.count))
    }
}
