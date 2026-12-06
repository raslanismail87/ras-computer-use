import Accelerate
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import RCUCore
@preconcurrency import Vision

extension VisionPerception {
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

    static func clampNormalizedRect(_ r: ScreenRect) -> ScreenRect {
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

}
