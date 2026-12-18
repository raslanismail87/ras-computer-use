import Foundation

/// Unique identity for one running process incarnation (PID + optional bundle ID + start timestamp).
public struct AppIncarnation: Equatable, Hashable, Codable, Sendable {
    public var pid: Int32
    public var bundleId: String?
    public var startTimeUs: UInt64

    public init(pid: Int32, bundleId: String? = nil, startTimeUs: UInt64 = 0) {
        self.pid = pid
        self.bundleId = bundleId
        self.startTimeUs = startTimeUs
    }

    public init(app: AppRef, startTimeUs: UInt64 = 0) {
        self.init(pid: app.pid, bundleId: app.bundleId, startTimeUs: startTimeUs)
    }
}

/// Unique identity for one window incarnation plus its resize/DPI/reconfiguration epoch.
public struct WindowIncarnation: Equatable, Hashable, Codable, Sendable {
    public var windowId: UInt32
    public var app: AppIncarnation
    public var epoch: UInt64

    public init(windowId: UInt32, app: AppIncarnation, epoch: UInt64 = 0) {
        self.windowId = windowId
        self.app = app
        self.epoch = epoch
    }
}

/// Conservative capture/observation time interval in monotonic host-time nanoseconds (`end >= start`).
public struct ObservedInterval: Equatable, Hashable, Codable, Sendable {
    public var startHostTimeNs: UInt64
    public var endHostTimeNs: UInt64

    public init(startHostTimeNs: UInt64, endHostTimeNs: UInt64) {
        self.startHostTimeNs = startHostTimeNs
        self.endHostTimeNs = max(startHostTimeNs, endHostTimeNs)
    }

    public init(instantHostTimeNs: UInt64) {
        self.init(startHostTimeNs: instantHostTimeNs, endHostTimeNs: instantHostTimeNs)
    }

    public var durationNs: UInt64 { endHostTimeNs &- startHostTimeNs }

    public func ageNs(at nowHostTimeNs: UInt64) -> UInt64 {
        nowHostTimeNs >= endHostTimeNs ? (nowHostTimeNs &- endHostTimeNs) : 0
    }

    public func overlaps(_ other: ObservedInterval) -> Bool {
        startHostTimeNs <= other.endHostTimeNs && other.startHostTimeNs <= endHostTimeNs
    }
}

/// Distinct provenance kind for a scene-graph entity.
/// Overlapping geometry across different sources never merges their identities or privileges
/// (e.g., a visual mark never inherits an AX control's privileges).
public enum EvidenceSource: String, Equatable, Hashable, Codable, Sendable, CaseIterable {
    case accessibility
    case windowServer = "window_server"
    case ocr
    case visualMark = "visual_mark"
    case canvasRegion = "canvas_region"
    case interaction
}

/// Completeness of the read that produced an entity or snapshot.
public enum EvidenceCoverage: String, Equatable, Hashable, Codable, Sendable {
    case complete
    case partial
    case truncated
    case unanswered

    public var provesAbsence: Bool { self == .complete }
}

/// Freshness state of a scene-graph entity or region.
public enum EvidenceFreshness: Equatable, Hashable, Codable, Sendable {
    case fresh
    case stale(String)
    case invalidated(String)
    case unobserved(String)

    public var isFresh: Bool { self == .fresh }
}

/// Health of the underlying ScreenCaptureKit monitoring stream for a window.
public enum StreamHealth: Equatable, Hashable, Codable, Sendable {
    case none
    case healthy(instanceId: UInt64, epoch: UInt64)
    case reconfiguring(instanceId: UInt64)
    case degraded(String)
    case stopped(String)

    public var isHealthy: Bool {
        if case .healthy = self { return true }
        return false
    }

    public var instanceId: UInt64? {
        switch self {
        case .healthy(let id, _), .reconfiguring(let id): return id
        default: return nil
        }
    }

    public var epoch: UInt64? {
        if case .healthy(_, let e) = self { return e }
        return nil
    }
}

/// Stable identifier scoped by evidence source so distinct modalities cannot collide.
public struct SceneEntityID: Equatable, Hashable, Codable, Sendable, CustomStringConvertible {
    public var source: EvidenceSource
    public var app: AppIncarnation
    public var windowId: UInt32?
    public var key: String

    public init(source: EvidenceSource, app: AppIncarnation, windowId: UInt32?, key: String) {
        self.source = source
        self.app = app
        self.windowId = windowId
        self.key = key
    }

    public var description: String {
        "\(source.rawValue):\(app.pid):\(windowId.map(String.init) ?? "-"):\(key)"
    }
}

/// One provenance-tagged node inside `AppSceneGraph`.
public struct SceneEntity: Equatable, Hashable, Codable, Sendable {
    public var id: SceneEntityID
    public var app: AppIncarnation
    public var window: WindowIncarnation?
    public var geometryGen: UInt64
    public var axGen: UInt64
    public var streamInstance: UInt64?
    public var streamEpoch: UInt64?
    public var observed: ObservedInterval
    public var source: EvidenceSource
    public var coverage: EvidenceCoverage
    public var freshness: EvidenceFreshness
    public var confidence: Double
    public var frame: ScreenRect?
    public var role: String?
    public var label: String?
    public var value: String?
    public var enabled: Bool?
    public var focused: Bool?
    public var ref: String?
    public var isModalOrSheet: Bool

    public init(id: SceneEntityID, app: AppIncarnation, window: WindowIncarnation? = nil,
                geometryGen: UInt64 = 0, axGen: UInt64 = 0,
                streamInstance: UInt64? = nil, streamEpoch: UInt64? = nil,
                observed: ObservedInterval, source: EvidenceSource,
                coverage: EvidenceCoverage = .complete, freshness: EvidenceFreshness = .fresh,
                confidence: Double = 1.0, frame: ScreenRect? = nil,
                role: String? = nil, label: String? = nil, value: String? = nil,
                enabled: Bool? = nil, focused: Bool? = nil, ref: String? = nil,
                isModalOrSheet: Bool = false) {
        self.id = id
        self.app = app
        self.window = window
        self.geometryGen = geometryGen
        self.axGen = axGen
        self.streamInstance = streamInstance
        self.streamEpoch = streamEpoch
        self.observed = observed
        self.source = source
        self.coverage = coverage
        self.freshness = freshness
        self.confidence = max(0.0, min(1.0, confidence))
        self.frame = frame
        self.role = role
        self.label = label
        self.value = value
        self.enabled = enabled
        self.focused = focused
        self.ref = ref
        self.isModalOrSheet = isModalOrSheet
    }
}

/// WindowServer-sourced window geometry and layering record (kept distinct from accessibility records).
public struct WindowRecord: Equatable, Hashable, Codable, Sendable {
    public var windowId: UInt32
    public var title: String?
    public var frame: ScreenRect
    public var layer: Int
    public var isOnScreen: Bool
    /// True when WindowServer reports a modal sheet/dialog/alert layer above standard document windows.
    public var isModalOrSheet: Bool
    /// Front-to-back z-order index (0 is frontmost).
    public var zOrder: Int

    public init(windowId: UInt32, title: String? = nil, frame: ScreenRect, layer: Int = 0,
                isOnScreen: Bool = true, isModalOrSheet: Bool = false, zOrder: Int = 0) {
        self.windowId = windowId
        self.title = title
        self.frame = frame
        self.layer = layer
        self.isOnScreen = isOnScreen
        self.isModalOrSheet = isModalOrSheet
        self.zOrder = zOrder
    }
}

/// Contradiction between distinct evidence sources that blocks input delivery until reconciled.
public enum SceneConflict: Error, Equatable, Hashable, Codable, Sendable, CustomStringConvertible {
    case modalSheetBlockingAX(windowId: UInt32, sheetWindowId: UInt32, axRef: String)
    case missingFromWindowServer(windowId: UInt32)
    case geometryDivergence(entityId: SceneEntityID, axFrame: ScreenRect, wsFrame: ScreenRect, deltaPt: Double)
    case streamInvalidated(windowId: UInt32, reason: String)
    case entityNotFound(ref: String)
    case entityStale(ref: String, reason: String)

    public var description: String {
        switch self {
        case .modalSheetBlockingAX(let wid, let sheet, let ref):
            return "WindowServer sheet \(sheet) blocks AX element \(ref) in window \(wid)"
        case .missingFromWindowServer(let wid):
            return "window \(wid) is listed by AX but absent from WindowServer"
        case .geometryDivergence(let id, _, _, let delta):
            return "AX and WindowServer geometry diverge by \(String(format: "%.1f", delta)) pt for \(id)"
        case .streamInvalidated(let wid, let reason):
            return "capture stream for window \(wid) invalidated: \(reason)"
        case .entityNotFound(let ref):
            return "ref \(ref) is not present in the live scene graph"
        case .entityStale(let ref, let reason):
            return "ref \(ref) is not fresh: \(reason)"
        }
    }
}

/// Incremental delta emitted whenever `SceneGraphStore` ingests new observations.
public struct SceneDiff: Equatable, Sendable {
    public var fromGeneration: UInt64
    public var toGeneration: UInt64
    public var added: [SceneEntityID]
    public var updated: [SceneEntityID]
    public var removed: [SceneEntityID]
    public var dirtyRects: [ScreenRect]
    public var conflicts: [SceneConflict]

    public init(fromGeneration: UInt64, toGeneration: UInt64,
                added: [SceneEntityID] = [], updated: [SceneEntityID] = [], removed: [SceneEntityID] = [],
                dirtyRects: [ScreenRect] = [], conflicts: [SceneConflict] = []) {
        self.fromGeneration = fromGeneration
        self.toGeneration = toGeneration
        self.added = added
        self.updated = updated
        self.removed = removed
        self.dirtyRects = dirtyRects
        self.conflicts = conflicts
    }

    public var isEmpty: Bool {
        added.isEmpty && updated.isEmpty && removed.isEmpty && dirtyRects.isEmpty
    }
}

/// Immutable value-type snapshot of one watched app's live scene graph.
public struct AppSceneGraph: Equatable, Sendable {
    public var app: AppIncarnation
    public var generation: UInt64
    public var geometryGen: UInt64
    public var axGen: UInt64
    public var entities: [SceneEntityID: SceneEntity]
    public var windowRecords: [UInt32: WindowRecord]
    public var streamHealth: [UInt32: StreamHealth]
    public var dirtyRectsByWindow: [UInt32: [ScreenRect]]
    public var conflicts: [SceneConflict]
    public var suspendedReason: String?

    public init(app: AppIncarnation) {
        self.app = app
        self.generation = 0
        self.geometryGen = 0
        self.axGen = 0
        self.entities = [:]
        self.windowRecords = [:]
        self.streamHealth = [:]
        self.dirtyRectsByWindow = [:]
        self.conflicts = []
        self.suspendedReason = nil
    }

    public var isSuspended: Bool { suspendedReason != nil }

    /// Looks up an entity by its compact alias (`e#`, `w#`, `m#`), preferring accessibility only when
    /// the alias itself came from AX (never upgrading a visual mark to AX).
    public func entity(forRef ref: String) -> SceneEntity? {
        entities.values.first { $0.ref == ref }
    }

    /// Returns all entities whose frame intersects `rect`, across all distinct evidence sources.
    public func entities(intersecting rect: ScreenRect, source: EvidenceSource? = nil) -> [SceneEntity] {
        entities.values.filter { e in
            if let source, e.source != source { return false }
            guard let f = e.frame else { return false }
            return f.intersection(rect) != nil
        }
    }
}

/// Demand-driven, thread-safe live scene graph store keyed by process ID.
/// Unwatched apps occupy zero entries and trigger zero work.
public final class SceneGraphStore: @unchecked Sendable {
    /// Maximum tolerated frame divergence (pt) between an AX window frame and WindowServer bounds.
    public static let maxGeometryDivergencePt: Double = 8.0

    private let lock = NSLock()
    private var graphs: [Int32: AppSceneGraph] = [:]

    public init() {}

    public func isWatched(pid: Int32) -> Bool {
        lock.withLock { graphs[pid] != nil }
    }

    public var watchedPIDs: Set<Int32> {
        lock.withLock { Set(graphs.keys) }
    }

    @discardableResult
    public func watch(_ app: AppIncarnation) -> AppSceneGraph {
        lock.withLock {
            if let existing = graphs[app.pid], existing.app == app { return existing }
            let fresh = AppSceneGraph(app: app)
            graphs[app.pid] = fresh
            return fresh
        }
    }

    public func unwatch(pid: Int32) {
        lock.withLock { _ = graphs.removeValue(forKey: pid) }
    }

    /// Suspends background/shadow ingestion for sensitive workflows (e.g., password dialogs or 2FA).
    public func suspend(pid: Int32, reason: String) {
        lock.withLock {
            guard var g = graphs[pid] else { return }
            g.suspendedReason = reason
            graphs[pid] = g
        }
    }

    public func resume(pid: Int32) {
        lock.withLock {
            guard var g = graphs[pid] else { return }
            g.suspendedReason = nil
            graphs[pid] = g
        }
    }

    public func isSuspended(pid: Int32) -> Bool {
        lock.withLock { graphs[pid]?.isSuspended ?? false }
    }

    public func generation(for pid: Int32) -> UInt64 {
        lock.withLock { graphs[pid]?.generation ?? 0 }
    }

    public func snapshot(for pid: Int32) -> AppSceneGraph? {
        lock.withLock { graphs[pid] }
    }

    public func conflicts(for pid: Int32) -> [SceneConflict] {
        lock.withLock { graphs[pid]?.conflicts ?? [] }
    }

    /// Ingests an accessibility `Snapshot` into a watched app's graph (auto-watches only when `autoWatch` is true).
    /// Returns `nil` when unwatched (and `autoWatch == false`) or when `isShadow && suspended`.
    @discardableResult
    public func ingestSnapshot(_ snapshot: Snapshot, interval: ObservedInterval,
                               axGen: UInt64? = nil, stream: StreamHealth = .none,
                               startTimeUs: UInt64 = 0, autoWatch: Bool = true,
                               isShadow: Bool = false) -> SceneDiff? {
        let app = AppIncarnation(app: snapshot.app, startTimeUs: startTimeUs)
        return lock.withLock {
            var g: AppSceneGraph
            if let existing = graphs[app.pid], existing.app == app {
                g = existing
            } else {
                guard autoWatch else { return nil }
                g = AppSceneGraph(app: app)
            }
            if isShadow, g.isSuspended { return nil }

            if let axGen, axGen < g.axGen { return nil }
            let fromGen = g.generation
            let nextAXGen = axGen ?? (g.axGen + 1)
            g.axGen = nextAXGen
            let coverage: EvidenceCoverage = snapshot.unanswered ? .unanswered
                : (snapshot.truncated ? .truncated : .complete)

            var nextAX: [SceneEntityID: SceneEntity] = [:]
            var winByRef: [String: WindowInfo] = [:]
            for w in snapshot.windows {
                winByRef[w.ref] = w
                let wid = w.windowId
                let wInc = wid.map { WindowIncarnation(windowId: $0, app: g.app, epoch: stream.epoch ?? 0) }
                let id = SceneEntityID(source: .accessibility, app: g.app, windowId: wid, key: "win:\(w.ref)")
                nextAX[id] = SceneEntity(
                    id: id, app: g.app, window: wInc, geometryGen: g.geometryGen, axGen: g.axGen,
                    streamInstance: stream.instanceId, streamEpoch: stream.epoch,
                    observed: interval, source: .accessibility, coverage: coverage, freshness: .fresh,
                    confidence: 1.0, frame: w.frame, role: w.role, label: w.title, value: nil,
                    enabled: true, focused: w.isFocused, ref: w.ref,
                    isModalOrSheet: w.role == "AXSheet" || w.subrole == "AXDialog"
                )
            }
            for el in snapshot.elements {
                let wid = el.windowRef.flatMap { winByRef[$0]?.windowId }
                let wInc = wid.map { WindowIncarnation(windowId: $0, app: g.app, epoch: stream.epoch ?? 0) }
                let id = SceneEntityID(source: .accessibility, app: g.app, windowId: wid, key: "el:\(el.ref)")
                nextAX[id] = SceneEntity(
                    id: id, app: g.app, window: wInc, geometryGen: g.geometryGen, axGen: g.axGen,
                    streamInstance: stream.instanceId, streamEpoch: stream.epoch,
                    observed: interval, source: .accessibility, coverage: coverage, freshness: .fresh,
                    confidence: 1.0, frame: el.frame, role: el.role, label: el.label, value: el.value,
                    enabled: el.enabled, focused: el.focused, ref: el.ref,
                    isModalOrSheet: el.role == "AXSheet" || el.role == "AXDialog"
                )
            }

            // Preserve non-AX entities; only remove absent AX entities when the snapshot proves absence.
            var added: [SceneEntityID] = []
            var updated: [SceneEntityID] = []
            var removed: [SceneEntityID] = []

            let oldAX = g.entities.filter { $0.value.source == .accessibility }
            for (id, entity) in nextAX {
                if let prev = oldAX[id] {
                    if prev.frame != entity.frame || prev.value != entity.value || prev.enabled != entity.enabled
                        || prev.label != entity.label || prev.focused != entity.focused {
                        updated.append(id)
                    }
                } else {
                    added.append(id)
                }
                g.entities[id] = entity
            }
            let walkedWindowIds = Set(snapshot.windows.filter(\.walked).compactMap(\.windowId))
            let hasWalkedFlag = !walkedWindowIds.isEmpty
            if coverage.provesAbsence {
                for (id, var prev) in oldAX where nextAX[id] == nil {
                    let isWindowEntity = id.key.hasPrefix("win:")
                    let inWalkedWindow: Bool = {
                        if isWindowEntity { return true }
                        // Zero walked windows (e.g. windows-only snapshot) means zero element-absence coverage (R2-32).
                        guard hasWalkedFlag else { return false }
                        guard let wid = id.windowId else { return true }
                        return walkedWindowIds.contains(wid)
                    }()
                    if inWalkedWindow {
                        g.entities.removeValue(forKey: id)
                        removed.append(id)
                    } else {
                        prev.freshness = .stale("window was not walked in this snapshot")
                        g.entities[id] = prev
                    }
                }
            } else {
                // Mark prior unseen AX entities stale instead of claiming they vanished.
                for (id, var prev) in oldAX where nextAX[id] == nil {
                    prev.freshness = .stale("not present in \(coverage.rawValue) snapshot")
                    g.entities[id] = prev
                }
            }

            g.generation += 1
            g.conflicts = Self.detectConflicts(in: g)
            graphs[app.pid] = g
            return SceneDiff(fromGeneration: fromGen, toGeneration: g.generation,
                             added: added, updated: updated, removed: removed, conflicts: g.conflicts)
        }
    }

    /// Ingests WindowServer records (distinct from AX) and recomputes AX-vs-WindowServer conflicts.
    @discardableResult
    public func ingestWindowServer(_ records: [WindowRecord], pid: Int32, interval: ObservedInterval,
                                   geometryGen: UInt64? = nil, isShadow: Bool = false) -> SceneDiff? {
        lock.withLock {
            guard var g = graphs[pid] else { return nil }
            if isShadow, g.isSuspended { return nil }
            let fromGen = g.generation
            g.geometryGen = max(g.geometryGen, geometryGen ?? (g.geometryGen + 1))

            var nextWS: [SceneEntityID: SceneEntity] = [:]
            var nextMap: [UInt32: WindowRecord] = [:]
            for rec in records {
                nextMap[rec.windowId] = rec
                let id = SceneEntityID(source: .windowServer, app: g.app, windowId: rec.windowId, key: "ws:\(rec.windowId)")
                let wInc = WindowIncarnation(windowId: rec.windowId, app: g.app, epoch: 0)
                nextWS[id] = SceneEntity(
                    id: id, app: g.app, window: wInc, geometryGen: g.geometryGen, axGen: g.axGen,
                    observed: interval, source: .windowServer, coverage: .complete, freshness: .fresh,
                    confidence: 1.0, frame: rec.frame, role: rec.isModalOrSheet ? "WSSheet" : "WSWindow",
                    label: rec.title, enabled: rec.isOnScreen, focused: nil, ref: nil,
                    isModalOrSheet: rec.isModalOrSheet
                )
            }

            var added: [SceneEntityID] = []
            var updated: [SceneEntityID] = []
            var removed: [SceneEntityID] = []
            let oldWS = g.entities.filter { $0.value.source == .windowServer }
            for (id, entity) in nextWS {
                if let prev = oldWS[id] {
                    if prev.frame != entity.frame || prev.isModalOrSheet != entity.isModalOrSheet || prev.enabled != entity.enabled {
                        updated.append(id)
                    }
                } else {
                    added.append(id)
                }
                g.entities[id] = entity
            }
            for id in oldWS.keys where nextWS[id] == nil {
                g.entities.removeValue(forKey: id)
                removed.append(id)
            }

            g.windowRecords = nextMap
            g.generation += 1
            g.conflicts = Self.detectConflicts(in: g)
            graphs[pid] = g
            return SceneDiff(fromGeneration: fromGen, toGeneration: g.generation,
                             added: added, updated: updated, removed: removed, conflicts: g.conflicts)
        }
    }

    /// Ingests visual marks (`m#`) under `.visualMark` source (never merging with AX entities).
    @discardableResult
    public func ingestVisualMarks(_ marks: [VisualMark], pid: Int32, windowId: UInt32?,
                                  interval: ObservedInterval, stream: StreamHealth = .none,
                                  isShadow: Bool = false) -> SceneDiff? {
        lock.withLock {
            guard var g = graphs[pid] else { return nil }
            if isShadow, g.isSuspended { return nil }
            let fromGen = g.generation
            let wInc = windowId.map { WindowIncarnation(windowId: $0, app: g.app, epoch: stream.epoch ?? 0) }
            var added: [SceneEntityID] = []
            var updated: [SceneEntityID] = []

            for mark in marks {
                let id = SceneEntityID(source: .visualMark, app: g.app, windowId: mark.windowId ?? windowId, key: "mark:\(mark.ref)")
                let wf = mark.windowFrame
                let nr = mark.normalizedRect
                let absFrame = ScreenRect(x: wf.x + nr.x * wf.width, y: wf.y + nr.y * wf.height,
                                          width: nr.width * wf.width, height: nr.height * wf.height)
                let entity = SceneEntity(
                    id: id, app: g.app, window: wInc, geometryGen: g.geometryGen, axGen: g.axGen,
                    streamInstance: mark.streamInstanceId ?? stream.instanceId,
                    streamEpoch: mark.observedEpoch ?? stream.epoch,
                    observed: interval, source: .visualMark, coverage: .partial, freshness: .fresh,
                    confidence: 0.85, frame: absFrame, role: "VisualMark", label: mark.ocrText,
                    enabled: nil, focused: nil, ref: mark.ref, isModalOrSheet: false
                )
                if g.entities[id] == nil { added.append(id) } else { updated.append(id) }
                g.entities[id] = entity
            }
            if let windowId { g.streamHealth[windowId] = stream }
            g.generation += 1
            graphs[pid] = g
            return SceneDiff(fromGeneration: fromGen, toGeneration: g.generation,
                             added: added, updated: updated, conflicts: g.conflicts)
        }
    }

    /// Ingests OCR text boxes under `.ocr` source (distinct from AX text and visual marks).
    @discardableResult
    public func ingestOCR(_ boxes: [TextBox], pid: Int32, windowId: UInt32?,
                          interval: ObservedInterval, isShadow: Bool = false) -> SceneDiff? {
        lock.withLock {
            guard var g = graphs[pid] else { return nil }
            if isShadow, g.isSuspended { return nil }
            let fromGen = g.generation
            let wInc = windowId.map { WindowIncarnation(windowId: $0, app: g.app, epoch: 0) }
            var added: [SceneEntityID] = []
            for (idx, box) in boxes.enumerated() {
                let id = SceneEntityID(source: .ocr, app: g.app, windowId: windowId,
                                       key: "ocr:\(idx):\(Int(box.frame.x)):\(Int(box.frame.y))")
                let entity = SceneEntity(
                    id: id, app: g.app, window: wInc, geometryGen: g.geometryGen, axGen: g.axGen,
                    observed: interval, source: .ocr, coverage: .partial, freshness: .fresh,
                    confidence: Double(box.confidence), frame: box.frame, role: "OCRText",
                    label: box.text, value: box.text, enabled: nil, focused: nil, ref: nil
                )
                if g.entities[id] == nil { added.append(id) }
                g.entities[id] = entity
            }
            g.generation += 1
            graphs[pid] = g
            return SceneDiff(fromGeneration: fromGen, toGeneration: g.generation, added: added, conflicts: g.conflicts)
        }
    }

    /// Records incremental SCK dirty rects and stream health without rewriting caller-visible refs.
    public func ingestDirtyRects(_ rects: [ScreenRect], pid: Int32, windowId: UInt32, stream: StreamHealth) {
        lock.withLock {
            guard var g = graphs[pid] else { return }
            g.streamHealth[windowId] = stream
            if !rects.isEmpty {
                var list = g.dirtyRectsByWindow[windowId] ?? []
                list.append(contentsOf: rects)
                if list.count > 64 { list.removeFirst(list.count - 64) }
                g.dirtyRectsByWindow[windowId] = list
            }
            g.generation += 1
            g.conflicts = Self.detectConflicts(in: g)
            graphs[pid] = g
        }
    }

    /// Verifies that delivering input to `ref` does not contradict current WindowServer or stream evidence.
    public func canDeliver(toRef ref: String, pid: Int32) -> Result<SceneEntity, SceneConflict> {
        lock.withLock {
            guard let g = graphs[pid], let entity = g.entity(forRef: ref) else {
                return .failure(.entityNotFound(ref: ref))
            }
            if !entity.freshness.isFresh {
                return .failure(.entityStale(ref: ref, reason: "\(entity.freshness)"))
            }
            for conflict in g.conflicts {
                switch conflict {
                case .modalSheetBlockingAX(let wid, _, let axRef) where axRef == ref || entity.window?.windowId == wid:
                    if entity.source == .accessibility && !entity.isModalOrSheet {
                        return .failure(conflict)
                    }
                case .missingFromWindowServer(let wid) where entity.window?.windowId == wid:
                    return .failure(conflict)
                case .geometryDivergence(let id, _, _, _) where id == entity.id || (entity.window?.windowId == id.windowId && id.key.hasPrefix("win:")):
                    return .failure(conflict)
                case .streamInvalidated(let wid, _) where entity.window?.windowId == wid && entity.source == .visualMark:
                    return .failure(conflict)
                default:
                    break
                }
            }
            return .success(entity)
        }
    }

    private static func detectConflicts(in g: AppSceneGraph) -> [SceneConflict] {
        var out: [SceneConflict] = []
        let ws = g.windowRecords
        if !ws.isEmpty {
            let axWindows = g.entities.values.filter { $0.source == .accessibility && $0.id.key.hasPrefix("win:") }
            let axModalWindowIds = Set(g.entities.values.compactMap { e -> UInt32? in
                guard e.source == .accessibility && e.isModalOrSheet else { return nil }
                return e.window?.windowId
            })
            let wsSheets = ws.values.filter { $0.isOnScreen && $0.isModalOrSheet }

            for aw in axWindows {
                guard let wid = aw.window?.windowId else { continue }
                guard let rec = ws[wid] else {
                    out.append(.missingFromWindowServer(windowId: wid))
                    continue
                }
                if let af = aw.frame {
                    let dx = abs(af.x - rec.frame.x)
                    let dy = abs(af.y - rec.frame.y)
                    let dw = abs(af.width - rec.frame.width)
                    let dh = abs(af.height - rec.frame.height)
                    let delta = max(max(dx, dy), max(dw, dh))
                    if delta > maxGeometryDivergencePt {
                        out.append(.geometryDivergence(entityId: aw.id, axFrame: af, wsFrame: rec.frame, deltaPt: delta))
                    }
                }
            }

            // If WindowServer reports a visible modal sheet that AX does not know about for that window/sheet,
            // every enabled AX control on a lower z-order overlapping window is conflicted (P2-07).
            if !wsSheets.isEmpty {
                let enabledAX = g.entities.values.filter {
                    $0.source == .accessibility && !$0.id.key.hasPrefix("win:") && !$0.isModalOrSheet && $0.enabled == true
                }
                for sheet in wsSheets where !axModalWindowIds.contains(sheet.windowId) {
                    for el in enabledAX {
                        guard let wid = el.window?.windowId, let ref = el.ref else { continue }
                        if let parentRec = ws[wid], parentRec.windowId != sheet.windowId,
                           !axModalWindowIds.contains(parentRec.windowId),
                           parentRec.zOrder > sheet.zOrder || sheet.layer > parentRec.layer,
                           parentRec.frame.intersection(sheet.frame) != nil {
                            out.append(.modalSheetBlockingAX(windowId: wid, sheetWindowId: sheet.windowId, axRef: ref))
                        }
                    }
                }
            }
        }

        for (wid, health) in g.streamHealth {
            if case .stopped(let reason) = health {
                out.append(.streamInvalidated(windowId: wid, reason: reason))
            }
        }
        return out
    }
}
