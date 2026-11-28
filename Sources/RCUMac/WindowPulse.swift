import CoreMedia
import CoreVideo
import Foundation
import RCUCore
import ScreenCaptureKit

/// A running low-resolution view of one window. ScreenCaptureKit delivers a frame only when the window's content
/// changes, so "did the input do anything" is answered by the next frame, about one display refresh after the app
/// repaints, instead of by a screenshot before and after (each of which takes several refreshes).
final class WindowPulse: NSObject, SCStreamOutput, @unchecked Sendable {
    /// What the window showed at one moment, to compare later frames with.
    struct Mark: Sendable {
        fileprivate let tiles: [Float]
    }

    static let grid = 48
    /// Mean luma difference of one tile that counts as a change (the same measure the screenshot probe uses).
    static let threshold: Float = 1.0
    /// A pulse nobody asked for this long stops capturing.
    static let idleMs = 2_500
    /// The pulse of the window acted on last keeps capturing this long, so a host that thinks between calls finds its
    /// stream running instead of waiting for a new one before each input (`RCU_CAPTURE_WARM_MS`; 0 keeps it no longer
    /// than any other).
    static let warmMs = warmSetting(ProcessInfo.processInfo.environment["RCU_CAPTURE_WARM_MS"])
    static let maxWarmMs = 120_000

    static func warmSetting(_ setting: String?) -> Int {
        guard let s = setting?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return 20_000 }
        guard let v = Int(s) else { return 20_000 }
        return min(max(v, 0), maxWarmMs)
    }

    /// Whether a pulse last used at `lastUse` has been left alone too long at `now` (uptime nanoseconds).
    static func expired(lastUse: UInt64, now: UInt64, newest: Bool, idleMs: Int = idleMs, warmMs: Int = warmMs) -> Bool {
        let keep = UInt64(newest ? max(idleMs, warmMs) : idleMs) * 1_000_000
        return now > lastUse && now - lastUse > keep
    }

    let windowId: CGWindowID
    /// The window's frame when the stream started; tiles map onto it.
    let frame: CGRect
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "rcu.window-pulse", qos: .userInteractive)
    private var stream: SCStream?
    private var tiles: [Float] = []
    private var firstFrame: CheckedContinuation<Bool, Never>?
    private var waiters: [Int: Waiter] = [:]
    private var nextWaiter = 0
    private var lastUse = DispatchTime.now()
    private var stopped = false

    private struct Waiter {
        let mark: Mark
        let cells: [Int]
        let done: CheckedContinuation<Bool, Never>
    }

    private init(windowId: CGWindowID, frame: CGRect) {
        self.windowId = windowId
        self.frame = frame
    }

    static func start(window: SCWindow) async throws -> WindowPulse {
        // A window filter needs this process's window-server connection, which a command-line tool opens lazily.
        _ = CGMainDisplayID()
        let pulse = WindowPulse(windowId: window.windowID, frame: window.frame)
        let config = SCStreamConfiguration()
        let scale = min(1.0, 640.0 / max(window.frame.width, window.frame.height, 1))
        config.width = max(grid, Int(window.frame.width * scale))
        config.height = max(grid, Int(window.frame.height * scale))
        config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 3
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: config, delegate: nil)
        try stream.addStreamOutput(pulse, type: .screen, sampleHandlerQueue: pulse.queue)
        pulse.stream = stream
        try await stream.startCapture()
        let ready = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            let has = pulse.lock.withLock { () -> Bool in
                if !pulse.tiles.isEmpty { return true }
                pulse.firstFrame = c
                return false
            }
            if has { c.resume(returning: true) }
            pulse.queue.asyncAfter(deadline: .now() + .milliseconds(700)) {
                let pending = pulse.lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                    defer { pulse.firstFrame = nil }
                    return pulse.firstFrame
                }
                pending?.resume(returning: false)
            }
        }
        guard ready else {
            await pulse.stop()
            throw DesktopError.failed("the window's capture stream delivered no frame")
        }
        return pulse
    }

    /// The window as it shows now.
    func mark() -> Mark {
        lock.withLock {
            lastUse = .now()
            return Mark(tiles: tiles)
        }
    }

    /// Whether the window, inside `region` (screen points; nil: everything below its title bar), came to differ from
    /// `mark` within the time. Returns as soon as the frame that shows the difference arrives.
    func changed(since mark: Mark, in region: ScreenRect?, withinMs timeout: Int) async -> Bool {
        let cells = Self.cells(of: region, in: frame)
        guard !cells.isEmpty else { return false }
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            let id: Int? = lock.withLock {
                lastUse = .now()
                if stopped || Self.differs(mark.tiles, tiles, cells) { return nil }
                nextWaiter += 1
                waiters[nextWaiter] = Waiter(mark: mark, cells: cells, done: c)
                return nextWaiter
            }
            guard let id else {
                c.resume(returning: lock.withLock { !stopped && Self.differs(mark.tiles, tiles, cells) })
                return
            }
            queue.asyncAfter(deadline: .now() + .milliseconds(max(1, timeout))) {
                self.lock.withLock { self.waiters.removeValue(forKey: id) }?.done.resume(returning: false)
            }
        }
    }

    func touch() { lock.withLock { lastUse = .now() } }

    var lastUsed: UInt64 { lock.withLock { lastUse.uptimeNanoseconds } }

    var busy: Bool { lock.withLock { !waiters.isEmpty } }

    var isStopped: Bool { lock.withLock { stopped } }

    func stop() async {
        let (s, pending) = lock.withLock { () -> (SCStream?, [Waiter]) in
            defer { stopped = true; waiters = [:]; stream = nil }
            return (stopped ? nil : stream, Array(waiters.values))
        }
        for w in pending { w.done.resume(returning: false) }
        try? await s?.stopCapture()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: statusRaw) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = Self.tileMeans(pixelBuffer)
        let (first, satisfied) = lock.withLock { () -> (CheckedContinuation<Bool, Never>?, [Waiter]) in
            tiles = now
            let first = firstFrame
            firstFrame = nil
            let hit = waiters.filter { Self.differs($0.value.mark.tiles, now, $0.value.cells) }
            for key in hit.keys { waiters.removeValue(forKey: key) }
            return (first, Array(hit.values))
        }
        first?.resume(returning: true)
        for w in satisfied { w.done.resume(returning: true) }
    }

    /// The tiles a screen region covers. Activating a window repaints its title bar, so without a region the first
    /// 30 points count for nothing.
    static func cells(of region: ScreenRect?, in frame: CGRect) -> [Int] {
        guard frame.width > 0, frame.height > 0 else { return [] }
        let area = region.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
            ?? CGRect(x: frame.minX, y: frame.minY + 30, width: frame.width, height: frame.height - 30)
        let hit = area.intersection(frame)
        guard !hit.isNull, hit.width > 0, hit.height > 0 else { return [] }
        let x0 = min(grid - 1, Int((hit.minX - frame.minX) / frame.width * Double(grid)))
        let x1 = min(grid - 1, Int(((hit.maxX - frame.minX) / frame.width * Double(grid)).rounded(.up)) - 1)
        let y0 = min(grid - 1, Int((hit.minY - frame.minY) / frame.height * Double(grid)))
        let y1 = min(grid - 1, Int(((hit.maxY - frame.minY) / frame.height * Double(grid)).rounded(.up)) - 1)
        guard x1 >= x0, y1 >= y0 else { return [] }
        return (y0...y1).flatMap { y in (x0...x1).map { y * grid + $0 } }
    }

    static func differs(_ a: [Float], _ b: [Float], _ cells: [Int]) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }
        for i in cells where i < a.count && abs(a[i] - b[i]) > threshold { return true }
        return false
    }

    private static func tileMeans(_ buffer: CVPixelBuffer) -> [Float] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard w > 0, h > 0, let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return [] }
        var sums = [Float](repeating: 0, count: grid * grid)
        var counts = [Float](repeating: 0, count: grid * grid)
        for y in 0..<h {
            let ty = min(grid - 1, y * grid / h)
            let row = base + y * stride
            for x in 0..<w {
                let px = row + x * 4
                let i = ty * grid + min(grid - 1, x * grid / w)
                sums[i] += 0.114 * Float(px[0]) + 0.587 * Float(px[1]) + 0.299 * Float(px[2])
                counts[i] += 1
            }
        }
        return zip(sums, counts).map { $1 > 0 ? $0 / $1 : 0 }
    }
}

/// The pulses in use, one per window. A pulse is started on first use and stops once nobody has asked it anything
/// for a while, so a burst of actions shares one stream. The window acted on last keeps its stream for
/// `WindowPulse.warmMs`; a process that has not acted for longer captures nothing.
actor WindowPulses {
    static let shared = WindowPulses()
    private var pulses: [CGWindowID: WindowPulse] = [:]
    /// Each pulse's window as the window server placed it when the pulse started. ScreenCaptureKit's frame of the same
    /// window can differ by a point or two, so a move is told by the window server's bounds alone.
    private var placed: [CGWindowID: CGRect] = [:]
    private var starting: [CGWindowID: Task<WindowPulse?, Never>] = [:]
    private var sweeper: Task<Void, Never>?
    private let shareable = ShareableContentCache()

    /// The pulse of the window, started if needed (bounded); nil when the window cannot be watched.
    func pulse(pid: pid_t, window: CGWindowID) async -> WindowPulse? {
        if let p = pulses[window] {
            // A moved or resized window no longer matches the tiles: its pulse starts over.
            if !p.isStopped, let now = Background.window(window)?.bounds, let then = placed[window], Self.same(now, then) {
                // Handed out, it is in use again: the sweeper must not take it for idle before the caller marks it.
                p.touch()
                return p
            }
            pulses[window] = nil
            placed[window] = nil
            await p.stop()
        }
        if let running = starting[window] { return await running.value }
        let bounds = Background.window(window)?.bounds
        let shareable = self.shareable
        let task = Task<WindowPulse?, Never> {
            try? await bounded(ms: 1200, "the window's capture stream", orRelease: { await $0.stop() }) {
                try await WindowPulse.start(window: try await shareable.window(pid: pid, windowId: window))
            }
        }
        starting[window] = task
        let made = await task.value
        starting[window] = nil
        if let made {
            pulses[window] = made
            placed[window] = bounds
            sweep()
        }
        return made
    }

    private func sweep() {
        guard sweeper == nil else { return }
        sweeper = Task {
            while await self.dropIdle() {
                try? await Task.sleep(nanoseconds: UInt64(WindowPulse.idleMs) * 500_000)
            }
            await self.sweepEnded()
        }
    }

    private func sweepEnded() { sweeper = nil; if !pulses.isEmpty { sweep() } }

    /// Stops idle pulses and those of windows that closed; false when none is left.
    private func dropIdle() async -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        let newest = pulses.max { $0.value.lastUsed < $1.value.lastUsed }?.key
        for (id, p) in pulses where p.isStopped || Background.window(id) == nil
            || !p.busy && WindowPulse.expired(lastUse: p.lastUsed, now: now, newest: id == newest) {
            // `pulse(pid:window:)` may have put a new pulse in its place while an earlier stop was awaited.
            if pulses[id] === p {
                pulses[id] = nil
                placed[id] = nil
            }
            await p.stop()
        }
        return !pulses.isEmpty
    }

    static func same(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 1 && abs(a.minY - b.minY) < 1 && abs(a.width - b.width) < 1 && abs(a.height - b.height) < 1
    }
}
