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

private func strokeCircle(
    _ px: inout [UInt8],
    width w: Int,
    height h: Int,
    cx: Double,
    cy: Double,
    radius: Double,
    thickness: Double,
    r: UInt8,
    g: UInt8,
    b: UInt8
) {
    let half = thickness * 0.5
    let inner = max(0, radius - half)
    let outer = radius + half
    for y in 0..<h {
        let dy = Double(y) + 0.5 - cy
        for x in 0..<w {
            let dx = Double(x) + 0.5 - cx
            let d = hypot(dx, dy)
            if d >= inner && d <= outer {
                let i = (y * w + x) * 4
                px[i] = r
                px[i + 1] = g
                px[i + 2] = b
                px[i + 3] = 255
            }
        }
    }
}

@Suite struct Wave3DecomposeMacTests {

    @Test func lineartModeExtractsSingleCenterlineForThickCircleNotDoubleWalls() throws {
        // Thick 10 px black circle on a 240x240 white canvas.
        // A contour detector would emit 2 concentric rings (inner + outer walls);
        // centerline skeletonization must produce 1 single closed centerline stroke!
        let w = 240, h = 240
        var px = makeSolidRGBA(width: w, height: h, r: 255, g: 255, b: 255)
        strokeCircle(&px, width: w, height: h, cx: 120, cy: 120, radius: 64, thickness: 10, r: 10, g: 10, b: 10)
        let img = makeCGImage(width: w, height: h, rgba: px)

        let (ref, preview) = try ReferenceDecomposer.decompose(
            cgImage: img,
            mode: .lineart,
            maxColors: 4,
            maxStrokes: 40,
            minArea: 0.01
        )

        #expect(ref.width == w)
        #expect(ref.height == h)
        #expect(ref.mode == "lineart")
        #expect(preview != nil)
        #expect((preview?.count ?? 0) > 100)

        // Single closed centerline ring, not a doubled inner/outer outline pair!
        #expect(ref.inkStrokes.count == 1)
        let ring = try #require(ref.inkStrokes.first)
        #expect(ring.closed)
        #expect(ring.svgPath.hasPrefix("M "))
        #expect(ring.pressures?.count == ring.points.count)

        // All centerline points should lie close to radius 64 / 240 ≈ 0.267 from (0.5, 0.5).
        for pt in ring.points {
            let distPx = hypot((pt.x - 0.5) * Double(w), (pt.y - 0.5) * Double(h))
            #expect(abs(distPx - 64.0) < 4.0)
        }
    }

    @Test func lineartModeExtractsSingleCenterlinesForThickCircleAndCross() throws {
        let w = 240, h = 240
        var px = makeSolidRGBA(width: w, height: h, r: 255, g: 255, b: 255)
        // Thick 8 px circle + thick 8 px horizontal & vertical cross bars inside.
        strokeCircle(&px, width: w, height: h, cx: 120, cy: 120, radius: 70, thickness: 8, r: 12, g: 12, b: 12)
        fillRect(&px, width: w, height: h, x0: 50, y0: 116, x1: 190, y1: 124, r: 12, g: 12, b: 12)
        fillRect(&px, width: w, height: h, x0: 116, y0: 50, x1: 124, y1: 190, r: 12, g: 12, b: 12)
        let img = makeCGImage(width: w, height: h, rgba: px)

        let (ref, _) = try ReferenceDecomposer.decompose(
            cgImage: img,
            mode: .lineart,
            maxColors: 4,
            maxStrokes: 60,
            minArea: 0.01
        )

        // Circle + cross splits cleanly at the center + 4 rim junctions into ~8 single-centerline pieces
        // (far fewer than double-walled outlines, and every stroke carries DT pressure).
        #expect(ref.inkStrokes.count >= 4)
        #expect(ref.inkStrokes.count <= 14)
        for s in ref.inkStrokes {
            #expect(s.points.count >= 2)
            #expect(s.pressures?.count == s.points.count)
            #expect(!s.svgPath.isEmpty)
        }
    }

    @Test func colorLayerDecompositionFindsAccurateKMeansHexesAndInteriorDTSeeds() throws {
        // 300x200 image with 3 distinct crisp color blocks:
        // - Background sky blue (#4090E0)
        // - Left red block (#DC2828) at x 20..120, y 40..160 (center ~0.233, 0.500)
        // - Right green block (#28B446) at x 170..270, y 40..160 (center ~0.733, 0.500)
        let w = 300, h = 200
        var px = makeSolidRGBA(width: w, height: h, r: 64, g: 144, b: 224)
        fillRect(&px, width: w, height: h, x0: 20, y0: 40, x1: 120, y1: 160, r: 220, g: 40, b: 40)
        fillRect(&px, width: w, height: h, x0: 170, y0: 40, x1: 270, y1: 160, r: 40, g: 180, b: 70)
        let img = makeCGImage(width: w, height: h, rgba: px)

        let (ref, preview) = try ReferenceDecomposer.decompose(
            cgImage: img,
            mode: .contours,
            maxColors: 6,
            maxStrokes: 40,
            minArea: 0.05
        )

        #expect(preview != nil)
        #expect(ref.layers.count == 3)
        // Back-to-front area ordering: blue background is largest (layer_1).
        #expect(ref.layers[0].index == 1)
        #expect(ref.layers[0].areaFraction > 0.5)

        func parseHex(_ hex: String) -> (r: Int, g: Int, b: Int)? {
            guard hex.hasPrefix("#"), hex.count == 7, let val = Int(hex.dropFirst(), radix: 16) else { return nil }
            return ((val >> 16) & 0xFF, (val >> 8) & 0xFF, val & 0xFF)
        }

        // Verify red block layer is found with accurate perceptual color (ΔE2000 < 8) and interior seed inside [20..120, 40..160].
        let redLayer = ref.layers.first { layer in
            guard let rgb = parseHex(layer.hex) else { return false }
            return ColourSample.deltaE2000(rgb, (220, 40, 40)) < 8.0
        }
        let red = try #require(redLayer)
        let redSeed = try #require(red.seeds.first)
        #expect(redSeed.x > 0.12 && redSeed.x < 0.35)
        #expect(redSeed.y > 0.30 && redSeed.y < 0.70)
        #expect(red.clearancePx >= 30.0)

        // Verify green block layer is found with accurate color and interior seed inside [170..270, 40..160].
        let greenLayer = ref.layers.first { layer in
            guard let rgb = parseHex(layer.hex) else { return false }
            return ColourSample.deltaE2000(rgb, (40, 180, 70)) < 8.0
        }
        let green = try #require(greenLayer)
        let greenSeed = try #require(green.seeds.first)
        #expect(greenSeed.x > 0.60 && greenSeed.x < 0.85)
        #expect(greenSeed.y > 0.30 && greenSeed.y < 0.70)
    }

    @Test func loadSafeImageDataRefusesEnvFilesKeyFilesAndSymlinks() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rcu-wave3-decompose-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 1. Refuse `.env` and `.env.local`
        let envFile = tmpDir.appendingPathComponent(".env")
        try Data("SECRET=123".utf8).write(to: envFile)
        #expect(throws: ReferenceDecomposer.Failure.self) {
            _ = try ReferenceDecomposer.decompose(imagePath: envFile.path)
        }

        let envLocal = tmpDir.appendingPathComponent(".env.local")
        try Data("SECRET=456".utf8).write(to: envLocal)
        #expect(throws: ReferenceDecomposer.Failure.self) {
            _ = try ReferenceDecomposer.loadSafeImageData(at: envLocal.path)
        }

        // 2. Refuse `.pem` / `.key` credential files
        let pemFile = tmpDir.appendingPathComponent("server.pem")
        try Data("-----BEGIN PRIVATE KEY-----".utf8).write(to: pemFile)
        #expect(throws: ReferenceDecomposer.Failure.self) {
            _ = try ReferenceDecomposer.loadSafeImageData(at: pemFile.path)
        }

        // 3. Refuse symlinks (`O_NOFOLLOW`)
        let targetFile = tmpDir.appendingPathComponent("real.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: targetFile)
        let symLink = tmpDir.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: symLink, withDestinationURL: targetFile)
        #expect(throws: ReferenceDecomposer.Failure.self) {
            _ = try ReferenceDecomposer.loadSafeImageData(at: symLink.path)
        }

        // 4. Refuse explicit `keyFiles` inode match
        #expect(throws: ReferenceDecomposer.Failure.self) {
            _ = try ReferenceDecomposer.loadSafeImageData(at: targetFile.path, keyFiles: [targetFile.path])
        }
    }
}
