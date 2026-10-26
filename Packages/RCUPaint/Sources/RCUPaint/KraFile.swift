import Foundation

public enum KraError: Error, CustomStringConvertible {
    case unzipFailed(String)
    case missingMember(String)
    case invalidDocument(String)
    case invalidTiles(String)
    case unsupportedPixelSize(Int)

    public var description: String {
        switch self {
        case .unzipFailed(let message): "unzip failed: \(message)"
        case .missingMember(let name): "archive member not found: \(name)"
        case .invalidDocument(let message): "invalid maindoc.xml: \(message)"
        case .invalidTiles(let message): "invalid tile data: \(message)"
        case .unsupportedPixelSize(let size): "unsupported pixel size \(size) (only 8-bit RGBA is decoded)"
        }
    }
}

/// A layer element of maindoc.xml.
public struct KraLayer: Codable, Sendable, Equatable {
    public var name: String
    public var filename: String
    public var nodeType: String
    public var visible: Bool
    public var opacity: Int
    public var compositeOp: String
    public var colorSpace: String
    public var x: Int
    public var y: Int
    /// Nesting depth (0 = top-level, 1 = inside a group, …).
    public var depth: Int

    public var isPaintLayer: Bool { nodeType == "paintlayer" }
}

/// A Krita document read from its ZIP container with `/usr/bin/unzip`.
///
/// `layers` keeps the XML order, which Krita writes **top of the stack first** (the first `layer` element is the
/// topmost layer; children of a group follow the group element, again top first).
public struct KraDocument: Sendable {
    public let url: URL
    public let width: Int
    public let height: Int
    public let name: String
    public let layers: [KraLayer]

    public var layersBottomToTop: [KraLayer] { layers.reversed() }
    public var paintLayers: [KraLayer] { layers.filter(\.isPaintLayer) }

    public static func open(_ url: URL) throws -> KraDocument {
        let xml = try KraArchive.read("maindoc.xml", from: url)
        let parsed = try MaindocParser.parse(xml)
        return KraDocument(url: url, width: parsed.width, height: parsed.height, name: parsed.name, layers: parsed.layers)
    }

    /// The flattened projection Krita stores next to the layers.
    public func mergedImage() throws -> RGBAImage {
        try RGBAImage.load(data: KraArchive.read("mergedimage.png", from: url))
    }

    public func layerMember(_ layer: KraLayer) -> String { "\(name)/layers/\(layer.filename)" }

    /// Decodes a paint layer's tiles into an image of the document size (straight RGBA).
    public func layerImage(_ layer: KraLayer) throws -> RGBAImage {
        let data = try KraArchive.read(layerMember(layer), from: url)
        let tiles = try KraTiles.decode(data)
        var image = RGBAImage(width: width, height: height)
        if let pixel = try? KraArchive.read(layerMember(layer) + ".defaultpixel", from: url), pixel.count == 4,
           pixel[pixel.startIndex + 3] != 0 {
            let bytes = [UInt8](pixel)
            for i in 0..<(width * height) {
                image.pixels[i * 4] = bytes[2]
                image.pixels[i * 4 + 1] = bytes[1]
                image.pixels[i * 4 + 2] = bytes[0]
                image.pixels[i * 4 + 3] = bytes[3]
            }
        }
        let w = width, h = height
        image.pixels.withUnsafeMutableBufferPointer { out in
            for tile in tiles.tiles {
                tile.bgra.withUnsafeBufferPointer { bgra in
                    for ty in 0..<tiles.tileHeight {
                        let y = tile.y + layer.y + ty
                        guard y >= 0, y < h else { continue }
                        for tx in 0..<tiles.tileWidth {
                            let x = tile.x + layer.x + tx
                            guard x >= 0, x < w else { continue }
                            let s = (ty * tiles.tileWidth + tx) * 4, d = (y * w + x) * 4
                            out[d] = bgra[s + 2]
                            out[d + 1] = bgra[s + 1]
                            out[d + 2] = bgra[s]
                            out[d + 3] = bgra[s + 3]
                        }
                    }
                }
            }
        }
        return image
    }

    /// A layer is non-empty when any stored tile has a non-zero alpha (or its default pixel is not transparent).
    public func isNonEmpty(_ layer: KraLayer) throws -> Bool {
        guard layer.isPaintLayer else { return false }
        if let pixel = try? KraArchive.read(layerMember(layer) + ".defaultpixel", from: url), pixel.count == 4,
           pixel[pixel.startIndex + 3] != 0 { return true }
        let tiles = try KraTiles.decode(try KraArchive.read(layerMember(layer), from: url))
        return tiles.tiles.contains { tile in stride(from: 3, to: tile.bgra.count, by: 4).contains { tile.bgra[$0] != 0 } }
    }
}

public enum KraArchive {
    /// Member names of the archive (`unzip -Z1`).
    public static func list(_ url: URL) throws -> [String] {
        let data = try run(["-Z1", url.path])
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    /// Bytes of one member (`unzip -p`).
    public static func read(_ member: String, from url: URL) throws -> Data {
        let escaped = member.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
            .replacingOccurrences(of: "*", with: "\\*").replacingOccurrences(of: "?", with: "\\?")
        let data = try run(["-p", url.path, escaped])
        if data.isEmpty, try !list(url).contains(member) { throw KraError.missingMember(member) }
        return data
    }

    static func run(_ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = arguments
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let message = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            if process.terminationStatus == 11 { return Data() }  // no matching member
            throw KraError.unzipFailed(String(decoding: message, as: UTF8.self))
        }
        return data
    }
}

/// Krita's tiled paint-device format (KisTileCompressor2): an ASCII header, then per tile `x,y,LZF,<size>\n`
/// followed by `size` bytes whose first byte is 1 (LZF-compressed, channel-planar) or 0 (raw, interleaved).
public enum KraTiles {
    public struct Tile: Sendable {
        public var x: Int
        public var y: Int
        /// Interleaved pixels in Krita's channel order (B, G, R, A for 8-bit RGBA).
        public var bgra: [UInt8]
    }

    public struct Layer: Sendable {
        public var tileWidth: Int
        public var tileHeight: Int
        public var pixelSize: Int
        public var tiles: [Tile]
    }

    public static func decode(_ data: Data) throws -> Layer {
        let bytes = [UInt8](data)
        var position = 0
        func line() throws -> String {
            guard let end = bytes[position...].firstIndex(of: 10) else { throw KraError.invalidTiles("truncated header") }
            let text = String(decoding: bytes[position..<end], as: UTF8.self)
            position = end + 1
            return text
        }
        var header: [String: Int] = [:]
        for _ in 0..<5 {
            let parts = try line().split(separator: " ")
            guard parts.count == 2, let value = Int(parts[1]) else { throw KraError.invalidTiles("bad header line") }
            header[String(parts[0])] = value
        }
        guard header["VERSION"] == 2, let tw = header["TILEWIDTH"], let th = header["TILEHEIGHT"],
              let pixelSize = header["PIXELSIZE"], let count = header["DATA"] else {
            throw KraError.invalidTiles("unsupported header \(header)")
        }
        guard pixelSize == 4 else { throw KraError.unsupportedPixelSize(pixelSize) }
        let tileBytes = tw * th * pixelSize
        var tiles: [Tile] = []
        tiles.reserveCapacity(count)
        for _ in 0..<count {
            let fields = try line().split(separator: ",")
            guard fields.count == 4, let x = Int(fields[0]), let y = Int(fields[1]), let size = Int(fields[3]),
                  position + size <= bytes.count, size >= 1 else { throw KraError.invalidTiles("bad tile header") }
            let payload = bytes[(position + 1)..<(position + size)]
            let pixels: [UInt8]
            switch bytes[position] {
            case 1:
                let planar = try lzfDecompress(payload, outputCount: tileBytes)
                pixels = delinearize(planar, pixelSize: pixelSize)
            case 0:
                guard payload.count == tileBytes else { throw KraError.invalidTiles("raw tile size") }
                pixels = Array(payload)
            default:
                throw KraError.invalidTiles("unknown compression flag \(bytes[position])")
            }
            tiles.append(Tile(x: x, y: y, bgra: pixels))
            position += size
        }
        return Layer(tileWidth: tw, tileHeight: th, pixelSize: pixelSize, tiles: tiles)
    }

    /// Standard LZF (liblzf / Krita's lzff_decompress): control byte < 32 copies `ctrl + 1` literals; otherwise a
    /// back reference of length `(ctrl >> 5) + 2` (plus a length byte when the field is 7) at distance
    /// `((ctrl & 31) << 8) + next + 1`.
    public static func lzfDecompress(_ input: ArraySlice<UInt8>, outputCount: Int) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: outputCount)
        let produced = input.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { out -> Int in
                var ip = 0, op = 0
                let end = source.count
                while ip < end {
                    let ctrl = Int(source[ip])
                    ip += 1
                    if ctrl < 32 {
                        let length = ctrl + 1
                        guard op + length <= outputCount, ip + length <= end else { return -1 }
                        for k in 0..<length { out[op + k] = source[ip + k] }
                        op += length
                        ip += length
                    } else {
                        var length = ctrl >> 5
                        if length == 7 {
                            guard ip < end else { return -1 }
                            length += Int(source[ip])
                            ip += 1
                        }
                        guard ip < end else { return -1 }
                        let reference = op - ((ctrl & 0x1F) << 8) - Int(source[ip]) - 1
                        ip += 1
                        length += 2
                        guard reference >= 0, op + length <= outputCount else { return -1 }
                        for k in 0..<length { out[op + k] = out[reference + k] }
                        op += length
                    }
                }
                return op
            }
        }
        guard produced == outputCount else {
            throw KraError.invalidTiles(produced < 0 ? "corrupt LZF stream" : "LZF produced \(produced) of \(outputCount) bytes")
        }
        return output
    }

    /// Planar (all channel-0 bytes, then channel 1, …) to interleaved.
    static func delinearize(_ planar: [UInt8], pixelSize: Int) -> [UInt8] {
        let pixels = planar.count / pixelSize
        var out = [UInt8](repeating: 0, count: planar.count)
        planar.withUnsafeBufferPointer { source in
            out.withUnsafeMutableBufferPointer { destination in
                for c in 0..<pixelSize {
                    for i in 0..<pixels { destination[i * pixelSize + c] = source[c * pixels + i] }
                }
            }
        }
        return out
    }
}

enum MaindocParser {
    struct Result {
        var width = 0
        var height = 0
        var name = ""
        var layers: [KraLayer] = []
    }

    final class Delegate: NSObject, XMLParserDelegate {
        var result = Result()
        var sawImage = false
        var layersDepth = 0

        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            switch element {
            case "IMAGE" where !sawImage:
                sawImage = true
                result.width = Int(attributes["width"] ?? "") ?? 0
                result.height = Int(attributes["height"] ?? "") ?? 0
                result.name = attributes["name"] ?? ""
            case "layers":
                layersDepth += 1
            case "layer":
                result.layers.append(KraLayer(name: attributes["name"] ?? "", filename: attributes["filename"] ?? "",
                                              nodeType: attributes["nodetype"] ?? "",
                                              visible: (attributes["visible"] ?? "1") != "0",
                                              opacity: Int(attributes["opacity"] ?? "") ?? 255,
                                              compositeOp: attributes["compositeop"] ?? "normal",
                                              colorSpace: attributes["colorspacename"] ?? "",
                                              x: Int(attributes["x"] ?? "") ?? 0, y: Int(attributes["y"] ?? "") ?? 0,
                                              depth: max(0, layersDepth - 1)))
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
            if element == "layers" { layersDepth -= 1 }
        }
    }

    static func parse(_ data: Data) throws -> Result {
        let parser = XMLParser(data: data)
        let delegate = Delegate()
        parser.delegate = delegate
        guard parser.parse() else {
            throw KraError.invalidDocument(parser.parserError?.localizedDescription ?? "parse error")
        }
        guard delegate.sawImage, delegate.result.width > 0, delegate.result.height > 0 else {
            throw KraError.invalidDocument("missing IMAGE element")
        }
        return delegate.result
    }
}
