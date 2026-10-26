import Foundation
import Testing
@testable import RCUPaint

func temporaryURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("rcupaint-\(UUID().uuidString)-\(name)")
}

/// A deterministic test pattern with transparent, semi-transparent and opaque areas.
func patternImage(width: Int, height: Int, seed: Int = 0) -> RGBAImage {
    var image = RGBAImage(width: width, height: height)
    for y in 0..<height {
        for x in 0..<width {
            let inside = (x - width / 2) * (x - width / 2) + (y - height / 2) * (y - height / 2) < (width * width) / 6
            guard inside || (x + y + seed) % 17 == 0 else { continue }
            let color = SRGB8(UInt8((x * 7 + seed * 13) % 256), UInt8((y * 5 + seed * 3) % 256), UInt8((x * y + seed) % 256))
            image.set(x: x, y: y, color: color, alpha: inside ? 255 : UInt8(40 + (x % 200)))
        }
    }
    return image
}

@Suite struct KraTests {
    @Test func lzfRoundTrip() throws {
        var random = SplitMix64(seed: 7)
        let samples: [[UInt8]] = [
            [UInt8](repeating: 0, count: 16384),
            (0..<16384).map { UInt8($0 % 7) },
            (0..<5000).map { _ in UInt8(random.next() % 256) },
            Array("abcabcabcabcabcabcabcxyzxyzxyz".utf8),
        ]
        for input in samples {
            let packed = KraWriter.lzfCompress(input)
            #expect(try KraTiles.lzfDecompress(packed[...], outputCount: input.count) == input)
        }
        #expect(throws: KraError.self) { try KraTiles.lzfDecompress([0x20, 0x05][...], outputCount: 8) }
    }

    @Test func tileStreamRoundTripCompressedAndRaw() throws {
        let image = patternImage(width: 150, height: 90)
        for compressed in [true, false] {
            let tiles = try KraTiles.decode(KraWriter.encodeTiles(image, compressed: compressed))
            #expect(tiles.tileWidth == 64 && tiles.pixelSize == 4)
            for tile in tiles.tiles {
                for y in 0..<64 where tile.y + y < image.height {
                    for x in 0..<64 where tile.x + x < image.width {
                        let s = ((tile.y + y) * image.width + tile.x + x) * 4, d = (y * 64 + x) * 4
                        #expect(tile.bgra[d] == image.pixels[s + 2] && tile.bgra[d + 2] == image.pixels[s]
                                && tile.bgra[d + 3] == image.pixels[s + 3])
                    }
                }
            }
        }
    }

    @Test func documentRoundTrip() throws {
        let url = temporaryURL("roundtrip.kra")
        defer { try? FileManager.default.removeItem(at: url) }
        let top = patternImage(width: 130, height: 70, seed: 1), bottom = patternImage(width: 130, height: 70, seed: 2)
        try KraWriter.write(to: url, width: 130, height: 70, name: "My Doc", layers: [
            .init(name: "Top", image: top),
            .init(name: "Hidden", image: RGBAImage(width: 130, height: 70), visible: false, compressed: false),
            .init(name: "Bottom", image: bottom, compressed: false),
            .init(name: "Linked", image: nil, nodeType: "filelayer"),
        ], merged: top)
        let document = try KraDocument.open(url)
        #expect(document.width == 130 && document.height == 70 && document.name == "My Doc")
        #expect(document.layers.map(\.name) == ["Top", "Hidden", "Bottom", "Linked"])
        #expect(document.layersBottomToTop.first?.name == "Linked")
        #expect(document.layers[1].visible == false)
        #expect(document.paintLayers.count == 3)
        #expect(try document.layerImage(document.layers[0]) == top)
        #expect(try document.layerImage(document.layers[2]) == bottom)
        #expect(try document.isNonEmpty(document.layers[0]))
        #expect(try !document.isNonEmpty(document.layers[1]))
        #expect(try document.mergedImage() == top)
        #expect(try KraArchive.list(url).contains("My Doc/layers/layer2"))
        #expect(throws: KraError.self) { try KraArchive.read("missing.xml", from: url) }
    }

    /// Verifies the tile decoder and the documented layer order against a document saved by Krita 5.3.
    @Test(.enabled(if: TestResources.kra != nil))
    func realKritaDocument() throws {
        let document = try KraDocument.open(URL(fileURLWithPath: TestResources.kra!))
        #expect(document.width == 1440 && document.height == 1080 && document.name == "Unbenannt")
        #expect(document.layers.count == 16)
        #expect(document.layers.first?.name == "paw-ink")
        #expect(document.layers.last?.visible == false)
        let merged = try document.mergedImage()
        // Composite visible layers (every 3rd row and column) in both candidate orders: only bottom → top, i.e.
        // reversed XML order, reproduces Krita's merged image.
        let images = try document.layers.filter(\.visible).map { ($0.name, try document.layerImage($0)) }
        func error(bottomToTop: [RGBAImage]) -> Double {
            var total = 0.0, count = 0.0
            for y in stride(from: 0, to: document.height, by: 3) {
                for x in stride(from: 0, to: document.width, by: 3) {
                    var r = 0.0, g = 0.0, b = 0.0, a = 0.0
                    for image in bottomToTop {
                        let i = (y * document.width + x) * 4
                        let sa = Double(image.pixels[i + 3]) / 255
                        r = Double(image.pixels[i]) * sa + r * (1 - sa)
                        g = Double(image.pixels[i + 1]) * sa + g * (1 - sa)
                        b = Double(image.pixels[i + 2]) * sa + b * (1 - sa)
                        a = sa + a * (1 - sa)
                    }
                    let i = (y * document.width + x) * 4
                    let ma = Double(merged.pixels[i + 3]) / 255
                    total += abs(r - Double(merged.pixels[i]) * ma) + abs(g - Double(merged.pixels[i + 1]) * ma)
                        + abs(b - Double(merged.pixels[i + 2]) * ma) + abs(a - ma) * 255
                    count += 4
                }
            }
            return total / count
        }
        let correct = error(bottomToTop: images.reversed().map(\.1))
        let wrong = error(bottomToTop: images.map(\.1))
        print("composite mean abs error: reversed XML order \(correct), XML order \(wrong)")
        #expect(correct < 1.0)
        #expect(wrong > correct * 3)
        for layer in document.paintLayers.prefix(3) { #expect(try document.isNonEmpty(layer)) }
    }
}
