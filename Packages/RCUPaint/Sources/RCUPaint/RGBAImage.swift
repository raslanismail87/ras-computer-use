import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// An 8-bit sRGB colour.
public struct SRGB8: Hashable, Codable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8

    public init(_ r: UInt8, _ g: UInt8, _ b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    public init?(hex: String) {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
        self.init(UInt8(value >> 16), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF))
    }

    public var hex: String { String(format: "#%02X%02X%02X", r, g, b) }

    public static let white = SRGB8(255, 255, 255)
    public static let black = SRGB8(0, 0, 0)
    public static let midGray = SRGB8(128, 128, 128)
}

public enum ImageError: Error, CustomStringConvertible {
    case unreadable(String)
    case encodingFailed
    case sizeMismatch

    public var description: String {
        switch self {
        case .unreadable(let what): "cannot read image: \(what)"
        case .encodingFailed: "PNG encoding failed"
        case .sizeMismatch: "image sizes differ"
        }
    }
}

/// Straight-alpha RGBA8 pixels, row-major, top row first.
public struct RGBAImage: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public var pixels: [UInt8]

    public init(width: Int, height: Int, pixels: [UInt8]) {
        precondition(pixels.count == width * height * 4, "pixel buffer size mismatch")
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    public init(width: Int, height: Int, fill: SRGB8 = .black, alpha: UInt8 = 0) {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = fill.r
            pixels[i + 1] = fill.g
            pixels[i + 2] = fill.b
            pixels[i + 3] = alpha
        }
        self.init(width: width, height: height, pixels: pixels)
    }

    public var pixelCount: Int { width * height }

    public func color(x: Int, y: Int) -> SRGB8 {
        let i = (y * width + x) * 4
        return SRGB8(pixels[i], pixels[i + 1], pixels[i + 2])
    }

    public func alpha(x: Int, y: Int) -> UInt8 { pixels[(y * width + x) * 4 + 3] }

    public mutating func set(x: Int, y: Int, color: SRGB8, alpha: UInt8 = 255) {
        let i = (y * width + x) * 4
        pixels[i] = color.r
        pixels[i + 1] = color.g
        pixels[i + 2] = color.b
        pixels[i + 3] = alpha
    }

    /// Mask of pixels with alpha ≥ `threshold`.
    public func alphaMask(threshold: UInt8 = 128) -> BitMask {
        var values = [Bool](repeating: false, count: pixelCount)
        for i in 0..<pixelCount { values[i] = pixels[i * 4 + 3] >= threshold }
        return BitMask(width: width, height: height, values: values)
    }

    // MARK: Loading and saving

    public static func load(url: URL) throws -> RGBAImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ImageError.unreadable(url.path)
        }
        return try RGBAImage(cgImage: image)
    }

    public static func load(data: Data) throws -> RGBAImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ImageError.unreadable("data")
        }
        return try RGBAImage(cgImage: image)
    }

    public init(cgImage image: CGImage) throws {
        let width = image.width, height = image.height
        if let pixels = Self.straightRGBA8(image) {
            self.init(width: width, height: height, pixels: pixels)
            return
        }
        var premultiplied = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = premultiplied.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4, space: sRGBSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { throw ImageError.unreadable("unsupported pixel format") }
        self.init(width: width, height: height, pixels: Self.unpremultiplied(premultiplied))
    }

    /// Copies pixels directly when the decoder already produced straight 8-bit RGBA in sRGB, avoiding the
    /// precision loss of a premultiplied round trip.
    private static func straightRGBA8(_ image: CGImage) -> [UInt8]? {
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              image.alphaInfo == .last,
              image.byteOrderInfo == .orderDefault || image.byteOrderInfo == .order32Big,
              let space = image.colorSpace, space.model == .rgb,
              (space.name as String?) == (CGColorSpace.sRGB as String) || space.name == nil,
              let data = image.dataProvider?.data else { return nil }
        let width = image.width, height = image.height, rowBytes = image.bytesPerRow
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let source = CFDataGetBytePtr(data)!
        pixels.withUnsafeMutableBufferPointer { out in
            for y in 0..<height {
                memcpy(out.baseAddress! + y * width * 4, source + y * rowBytes, width * 4)
            }
        }
        return pixels
    }

    static func unpremultiplied(_ data: [UInt8]) -> [UInt8] {
        var out = data
        for i in stride(from: 0, to: out.count, by: 4) {
            let a = Int(out[i + 3])
            if a == 0 {
                out[i] = 0; out[i + 1] = 0; out[i + 2] = 0
            } else if a < 255 {
                for c in 0..<3 { out[i + c] = UInt8(min(255, (Int(out[i + c]) * 255 + a / 2) / a)) }
            }
        }
        return out
    }

    /// A straight-alpha CGImage that shares no storage with this value.
    public func cgImage() -> CGImage {
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: sRGBSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    public func pngData() throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw ImageError.encodingFailed
        }
        CGImageDestinationAddImage(destination, cgImage(), nil)
        guard CGImageDestinationFinalize(destination) else { throw ImageError.encodingFailed }
        return data as Data
    }

    public func write(to url: URL) throws {
        try pngData().write(to: url, options: .atomic)
    }

    // MARK: Transforms

    /// Area-averaged downscale (premultiplied), keeping the aspect ratio; returns `self` when already small enough.
    public func downscaled(maxSide: Int) -> RGBAImage {
        let longest = max(width, height)
        guard longest > maxSide, maxSide > 0 else { return self }
        let scale = Double(maxSide) / Double(longest)
        let newWidth = max(1, Int((Double(width) * scale).rounded()))
        let newHeight = max(1, Int((Double(height) * scale).rounded()))
        var out = [UInt8](repeating: 0, count: newWidth * newHeight * 4)
        for ny in 0..<newHeight {
            let y0 = Double(ny) / scale, y1 = Double(ny + 1) / scale
            for nx in 0..<newWidth {
                let x0 = Double(nx) / scale, x1 = Double(nx + 1) / scale
                var sum = (r: 0.0, g: 0.0, b: 0.0, a: 0.0, w: 0.0)
                for y in Int(y0)..<min(height, Int(ceil(y1))) {
                    let wy = min(y1, Double(y + 1)) - max(y0, Double(y))
                    for x in Int(x0)..<min(width, Int(ceil(x1))) {
                        let w = wy * (min(x1, Double(x + 1)) - max(x0, Double(x)))
                        let i = (y * width + x) * 4
                        let a = Double(pixels[i + 3]) * w
                        sum.r += Double(pixels[i]) * a
                        sum.g += Double(pixels[i + 1]) * a
                        sum.b += Double(pixels[i + 2]) * a
                        sum.a += a
                        sum.w += w
                    }
                }
                let o = (ny * newWidth + nx) * 4
                if sum.a > 0 {
                    out[o] = UInt8(min(255, (sum.r / sum.a).rounded()))
                    out[o + 1] = UInt8(min(255, (sum.g / sum.a).rounded()))
                    out[o + 2] = UInt8(min(255, (sum.b / sum.a).rounded()))
                }
                out[o + 3] = UInt8(min(255, (sum.a / max(sum.w, 1e-9)).rounded()))
            }
        }
        return RGBAImage(width: newWidth, height: newHeight, pixels: out)
    }

    /// Composites over an opaque background colour: `round((c·a + bg·(255 − a)) / 255)`, alpha 255.
    public func composited(over background: SRGB8) -> RGBAImage {
        var out = [UInt8](repeating: 255, count: pixels.count)
        let bg = [Int(background.r), Int(background.g), Int(background.b)]
        pixels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for i in stride(from: 0, to: src.count, by: 4) {
                    let a = Int(src[i + 3])
                    let inverse = 255 - a
                    for c in 0..<3 {
                        let value: Int = Int(src[i + c]) * a + bg[c] * inverse + 127
                        dst[i + c] = UInt8(value / 255)
                    }
                }
            }
        }
        return RGBAImage(width: width, height: height, pixels: out)
    }

    /// Resamples to an exact size with high-quality interpolation (used to compare captures of other sizes).
    public func resized(width newWidth: Int, height newHeight: Int) -> RGBAImage {
        guard newWidth != width || newHeight != height else { return self }
        var data = [UInt8](repeating: 0, count: newWidth * newHeight * 4)
        data.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: newWidth, height: newHeight, bitsPerComponent: 8,
                                    bytesPerRow: newWidth * 4, space: sRGBSpace,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.interpolationQuality = .high
            context.draw(cgImage(), in: CGRect(x: 0, y: 0, width: newWidth, height: newHeight))
        }
        return RGBAImage(width: newWidth, height: newHeight, pixels: Self.unpremultiplied(data))
    }
}

var sRGBSpace: CGColorSpace { CGColorSpace(name: CGColorSpace.sRGB)! }
