import CoreGraphics
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

private func makeRGBACGImage(width: Int, height: Int, rgba: [UInt8]) -> CGImage {
    let data = Data(rgba) as CFData
    let provider = CGDataProvider(data: data)!
    return CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
    )!
}

private func makeSolidRGBA(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) -> [UInt8] {
    var px = [UInt8](repeating: 255, count: width * height * 4)
    for i in stride(from: 0, to: px.count, by: 4) {
        px[i] = r; px[i + 1] = g; px[i + 2] = b; px[i + 3] = 255
    }
    return px
}

private func paintRect(_ px: inout [UInt8], width w: Int, height h: Int,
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

@Suite struct Wave42MacAccuracyTests {

    // MARK: - Pillar 3A: Polarity-Safe Interior-Masked Canvas Border Guard

    @Test func borderGuardSurvivesDarkInteriorPaintButCatchesCanvasPan() {
        let w = 600, h = 400
        // Medium gray pasteboard (#808080) with subtle window chrome bars outside the canvas sheet.
        var px = makeSolidRGBA(width: w, height: h, r: 128, g: 128, b: 128)
        // Add a dark left dock & top ruler chrome outside the sheet so corners have stable exterior structure.
        paintRect(&px, width: w, height: h, x0: 0, y0: 0, x1: 120, y1: h, r: 42, g: 44, b: 48)
        paintRect(&px, width: w, height: h, x0: 120, y0: 0, x1: w, y1: 48, r: 58, g: 60, b: 64)
        // White paper sheet inside gray pasteboard: x 150..510 (0.25..0.85), y 60..340 (0.15..0.85).
        paintRect(&px, width: w, height: h, x0: 150, y0: 60, x1: 510, y1: 340, r: 252, g: 252, b: 252)

        let cgInitial = makeRGBACGImage(width: w, height: h, rgba: px)
        let winFrame = ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h))
        let frame = VisionPerception.detectCanvasFrame(cgImage: cgInitial, windowId: 777, windowFrame: winFrame, axFrames: [])
        #expect(frame.borderVisible)
        #expect(VisionPerception.verifyCanvasBorder(cgImage: cgInitial, frame: frame))

        // Paint dark sky (#2E8AD8) across upper half and dark green (#306B24) across lower half,
        // flipping the interior sheet brightness from lighter-than-pasteboard to darker-than-pasteboard.
        var painted = px
        paintRect(&painted, width: w, height: h, x0: 152, y0: 62, x1: 508, y1: 200, r: 46, g: 138, b: 216)
        paintRect(&painted, width: w, height: h, x0: 152, y0: 200, x1: 508, y1: 338, r: 48, g: 107, b: 36)
        let cgPainted = makeRGBACGImage(width: w, height: h, rgba: painted)
        #expect(VisionPerception.verifyCanvasBorder(cgImage: cgPainted, frame: frame),
                "painting dark colors inside canvas must NOT falsely trip canvas frame changed")

        // Also verify flat uniform #808080 pasteboard (zero nearby chrome) + full edge-to-edge pure black fill (#000000).
        var flatGray = makeSolidRGBA(width: w, height: h, r: 128, g: 128, b: 128)
        paintRect(&flatGray, width: w, height: h, x0: 150, y0: 60, x1: 510, y1: 340, r: 255, g: 255, b: 255)
        let cgFlatWhite = makeRGBACGImage(width: w, height: h, rgba: flatGray)
        let flatFrame = VisionPerception.detectCanvasFrame(cgImage: cgFlatWhite, windowId: 778, windowFrame: winFrame, axFrames: [])
        var flatBlack = makeSolidRGBA(width: w, height: h, r: 128, g: 128, b: 128)
        paintRect(&flatBlack, width: w, height: h, x0: 150, y0: 60, x1: 510, y1: 340, r: 0, g: 0, b: 0)
        // Add busy interior white strokes inside the black sheet too.
        paintRect(&flatBlack, width: w, height: h, x0: 170, y0: 80, x1: 490, y1: 320, r: 240, g: 240, b: 240)
        let cgFlatBlack = makeRGBACGImage(width: w, height: h, rgba: flatBlack)
        #expect(VisionPerception.verifyCanvasBorder(cgImage: cgFlatBlack, frame: flatFrame),
                "edge-to-edge pure black fill on uniform gray pasteboard must NOT trip border guard")

        // Panning/shifting the canvas sheet by 25 px MUST still invalidate the border guard.
        var shifted = makeSolidRGBA(width: w, height: h, r: 128, g: 128, b: 128)
        paintRect(&shifted, width: w, height: h, x0: 0, y0: 0, x1: 120, y1: h, r: 42, g: 44, b: 48)
        paintRect(&shifted, width: w, height: h, x0: 120, y0: 0, x1: w, y1: 48, r: 58, g: 60, b: 64)
        paintRect(&shifted, width: w, height: h, x0: 175, y0: 85, x1: 535, y1: 365, r: 252, g: 252, b: 252)
        let cgShifted = makeRGBACGImage(width: w, height: h, rgba: shifted)
        #expect(VisionPerception.verifyCanvasBorder(cgImage: cgShifted, frame: frame) == false,
                "panning the canvas sheet by 25 px must still invalidate the border guard")
    }

    // MARK: - Pillar 3B: Zero-Key On-Device VisualComparison (SSIM + Edge F1 + CIELAB ΔE)

    @Test func compareImagesScoresIdenticalLocalizedCorruptionAndDifferentScenes() {
        let w = 256, h = 256
        var base = makeSolidRGBA(width: w, height: h, r: 240, g: 242, b: 245)
        // Sky band + green hill + red center motif.
        paintRect(&base, width: w, height: h, x0: 0, y0: 0, x1: w, y1: 120, r: 88, g: 168, b: 232)
        paintRect(&base, width: w, height: h, x0: 0, y0: 160, x1: w, y1: h, r: 92, g: 178, b: 74)
        paintRect(&base, width: w, height: h, x0: 96, y0: 80, x1: 160, y1: 190, r: 224, g: 62, b: 54)
        let cgBase = makeRGBACGImage(width: w, height: h, rgba: base)

        // 1. Identical images: score > 0.98, meanDeltaE < 0.5.
        let identical = VisionPerception.compareImages(live: cgBase, reference: cgBase)
        #expect(identical.score > 0.98, "identical score=\(identical.score)")
        #expect(identical.ssim > 0.98)
        #expect(identical.edgeF1 > 0.98)
        #expect(identical.meanDeltaE < 0.5, "identical dE=\(identical.meanDeltaE)")

        // 2. Localized top-right patch corruption: worst region must identify "top-right".
        var corrupted = base
        paintRect(&corrupted, width: w, height: h, x0: 176, y0: 8, x1: 248, y1: 80, r: 20, g: 18, b: 22)
        let cgCorrupted = makeRGBACGImage(width: w, height: h, rgba: corrupted)
        let localized = VisionPerception.compareImages(live: cgCorrupted, reference: cgBase)
        #expect(localized.score < identical.score)
        #expect(localized.worstRegions.first?.name == "top-right",
                "expected top-right worst region, got \(localized.worstRegions.map(\.name))")

        // 3. Completely different image (inverted solid magenta/dark checkerboard): score < 0.45.
        var other = makeSolidRGBA(width: w, height: h, r: 24, g: 12, b: 36)
        paintRect(&other, width: w, height: h, x0: 20, y0: 20, x1: 120, y1: 230, r: 240, g: 40, b: 210)
        let cgOther = makeRGBACGImage(width: w, height: h, rgba: other)
        let different = VisionPerception.compareImages(live: cgOther, reference: cgBase)
        #expect(different.score < 0.45, "completely different image scored too high: \(different.score)")
    }

    @Test func compareImageRefusesCredentialFiles() async {
        await #expect(throws: Error.self) {
            _ = try await VisionPerception.compareImage(
                windowId: 1,
                normalizedRect: nil,
                referencePath: "/tmp/.env",
                keyFiles: []
            )
        }
        await #expect(throws: Error.self) {
            _ = try await VisionPerception.compareImage(
                windowId: 1,
                normalizedRect: nil,
                referencePath: "/Users/example/secret.png",
                keyFiles: ["/Users/example/secret.png"]
            )
        }
    }
}
