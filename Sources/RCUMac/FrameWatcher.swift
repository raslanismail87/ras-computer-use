import CoreMedia
import CoreVideo
import Foundation
import RCUCore
import ScreenCaptureKit

/// Watches a screen region through an SCStream. ScreenCaptureKit only delivers frames when content changes,
/// so a change is seen within about one display refresh, and "stable" means no new frame for the quiet period.
final class FrameWatch: NSObject, RegionWatch, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "rcu.frame-watch", qos: .userInteractive)
    private var stream: SCStream?
    private var baseline: [Float]?
    private var previous: [Float]?
    private var changedSinceBaseline = false
    private var lastChange = DispatchTime.now()
    private var firstFrame: CheckedContinuation<Bool, Never>?
    private var stopped = false
    /// Tiles per side: about one for every 32 points of the region, between 16 and 48. A small change in a large window
    /// (one digit in a field) moves the mean of a tile that size, as a coarser grid would not.
    private var grid = 16
    private static let threshold: Float = 1.5

    static func grid(for rect: ScreenRect) -> Int { max(16, min(48, Int((max(rect.width, rect.height) / 32).rounded(.up)))) }

    static func start(_ rect: ScreenRect, displays: [SCDisplay]) async throws -> FrameWatch {
        let center = CGPoint(x: rect.center.x, y: rect.center.y)
        guard let display = displays.first(where: { $0.frame.contains(center) }) ?? displays.first else {
            throw DesktopError.failed("no display for region")
        }
        let local = CGRect(x: rect.x - display.frame.minX, y: rect.y - display.frame.minY, width: rect.width, height: rect.height)
        return try await start(rect, filter: SCContentFilter(display: display, excludingWindows: []), sourceRect: local)
    }

    /// Watches the region inside one window's own content (visible even while other windows cover it).
    static func start(_ rect: ScreenRect, window: SCWindow) async throws -> FrameWatch {
        // A window filter needs this process's window-server connection, which a command-line tool opens lazily.
        _ = CGMainDisplayID()
        let local = CGRect(x: rect.x - window.frame.minX, y: rect.y - window.frame.minY, width: rect.width, height: rect.height)
            .intersection(CGRect(origin: .zero, size: window.frame.size))
        guard !local.isNull, local.width >= 1, local.height >= 1 else { throw DesktopError.failed("region lies outside the window") }
        return try await start(rect, filter: SCContentFilter(desktopIndependentWindow: window), sourceRect: local)
    }

    private static func start(_ rect: ScreenRect, filter: SCContentFilter, sourceRect local: CGRect) async throws -> FrameWatch {
        let watch = FrameWatch()
        watch.grid = grid(for: rect)
        let config = SCStreamConfiguration()
        config.sourceRect = local
        let maxSide = 512.0
        let f = min(1.0, maxSide / max(rect.width, rect.height))
        config.width = max(16, Int(rect.width * f))
        config.height = max(16, Int(rect.height * f))
        config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 4
        config.showsCursor = false
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addStreamOutput(watch, type: .screen, sampleHandlerQueue: watch.queue)
        watch.stream = stream
        try await stream.startCapture()
        // A stream can stay silent (a hidden or replaced window): without a first frame there is no baseline to watch.
        let gotFrame = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            let ready = watch.lock.withLock { () -> Bool in
                if watch.baseline != nil { return true }
                watch.firstFrame = c
                return false
            }
            if ready { c.resume(returning: true) }
            watch.queue.asyncAfter(deadline: .now() + .milliseconds(Self.firstFrameTimeoutMs)) {
                let pending = watch.lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                    defer { watch.firstFrame = nil }
                    return watch.firstFrame
                }
                pending?.resume(returning: false)
            }
        }
        guard gotFrame else {
            await watch.stop()
            throw DesktopError.failed("the capture stream delivered no frame")
        }
        return watch
    }

    private static let firstFrameTimeoutMs = 1_000

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: statusRaw) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let tiles = Self.tileMeans(pixelBuffer, grid: grid)
        lock.lock()
        defer { lock.unlock() }
        if baseline == nil {
            baseline = tiles
            previous = tiles
            lastChange = .now()
            firstFrame?.resume(returning: true)
            firstFrame = nil
            return
        }
        if let prev = previous, Self.differs(prev, tiles) { lastChange = .now() }
        if let base = baseline, Self.differs(base, tiles) { changedSinceBaseline = true }
        previous = tiles
    }

    func wait(for signal: RegionSignal, quietMs: Int, timeoutMs: Int) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutMs) * 1_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            let (changed, quietFor) = lock.withLock {
                (changedSinceBaseline, (DispatchTime.now().uptimeNanoseconds - lastChange.uptimeNanoseconds) / 1_000_000)
            }
            switch signal {
            case .changed: if changed { return true }
            case .stable: if quietFor >= UInt64(quietMs) { return true }
            }
            // A cancelled task ends the wait: its sleep would return at once and the loop would spin to the deadline.
            do { try await Task.sleep(nanoseconds: 2_000_000) } catch { return false }
        }
        return false
    }

    /// Re-arms the watch so that the next `changed` wait is relative to the current pixels.
    func rebaseline() {
        lock.lock()
        baseline = previous
        changedSinceBaseline = false
        lock.unlock()
    }

    func stop() async {
        let (s, already) = lock.withLock { () -> (SCStream?, Bool) in
            defer { stopped = true }
            return (stream, stopped)
        }
        if !already { try? await s?.stopCapture() }
    }

    private static func differs(_ a: [Float], _ b: [Float]) -> Bool {
        for i in 0..<min(a.count, b.count) where abs(a[i] - b[i]) > threshold { return true }
        return false
    }

    private static func tileMeans(_ buffer: CVPixelBuffer, grid: Int) -> [Float] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return [] }
        var sums = [Float](repeating: 0, count: grid * grid)
        var counts = [Float](repeating: 0, count: grid * grid)
        for y in Swift.stride(from: 0, to: h, by: 2) {
            let ty = min(grid - 1, y * grid / h)
            let row = base + y * stride
            for x in Swift.stride(from: 0, to: w, by: 2) {
                let px = row + x * 4
                let luma = 0.114 * Float(px[0]) + 0.587 * Float(px[1]) + 0.299 * Float(px[2])
                let i = ty * grid + min(grid - 1, x * grid / w)
                sums[i] += luma
                counts[i] += 1
            }
        }
        return zip(sums, counts).map { $1 > 0 ? $0 / $1 : 0 }
    }
}
