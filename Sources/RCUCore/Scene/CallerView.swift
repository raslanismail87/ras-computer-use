import Foundation

/// Failure returned when resolving a caller-supplied compact alias (`e#`, `w#`, `m#`) against a `CallerView`.
public enum CallerViewError: Error, Equatable, Sendable, CustomStringConvertible {
    case noViewDisclosed
    case expired(viewId: UInt64)
    case unknownRef(String)
    case wrongApp(expectedPid: Int32, actualPid: Int32)

    public var description: String {
        switch self {
        case .noViewDisclosed: return "no observation has been disclosed for this app yet"
        case .expired(let id): return "caller view \(id) has expired; run look again"
        case .unknownRef(let ref): return "ref \(ref) was not disclosed in the caller's latest view"
        case .wrongApp(let e, let a): return "ref belongs to pid \(e), not \(a)"
        }
    }
}

/// Immutable snapshot of what a caller was disclosed at one moment.
/// Compact aliases (`e#`, `w#`, `m#`, `r#`) are bound here; later updates to `SceneGraphStore` or shadow prefetch
/// never silently shift them.
public struct CallerView: Sendable {
    public let id: UInt64
    public let app: AppIncarnation
    public let graphGeneration: UInt64
    public let disclosedAt: Date
    public let expiresAt: Date?
    public let refs: [String: SceneEntity]
    public let snapshot: Snapshot
    public let marks: [String: VisualMark]
    public let options: SnapshotOptions
    public let canvas: CanvasFrame?
    public let disclosure: DisclosurePolicy

    public init(id: UInt64, app: AppIncarnation, graphGeneration: UInt64, disclosedAt: Date,
                expiresAt: Date? = nil, refs: [String: SceneEntity], snapshot: Snapshot,
                marks: [String: VisualMark] = [:], options: SnapshotOptions = SnapshotOptions(),
                canvas: CanvasFrame? = nil, disclosure: DisclosurePolicy = .full) {
        self.id = id
        self.app = app
        self.graphGeneration = graphGeneration
        self.disclosedAt = disclosedAt
        self.expiresAt = expiresAt
        self.refs = refs
        self.snapshot = snapshot
        self.marks = marks
        self.options = options
        self.canvas = canvas
        self.disclosure = disclosure
    }

    public func isExpired(at now: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        return now >= expiresAt
    }

    public func resolve(_ ref: String, now: Date = Date()) -> Result<SceneEntity, CallerViewError> {
        if isExpired(at: now) { return .failure(.expired(viewId: id)) }
        guard let entity = refs[ref] else { return .failure(.unknownRef(ref)) }
        return .success(entity)
    }
}

/// Per-session registry of immutable `CallerView`s.
/// Keeps caller-visible refs strictly isolated from live/shadow `SceneGraphStore` churn.
public final class CallerViewRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var nextId: UInt64 = 1
    private var latestByPid: [Int32: CallerView] = [:]
    private var viewsById: [UInt64: CallerView] = [:]
    private let maxRetained: Int

    public init(maxRetained: Int = 32) {
        self.maxRetained = max(1, maxRetained)
    }

    /// Captures and freezes a new `CallerView` from the current `SceneGraphStore` (or `snapshot` directly if unwatched).
    @discardableResult
    public func publish(from store: SceneGraphStore? = nil, snapshot: Snapshot,
                        disclosedRefs: Set<String>, marks: [String: VisualMark] = [:],
                        options: SnapshotOptions = SnapshotOptions(), canvas: CanvasFrame? = nil,
                        disclosure: DisclosurePolicy = .full, ttlSeconds: TimeInterval? = nil,
                        now: Date = Date()) -> CallerView {
        let graph = store?.snapshot(for: snapshot.app.pid)
        let appInc = graph?.app ?? AppIncarnation(app: snapshot.app)
        let gen = graph?.generation ?? 0

        var bound: [String: SceneEntity] = [:]
        bound.reserveCapacity(disclosedRefs.count)
        let interval = ObservedInterval(instantHostTimeNs: DispatchTime.now().uptimeNanoseconds)
        let coverage: EvidenceCoverage = snapshot.unanswered ? .unanswered
            : (snapshot.truncated ? .truncated : .complete)
        let winByRef = Dictionary(snapshot.windows.map { ($0.ref, $0) }, uniquingKeysWith: { a, _ in a })

        // Freeze bindings directly from the exact rendered `snapshot` rather than reading live `store` entities
        // that a concurrent shadow prefetch may have replaced between rendering and publication (P2-07).
        for ref in disclosedRefs {
            if let w = winByRef[ref] {
                let id = SceneEntityID(source: .accessibility, app: appInc, windowId: w.windowId, key: "win:\(w.ref)")
                let wInc = w.windowId.map { WindowIncarnation(windowId: $0, app: appInc) }
                bound[ref] = SceneEntity(id: id, app: appInc, window: wInc, observed: interval,
                                         source: .accessibility, coverage: coverage, frame: w.frame,
                                         role: w.role, label: w.title, enabled: true, focused: w.isFocused, ref: ref)
            } else if let el = snapshot.element(ref) {
                let wid = el.windowRef.flatMap { winByRef[$0]?.windowId }
                let id = SceneEntityID(source: .accessibility, app: appInc, windowId: wid, key: "el:\(el.ref)")
                let wInc = wid.map { WindowIncarnation(windowId: $0, app: appInc) }
                bound[ref] = SceneEntity(id: id, app: appInc, window: wInc, observed: interval,
                                         source: .accessibility, coverage: coverage, frame: el.frame,
                                         role: el.role, label: el.label, value: el.value, enabled: el.enabled,
                                         focused: el.focused, ref: ref)
            } else if let mark = marks[ref] {
                let id = SceneEntityID(source: .visualMark, app: appInc, windowId: mark.windowId, key: "mark:\(mark.ref)")
                let wf = mark.windowFrame
                let nr = mark.normalizedRect
                let frame = ScreenRect(x: wf.x + nr.x * wf.width, y: wf.y + nr.y * wf.height,
                                       width: nr.width * wf.width, height: nr.height * wf.height)
                bound[ref] = SceneEntity(id: id, app: appInc, observed: interval, source: .visualMark,
                                         coverage: .partial, confidence: 0.85, frame: frame,
                                         role: "VisualMark", label: mark.ocrText, ref: ref)
            }
        }

        let expiresAt = ttlSeconds.map { now.addingTimeInterval(max(0, $0)) }
        return lock.withLock {
            let id = nextId
            nextId &+= 1
            if nextId == 0 { nextId = 1 }
            let view = CallerView(id: id, app: appInc, graphGeneration: gen, disclosedAt: now,
                                  expiresAt: expiresAt, refs: bound, snapshot: snapshot, marks: marks,
                                  options: options, canvas: canvas, disclosure: disclosure)
            latestByPid[appInc.pid] = view
            viewsById[id] = view
            if viewsById.count > maxRetained {
                let drop = viewsById.keys.sorted().prefix(viewsById.count - maxRetained)
                for oldId in drop { viewsById.removeValue(forKey: oldId) }
            }
            return view
        }
    }

    public func latest(for pid: Int32) -> CallerView? {
        lock.withLock { latestByPid[pid] }
    }

    public func view(id: UInt64) -> CallerView? {
        lock.withLock { viewsById[id] }
    }

    public func resolve(_ ref: String, for pid: Int32, now: Date = Date()) -> Result<SceneEntity, CallerViewError> {
        guard let view = latest(for: pid) else { return .failure(.noViewDisclosed) }
        return view.resolve(ref, now: now)
    }

    public func invalidate(pid: Int32) {
        lock.withLock {
            if let removed = latestByPid.removeValue(forKey: pid) {
                viewsById.removeValue(forKey: removed.id)
            }
        }
    }

    public func invalidateAll() {
        lock.withLock {
            latestByPid.removeAll()
            viewsById.removeAll()
        }
    }
}
