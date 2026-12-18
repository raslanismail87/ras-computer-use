import CoreGraphics
import Foundation
import RCUCore
@preconcurrency import ScreenCaptureKit

/// Tracks live `Stage` overlay window IDs (`CGWindowID`) and active display-level `SCStream`s so `Stage` panels can
/// be excluded from ScreenCaptureKit captures and watches via `SCContentFilter(display:excludingWindows:)` instead of
/// the deprecated `NSWindow.SharingType.none`.
///
/// Handshake contract:
/// 1. `Stage` creates its panels **hidden** (`orderOut`).
/// 2. `Stage` publishes their `CGWindowID`s via `setExcludedWindowIDs(_:)` and awaits `syncActiveStreams()`.
/// 3. Active display-level streams update their `SCContentFilter` asynchronously and discard transitional frames.
/// 4. Only after `syncActiveStreams()` finishes does `Stage` order its panels visible.
public final class StageExclusionRegistry: @unchecked Sendable {
    public static let shared = StageExclusionRegistry()

    /// Returns `true` when the stream successfully applied the updated exclusion filter and rebaselined.
    public typealias StreamUpdater = @Sendable (_ excluded: [SCWindow], _ generation: UInt64) async -> Bool

    private let lock = NSLock()
    private var _excluded: Set<CGWindowID> = []
    /// Auxiliary non-Stage overlay IDs (e.g. `HUDController`'s floating panel) preserved across `setExcludedWindowIDs`.
    private var _auxiliary: Set<CGWindowID> = []
    private var _generation: UInt64 = 0
    private var streams: [UUID: StreamUpdater] = [:]

    public init() {}

    public var excludedWindowIDs: Set<CGWindowID> {
        lock.withLock { _excluded.union(_auxiliary) }
    }

    public var generation: UInt64 {
        lock.withLock { _generation }
    }

    /// Reads the current excluded window IDs and monotonically increasing generation atomically (R3-11).
    public func snapshot() -> (ids: Set<CGWindowID>, generation: UInt64) {
        lock.withLock { (_excluded.union(_auxiliary), _generation) }
    }

    public func isExcluded(_ windowId: CGWindowID) -> Bool {
        lock.withLock { _excluded.contains(windowId) || _auxiliary.contains(windowId) }
    }

    /// Adds or removes an auxiliary window ID (such as the floating `Opt+Space` HUD) without disturbing `Stage`'s set.
    @discardableResult
    public func setAuxiliaryExcluded(_ windowId: CGWindowID, excluded: Bool) -> (generation: UInt64, changed: Bool) {
        let result: (UInt64, Bool) = lock.withLock {
            let changed: Bool
            if excluded {
                changed = _auxiliary.insert(windowId).inserted
            } else {
                changed = _auxiliary.remove(windowId) != nil
            }
            if changed { _generation &+= 1 }
            return (_generation, changed)
        }
        if result.1 {
            ShareableContentCache.shared.invalidate()
        }
        return result
    }

    /// Replaces the tracked `Stage` window ID set, incrementing `generation` when changed.
    /// Returns the new generation and whether the set changed.
    @discardableResult
    public func setExcludedWindowIDs(_ ids: Set<CGWindowID>) -> (generation: UInt64, changed: Bool) {
        let result: (UInt64, Bool) = lock.withLock {
            guard ids != _excluded else { return (_generation, false) }
            _excluded = ids
            _generation &+= 1
            return (_generation, true)
        }
        if result.1 {
            ShareableContentCache.shared.invalidate()
        }
        return result
    }

    /// Atomically registers a display-level stream updater and returns the current excluded window IDs and generation.
    @discardableResult
    public func registerStreamWithSnapshot(_ updater: @escaping StreamUpdater) -> (token: UUID, excludedIDs: Set<CGWindowID>, generation: UInt64) {
        let id = UUID()
        return lock.withLock {
            streams[id] = updater
            return (id, _excluded.union(_auxiliary), _generation)
        }
    }

    @discardableResult
    public func registerStream(_ updater: @escaping StreamUpdater) -> UUID {
        registerStreamWithSnapshot(updater).token
    }

    public func unregisterStream(_ id: UUID?) {
        guard let id else { return }
        _ = lock.withLock { streams.removeValue(forKey: id) }
    }

    /// Resolves current `SCWindow`s matching `excludedWindowIDs` (`[]` when none are registered, `nil` on lookup failure
    /// or partial resolution so callers fail closed instead of dropping any exclusion — R2-15).
    func excludedSCWindows(from content: SCShareableContent? = nil, for requestedIDs: Set<CGWindowID>? = nil) async -> [SCWindow]? {
        let ids = requestedIDs ?? excludedWindowIDs
        guard !ids.isEmpty else { return [] }
        if let content {
            let matched = content.windows.filter { ids.contains($0.windowID) }
            return matched.count == ids.count ? matched : nil
        }
        guard let fresh = try? await ShareableContentCache.shared.current(forceRefresh: true) else { return nil }
        let matched = fresh.windows.filter { ids.contains($0.windowID) }
        return matched.count == ids.count ? matched : nil
    }

    /// Awaits `updateContentFilter` on every registered display-level `SCStream` with the current excluded windows.
    /// Returns `true` only when exclusion resolution succeeded, every stream acknowledged, and no newer generation
    /// superseded the sync. Must return `true` before `Stage` or `HUD` orders newly created overlay panels visible.
    @discardableResult
    public func syncActiveStreams() async -> Bool {
        let (updaters, gen, ids) = lock.withLock {
            (Array(streams.values), _generation, _excluded.union(_auxiliary))
        }
        guard !updaters.isEmpty else { return true }
        let excluded: [SCWindow]
        if ids.isEmpty {
            excluded = []
        } else {
            guard let resolved = await excludedSCWindows(for: ids) else { return false }
            excluded = resolved
        }
        var allOK = true
        for updater in updaters {
            let ok = await updater(excluded, gen)
            if !ok { allOK = false }
        }
        let currentGen = lock.withLock { _generation }
        return allOK && currentGen == gen
    }
}
