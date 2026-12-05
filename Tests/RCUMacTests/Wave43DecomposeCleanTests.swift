import CoreGraphics
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

private func makeCGImage(width: Int, height: Int, rgba: [UInt8]) -> CGImage {
    let data = Data(rgba) as CFData
    let provider = CGDataProvider(data: data)!
    return CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: true,
        intent: .defaultIntent
    )!
}

private func makeSolidRGBA(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) -> [UInt8] {
    var px = [UInt8](repeating: 255, count: width * height * 4)
    for i in stride(from: 0, to: px.count, by: 4) {
        px[i] = r
        px[i + 1] = g
        px[i + 2] = b
        px[i + 3] = 255
    }
    return px
}

private func fillRect(
    _ px: inout [UInt8],
    width w: Int,
    height h: Int,
    x0: Int,
    y0: Int,
    x1: Int,
    y1: Int,
    r: UInt8,
    g: UInt8,
    b: UInt8
) {
    let cx0 = max(0, x0), cy0 = max(0, y0)
    let cx1 = min(w, x1), cy1 = min(h, y1)
    guard cx0 < cx1, cy0 < cy1 else { return }
    for y in cy0..<cy1 {
        let row = y * w
        for x in cx0..<cx1 {
            let i = (row + x) * 4
            px[i] = r
            px[i + 1] = g
            px[i + 2] = b
            px[i + 3] = 255
        }
    }
}

private func parseHex(_ hex: String) -> (r: Int, g: Int, b: Int)? {
    guard hex.hasPrefix("#"), hex.count == 7, let val = Int(hex.dropFirst(), radix: 16) else { return nil }
    return ((val >> 16) & 0xFF, (val >> 8) & 0xFF, val & 0xFF)
}

private func findLayer(
    in layers: [DecomposedColorLayer],
    near target: (Int, Int, Int),
    maxDeltaE: Double = 12.0
) -> DecomposedColorLayer? {
    layers.min { lhs, rhs in
        let dl = parseHex(lhs.hex).map { ColourSample.deltaE2000($0, target) } ?? .infinity
        let dr = parseHex(rhs.hex).map { ColourSample.deltaE2000($0, target) } ?? .infinity
        return dl < dr
    }.flatMap { best in
        guard let rgb = parseHex(best.hex), ColourSample.deltaE2000(rgb, target) < maxDeltaE else {
            return nil
        }
        return best
    }
}

private func strokePixelBounds(
    _ stroke: DecomposedStroke,
    width: Int,
    height: Int
) -> (minX: Double, maxX: Double, minY: Double, maxY: Double)? {
    guard !stroke.points.isEmpty else { return nil }
    var minX = Double.infinity, maxX = -Double.infinity
    var minY = Double.infinity, maxY = -Double.infinity
    for pt in stroke.points {
        let x = pt.x * Double(width)
        let y = pt.y * Double(height)
        if x < minX { minX = x }
        if x > maxX { maxX = x }
        if y < minY { minY = y }
        if y > maxY { maxY = y }
    }
    return (minX, maxX, minY, maxY)
}

@Suite struct Wave43DecomposeCleanTests {

    // MARK: - (a) Anti-Aliased Ink-Fringe Speckle Filtering vs Real Compact Pupil Preservation

    @Test func stripsOnePixelDarkBrownFringeAlongPinkGreenBorderWhilePreservingSixBySixPupil() throws {
        // 240x240 cel-shaded scene:
        // - Upper half bright pink (#F480B8), lower half bright green (#48C458)
        // - Large 80x80 dark-brown anchor block (#4E2E1A) so largestCompPixels = 6400 >= 80
        // - Real 6x6 dark-brown pupil inside pink at x 150..<156, y 50..<56 (clearancePx = 3.0 >= 2.0)
        // - Five 1x10 dark-brown anti-aliased fringe segments along the pink/green border (y == 120)
        //   (each has pixelCount = 10 < 14, clearancePx = 1.0 < 1.85, perimeter = 22 >= 12)
        let w = 240, h = 240
        var px = makeSolidRGBA(width: w, height: h, r: 244, g: 128, b: 184)
        fillRect(&px, width: w, height: h, x0: 0, y0: 120, x1: w, y1: h, r: 72, g: 196, b: 88)
        // Large dark-brown feature.
        fillRect(&px, width: w, height: h, x0: 16, y0: 16, x1: 96, y1: 96, r: 78, g: 46, b: 26)
        // Real 6x6 dark-brown pupil.
        fillRect(&px, width: w, height: h, x0: 150, y0: 50, x1: 156, y1: 56, r: 78, g: 46, b: 26)
        // 1 px anti-aliased dark-brown fringe segments along the bright pink/green border.
        for startX in [105, 125, 145, 165, 185] {
            fillRect(&px, width: w, height: h, x0: startX, y0: 120, x1: startX + 10, y1: 121, r: 78, g: 46, b: 26)
        }

        let img = makeCGImage(width: w, height: h, rgba: px)
        let (ref, _) = try ReferenceDecomposer.decompose(
            cgImage: img,
            mode: .contours,
            maxColors: 6,
            maxStrokes: 40,
            minArea: 0.0005,
            smooth: false
        )

        let brown = try #require(findLayer(in: ref.layers, near: (78, 46, 26)))

        // Zero seeds and zero boundary strokes may remain along the y == 120 pink/green border.
        for seed in brown.seeds {
            let sy = seed.y * Double(h)
            #expect(abs(sy - 120.5) > 6.0, "stray fringe seed survived at (\(seed.x * Double(w)), \(sy))")
        }
        for stroke in brown.strokes {
            let bounds = try #require(strokePixelBounds(stroke, width: w, height: h))
            let onBorder = bounds.minY >= 115.0 && bounds.maxY <= 126.0
            #expect(!onBorder, "stray fringe stroke survived along pink/green border: \(bounds)")
        }

        // Only the 80x80 anchor block and the 6x6 pupil should survive.
        #expect(brown.strokes.count == 2)
        let pupilSeed = brown.seeds.first { seed in
            let sx = seed.x * Double(w)
            let sy = seed.y * Double(h)
            return sx >= 150.0 && sx <= 156.0 && sy >= 50.0 && sy <= 56.0
        }
        #expect(pupilSeed != nil, "6x6 dark-brown pupil seed must be preserved")

        let pupilStroke = brown.strokes.first { stroke in
            guard let b = strokePixelBounds(stroke, width: w, height: h) else { return false }
            return abs(b.minX - 150.0) <= 1.0 && abs(b.maxX - 156.0) <= 1.0
                && abs(b.minY - 50.0) <= 1.0 && abs(b.maxY - 56.0) <= 1.0
        }
        #expect(pupilStroke != nil, "6x6 dark-brown pupil boundary stroke must be preserved")
    }

    @Test func stripsSmoothedAntiAliasedInkFringeBetweenPinkAndBlackInkWhilePreservingPupil() throws {
        // Exercises default `smooth: true` (3x3 median filter): a 1 px dark-brown transition band
        // sandwiched between bright pink and a 3 px black ink line survives median filtering,
        // and must still be stripped by ink-fringe component filtering while preserving the 6x6 pupil.
        let w = 240, h = 240
        var px = makeSolidRGBA(width: w, height: h, r: 244, g: 128, b: 184)
        fillRect(&px, width: w, height: h, x0: 0, y0: 124, x1: w, y1: h, r: 72, g: 196, b: 88)
        // 3 px black ink line separating pink and green.
        fillRect(&px, width: w, height: h, x0: 0, y0: 121, x1: w, y1: 124, r: 10, g: 10, b: 10)
        // Large dark-brown block + 6x6 dark-brown pupil.
        fillRect(&px, width: w, height: h, x0: 16, y0: 16, x1: 96, y1: 96, r: 84, g: 48, b: 28)
        fillRect(&px, width: w, height: h, x0: 150, y0: 50, x1: 156, y1: 56, r: 84, g: 48, b: 28)
        // 1 px dark-brown anti-aliased fringe along the top edge of the black ink line.
        for startX in [105, 130, 155, 180] {
            fillRect(&px, width: w, height: h, x0: startX, y0: 120, x1: startX + 10, y1: 121, r: 84, g: 48, b: 28)
        }

        let img = makeCGImage(width: w, height: h, rgba: px)
        let (ref, _) = try ReferenceDecomposer.decompose(
            cgImage: img,
            mode: .contours,
            maxColors: 6,
            maxStrokes: 40,
            minArea: 0.0005,
            smooth: true
        )

        let brown = try #require(findLayer(in: ref.layers, near: (84, 48, 28)))
        for seed in brown.seeds {
            let sy = seed.y * Double(h)
            #expect(abs(sy - 120.5) > 6.0, "smoothed fringe seed survived at y=\(sy)")
        }
        for stroke in brown.strokes {
            let b = try #require(strokePixelBounds(stroke, width: w, height: h))
            #expect(!(b.minY >= 115.0 && b.maxY <= 126.0), "smoothed fringe stroke survived: \(b)")
        }
        let pupilStroke = brown.strokes.first { stroke in
            guard let b = strokePixelBounds(stroke, width: w, height: h) else { return false }
            return b.minX >= 149.0 && b.maxX <= 157.0 && b.minY >= 49.0 && b.maxY <= 57.0
        }
        #expect(pupilStroke != nil, "6x6 pupil must survive under smooth=true")
    }

    @Test func fringeFilterVerifiesPupilClearanceAndPreservesStandaloneMinorityAccents() throws {
        // Direct mask-level check of `filterFringeComponents`:
        // 1) With largest component >= 80 px: strips 1x10 fringe (clearance 1.0 < 1.85),
        //    preserves 6x6 pupil (clearance >= 2.0).
        let w = 120, h = 120
        var barrier = [UInt8](repeating: 255, count: w * h)
        // 20x20 main block (400 px >= 80).
        for y in 10..<30 { for x in 10..<30 { barrier[y * w + x] = 0 } }
        // 6x6 pupil (36 px, center DT clearance = 3.0 >= 2.0).
        for y in 50..<56 { for x in 50..<56 { barrier[y * w + x] = 0 } }
        // 1x10 thin fringe speckle (10 px < 14, 10*12 < 400, clearance = 1.0 < 1.85).
        for x in 70..<80 { barrier[90 * w + x] = 0 }

        let dtSq = VisionPerception.euclideanDistanceTransform2D(barrier: barrier, width: w, height: h)
        let comps = ReferenceDecomposer.filterFringeComponents(
            barrier: &barrier,
            dtSq: dtSq,
            width: w,
            height: h,
            minSeedPixels: 4
        )

        #expect(comps.count == 2)
        let pupil = try #require(comps.first { $0.area == 36 })
        #expect(pupil.clearancePx >= 2.0)
        // Fringe pixels must be cleared back to barrier (255), while pupil pixels remain open (0).
        for x in 70..<80 {
            #expect(barrier[90 * w + x] == 255)
        }
        #expect(barrier[53 * w + 53] == 0)

        // 2) Standalone minority-color layer (largest component < 80 px) must NOT strip thin accents.
        var minorityBarrier = [UInt8](repeating: 255, count: w * h)
        for y in 10..<16 { for x in 10..<16 { minorityBarrier[y * w + x] = 0 } } // 36 px (< 80)
        for x in 40..<48 { minorityBarrier[40 * w + x] = 0 } // 1x8 thin accent
        let minorityDt = VisionPerception.euclideanDistanceTransform2D(barrier: minorityBarrier, width: w, height: h)
        let minorityComps = ReferenceDecomposer.filterFringeComponents(
            barrier: &minorityBarrier,
            dtSq: minorityDt,
            width: w,
            height: h,
            minSeedPixels: 4
        )
        #expect(minorityComps.count == 2)
        #expect(minorityBarrier[40 * w + 44] == 0)
    }

    // MARK: - (b) 1 px Under-Ink Seam Overlap Without Adjacent Bright-Color Bleed

    @Test func brightColorExpandsOnePixelUnderBlackInkWithoutBleedingAcrossBrightBorder() throws {
        // 200x200 image:
        // - White background (#F8F8F8)
        // - Bright blue block (#4090E0, luma ≈ 129 >= 75) at x 40..<100, y 40..<160
        // - Bright green block (#28B446, luma ≈ 126 >= 75) at x 100..<160, y 40..<160
        //   (direct bright-to-bright seam at x == 100 with NO ink)
        // - 3 px black ink (#0A0A0A, luma = 10 < 60) bordering:
        //   left of blue (x 37..<40), right of green (x 160..<163), bottom of both (y 160..<163)
        let w = 200, h = 200
        var px = makeSolidRGBA(width: w, height: h, r: 248, g: 248, b: 248)
        fillRect(&px, width: w, height: h, x0: 40, y0: 40, x1: 100, y1: 160, r: 64, g: 144, b: 224)
        fillRect(&px, width: w, height: h, x0: 100, y0: 40, x1: 160, y1: 160, r: 40, g: 180, b: 70)
        fillRect(&px, width: w, height: h, x0: 37, y0: 40, x1: 40, y1: 163, r: 10, g: 10, b: 10)
        fillRect(&px, width: w, height: h, x0: 160, y0: 40, x1: 163, y1: 163, r: 10, g: 10, b: 10)
        fillRect(&px, width: w, height: h, x0: 37, y0: 160, x1: 163, y1: 163, r: 10, g: 10, b: 10)

        let img = makeCGImage(width: w, height: h, rgba: px)

        let (ref, _) = try ReferenceDecomposer.decompose(
            cgImage: img,
            mode: .contours,
            maxColors: 6,
            maxStrokes: 40,
            minArea: 0.01,
            smooth: false
        )

        let blue = try #require(findLayer(in: ref.layers, near: (64, 144, 224)))
        let blueStroke = try #require(blue.strokes.first)
        let bb = try #require(strokePixelBounds(blueStroke, width: w, height: h))
        // Expands 1 px under left (40 -> 39) and bottom (160 -> 161) black ink lines.
        #expect(abs(bb.minX - 39.0) < 0.05, "expected blue minX=39, got \(bb.minX)")
        #expect(abs(bb.maxY - 161.0) < 0.05, "expected blue maxY=161, got \(bb.maxY)")
        // Does NOT bleed across direct bright-green border (x == 100) or white top border (y == 40).
        #expect(abs(bb.maxX - 100.0) < 0.05, "blue bled past green border: maxX=\(bb.maxX)")
        #expect(abs(bb.minY - 40.0) < 0.05, "blue bled past white border: minY=\(bb.minY)")

        let green = try #require(findLayer(in: ref.layers, near: (40, 180, 70)))
        let greenStroke = try #require(green.strokes.first)
        let gb = try #require(strokePixelBounds(greenStroke, width: w, height: h))
        // Does NOT bleed across direct bright-blue border (x == 100) or white top border (y == 40).
        #expect(abs(gb.minX - 100.0) < 0.05, "green bled past blue border: minX=\(gb.minX)")
        #expect(abs(gb.minY - 40.0) < 0.05, "green bled past white border: minY=\(gb.minY)")
        // Expands 1 px under right (160 -> 161) and bottom (160 -> 161) black ink lines.
        #expect(abs(gb.maxX - 161.0) < 0.05, "expected green maxX=161, got \(gb.maxX)")
        #expect(abs(gb.maxY - 161.0) < 0.05, "expected green maxY=161, got \(gb.maxY)")

        // Also verify under default `smooth: true` using full-height vertical bands (free of
        // 3-color median corner junctions) that 1 px dilation still tucks cleanly under ink only.
        var bandPx = makeSolidRGBA(width: w, height: h, r: 248, g: 248, b: 248)
        fillRect(&bandPx, width: w, height: h, x0: 37, y0: 0, x1: 40, y1: h, r: 10, g: 10, b: 10)
        fillRect(&bandPx, width: w, height: h, x0: 40, y0: 0, x1: 100, y1: h, r: 64, g: 144, b: 224)
        fillRect(&bandPx, width: w, height: h, x0: 100, y0: 0, x1: 160, y1: h, r: 40, g: 180, b: 70)
        fillRect(&bandPx, width: w, height: h, x0: 160, y0: 0, x1: 163, y1: h, r: 10, g: 10, b: 10)
        let bandImg = makeCGImage(width: w, height: h, rgba: bandPx)
        let (smoothRef, _) = try ReferenceDecomposer.decompose(
            cgImage: bandImg,
            mode: .contours,
            maxColors: 6,
            maxStrokes: 40,
            minArea: 0.01,
            smooth: true
        )
        let smoothBlue = try #require(findLayer(in: smoothRef.layers, near: (64, 144, 224)))
        let smoothBlueStroke = try #require(smoothBlue.strokes.first)
        let smoothBlueBounds = try #require(strokePixelBounds(smoothBlueStroke, width: w, height: h))
        #expect(abs(smoothBlueBounds.minX - 39.0) < 0.05, "smooth=true expected blue minX=39, got \(smoothBlueBounds.minX)")
        #expect(abs(smoothBlueBounds.maxX - 100.0) < 0.05, "smooth=true blue bled past green: maxX=\(smoothBlueBounds.maxX)")

        let smoothGreen = try #require(findLayer(in: smoothRef.layers, near: (40, 180, 70)))
        let smoothGreenStroke = try #require(smoothGreen.strokes.first)
        let smoothGreenBounds = try #require(strokePixelBounds(smoothGreenStroke, width: w, height: h))
        #expect(abs(smoothGreenBounds.minX - 100.0) < 0.05, "smooth=true green bled past blue: minX=\(smoothGreenBounds.minX)")
        #expect(abs(smoothGreenBounds.maxX - 161.0) < 0.05, "smooth=true expected green maxX=161, got \(smoothGreenBounds.maxX)")
    }

    @Test func dilateMaskIntoDarkInkHonorsExactLumaCutoffAndSinglePixelRadius() {
        let w = 10, h = 10
        var barrier = [UInt8](repeating: 255, count: w * h)
        // Foreground 2x2 patch at x 4..<6, y 4..<6.
        for y in 4..<6 { for x in 4..<6 { barrier[y * w + x] = 0 } }

        var workLuma = [Float](repeating: 200.0, count: w * h)
        // Dark ink strip (luma 59.9 < 60) on the left across x 2..<4 (2 px wide).
        for y in 4..<6 {
            workLuma[y * w + 3] = 59.9
            workLuma[y * w + 2] = 10.0
        }
        // Threshold boundary (luma == 60.0) on the right at x == 6 must NOT dilate.
        for y in 4..<6 {
            workLuma[y * w + 6] = 60.0
        }

        ReferenceDecomposer.dilateMaskIntoDarkInk(barrier: &barrier, workLuma: workLuma, width: w, height: h)

        // Expanded exactly 1 px into dark ink at x == 3, NOT 2 px into x == 2.
        #expect(barrier[4 * w + 3] == 0)
        #expect(barrier[5 * w + 3] == 0)
        #expect(barrier[4 * w + 2] == 255)
        #expect(barrier[5 * w + 2] == 255)
        // Never expanded into luma == 60.0 on the right or luma == 200.0 above/below.
        #expect(barrier[4 * w + 6] == 255)
        #expect(barrier[5 * w + 6] == 255)
        #expect(barrier[3 * w + 4] == 255)
        #expect(barrier[6 * w + 4] == 255)
    }

    @Test func darkPaletteLayerDoesNotDilateUnderBlackInk() throws {
        // Dark brown (#3C2214, sRGB luma ≈ 40.2 < 75) bordering a 3 px black ink line must NOT dilate into ink.
        let w = 200, h = 200
        var px = makeSolidRGBA(width: w, height: h, r: 245, g: 245, b: 245)
        fillRect(&px, width: w, height: h, x0: 40, y0: 40, x1: 120, y1: 140, r: 60, g: 34, b: 20)
        // 3 px black ink surrounding left and bottom of dark-brown block.
        fillRect(&px, width: w, height: h, x0: 37, y0: 40, x1: 40, y1: 143, r: 8, g: 8, b: 8)
        fillRect(&px, width: w, height: h, x0: 37, y0: 140, x1: 120, y1: 143, r: 8, g: 8, b: 8)

        let img = makeCGImage(width: w, height: h, rgba: px)
        let (ref, _) = try ReferenceDecomposer.decompose(
            cgImage: img,
            mode: .contours,
            maxColors: 5,
            maxStrokes: 40,
            minArea: 0.01,
            smooth: false
        )

        let darkBrown = try #require(findLayer(in: ref.layers, near: (60, 34, 20)))
        let stroke = try #require(darkBrown.strokes.first)
        let b = try #require(strokePixelBounds(stroke, width: w, height: h))
        #expect(abs(b.minX - 40.0) < 0.05, "dark layer (luma < 75) must not dilate into black ink: minX=\(b.minX)")
        #expect(abs(b.maxY - 140.0) < 0.05, "dark layer (luma < 75) must not dilate into black ink: maxY=\(b.maxY)")
    }
}
