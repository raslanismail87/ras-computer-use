import Foundation
import Testing
@testable import RCUPaint

/// Deterministic degradations used for the scikit-image cross-check (see README): a 3×3 box blur of all four
/// channels, and per-channel posterisation to 8 levels.
func boxBlurred(_ image: RGBAImage) -> RGBAImage {
    var out = image
    let w = image.width, h = image.height
    for y in 0..<h {
        for x in 0..<w {
            for c in 0..<4 {
                var sum = 0, count = 0
                for dy in -1...1 {
                    for dx in -1...1 {
                        let nx = x + dx, ny = y + dy
                        guard nx >= 0, ny >= 0, nx < w, ny < h else { continue }
                        sum += Int(image.pixels[(ny * w + nx) * 4 + c])
                        count += 1
                    }
                }
                out.pixels[(y * w + x) * 4 + c] = UInt8((sum + count / 2) / count)
            }
        }
    }
    return out
}

func posterized(_ image: RGBAImage) -> RGBAImage {
    var out = image
    for i in 0..<image.pixelCount {
        for c in 0..<3 { out.pixels[i * 4 + c] = (image.pixels[i * 4 + c] >> 5) << 5 | 16 }
    }
    return out
}

@Suite struct ImageAndMetricsTests {
    @Test func pngRoundTripKeepsStraightAlpha() throws {
        let image = patternImage(width: 37, height: 23, seed: 3)
        let decoded = try RGBAImage.load(data: image.pngData())
        #expect(decoded == image)
        let url = temporaryURL("image.png")
        defer { try? FileManager.default.removeItem(at: url) }
        try image.write(to: url)
        #expect(try RGBAImage.load(url: url) == image)
        #expect(try RGBAImage(cgImage: image.cgImage()) == image)
    }

    @Test func compositeAndDownscale() {
        var image = RGBAImage(width: 4, height: 2)
        image.set(x: 0, y: 0, color: SRGB8(200, 100, 0), alpha: 128)
        image.set(x: 1, y: 0, color: SRGB8(10, 20, 30), alpha: 255)
        let over = image.composited(over: .white)
        #expect(over.color(x: 0, y: 0) == SRGB8(227, 177, 127))
        #expect(over.color(x: 1, y: 0) == SRGB8(10, 20, 30))
        #expect(over.color(x: 2, y: 1) == .white && over.alpha(x: 2, y: 1) == 255)
        let big = RGBAImage(width: 200, height: 100, fill: SRGB8(9, 99, 199), alpha: 255)
        let small = big.downscaled(maxSide: 50)
        #expect(small.width == 50 && small.height == 25)
        #expect(small.color(x: 10, y: 10) == SRGB8(9, 99, 199) && small.alpha(x: 10, y: 10) == 255)
        #expect(big.downscaled(maxSide: 500) == big)
    }

    @Test func identicalImagesScorePerfectly() {
        let image = patternImage(width: 64, height: 48, seed: 5)
        let m = Metrics.compare(result: image, reference: image, lineMask: LineArt.darkMask(of: image))
        #expect(abs(m.ssim - 1) < 1e-9 && abs(m.ssimWhite - 1) < 1e-9 && abs(m.ssimGray - 1) < 1e-9)
        #expect(m.meanDeltaE == 0 && m.p95DeltaE == 0 && m.iou == 1)
        #expect(m.lineFScore == 1)
        #expect(Metrics.compare(result: image, reference: image).lineFScore == nil)
    }

    @Test func metricsRespondToDifferences() {
        let reference = RGBAImage(width: 40, height: 40, fill: SRGB8(200, 50, 50), alpha: 255)
        var shifted = reference
        for y in 0..<40 { for x in 0..<20 { shifted.set(x: x, y: y, color: SRGB8(200, 50, 50), alpha: 0) } }
        let m = Metrics.compare(result: shifted, reference: reference)
        #expect(abs(m.iou - 0.5) < 1e-9)
        #expect(m.comparedPixels == 1600)
        #expect(m.ssim == min(m.ssimWhite, m.ssimGray) && m.ssim < 0.9)
        #expect(m.meanDeltaE > 10)
    }

    @Test func ssimMatchesScikitImageOnSyntheticImage() {
        // Values computed with skimage.metrics.structural_similarity(gaussian_weights=True, sigma=1.5,
        // use_sample_covariance=False, data_range=255) on the same luma planes (see README).
        let w = 48, h = 40
        var x = [Float](repeating: 0, count: w * h), y = x
        for i in 0..<(w * h) {
            let base: Int = (i % w) * 5 + (i / w) * 3
            let noise: Int = (i * 7919) % 23 - 11
            x[i] = Float(base)
            y[i] = Float(base + noise)
        }
        let value = Metrics.ssim(x, y, width: w, height: h)
        #expect(abs(value - 0.8284200636) < 1e-5, "\(value)")
    }

    /// Cross-check against scikit-image on the reference artwork (numbers recorded in README.md).
    @Test(.enabled(if: TestResources.reference != nil))
    func ssimCrossCheckOnReference() throws {
        let reference = try RGBAImage.load(url: URL(fileURLWithPath: TestResources.reference!))
        let blurred = boxBlurred(reference), quantized = posterized(reference)
        let scratch = TestResources.scratch
        if FileManager.default.fileExists(atPath: scratch.path) {
            try blurred.write(to: scratch.appendingPathComponent("crosscheck_blur.png"))
            try quantized.write(to: scratch.appendingPathComponent("crosscheck_posterize.png"))
        }
        let context = MetricsContext(reference: reference)
        let b = context.compare(blurred), q = context.compare(quantized)
        print("SSIM cross-check: blur white \(b.ssimWhite) gray \(b.ssimGray); posterize white \(q.ssimWhite) gray \(q.ssimGray)")
        let skimage = (blurWhite: 0.9795096971, blurGray: 0.9775710976, posterWhite: 0.9653658736, posterGray: 0.9656018330)
        #expect(abs(b.ssimWhite - skimage.blurWhite) < 0.002)
        #expect(abs(b.ssimGray - skimage.blurGray) < 0.002)
        #expect(abs(q.ssimWhite - skimage.posterWhite) < 0.002)
        #expect(abs(q.ssimGray - skimage.posterGray) < 0.002)
    }
}
