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

    private var pulses: [CGWindowID: WindowPulse] = [:]
    /// Window server bounds when each pulse was last configured; ScreenCaptureKit's frame can differ by a point or two.
    private var placed: [CGWindowID: CGRect] = [:]
    private var starting: [CGWindowID: Task<WindowPulse?, Never>] = [:]
    private var lastActionHostTimeNs: [CGWindowID: UInt64] = [:]
    private var sweeper: Task<Void, Never>?
    private var exitHookInstalled = false

    /// Returns a warm monitoring stream for `window` (reusing existing on same-DPI move with 0 ms restart,
    /// live-reconfiguring via `updateConfiguration` on resize or cross-DPI move, or starting bounded if cold).
    func pulse(pid: pid_t, window: CGWindowID, knownBounds: CGRect? = nil) async -> WindowPulse? {
        installExitHookIfNeeded()
        if let p = pulses[window] {
            if !p.isStopped, let now = knownBounds ?? Background.window(window)?.bounds, let then = placed[window] {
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
        if let running = starting[window] { return await running.value }
        let bounds = knownBounds ?? Background.window(window)?.bounds
        let task = Task<WindowPulse?, Never> {
            try? await bounded(ms: 1200, "the window's capture stream", orRelease: { await $0.stop() }) {
                let win = try await ShareableContentCache.shared.window(pid: pid, windowId: window)
                return try await WindowPulse.start(pid: pid, window: win)
            }
        }
        starting[window] = task
        let made = await task.value
        starting[window] = nil
        if let made {
            await enforceCapacity(addingFor: pid)
            pulses[window] = made
            placed[window] = bounds ?? made.frame
            sweep()
        }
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

    /// Fast 0 ms check whether a continuously watched window's normalized region has had zero pixel diffs
    /// since `sinceHostTime` (on `CMClockGetHostTimeClock()`).
    func isRegionUnchanged(windowId: CGWindowID, normalizedRect: ScreenRect, sinceHostTime: UInt64, epoch: UInt64?) -> Bool {
        guard let p = existingPulse(windowId: windowId) else { return false }
        return p.isRegionUnchanged(normalizedRect: normalizedRect, sinceHostTime: sinceHostTime, epoch: epoch)
    }

    /// General animated-canvas check: whether a warm stream already saw >= 2 moving frames in `region` in the last 100 ms.
    func isAnimating(windowId: CGWindowID, in region: ScreenRect?) -> Bool {
        guard let p = existingPulse(windowId: windowId) else { return false }
        return p.isAnimating(in: region, withinMs: 100)
    }

    /// Records completion of a UI action on `windowId` in the `CMClockGetHostTimeClock()` domain.
    func noteActionCompleted(windowId: CGWindowID?) {
        guard let windowId else { return }
        lastActionHostTimeNs[windowId] = WindowPulse.hostTimeNs()
    }

    /// Whether the warm stream for `windowId` has already delivered a complete frame strictly newer than the last action.
    func hasFreshFrame(windowId: CGWindowID) -> Bool {
        guard let p = existingPulse(windowId: windowId) else { return false }
        let lastFrame = p.lastFrameHostTimeNs
        guard lastFrame > 0 else { return false }
        guard let lastAct = lastActionHostTimeNs[windowId] else { return true }
        return lastFrame > lastAct
    }

    /// Immediately stops and removes all streams belonging to an exited PID.
    func evict(pid: pid_t) async {
        let doomed = pulses.filter { $0.value.pid == pid }
        for (id, p) in doomed {
            if pulses[id] === p {
                pulses[id] = nil
                placed[id] = nil
                lastActionHostTimeNs[id] = nil
            }
            await p.stop()
        }
    }

    /// Immediately stops all warm monitoring streams and cancels the idle sweeper (e.g. before hot-reload `execv` or exit).
    func stopAll() async {
        sweeper?.cancel()
        sweeper = nil
        let pending = Array(starting.values)
        starting.removeAll()
        for task in pending { task.cancel() }
        let active = Array(pulses.values)
        pulses.removeAll()
        placed.removeAll()
        lastActionHostTimeNs.removeAll()
        for p in active {
            await p.stop()
        }
        for task in pending {
            if let p = await task.value {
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
                lastActionHostTimeNs[id] = nil
            }
            await p.stop()
        }
        return !pulses.isEmpty
    }
}
