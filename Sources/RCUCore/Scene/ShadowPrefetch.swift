import Foundation

/// Strictly read-only, non-mutating data source used by `ShadowPrefetcher` during host think gaps.
/// Implementations must never trigger permission prompts, enable assistive attributes, or mutate UI/caller refs.
public protocol ShadowPrefetchSource: Sendable {
    func fetchWindowGeometry(pid: Int32) async -> [WindowRecord]?
    func fetchDirtyMenus(pid: Int32) async -> [MenuCommand]?
    func fetchLowAXVisualMarks(pid: Int32, windowId: UInt32) async -> [VisualMark]?
    func fetchHighResCrop(pid: Int32, windowId: UInt32, normalizedRect: ScreenRect) async -> Data?
}

public extension ShadowPrefetchSource {
    func fetchWindowGeometry(pid: Int32) async -> [WindowRecord]? { nil }
    func fetchDirtyMenus(pid: Int32) async -> [MenuCommand]? { nil }
    func fetchLowAXVisualMarks(pid: Int32, windowId: UInt32) async -> [VisualMark]? { nil }
    func fetchHighResCrop(pid: Int32, windowId: UInt32, normalizedRect: ScreenRect) async -> Data? { nil }
}

/// Ordered stages of free-window shadow prefetch (master plan §7.2).
public enum ShadowPrefetchStage: String, Equatable, Hashable, Sendable, CaseIterable {
    case windowGeometry = "window_geometry"
    case dirtyMenus = "dirty_menus"
    case lowAXVisualMarks = "low_ax_visual_marks"
    case highResCrop = "high_res_crop"
}

/// Cached read-only prefetch artifacts for one app (never exposed directly as `CallerView` refs).
public struct ShadowPrefetchCache: Sendable {
    public var menus: [MenuCommand]?
    public var menusUpdatedAt: Date?
    public var cropsByWindow: [UInt32: (rect: ScreenRect, jpeg: Data, capturedAt: Date)] = [:]
    public var completedStages: [ShadowPrefetchStage] = []
    public var wasCancelled: Bool = false

    public init() {}
}

/// Runs strictly read-only, cancellable shadow prefetch during host think gaps into `SceneGraphStore`
/// and a private cache — never overwriting `CallerView`, never allocating caller-visible refs,
/// never prompting for permissions, and skipping suspended apps or Vision crops under `.structural` disclosure.
public final class ShadowPrefetcher: @unchecked Sendable {
    private let lock = NSLock()
    private let store: SceneGraphStore
    private var tasks: [Int32: Task<Void, Never>] = [:]
    private var passGenerations: [Int32: UInt64] = [:]
    private var caches: [Int32: ShadowPrefetchCache] = [:]
    /// Maximum AX elements in a window to consider it "low-AX" (eligible for background visual mark prefetch).
    public let lowAXThreshold: Int
    public let maxCachedWindows: Int

    public init(store: SceneGraphStore, lowAXThreshold: Int = 6, maxCachedWindows: Int = 8) {
        self.store = store
        self.lowAXThreshold = max(0, lowAXThreshold)
        self.maxCachedWindows = max(1, maxCachedWindows)
    }

    deinit {
        cancelAll()
    }

    /// Cancels any previous prefetch for `pid` and schedules a fresh read-only pass.
    /// Returns the spawned task so callers or tests may await completion or cancel deterministically.
    @discardableResult
    public func schedule(pid: Int32, privacy: PrivacyPolicy, source: any ShadowPrefetchSource,
                         signal: OperationSignal? = nil) -> Task<Void, Never> {
        cancel(pid: pid)
        let myGen: UInt64 = lock.withLock {
            let next = (passGenerations[pid] ?? 0) &+ 1
            passGenerations[pid] = next
            // Synchronously purge cached crops when tightening to structural disclosure so previously cached
            // images cannot remain readable during or after a cancelled pass (R2-33).
            if privacy.disclosure == .structural {
                caches[pid]?.cropsByWindow.removeAll()
            }
            return next
        }
        let task = Task<Void, Never>(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.runPass(pid: pid, generation: myGen, privacy: privacy, source: source, signal: signal)
        }
        lock.withLock { tasks[pid] = task }
        return task
    }

    public func cancel(pid: Int32) {
        let old = lock.withLock { () -> Task<Void, Never>? in
            passGenerations[pid] = (passGenerations[pid] ?? 0) &+ 1
            return tasks.removeValue(forKey: pid)
        }
        old?.cancel()
    }

    public func cancelAll() {
        let all = lock.withLock { () -> [Task<Void, Never>] in
            for pid in tasks.keys { passGenerations[pid] = (passGenerations[pid] ?? 0) &+ 1 }
            let vals = Array(tasks.values)
            tasks.removeAll()
            return vals
        }
        for t in all { t.cancel() }
    }

    public func cache(for pid: Int32) -> ShadowPrefetchCache? {
        lock.withLock { caches[pid] }
    }

    public func cachedCrop(pid: Int32, windowId: UInt32) -> Data? {
        lock.withLock { caches[pid]?.cropsByWindow[windowId]?.jpeg }
    }

    public func clearCache(pid: Int32) {
        lock.withLock { _ = caches.removeValue(forKey: pid) }
    }

    private func isCancelled(_ signal: OperationSignal?) -> Bool {
        Task.isCancelled || (signal?.isRevoked == true)
    }

    private func runPass(pid: Int32, generation: UInt64, privacy: PrivacyPolicy, source: any ShadowPrefetchSource,
                         signal: OperationSignal?) async {
        guard store.isWatched(pid: pid), !store.isSuspended(pid: pid) else { return }

        var cache = lock.withLock { caches[pid] ?? ShadowPrefetchCache() }
        if privacy.disclosure == .structural {
            cache.cropsByWindow.removeAll()
        }
        cache.completedStages.removeAll()
        cache.wasCancelled = false

        func commit(_ cancelled: Bool = false) {
            var copy = cache
            copy.wasCancelled = cancelled
            if privacy.disclosure == .structural {
                copy.cropsByWindow.removeAll()
            }
            lock.withLock {
                // Reject obsolete commits from superseded passes, but allow the current pass to mark itself cancelled.
                guard passGenerations[pid] == generation else { return }
                if cancelled, var existing = caches[pid] {
                    existing.wasCancelled = true
                    if privacy.disclosure == .structural {
                        existing.cropsByWindow.removeAll()
                    }
                    caches[pid] = existing
                } else {
                    caches[pid] = copy
                }
            }
        }

        // Stage 1: WindowServer geometry & modal-layer reconciliation.
        if isCancelled(signal) || store.isSuspended(pid: pid) { commit(true); return }
        let t1 = DispatchTime.now().uptimeNanoseconds
        if let records = await source.fetchWindowGeometry(pid: pid) {
            if isCancelled(signal) || store.isSuspended(pid: pid) { commit(true); return }
            let interval = ObservedInterval(startHostTimeNs: t1, endHostTimeNs: DispatchTime.now().uptimeNanoseconds)
            _ = store.ingestWindowServer(records, pid: pid, interval: interval, isShadow: true)
            cache.completedStages.append(.windowGeometry)
        }

        // Stage 2: Dirty menus (skipped if source returns nil / nothing dirty).
        if isCancelled(signal) || store.isSuspended(pid: pid) { commit(true); return }
        if let menus = await source.fetchDirtyMenus(pid: pid) {
            if isCancelled(signal) || store.isSuspended(pid: pid) { commit(true); return }
            cache.menus = menus
            cache.menusUpdatedAt = Date()
            cache.completedStages.append(.dirtyMenus)
        }

        // Stages 3 & 4 touch pixels/Vision: skip entirely under `.structural` disclosure.
        guard privacy.disclosure == .full else {
            commit(false)
            return
        }

        // Stage 3: Low-AX Vision marks (only for windows with sparse accessibility trees).
        if isCancelled(signal) || store.isSuspended(pid: pid) { commit(true); return }
        if let graph = store.snapshot(for: pid) {
            let candidateWindows = graph.windowRecords.values
                .filter { $0.isOnScreen && !$0.isModalOrSheet }
                .sorted { $0.zOrder < $1.zOrder }
                .map(\.windowId)
            var fetchedMarks = false
            for wid in candidateWindows.prefix(2) {
                if isCancelled(signal) || store.isSuspended(pid: pid) { commit(true); return }
                let axCount = graph.entities.values.filter {
                    $0.source == .accessibility && $0.window?.windowId == wid && !$0.id.key.hasPrefix("win:")
                }.count
                guard axCount <= lowAXThreshold else { continue }
                let t3 = DispatchTime.now().uptimeNanoseconds
                if let marks = await source.fetchLowAXVisualMarks(pid: pid, windowId: wid) {
                    if isCancelled(signal) || store.isSuspended(pid: pid) { commit(true); return }
                    let interval = ObservedInterval(startHostTimeNs: t3, endHostTimeNs: DispatchTime.now().uptimeNanoseconds)
                    // Shadow marks are ingested with `isShadow: true` so suspended workflows reject them
                    // and `CallerView` refs are never altered.
                    _ = store.ingestVisualMarks(marks, pid: pid, windowId: wid, interval: interval, isShadow: true)
                    fetchedMarks = true
                }
            }
            if fetchedMarks { cache.completedStages.append(.lowAXVisualMarks) }
        }

        // Stage 4: Targeted high-res crops for dirty rects (bounded cache).
        if isCancelled(signal) || store.isSuspended(pid: pid) { commit(true); return }
        if let graph = store.snapshot(for: pid) {
            var fetchedCrop = false
            for (wid, rects) in graph.dirtyRectsByWindow where !rects.isEmpty {
                if isCancelled(signal) || store.isSuspended(pid: pid) { commit(true); return }
                let region = rects.dropFirst().reduce(rects[0]) { $0.union($1) }
                if let jpeg = await source.fetchHighResCrop(pid: pid, windowId: wid, normalizedRect: region) {
                    if isCancelled(signal) || store.isSuspended(pid: pid) { commit(true); return }
                    cache.cropsByWindow[wid] = (region, jpeg, Date())
                    if cache.cropsByWindow.count > maxCachedWindows,
                       let oldest = cache.cropsByWindow.min(by: { $0.value.capturedAt < $1.value.capturedAt })?.key {
                        cache.cropsByWindow.removeValue(forKey: oldest)
                    }
                    fetchedCrop = true
                }
            }
            if fetchedCrop { cache.completedStages.append(.highResCrop) }
        }

        commit(false)
    }
}
