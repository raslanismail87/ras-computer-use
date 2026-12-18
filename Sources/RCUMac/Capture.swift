import Accelerate
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import RCUCore
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

/// Zero-copy native `CGImage` capture with exact screen-point origin, backing scale, and window metadata.
struct NativeCapture: @unchecked Sendable {
    var cgImage: CGImage
    var origin: ScreenPoint
    var scale: Double
    var windowId: CGWindowID?
    var windowFrame: CGRect

    var frame: ScreenRect {
        guard scale > 0 else { return ScreenRect(x: origin.x, y: origin.y, width: 0, height: 0) }
        return ScreenRect(x: origin.x, y: origin.y, width: Double(cgImage.width) / scale, height: Double(cgImage.height) / scale)
    }
}

/// ScreenCaptureKit one-shot capture plus pixel conversion and JPEG encoding.
enum Capture {
    static func rectCGImage(_ r: ScreenRect) async throws -> NativeCapture {
        let cgRect = CGRect(x: r.x, y: r.y, width: r.width, height: r.height)
        // Capture atomically against `StageExclusionRegistry.generation` so a capture spanning an exclusion
        // update (e.g. a newly revealed Stage overlay) is discarded and retried once (R3-11).
        for _ in 0..<2 {
            let (excludedIDs, genBefore) = StageExclusionRegistry.shared.snapshot()
            let capture: NativeCapture
            if !excludedIDs.isEmpty {
                capture = try await rectCGImageExcludingStage(cgRect, excludedIDs: excludedIDs)
            } else {
                let cg = try await SCScreenshotManager.captureImage(in: cgRect)
                let scale = r.width > 0 ? Double(cg.width) / r.width : Double(NSScreenScale.scale(for: cgRect))
                capture = NativeCapture(cgImage: cg, origin: ScreenPoint(x: r.x, y: r.y), scale: scale, windowId: nil, windowFrame: cgRect)
            }
            if StageExclusionRegistry.shared.generation == genBefore {
                return capture
            }
        }
        throw DesktopError.failed("Stage overlay exclusions changed during screen capture")
    }

    /// Captures a screen rectangle while excluding `Stage` overlay windows via display-local `SCContentFilter`s
    /// (splitting cross-monitor captures into per-display tiles and compositing them at the maximum intersecting scale).
    private static func rectCGImageExcludingStage(_ cgRect: CGRect, excludedIDs: Set<CGWindowID>) async throws -> NativeCapture {
        var content = try await ShareableContentCache.shared.current(forceRefresh: false)
        var excluded = content.windows.filter { excludedIDs.contains($0.windowID) }
        if excluded.count < excludedIDs.count {
            content = try await ShareableContentCache.shared.current(forceRefresh: true)
            excluded = content.windows.filter { excludedIDs.contains($0.windowID) }
        }
        guard excluded.count == excludedIDs.count else {
            throw DesktopError.failed("could not resolve all excluded Stage overlay windows before capture")
        }
        let hits: [(display: SCDisplay, part: CGRect)] = content.displays.compactMap { d in
            let part = cgRect.intersection(d.frame)
            guard !part.isNull, part.width >= 1, part.height >= 1 else { return nil }
            return (d, part)
        }
        if hits.count == 1, let (display, part) = hits.first {
            let scale = Double(NSScreenScale.scale(for: part))
            let config = SCStreamConfiguration()
            config.sourceRect = CGRect(x: part.minX - display.frame.minX, y: part.minY - display.frame.minY,
                                       width: part.width, height: part.height)
            config.width = max(1, Int((part.width * scale).rounded()))
            config.height = max(1, Int((part.height * scale).rounded()))
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.colorSpaceName = CGColorSpace.sRGB
            config.showsCursor = false
            let filter = SCContentFilter(display: display, excludingWindows: excluded)
            let cg = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let actualScale = part.width > 0 ? Double(cg.width) / part.width : scale
            return NativeCapture(cgImage: cg, origin: ScreenPoint(x: part.minX, y: part.minY),
                                 scale: actualScale, windowId: nil, windowFrame: part)
        }
        if hits.count > 1 {
            let scale = hits.map { Double(NSScreenScale.scale(for: $0.part)) }.max() ?? 1.0
            let outW = max(1, Int((cgRect.width * scale).rounded()))
            let outH = max(1, Int((cgRect.height * scale).rounded()))
            guard let ctx = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
                throw DesktopError.failed("could not allocate composite capture buffer")
            }
            for (display, part) in hits {
                let dScale = Double(NSScreenScale.scale(for: part))
                let config = SCStreamConfiguration()
                config.sourceRect = CGRect(x: part.minX - display.frame.minX, y: part.minY - display.frame.minY,
                                           width: part.width, height: part.height)
                config.width = max(1, Int((part.width * dScale).rounded()))
                config.height = max(1, Int((part.height * dScale).rounded()))
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.colorSpaceName = CGColorSpace.sRGB
                config.showsCursor = false
                let filter = SCContentFilter(display: display, excludingWindows: excluded)
                let tile = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                let dx = (part.minX - cgRect.minX) * scale
                let dy = (cgRect.maxY - part.maxY) * scale
                ctx.draw(tile, in: CGRect(x: dx, y: dy, width: part.width * scale, height: part.height * scale))
            }
            guard let cg = ctx.makeImage() else { throw DesktopError.failed("could not compose display capture") }
            return NativeCapture(cgImage: cg, origin: ScreenPoint(x: cgRect.minX, y: cgRect.minY),
                                 scale: scale, windowId: nil, windowFrame: cgRect)
        }
        throw DesktopError.failed("capture rect does not intersect any display while excluding Stage overlays")
    }

    static func rect(_ r: ScreenRect, maxSide: Int? = nil) async throws -> CapturedImage {
        let native = try await rectCGImage(r)
        let img = pixels(from: native.cgImage, origin: native.origin, scale: native.scale)
        return maxSide.map { downscaled(img, maxSide: $0) } ?? img
    }

    static func display(maxSide: Int? = nil) async throws -> CapturedImage {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        return try await rect(ScreenRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height), maxSide: maxSide)
    }

    /// Captures a window (or GPU-cropped `normalizedRect` inside it) directly to a native `CGImage` at the exact
    /// backing scale of the display containing that window — even while covered, hidden behind others, or inactive.
    /// When `maxSide` is provided, ScreenCaptureKit downscales directly on the GPU before transfer.
    /// When `compositePopups` is true (default), any on-screen sibling floating popups/menus of the same PID above
    /// the target window are composited back-to-front at their screen offset onto the captured image.
    static func windowCGImage(pid: pid_t, windowId: UInt32?, maxWidth: Int? = nil, maxSide: Int? = nil,
                              normalizedRect: ScreenRect? = nil, minScale: Double? = nil,
                              compositePopups: Bool = true) async throws -> NativeCapture {
        let win = try await ShareableContentCache.shared.window(pid: pid, windowId: windowId)
        return try await captureWindow(win, maxWidth: maxWidth, maxSide: maxSide, normalizedRect: normalizedRect,
                                       minScale: minScale, compositePopups: compositePopups)
    }

    /// Captures a specific `windowId` directly without needing its owning PID.
    static func windowCGImage(windowId: UInt32, maxWidth: Int? = nil, maxSide: Int? = nil,
                              normalizedRect: ScreenRect? = nil, minScale: Double? = nil,
                              compositePopups: Bool = true) async throws -> NativeCapture {
        guard let win = try await ShareableContentCache.shared.window(id: CGWindowID(windowId)) else {
            throw DesktopError.failed("window \(windowId) not found for capture")
        }
        return try await captureWindow(win, maxWidth: maxWidth, maxSide: maxSide, normalizedRect: normalizedRect,
                                       minScale: minScale, compositePopups: compositePopups)
    }

    struct FloatingPopupCandidate: Equatable, Sendable {
        var id: CGWindowID
        var pid: pid_t
        var layer: Int
        var alpha: Double
        var bounds: CGRect
    }

    /// Filters front-to-back window records above `targetWindowId` for compact same-PID floating popups/panels
    /// (`16...900 pt` per side, intersecting or within `40 pt` of `targetWindowFrame`), returning them **back-to-front**.
    static func filterFloatingPopups(
        _ candidates: [FloatingPopupCandidate],
        ownerPid: pid_t,
        targetWindowId: CGWindowID,
        targetWindowFrame: CGRect,
        captureRect: CGRect? = nil,
        limit: Int = 8
    ) -> [FloatingPopupCandidate] {
        let expandedTarget = targetWindowFrame.insetBy(dx: -40, dy: -40)
        var matched: [FloatingPopupCandidate] = []
        for c in candidates {
            guard c.id != targetWindowId,
                  c.pid == ownerPid,
                  c.layer >= 0,
                  c.alpha >= 0.05,
                  c.bounds.width >= 16, c.bounds.width <= 900,
                  c.bounds.height >= 16, c.bounds.height <= 900,
                  c.bounds.intersects(expandedTarget) else { continue }
            if let captureRect, !c.bounds.intersects(captureRect) { continue }
            matched.append(c)
            if matched.count >= limit { break }
        }
        // CGWindowListCopyWindowInfo returns front-to-back; reverse to composite back-to-front.
        return matched.reversed()
    }

    /// Queries WindowServer for same-PID compact on-screen popups/panels ordered above `windowId` (returned back-to-front).
    static func floatingPopupsAbove(
        windowId: CGWindowID,
        ownerPid: pid_t,
        windowFrame: CGRect,
        captureRect: CGRect
    ) -> [FloatingPopupCandidate] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow], windowId) as? [[String: Any]] else {
            return []
        }
        let candidates: [FloatingPopupCandidate] = list.compactMap { info in
            guard let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict) else { return nil }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
            return FloatingPopupCandidate(id: id, pid: pid, layer: layer, alpha: alpha, bounds: bounds)
        }
        return filterFloatingPopups(candidates, ownerPid: ownerPid, targetWindowId: windowId,
                                    targetWindowFrame: windowFrame, captureRect: captureRect)
    }

    /// Composites floating popup `overlays` (back-to-front) at their screen-space offsets onto `base`.
    static func compositeOverlays(
        base: CGImage,
        baseOrigin: ScreenPoint,
        captureSize: CGSize,
        overlays: [(image: CGImage, frame: CGRect)]
    ) -> CGImage {
        guard !overlays.isEmpty, base.width > 0, base.height > 0,
              captureSize.width > 0, captureSize.height > 0 else { return base }
        let w = base.width, h = base.height
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return base }
        ctx.interpolationQuality = .high
        ctx.draw(base, in: CGRect(x: 0, y: 0, width: w, height: h))
        let scaleX = Double(w) / Double(captureSize.width)
        let scaleY = Double(h) / Double(captureSize.height)
        for overlay in overlays {
            let dx = (Double(overlay.frame.minX) - baseOrigin.x) * scaleX
            let dyTop = (Double(overlay.frame.minY) - baseOrigin.y) * scaleY
            let pw = Double(overlay.frame.width) * scaleX
            let ph = Double(overlay.frame.height) * scaleY
            // CoreGraphics origin is bottom-left while screen coordinates are top-left.
            let dyCG = Double(h) - (dyTop + ph)
            ctx.draw(overlay.image, in: CGRect(x: dx, y: dyCG, width: pw, height: ph))
        }
        return ctx.makeImage() ?? base
    }

    private static func compositeFloatingPopups(
        onto baseCG: CGImage,
        baseOrigin: ScreenPoint,
        captureRect: CGRect,
        targetWindowId: CGWindowID,
        targetWindowFrame: CGRect,
        ownerPid: pid_t
    ) async -> CGImage {
        let popups = floatingPopupsAbove(
            windowId: targetWindowId,
            ownerPid: ownerPid,
            windowFrame: targetWindowFrame,
            captureRect: captureRect
        )
        guard !popups.isEmpty else { return baseCG }
        guard let scWindows = try? await ShareableContentCache.shared.windows(ids: popups.map(\.id)),
              !scWindows.isEmpty else { return baseCG }
        let scaleX = Double(baseCG.width) / max(1.0, Double(captureRect.width))
        let scaleY = Double(baseCG.height) / max(1.0, Double(captureRect.height))
        var overlays: [(image: CGImage, frame: CGRect)] = []
        overlays.reserveCapacity(popups.count)
        for popup in popups {
            guard let popupWin = scWindows[popup.id],
                  popupWin.frame.width > 0, popupWin.frame.height > 0,
                  popupWin.frame.intersects(captureRect) else { continue }
            let cfg = SCStreamConfiguration()
            cfg.colorSpaceName = CGColorSpace.sRGB
            cfg.width = max(1, Int((Double(popupWin.frame.width) * scaleX).rounded()))
            cfg.height = max(1, Int((Double(popupWin.frame.height) * scaleY).rounded()))
            cfg.showsCursor = false
            cfg.ignoreShadowsSingleWindow = true
            if let cg = try? await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: popupWin),
                configuration: cfg
            ) {
                overlays.append((cg, popupWin.frame))
            }
        }
        guard !overlays.isEmpty else { return baseCG }
        return compositeOverlays(base: baseCG, baseOrigin: baseOrigin, captureSize: captureRect.size, overlays: overlays)
    }

    private static func captureWindow(_ win: SCWindow, maxWidth: Int?, maxSide: Int?,
                                      normalizedRect: ScreenRect?, minScale: Double?,
                                      compositePopups: Bool) async throws -> NativeCapture {
        let config = SCStreamConfiguration()
        // Pixels are compared with sRGB images (plans, references), so the capture is converted to sRGB on the GPU.
        config.colorSpaceName = CGColorSpace.sRGB
        var scale = Double(NSScreenScale.scale(for: win.frame))
        if let minScale { scale = max(scale, minScale) }
        let captureWidth: Double
        let captureHeight: Double
        let origin: ScreenPoint
        if let norm = normalizedRect {
            let nx0 = max(0.0, min(1.0, norm.x))
            let ny0 = max(0.0, min(1.0, norm.y))
            let nx1 = max(nx0, min(1.0, norm.x + norm.width))
            let ny1 = max(ny0, min(1.0, norm.y + norm.height))
            let localW = max(1.0, (nx1 - nx0) * win.frame.width)
            let localH = max(1.0, (ny1 - ny0) * win.frame.height)
            let localX = min(max(0.0, nx0 * win.frame.width), max(0.0, win.frame.width - localW))
            let localY = min(max(0.0, ny0 * win.frame.height), max(0.0, win.frame.height - localH))
            let src = CGRect(x: localX, y: localY, width: localW, height: localH)
            config.sourceRect = src
            captureWidth = src.width
            captureHeight = src.height
            origin = ScreenPoint(x: win.frame.minX + src.minX, y: win.frame.minY + src.minY)
        } else {
            captureWidth = max(1.0, win.frame.width)
            captureHeight = max(1.0, win.frame.height)
            origin = ScreenPoint(x: win.frame.minX, y: win.frame.minY)
        }
        if let maxWidth { scale = min(scale, Double(maxWidth) / max(1.0, captureWidth)) }
        if let maxSide {
            let longSide = max(captureWidth, captureHeight)
            if longSide > 0 { scale = min(scale, Double(maxSide) / longSide) }
        }
        config.width = max(1, Int((captureWidth * scale).rounded()))
        config.height = max(1, Int((captureHeight * scale).rounded()))
        // Scale `sourceRect` to fill `width × height` (without this, ScreenCaptureKit pins a `minScale > backingScale`
        // crop such as `look(zoom: 4)` unscaled in the top-left corner and pads the remaining area with black).
        config.scalesToFit = true
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let baseCG = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: win), configuration: config)
        let actualScale = captureWidth > 0 ? Double(baseCG.width) / captureWidth : scale
        let finalCG: CGImage
        if compositePopups, win.isOnScreen,
           let ownerPid = win.owningApplication?.processID ?? Background.window(win.windowID)?.pid {
            let captureRect = CGRect(x: origin.x, y: origin.y, width: captureWidth, height: captureHeight)
            finalCG = await compositeFloatingPopups(
                onto: baseCG,
                baseOrigin: origin,
                captureRect: captureRect,
                targetWindowId: win.windowID,
                targetWindowFrame: win.frame,
                ownerPid: ownerPid
            )
        } else {
            finalCG = baseCG
        }
        return NativeCapture(cgImage: finalCG, origin: origin, scale: actualScale, windowId: win.windowID, windowFrame: win.frame)
    }

    /// GPU-cropped color probe (~6 ms) for a window-normalized `0..1` rectangle: computes median sRGB `#RRGGBB`,
    /// CIE L*a*b*, uniformity `stddev`, and top-3 quantized palette hexes.
    static func sampleColor(windowId: UInt32, normalizedRect: ScreenRect) async throws -> ColorProbeResult {
        let clamped = clampProbeRect(normalizedRect)
        let native = try await windowCGImage(windowId: windowId, maxSide: 256, normalizedRect: clamped)
        let loc = String(format: "w@(%.3f,%.3f,%.3f,%.3f)", clamped.x, clamped.y, clamped.width, clamped.height)
        return sampleColor(from: native.cgImage, location: loc)
    }

    /// Pure deterministic color probe on a `CGImage` (for both live GPU crops and synthetic unit tests).
    static func sampleColor(from cg: CGImage, location: String = "") -> ColorProbeResult {
        let img = pixels(from: cg, origin: ScreenPoint(x: 0, y: 0), scale: 1)
        return sampleColor(in: img, normalizedRect: nil, location: location)
    }

    /// Pure deterministic color probe on a `CapturedImage` (optionally cropped to `normalizedRect` `0..1`).
    static func sampleColor(in image: CapturedImage, normalizedRect: ScreenRect? = nil, location: String = "") -> ColorProbeResult {
        guard image.width > 0, image.height > 0, image.pixels.count >= image.width * image.height * 4 else {
            return ColorProbeResult(hex: "#000000", r: 0, g: 0, b: 0, labL: 0, labA: 0, labB: 0, stddev: 0, palette: [], location: location)
        }
        let x0: Int, y0: Int, x1: Int, y1: Int
        if let r = normalizedRect {
            let nx0 = max(0.0, min(1.0, r.x))
            let ny0 = max(0.0, min(1.0, r.y))
            let nx1 = max(nx0, min(1.0, r.x + r.width))
            let ny1 = max(ny0, min(1.0, r.y + r.height))
            x0 = max(0, min(image.width - 1, Int((nx0 * Double(image.width)).rounded(.down))))
            y0 = max(0, min(image.height - 1, Int((ny0 * Double(image.height)).rounded(.down))))
            x1 = min(image.width, max(x0 + 1, Int((nx1 * Double(image.width)).rounded(.up))))
            y1 = min(image.height, max(y0 + 1, Int((ny1 * Double(image.height)).rounded(.up))))
        } else {
            x0 = 0; y0 = 0; x1 = image.width; y1 = image.height
        }

        let spanW = max(1, x1 - x0)
        let spanH = max(1, y1 - y0)
        let step = max(1, Int((Double(spanW * spanH) / 4096.0).squareRoot()))

        var rs: [UInt8] = []
        var gs: [UInt8] = []
        var bs: [UInt8] = []
        let est = ((spanW + step - 1) / step) * ((spanH + step - 1) / step)
        rs.reserveCapacity(est); gs.reserveCapacity(est); bs.reserveCapacity(est)

        var sumR = 0.0, sumG = 0.0, sumB = 0.0
        var buckets: [Int: (count: Int, sumR: Int, sumG: Int, sumB: Int)] = [:]

        image.pixels.withUnsafeBufferPointer { px in
            var y = y0
            while y < y1 {
                let rowBase = y * image.width
                var x = x0
                while x < x1 {
                    let i = (rowBase + x) * 4
                    let r = px[i], g = px[i + 1], b = px[i + 2]
                    rs.append(r); gs.append(g); bs.append(b)
                    sumR += Double(r); sumG += Double(g); sumB += Double(b)
                    let key = ((Int(r) >> 3) << 10) | ((Int(g) >> 3) << 5) | (Int(b) >> 3)
                    var entry = buckets[key] ?? (0, 0, 0, 0)
                    entry.count += 1
                    entry.sumR += Int(r); entry.sumG += Int(g); entry.sumB += Int(b)
                    buckets[key] = entry
                    x += step
                }
                y += step
            }
        }

        guard !rs.isEmpty else {
            return ColorProbeResult(hex: "#000000", r: 0, g: 0, b: 0, labL: 0, labA: 0, labB: 0, stddev: 0, palette: [], location: location)
        }
        let n = Double(rs.count)
        let meanR = sumR / n, meanG = sumG / n, meanB = sumB / n
        var varSum = 0.0
        for i in 0..<rs.count {
            let dr = Double(rs[i]) - meanR
            let dg = Double(gs[i]) - meanG
            let db = Double(bs[i]) - meanB
            varSum += (dr * dr + dg * dg + db * db) / 3.0
        }
        let stddev = (varSum / n).squareRoot()

        rs.sort(); gs.sort(); bs.sort()
        let medR = rs[rs.count / 2]
        let medG = gs[gs.count / 2]
        let medB = bs[bs.count / 2]
        let hex = ColourSample.hex((Int(medR), Int(medG), Int(medB)))
        let lab = ColourSample.srgbToLab(r: medR, g: medG, b: medB)

        // Top-3 distinct quantized palette swatches sorted by frequency.
        let sortedBuckets = buckets.values.sorted { $0.count > $1.count }
        var paletteRGB: [(r: Int, g: Int, b: Int)] = []
        for entry in sortedBuckets {
            let cr = entry.sumR / entry.count
            let cg = entry.sumG / entry.count
            let cb = entry.sumB / entry.count
            let tooClose = paletteRGB.contains { abs($0.r - cr) + abs($0.g - cg) + abs($0.b - cb) < 18 }
            if !tooClose {
                paletteRGB.append((cr, cg, cb))
                if paletteRGB.count >= 3 { break }
            }
        }
        let palette = paletteRGB.map { ColourSample.hex($0) }

        return ColorProbeResult(
            hex: hex, r: medR, g: medG, b: medB,
            labL: lab.L, labA: lab.a, labB: lab.b,
            stddev: stddev, palette: palette, location: location
        )
    }

    private static func clampProbeRect(_ r: ScreenRect) -> ScreenRect {
        let minSpan = 0.004
        let w = max(minSpan, min(1.0, r.width))
        let h = max(minSpan, min(1.0, r.height))
        let x: Double
        let y: Double
        if r.width < minSpan {
            x = max(0.0, min(1.0 - w, r.x + r.width * 0.5 - w * 0.5))
        } else {
            x = max(0.0, min(1.0 - w, r.x))
        }
        if r.height < minSpan {
            y = max(0.0, min(1.0 - h, r.y + r.height * 0.5 - h * 0.5))
        } else {
            y = max(0.0, min(1.0 - h, r.y))
        }
        return ScreenRect(x: x, y: y, width: w, height: h)
    }

    /// Captures a window sub-region via native Retina GPU `sourceRect` while preserving unzoomed window coordinate metadata.
    /// Supports `zoom: 2 | 4` (clamped to `1...4`) so dense micro-controls stay crisp without losing unzoomed coords.
    static func captureRegion(pid: pid_t, windowId: UInt32?, normalizedRect: ScreenRect,
                              zoom: Int = 2, maxSide: Int? = nil) async throws -> (image: CapturedImage, windowFrame: ScreenRect, normalizedRect: ScreenRect) {
        let clamped = clampRegionRect(normalizedRect)
        let z = max(1, min(4, zoom))
        let effectiveMaxSide = maxSide ?? (z >= 4 ? 1280 : 960)
        let native = try await windowCGImage(
            pid: pid, windowId: windowId, maxSide: effectiveMaxSide,
            normalizedRect: clamped, minScale: Double(z)
        )
        let img = pixels(from: native.cgImage, origin: native.origin, scale: native.scale)
        let winRect = ScreenRect(
            x: Double(native.windowFrame.minX), y: Double(native.windowFrame.minY),
            width: Double(native.windowFrame.width), height: Double(native.windowFrame.height)
        )
        return (img, winRect, clamped)
    }

    private static func clampRegionRect(_ r: ScreenRect) -> ScreenRect {
        let nx0 = max(0.0, min(0.995, r.x))
        let ny0 = max(0.0, min(0.995, r.y))
        let nx1 = max(nx0 + 0.005, min(1.0, r.x + max(0.005, r.width)))
        let ny1 = max(ny0 + 0.005, min(1.0, r.y + max(0.005, r.height)))
        return ScreenRect(x: nx0, y: ny0, width: nx1 - nx0, height: ny1 - ny0)
    }

    /// Captures a window even when it is covered, hidden behind others or not frontmost.
    static func window(pid: pid_t, windowId: UInt32?, maxWidth: Int? = nil, maxSide: Int? = nil) async throws -> CapturedImage {
        let native = try await windowCGImage(pid: pid, windowId: windowId, maxWidth: maxWidth, maxSide: maxSide)
        return pixels(from: native.cgImage, origin: native.origin, scale: native.scale)
    }

    /// Captures a normalized sub-region (`0..1` inside the window) at native display Retina scale via GPU `sourceRect`.
    static func windowRegion(pid: pid_t, windowId: UInt32?, normalizedRect: ScreenRect, maxSide: Int? = nil) async throws -> CapturedImage {
        let native = try await windowCGImage(pid: pid, windowId: windowId, maxSide: maxSide, normalizedRect: normalizedRect)
        return pixels(from: native.cgImage, origin: native.origin, scale: native.scale)
    }

    /// Converts to straight-alpha RGBA8. Uses the image's own bytes with a vImage channel permute when possible
    /// (~2 ms for a 2× full-screen frame), falling back to a CoreGraphics redraw for exotic formats.
    static func pixels(from cg: CGImage, origin: ScreenPoint, scale: Double) -> CapturedImage {
        let w = cg.width, h = cg.height
        // The byte copy is only valid for sRGB images; others (a display profile) are converted by redrawing.
        let srgb = cg.colorSpace.map { ($0.name as String?) == (CGColorSpace.sRGB as String) } ?? true
        if srgb, let fast = fastPixels(cg) {
            return CapturedImage(width: w, height: h, pixels: fast, origin: origin, scale: scale)
        }
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        buf.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            var b = vImage_Buffer(data: raw.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
            vImageUnpremultiplyData_RGBA8888(&b, &b, vImage_Flags(kvImageNoFlags))
        }
        return CapturedImage(width: w, height: h, pixels: buf, origin: origin, scale: scale)
    }

    private static func fastPixels(_ cg: CGImage) -> [UInt8]? {
        let w = cg.width, h = cg.height
        let bpr = cg.bytesPerRow
        guard w > 0, h > 0, bpr >= w * 4,
              cg.bitsPerPixel == 32, cg.bitsPerComponent == 8,
              let data = cg.dataProvider?.data else { return nil }
        let alpha = cg.alphaInfo
        let little = cg.bitmapInfo.contains(.byteOrder32Little)
        let alphaFirst = alpha == .premultipliedFirst || alpha == .first || alpha == .noneSkipFirst
        let alphaLast = alpha == .premultipliedLast || alpha == .last || alpha == .noneSkipLast
        guard alphaFirst || alphaLast else { return nil }
        let requiredBytes = (h - 1) * bpr + w * 4
        guard CFDataGetLength(data) >= requiredBytes else { return nil }
        // Memory order → RGBA permutation.
        let map: [UInt8]
        switch (little, alphaFirst) {
        case (true, true): map = [2, 1, 0, 3]    // BGRA in memory
        case (false, true): map = [1, 2, 3, 0]   // ARGB in memory
        case (true, false): map = [3, 2, 1, 0]   // ABGR in memory
        case (false, false): map = [0, 1, 2, 3]  // RGBA in memory
        }
        let opaque = alpha == .noneSkipFirst || alpha == .noneSkipLast
        let premultiplied = alpha == .premultipliedFirst || alpha == .premultipliedLast
        return withExtendedLifetime(data) {
            guard let src = CFDataGetBytePtr(data) else { return nil }
            return [UInt8](unsafeUninitializedCapacity: w * h * 4) { out, count in
                var srcBuf = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src), height: vImagePixelCount(h),
                                           width: vImagePixelCount(w), rowBytes: bpr)
                var dst = vImage_Buffer(data: out.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                vImagePermuteChannels_ARGB8888(&srcBuf, &dst, map, vImage_Flags(kvImageNoFlags))
                if opaque {
                    var a = vImage_Buffer(data: out.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                    vImageOverwriteChannelsWithScalar_ARGB8888(255, &a, &a, 0x1, vImage_Flags(kvImageNoFlags))
                } else if premultiplied {
                    vImageUnpremultiplyData_RGBA8888(&dst, &dst, vImage_Flags(kvImageNoFlags))
                }
                count = w * h * 4
            }
        }
    }

    /// Box-filtered downscale with vImage (RGBA8).
    static func downscaled(_ image: CapturedImage, maxSide: Int) -> CapturedImage {
        let longSide = max(image.width, image.height)
        guard longSide > maxSide else { return image }
        let f = Double(maxSide) / Double(longSide)
        let w = max(1, Int(Double(image.width) * f)), h = max(1, Int(Double(image.height) * f))
        var out = [UInt8](repeating: 0, count: w * h * 4)
        image.pixels.withUnsafeBytes { src in
            out.withUnsafeMutableBytes { dst in
                var s = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src.baseAddress), height: vImagePixelCount(image.height),
                                      width: vImagePixelCount(image.width), rowBytes: image.width * 4)
                var d = vImage_Buffer(data: dst.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                vImageScale_ARGB8888(&s, &d, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        return CapturedImage(width: w, height: h, pixels: out, origin: image.origin, scale: image.scale * f)
    }

    static func cgImage(_ image: CapturedImage, opaque: Bool = false) -> CGImage? {
        let data = Data(image.pixels) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .last
        return CGImage(width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Direct JPEG encoding from a native `CGImage` without an intermediate RGBA8 `[UInt8]` round-trip.
    static func jpeg(from cg: CGImage, maxSide: Int? = nil, quality: Double) throws -> Data {
        let encodedCG: CGImage
        if let maxSide, max(cg.width, cg.height) > maxSide {
            let f = Double(maxSide) / Double(max(cg.width, cg.height))
            let w = max(1, Int((Double(cg.width) * f).rounded()))
            let h = max(1, Int((Double(cg.height) * f).rounded()))
            guard let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { throw DesktopError.failed("image downscale") }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let scaled = ctx.makeImage() else { throw DesktopError.failed("image downscale") }
            encodedCG = scaled
        } else {
            encodedCG = cg
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw DesktopError.failed("jpeg destination")
        }
        CGImageDestinationAddImage(dest, encodedCG, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw DesktopError.failed("jpeg encode") }
        return out as Data
    }

    static func jpeg(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data {
        guard let cg = cgImage(downscaled(image, maxSide: maxSide), opaque: true) else { throw DesktopError.failed("image conversion") }
        return try jpeg(from: cg, maxSide: nil, quality: quality)
    }

    static func png(_ image: CapturedImage) throws -> Data {
        guard let cg = cgImage(image) else { throw DesktopError.failed("image conversion") }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            throw DesktopError.failed("png destination")
        }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { throw DesktopError.failed("png encode") }
        return out as Data
    }
}

enum NSScreenScale {
    static func scale(forDisplay id: CGDirectDisplayID) -> CGFloat {
        guard let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 else { return 2 }
        return CGFloat(mode.pixelWidth) / CGFloat(mode.width)
    }

    /// The display that holds the largest area of `rect` (falling back to the main display).
    static func displayID(for rect: CGRect) -> CGDirectDisplayID {
        guard !rect.isEmpty else { return CGMainDisplayID() }
        var displays = [CGDirectDisplayID](repeating: 0, count: 8)
        var count: UInt32 = 0
        guard CGGetDisplaysWithRect(rect, UInt32(displays.count), &displays, &count) == .success, count > 0 else {
            return CGMainDisplayID()
        }
        if count == 1 { return displays[0] }
        var best = displays[0]
        var bestArea = -1.0
        for i in 0..<Int(count) {
            let hit = CGDisplayBounds(displays[i]).intersection(rect)
            let area = hit.isNull ? 0.0 : Double(hit.width * hit.height)
            if area > bestArea {
                bestArea = area
                best = displays[i]
            }
        }
        return best
    }

    /// Backing pixel scale factor of the display containing `rect` (handles mixed 1×/2× multi-monitor setups).
    static func scale(for rect: CGRect) -> CGFloat {
        scale(forDisplay: displayID(for: rect))
    }
}

/// Singleton cache for `SCShareableContent` with in-flight request coalescing and AX window-change invalidation.
/// Looking up shareable content costs ~20 ms; coalescing avoids redundant calls across Capture, WindowStreamPool & FrameWatch.
final class ShareableContentCache: @unchecked Sendable {
    static let shared = ShareableContentCache()

    private let lock = NSLock()
    private var content: SCShareableContent?
    private var fetchedAt = Date.distantPast
    private var inFlight: Task<SCShareableContent, Error>?
    private var watchingEvents = false

    func invalidate() {
        lock.withLock { fetchedAt = Date.distantPast }
    }

    func window(pid: pid_t, windowId: UInt32?) async throws -> SCWindow {
        let wanted = windowId == nil ? Self.inputWindows(pid: pid) : []
        for attempt in 0..<2 {
            let content = try await current(forceRefresh: attempt == 1)
            if let id = windowId, let w = content.windows.first(where: { $0.windowID == id && $0.owningApplication?.processID == pid }) {
                if attempt == 0, Self.outdated(w) { continue }
                return w
            }
            if windowId == nil {
                let own = content.windows.filter { $0.owningApplication?.processID == pid }
                let regular = own.filter { $0.windowLayer == 0 && $0.frame.width > 40 }
                let id = Self.choice(wanted: wanted, listed: own.map(\.windowID),
                                     regular: regular.map { ($0.windowID, Double($0.frame.width * $0.frame.height)) }, fresh: attempt == 1)
                if let id, let w = own.first(where: { $0.windowID == id }) {
                    if attempt == 0, Self.outdated(w) { continue }
                    return w
                }
            }
        }
        throw DesktopError.failed("window not found for capture")
    }

    /// An SCWindow's frame is the one it had when the content was fetched: a window moved or resized since then is
    /// looked up again, or captures and watches would map screen points onto the old place.
    static func outdated(_ w: SCWindow) -> Bool { moved(w.frame, now: Background.window(w.windowID)?.bounds) }

    /// Whether a listed frame differs from the window server's current one by a point or more on any edge. A window
    /// the window server does not report says nothing either way.
    static func moved(_ listed: CGRect, now: CGRect?) -> Bool {
        guard let now else { return false }
        return abs(listed.minX - now.minX) >= 1 || abs(listed.minY - now.minY) >= 1
            || abs(listed.maxX - now.maxX) >= 1 || abs(listed.maxY - now.maxY) >= 1
    }

    /// The windows a capture without an id may mean, best first: the one the app's keyboard input reaches, then its
    /// main window.
    static func inputWindows(pid: pid_t) -> [UInt32] {
        let app = AX.app(pid)
        let focused = Background.focusedWindowId(pid: pid)
        let subrole = focused.flatMap { id in AX.elements(app, kAXWindowsAttribute).first { AX.windowId($0) == id } }
            .flatMap { AX.string($0, kAXSubroleAttribute) }
        return wanted(focused: focused, subrole: subrole, main: AX.element(app, kAXMainWindowAttribute).flatMap { AX.windowId($0) })
    }

    /// A floating panel (Colors, Fonts, an inspector, a tool palette) keeps the keyboard after a value was typed into
    /// it, but it is not what the app shows: a capture then means the main window. A dialog in front is.
    static func wanted(focused: UInt32?, subrole: String?, main: UInt32?) -> [UInt32] {
        let panel = subrole == "AXFloatingWindow" || subrole == "AXSystemFloatingWindow"
        return [panel ? nil : focused, main].compactMap { $0 }
    }

    /// Which window a capture without an id shows: the first wanted one the window server lists (a dialog in front of a
    /// larger main window, not that main window), else the largest regular window. A wanted window missing from a
    /// cached list is looked for again in a fresh one (nil) before the size decides.
    static func choice(wanted: [UInt32], listed: [UInt32], regular: [(id: UInt32, area: Double)], fresh: Bool) -> UInt32? {
        if let id = wanted.first(where: listed.contains) { return id }
        guard wanted.isEmpty || fresh else { return nil }
        return regular.max { $0.area < $1.area }?.id
    }

    func displays() async throws -> [SCDisplay] { try await current(forceRefresh: false).displays }

    /// The window `id` names, else the app's window on screen that contains the point. A named window that is not on
    /// screen (hidden, minimized, on another Space) is no window to watch: watching what covers its place would see
    /// another app's pixels.
    func window(pid: pid_t, id: CGWindowID?, containing point: CGPoint) async throws -> SCWindow? {
        if let id, let w = try? await window(id: id) {
            guard w.isOnScreen else { throw DesktopError.failed("the window is not on screen") }
            return w
        }
        return try? await window(pid: pid, containing: point)
    }

    /// The window with this id, on screen or not.
    func window(id: CGWindowID) async throws -> SCWindow? {
        for attempt in 0..<2 {
            let content = try await current(forceRefresh: attempt == 1)
            if let w = content.windows.first(where: { $0.windowID == id }) {
                if attempt == 0, Self.outdated(w) { continue }
                return w
            }
        }
        return nil
    }

    /// Looks up multiple window IDs with at most one forced `SCShareableContent` refresh if any are missing or outdated.
    func windows(ids: [CGWindowID]) async throws -> [CGWindowID: SCWindow] {
        guard !ids.isEmpty else { return [:] }
        let wanted = Set(ids)
        var found: [CGWindowID: SCWindow] = [:]
        for attempt in 0..<2 {
            let content = try await current(forceRefresh: attempt == 1)
            found.removeAll(keepingCapacity: true)
            var needsRefresh = false
            for w in content.windows where wanted.contains(w.windowID) {
                if attempt == 0, Self.outdated(w) { needsRefresh = true }
                found[w.windowID] = w
            }
            if found.count == wanted.count && !needsRefresh { return found }
        }
        return found
    }

    /// The app's smallest regular window on screen that contains the point. Apps keep windows they no longer show (a
    /// dialog that closed, a panel), and a stream on one of those delivers nothing.
    func window(pid: pid_t, containing point: CGPoint) async throws -> SCWindow? {
        for attempt in 0..<2 {
            let content = try await current(forceRefresh: attempt == 1)
            let hits = content.windows.filter {
                $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.isOnScreen && $0.frame.contains(point)
            }
            if let w = hits.min(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
                if attempt == 0, Self.outdated(w) { continue }
                return w
            }
        }
        return nil
    }

    func current(forceRefresh: Bool) async throws -> SCShareableContent {
        let shouldHook = lock.withLock { () -> Bool in
            if watchingEvents { return false }
            watchingEvents = true
            return true
        }
        if shouldHook {
            AXEventCenter.shared.onWindowChange { [weak self] _ in self?.invalidate() }
        }
        if !forceRefresh, let cached = lock.withLock({ Date().timeIntervalSince(fetchedAt) < 2 ? content : nil }) {
            return cached
        }
        let task: Task<SCShareableContent, Error> = lock.withLock {
            if !forceRefresh, let running = inFlight { return running }
            let t = Task { try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) }
            inFlight = t
            return t
        }
        do {
            let fresh = try await task.value
            lock.withLock {
                content = fresh
                fetchedAt = Date()
                if inFlight == task { inFlight = nil }
            }
            return fresh
        } catch {
            lock.withLock { if inFlight == task { inFlight = nil } }
            throw error
        }
    }
}

public enum PNGWriter {
    public static func write(_ image: CapturedImage, to path: String) throws {
        try Capture.png(image).write(to: URL(fileURLWithPath: path))
    }
}

/// Pre-step lightweight baseline snapshot for `VisualDiffEngine` (isolated from `WindowPulse` monitoring streams).
public struct VisualDiffBaseline: Sendable {
    public let windowId: UInt32
    public let windowFrame: ScreenRect
    public let image: CapturedImage

    public init(windowId: UInt32, windowFrame: ScreenRect, image: CapturedImage) {
        self.windowId = windowId
        self.windowFrame = windowFrame
        self.image = image
    }
}

/// Token-smart visual diff and adaptive Retina ROI cropping engine (`act(image: "diff" | "canvas" | "roi" | "full")`).
public enum VisualDiffEngine {
    static let baselineMaxSide = 960
    static let diffThreshold = 24
    static let minMeaningfulPixels = 16

    /// Captures a lightweight one-shot pre-step baseline (`maxSide: 960`), isolated from `WindowPulse` streams.
    public static func captureDiffBaseline(pid: pid_t, windowId: UInt32?) async throws -> VisualDiffBaseline {
        let native = try await Capture.windowCGImage(pid: pid, windowId: windowId, maxSide: baselineMaxSide)
        let img = Capture.pixels(from: native.cgImage, origin: native.origin, scale: native.scale)
        let wf = ScreenRect(
            x: Double(native.windowFrame.minX), y: Double(native.windowFrame.minY),
            width: Double(native.windowFrame.width), height: Double(native.windowFrame.height)
        )
        return VisualDiffBaseline(windowId: native.windowId ?? windowId ?? 0, windowFrame: wf, image: img)
    }

    /// Captures a lightweight one-shot pre-step baseline (`maxSide: 960`) directly by `windowId`.
    public static func captureDiffBaseline(windowId: UInt32) async throws -> VisualDiffBaseline {
        let native = try await Capture.windowCGImage(windowId: windowId, maxSide: baselineMaxSide)
        let img = Capture.pixels(from: native.cgImage, origin: native.origin, scale: native.scale)
        let wf = ScreenRect(
            x: Double(native.windowFrame.minX), y: Double(native.windowFrame.minY),
            width: Double(native.windowFrame.width), height: Double(native.windowFrame.height)
        )
        return VisualDiffBaseline(windowId: native.windowId ?? windowId, windowFrame: wf, image: img)
    }

    /// Computes Manhattan RGB visual diff between `before` and `after` (scaling `after` via `vImageScale_ARGB8888`
    /// if dimensions differ), filters tiny single-caret blink rects (`<= 3×24 px`), computes `changedFraction`,
    /// `meanDeltaE`, tight `windowBox` / `canvasBox`, and adaptively returns either `nil` (0 tokens on no-op),
    /// a padded native-Retina cropped JPEG (`maxSide: 640`) with coordinate edge ticks, or a full/canvas JPEG (`maxSide: 1024`).
    public static func computeVisualDiff(
        before: CapturedImage,
        after: CapturedImage,
        windowFrame: ScreenRect,
        canvasFrame: CanvasFrame?,
        mode: ImageMode,
        roi: ScreenRect? = nil,
        quality: Double = 0.8,
        measurement: ActCapture.StrokeMeasurement? = nil
    ) throws -> (summary: VisualDiffSummary, jpeg: Data?) {
        let w = before.width
        let h = before.height
        guard w > 0, h > 0, after.width > 0, after.height > 0 else {
            let empty = VisualDiffSummary(changedFraction: 0, changedPixels: 0, meanDeltaE: 0, omittedImage: true, cropped: false)
            return (empty, nil)
        }

        let afterMatched: CapturedImage = (after.width == w && after.height == h)
            ? after
            : scaleRGBA(after, toWidth: w, height: h)

        if let measurement {
            var aligned = afterMatched
            if abs(aligned.scale - before.scale) < 1e-9 { aligned.scale = before.scale }
            if let rect = canvasFrame?.normalizedRect {
                measurement.record(before: cropNormalized(before, rect: rect), after: cropNormalized(aligned, rect: rect))
            } else {
                measurement.record(before: before, after: aligned)
            }
        }

        let totalPixels = w * h
        var diffMask = [UInt8](repeating: 0, count: totalPixels)
        var rawChanged = 0
        var rawMinX = w, rawMinY = h, rawMaxX = -1, rawMaxY = -1

        // Fast-path byte equality check when buffers are identical (e.g. unchanged screens).
        let byteCount = min(totalPixels * 4, min(before.pixels.count, afterMatched.pixels.count))
        let bytesIdentical: Bool = before.pixels.withUnsafeBytes { bRaw in
            afterMatched.pixels.withUnsafeBytes { aRaw in
                guard byteCount > 0, let bp = bRaw.baseAddress, let ap = aRaw.baseAddress else { return true }
                return memcmp(bp, ap, byteCount) == 0
            }
        }
        if !bytesIdentical {
            let limit = byteCount / 4
            let thresh = diffThreshold
            before.pixels.withUnsafeBufferPointer { bBuf in
                afterMatched.pixels.withUnsafeBufferPointer { aBuf in
                    diffMask.withUnsafeMutableBufferPointer { dmBuf in
                        let bPx = bBuf.baseAddress!
                        let aPx = aBuf.baseAddress!
                        let dm = dmBuf.baseAddress!
                        var y = 0
                        var p = 0
                        while y < h && p < limit {
                            var x = 0
                            while x < w && p < limit {
                                let i = p &* 4
                                let br = bPx[i], ar = aPx[i]
                                let bg = bPx[i &+ 1], ag = aPx[i &+ 1]
                                let bb = bPx[i &+ 2], ab = aPx[i &+ 2]
                                if br != ar || bg != ag || bb != ab {
                                    let dr = abs(Int(ar) &- Int(br))
                                    let dg = abs(Int(ag) &- Int(bg))
                                    let db = abs(Int(ab) &- Int(bb))
                                    if dr &+ dg &+ db > thresh {
                                        dm[p] = 1
                                        rawChanged &+= 1
                                        if x < rawMinX { rawMinX = x }
                                        if x > rawMaxX { rawMaxX = x }
                                        if y < rawMinY { rawMinY = y }
                                        if y > rawMaxY { rawMaxY = y }
                                    }
                                }
                                x &+= 1
                                p &+= 1
                            }
                            y &+= 1
                        }
                    }
                }
            }
        }

        // Filter out isolated tiny single-caret blink components (<= 3×24 px or <= 24×3 px) so cursor blinks
        // never trigger false diffs or inflate the diff bounding box.
        if rawChanged > 0 && rawChanged <= 32_768 && rawMaxX >= rawMinX && rawMaxY >= rawMinY {
            var visited = [UInt8](repeating: 0, count: totalPixels)
            var stackBuf = [Int](repeating: 0, count: min(totalPixels, rawChanged + 1))
            var comp = [Int](repeating: 0, count: 72)
            diffMask.withUnsafeMutableBufferPointer { dmBuf in
                visited.withUnsafeMutableBufferPointer { visBuf in
                    stackBuf.withUnsafeMutableBufferPointer { stkBuf in
                        comp.withUnsafeMutableBufferPointer { cmpBuf in
                            let dm = dmBuf.baseAddress!
                            let vis = visBuf.baseAddress!
                            let stk = stkBuf.baseAddress!
                            let cmp = cmpBuf.baseAddress!
                            var sy = rawMinY
                            while sy <= rawMaxY {
                                let sRow = sy &* w
                                var sx = rawMinX
                                while sx <= rawMaxX {
                                    let p0 = sRow &+ sx
                                    if dm[p0] == 1 && vis[p0] == 0 {
                                        vis[p0] = 1
                                        var sp = 0
                                        stk[sp] = p0; sp &+= 1
                                        var compCount = 0
                                        var cMinX = sx, cMinY = sy, cMaxX = sx, cMaxY = sy
                                        while sp > 0 {
                                            sp &-= 1
                                            let cur = stk[sp]
                                            if compCount < 72 { cmp[compCount] = cur }
                                            compCount &+= 1
                                            let cy = cur / w
                                            let cx = cur &- cy &* w
                                            if cx < cMinX { cMinX = cx }
                                            if cx > cMaxX { cMaxX = cx }
                                            if cy < cMinY { cMinY = cy }
                                            if cy > cMaxY { cMaxY = cy }
                                            let hasL = cx > 0, hasR = cx &+ 1 < w
                                            let hasU = cy > 0, hasD = cy &+ 1 < h
                                            if hasL {
                                                let q = cur &- 1
                                                if dm[q] == 1 && vis[q] == 0 { vis[q] = 1; stk[sp] = q; sp &+= 1 }
                                            }
                                            if hasR {
                                                let q = cur &+ 1
                                                if dm[q] == 1 && vis[q] == 0 { vis[q] = 1; stk[sp] = q; sp &+= 1 }
                                            }
                                            if hasU {
                                                let up = cur &- w
                                                if dm[up] == 1 && vis[up] == 0 { vis[up] = 1; stk[sp] = up; sp &+= 1 }
                                                if hasL {
                                                    let q = up &- 1
                                                    if dm[q] == 1 && vis[q] == 0 { vis[q] = 1; stk[sp] = q; sp &+= 1 }
                                                }
                                                if hasR {
                                                    let q = up &+ 1
                                                    if dm[q] == 1 && vis[q] == 0 { vis[q] = 1; stk[sp] = q; sp &+= 1 }
                                                }
                                            }
                                            if hasD {
                                                let dn = cur &+ w
                                                if dm[dn] == 1 && vis[dn] == 0 { vis[dn] = 1; stk[sp] = dn; sp &+= 1 }
                                                if hasL {
                                                    let q = dn &- 1
                                                    if dm[q] == 1 && vis[q] == 0 { vis[q] = 1; stk[sp] = q; sp &+= 1 }
                                                }
                                                if hasR {
                                                    let q = dn &+ 1
                                                    if dm[q] == 1 && vis[q] == 0 { vis[q] = 1; stk[sp] = q; sp &+= 1 }
                                                }
                                            }
                                        }
                                        if compCount <= 72 {
                                            let bw = cMaxX &- cMinX &+ 1
                                            let bh = cMaxY &- cMinY &+ 1
                                            if (bw <= 3 && bh <= 24) || (bw <= 24 && bh <= 3) {
                                                var k = 0
                                                while k < compCount {
                                                    dm[cmp[k]] = 0
                                                    k &+= 1
                                                }
                                            }
                                        }
                                    }
                                    sx &+= 1
                                }
                                sy &+= 1
                            }
                        }
                    }
                }
            }
        }

        // Aggregate surviving changed pixels, tight bbox, and sampled perceptual CIEDE2000.
        var changedPixels = 0
        var minX = w, minY = h, maxX = -1, maxY = -1
        if rawChanged > 0 && rawMaxX >= rawMinX && rawMaxY >= rawMinY {
            diffMask.withUnsafeBufferPointer { dmBuf in
                let dm = dmBuf.baseAddress!
                var y = rawMinY
                while y <= rawMaxY {
                    let row = y &* w
                    var x = rawMinX
                    while x <= rawMaxX {
                        if dm[row &+ x] == 1 {
                            changedPixels &+= 1
                            if x < minX { minX = x }
                            if x > maxX { maxX = x }
                            if y < minY { minY = y }
                            if y > maxY { maxY = y }
                        }
                        x &+= 1
                    }
                    y &+= 1
                }
            }
        }

        let changedFraction = Double(changedPixels) / Double(max(1, totalPixels))
        var meanDeltaE = 0.0
        if changedPixels > 0 && maxX >= minX && maxY >= minY {
            let sampleStride = max(1, changedPixels / 512)
            var seen = 0
            var samples = 0
            var sumDE = 0.0
            before.pixels.withUnsafeBufferPointer { bBuf in
                afterMatched.pixels.withUnsafeBufferPointer { aBuf in
                    diffMask.withUnsafeBufferPointer { dmBuf in
                        let bPx = bBuf.baseAddress!
                        let aPx = aBuf.baseAddress!
                        let dm = dmBuf.baseAddress!
                        var y = minY
                        while y <= maxY {
                            let row = y &* w
                            var x = minX
                            while x <= maxX {
                                let p = row &+ x
                                if dm[p] == 1 {
                                    if seen % sampleStride == 0 {
                                        let i = p &* 4
                                        let lab1 = ColourSample.srgbToLab(r: bPx[i], g: bPx[i &+ 1], b: bPx[i &+ 2])
                                        let lab2 = ColourSample.srgbToLab(r: aPx[i], g: aPx[i &+ 1], b: aPx[i &+ 2])
                                        sumDE += ColourSample.deltaE2000(lab1, lab2)
                                        samples &+= 1
                                    }
                                    seen &+= 1
                                }
                                x &+= 1
                            }
                            y &+= 1
                        }
                    }
                }
            }
            if samples > 0 { meanDeltaE = sumDE / Double(samples) }
        }

        let windowBox: ScreenRect?
        if changedPixels > 0 && maxX >= minX && maxY >= minY {
            windowBox = ScreenRect(
                x: Double(minX) / Double(w),
                y: Double(minY) / Double(h),
                width: Double(maxX - minX + 1) / Double(w),
                height: Double(maxY - minY + 1) / Double(h)
            )
        } else {
            windowBox = nil
        }

        let canvasBox: ScreenRect?
        if let wb = windowBox, let cf = canvasFrame, let hit = wb.intersection(cf.normalizedRect) {
            let raw = cf.canvasNormalized(fromWindowNormalizedRect: hit)
            let cx0 = max(0.0, min(1.0, raw.x))
            let cy0 = max(0.0, min(1.0, raw.y))
            let cx1 = max(cx0, min(1.0, raw.x + raw.width))
            let cy1 = max(cy0, min(1.0, raw.y + raw.height))
            canvasBox = ScreenRect(x: cx0, y: cy0, width: cx1 - cx0, height: cy1 - cy0)
        } else {
            canvasBox = nil
        }

        switch mode {
        case .none:
            let summary = VisualDiffSummary(
                changedFraction: changedFraction, changedPixels: changedPixels, meanDeltaE: meanDeltaE,
                windowBox: windowBox, canvasBox: canvasBox, omittedImage: true, cropped: false
            )
            return (summary, nil)

        case .diff:
            if changedPixels < minMeaningfulPixels || windowBox == nil {
                let summary = VisualDiffSummary(
                    changedFraction: changedFraction, changedPixels: changedPixels, meanDeltaE: meanDeltaE,
                    windowBox: windowBox, canvasBox: canvasBox, omittedImage: true, cropped: false
                )
                return (summary, nil)
            }
            let wb = windowBox!
            let winW = max(1.0, windowFrame.width)
            let winH = max(1.0, windowFrame.height)
            let padX = max(32.0 / winW, 0.15 * wb.width)
            let padY = max(32.0 / winH, 0.15 * wb.height)
            let px0 = max(0.0, wb.minX - padX)
            let py0 = max(0.0, wb.minY - padY)
            let px1 = min(1.0, wb.maxX + padX)
            let py1 = min(1.0, wb.maxY + padY)
            let padded = ScreenRect(x: px0, y: py0, width: max(0.005, px1 - px0), height: max(0.005, py1 - py0))

            if padded.area < 0.45 {
                let croppedImg = cropNormalized(after, rect: padded)
                let fitted = Capture.downscaled(croppedImg, maxSide: 640)
                let ticked = drawEdgeTicks(fitted, windowRect: padded, canvasFrame: canvasFrame)
                let jpeg = try Capture.jpeg(ticked, maxSide: 640, quality: quality)
                let summary = VisualDiffSummary(
                    changedFraction: changedFraction, changedPixels: changedPixels, meanDeltaE: meanDeltaE,
                    windowBox: windowBox, canvasBox: canvasBox, omittedImage: false, cropped: true
                )
                return (summary, jpeg)
            } else {
                let targetImg: CapturedImage
                let wasCropped: Bool
                if let cf = canvasFrame, cf.normalizedRect.area < 0.90 {
                    targetImg = cropNormalized(after, rect: cf.normalizedRect)
                    wasCropped = true
                } else {
                    targetImg = after
                    wasCropped = false
                }
                let jpeg = try Capture.jpeg(targetImg, maxSide: 1024, quality: quality)
                let summary = VisualDiffSummary(
                    changedFraction: changedFraction, changedPixels: changedPixels, meanDeltaE: meanDeltaE,
                    windowBox: windowBox, canvasBox: canvasBox, omittedImage: false, cropped: wasCropped
                )
                return (summary, jpeg)
            }

        case .canvas:
            let cropRect = canvasFrame?.normalizedRect ?? ScreenRect(x: 0, y: 0, width: 1, height: 1)
            let isSub = canvasFrame != nil && cropRect.area < 0.99
            let targetImg = isSub ? cropNormalized(after, rect: cropRect) : after
            let jpeg = try Capture.jpeg(targetImg, maxSide: 1024, quality: quality)
            let summary = VisualDiffSummary(
                changedFraction: changedFraction, changedPixels: changedPixels, meanDeltaE: meanDeltaE,
                windowBox: windowBox, canvasBox: canvasBox, omittedImage: false, cropped: isSub
            )
            return (summary, jpeg)

        case .roi, .fovea:
            let cropRect = roi ?? ScreenRect(x: 0, y: 0, width: 1, height: 1)
            let isSub = roi != nil && cropRect.area < 0.99
            let croppedImg = isSub ? cropNormalized(after, rect: cropRect) : after
            let maxSide = isSub ? 640 : 1024
            let fitted = Capture.downscaled(croppedImg, maxSide: maxSide)
            let rendered = isSub ? drawEdgeTicks(fitted, windowRect: cropRect, canvasFrame: canvasFrame) : fitted
            let jpeg = try Capture.jpeg(rendered, maxSide: maxSide, quality: quality)
            let summary = VisualDiffSummary(
                changedFraction: changedFraction, changedPixels: changedPixels, meanDeltaE: meanDeltaE,
                windowBox: windowBox, canvasBox: canvasBox, omittedImage: false, cropped: isSub
            )
            return (summary, jpeg)

        case .full:
            let jpeg = try Capture.jpeg(after, maxSide: 1024, quality: quality)
            let summary = VisualDiffSummary(
                changedFraction: changedFraction, changedPixels: changedPixels, meanDeltaE: meanDeltaE,
                windowBox: windowBox, canvasBox: canvasBox, omittedImage: false, cropped: false
            )
            return (summary, jpeg)
        }
    }

    /// Resizes an RGBA8 `CapturedImage` to exact `(w, h)` using `vImageScale_ARGB8888`.
    static func scaleRGBA(_ image: CapturedImage, toWidth w: Int, height h: Int) -> CapturedImage {
        let dstW = max(1, w), dstH = max(1, h)
        var out = [UInt8](repeating: 255, count: dstW * dstH * 4)
        image.pixels.withUnsafeBytes { src in
            out.withUnsafeMutableBytes { dst in
                var s = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: src.baseAddress),
                    height: vImagePixelCount(image.height),
                    width: vImagePixelCount(image.width),
                    rowBytes: image.width * 4
                )
                var d = vImage_Buffer(
                    data: dst.baseAddress,
                    height: vImagePixelCount(dstH),
                    width: vImagePixelCount(dstW),
                    rowBytes: dstW * 4
                )
                vImageScale_ARGB8888(&s, &d, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        let scale = image.width > 0 ? image.scale * (Double(dstW) / Double(image.width)) : image.scale
        return CapturedImage(width: dstW, height: dstH, pixels: out, origin: image.origin, scale: scale)
    }

    /// Crops a `CapturedImage` to a window-normalized `0..1` rectangle without loss of native Retina sharpness.
    static func cropNormalized(_ image: CapturedImage, rect: ScreenRect) -> CapturedImage {
        let nx0 = max(0.0, min(1.0, rect.x))
        let ny0 = max(0.0, min(1.0, rect.y))
        let nx1 = max(nx0, min(1.0, rect.x + rect.width))
        let ny1 = max(ny0, min(1.0, rect.y + rect.height))
        let x0 = max(0, min(image.width - 1, Int((nx0 * Double(image.width)).rounded(.down))))
        let y0 = max(0, min(image.height - 1, Int((ny0 * Double(image.height)).rounded(.down))))
        let x1 = min(image.width, max(x0 + 1, Int((nx1 * Double(image.width)).rounded(.up))))
        let y1 = min(image.height, max(y0 + 1, Int((ny1 * Double(image.height)).rounded(.up))))
        let cw = max(1, x1 - x0)
        let ch = max(1, y1 - y0)
        var out = [UInt8](repeating: 255, count: cw * ch * 4)
        image.pixels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for y in 0..<ch {
                    let sIdx = ((y0 + y) * image.width + x0) * 4
                    let dIdx = y * cw * 4
                    dst.baseAddress!.advanced(by: dIdx).update(from: src.baseAddress!.advanced(by: sIdx), count: cw * 4)
                }
            }
        }
        let origin = ScreenPoint(
            x: image.origin.x + Double(x0) / max(1e-6, image.scale),
            y: image.origin.y + Double(y0) / max(1e-6, image.scale)
        )
        return CapturedImage(width: cw, height: ch, pixels: out, origin: origin, scale: image.scale)
    }

    /// Draws subtle coordinate edge ticks along the top and left borders of a cropped diff/ROI image so the host
    /// stays anchored in canvas (or window) coordinates without cluttering the edited artwork.
    private static func drawEdgeTicks(_ image: CapturedImage, windowRect: ScreenRect, canvasFrame: CanvasFrame?) -> CapturedImage {
        guard image.width >= 32, image.height >= 32,
              let baseCG = Capture.cgImage(image, opaque: true) else { return image }
        let w = image.width, h = image.height
        var out = [UInt8](repeating: 255, count: w * h * 4)
        let drew: Bool = out.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            ctx.draw(baseCG, in: CGRect(x: 0, y: 0, width: w, height: h))

            let tickColor = CGColor(red: 0.95, green: 0.2, blue: 0.78, alpha: 0.75)
            let bgColor = CGColor(red: 0.08, green: 0.05, blue: 0.12, alpha: 0.72)
            let fgColor = CGColor(red: 1.0, green: 0.9, blue: 0.98, alpha: 0.95)
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, max(9.0, min(12.0, Double(min(w, h)) * 0.032)), nil)
            let tickLen: CGFloat = 6.0

            func drawTickLabel(_ text: String, at pt: CGPoint) {
                let attr = NSAttributedString(
                    string: text,
                    attributes: [
                        NSAttributedString.Key(kCTFontAttributeName as String): font,
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): fgColor,
                    ]
                )
                let line = CTLineCreateWithAttributedString(attr as CFAttributedString)
                let tb = CTLineGetBoundsWithOptions(line, [])
                let bw = tb.width + 4, bh = tb.height + 2
                let cx = max(0, min(CGFloat(w) - bw, pt.x))
                let cy = max(0, min(CGFloat(h) - bh, pt.y))
                ctx.setFillColor(bgColor)
                ctx.fill(CGRect(x: cx, y: cy, width: bw, height: bh))
                ctx.textPosition = CGPoint(x: cx + 2 - tb.minX, y: cy + 1 - tb.minY)
                CTLineDraw(line, ctx)
            }

            ctx.setStrokeColor(tickColor)
            ctx.setLineWidth(1.0)
            let fractions = [0.25, 0.5, 0.75]
            for f in fractions {
                let wx = windowRect.x + f * windowRect.width
                let wy = windowRect.y + f * windowRect.height
                let px = CGFloat(f * Double(w))
                let pyCG = CGFloat((1.0 - f) * Double(h))

                // Top edge tick
                ctx.move(to: CGPoint(x: px, y: CGFloat(h)))
                ctx.addLine(to: CGPoint(x: px, y: CGFloat(h) - tickLen))
                ctx.strokePath()

                // Left edge tick
                ctx.move(to: CGPoint(x: 0, y: pyCG))
                ctx.addLine(to: CGPoint(x: tickLen, y: pyCG))
                ctx.strokePath()

                if let cf = canvasFrame, cf.normalizedRect.width > 1e-6, cf.normalizedRect.height > 1e-6 {
                    let uv = cf.canvasNormalized(fromWindowNormalized: ScreenPoint(x: wx, y: wy))
                    let u = Int((uv.x * Double(cf.unitsWidth)).rounded())
                    let v = Int((uv.y * Double(cf.unitsHeight)).rounded())
                    drawTickLabel("\(u)", at: CGPoint(x: px + 2, y: CGFloat(h) - tickLen - 12))
                    drawTickLabel("\(v)", at: CGPoint(x: tickLen + 2, y: pyCG - 5))
                } else {
                    drawTickLabel(String(format: "%.2f", wx), at: CGPoint(x: px + 2, y: CGFloat(h) - tickLen - 12))
                    drawTickLabel(String(format: "%.2f", wy), at: CGPoint(x: tickLen + 2, y: pyCG - 5))
                }
            }
            if let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                var i = 3
                let nBytes = raw.count
                while i < nBytes {
                    ptr[i] = 255
                    i &+= 4
                }
            }
            return true
        }
        guard drew else { return image }
        return CapturedImage(width: w, height: h, pixels: out, origin: image.origin, scale: image.scale)
    }
}
