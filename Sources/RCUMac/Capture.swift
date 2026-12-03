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

/// `bounded`, for work that starts something that runs on (a capture stream): a value the work produces after the
/// bound has passed is handed to `release`, since nobody else will ever stop it.
func bounded<T: Sendable>(ms: Int, _ what: String, orRelease release: @escaping @Sendable (T) async -> Void,
                          _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    let once = FirstOnly()
    return try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
        Task {
            do {
                let value = try await work()
                if once.take() { c.resume(returning: value) } else { await release(value) }
            } catch {
                if once.take() { c.resume(throwing: error) }
            }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(max(1, ms)) * 1_000_000)
            if once.take() { c.resume(throwing: DesktopError.timeout("\(what) did not answer within \(ms) ms")) }
        }
    }
}

/// Caches SCShareableContent briefly; looking it up costs ~20 ms.
final class ShareableContentCache: @unchecked Sendable {
    private let lock = NSLock()
    private var content: SCShareableContent?
    private var fetchedAt = Date.distantPast

    func window(pid: pid_t, windowId: UInt32?) async throws -> SCWindow {
        let wanted = windowId == nil ? Self.inputWindows(pid: pid) : []
        for attempt in 0..<2 {
            let content = try await current(forceRefresh: attempt == 1)
            if let id = windowId, let w = content.windows.first(where: { $0.windowID == id }) {
                if attempt == 0, Self.outdated(w) { continue }
                return w
            }
            if windowId == nil {
                let own = content.windows.filter { $0.owningApplication?.processID == pid }
                let regular = own.filter { $0.windowLayer == 0 && $0.frame.width > 40 }
                let id = Self.choice(wanted: wanted, listed: own.map(\.windowID),
                                     regular: regular.map { ($0.windowID, Double($0.frame.width * $0.frame.height)) }, fresh: attempt == 1)
                if let id, let w = own.first(where: { $0.windowID == id }) {
                    if attempt == 0, Self.outdated(w) { continue }
                    return w
                }
            }
        }
        throw DesktopError.failed("window not found for capture")
    }

    /// An SCWindow's frame is the one it had when the content was fetched: a window moved or resized since then is
    /// looked up again, or captures and watches would map screen points onto the old place.
    static func outdated(_ w: SCWindow) -> Bool { moved(w.frame, now: Background.window(w.windowID)?.bounds) }

    /// Whether a listed frame differs from the window server's current one by a point or more on any edge. A window
    /// the window server does not report says nothing either way.
    static func moved(_ listed: CGRect, now: CGRect?) -> Bool {
        guard let now else { return false }
        return abs(listed.minX - now.minX) >= 1 || abs(listed.minY - now.minY) >= 1
            || abs(listed.maxX - now.maxX) >= 1 || abs(listed.maxY - now.maxY) >= 1
    }

    /// The windows a capture without an id may mean, best first: the one the app's keyboard input reaches, then its
    /// main window.
    static func inputWindows(pid: pid_t) -> [UInt32] {
        let app = AX.app(pid)
        let focused = Background.focusedWindowId(pid: pid)
        let subrole = focused.flatMap { id in AX.elements(app, kAXWindowsAttribute).first { AX.windowId($0) == id } }
            .flatMap { AX.string($0, kAXSubroleAttribute) }
        return wanted(focused: focused, subrole: subrole, main: AX.element(app, kAXMainWindowAttribute).flatMap { AX.windowId($0) })
    }

    /// A floating panel (Colors, Fonts, an inspector, a tool palette) keeps the keyboard after a value was typed into
    /// it, but it is not what the app shows: a capture then means the main window. A dialog in front is.
    static func wanted(focused: UInt32?, subrole: String?, main: UInt32?) -> [UInt32] {
        let panel = subrole == "AXFloatingWindow" || subrole == "AXSystemFloatingWindow"
        return [panel ? nil : focused, main].compactMap { $0 }
    }

    /// Which window a capture without an id shows: the first wanted one the window server lists (a dialog in front of a
    /// larger main window, not that main window), else the largest regular window. A wanted window missing from a
    /// cached list is looked for again in a fresh one (nil) before the size decides.
    static func choice(wanted: [UInt32], listed: [UInt32], regular: [(id: UInt32, area: Double)], fresh: Bool) -> UInt32? {
        if let id = wanted.first(where: listed.contains) { return id }
        guard wanted.isEmpty || fresh else { return nil }
        return regular.max { $0.area < $1.area }?.id
    }

    func displays() async throws -> [SCDisplay] { try await current(forceRefresh: false).displays }

    /// The window `id` names, else the app's window on screen that contains the point. A named window that is not on
    /// screen (hidden, minimized, on another Space) is no window to watch: watching what covers its place would see
    /// another app's pixels.
    func window(pid: pid_t, id: CGWindowID?, containing point: CGPoint) async throws -> SCWindow? {
        if let id, let w = try? await window(id: id) {
            guard w.isOnScreen else { throw DesktopError.failed("the window is not on screen") }
            return w
        }
        return try? await window(pid: pid, containing: point)
    }

    /// The window with this id, on screen or not.
    func window(id: CGWindowID) async throws -> SCWindow? {
        for attempt in 0..<2 {
            let content = try await current(forceRefresh: attempt == 1)
            if let w = content.windows.first(where: { $0.windowID == id }) {
                if attempt == 0, Self.outdated(w) { continue }
                return w
            }
        }
        return nil
    }

    /// The app's smallest regular window on screen that contains the point. Apps keep windows they no longer show (a
    /// dialog that closed, a panel), and a stream on one of those delivers nothing.
    func window(pid: pid_t, containing point: CGPoint) async throws -> SCWindow? {
        for attempt in 0..<2 {
            let content = try await current(forceRefresh: attempt == 1)
            let hits = content.windows.filter {
                $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.isOnScreen && $0.frame.contains(point)
            }
            if let w = hits.min(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
                if attempt == 0, Self.outdated(w) { continue }
                return w
            }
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
