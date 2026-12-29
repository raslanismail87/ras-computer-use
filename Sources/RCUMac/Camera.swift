import CoreGraphics
import CoreMedia
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import Foundation
import RCUCore
@preconcurrency import ScreenCaptureKit

struct Picture: Sendable {
    let image: CGImage
    let view: LiveView

    init(image: CGImage, bounds: ScreenRect) {
        self.image = image
        view = LiveView(bounds: bounds, width: image.width, height: image.height)
    }

    func display(detail: ScreenRect?) throws -> Picture {
        let bounds = view.bounds
        if let detail {
            guard detail == bounds else { throw DesktopError.destinationChanged("close-up does not match the capture") }
            return self
        }
        let ratio = min(1.0, 1600 / max(bounds.width, bounds.height))
        let w = max(1, Int((bounds.width * ratio).rounded())), h = max(1, Int((bounds.height * ratio).rounded()))
        if w == image.width && h == image.height { return self }
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw DesktopError.failed("image allocation")
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let result = context.makeImage() else { throw DesktopError.failed("image rendering") }
        return Picture(image: result, bounds: bounds)
    }

    func jpeg() throws -> Data {
        let data = NSMutableData()
        guard let sink = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw DesktopError.failed("image encoder")
        }
        CGImageDestinationAddImage(sink, image, [kCGImageDestinationLossyCompressionQuality: 0.87] as CFDictionary)
        guard CGImageDestinationFinalize(sink) else { throw DesktopError.failed("JPEG encoding failed") }
        return data as Data
    }

    private static let grid = 128

    private func thumbnail() -> [UInt8]? {
        let n = Self.grid
        var pixels = [UInt8](repeating: 0, count: n * n * 4)
        let success = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        return success ? pixels : nil
    }

    func change(from prior: Picture, in display: LiveView) -> String? {
        guard view == prior.view, display.bounds == view.bounds,
              let a = prior.thumbnail(), let b = thumbnail() else { return nil }
        let n = Self.grid
        var left = n, right = 0, top = n, bottom = 0, total = 0
        for i in 0..<(n*n) {
            let k = 4*i
            if abs(Int(a[k])-Int(b[k])) + abs(Int(a[k+1])-Int(b[k+1])) + abs(Int(a[k+2])-Int(b[k+2])) < 42 { continue }
            let x = i % n, y = i / n
            left = min(left, x)
            right = max(right, x)
            top = min(top, y)
            bottom = max(bottom, y)
            total += 1
        }
        guard total >= 3 else { return nil }
        if (right-left)*(bottom-top) > n*n/2 { return "Changes across window" }
        return "Changed pixels near [\(left*display.width/n),\(top*display.height/n)]–[\(min(display.width-1, (right+1)*display.width/n)),\(min(display.height-1, (bottom+1)*display.height/n))]"
    }

    func patch(_ at: ScreenPoint) -> [UInt8]? {
        guard let p = view.pixel(at) else { return nil }
        let d = max(10, (14 * Double(view.width) / view.bounds.width).rounded())
        let area = CGRect(x: floor(p.x) - d, y: floor(p.y) - d, width: 2*d+1, height: 2*d+1)
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let cropped = image.cropping(to: area) else { return nil }
        var rgb = [UInt8](repeating: 0, count: 24 * 24 * 4)
        let success = rgb.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: 24, height: 24, bitsPerComponent: 8, bytesPerRow: 96,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: 24, height: 24))
            return true
        }
        return success ? rgb : nil
    }

    func matches(_ other: Picture, at p: ScreenPoint) -> Bool {
        guard view == other.view, let a = patch(p), let b = other.patch(p) else { return false }
        var changed = 0, center = 0
        for i in 0..<(24*24) {
            let k = 4*i
            if (0..<3).contains(where: { abs(Int(a[k+$0]) - Int(b[k+$0])) > 26 }) {
                changed += 1
                if (8..<16).contains(i%24), (8..<16).contains(i/24) { center += 1 }
            }
        }
        return changed <= 57 && center <= 19
    }
}

struct CaptureLayout: Sendable {
    let width: Int
    let height: Int
    let view: LiveView
    private let x: Int
    private let y: Int

    static func panelRegion(_ window: CGRect, enclosing: [CGRect], display: CGRect) -> CGRect? {
        guard display.contains(window), !window.isEmpty,
              enclosing.contains(where: { $0.contains(window) && $0.width * $0.height > window.width * window.height * 2 })
        else { return nil }
        return window.offsetBy(dx: -display.minX, dy: -display.minY)
    }

    init(window: ScreenRect, detail: ScreenRect?, nativeScale: Double) throws {
        guard window.x.isFinite, window.y.isFinite, window.width.isFinite, window.height.isFinite,
              window.width > 0, window.height > 0 else {
            throw DesktopError.destinationChanged("window has no capture area")
        }
        guard let detail else {
            let ratio = min(2, 2560 / max(window.width, window.height))
            width = max(1, Int((window.width * ratio).rounded()))
            height = max(1, Int((window.height * ratio).rounded()))
            view = LiveView(bounds: window, width: width, height: height)
            x = 0
            y = 0
            return
        }

        // ScreenCaptureKit ignores sourceRect for an independent window. Crop its native pixels before copying.
        guard (1...4).contains(nativeScale),
              window.width * nativeScale <= 8192, window.height * nativeScale <= 8192,
              window.area * nativeScale * nativeScale <= 24 * 1024 * 1024 else {
            throw DesktopError.unsupported("native close-up unavailable at this window size")
        }
        guard detail.width <= 480, detail.height <= 360, window.intersection(detail) == detail else {
            throw DesktopError.refused("close-up outside the window")
        }
        func pixels(_ length: Double) throws -> Int {
            guard let count = Int(exactly: length * nativeScale) else {
                throw DesktopError.unsupported("close-up not aligned to window pixels")
            }
            return count
        }
        width = try pixels(window.width)
        height = try pixels(window.height)
        x = try pixels(detail.x - window.x)
        y = try pixels(detail.y - window.y)
        view = try LiveView(bounds: detail, width: pixels(detail.width), height: pixels(detail.height))
    }

    func picture(_ buffer: CVPixelBuffer) -> Picture? {
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA, stride >= width * 4,
              x >= 0, y >= 0, x <= width - view.width, y <= height - view.height,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let address = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let row: Int
        let bytes: Data
        if view.width == width && view.height == height {
            row = stride
            bytes = Data(bytes: address, count: stride * height)
        } else {
            row = view.width * 4
            let start = address.advanced(by: y * stride + x * 4)
            var region = Data(count: row * view.height)
            region.withUnsafeMutableBytes { destination in
                guard let base = destination.baseAddress else { return }
                for i in 0..<view.height {
                    base.advanced(by: i * row).copyMemory(from: start.advanced(by: i * stride), byteCount: row)
                }
            }
            bytes = region
        }
        let format = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
        guard let provider = CGDataProvider(data: bytes as CFData),
              let image = CGImage(width: view.width, height: view.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: format, provider: provider,
                                  decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return Picture(image: image, bounds: view.bounds)
    }
}

final class Camera: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let window: Surface
    let detail: ScreenRect?
    private let layout: CaptureLayout
    let frames = Pulse()
    private let lock = NSLock()
    private var last: CVPixelBuffer?
    private var timestamp: Double = 0
    private var stopped = false
    private let filter: SCContentFilter
    private let config: SCStreamConfiguration
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "rcu.capture", qos: .userInitiated)
    private let lifetime: OperationSignal
    private var token: UUID?

    private init(_ window: Surface, _ sc: SCWindow, _ lifetime: OperationSignal, detail: ScreenRect?,
                 available: SCShareableContent) throws {
        self.window = window
        self.detail = detail
        self.lifetime = lifetime
        config = SCStreamConfiguration()
        let siblings = available.windows.filter {
            $0.windowID != sc.windowID && $0.owningApplication?.processID == window.owner && $0.windowLayer == 0
        }.map(\.frame)
        // Independent capture of an attached panel can scale its parent into the panel's frame.
        if !window.dialog, !window.floating,
           let display = available.displays.first(where: { $0.frame.contains(window.bounds) }),
           let region = CaptureLayout.panelRegion(window.bounds, enclosing: siblings, display: display.frame) {
            filter = SCContentFilter(display: display, including: [sc])
            filter.includeMenuBar = false
            config.includeChildWindows = false
            config.ignoreShadowsDisplay = true
            config.sourceRect = region
        } else {
            filter = SCContentFilter(desktopIndependentWindow: sc)
        }
        layout = try CaptureLayout(window: window.rect, detail: detail, nativeScale: Double(filter.pointPixelScale))
        config.width = layout.width
        config.height = layout.height
        if detail != nil { config.captureResolution = .best }
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.scalesToFit = true
        config.colorSpaceName = CGColorSpace.sRGB
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = detail == nil ? 4 : 3
        super.init()
    }

    static func start(_ window: Surface, lifetime: OperationSignal, detail: ScreenRect? = nil) async throws -> Camera {
        try await Deadline.raceThrowing(nanoseconds: 2_500_000_000, timeoutError: DesktopError.timeout("capture startup")) {
            let available = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            try OperationContext.checkLive()
            guard let sc = available.windows.first(where: { $0.windowID == window.id && $0.owningApplication?.processID == window.owner }),
                  sc.frame == window.bounds else { throw DesktopError.destinationChanged("window still moving") }
            let camera = try Camera(window, sc, lifetime, detail: detail, available: available)
            let stream = SCStream(filter: camera.filter, configuration: camera.config, delegate: camera)
            camera.stream = stream
            try stream.addStreamOutput(camera, type: .screen, sampleHandlerQueue: camera.queue)
            do {
                try await stream.startCapture()
                try OperationContext.checkLive()
                let token = lifetime.addRevocationWaiter { [weak camera] in
                    camera?.queue.async { [weak camera] in camera?.close() }
                }
                camera.lock.withLock { camera.token = token }
                try lifetime.check()
                return camera
            } catch {
                camera.close()
                throw error
            }
        }
    }

    func close() {
        let (running, waiter) = lock.withLock {
            stopped = true
            last = nil
            defer { stream = nil; token = nil }
            return (stream, token)
        }
        lifetime.removeRevocationWaiter(waiter)
        running?.stopCapture { _ in }
        frames.send()
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        lock.withLock { stopped = true; last = nil }
        frames.send()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = info.first?[.status] as? Int, SCFrameStatus(rawValue: status) == .complete,
              let buffer = sample.imageBuffer else { return }
        let pts = sample.presentationTimeStamp.seconds
        lock.withLock {
            if !stopped { last = buffer; timestamp = pts.isFinite ? pts : Clock.now }
        }
        frames.send()
    }

    var active: Bool { lock.withLock { !stopped } }
    var time: Double { lock.withLock { timestamp } }

    func snapshot(after time: Double = 0) -> (picture: Picture, time: Double)? {
        let (buffer, stamp) = lock.withLock { (last, timestamp) }
        guard stamp > time, let buffer, let picture = layout.picture(buffer) else { return nil }
        return (picture, stamp)
    }

    func latest() -> Picture? { snapshot()?.picture }

    func sample(since: Double? = nil, fresh: Bool = false) async throws -> Picture {
        try OperationContext.checkLive()
        let mark = frames.mark
        if !fresh, active {
            if time <= (since ?? 0) { await frames.wait(after: mark, ms: since == nil ? 160 : 62) }
            try OperationContext.checkLive()
            if let sample = snapshot(after: since ?? 0) { return sample.picture }
        }
        let picture = try await Deadline.raceThrowing(nanoseconds: 1_500_000_000, timeoutError: DesktopError.timeout("window capture")) {
            let sample = try await SCScreenshotManager.captureSampleBuffer(contentFilter: self.filter, configuration: self.config)
            guard let buffer = sample.imageBuffer, let picture = self.layout.picture(buffer) else {
                throw DesktopError.destinationChanged("unexpected window capture geometry")
            }
            return picture
        }
        try OperationContext.checkLive()
        return picture
    }
}
