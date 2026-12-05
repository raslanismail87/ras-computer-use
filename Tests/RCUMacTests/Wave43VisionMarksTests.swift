import CoreGraphics
import Foundation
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

private func makeRGBA(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) -> [UInt8] {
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

private func countPixels(in img: CapturedImage, x0: Int = 0, y0: Int = 0, x1: Int? = nil, y1: Int? = nil,
                         matching pred: (UInt8, UInt8, UInt8) -> Bool) -> Int {
    let cx0 = max(0, x0), cy0 = max(0, y0)
    let cx1 = min(img.width, x1 ?? img.width), cy1 = min(img.height, y1 ?? img.height)
    guard cx0 < cx1, cy0 < cy1 else { return 0 }
    var count = 0
    for y in cy0..<cy1 {
        let row = y * img.width
        for x in cx0..<cx1 {
            let i = (row + x) * 4
            if pred(img.pixels[i], img.pixels[i + 1], img.pixels[i + 2]) {
                count += 1
            }
        }
    }
    return count
}

private func isAmberPixel(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Bool {
    r >= 200 && g >= 130 && g <= 220 && b <= 65 && Int(r) - Int(b) >= 150
}

private func isRedMarkPixel(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Bool {
    r >= 200 && g <= 95 && b <= 95
}

@Suite struct Wave43VisionMarksTests {

    // MARK: - (a) Unlabeled AX `[e#]` Amber Badges on Full Window & `normalizedRegion` Sub-Crops

    @Test func renderOverlayDrawsAmberBadgesForUnlabeledElementsFullWindowAndSubCrop() {
        // Window sits at screen origin (100, 50) with size 400x240 pt.
        let winOrigin = ScreenPoint(x: 100, y: 50)
        let fullW = 400, fullH = 240
        let fullBase = CapturedImage(
            width: fullW, height: fullH,
            pixels: makeRGBA(width: fullW, height: fullH, r: 0x35, g: 0x35, b: 0x35),
            origin: winOrigin, scale: 1
        )
        let e42 = UIElement(
            ref: "e42", role: "AXButton",
            frame: ScreenRect(x: 320, y: 82, width: 24, height: 32),
            actions: ["AXPress"], depth: 2, windowRef: "w1"
        )
        let offCropEl = UIElement(
            ref: "e17", role: "AXButton",
            frame: ScreenRect(x: 120, y: 82, width: 24, height: 32),
            actions: ["AXPress"], depth: 2, windowRef: "w1"
        )

        // 1. Full-window marks overlay draws visible amber outline + pill badge for `e42`.
        let fullOut = VisionPerception.renderOverlay(
            fullBase, overlay: .marks, marks: [], normalizedRegion: nil, unlabeledElements: [e42]
        )
        #expect(fullOut.width == fullW && fullOut.height == fullH)
        // `e42` projects to local (220..244, 32..64); badge sits directly above/below it.
        let fullAmberNearE42 = countPixels(in: fullOut, x0: 205, y0: 4, x1: 280, y1: 92, matching: isAmberPixel)
        #expect(fullAmberNearE42 >= 120, "expected visible amber badge/outline pixels near e42, got \(fullAmberNearE42)")
        // Unrelated top-left corner stays untouched dark gray.
        let untouchedIdx = (10 * fullW + 10) * 4
        #expect(fullOut.pixels[untouchedIdx] == 0x35 && fullOut.pixels[untouchedIdx + 1] == 0x35 && fullOut.pixels[untouchedIdx + 2] == 0x35)

        // 2. `normalizedRegion` Retina 2x sub-crop of right-top quadrant (x: 0.5..1.0, y: 0.0..0.5 -> screen (300, 50, 200, 120)).
        let normRegion = ScreenRect(x: 0.5, y: 0.0, width: 0.5, height: 0.5)
        let cropW = 400, cropH = 240
        let cropBase = CapturedImage(
            width: cropW, height: cropH,
            pixels: makeRGBA(width: cropW, height: cropH, r: 0x35, g: 0x35, b: 0x35),
            origin: ScreenPoint(x: 300, y: 50), scale: 2.0
        )
        let desktop = MacDesktop()
        let cropOut = desktop.renderOverlay(
            cropBase, overlay: .marks, marks: [], normalizedRegion: normRegion,
            unlabeledElements: [offCropEl, e42]
        )
        #expect(cropOut.width == cropW && cropOut.height == cropH)
        // In the 2x crop, `e42` (320, 82, 24x32) projects to pixel rect (40..88, 64..128) with amber badge nearby.
        let cropAmberNearE42 = countPixels(in: cropOut, x0: 24, y0: 16, x1: 150, y1: 168, matching: isAmberPixel)
        #expect(cropAmberNearE42 >= 300, "expected crisp 2x amber outline/badge near e42 in sub-crop, got \(cropAmberNearE42)")
        // Far-right region of the sub-crop (x: 260..390) has no elements and must stay untouched.
        let cropAmberFarRight = countPixels(in: cropOut, x0: 260, y0: 0, x1: 390, y1: cropH, matching: isAmberPixel)
        #expect(cropAmberFarRight == 0, "expected zero amber pixels away from e42, got \(cropAmberFarRight)")
    }

    // MARK: - (b) Chromatic Mid-Luma Swatch Detection on Neutral Gray Toolbar

    @Test func perceiveDetectsMidLumaBlueSwatchOnGrayToolbarWithNearZeroLumaDelta() async throws {
        let w = 480, h = 200
        // Neutral #808080 toolbar background (luma = 128.0).
        var px = makeRGBA(width: w, height: h, r: 0x80, g: 0x80, b: 0x80)
        // Flat mid-luma #2E8AD8 blue swatch (28x20 pt) at (120, 40): luma = 119.4 (Δluma ≈ 8.6!).
        let swatch = ScreenRect(x: 120, y: 40, width: 28, height: 20)
        fillRect(&px, width: w, height: h, x0: 120, y0: 40, x1: 148, y1: 60, r: 0x2E, g: 0x8A, b: 0xD8)

        let bgLuma = 0.299 * 128.0 + 0.587 * 128.0 + 0.114 * 128.0
        let swatchLuma = 0.299 * Double(0x2E) + 0.587 * Double(0x8A) + 0.114 * Double(0xD8)
        #expect(abs(bgLuma - swatchLuma) < 10.0)

        let cg = makeCGImage(width: w, height: h, rgba: px)
        let winFrame = ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h))
        let scene = try await VisionPerception.perceive(
            cgImage: cg, origin: ScreenPoint(x: 0, y: 0), scale: 1.0,
            windowId: 4301, windowFrame: winFrame
        )

        #expect(!scene.marks.isEmpty, "expected at least one m# mark for the #2E8AD8 swatch on #808080 toolbar")
        let hitMark = scene.marks.first { m in
            guard m.ref.hasPrefix("m") else { return false }
            let mr = ScreenRect(
                x: m.windowFrame.x + m.normalizedRect.x * m.windowFrame.width,
                y: m.windowFrame.y + m.normalizedRect.y * m.windowFrame.height,
                width: m.normalizedRect.width * m.windowFrame.width,
                height: m.normalizedRect.height * m.windowFrame.height
            )
            guard let inter = mr.intersection(swatch) else { return false }
            let iou = inter.area / max(1.0, mr.area + swatch.area - inter.area)
            return iou >= 0.70
        }
        #expect(hitMark != nil, "expected an m# mark matching #2E8AD8 swatch \(swatch); got marks: \(scene.marks.map(\.normalizedRect))")
    }

    @Test func chromaticDetectorSeparatesAdjacentSwatchesDetectsBorderlessIconAndRejectsSmoothGradient() {
        let w = 400, h = 160
        var px = makeRGBA(width: w, height: h, r: 0x80, g: 0x80, b: 0x80)
        // Two touching 28x20 flat swatches: blue #2E8AD8 beside orange #E05A2B.
        let blue = ScreenRect(x: 40, y: 24, width: 28, height: 20)
        let orange = ScreenRect(x: 68, y: 24, width: 28, height: 20)
        fillRect(&px, width: w, height: h, x0: 40, y0: 24, x1: 68, y1: 44, r: 0x2E, g: 0x8A, b: 0xD8)
        fillRect(&px, width: w, height: h, x0: 68, y0: 24, x1: 96, y1: 44, r: 0xE0, g: 0x5A, b: 0x2B)

        // Borderless 20x20 multi-color icon (red upper half + green lower half) on gray toolbar.
        let icon = ScreenRect(x: 160, y: 24, width: 20, height: 20)
        fillRect(&px, width: w, height: h, x0: 160, y0: 24, x1: 180, y1: 34, r: 0xD8, g: 0x3A, b: 0x3A)
        fillRect(&px, width: w, height: h, x0: 160, y0: 34, x1: 180, y1: 44, r: 0x38, g: 0xB8, b: 0x50)

        let img = CapturedImage(width: w, height: h, pixels: px, origin: ScreenPoint(x: 0, y: 0), scale: 1)
        let boxes = VisionPerception.chromaticControlBoxes(img, area: img.frame)

        func matches(_ target: ScreenRect) -> Bool {
            boxes.contains { r in
                guard let hit = r.intersection(target) else { return false }
                let iou = hit.area / max(1.0, r.area + target.area - hit.area)
                return iou >= 0.70
            }
        }
        #expect(matches(blue), "expected blue swatch box; got \(boxes)")
        #expect(matches(orange), "expected adjacent orange swatch box; got \(boxes)")
        #expect(matches(icon), "expected multi-color borderless icon box; got \(boxes)")

        // Smooth full-width rainbow gradient must not spam false swatch marks.
        var grad = [UInt8](repeating: 255, count: 240 * 120 * 4)
        for y in 0..<120 {
            for x in 0..<240 {
                let i = (y * 240 + x) * 4
                grad[i] = UInt8(min(255, x))
                grad[i + 1] = UInt8(min(255, 255 - x))
                grad[i + 2] = UInt8(min(255, y * 2))
                grad[i + 3] = 255
            }
        }
        let gradImg = CapturedImage(width: 240, height: 120, pixels: grad, origin: ScreenPoint(x: 0, y: 0), scale: 1)
        let gradBoxes = VisionPerception.chromaticControlBoxes(gradImg, area: gradImg.frame)
        #expect(gradBoxes.isEmpty, "expected smooth gradient to emit 0 swatch candidates, got \(gradBoxes.count)")

        // Full-window 1440x900 dark-toolbar + white-canvas layout with a mid-luma blue swatch detects cleanly.
        let fw = 1440, fh = 900
        var fullPx = makeRGBA(width: fw, height: fh, r: 0x35, g: 0x35, b: 0x35)
        fillRect(&fullPx, width: fw, height: fh, x0: 120, y0: 52, x1: 1320, y1: 860, r: 0xFF, g: 0xFF, b: 0xFF)
        fillRect(&fullPx, width: fw, height: fh, x0: 240, y0: 14, x1: 268, y1: 34, r: 0x2E, g: 0x8A, b: 0xD8)
        let fullImg = CapturedImage(width: fw, height: fh, pixels: fullPx, origin: ScreenPoint(x: 0, y: 0), scale: 1)
        let fullBoxes = VisionPerception.chromaticControlBoxes(fullImg, area: fullImg.frame)
        let fullSwatch = ScreenRect(x: 240, y: 14, width: 28, height: 20)
        #expect(fullBoxes.contains { r in
            guard let hit = r.intersection(fullSwatch) else { return false }
            return hit.area / max(1.0, r.area + fullSwatch.area - hit.area) >= 0.70
        }, "expected 1440x900 full-window chromatic scan to find toolbar swatch; got \(fullBoxes)")
    }

    // MARK: - (c) Dense Hybrid `[e#]` + `[m#]` Badges: Anti-Overlap & Strict Bounds

    @Test func denseNeighboringUnlabeledAndMarkBadgesStayInBoundsAndAvoidOverlap() {
        let w = 260, h = 120
        let winFrame = ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h))
        let base = CapturedImage(
            width: w, height: h,
            pixels: makeRGBA(width: w, height: h, r: 0x28, g: 0x28, b: 0x28),
            origin: ScreenPoint(x: 0, y: 0), scale: 1
        )

        // 8 tightly packed unlabeled toolbar buttons + 6 adjacent visual marks right beside/below them,
        // including buttons pinned right against image borders.
        var unlabeled: [UIElement] = []
        for idx in 0..<8 {
            unlabeled.append(UIElement(
                ref: "e\(14560 + idx)", role: "AXButton",
                frame: ScreenRect(x: Double(2 + idx * 26), y: 18, width: 23, height: 28),
                actions: ["AXPress"], depth: 2, windowRef: "w1"
            ))
        }
        var marks: [VisualMark] = []
        for idx in 0..<6 {
            let x = Double(6 + idx * 32)
            let nr = ScreenRect(x: x / Double(w), y: 54.0 / Double(h), width: 24.0 / Double(w), height: 22.0 / Double(h))
            marks.append(VisualMark(ref: "m\(idx + 1)", windowId: 4302, windowFrame: winFrame, normalizedRect: nr))
        }

        let hybrid = VisionPerception.renderOverlay(
            base, overlay: .gridAndMarks, marks: marks, normalizedRegion: nil, unlabeledElements: unlabeled
        )
        #expect(hybrid.width == w && hybrid.height == h)
        #expect(hybrid.pixels.count == w * h * 4)
        #expect(countPixels(in: hybrid, matching: isAmberPixel) >= 400)
        #expect(countPixels(in: hybrid, matching: isRedMarkPixel) >= 300)

        // Extreme tiny image stress test: badges wider than image must clamp cleanly without crashing.
        let tiny = CapturedImage(
            width: 36, height: 20,
            pixels: makeRGBA(width: 36, height: 20, r: 0x30, g: 0x30, b: 0x30),
            origin: ScreenPoint(x: 0, y: 0), scale: 1
        )
        let tinyOut = VisionPerception.renderOverlay(
            tiny, overlay: .marks, marks: marks, normalizedRegion: nil, unlabeledElements: unlabeled
        )
        #expect(tinyOut.width == 36 && tinyOut.height == 20 && tinyOut.pixels.count == 36 * 20 * 4)

        // Verify `placeBadgeRect` nudges dense neighboring toolbar badges so they stay in bounds and do not overlap.
        let bounds = CGSize(width: 320, height: 120)
        let badgeSize = CGSize(width: 44, height: 15)
        var placed: [CGRect] = []
        for idx in 0..<6 {
            let anchor = CGRect(x: CGFloat(12 + idx * 26), y: 52, width: 23, height: 28)
            let rect = VisionPerception.placeBadgeRect(size: badgeSize, anchor: anchor, bounds: bounds, placed: placed)
            #expect(rect.minX >= 0 && rect.minY >= 0 && rect.maxX <= bounds.width && rect.maxY <= bounds.height,
                    "badge \(idx) out of bounds: \(rect)")
            for prev in placed {
                let inter = rect.intersection(prev)
                #expect(inter.isNull || inter.isEmpty, "badge \(idx) \(rect) overlapped previous badge \(prev)")
            }
            placed.append(rect)
        }

        // Staggered-Y regression test (> 20 items so Swift introsort executes full quicksort partitioning):
        // verifies strict weak ordering never traps on `(y=0,x=100)`, `(y=5,x=50)`, `(y=10,x=0)` style triples.
        var staggered: [UIElement] = []
        for idx in 0..<36 {
            let y = Double((idx * 5) % 95)
            let x = Double(220 - ((idx * 37) % 210))
            staggered.append(UIElement(
                ref: "e\(2000 + idx)", role: "AXButton",
                frame: ScreenRect(x: x, y: y, width: 20, height: 18),
                actions: ["AXPress"], depth: 2, windowRef: "w1"
            ))
        }
        let staggeredOut = VisionPerception.renderOverlay(
            base, overlay: .marks, marks: marks, normalizedRegion: nil, unlabeledElements: staggered
        )
        #expect(staggeredOut.width == w && staggeredOut.height == h && staggeredOut.pixels.count == w * h * 4)
        #expect(countPixels(in: staggeredOut, matching: isAmberPixel) >= 400)
    }

    // MARK: - Smart AX Suppression (`MacDesktop.interactiveAXFrames`)

    @Test func smartAXSuppressionSkipsOversizedUnlabeledContainersButKeepsLabeledAndCompactControls() async throws {
        let app = AppRef(name: "Studio", bundleId: "com.example.studio", pid: 4303, toolkit: "qt")
        let win1 = WindowInfo(ref: "w1", title: "Canvas", role: "AXWindow",
                              frame: ScreenRect(x: 0, y: 0, width: 600, height: 300), isMain: true, isFocused: true, windowId: 1)
        let win2 = WindowInfo(ref: "w2", title: "Other", role: "AXWindow",
                              frame: ScreenRect(x: 0, y: 0, width: 400, height: 200), isMain: false, isFocused: false, windowId: 2)

        let labeledBtn = UIElement(ref: "e1", role: "AXButton", title: "Brush",
                                   frame: ScreenRect(x: 10, y: 10, width: 60, height: 24), actions: ["AXPress"], windowRef: "w1")
        var ocrBtn = UIElement(ref: "e2", role: "AXButton",
                               frame: ScreenRect(x: 80, y: 10, width: 48, height: 24), actions: ["AXPress"], windowRef: "w1")
        ocrBtn.visibleText = "100%"
        let compactUnlabeled = UIElement(ref: "e3", role: "AXButton",
                                         frame: ScreenRect(x: 140, y: 10, width: 23, height: 32), actions: ["AXPress"], windowRef: "w1")
        // Oversized unlabeled interactive container & unlabeled toolbar must NOT suppress `m#` marks inside them.
        let oversizedUnlabeledContainer = UIElement(ref: "e4", role: "AXGroup",
                                                    frame: ScreenRect(x: 100, y: 30, width: 300, height: 64),
                                                    actions: ["AXPress"], windowRef: "w1")
        let unlabeledToolbar = UIElement(ref: "e5", role: "AXToolbar",
                                         frame: ScreenRect(x: 0, y: 0, width: 250, height: 50),
                                         actions: ["AXShowMenu"], windowRef: "w1")
        let otherWindowBtn = UIElement(ref: "e6", role: "AXButton", title: "Other",
                                       frame: ScreenRect(x: 20, y: 20, width: 40, height: 24), actions: ["AXPress"], windowRef: "w2")

        let snap = Snapshot(
            id: 1, app: app, windows: [win1, win2],
            elements: [labeledBtn, ocrBtn, compactUnlabeled, oversizedUnlabeledContainer, unlabeledToolbar, otherWindowBtn],
            focusedRef: nil, truncated: false, unanswered: false, durationMs: 1.0
        )

        let axFrames = MacDesktop.interactiveAXFrames(in: snap, windowRef: "w1")
        #expect(axFrames.count == 3)
        #expect(axFrames.contains(labeledBtn.frame!))
        #expect(axFrames.contains(ocrBtn.frame!))
        #expect(axFrames.contains(compactUnlabeled.frame!))
        #expect(!axFrames.contains(oversizedUnlabeledContainer.frame!))
        #expect(!axFrames.contains(unlabeledToolbar.frame!))
        #expect(!axFrames.contains(otherWindowBtn.frame!))

        // End-to-end check: a #2E8AD8 swatch sitting inside `oversizedUnlabeledContainer` still emits an `m#` mark!
        let w = 480, h = 160
        var px = makeRGBA(width: w, height: h, r: 0x80, g: 0x80, b: 0x80)
        fillRect(&px, width: w, height: h, x0: 200, y0: 44, x1: 228, y1: 64, r: 0x2E, g: 0x8A, b: 0xD8)
        let cg = makeCGImage(width: w, height: h, rgba: px)
        let scene = try await VisionPerception.perceive(
            cgImage: cg, origin: ScreenPoint(x: 0, y: 0), scale: 1.0,
            windowId: 1, windowFrame: ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h)),
            axFrames: axFrames
        )
        #expect(!scene.marks.isEmpty, "swatch inside oversized unlabeled AX container must still emit an m# mark")
    }
}
