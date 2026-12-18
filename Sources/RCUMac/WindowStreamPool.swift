import CoreGraphics
import Foundation
import RCUCore
@preconcurrency import ScreenCaptureKit

/// Unified multi-window LRU pool of warm monitoring `SCStream`s (`WindowPulse`).
/// Keeps up to `maxPerApp` (6) windows per active app and `maxGlobal` (8) across all apps warm for
/// `WindowPulse.warmMs` (20 s), eliminating ~150 ms SCStream restart penalties across dialogs, floating panels,
/// inspectors, and `FrameWatch` expectations. Strictly lazy (no SCK connection until first capture/watch/probe)
/// and strictly monitoring-resolution (never fed to full-res OCR, Vision, color checks, or screenshots).
actor WindowStreamPool {
    static let shared = WindowStreamPool()
    static let maxPerApp = 6
    static let maxGlobal = 8

    private struct PendingStart {
        let gen: UInt64
        let pid: pid_t
        let task: Task<WindowPulse?, Never>
    }

    private var pulses: [CGWindowID: WindowPulse] = [:]
    /// Window server bounds when each pulse was last configured; ScreenCaptureKit's frame can differ by a point or two.
    private var placed: [CGWindowID: CGRect] = [:]
    private var starting: [CGWindowID: PendingStart] = [:]
    private var nextStartGen: UInt64 = 0
    private var poolGeneration: UInt64 = 0
    private var sweeper: Task<Void, Never>?
    private var exitHookInstalled = false

    /// Returns a warm monitoring stream for `window` (reusing existing on same-DPI move with 0 ms restart,
    /// live-reconfiguring via `updateConfiguration` on resize or cross-DPI move, or starting bounded if cold).
    func pulse(pid: pid_t, window: CGWindowID, knownBounds: CGRect? = nil) async -> WindowPulse? {
        installExitHookIfNeeded()
        if let p = pulses[window] {
            if p.pid == pid, !p.isStopped, let now = knownBounds ?? Background.window(window)?.bounds, let then = placed[window] {
                let newScale = NSScreenScale.scale(for: now)
                let sameSize = abs(now.width - then.width) < 1 && abs(now.height - then.height) < 1
                let sameScale = abs(newScale - p.displayScale) < 0.01
                if sameSize && sameScale {
                    if abs(now.minX - then.minX) >= 1 || abs(now.minY - then.minY) >= 1 {
                        p.updateOrigin(now.origin)
                        placed[window] = now
                    } else {
                        p.touch()
                    }
                    return p
                }
                // Resize or cross-DPI move: live-reconfigure with epoch fence instead of tearing down the stream.
                do {
                    try await p.reconfigure(to: now, displayScale: newScale)
                    placed[window] = now
                    return p
                } catch {
                    // Fall through to clean restart if ScreenCaptureKit rejected live update.
                }
            }
            if pulses[window] === p {
                pulses[window] = nil
                placed[window] = nil
            }
            await p.stop()
        }
        if let running = starting[window] {
            if running.pid == pid {
                return await running.task.value
            }
            starting[window] = nil
            running.task.cancel()
        }
        let bounds = knownBounds ?? Background.window(window)?.bounds
        nextStartGen &+= 1
        let myGen = nextStartGen
        let startPoolGen = poolGeneration
        // Waiters await the validated publication task (not raw `WindowPulse.start`) so an evicted/superseded stream
        // is never returned to a concurrent caller (R2-30).
        let publishTask = Task<WindowPulse?, Never> { [weak self] in
            let made: WindowPulse? = try? await bounded(ms: 1200, "the window's capture stream", orRelease: { await $0.stop() }) {
                let win = try await ShareableContentCache.shared.window(pid: pid, windowId: window)
                return try await WindowPulse.start(pid: pid, window: win)
            }
            guard let self else {
                if let made { await made.stop() }
                return nil
            }
            return await self.commitStart(window: window, pid: pid, gen: myGen, startPoolGen: startPoolGen,
                                          made: made, bounds: bounds)
        }
        starting[window] = PendingStart(gen: myGen, pid: pid, task: publishTask)
        return await publishTask.value
    }

    private func commitStart(window: CGWindowID, pid: pid_t, gen myGen: UInt64, startPoolGen: UInt64,
                             made: WindowPulse?, bounds: CGRect?) async -> WindowPulse? {
        guard let made else {
            if starting[window]?.gen == myGen { starting[window] = nil }
            return nil
        }
        // Keep `starting[window]` reserved across `enforceCapacity` so reentrant callers cannot race publication.
        await enforceCapacity(addingFor: pid)
        guard starting[window]?.gen == myGen, starting[window]?.pid == pid, made.pid == pid, poolGeneration == startPoolGen, !Task.isCancelled else {
            if starting[window]?.gen == myGen { starting[window] = nil }
            await made.stop()
            return nil
        }
        starting[window] = nil
        let previous = pulses[window]
        pulses[window] = made
        placed[window] = bounds ?? made.frame
        if let previous, previous !== made {
            await previous.stop()
        }
        sweep()
        return made
    }

    /// Zero-startup `RegionWatch` multiplexed directly onto the window's warm pooled stream.
    func watchRegion(_ rect: ScreenRect, pid: pid_t, window: CGWindowID) async -> PooledRegionWatch? {
        guard let p = await pulse(pid: pid, window: window) else { return nil }
        return p.subscribeRegion(rect)
    }

    /// Returns an already-warm pulse without starting a new stream (0 ms, no SCK startup).
    func existingPulse(windowId: CGWindowID) -> WindowPulse? {
        guard let p = pulses[windowId], !p.isStopped else { return nil }
        return p
    }

    /// Current resize/DPI epoch of a warm stream, if running.
    func epoch(for windowId: CGWindowID) -> UInt64? {
        existingPulse(windowId: windowId)?.epoch
    }

    /// Monotonic stream instance identity and current epoch of a warm stream, if running.
    func streamIdentity(for windowId: CGWindowID) -> (instanceId: UInt64, epoch: UInt64)? {
        existingPulse(windowId: windowId)?.identity
    }

    /// Three-state freshness check distinguishing unchanged, observed change, and missing/interrupted stream continuity.
    func regionFreshness(windowId: CGWindowID, normalizedRect: ScreenRect, sinceHostTime: UInt64,
                         epoch: UInt64?, streamInstanceId: UInt64? = nil) -> RegionFreshness {
        guard let p = existingPulse(windowId: windowId) else { return .unobserved("no warm stream") }
        return p.regionFreshness(normalizedRect: normalizedRect, sinceHostTime: sinceHostTime,
                                 epoch: epoch, streamInstanceId: streamInstanceId)
    }

    /// Fast 0 ms check whether a continuously watched window's normalized region has had zero pixel diffs
    /// since `sinceHostTime` (on `CMClockGetHostTimeClock()`).
    func isRegionUnchanged(windowId: CGWindowID, normalizedRect: ScreenRect, sinceHostTime: UInt64,
                           epoch: UInt64?, streamInstanceId: UInt64? = nil) -> Bool {
        regionFreshness(windowId: windowId, normalizedRect: normalizedRect, sinceHostTime: sinceHostTime,
                        epoch: epoch, streamInstanceId: streamInstanceId) == .observedUnchanged
    }

    /// General animated-canvas check: whether a warm stream already saw >= 2 moving frames in `region` in the last 100 ms.
    func isAnimating(windowId: CGWindowID, in region: ScreenRect?) -> Bool {
        guard let p = existingPulse(windowId: windowId) else { return false }
        return p.isAnimating(in: region, withinMs: 100)
    }

    /// Immediately stops and removes all streams belonging to an exited PID.
    func evict(pid: pid_t) async {
        let pending = starting.filter { $0.value.pid == pid }
        for (id, entry) in pending {
            starting[id] = nil
            entry.task.cancel()
        }
        let doomed = pulses.filter { $0.value.pid == pid }
        for (id, p) in doomed {
            if pulses[id] === p {
                pulses[id] = nil
                placed[id] = nil
            }
            await p.stop()
        }
    }

    /// Immediately stops all warm monitoring streams and cancels the idle sweeper (e.g. before hot-reload `execv` or exit).
    func stopAll() async {
        poolGeneration &+= 1
        sweeper?.cancel()
        sweeper = nil
        let pending = Array(starting.values)
        starting.removeAll()
        for entry in pending { entry.task.cancel() }
        let active = Array(pulses.values)
        pulses.removeAll()
        placed.removeAll()
        for p in active {
            await p.stop()
        }
        for entry in pending {
            if let p = await entry.task.value {
                await p.stop()
            }
        }
    }

    private func installExitHookIfNeeded() {
        guard !exitHookInstalled else { return }
        exitHookInstalled = true
        AXEventCenter.shared.onProcessExit { pid in
            Task { await WindowStreamPool.shared.evict(pid: pid) }
        }
    }

    private func enforceCapacity(addingFor pid: pid_t) async {
        // Per-app cap: keep at most maxPerApp - 1 existing non-busy streams for this PID.
        let appEntries = pulses.filter { $0.value.pid == pid && !$0.value.busy }
            .sorted { $0.value.lastUsed < $1.value.lastUsed }
        let appExcess = (pulses.values.filter { $0.pid == pid }.count + 1) - Self.maxPerApp
        if appExcess > 0 {
            for (id, p) in appEntries.prefix(appExcess) {
                if pulses[id] === p {
                    pulses[id] = nil
                    placed[id] = nil
                }
                await p.stop()
            }
        }
        // Global cap: keep at most maxGlobal - 1 existing non-busy streams across all apps.
        let globalExcess = (pulses.count + 1) - Self.maxGlobal
        if globalExcess > 0 {
            let oldest = pulses.filter { !$0.value.busy }
                .sorted { $0.value.lastUsed < $1.value.lastUsed }
            for (id, p) in oldest.prefix(globalExcess) {
                if pulses[id] === p {
                    pulses[id] = nil
                    placed[id] = nil
                }
                await p.stop()
            }
        }
    }

    private func sweep() {
        guard sweeper == nil else { return }
        sweeper = Task {
            while await self.dropIdle() {
                try? await Task.sleep(nanoseconds: UInt64(WindowPulse.idleMs) * 500_000)
            }
            self.sweepEnded()
        }
    }

    private func sweepEnded() {
        sweeper = nil
        if !pulses.isEmpty { sweep() }
    }

    /// Stops idle pulses and closed windows; keeps up to `maxPerApp` per app (capped at `maxGlobal`) warm for `warmMs`.
    private func dropIdle() async -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        // Determine the warm LRU slots (top maxPerApp per PID, then top maxGlobal overall).
        var perAppCount: [pid_t: Int] = [:]
        var warmSlots = Set<CGWindowID>()
        for (id, p) in pulses.sorted(by: { $0.value.lastUsed > $1.value.lastUsed }) {
            if warmSlots.count >= Self.maxGlobal { break }
            let count = perAppCount[p.pid, default: 0]
            if count < Self.maxPerApp {
                warmSlots.insert(id)
                perAppCount[p.pid] = count + 1
            }
        }
        for (id, p) in pulses where p.isStopped || Background.window(id) == nil
            || (!p.busy && WindowPulse.expired(lastUse: p.lastUsed, now: now, newest: warmSlots.contains(id))) {
            if pulses[id] === p {
                pulses[id] = nil
                placed[id] = nil
            }
            await p.stop()
        }
        return !pulses.isEmpty
    }
}
