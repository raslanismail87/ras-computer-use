import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import RCUCore
@testable import RCUMac

private func makeCGImage(width: Int, height: Int, rgba: [UInt8]) -> CGImage {
    let data = Data(rgba) as CFData
    let provider = CGDataProvider(data: data)!
    return CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
    )!
}

private func makeCanvasRGBA(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) -> [UInt8] {
    var px = [UInt8](repeating: 255, count: width * height * 4)
    for i in stride(from: 0, to: px.count, by: 4) {
        px[i] = r
        px[i + 1] = g
        px[i + 2] = b
        px[i + 3] = 255
    }
    return px
}

private func fillRect(_ px: inout [UInt8], width w: Int, height h: Int,
                      x0: Int, y0: Int, x1: Int, y1: Int,
                      r: UInt8, g: UInt8, b: UInt8) {
    let cx0 = max(0, x0), cy0 = max(0, y0)
    let cx1 = min(w, x1), cy1 = min(h, y1)
    guard cx0 < cx1, cy0 < cy1 else { return }
    for y in cy0..<cy1 {
        let row = y * w
        for x in cx0..<cx1 {
            let i = (row + x) * 4
            px[i] = r; px[i + 1] = g; px[i + 2] = b; px[i + 3] = 255
        }
    }
}

private func jpegDimensions(_ data: Data) -> (width: Int, height: Int)? {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
          let w = props[kCGImagePropertyPixelWidth] as? Int,
          let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
    return (w, h)
}

@Suite struct Wave2VisionTests {

    // MARK: - 1. 2-Stage Paper/Artboard `CanvasFrame` Detector & Live Border Guard

    @Test func detectCanvasFrameFindsWhiteSheetOnDarkPasteboard() {
        let w = 600, h = 400
        var px = makeCanvasRGBA(width: w, height: h, r: 38, g: 40, b: 44)
        // White paper sheet inside dark pasteboard: x 150..510 (0.25..0.85), y 60..340 (0.15..0.85)
        fillRect(&px, width: w, height: h, x0: 150, y0: 60, x1: 510, y1: 340, r: 252, g: 252, b: 252)
        // Simulated left toolbar button strip in AX frames (outside sheet).
        let axFrames = [
            ScreenRect(x: 10, y: 60, width: 48, height: 32),
            ScreenRect(x: 10, y: 110, width: 48, height: 32),
        ]
        let cg = makeCGImage(width: w, height: h, rgba: px)
        let winFrame = ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h))
        let frame = VisionPerception.detectCanvasFrame(cgImage: cg, windowId: 101, windowFrame: winFrame, axFrames: axFrames)

        #expect(frame.kind == .sheet)
        #expect(frame.borderVisible == true)
        #expect(abs(frame.normalizedRect.x - 0.25) < 0.04, "x=\(frame.normalizedRect.x)")
        #expect(abs(frame.normalizedRect.y - 0.15) < 0.04, "y=\(frame.normalizedRect.y)")
        #expect(abs(frame.normalizedRect.width - 0.60) < 0.05, "w=\(frame.normalizedRect.width)")
        #expect(abs(frame.normalizedRect.height - 0.70) < 0.05, "h=\(frame.normalizedRect.height)")
        #expect(frame.unitsWidth == 1000)
        #expect(frame.borderHash.count == 1024)
        #expect(VisionPerception.verifyCanvasBorder(cgImage: cg, frame: frame) == true)

        // Panning the sheet by 60 px invalidates the live border guard.
        var panned = makeCanvasRGBA(width: w, height: h, r: 38, g: 40, b: 44)
        fillRect(&panned, width: w, height: h, x0: 90, y0: 90, x1: 450, y1: 370, r: 252, g: 252, b: 252)
        let pannedCG = makeCGImage(width: w, height: h, rgba: panned)
        #expect(VisionPerception.verifyCanvasBorder(cgImage: pannedCG, frame: frame) == false)
    }

    @Test func detectCanvasFrameFindsDarkArtboardOnLightPasteboard() {
        let w = 600, h = 400
        var px = makeCanvasRGBA(width: w, height: h, r: 235, g: 235, b: 238)
        // Dark artboard: x 120..480 (0.20..0.80), y 50..350 (0.125..0.875)
        fillRect(&px, width: w, height: h, x0: 120, y0: 50, x1: 480, y1: 350, r: 24, g: 28, b: 36)
        let cg = makeCGImage(width: w, height: h, rgba: px)
        let winFrame = ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h))
        let frame = VisionPerception.detectCanvasFrame(cgImage: cg, windowId: 102, windowFrame: winFrame)

        #expect(frame.kind == .sheet)
        #expect(frame.borderVisible == true)
        #expect(abs(frame.normalizedRect.x - 0.20) < 0.04, "x=\(frame.normalizedRect.x)")
        #expect(abs(frame.normalizedRect.y - 0.125) < 0.04, "y=\(frame.normalizedRect.y)")
        #expect(abs(frame.normalizedRect.width - 0.60) < 0.05, "w=\(frame.normalizedRect.width)")
        #expect(abs(frame.normalizedRect.height - 0.75) < 0.05, "h=\(frame.normalizedRect.height)")
    }

    @Test func detectCanvasFrameFallsBackToViewportOnBorderlessCanvasAndHonorsExplicitRect() {
        let w = 400, h = 300
        let px = makeCanvasRGBA(width: w, height: h, r: 250, g: 250, b: 250)
        let cg = makeCGImage(width: w, height: h, rgba: px)
        let winFrame = ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h))

        let fallback = VisionPerception.detectCanvasFrame(cgImage: cg, windowId: 103, windowFrame: winFrame)
        #expect(fallback.kind == .viewport)
        #expect(fallback.borderVisible == false)

        let explicitRect = ScreenRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        let explicit = VisionPerception.detectCanvasFrame(cgImage: cg, windowId: 103, windowFrame: winFrame, explicitRect: explicitRect)
        #expect(explicit.kind == .explicit)
        #expect(explicit.borderVisible == true)
        #expect(explicit.normalizedRect == explicitRect)
        #expect(explicit.borderHash.count == 1024)
    }

    @Test func renderOverlayDrawsMagentaCanvasGridStrictlyInsideCanvasFrame() {
        let w = 400, h = 300
        let base = CapturedImage(width: w, height: h, pixels: makeCanvasRGBA(width: w, height: h, r: 40, g: 40, b: 40),
                                 origin: ScreenPoint(x: 0, y: 0), scale: 1)
        let cf = CanvasFrame(kind: .sheet, windowId: 1, windowFrame: ScreenRect(x: 0, y: 0, width: 400, height: 300),
                             normalizedRect: ScreenRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6))
        let out = VisionPerception.renderOverlay(base, overlay: .canvasAndGrid, marks: [], normalizedRegion: nil, canvasFrame: cf)
        #expect(out.width == w && out.height == h)
        // Top-left exterior pasteboard corner (10, 10) stays untouched dark gray (40,40,40).
        let extIdx = (10 * w + 10) * 4
        #expect(out.pixels[extIdx] == 40 && out.pixels[extIdx + 1] == 40 && out.pixels[extIdx + 2] == 40)
        // Sheet border pixel at x=80 (0.2*400), y=150 (mid-height) should carry magenta tint (R > 180, B > 140).
        let borderIdx = (150 * w + 80) * 4
        #expect(out.pixels[borderIdx] > 180 && out.pixels[borderIdx + 2] > 140)
    }

    // MARK: - 2. ~50 ms `CanvasTopology` Gap/Leak Analyzer + Felzenszwalb DT Seeds

    @Test func analyzeCanvasTopologyFindsSeeded4PxGapUnder100MsAndPreviewsLeak() {
        let w = 400, h = 400
        var px = makeCanvasRGBA(width: w, height: h, r: 255, g: 255, b: 255)
        // Draw a 4 px thick black box: x 100..300, y 100..300.
        fillRect(&px, width: w, height: h, x0: 100, y0: 100, x1: 300, y1: 104, r: 0, g: 0, b: 0) // top wall
        fillRect(&px, width: w, height: h, x0: 100, y0: 296, x1: 300, y1: 300, r: 0, g: 0, b: 0) // bottom wall
        fillRect(&px, width: w, height: h, x0: 100, y0: 100, x1: 104, y1: 300, r: 0, g: 0, b: 0) // left wall
        fillRect(&px, width: w, height: h, x0: 296, y0: 100, x1: 300, y1: 300, r: 0, g: 0, b: 0) // right wall
        // Seed an exact 4 px wide gap in the top wall at x = 198..<202, y = 100..<104.
        fillRect(&px, width: w, height: h, x0: 198, y0: 100, x1: 202, y1: 104, r: 255, g: 255, b: 255)

        let cg = makeCGImage(width: w, height: h, rgba: px)
        let frame = CanvasFrame(kind: .sheet, windowId: 201, windowFrame: ScreenRect(x: 0, y: 0, width: 400, height: 400),
                                normalizedRect: ScreenRect(x: 0, y: 0, width: 1, height: 1))

        let t0 = DispatchTime.now().uptimeNanoseconds
        let result = VisionPerception.analyzeCanvasTopology(
            cgImage: cg, frame: frame, alreadyCropped: true, gapPx: 6,
            previewFill: ScreenPoint(x: 0.5, y: 0.5)
        )
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6

        #expect(elapsedMs < 100.0, "CanvasTopology took \(String(format: "%.1f", elapsedMs)) ms (expected < 100 ms)")
        #expect(result.regions.count == 1, "expected 1 interior region, got \(result.regions.count)")
        #expect(result.gaps.count == 1, "expected 1 seeded 4px gap, got \(result.gaps.count)")
        if let gap = result.gaps.first {
            #expect(abs(gap.point.x - 0.50) < 0.03, "gap.x=\(gap.point.x)")
            #expect(abs(gap.point.y - 0.255) < 0.03, "gap.y=\(gap.point.y)")
            #expect(gap.widthPx >= 2.5 && gap.widthPx <= 7.0, "widthPx=\(gap.widthPx)")
            #expect(gap.leaksTo == "exterior")
            #expect(gap.repair.hasPrefix("line "))
        }
        #expect(result.previewEnclosed == false)
        #expect(result.previewLeaksTo == "exterior")
        #expect(!result.previewGapIds.isEmpty)
        if let seed = result.previewSeed {
            #expect(abs(seed.x - 0.5) < 0.04 && abs(seed.y - 0.5) < 0.04)
        }
    }

    @Test func analyzeCanvasTopologyPlacesExactDeepestDTSeedInsideConcaveUShape() {
        let w = 320, h = 320
        // Paint black exterior/walls and carve out a closed white U-shape cavity whose bounding-box center (160, 160)
        // lies strictly OUTSIDE the cavity (in the black tongue between the two arms of the U).
        var px = makeCanvasRGBA(width: w, height: h, r: 255, g: 255, b: 255)
        // Outer black frame around the U-shape: x 40..280, y 40..280.
        fillRect(&px, width: w, height: h, x0: 40, y0: 40, x1: 280, y1: 280, r: 0, g: 0, b: 0)
        // Carve left arm interior: x 50..100, y 50..270
        fillRect(&px, width: w, height: h, x0: 50, y0: 50, x1: 100, y1: 270, r: 255, g: 255, b: 255)
        // Carve right arm interior: x 220..270, y 50..270
        fillRect(&px, width: w, height: h, x0: 220, y0: 50, x1: 270, y1: 270, r: 255, g: 255, b: 255)
        // Carve wide bottom bar of the U (deepest pocket!): x 50..270, y 200..270 (70 px tall vs 50 px arms)
        fillRect(&px, width: w, height: h, x0: 50, y0: 200, x1: 270, y1: 270, r: 255, g: 255, b: 255)

        let cg = makeCGImage(width: w, height: h, rgba: px)
        let frame = CanvasFrame(kind: .sheet, windowId: 202, windowFrame: ScreenRect(x: 0, y: 0, width: 320, height: 320),
                                normalizedRect: ScreenRect(x: 0, y: 0, width: 1, height: 1))
        let result = VisionPerception.analyzeCanvasTopology(
            cgImage: cg, frame: frame, alreadyCropped: true, gapPx: 6,
            previewFill: ScreenPoint(x: 0.5, y: 0.73)
        )

        #expect(result.gaps.isEmpty)
        #expect(result.previewEnclosed == true)
        #expect(result.previewLeaksTo == nil)
        guard let region = result.regions.first else {
            Issue.record("expected closed U-shape region")
            return
        }
        // Bounding-box center (0.5, 0.5) is in the solid black tongue (160, 160).
        let centerIdx = (160 * w + 160) * 4
        #expect(px[centerIdx] == 0)

        // DT seed must land strictly inside the white U-shape cavity, specifically in the deepest 70 px bottom bar!
        let sx = Int((region.interiorSeed.x * Double(w)).rounded(.down))
        let sy = Int((region.interiorSeed.y * Double(h)).rounded(.down))
        let seedIdx = (max(0, min(h - 1, sy)) * w + max(0, min(w - 1, sx))) * 4
        #expect(px[seedIdx] == 255, "seed (\(sx),\(sy)) landed outside U-shape cavity")
        #expect(sy >= 200 && sy <= 270, "expected deepest DT seed in bottom bar y=200..270, got y=\(sy)")
        #expect(region.clearancePx >= 30.0, "expected clearance >= 30 px, got \(region.clearancePx)")
    }

    // MARK: - 3. `VisualDiffEngine` Adaptive Zero-Token & Tight-Crop Policies

    @Test func visualDiffOmitsImageOnIdenticalAndCaretBlinkFrames() throws {
        let w = 400, h = 300
        let winFrame = ScreenRect(x: 0, y: 0, width: 400, height: 300)
        let before = CapturedImage(width: w, height: h, pixels: makeCanvasRGBA(width: w, height: h, r: 255, g: 255, b: 255),
                                   origin: ScreenPoint(x: 0, y: 0), scale: 1)

        // Identical frame -> omittedImage == true, jpeg == nil (0 vision tokens).
        let (sameSummary, sameJPEG) = try VisualDiffEngine.computeVisualDiff(
            before: before, after: before, windowFrame: winFrame, canvasFrame: nil, mode: .diff
        )
        #expect(sameSummary.omittedImage == true)
        #expect(sameSummary.changedPixels == 0)
        #expect(sameSummary.changedFraction == 0)
        #expect(sameJPEG == nil)

        // Single 2×18 px caret blink -> filtered out cleanly -> omittedImage == true, jpeg == nil.
        var caretPx = before.pixels
        fillRect(&caretPx, width: w, height: h, x0: 120, y0: 80, x1: 122, y1: 98, r: 0, g: 0, b: 0)
        let caretAfter = CapturedImage(width: w, height: h, pixels: caretPx, origin: before.origin, scale: 1)
        let (caretSummary, caretJPEG) = try VisualDiffEngine.computeVisualDiff(
            before: before, after: caretAfter, windowFrame: winFrame, canvasFrame: nil, mode: .diff
        )
        #expect(caretSummary.omittedImage == true)
        #expect(caretSummary.changedPixels == 0)
        #expect(caretJPEG == nil)
    }

    @Test func visualDiffReturnsTightCroppedJPEGOn10PercentPatchChange() throws {
        let bw = 500, bh = 500
        // Simulate 2× Retina `after` (1000×1000) vs `before` (500×500) to also exercise `vImageScale_ARGB8888`.
        let aw = 1000, ah = 1000
        let winFrame = ScreenRect(x: 0, y: 0, width: 500, height: 500)
        let cf = CanvasFrame(kind: .sheet, windowId: 301, windowFrame: winFrame,
                             normalizedRect: ScreenRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8))

        let before = CapturedImage(width: bw, height: bh, pixels: makeCanvasRGBA(width: bw, height: bh, r: 250, g: 250, b: 250),
                                   origin: ScreenPoint(x: 0, y: 0), scale: 1)
        var afterPx = makeCanvasRGBA(width: aw, height: ah, r: 250, g: 250, b: 250)
        // Paint a ~10% area patch (316×316 in 1000×1000 Retina => 158×158 in 500×500 => ~10.0% area).
        fillRect(&afterPx, width: aw, height: ah, x0: 200, y0: 200, x1: 516, y1: 516, r: 220, g: 40, b: 40)
        let after = CapturedImage(width: aw, height: ah, pixels: afterPx, origin: ScreenPoint(x: 0, y: 0), scale: 2)

        let (summary, jpeg) = try VisualDiffEngine.computeVisualDiff(
            before: before, after: after, windowFrame: winFrame, canvasFrame: cf, mode: .diff
        )
        #expect(summary.omittedImage == false)
        #expect(summary.cropped == true)
        #expect(summary.changedFraction > 0.08 && summary.changedFraction < 0.12, "changedFraction=\(summary.changedFraction)")
        #expect(summary.meanDeltaE > 25.0, "meanDeltaE=\(summary.meanDeltaE)")
        #expect(summary.windowBox != nil)
        #expect(summary.canvasBox != nil)
        guard let data = jpeg, let dims = jpegDimensions(data) else {
            Issue.record("expected non-nil cropped JPEG")
            return
        }
        #expect(dims.width <= 640 && dims.height <= 640, "expected maxSide <= 640, got \(dims)")
        #expect(dims.width < aw && dims.height < ah)
    }

    // MARK: - 4. `Capture.sampleColor` Deterministic Color Probe

    @Test func sampleColorReturnsExactHexLabAndLowStddevOnFlatSwatch() {
        let w = 64, h = 64
        let px = makeCanvasRGBA(width: w, height: h, r: 0x33, g: 0x88, b: 0xCC)
        let img = CapturedImage(width: w, height: h, pixels: px, origin: ScreenPoint(x: 0, y: 0), scale: 1)
        let probe = Capture.sampleColor(in: img, location: "canvas@(0.5,0.5)")
        let expectedLab = ColourSample.srgbToLab(r: 0x33, g: 0x88, b: 0xCC)

        #expect(probe.hex == "#3388CC")
        #expect(probe.r == 0x33 && probe.g == 0x88 && probe.b == 0xCC)
        #expect(abs(probe.labL - expectedLab.L) < 1e-6)
        #expect(abs(probe.labA - expectedLab.a) < 1e-6)
        #expect(abs(probe.labB - expectedLab.b) < 1e-6)
        #expect(probe.stddev < 0.01)
        #expect(probe.palette == ["#3388CC"])
        #expect(probe.location == "canvas@(0.5,0.5)")

        // Two-color swatch yields elevated stddev and both swatches in top-3 palette.
        var split = px
        fillRect(&split, width: w, height: h, x0: 32, y0: 0, x1: 64, y1: 64, r: 0xE8, g: 0x40, b: 0x20)
        let splitImg = CapturedImage(width: w, height: h, pixels: split, origin: img.origin, scale: 1)
        let splitProbe = Capture.sampleColor(in: splitImg)
        #expect(splitProbe.stddev > 30.0)
        #expect(splitProbe.palette.count == 2)
        #expect(splitProbe.palette.contains("#3388CC") && splitProbe.palette.contains("#E84020"))
    }

    // MARK: - 5. `EventPoster.draw` Stylus Tilt, Rotation, Dwell & Clean Cancellation

    @Test func eventPosterDrawHonorsTiltRotationDwellAndCleanCancel() async throws {
        struct StylusEvent: Sendable {
            var type: CGEventType
            var point: ScreenPoint
            var tiltX: Double
            var tiltY: Double
            var rotation: Double
            var capMask: Int64
            var entering: Bool
        }
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [StylusEvent] = []
            func record(_ e: CGEvent) {
                let item = StylusEvent(
                    type: e.type,
                    point: ScreenPoint(x: e.location.x, y: e.location.y),
                    tiltX: e.getDoubleValueField(.tabletEventTiltX),
                    tiltY: e.getDoubleValueField(.tabletEventTiltY),
                    rotation: e.getDoubleValueField(.tabletEventRotation),
                    capMask: e.getIntegerValueField(.tabletProximityEventCapabilityMask),
                    entering: e.getIntegerValueField(.tabletProximityEventEnterProximity) == 1
                )
                lock.withLock { items.append(item) }
            }
            var all: [StylusEvent] { lock.withLock { items } }
        }

        let rec = Recorder()
        let poster = EventPoster(sink: { e, _ in rec.record(e) }, label: "test.wave2.stylus")
        poster.strokeFloorMicros = 1000
        poster.modifierHeldByPerson = { false }

        let pts = [ScreenPoint(x: 10, y: 10), ScreenPoint(x: 30, y: 10), ScreenPoint(x: 50, y: 10)]
        let stroke = Stroke(
            points: pts,
            pressures: [0.4, 0.8, 0.6],
            tiltX: [0.25, 0.5, -0.25],
            tiltY: [-0.1, 0.2, 0.4],
            rotation: [45.0, 90.0, 180.0],
            dwellEndTicks: 2
        )
        try await poster.run {
            try $0.draw([stroke], pacingMicros: 1000, modifiers: [], target: .process(0))
        }

        let all = rec.all
        #expect(all.first?.type == .tabletProximity && all.first?.entering == true)
        #expect((all.first?.capMask ?? 0) & 0x0800 != 0, "rotation capability bit must be advertised")
        #expect(all.last?.type == .tabletProximity && all.last?.entering == false)

        let drags = all.filter { $0.type == .leftMouseDragged }
        // 2 movement drags + 2 endpoint dwell ticks at pts[2] = 4 dragged events total.
        #expect(drags.count == 4, "expected 2 move + 2 dwell drags, got \(drags.count)")
        #expect(drags.map(\.point) == [pts[1], pts[2], pts[2], pts[2]])
        #expect(abs(drags[0].tiltX - 0.5) < 0.001 && abs(drags[0].tiltY - 0.2) < 0.001 && abs(drags[0].rotation - 90.0) < 0.001)
        #expect(abs(drags[3].tiltX - (-0.25)) < 0.001 && abs(drags[3].tiltY - 0.4) < 0.001 && abs(drags[3].rotation - 180.0) < 0.001)

        // Cancellation mid-dwell releases mouse button and withdraws pen proximity cleanly.
        let signal = OperationSignal()
        let cancelRec = Recorder()
        let cancelPoster = EventPoster(sink: { e, _ in
            cancelRec.record(e)
            if e.type == .leftMouseDragged && cancelRec.all.filter({ $0.type == .leftMouseDragged }).count == 3 {
                signal.revoke("cancelled mid-dwell")
            }
        }, label: "test.wave2.stylus.cancel")
        cancelPoster.strokeFloorMicros = 1000
        cancelPoster.modifierHeldByPerson = { false }

        let longDwell = Stroke(points: pts, pressures: [0.5, 0.5, 0.5], tiltX: [0.1, 0.1, 0.1], dwellEndTicks: 6)
        await #expect(throws: DesktopError.self) {
            try await cancelPoster.run(signal: signal) {
                try $0.draw([longDwell], pacingMicros: 1000, modifiers: [], target: .process(0))
            }
        }
        let cEvents = cancelRec.all
        #expect(cEvents.filter { $0.type == .leftMouseDragged }.count == 3)
        #expect(cEvents.contains { $0.type == .leftMouseUp })
        #expect(cEvents.last?.type == .tabletProximity && cEvents.last?.entering == false)
    }
}
