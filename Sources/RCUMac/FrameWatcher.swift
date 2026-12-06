@preconcurrency import CoreMedia
import CoreVideo
import Foundation
import RCUCore
@preconcurrency import ScreenCaptureKit

/// Watches a screen region through an SCStream (used for display-wide regions or when a pooled window stream is
/// unavailable). ScreenCaptureKit only delivers frames when content changes, so waiters wake directly from the
/// sample callback via continuations without polling.
final class FrameWatch: NSObject, RegionWatch, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "rcu.frame-watch", qos: .userInteractive)
    private var stream: SCStream?
    private var baseline: [Float]?
    private var previous: [Float]?
    private var changedSinceBaseline = false
    private var lastChange = DispatchTime.now()
    private var firstFrame: CheckedContinuation<Bool, Never>?
    private var activeWait: ActiveWait?
    private var stopped = false
    /// Tiles per side: about one for every 32 points of the region, between 16 and 48. A small change in a large window
    /// (one digit in a field) moves the mean of a tile that size, as a coarser grid would not.
    private var grid = 16
    private static let threshold: Float = 1.5

    private struct ActiveWait {
        let signal: RegionSignal
        let quietMs: Int
        let done: CheckedContinuation<Bool, Never>
        var deadlineWork: DispatchWorkItem
        var quietWork: DispatchWorkItem?
    }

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
        watch.lock.withLock { watch.stream = stream }
        do {
            try await stream.startCapture()
        } catch {
            try? stream.removeStreamOutput(watch, type: .screen)
            watch.lock.withLock {
                watch.stream = nil
                watch.stopped = true
            }
            throw error
        }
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
        let (first, satisfied): (CheckedContinuation<Bool, Never>?, ActiveWait?) = lock.withLock {
            if baseline == nil {
                baseline = tiles
                previous = tiles
                lastChange = .now()
                let f = firstFrame
                firstFrame = nil
                return (f, nil)
            }
            if let prev = previous, Self.differs(prev, tiles) {
                lastChange = .now()
                if var w = activeWait, w.signal == .stable {
                    w.quietWork?.cancel()
                    let qw = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        let pending = self.lock.withLock { () -> ActiveWait? in
                            defer { self.activeWait = nil }
                            return self.activeWait
                        }
                        if let pending {
                            pending.deadlineWork.cancel()
                            pending.done.resume(returning: true)
                        }
                    }
                    w.quietWork = qw
                    activeWait = w
                    queue.asyncAfter(deadline: .now() + .milliseconds(max(1, w.quietMs)), execute: qw)
                }
            }
            var ready: ActiveWait?
            if let base = baseline, Self.differs(base, tiles) {
                changedSinceBaseline = true
                if let w = activeWait, w.signal == .changed {
                    activeWait = nil
                    ready = w
                }
            }
            previous = tiles
            return (nil, ready)
        }
        first?.resume(returning: true)
        if let satisfied {
            satisfied.deadlineWork.cancel()
            satisfied.quietWork?.cancel()
            satisfied.done.resume(returning: true)
        }
    }

    func wait(for signal: RegionSignal, quietMs: Int, timeoutMs: Int) async -> Bool {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let quietNs = UInt64(max(0, quietMs)) * 1_000_000
        let cancelFlag = CancelLatch()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                let immediate: Bool? = lock.withLock {
                    if stopped || Task.isCancelled || cancelFlag.isCancelled { return false }
                    switch signal {
                    case .changed:
                        if changedSinceBaseline { return true }
                    case .stable:
                        let quietFor = nowNs > lastChange.uptimeNanoseconds ? nowNs - lastChange.uptimeNanoseconds : 0
                        if quietFor >= quietNs { return true }
                    }
                    guard cancelFlag.arm() else { return false }
                    let deadlineWork = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        let pending = self.lock.withLock { () -> ActiveWait? in
                            defer { self.activeWait = nil }
                            return self.activeWait
                        }
                        if let pending {
                            pending.quietWork?.cancel()
                            pending.done.resume(returning: false)
                        }
                    }
                    var quietWork: DispatchWorkItem?
                    if signal == .stable {
                        let quietFor = nowNs > lastChange.uptimeNanoseconds ? nowNs - lastChange.uptimeNanoseconds : 0
                        let remMs = max(1, Int((quietNs > quietFor ? quietNs - quietFor : 0) / 1_000_000))
                        let qw = DispatchWorkItem { [weak self] in
                            guard let self else { return }
                            let pending = self.lock.withLock { () -> ActiveWait? in
                                defer { self.activeWait = nil }
                                return self.activeWait
                            }
                            if let pending {
                                pending.deadlineWork.cancel()
                                pending.done.resume(returning: true)
                            }
                        }
                        quietWork = qw
                        queue.asyncAfter(deadline: .now() + .milliseconds(remMs), execute: qw)
                    }
                    activeWait = ActiveWait(signal: signal, quietMs: quietMs, done: c, deadlineWork: deadlineWork, quietWork: quietWork)
                    queue.asyncAfter(deadline: .now() + .milliseconds(max(1, timeoutMs)), execute: deadlineWork)
                    return nil
                }
                if let immediate { c.resume(returning: immediate) }
            }
        } onCancel: { [weak self] in
            guard let self, cancelFlag.cancel() else { return }
            let pending = self.lock.withLock { () -> ActiveWait? in
                defer { self.activeWait = nil }
                return self.activeWait
            }
            if let pending {
                pending.deadlineWork.cancel()
                pending.quietWork?.cancel()
                pending.done.resume(returning: false)
            }
        }
    }

    func stop() async {
        let (s, already, pending) = lock.withLock { () -> (SCStream?, Bool, ActiveWait?) in
            let w = activeWait
            activeWait = nil
            let current = stream
            stream = nil
            let wasStopped = stopped
            stopped = true
            return (current, wasStopped, w)
        }
        if let pending {
            pending.deadlineWork.cancel()
            pending.quietWork?.cancel()
            pending.done.resume(returning: false)
        }
        if !already, let s {
            try? s.removeStreamOutput(self, type: .screen)
            try? await s.stopCapture()
        }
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

private final class CancelLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func arm() -> Bool {
        lock.withLock {
            if cancelled { return false }
            armed = true
            return true
        }
    }
    func cancel() -> Bool {
        lock.withLock {
            cancelled = true
            return armed
        }
    }
}
