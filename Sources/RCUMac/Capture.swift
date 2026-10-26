import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import RCUCore
import ScreenCaptureKit
import UniformTypeIdentifiers

/// ScreenCaptureKit one-shot capture plus pixel conversion and JPEG encoding.
enum Capture {
    private static let cache = ShareableContentCache()

    static func rect(_ r: ScreenRect) async throws -> CapturedImage {
        let cg = try await SCScreenshotManager.captureImage(in: CGRect(x: r.x, y: r.y, width: r.width, height: r.height))
        return pixels(from: cg, origin: ScreenPoint(x: r.x, y: r.y), scale: Double(cg.width) / r.width)
    }

    static func display() async throws -> CapturedImage {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        return try await rect(ScreenRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height))
    }

    /// Captures a window even when it is covered, hidden behind others or not frontmost.
    static func window(pid: pid_t, windowId: UInt32?, maxWidth: Int? = nil) async throws -> CapturedImage {
        let win = try await cache.window(pid: pid, windowId: windowId)
        let config = SCStreamConfiguration()
        // Pixels are compared with sRGB images (plans, references), so the capture is converted to sRGB on the GPU.
        config.colorSpaceName = CGColorSpace.sRGB
        var scale = Double(NSScreenScale.main)
        if let maxWidth { scale = min(scale, Double(maxWidth) / win.frame.width) }
        config.width = max(1, Int(win.frame.width * scale))
        config.height = max(1, Int(win.frame.height * scale))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let cg = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: win), configuration: config)
        return pixels(from: cg, origin: ScreenPoint(x: win.frame.minX, y: win.frame.minY), scale: Double(cg.width) / win.frame.width)
    }

    /// Converts to straight-alpha RGBA8. Uses the image's own bytes with a vImage channel permute when possible
    /// (~2 ms for a 2× full-screen frame), falling back to a CoreGraphics redraw for exotic formats.
    static func pixels(from cg: CGImage, origin: ScreenPoint, scale: Double) -> CapturedImage {
        let w = cg.width, h = cg.height
        // The byte copy is only valid for sRGB images; others (a display profile) are converted by redrawing.
        let srgb = cg.colorSpace.map { ($0.name as String?) == (CGColorSpace.sRGB as String) } ?? true
        if srgb, let fast = fastPixels(cg) {
            return CapturedImage(width: w, height: h, pixels: fast, origin: origin, scale: scale)
        }
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        buf.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            var b = vImage_Buffer(data: raw.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
            vImageUnpremultiplyData_RGBA8888(&b, &b, vImage_Flags(kvImageNoFlags))
        }
        return CapturedImage(width: w, height: h, pixels: buf, origin: origin, scale: scale)
    }

    private static func fastPixels(_ cg: CGImage) -> [UInt8]? {
        guard cg.bitsPerPixel == 32, cg.bitsPerComponent == 8, let data = cg.dataProvider?.data,
              let src = CFDataGetBytePtr(data) else { return nil }
        let w = cg.width, h = cg.height
        let alpha = cg.alphaInfo
        let little = cg.bitmapInfo.contains(.byteOrder32Little)
        let alphaFirst = alpha == .premultipliedFirst || alpha == .first || alpha == .noneSkipFirst
        let alphaLast = alpha == .premultipliedLast || alpha == .last || alpha == .noneSkipLast
        guard alphaFirst || alphaLast else { return nil }
        // Memory order → RGBA permutation.
        let map: [UInt8]
        switch (little, alphaFirst) {
        case (true, true): map = [2, 1, 0, 3]    // BGRA in memory
        case (false, true): map = [1, 2, 3, 0]   // ARGB in memory
        case (true, false): map = [3, 2, 1, 0]   // ABGR in memory
        case (false, false): map = [0, 1, 2, 3]  // RGBA in memory
        }
        let opaque = alpha == .noneSkipFirst || alpha == .noneSkipLast
        let premultiplied = alpha == .premultipliedFirst || alpha == .premultipliedLast
        return [UInt8](unsafeUninitializedCapacity: w * h * 4) { out, count in
            var srcBuf = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src), height: vImagePixelCount(h),
                                       width: vImagePixelCount(w), rowBytes: cg.bytesPerRow)
            var dst = vImage_Buffer(data: out.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
            vImagePermuteChannels_ARGB8888(&srcBuf, &dst, map, vImage_Flags(kvImageNoFlags))
            if opaque {
                var a = vImage_Buffer(data: out.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                vImageOverwriteChannelsWithScalar_ARGB8888(255, &a, &a, 0x1, vImage_Flags(kvImageNoFlags))
            } else if premultiplied {
                vImageUnpremultiplyData_RGBA8888(&dst, &dst, vImage_Flags(kvImageNoFlags))
            }
            count = w * h * 4
        }
    }

    /// Box-filtered downscale with vImage (RGBA8).
    static func downscaled(_ image: CapturedImage, maxSide: Int) -> CapturedImage {
        let longSide = max(image.width, image.height)
        guard longSide > maxSide else { return image }
        let f = Double(maxSide) / Double(longSide)
        let w = max(1, Int(Double(image.width) * f)), h = max(1, Int(Double(image.height) * f))
        var out = [UInt8](repeating: 0, count: w * h * 4)
        image.pixels.withUnsafeBytes { src in
            out.withUnsafeMutableBytes { dst in
                var s = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src.baseAddress), height: vImagePixelCount(image.height),
                                      width: vImagePixelCount(image.width), rowBytes: image.width * 4)
                var d = vImage_Buffer(data: dst.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                vImageScale_ARGB8888(&s, &d, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        return CapturedImage(width: w, height: h, pixels: out, origin: image.origin, scale: image.scale * f)
    }

    static func cgImage(_ image: CapturedImage, opaque: Bool = false) -> CGImage? {
        let data = Data(image.pixels) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .last
        return CGImage(width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    static func jpeg(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data {
        guard let cg = cgImage(downscaled(image, maxSide: maxSide), opaque: true) else { throw DesktopError.failed("image conversion") }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw DesktopError.failed("jpeg destination")
        }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw DesktopError.failed("jpeg encode") }
        return out as Data
    }

    static func png(_ image: CapturedImage) throws -> Data {
        guard let cg = cgImage(image) else { throw DesktopError.failed("image conversion") }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            throw DesktopError.failed("png destination")
        }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { throw DesktopError.failed("png encode") }
        return out as Data
    }
}

enum NSScreenScale {
    static var main: CGFloat {
        let id = CGMainDisplayID()
        guard let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 else { return 2 }
        return CGFloat(mode.pixelWidth) / CGFloat(mode.width)
    }
}

/// Caches SCShareableContent briefly; looking it up costs ~20 ms.
final class ShareableContentCache: @unchecked Sendable {
    private let lock = NSLock()
    private var content: SCShareableContent?
    private var fetchedAt = Date.distantPast

    func window(pid: pid_t, windowId: UInt32?) async throws -> SCWindow {
        for attempt in 0..<2 {
            let content = try await current(forceRefresh: attempt == 1)
            if let id = windowId, let w = content.windows.first(where: { $0.windowID == id }) { return w }
            if windowId == nil {
                let candidates = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.width > 40 }
                if let w = candidates.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) { return w }
            }
        }
        throw DesktopError.failed("window not found for capture")
    }

    func displays() async throws -> [SCDisplay] { try await current(forceRefresh: false).displays }

    /// The app's smallest regular window that contains the point.
    func window(pid: pid_t, containing point: CGPoint) async throws -> SCWindow? {
        for attempt in 0..<2 {
            let content = try await current(forceRefresh: attempt == 1)
            let hits = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.contains(point) }
            if let w = hits.min(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) { return w }
        }
        return nil
    }

    private func current(forceRefresh: Bool) async throws -> SCShareableContent {
        if !forceRefresh, let cached = lock.withLock({ Date().timeIntervalSince(fetchedAt) < 2 ? content : nil }) { return cached }
        let fresh = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        lock.withLock {
            content = fresh
            fetchedAt = Date()
        }
        return fresh
    }
}

public enum PNGWriter {
    public static func write(_ image: CapturedImage, to path: String) throws {
        try Capture.png(image).write(to: URL(fileURLWithPath: path))
    }

    public static func data(_ image: CapturedImage) throws -> Data { try Capture.png(image) }
}
