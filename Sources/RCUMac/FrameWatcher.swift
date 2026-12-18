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
    private var exclusionToken: UUID?
    private var appliedExclusionGen: UInt64 = 0
    private var inFlightExclusionGen: UInt64 = 0
    private var discardUntilHostNs: UInt64 = 0
    private static let filterUpdateTimeoutMs = 2_000
    private var isUpdatingFilter = false
    private var filterWorkerToken: UInt64 = 0
    private var filterWorkerTask: Task<Void, Never>?
    private typealias FilterWaiter = (gen: UInt64, cont: CheckedContinuation<Bool, Never>)
    private var inFlightWaiters: [FilterWaiter] = []
    private var pendingFilter: (display: SCDisplay, excluded: [SCWindow], generation: UInt64, waiters: [FilterWaiter])?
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
        return try await start(rect, filter: nil, sourceRect: local, displayForExclusion: display)
    }

    private func updateDisplayExclusion(display: SCDisplay, excluded: [SCWindow], generation: UInt64) async -> Bool {
        // Serialize native `SCStream.updateContentFilter` calls atomically under one lock acquisition for both
        // admission/waiter-registration and result-publication/transition. EVERY caller (including the first that
        // spawns the worker) registers its continuation in lock-protected storage so `stop()` immediately wakes all
        // callers, and the worker bounds each native `updateContentFilter` call (R3-11, R4-09, R5-07, R6-07, R7-06).
        struct StartWorker {
            let display: SCDisplay
            let excluded: [SCWindow]
            let generation: UInt64
            let token: UInt64
        }
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            let (immediate, start): (Bool?, StartWorker?) = lock.withLock {
                if stopped { return (false, nil) }
                if generation <= appliedExclusionGen { return (true, nil) }
                guard stream != nil else { return (false, nil) }
                if isUpdatingFilter {
                    // A delayed older generation still above `appliedExclusionGen` awaits the newer in-flight update
                    // instead of being queued (cannot roll back) and instead of returning early before completion.
                    if generation <= inFlightExclusionGen {
                        inFlightWaiters.append((generation, c))
                        return (nil, nil)
                    }
                    if var existing = pendingFilter {
                        existing.waiters.append((generation, c))
                        if generation >= existing.generation {
                            pendingFilter = (display, excluded, generation, existing.waiters)
                        } else {
                            pendingFilter = existing
                        }
                    } else {
                        pendingFilter = (display, excluded, generation, [(generation, c)])
                    }
                    return (nil, nil)
                }
                isUpdatingFilter = true
                inFlightExclusionGen = generation
                inFlightWaiters.append((generation, c))
                filterWorkerToken &+= 1
                let token = filterWorkerToken
                return (nil, StartWorker(display: display, excluded: excluded, generation: generation, token: token))
            }
            if let immediate {
                c.resume(returning: immediate)
                return
            }
            if let start {
                let worker = Task {
                    await self.runFilterWorker(
                        initial: (start.display, start.excluded, start.generation),
                        token: start.token
                    )
                }
                let cancelWorker: Bool = lock.withLock {
                    if !stopped && filterWorkerToken == start.token {
                        filterWorkerTask = worker
                        return false
                    }
                    return true
                }
                if cancelWorker { worker.cancel() }
            }
        }
    }

    private func runFilterWorker(initial: (display: SCDisplay, excluded: [SCWindow], generation: UInt64),
                                 token: UInt64) async {
        var current = initial
        while true {
            let (sc, skipStale, validToken): (SCStream?, Bool, Bool) = lock.withLock {
                guard filterWorkerToken == token else { return (nil, false, false) }
                if stopped { return (nil, false, true) }
                if current.generation <= appliedExclusionGen { return (stream, true, true) }
                inFlightExclusionGen = current.generation
                return (stream, false, true)
            }
            guard validToken else { return }
            guard let sc else {
                let extra: [FilterWaiter] = lock.withLock {
                    guard filterWorkerToken == token else { return [] }
                    isUpdatingFilter = false
                    inFlightExclusionGen = 0
                    filterWorkerTask = nil
                    let ws = inFlightWaiters + (pendingFilter?.waiters ?? [])
                    inFlightWaiters = []
                    pendingFilter = nil
                    return ws
                }
                for w in extra { w.cont.resume(returning: false) }
                return
            }
            struct FilterUpdateTimeout: Error {}
            let ok: Bool
            let timedOut: Bool
            if skipStale {
                ok = true
                timedOut = false
            } else {
                let filter = SCContentFilter(display: current.display, excludingWindows: current.excluded)
                let ns = Deadline.clampedNanoseconds(ms: Self.filterUpdateTimeoutMs)
                do {
                    try await Deadline.raceThrowing(
                        nanoseconds: ns,
                        timeoutError: FilterUpdateTimeout()
                    ) {
                        try await sc.updateContentFilter(filter)
                    }
                    ok = true
                    timedOut = false
                } catch is FilterUpdateTimeout {
                    ok = false
                    timedOut = true
                } catch {
                    ok = false
                    timedOut = false
                }
            }
            // Publish result, extract waiters, and transition to the next pending generation or idle state in one
            // atomic transaction. A timed-out native `updateContentFilter` may still be running in ScreenCaptureKit,
            // so poison and stop the stream instead of issuing an overlapping update (R5-07, R7-06, R8-03).
            struct Transition {
                let cancelledWait: ActiveWait?
                let cancelledFirstFrame: CheckedContinuation<Bool, Never>?
                let unregisterToken: UUID?
                let deadStream: SCStream?
                let finishedWaiters: [FilterWaiter]
                let skippedWaiters: [FilterWaiter]
                let droppedWaiters: [FilterWaiter]
                let appliedNow: UInt64
                let isStopped: Bool
                let next: (display: SCDisplay, excluded: [SCWindow], generation: UInt64)?
            }
            let transition: Transition? = lock.withLock {
                // If `stop()` invalidated our token while the native update was in flight, publish nothing.
                guard filterWorkerToken == token else { return nil }
                if timedOut {
                    let dead = stream
                    stream = nil
                    stopped = true
                    let tok = exclusionToken
                    exclusionToken = nil
                    let w = activeWait
                    activeWait = nil
                    let ff = firstFrame
                    firstFrame = nil
                    let allWaiters = inFlightWaiters + (pendingFilter?.waiters ?? [])
                    inFlightWaiters = []
                    pendingFilter = nil
                    isUpdatingFilter = false
                    inFlightExclusionGen = 0
                    filterWorkerToken &+= 1
                    filterWorkerTask = nil
                    return Transition(cancelledWait: w, cancelledFirstFrame: ff, unregisterToken: tok,
                                      deadStream: dead, finishedWaiters: [], skippedWaiters: [],
                                      droppedWaiters: allWaiters, appliedNow: appliedExclusionGen,
                                      isStopped: true, next: nil)
                }
                var cancelledWait: ActiveWait?
                if ok && !skipStale && !stopped && current.generation >= appliedExclusionGen {
                    appliedExclusionGen = current.generation
                    discardUntilHostNs = max(discardUntilHostNs, WindowPulse.hostTimeNs())
                    baseline = nil
                    previous = nil
                    changedSinceBaseline = false
                    lastChange = .now()
                    cancelledWait = activeWait
                    activeWait = nil
                }
                let finished = inFlightWaiters
                inFlightWaiters = []
                let appliedNow = appliedExclusionGen
                if stopped || stream == nil {
                    let dropped = pendingFilter?.waiters ?? []
                    pendingFilter = nil
                    isUpdatingFilter = false
                    inFlightExclusionGen = 0
                    filterWorkerTask = nil
                    return Transition(cancelledWait: cancelledWait, cancelledFirstFrame: nil, unregisterToken: nil,
                                      deadStream: nil, finishedWaiters: finished, skippedWaiters: [],
                                      droppedWaiters: dropped, appliedNow: appliedNow, isStopped: true, next: nil)
                }
                guard let p = pendingFilter else {
                    isUpdatingFilter = false
                    inFlightExclusionGen = 0
                    filterWorkerTask = nil
                    return Transition(cancelledWait: cancelledWait, cancelledFirstFrame: nil, unregisterToken: nil,
                                      deadStream: nil, finishedWaiters: finished, skippedWaiters: [],
                                      droppedWaiters: [], appliedNow: appliedNow, isStopped: false, next: nil)
                }
                pendingFilter = nil
                if p.generation <= appliedExclusionGen {
                    isUpdatingFilter = false
                    inFlightExclusionGen = 0
                    filterWorkerTask = nil
                    return Transition(cancelledWait: cancelledWait, cancelledFirstFrame: nil, unregisterToken: nil,
                                      deadStream: nil, finishedWaiters: finished, skippedWaiters: p.waiters,
                                      droppedWaiters: [], appliedNow: appliedNow, isStopped: false, next: nil)
                }
                // Keep promoted waiters in lock-protected `inFlightWaiters` so `stop()` can always wake them
                // even while `sc.updateContentFilter` is suspended (R6-07).
                inFlightExclusionGen = p.generation
                inFlightWaiters = p.waiters
                return Transition(cancelledWait: cancelledWait, cancelledFirstFrame: nil, unregisterToken: nil,
                                  deadStream: nil, finishedWaiters: finished, skippedWaiters: [],
                                  droppedWaiters: [], appliedNow: appliedNow, isStopped: false,
                                  next: (p.display, p.excluded, p.generation))
            }
            guard let transition else { return }
            if let tok = transition.unregisterToken {
                StageExclusionRegistry.shared.unregisterStream(tok)
            }
            transition.cancelledFirstFrame?.resume(returning: false)
            if let cancelledWait = transition.cancelledWait {
                cancelledWait.deadlineWork.cancel()
                cancelledWait.quietWork?.cancel()
                cancelledWait.done.resume(returning: false)
            }
            for w in transition.finishedWaiters + transition.skippedWaiters {
                w.cont.resume(returning: !transition.isStopped && transition.appliedNow >= w.gen)
            }
            for w in transition.droppedWaiters {
                w.cont.resume(returning: false)
            }
            if let dead = transition.deadStream {
                try? dead.removeStreamOutput(self, type: .screen)
                Task.detached(priority: .utility) {
                    try? await dead.stopCapture()
                }
            }
            guard let next = transition.next else { return }
            current = next
        }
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

    private static func start(_ rect: ScreenRect, filter initialFilter: SCContentFilter?, sourceRect local: CGRect,
                              displayForExclusion: SCDisplay? = nil) async throws -> FrameWatch {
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

        let filter: SCContentFilter
        if let display = displayForExclusion {
            // Atomically subscribe before resolving the initial exclusion set so no Stage/HUD reveal falls in the gap.
            let reg = StageExclusionRegistry.shared.registerStreamWithSnapshot { [weak watch] newExcluded, gen in
                guard let watch else { return true }
                return await watch.updateDisplayExclusion(display: display, excluded: newExcluded, generation: gen)
            }
            watch.lock.withLock {
                watch.exclusionToken = reg.token
                watch.appliedExclusionGen = reg.generation
            }
            guard let excluded = await StageExclusionRegistry.shared.excludedSCWindows(for: reg.excludedIDs) else {
                StageExclusionRegistry.shared.unregisterStream(reg.token)
                watch.lock.withLock { watch.exclusionToken = nil; watch.stopped = true }
                throw DesktopError.failed("could not resolve all excluded Stage overlay windows before starting display watch")
            }
            filter = SCContentFilter(display: display, excludingWindows: excluded)
        } else if let initialFilter {
            filter = initialFilter
        } else {
            throw DesktopError.failed("missing capture filter")
        }

        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        do {
            try stream.addStreamOutput(watch, type: .screen, sampleHandlerQueue: watch.queue)
        } catch {
            let tok = watch.lock.withLock { () -> UUID? in
                defer { watch.exclusionToken = nil; watch.stopped = true }
                return watch.exclusionToken
            }
            StageExclusionRegistry.shared.unregisterStream(tok)
            throw error
        }
        watch.lock.withLock { watch.stream = stream }
        if let display = displayForExclusion, StageExclusionRegistry.shared.generation != watch.lock.withLock({ watch.appliedExclusionGen }) {
            let latestGen = StageExclusionRegistry.shared.generation
            guard let latestExcluded = await StageExclusionRegistry.shared.excludedSCWindows(),
                  await watch.updateDisplayExclusion(display: display, excluded: latestExcluded, generation: latestGen) else {
                let tok = watch.lock.withLock { () -> UUID? in
                    defer { watch.exclusionToken = nil; watch.stream = nil; watch.stopped = true }
                    return watch.exclusionToken
                }
                StageExclusionRegistry.shared.unregisterStream(tok)
                try? stream.removeStreamOutput(watch, type: .screen)
                throw DesktopError.failed("could not sync updated Stage overlay exclusions before starting display watch")
            }
        }
        do {
            try await stream.startCapture()
        } catch {
            let tok = watch.lock.withLock { () -> UUID? in
                defer { watch.exclusionToken = nil; watch.stream = nil; watch.stopped = true }
                return watch.exclusionToken
            }
            StageExclusionRegistry.shared.unregisterStream(tok)
            try? stream.removeStreamOutput(watch, type: .screen)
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
        let (cutoff, frameGen) = lock.withLock { (discardUntilHostNs, appliedExclusionGen) }
        if cutoff > 0 {
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let scaled = CMTimeConvertScale(pts, timescale: 1_000_000_000, method: .default)
            if scaled.isValid && scaled.value > 0 && UInt64(scaled.value) < cutoff { return }
        }
        let tiles = Self.tileMeans(pixelBuffer, grid: grid)
        let (first, satisfied): (CheckedContinuation<Bool, Never>?, ActiveWait?) = lock.withLock {
            // Drop frames captured before a concurrent exclusion filter update completed (R2-15).
            guard !stopped, appliedExclusionGen == frameGen, discardUntilHostNs == cutoff else { return (nil, nil) }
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
        let (s, already, pending, token, filterWaiters, worker) = lock.withLock { () -> (SCStream?, Bool, ActiveWait?, UUID?, [CheckedContinuation<Bool, Never>], Task<Void, Never>?) in
            let w = activeWait
            activeWait = nil
            let current = stream
            stream = nil
            let wasStopped = stopped
            stopped = true
            let tok = exclusionToken
            exclusionToken = nil
            isUpdatingFilter = false
            inFlightExclusionGen = 0
            filterWorkerToken &+= 1
            let workerTask = filterWorkerTask
            filterWorkerTask = nil
            let fws = (inFlightWaiters + (pendingFilter?.waiters ?? [])).map(\.cont)
            inFlightWaiters = []
            pendingFilter = nil
            return (current, wasStopped, w, tok, fws, workerTask)
        }
        worker?.cancel()
        for fw in filterWaiters { fw.resume(returning: false) }
        StageExclusionRegistry.shared.unregisterStream(token)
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
