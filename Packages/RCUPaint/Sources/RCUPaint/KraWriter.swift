import Foundation

/// Writer of minimal Krita documents (maindoc.xml, mergedimage.png and tiled paint layers), for tests and known-good
/// fixtures; Krita itself opens them.
public enum KraWriter {
    public struct LayerSpec {
        public var name: String
        public var image: RGBAImage?
        public var nodeType = "paintlayer"
        public var visible = true
        public var compressed = true

        public init(name: String, image: RGBAImage?, nodeType: String = "paintlayer", visible: Bool = true, compressed: Bool = true) {
            self.name = name; self.image = image; self.nodeType = nodeType; self.visible = visible; self.compressed = compressed
        }
    }

    /// Writes `layers` in XML order (top of the stack first, as Krita does).
    public static func write(to url: URL, width: Int, height: Int, name: String = "Test", layers: [LayerSpec],
                      merged: RGBAImage) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("krawriter-\(UUID().uuidString)")
        let layerDir = root.appendingPathComponent(name).appendingPathComponent("layers")
        try fm.createDirectory(at: layerDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        var elements: [String] = []
        for (i, layer) in layers.enumerated() {
            let filename = "layer\(i + 2)"
            elements.append("""
               <layer name="\(layer.name)" filename="\(filename)" nodetype="\(layer.nodeType)" visible="\(layer.visible ? 1 : 0)" \
            opacity="255" compositeop="normal" colorspacename="RGBA" x="0" y="0" locked="0"/>
            """)
            if let image = layer.image, layer.nodeType == "paintlayer" {
                try encodeTiles(image, compressed: layer.compressed).write(to: layerDir.appendingPathComponent(filename))
                try Data([0, 0, 0, 0]).write(to: layerDir.appendingPathComponent(filename + ".defaultpixel"))
            }
        }
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE DOC PUBLIC '-//KDE//DTD krita 2.0//EN' 'http://www.calligra.org/DTD/krita-2.0.dtd'>
        <DOC xmlns="http://www.calligra.org/DTD/krita" syntaxVersion="2.0" kritaVersion="5.3.4" editor="Krita">
         <IMAGE height="\(height)" colorspacename="RGBA" mime="application/x-kra" name="\(name)" width="\(width)">
          <layers>
        \(elements.joined(separator: "\n"))
          </layers>
         </IMAGE>
        </DOC>
        """
        try Data(xml.utf8).write(to: root.appendingPathComponent("maindoc.xml"))
        try Data("application/x-krita".utf8).write(to: root.appendingPathComponent("mimetype"))
        try merged.write(to: root.appendingPathComponent("mergedimage.png"))
        try? fm.removeItem(at: url)
        try zip(in: root, output: url, arguments: ["-q", "-X", "-0", url.path, "mimetype"])
        try zip(in: root, output: url, arguments: ["-q", "-X", "-r", url.path, "maindoc.xml", "mergedimage.png", name])
    }

    private static func zip(in directory: URL, output: URL, arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = arguments
        process.currentDirectoryURL = directory
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw KraError.unzipFailed("zip exited \(process.terminationStatus)") }
    }

    /// Krita tile stream: only tiles with any non-zero byte are stored, like Krita does for sparse devices.
    static func encodeTiles(_ image: RGBAImage, compressed: Bool, tileSize: Int = 64) -> Data {
        var body = Data()
        var count = 0
        for ty in stride(from: 0, to: image.height, by: tileSize) {
            for tx in stride(from: 0, to: image.width, by: tileSize) {
                var bgra = [UInt8](repeating: 0, count: tileSize * tileSize * 4)
                var any = false
                for y in 0..<tileSize where ty + y < image.height {
                    for x in 0..<tileSize where tx + x < image.width {
                        let s = ((ty + y) * image.width + tx + x) * 4, d = (y * tileSize + x) * 4
                        bgra[d] = image.pixels[s + 2]
                        bgra[d + 1] = image.pixels[s + 1]
                        bgra[d + 2] = image.pixels[s]
                        bgra[d + 3] = image.pixels[s + 3]
                        if image.pixels[s + 3] != 0 { any = true }
                    }
                }
                guard any else { continue }
                var payload: [UInt8]
                let packed = lzfCompress(linearize(bgra, pixelSize: 4))
                if compressed && packed.count < bgra.count {
                    payload = [1] + packed
                } else {
                    payload = [0] + bgra
                }
                body.append(Data("\(tx),\(ty),LZF,\(payload.count)\n".utf8))
                body.append(Data(payload))
                count += 1
            }
        }
        var data = Data("VERSION 2\nTILEWIDTH \(tileSize)\nTILEHEIGHT \(tileSize)\nPIXELSIZE 4\nDATA \(count)\n".utf8)
        data.append(body)
        return data
    }

    static func linearize(_ interleaved: [UInt8], pixelSize: Int) -> [UInt8] {
        let pixels = interleaved.count / pixelSize
        var out = [UInt8](repeating: 0, count: interleaved.count)
        for i in 0..<pixels {
            for c in 0..<pixelSize { out[c * pixels + i] = interleaved[i * pixelSize + c] }
        }
        return out
    }

    /// Greedy LZF compressor (hash of 3 bytes, distance < 8192, length ≤ 264).
    static func lzfCompress(_ input: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var literals: [UInt8] = []
        var table = [Int](repeating: -1, count: 1 << 14)
        func flush() {
            var start = 0
            while start < literals.count {
                let n = min(32, literals.count - start)
                out.append(UInt8(n - 1))
                out.append(contentsOf: literals[start..<(start + n)])
                start += n
            }
            literals.removeAll(keepingCapacity: true)
        }
        var i = 0
        while i < input.count {
            if i + 2 < input.count {
                let h = ((Int(input[i]) << 6) ^ (Int(input[i + 1]) << 3) ^ Int(input[i + 2]) ^ (Int(input[i]) << 11)) & ((1 << 14) - 1)
                let ref = table[h]
                table[h] = i
                if ref >= 0, i - ref - 1 < 8192, input[ref] == input[i], input[ref + 1] == input[i + 1],
                   input[ref + 2] == input[i + 2] {
                    var length = 3
                    let maxLength = min(264, input.count - i)
                    while length < maxLength && input[ref + length] == input[i + length] { length += 1 }
                    flush()
                    let offset = i - ref - 1, l = length - 2
                    if l < 7 {
                        out.append(UInt8((l << 5) | (offset >> 8)))
                    } else {
                        out.append(UInt8((7 << 5) | (offset >> 8)))
                        out.append(UInt8(l - 7))
                    }
                    out.append(UInt8(offset & 0xFF))
                    i += length
                    continue
                }
            }
            literals.append(input[i])
            i += 1
        }
        flush()
        return out
    }
}
