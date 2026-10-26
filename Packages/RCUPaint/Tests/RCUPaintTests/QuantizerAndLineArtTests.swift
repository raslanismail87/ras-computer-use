import Foundation
import Testing
@testable import RCUPaint

/// Renders strokes on an opaque background (handy for synthetic test images).
func renderStrokes(width: Int, height: Int, palette: [SRGB8], strokes: [PaintStroke],
                   background: SRGB8? = .white) -> RGBAImage {
    let plan = PaintPlan(width: width, height: height, palette: palette.map { PaletteEntry(color: $0, name: "c") },
                         layers: [PaintLayer(name: "test", kind: .line, strokes: strokes)])
    return Simulator.render(plan: plan, background: background)
}

@Suite struct QuantizerTests {
    @Test func recoversSyntheticEightColourImageExactly() {
        let colors = [SRGB8(230, 40, 40), SRGB8(40, 200, 60), SRGB8(30, 60, 220), SRGB8(250, 220, 30),
                      SRGB8(240, 240, 240), SRGB8(20, 20, 20), SRGB8(150, 80, 200), SRGB8(250, 160, 190)]
        var image = RGBAImage(width: 96, height: 64)
        for y in 0..<64 {
            for x in 0..<96 { image.set(x: x, y: y, color: colors[(x / 24) + 4 * (y / 32)]) }
        }
        let planes = ColorPlanes(image: image)
        let foreground = [Bool](repeating: true, count: image.pixelCount)
        let result = Quantizer.quantize(planes: planes, foreground: foreground, fit: foreground,
                                        colorRange: 4...16, target: 0.5)
        #expect(result.k == 8)
        #expect(Set(result.palette) == Set(colors))
        for y in 0..<64 {
            for x in 0..<96 {
                #expect(result.palette[Int(result.labels[y * 96 + x])] == image.color(x: x, y: y))
            }
        }
        #expect((result.deltaEByK[7] ?? 0) > 0.5)
    }

    @Test func wuPrefixesAreNested() {
        var rgb: [UInt8] = []
        for i in 0..<3000 { rgb += [UInt8(i % 256), UInt8((i * 7) % 256), UInt8((i * 13) % 256)] }
        let palettes = Quantizer.wuPalettes(rgb: rgb, maxColors: 12)
        #expect(palettes.count == 12)
        #expect(palettes[0].count == 1 && palettes[11].count == 12)
    }

    @Test func modeFillUsesNeighbourLabels() {
        // A 1-px dark line between two labelled areas is excluded from the fit and takes a neighbour label.
        var image = RGBAImage(width: 20, height: 10)
        for y in 0..<10 {
            for x in 0..<20 { image.set(x: x, y: y, color: x < 10 ? SRGB8(250, 200, 160) : SRGB8(120, 200, 250)) }
            image.set(x: 10, y: y, color: SRGB8(10, 10, 10))
        }
        let planes = ColorPlanes(image: image)
        let foreground = [Bool](repeating: true, count: 200)
        let fit = (0..<200).map { $0 % 20 != 10 }
        let result = Quantizer.quantize(planes: planes, foreground: foreground, fit: fit, colorRange: 2...4, target: 0.5)
        #expect(result.k == 2)
        for y in 0..<10 {
            let label = result.labels[y * 20 + 10]
            #expect(label == result.labels[y * 20 + 9] || label == result.labels[y * 20 + 11])
        }
    }
}

@Suite struct LineArtTests {
    func extract(_ image: RGBAImage, options: LineArtOptions = .init()) -> LineArtResult {
        let planes = ColorPlanes(image: image)
        let foreground = image.alphaMask().values
        let masks = LineArt.masks(planes: planes, foreground: foreground, options: options)
        let under = [Float](repeating: 255, count: image.pixelCount)
        return LineArt.extract(planes: planes, masks: masks, underLuma: under, options: options)
    }

    @Test(arguments: [1.5, 2.0, 3.0, 4.0, 5.0])
    func recoversLineWidth(_ width: Double) {
        let image = renderStrokes(width: 160, height: 60, palette: [.black],
                                  strokes: [PaintStroke(color: 0, width: width, points: [Point(20, 25), Point(140, 37)],
                                                        role: .line)])
        let result = extract(image)
        let long = result.strokes.filter { Polyline.length($0.points) > 60 }
        #expect(long.count == 1, "strokes: \(result.strokes.map { ($0.width, $0.points.count) })")
        guard let stroke = long.first else { return }
        #expect(abs(stroke.width - width) <= 0.5, "estimated \(stroke.width) for \(width)")
        let ends = [stroke.points.first!, stroke.points.last!].sorted { $0.x < $1.x }
        #expect(ends[0].distance(to: Point(20, 25)) < width / 2 + 2)
        #expect(ends[1].distance(to: Point(140, 37)) < width / 2 + 2)
        #expect(result.palette.count >= 1 && ColorMath.lab(result.palette[0]).L < 25)
    }

    @Test func joinsThroughCornersAndJunctions() {
        let strokes = [
            PaintStroke(color: 0, width: 3, points: [Point(20, 100), Point(80, 20), Point(140, 100)], role: .line),
            PaintStroke(color: 0, width: 3, points: [Point(20, 130), Point(160, 130)], role: .line),
            PaintStroke(color: 0, width: 3, points: [Point(90, 130), Point(90, 175)], role: .line),
        ]
        let image = renderStrokes(width: 180, height: 190, palette: [.black], strokes: strokes)
        let result = extract(image)
        let significant = result.strokes.filter { Polyline.length($0.points) > 12 }
        // The caret becomes one stroke; the T junction joins its straight bar and leaves the stem separate.
        #expect(significant.count == 3, "\(significant.map { Polyline.length($0.points) })")
        let caret = significant.max { Polyline.length($0.points) < Polyline.length($1.points) }!
        #expect(Polyline.length(caret.points) > 180)
        #expect(significant.contains { s in
            abs(s.points.first!.y - 130) < 3 && abs(s.points.last!.y - 130) < 3 && Polyline.length(s.points) > 125
        })
        #expect(significant.allSatisfy { abs($0.width - 3) <= 0.5 })
    }

    @Test func thickPartsBecomeRegions() {
        let image = renderStrokes(width: 120, height: 80, palette: [.black], strokes: [
            PaintStroke(color: 0, width: 16, points: [Point(30, 40), Point(90, 40)], role: .line),
            PaintStroke(color: 0, width: 2, points: [Point(10, 70), Point(110, 70)], role: .line),
        ])
        let planes = ColorPlanes(image: image)
        let masks = LineArt.masks(planes: planes, foreground: image.alphaMask().values, options: .init())
        #expect(masks.thick[40 * 120 + 60] && !masks.thin[40 * 120 + 60])
        #expect(masks.thin[70 * 120 + 60] && !masks.thick[70 * 120 + 60])
        #expect(LineArt.darkMask(of: image)[60, 70])
    }
}
