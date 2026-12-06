import Accelerate
@preconcurrency import CoreMedia
import CoreVideo
import Foundation
import RCUCore
@preconcurrency import ScreenCaptureKit

/// A running low-resolution monitoring view of one window (strictly isolated from full-res OCR/Vision/color).
/// ScreenCaptureKit delivers a frame only when the window's content changes, so effect probes and `RegionWatch`
/// subscriptions wake on the next display refresh without polling or creating duplicate streams.
final class WindowPulse: NSObject, SCStreamOutput, @unchecked Sendable {
    /// What the window showed at one moment, tagged with its resize/DPI `epoch`.
    struct Mark: Sendable {
        fileprivate let tiles: [Float]
        let epoch: UInt64
    }

    static let grid = 48
    /// Mean luma difference of one tile that counts as a change (the same measure the screenshot probe uses).
    static let threshold: Float = 1.0
    /// A pulse nobody asked for this long stops capturing.
    static let idleMs = 2_500
    /// Warm streams keep capturing this long, so a host that thinks between calls finds them running instead of
    /// paying a ~150 ms SCStream restart (`RCU_CAPTURE_WARM_MS`; 0 keeps them no longer than `idleMs`).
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

    /// Current timestamp on `CMClockGetHostTimeClock()` in nanoseconds (identical clock domain to SCK `CMSampleBuffer` PTS).
    static func hostTimeNs() -> UInt64 {
        let t = CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), timescale: 1_000_000_000, method: .default)
        return t.isValid && t.value > 0 ? UInt64(t.value) : DispatchTime.now().uptimeNanoseconds
    }

    let windowId: CGWindowID
    let pid: pid_t
    private let lock = NSLock()
    let queue = DispatchQueue(label: "rcu.window-pulse", qos: .userInteractive)
    private var _frame: CGRect
    private var _displayScale: CGFloat
    private var _epoch: UInt64 = 1
    private var _reconfiguring = false
    private var _expectedSize: (width: Int, height: Int)
    private var stream: SCStream?
    private var tiles: [Float] = []
    private var tileChangedHostTimeNs: [UInt64] = Array(repeating: 0, count: grid * grid)
    private var _startedHostTimeNs: UInt64 = 0
    private var _lastFrameHostTimeNs: UInt64 = 0
    private var _frameSequence: UInt64 = 0
    /// Latest monitoring `CVPixelBuffer` (1 retained slot out of `queueDepth = 4`), used ONLY for active fine-ROI region watches.
    private var latestBuffer: CVPixelBuffer?
    /// 4-frame pre-activation motion ring for distinguishing already-animating canvases from one-shot activation repaints.
    private var motionRing: [(hostTimeNs: UInt64, changedCells: Set<Int>)] = []
    private var firstFrame: CheckedContinuation<Bool, Never>?
    private var waiters: [Int: Waiter] = [:]
    private var regionSubscriptions: [Int: RegionSub] = [:]
    private var nextWaiter = 0
    private var lastUse = DispatchTime.now()
    private var stopped = false

    private struct Waiter {
        let mark: Mark
        let cells: [Int]
        let done: CheckedContinuation<Bool, Never>
        let timer: DispatchWorkItem
    }

    final class RegionSub: @unchecked Sendable {
        let id: Int
        let normalizedROI: CGRect
        let useFineROI: Bool
        var baselineTiles: [Float]
        var baselineFine: [Float]?
        var previousTiles: [Float]
        var previousFine: [Float]?
        var epoch: UInt64
        var changedSinceBaseline = false
        var lastChangeNs: UInt64
        var activeWait: ActiveRegionWait?

        init(id: Int, normalizedROI: CGRect, useFineROI: Bool, tiles: [Float], fine: [Float]?, epoch: UInt64, nowNs: UInt64) {
            self.id = id
            self.normalizedROI = normalizedROI
            self.useFineROI = useFineROI
            self.baselineTiles = tiles
            self.baselineFine = fine
            self.previousTiles = tiles
            self.previousFine = fine
            self.epoch = epoch
            self.lastChangeNs = nowNs
        }
    }

    struct ActiveRegionWait {
        let signal: RegionSignal
        let quietMs: Int
        let done: CheckedContinuation<Bool, Never>
        var deadlineWork: DispatchWorkItem
        var quietWork: DispatchWorkItem?
    }

    private init(pid: pid_t, windowId: CGWindowID, frame: CGRect, displayScale: CGFloat, expectedSize: (Int, Int)) {
        self.pid = pid
        self.windowId = windowId
        self._frame = frame
        self._displayScale = displayScale
        self._expectedSize = expectedSize
    }

    var frame: CGRect { lock.withLock { _frame } }
    var displayScale: CGFloat { lock.withLock { _displayScale } }
    var epoch: UInt64 { lock.withLock { _epoch } }
    var frameSequence: UInt64 { lock.withLock { _frameSequence } }
    var lastFrameHostTimeNs: UInt64 { lock.withLock { _lastFrameHostTimeNs } }
    var lastUsed: UInt64 { lock.withLock { lastUse.uptimeNanoseconds } }
    var busy: Bool { lock.withLock { !waiters.isEmpty || !regionSubscriptions.isEmpty } }
    var isStopped: Bool { lock.withLock { stopped } }

    func touch() { lock.withLock { lastUse = .now() } }

    /// Pure same-DPI window move: updates origin under lock with 0 ms stream restart (window-local tiles stay valid).
    func updateOrigin(_ origin: CGPoint) {
        lock.withLock {
            _frame.origin = origin
            lastUse = .now()
        }
    }

    /// Live resize or cross-DPI display move: increments `epoch`, fences pre-resize in-flight frames by pixel
    /// dimensions, and reconfigures `SCStream` in place without stopping it.
    func reconfigure(to newFrame: CGRect, displayScale newScale: CGFloat) async throws {
        let (sc, cfg, newEpoch, pendingWaiters, activeSubs) = lock.withLock {
            () -> (SCStream?, SCStreamConfiguration, UInt64, [Waiter], [ActiveRegionWait]) in
            _epoch += 1
            _reconfiguring = true
            _frame = newFrame
            _displayScale = newScale
            let cfg = Self.streamConfig(for: newFrame)
            _expectedSize = (cfg.width, cfg.height)
            latestBuffer = nil
            motionRing.removeAll(keepingCapacity: true)
            lastUse = .now()
            // Wake existing tile-change waiters (a resize is a visible change) and cancel stale epoch waits.
            let ws = Array(waiters.values)
            waiters.removeAll()
            var subs: [ActiveRegionWait] = []
            for s in regionSubscriptions.values {
                s.epoch = _epoch
                s.changedSinceBaseline = true
                if let w = s.activeWait {
                    s.activeWait = nil
                    subs.append(w)
                }
            }
            return (stream, cfg, _epoch, ws, subs)
        }
        for w in pendingWaiters {
            w.timer.cancel()
            w.done.resume(returning: true)
        }
        for w in activeSubs {
            w.deadlineWork.cancel()
            w.quietWork?.cancel()
            w.done.resume(returning: w.signal == .changed)
        }
        guard let sc else { throw DesktopError.failed("window capture stream stopped") }
        do {
            try await sc.updateConfiguration(cfg)
            lock.withLock {
                if _epoch == newEpoch { _reconfiguring = false }
            }
        } catch {
            lock.withLock {
                if _epoch == newEpoch { _reconfiguring = false }
            }
            throw error
        }
    }

    private static func streamConfig(for frame: CGRect) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let scale = min(1.0, 640.0 / max(frame.width, frame.height, 1))
        config.width = max(grid, Int((frame.width * scale).rounded()))
        config.height = max(grid, Int((frame.height * scale).rounded()))
        config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.queueDepth = 4
        config.capturesAudio = false
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        return config
    }

    static func start(pid: pid_t, window: SCWindow) async throws -> WindowPulse {
        // A window filter needs this process's window-server connection, which a command-line tool opens lazily.
        _ = CGMainDisplayID()
        let config = streamConfig(for: window.frame)
        let scale = NSScreenScale.scale(for: window.frame)
        let pulse = WindowPulse(pid: pid, windowId: window.windowID, frame: window.frame, displayScale: scale,
                                expectedSize: (config.width, config.height))
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: config, delegate: nil)
        try stream.addStreamOutput(pulse, type: .screen, sampleHandlerQueue: pulse.queue)
        pulse.lock.withLock { pulse.stream = stream }
        do {
            try await stream.startCapture()
        } catch {
            try? stream.removeStreamOutput(pulse, type: .screen)
            pulse.lock.withLock {
                pulse.stream = nil
                pulse.stopped = true
            }
            throw error
        }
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

    /// Synchronous lock-free 16×16 fine luma means sampled inside `normalizedROI` (0..1 of window frame) from the
    /// latest monitoring buffer, or nil when no buffer is available yet or the stream is stopped/reconfiguring.
    func fineTileMeans(normalizedROI roi: CGRect) -> [Float]? {
        let buf: CVPixelBuffer? = lock.withLock {
            guard !stopped, !_reconfiguring else { return nil }
            lastUse = .now()
            return latestBuffer
        }
        guard let buf else { return nil }
        let nx = max(0.0, min(1.0, roi.minX))
        let ny = max(0.0, min(1.0, roi.minY))
        let nw = max(0.001, min(1.0 - nx, roi.width))
        let nh = max(0.001, min(1.0 - ny, roi.height))
        let out = Self.fineTileMeans(buf, normalizedROI: CGRect(x: nx, y: ny, width: nw, height: nh))
        return out.isEmpty ? nil : out
    }

    /// Synchronous 16×16 fine luma means sampled inside a screen-coordinate `rect` (clamped to the window's frame).
    func fineTileMeans(in rect: ScreenRect) -> [Float]? {
        let f = lock.withLock { _frame }
        guard f.width > 0, f.height > 0 else { return nil }
        let nx = max(0.0, min(1.0, (rect.x - f.minX) / f.width))
        let ny = max(0.0, min(1.0, (rect.y - f.minY) / f.height))
        let nw = max(0.001, min(1.0 - nx, rect.width / f.width))
        let nh = max(0.001, min(1.0 - ny, rect.height / f.height))
        return fineTileMeans(normalizedROI: CGRect(x: nx, y: ny, width: nw, height: nh))
    }

    /// True iff any tile in two matching fine 16×16 grids differs by more than `threshold` luma units.
    static func fineTilesDiffer(_ a: [Float], _ b: [Float], threshold: Float = 0.8) -> Bool {
        differsAll(a, b, threshold: threshold)
    }

    /// The window as it shows now, tagged with its resize/DPI `epoch`.
    func mark() -> Mark {
        lock.withLock {
            lastUse = .now()
            return Mark(tiles: tiles, epoch: _epoch)
        }
    }

    /// General animated-canvas detector: true if `region` already had >= 2 distinct moving frames in the last `withinMs`
    /// before activation (e.g. a CADisplayLink canvas, video, spinner, or live timeline).
    func isAnimating(in region: ScreenRect?, withinMs: Int = 100) -> Bool {
        let nowNs = Self.hostTimeNs()
        let cutoff = nowNs > UInt64(withinMs) * 1_000_000 ? nowNs - UInt64(withinMs) * 1_000_000 : 0
        return lock.withLock {
            guard !stopped, !_reconfiguring else { return false }
            let watched = Set(Self.cells(of: region, in: _frame))
            guard !watched.isEmpty else { return false }
            var hits = 0
            for entry in motionRing where entry.hostTimeNs >= cutoff {
                if !entry.changedCells.isDisjoint(with: watched) {
                    hits += 1
                    if hits >= 2 { return true }
                }
            }
            return false
        }
    }

    /// True iff this stream has continuously watched `windowId` since before `sinceHostTime` with matching `epoch`
    /// and zero tile changes overlapping `normalizedRect` (0..1 inside the window frame).
    func isRegionUnchanged(normalizedRect: ScreenRect, sinceHostTime: UInt64, epoch expectedEpoch: UInt64?) -> Bool {
        lock.withLock {
            guard !stopped, !_reconfiguring, _startedHostTimeNs > 0, _startedHostTimeNs <= sinceHostTime else { return false }
            if let expectedEpoch, _epoch != expectedEpoch { return false }
            guard tileChangedHostTimeNs.count == Self.grid * Self.grid else { return false }
            let x0 = max(0, min(Self.grid - 1, Int((normalizedRect.x * Double(Self.grid)).rounded(.down))))
            let x1 = max(x0, min(Self.grid - 1, Int(((normalizedRect.x + normalizedRect.width) * Double(Self.grid)).rounded(.up)) - 1))
            let y0 = max(0, min(Self.grid - 1, Int((normalizedRect.y * Double(Self.grid)).rounded(.down))))
            let y1 = max(y0, min(Self.grid - 1, Int(((normalizedRect.y + normalizedRect.height) * Double(Self.grid)).rounded(.up)) - 1))
            for y in y0...y1 {
                for x in x0...x1 {
                    if tileChangedHostTimeNs[y * Self.grid + x] > sinceHostTime { return false }
                }
            }
            return true
        }
    }

    /// Whether the window, inside `region` (screen points; nil: everything below its title bar), came to differ from
    /// `mark` within the time. Returns immediately on the matching frame or on Task cancellation.
    func changed(since mark: Mark, in region: ScreenRect?, withinMs timeout: Int) async -> Bool {
        let currentFrame = lock.withLock { _frame }
        let cells = Self.cells(of: region, in: currentFrame)
        guard !cells.isEmpty else { return false }
        let tokenBox = WaitTokenBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                let immediate: Bool? = lock.withLock {
                    lastUse = .now()
                    if stopped { return false }
                    if mark.epoch != _epoch { return true }
                    if Self.differs(mark.tiles, tiles, cells) { return true }
                    if Task.isCancelled { return false }
                    nextWaiter += 1
                    let id = nextWaiter
                    if !tokenBox.set(id) { return false }
                    let timer = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.lock.withLock { self.waiters.removeValue(forKey: id) }?.done.resume(returning: false)
                    }
                    waiters[id] = Waiter(mark: mark, cells: cells, done: c, timer: timer)
                    queue.asyncAfter(deadline: .now() + .milliseconds(max(1, timeout)), execute: timer)
                    return nil
                }
                if let immediate { c.resume(returning: immediate) }
            }
        } onCancel: { [weak self] in
            guard let self, let id = tokenBox.cancel() else { return }
            if let w = self.lock.withLock({ self.waiters.removeValue(forKey: id) }) {
                w.timer.cancel()
                w.done.resume(returning: false)
            }
        }
    }

    /// Registers a zero-startup `RegionWatch` subscription directly on this running stream.
    func subscribeRegion(_ rect: ScreenRect) -> PooledRegionWatch {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let sub: RegionSub = lock.withLock {
            lastUse = .now()
            nextWaiter += 1
            let id = nextWaiter
            let f = _frame
            let nx = f.width > 0 ? max(0.0, min(1.0, (rect.x - f.minX) / f.width)) : 0
            let ny = f.height > 0 ? max(0.0, min(1.0, (rect.y - f.minY) / f.height)) : 0
            let nw = f.width > 0 ? max(0.001, min(1.0 - nx, rect.width / f.width)) : 1
            let nh = f.height > 0 ? max(0.001, min(1.0 - ny, rect.height / f.height)) : 1
            let roi = CGRect(x: nx, y: ny, width: nw, height: nh)
            let useFine = rect.width < 120 || rect.height < 120
            let fine = useFine ? latestBuffer.map { Self.fineTileMeans($0, normalizedROI: roi) } : nil
            let s = RegionSub(id: id, normalizedROI: roi, useFineROI: useFine, tiles: tiles, fine: fine, epoch: _epoch, nowNs: nowNs)
            regionSubscriptions[id] = s
            return s
        }
        return PooledRegionWatch(pulse: self, subId: sub.id)
    }

    func waitRegion(subId: Int, signal: RegionSignal, quietMs: Int, timeoutMs: Int) async -> Bool {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let quietNs = UInt64(max(0, quietMs)) * 1_000_000
        let cancelGate = WaitTokenBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                let immediate: Bool? = lock.withLock {
                    lastUse = .now()
                    guard !stopped, let sub = regionSubscriptions[subId] else { return false }
                    if Task.isCancelled { return false }
                    switch signal {
                    case .changed:
                        if sub.changedSinceBaseline { return true }
                    case .stable:
                        if nowNs >= sub.lastChangeNs && (nowNs - sub.lastChangeNs) >= quietNs { return true }
                    }
                    if !cancelGate.set(subId) { return false }
                    let deadlineWork = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        let pending = self.lock.withLock { () -> ActiveRegionWait? in
                            guard let s = self.regionSubscriptions[subId], let w = s.activeWait else { return nil }
                            s.activeWait = nil
                            return w
                        }
                        if let pending {
                            pending.quietWork?.cancel()
                            pending.done.resume(returning: false)
                        }
                    }
                    var quietWork: DispatchWorkItem?
                    if signal == .stable {
                        let elapsedNs = nowNs > sub.lastChangeNs ? nowNs - sub.lastChangeNs : 0
                        let remMs = max(1, Int((quietNs > elapsedNs ? quietNs - elapsedNs : 0) / 1_000_000))
                        let qw = DispatchWorkItem { [weak self] in
                            guard let self else { return }
                            let pending = self.lock.withLock { () -> ActiveRegionWait? in
                                guard let s = self.regionSubscriptions[subId], let w = s.activeWait else { return nil }
                                s.activeWait = nil
                                return w
                            }
                            if let pending {
                                pending.deadlineWork.cancel()
                                pending.done.resume(returning: true)
                            }
                        }
                        quietWork = qw
                        queue.asyncAfter(deadline: .now() + .milliseconds(remMs), execute: qw)
                    }
                    sub.activeWait = ActiveRegionWait(signal: signal, quietMs: quietMs, done: c, deadlineWork: deadlineWork, quietWork: quietWork)
                    queue.asyncAfter(deadline: .now() + .milliseconds(max(1, timeoutMs)), execute: deadlineWork)
                    return nil
                }
                if let immediate { c.resume(returning: immediate) }
            }
        } onCancel: { [weak self] in
            guard let self, cancelGate.cancel() != nil else { return }
            let pending = self.lock.withLock { () -> ActiveRegionWait? in
                guard let s = self.regionSubscriptions[subId], let w = s.activeWait else { return nil }
                s.activeWait = nil
                return w
            }
            if let pending {
                pending.deadlineWork.cancel()
                pending.quietWork?.cancel()
                pending.done.resume(returning: false)
            }
        }
    }

    func unsubscribeRegion(subId: Int) {
        let pending = lock.withLock { () -> ActiveRegionWait? in
            guard let s = regionSubscriptions.removeValue(forKey: subId) else { return nil }
            let w = s.activeWait
            s.activeWait = nil
            return w
        }
        if let pending {
            pending.deadlineWork.cancel()
            pending.quietWork?.cancel()
            pending.done.resume(returning: false)
        }
    }

    func stop() async {
        let (s, pending, subWaits) = lock.withLock { () -> (SCStream?, [Waiter], [ActiveRegionWait]) in
            let streamRef = stopped ? nil : stream
            stopped = true
            stream = nil
            latestBuffer = nil
            let ws = Array(waiters.values)
            waiters = [:]
            var sws: [ActiveRegionWait] = []
            for sub in regionSubscriptions.values {
                if let aw = sub.activeWait {
                    sub.activeWait = nil
                    sws.append(aw)
                }
            }
            regionSubscriptions = [:]
            return (streamRef, ws, sws)
        }
        for w in pending {
            w.timer.cancel()
            w.done.resume(returning: false)
        }
        for aw in subWaits {
            aw.deadlineWork.cancel()
            aw.quietWork?.cancel()
            aw.done.resume(returning: false)
        }
        if let s {
            try? s.removeStreamOutput(self, type: .screen)
            try? await s.stopCapture()
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: statusRaw) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        // Resize / cross-DPI fence: drop any in-flight buffer whose pixel dimensions don't match current configuration.
        let pbW = CVPixelBufferGetWidth(pixelBuffer), pbH = CVPixelBufferGetHeight(pixelBuffer)
        let (accept, hasFineSubs) = lock.withLock { () -> (Bool, Bool) in
            if stopped || _reconfiguring { return (false, false) }
            if pbW != _expectedSize.width || pbH != _expectedSize.height { return (false, false) }
            return (true, regionSubscriptions.values.contains { $0.useFineROI })
        }
        guard accept else { return }

        let now = Self.tileMeans(pixelBuffer)
        guard now.count == Self.grid * Self.grid else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsScaled = CMTimeConvertScale(pts, timescale: 1_000_000_000, method: .default)
        let hostNs = ptsScaled.isValid && ptsScaled.value > 0 ? UInt64(ptsScaled.value) : Self.hostTimeNs()
        let uptimeNs = DispatchTime.now().uptimeNanoseconds

        var fineBySub: [Int: [Float]] = [:]
        if hasFineSubs {
            let subs = lock.withLock { Array(regionSubscriptions.values.filter(\.useFineROI)) }
            for s in subs { fineBySub[s.id] = Self.fineTileMeans(pixelBuffer, normalizedROI: s.normalizedROI) }
        }

        let (first, satisfied, satisfiedRegions) = lock.withLock {
            () -> (CheckedContinuation<Bool, Never>?, [Waiter], [ActiveRegionWait]) in
            let prev = tiles
            tiles = now
            latestBuffer = pixelBuffer
            _lastFrameHostTimeNs = hostNs
            if _startedHostTimeNs == 0 { _startedHostTimeNs = hostNs }

            var changedCells = Set<Int>()
            if prev.count == now.count {
                for i in 0..<now.count where abs(prev[i] - now[i]) > Self.threshold {
                    changedCells.insert(i)
                    tileChangedHostTimeNs[i] = hostNs
                }
            }
            if !changedCells.isEmpty {
                _frameSequence &+= 1
                motionRing.append((hostTimeNs: hostNs, changedCells: changedCells))
                if motionRing.count > 4 { motionRing.removeFirst(motionRing.count - 4) }
            }

            let first = firstFrame
            firstFrame = nil

            let hit = waiters.filter { $0.value.mark.epoch != _epoch || Self.differs($0.value.mark.tiles, now, $0.value.cells) }
            for key in hit.keys { waiters.removeValue(forKey: key) }

            var readyRegions: [ActiveRegionWait] = []
            for sub in regionSubscriptions.values {
                let cells = Self.normalizedCells(sub.normalizedROI)
                let fineNow = fineBySub[sub.id]
                let stepChanged: Bool
                let baseChanged: Bool
                if sub.useFineROI, let fNow = fineNow, let fPrev = sub.previousFine, let fBase = sub.baselineFine {
                    stepChanged = Self.differsAll(fPrev, fNow, threshold: 1.5)
                    baseChanged = Self.differsAll(fBase, fNow, threshold: 1.5)
                } else {
                    stepChanged = Self.differs(sub.previousTiles, now, cells)
                    baseChanged = Self.differs(sub.baselineTiles, now, cells)
                }
                sub.previousTiles = now
                if let fNow = fineNow { sub.previousFine = fNow }
                if stepChanged {
                    sub.lastChangeNs = uptimeNs
                    if var active = sub.activeWait, active.signal == .stable {
                        active.quietWork?.cancel()
                        let sid = sub.id
                        let qw = DispatchWorkItem { [weak self] in
                            guard let self else { return }
                            let pending = self.lock.withLock { () -> ActiveRegionWait? in
                                guard let s = self.regionSubscriptions[sid], let w = s.activeWait else { return nil }
                                s.activeWait = nil
                                return w
                            }
                            if let pending {
                                pending.deadlineWork.cancel()
                                pending.done.resume(returning: true)
                            }
                        }
                        active.quietWork = qw
                        sub.activeWait = active
                        queue.asyncAfter(deadline: .now() + .milliseconds(max(1, active.quietMs)), execute: qw)
                    }
                }
                if baseChanged {
                    sub.changedSinceBaseline = true
                    if let active = sub.activeWait, active.signal == .changed {
                        sub.activeWait = nil
                        readyRegions.append(active)
                    }
                }
            }
            return (first, Array(hit.values), readyRegions)
        }
        first?.resume(returning: true)
        for w in satisfied {
            w.timer.cancel()
            w.done.resume(returning: true)
        }
        for aw in satisfiedRegions {
            aw.deadlineWork.cancel()
            aw.quietWork?.cancel()
            aw.done.resume(returning: true)
        }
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

    private static func normalizedCells(_ roi: CGRect) -> [Int] {
        let x0 = max(0, min(grid - 1, Int((roi.minX * Double(grid)).rounded(.down))))
        let x1 = max(x0, min(grid - 1, Int((roi.maxX * Double(grid)).rounded(.up)) - 1))
        let y0 = max(0, min(grid - 1, Int((roi.minY * Double(grid)).rounded(.down))))
        let y1 = max(y0, min(grid - 1, Int((roi.maxY * Double(grid)).rounded(.up)) - 1))
        return (y0...y1).flatMap { y in (x0...x1).map { y * grid + $0 } }
    }

    static func differs(_ a: [Float], _ b: [Float], _ cells: [Int]) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }
        for i in cells where i < a.count && abs(a[i] - b[i]) > threshold { return true }
        return false
    }

    private static func differsAll(_ a: [Float], _ b: [Float], threshold t: Float) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }
        for i in a.indices where abs(a[i] - b[i]) > t { return true }
        return false
    }

    /// Fast `vImage` BGRA→Planar8 luma + box downscale to `48×48` (<0.15 ms/frame), with scalar fallback.
    private static func tileMeans(_ buffer: CVPixelBuffer) -> [Float] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        guard w > 0, h > 0, let rawBase = CVPixelBufferGetBaseAddress(buffer) else { return [] }

        var planar = [UInt8](repeating: 0, count: w * h)
        var scaled = [UInt8](repeating: 0, count: grid * grid)
        let vImageOK: Bool = planar.withUnsafeMutableBytes { pRaw in
            scaled.withUnsafeMutableBytes { sRaw in
                var src = vImage_Buffer(data: rawBase, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: rowBytes)
                var luma = vImage_Buffer(data: pRaw.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                // BGRA in memory: B=0.114 (29/256), G=0.587 (150/256), R=0.299 (77/256), A=0.
                let matrix: [Int16] = [29, 150, 77, 0]
                let err1 = vImageMatrixMultiply_ARGB8888ToPlanar8(&src, &luma, matrix, 256, nil, 0, vImage_Flags(kvImageNoFlags))
                guard err1 == kvImageNoError else { return false }
                var dst = vImage_Buffer(data: sRaw.baseAddress, height: vImagePixelCount(grid), width: vImagePixelCount(grid), rowBytes: grid)
                let err2 = vImageScale_Planar8(&luma, &dst, nil, vImage_Flags(kvImageNoFlags))
                return err2 == kvImageNoError
            }
        }
        if vImageOK {
            return scaled.map { Float($0) }
        }
        // Fallback scalar loop.
        let base = rawBase.assumingMemoryBound(to: UInt8.self)
        var sums = [Float](repeating: 0, count: grid * grid)
        var counts = [Float](repeating: 0, count: grid * grid)
        for y in 0..<h {
            let ty = min(grid - 1, y * grid / h)
            let row = base + y * rowBytes
            for x in 0..<w {
                let px = row + x * 4
                let i = ty * grid + min(grid - 1, x * grid / w)
                sums[i] += 0.114 * Float(px[0]) + 0.587 * Float(px[1]) + 0.299 * Float(px[2])
                counts[i] += 1
            }
        }
        return zip(sums, counts).map { $1 > 0 ? $0 / $1 : 0 }
    }

    /// 16×16 fine luma means sampled directly inside a small ROI of the monitoring buffer.
    static func fineTileMeans(_ buffer: CVPixelBuffer, normalizedROI roi: CGRect) -> [Float] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        guard w > 0, h > 0, let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return [] }
        let x0 = max(0, min(w - 1, Int((roi.minX * Double(w)).rounded(.down))))
        let x1 = max(x0 + 1, min(w, Int((roi.maxX * Double(w)).rounded(.up))))
        let y0 = max(0, min(h - 1, Int((roi.minY * Double(h)).rounded(.down))))
        let y1 = max(y0 + 1, min(h, Int((roi.maxY * Double(h)).rounded(.up))))
        let g = 16
        var sums = [Float](repeating: 0, count: g * g)
        var counts = [Float](repeating: 0, count: g * g)
        let rw = x1 - x0, rh = y1 - y0
        for y in y0..<y1 {
            let ty = min(g - 1, (y - y0) * g / rh)
            let row = base + y * rowBytes
            for x in x0..<x1 {
                let px = row + x * 4
                let idx = ty * g + min(g - 1, (x - x0) * g / rw)
                sums[idx] += 0.114 * Float(px[0]) + 0.587 * Float(px[1]) + 0.299 * Float(px[2])
                counts[idx] += 1
            }
        }
        return zip(sums, counts).map { $1 > 0 ? $0 / $1 : 0 }
    }
}

private final class WaitTokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var id: Int?
    private var cancelled = false
    func set(_ v: Int) -> Bool {
        lock.withLock {
            if cancelled { return false }
            id = v
            return true
        }
    }
    func cancel() -> Int? {
        lock.withLock {
            cancelled = true
            return id
        }
    }
}

/// Zero-startup `RegionWatch` subscription multiplexed onto a warm pooled `WindowPulse`.
final class PooledRegionWatch: RegionWatch, @unchecked Sendable {
    private let pulse: WindowPulse
    private let subId: Int

    init(pulse: WindowPulse, subId: Int) {
        self.pulse = pulse
        self.subId = subId
    }

    func wait(for signal: RegionSignal, quietMs: Int, timeoutMs: Int) async -> Bool {
        await pulse.waitRegion(subId: subId, signal: signal, quietMs: quietMs, timeoutMs: timeoutMs)
    }

    func stop() async {
        pulse.unsubscribeRegion(subId: subId)
    }
}
