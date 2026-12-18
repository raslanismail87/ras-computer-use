import Foundation

extension TaskEngine {
    /// What each app showed in the observation its caller was last handed (a `look`, or the state a caller's program
    /// reported): the snapshot a caller's refs come from, and what the next report of changes is compared with.
    public final class ShownStates: @unchecked Sendable {
        public struct Record: Codable, Sendable {
            public var snapshot: Snapshot
            /// Every ref an observation of this app has shown the caller: a ref outside it comes from somewhere else
            /// (a server that has since restarted, another app) and names nothing here.
            public var refs: Set<String>
            /// Perceptually anchored visual marks (`m#`) shown to the caller, keyed by `mark.ref`.
            public var marks: [String: VisualMark]
            /// How the observation was read; the next report of changes reads the app the same way.
            public var options: SnapshotOptions
            /// Active live-guarded canvas/paper coordinate frame for this app (persisted across `look` / `act` / hot-reload).
            public var canvas: CanvasFrame?

            public init(snapshot: Snapshot, refs: Set<String>, marks: [String: VisualMark] = [:], options: SnapshotOptions,
                        canvas: CanvasFrame? = nil) {
                self.snapshot = snapshot
                self.refs = refs
                self.marks = marks
                self.options = options
                self.canvas = canvas
            }

            private struct EncodedOptions: Codable {
                var allWindows: Bool
                var maxElements: Int
                var maxDepth: Int
                var walkAllWindows: Bool

                init(_ options: SnapshotOptions) {
                    self.allWindows = options.allWindows
                    self.maxElements = options.maxElements
                    self.maxDepth = options.maxDepth
                    self.walkAllWindows = options.walkAllWindows
                }

                var decoded: SnapshotOptions {
                    SnapshotOptions(allWindows: allWindows, maxElements: maxElements, maxDepth: maxDepth, walkAllWindows: walkAllWindows)
                }
            }

            private enum CodingKeys: String, CodingKey {
                case snapshot, refs, marks, options, canvas
            }

            public init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                let snapshot = try c.decode(Snapshot.self, forKey: .snapshot)
                let refs = Set(try c.decode([String].self, forKey: .refs))
                let marks = try c.decodeIfPresent([String: VisualMark].self, forKey: .marks) ?? [:]
                let options = (try c.decodeIfPresent(EncodedOptions.self, forKey: .options))?.decoded ?? SnapshotOptions()
                let canvas = try c.decodeIfPresent(CanvasFrame.self, forKey: .canvas)
                self.init(snapshot: snapshot, refs: refs, marks: marks, options: options, canvas: canvas)
            }

            public func encode(to encoder: any Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(snapshot, forKey: .snapshot)
                try c.encode(refs.sorted(), forKey: .refs)
                try c.encode(marks, forKey: .marks)
                try c.encode(EncodedOptions(options), forKey: .options)
                try c.encodeIfPresent(canvas, forKey: .canvas)
            }
        }

        /// Monotonic per-app `RefTable` counter watermark preserved across hot-reload so a reloaded server never
        /// issues an element (`e#`) or window (`w#`) number that was already given out before reload.
        public struct RefCounters: Codable, Hashable, Sendable {
            /// Highest element ref number already issued (next new element receives `lastElement + 1`).
            public var lastElement: Int
            /// Highest window ref number already issued (next new window receives `lastWindow + 1`).
            public var lastWindow: Int
            /// Stable window-server ID -> window ref number mapping preserved across reload.
            public var windowIds: [UInt32: Int]

            public init(lastElement: Int = 0, lastWindow: Int = 0, windowIds: [UInt32: Int] = [:]) {
                self.lastElement = max(0, lastElement)
                self.lastWindow = max(0, lastWindow)
                self.windowIds = windowIds
                for num in windowIds.values where num > self.lastWindow {
                    self.lastWindow = num
                }
            }

            public var nextElementId: Int { lastElement + 1 }
            public var nextWindowId: Int { lastWindow + 1 }

            /// Monotonically advances counters to at least `other` without ever moving backwards.
            public mutating func merge(_ other: RefCounters) {
                if other.lastElement > lastElement { lastElement = other.lastElement }
                if other.lastWindow > lastWindow { lastWindow = other.lastWindow }
                for (wid, num) in other.windowIds {
                    if windowIds[wid] == nil { windowIds[wid] = num }
                    if num > lastWindow { lastWindow = num }
                }
            }

            private struct WindowMapping: Codable {
                var windowId: UInt32
                var refNumber: Int
            }

            private enum CodingKeys: String, CodingKey {
                case lastElement, lastWindow, windowIds
            }

            public init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                let lastElement = try c.decode(Int.self, forKey: .lastElement)
                let lastWindow = try c.decode(Int.self, forKey: .lastWindow)
                let mappings = try c.decodeIfPresent([WindowMapping].self, forKey: .windowIds) ?? []
                var map: [UInt32: Int] = [:]
                for m in mappings where m.refNumber > 0 { map[m.windowId] = m.refNumber }
                self.init(lastElement: lastElement, lastWindow: lastWindow, windowIds: map)
            }

            public func encode(to encoder: any Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(lastElement, forKey: .lastElement)
                try c.encode(lastWindow, forKey: .lastWindow)
                let sorted = windowIds.sorted { $0.key < $1.key }.map { WindowMapping(windowId: $0.key, refNumber: $0.value) }
                try c.encode(sorted, forKey: .windowIds)
            }
        }

        /// Thread-safe monotonic per-PID watermark store bridging `ShownStates` hot-reload handoff and `RefTable`.
        public final class RefCounterStore: @unchecked Sendable {
            public static let shared = RefCounterStore()

            private let lock = NSLock()
            private var counters: [Int32: RefCounters] = [:]

            public init() {}

            public func record(pid: Int32, lastElement: Int, lastWindow: Int, windowIds: [UInt32: Int] = [:]) {
                lock.withLock {
                    var current = counters[pid] ?? RefCounters()
                    current.merge(RefCounters(lastElement: lastElement, lastWindow: lastWindow, windowIds: windowIds))
                    counters[pid] = current
                }
            }

            public func counters(for pid: Int32) -> RefCounters {
                lock.withLock { counters[pid] ?? RefCounters() }
            }

            public func snapshot() -> [Int32: RefCounters] {
                lock.withLock { counters }
            }

            public func restore(_ incoming: [Int32: RefCounters]) {
                lock.withLock {
                    for (pid, value) in incoming {
                        var current = counters[pid] ?? RefCounters()
                        current.merge(value)
                        counters[pid] = current
                    }
                }
            }

            /// Allocates the next strictly increasing element ref for `pid` (never reuses prior IDs).
            public func allocateNextElement(for pid: Int32) -> String {
                lock.withLock {
                    var current = counters[pid] ?? RefCounters()
                    current.lastElement += 1
                    counters[pid] = current
                    return "e\(current.lastElement)"
                }
            }

            /// Allocates a strictly increasing window ref for `pid`, or reuses the same `w#` for the same `windowId`.
            public func allocateWindow(for pid: Int32, windowId: UInt32?) -> String {
                lock.withLock {
                    var current = counters[pid] ?? RefCounters()
                    if let wid = windowId, let existing = current.windowIds[wid] {
                        return "w\(existing)"
                    }
                    current.lastWindow += 1
                    if let wid = windowId { current.windowIds[wid] = current.lastWindow }
                    counters[pid] = current
                    return "w\(current.lastWindow)"
                }
            }

            public func clear(pid: Int32? = nil) {
                lock.withLock {
                    if let pid { counters[pid] = nil } else { counters.removeAll() }
                }
            }
        }

        /// Wire-safe snapshot of `ShownStates`, per-app `RefTable` watermarks, and the previous `ToolCatalog` hash
        /// transferred across `execv` over an unlinked `0600` file descriptor.
        public struct HandoffPayload: Codable, Sendable {
            public static let currentVersion = 1

            public struct ShownEntry: Codable, Sendable {
                public var pid: Int32
                public var record: Record

                public init(pid: Int32, record: Record) {
                    self.pid = pid
                    self.record = record
                }
            }

            public struct RefCounterEntry: Codable, Sendable {
                public var pid: Int32
                public var counters: RefCounters

                public init(pid: Int32, counters: RefCounters) {
                    self.pid = pid
                    self.counters = counters
                }
            }

            public var version: Int
            public var shown: [ShownEntry]
            public var refCounters: [RefCounterEntry]
            public var toolCatalogHash: String?
            public var createdAt: Date

            public init(version: Int = Self.currentVersion, shown: [ShownEntry], refCounters: [RefCounterEntry],
                        toolCatalogHash: String? = nil, createdAt: Date = Date()) {
                self.version = version
                self.shown = shown
                self.refCounters = refCounters
                self.toolCatalogHash = toolCatalogHash
                self.createdAt = createdAt
            }

            public var refCounterMap: [Int32: RefCounters] {
                Dictionary(uniqueKeysWithValues: refCounters.map { ($0.pid, $0.counters) })
            }
        }

        private let lock = NSLock()
        private var states: [Int32: Record] = [:]
        static let refLimit = 60_000

        public init() {}

        func invalidate(pid: Int32) { lock.withLock { states[pid] = nil } }

        func last(_ app: AppRef) -> Record? { lock.withLock { states[app.pid] } }

        public func lastRecord(for pid: Int32) -> Record? { lock.withLock { states[pid] } }

        func mark(_ ref: String, for app: AppRef) -> VisualMark? {
            lock.withLock { states[app.pid]?.marks[ref] }
        }

        public func canvas(for app: AppRef) -> CanvasFrame? {
            lock.withLock { states[app.pid]?.canvas }
        }

        public func setCanvas(_ canvas: CanvasFrame?, for app: AppRef) {
            lock.withLock {
                guard var rec = states[app.pid] else { return }
                rec.canvas = canvas
                states[app.pid] = rec
            }
        }

        public func recordShown(_ snap: Snapshot, refs: Set<String>, marks: [VisualMark] = [], options: SnapshotOptions = SnapshotOptions(),
                                canvas: CanvasFrame? = nil) {
            set(snap, refs: refs, marks: marks, options: options, canvas: canvas)
        }

        func set(_ snap: Snapshot, refs: Set<String>, marks: [VisualMark] = [], options: SnapshotOptions, canvas: CanvasFrame? = nil) {
            lock.withLock {
                // A pid that another app has taken starts with nothing shown.
                let previous = states[snap.app.pid].flatMap { $0.snapshot.app.bundleId == snap.app.bundleId && $0.snapshot.app.name == snap.app.name ? $0 : nil }
                let earlier = previous?.refs ?? []
                var allRefs = refs.union(marks.map(\.ref))
                let mergedCanvas = canvas ?? previous?.canvas
                if let mergedCanvas {
                    allRefs.insert("canvas")
                    for r in mergedCanvas.regions { allRefs.insert(r.id) }
                }
                let mergedRefs = earlier.count > Self.refLimit ? allRefs : earlier.union(allRefs)
                var mergedMarks = earlier.count > Self.refLimit ? [:] : (previous?.marks ?? [:])
                for mark in marks { mergedMarks[mark.ref] = mark }
                states[snap.app.pid] = Record(snapshot: snap, refs: mergedRefs, marks: mergedMarks, options: options, canvas: mergedCanvas)
                // Apps that have quit since are not asked about again: the oldest observations go.
                while states.count > 16, let oldest = states.min(by: { $0.value.snapshot.capturedAt < $1.value.snapshot.capturedAt })?.key { states[oldest] = nil }
            }
        }

        /// Extracts the positive integer suffix of a ref with `prefix` (e.g. `"e42"` -> `42`, `"w3"` -> `3`).
        public static func parseRefNumber(_ ref: String, prefix: Character) -> Int? {
            guard ref.first == prefix, let n = Int(ref.dropFirst()), n > 0 else { return nil }
            return n
        }

        private static func derivedCounters(from record: Record) -> RefCounters {
            var lastElement = 0
            var lastWindow = 0
            var windowIds: [UInt32: Int] = [:]
            for ref in record.refs {
                if let n = parseRefNumber(ref, prefix: "e"), n > lastElement { lastElement = n }
                if let n = parseRefNumber(ref, prefix: "w"), n > lastWindow { lastWindow = n }
            }
            for el in record.snapshot.elements {
                if let n = parseRefNumber(el.ref, prefix: "e"), n > lastElement { lastElement = n }
            }
            for win in record.snapshot.windows {
                if let n = parseRefNumber(win.ref, prefix: "w") {
                    if n > lastWindow { lastWindow = n }
                    if let wid = win.windowId { windowIds[wid] = n }
                }
            }
            return RefCounters(lastElement: lastElement, lastWindow: lastWindow, windowIds: windowIds)
        }

        /// Exports all shown app observations and monotonic per-PID `RefTable` watermarks for live hot-reload.
        /// Derived counters from `ShownStates` are merged with `refCounters` so exported watermarks never under-report
        /// any ref already handed to a caller.
        public func exportHandoff(refCounters: [Int32: RefCounters] = [:], toolCatalogHash: String? = nil) -> HandoffPayload {
            let snapshotStates = lock.withLock { states }
            var mergedCounters = refCounters
            for (pid, record) in snapshotStates {
                var floor = mergedCounters[pid] ?? RefCounters()
                floor.merge(Self.derivedCounters(from: record))
                mergedCounters[pid] = floor
            }
            let shownEntries = snapshotStates
                .sorted { $0.key < $1.key }
                .map { HandoffPayload.ShownEntry(pid: $0.key, record: $0.value) }
            let counterEntries = mergedCounters
                .sorted { $0.key < $1.key }
                .map { HandoffPayload.RefCounterEntry(pid: $0.key, counters: $0.value) }
            return HandoffPayload(shown: shownEntries, refCounters: counterEntries, toolCatalogHash: toolCatalogHash)
        }

        /// Restores shown observations from a hot-reload handoff payload and merges monotonic `RefTable` watermarks
        /// into `refStore` (when supplied). Returns the merged per-PID watermarks.
        @discardableResult
        public func restoreHandoff(_ payload: HandoffPayload, into refStore: RefCounterStore? = nil) -> [Int32: RefCounters] {
            guard payload.version == HandoffPayload.currentVersion else { return [:] }
            var mergedCounters = payload.refCounterMap
            lock.withLock {
                for entry in payload.shown {
                    states[entry.pid] = entry.record
                    var floor = mergedCounters[entry.pid] ?? RefCounters()
                    floor.merge(Self.derivedCounters(from: entry.record))
                    mergedCounters[entry.pid] = floor
                }
                while states.count > 16, let oldest = states.min(by: { $0.value.snapshot.capturedAt < $1.value.snapshot.capturedAt })?.key {
                    states[oldest] = nil
                }
            }
            refStore?.restore(mergedCounters)
            return mergedCounters
        }
    }

    /// Records an observation handed to the caller outside a run (`look`): the snapshot it rendered, the refs its text
    /// showed, any anchored visual marks, an optional active `CanvasFrame`, and how it was read. One that the app did not answer shows nothing and is not recorded.
    public func noteShown(_ snap: Snapshot, refs: Set<String>, marks: [VisualMark] = [], options: SnapshotOptions = SnapshotOptions(),
                          canvas: CanvasFrame? = nil) {
        guard !(snap.unanswered && snap.windows.isEmpty) else { return }
        shown.set(snap, refs: refs, marks: marks, options: options, canvas: canvas)
    }

    /// The active persisted `CanvasFrame` for `app`, if any.
    public func lastCanvas(_ app: AppRef) -> CanvasFrame? { shown.canvas(for: app) }

    /// Updates or clears the persisted `CanvasFrame` for `app` in `ShownStates`.
    public func setCanvas(_ canvas: CanvasFrame?, for app: AppRef) { shown.setCanvas(canvas, for: app) }

    /// A snapshot as this engine's own observations show it (with the captions it remembers for controls that state
    /// none), so that what `look` records compares with what a run reads.
    public func shownForm(_ snap: Snapshot) -> Snapshot {
        var snap = snap
        visibleText.apply(&snap)
        return snap
    }

    /// The observation of `app` its caller was last handed, if any.
    public func lastShown(_ app: AppRef) -> Snapshot? { shown.last(app)?.snapshot }

    public func invalidateShown(pid: Int32) { shown.invalidate(pid: pid) }

    /// OCR-read captions keyed by control (pid + app identity, role, frame), so snapshots taken after planning still carry them.
    final class VisibleTextMemory: @unchecked Sendable {
        private struct Entry {
            var identity: String
            var texts: [String: String]
            var updatedAt: UInt64
        }

        static let maxPids = 64
        private let lock = NSLock()
        private var entries: [Int32: Entry] = [:]

        static func key(_ e: UIElement) -> String? {
            guard let f = e.frame else { return nil }
            return "\(e.role)|\(Int(f.x.rounded()))|\(Int(f.y.rounded()))|\(Int(f.width.rounded()))|\(Int(f.height.rounded()))"
        }

        private static func identity(of app: AppRef) -> String {
            app.bundleId ?? app.name
        }

        func remember(_ snap: Snapshot) {
            var map: [String: String] = [:]
            for e in snap.elements { if let t = e.visibleText, let k = Self.key(e) { map[k] = t } }
            let id = Self.identity(of: snap.app)
            let now = DispatchTime.now().uptimeNanoseconds
            lock.withLock {
                entries[snap.app.pid] = Entry(identity: id, texts: map, updatedAt: now)
                if entries.count > Self.maxPids,
                   let oldest = entries.min(by: { $0.value.updatedAt < $1.value.updatedAt })?.key {
                    entries.removeValue(forKey: oldest)
                }
            }
        }

        func apply(_ snap: inout Snapshot) {
            let id = Self.identity(of: snap.app)
            let map: [String: String]? = lock.withLock {
                guard let entry = entries[snap.app.pid] else { return nil }
                if entry.identity != id {
                    // PID was recycled by another app: discard stale captions instead of leaking them.
                    entries.removeValue(forKey: snap.app.pid)
                    return nil
                }
                return entry.texts
            }
            guard let map, !map.isEmpty else { return }
            for i in snap.elements.indices where snap.elements[i].visibleText == nil {
                if let k = Self.key(snap.elements[i]), let t = map[k] {
                    // A caption that showed a value (e.g. "Size: 12 px") is kept only as a name: drop the stale number.
                    snap.elements[i].visibleText = t.replacingOccurrences(of: #"[-+]?\d+([.,]\d+)?"#, with: "", options: .regularExpression)
                        .trimmingCharacters(in: .whitespaces)
                }
            }
        }
    }

    /// Gives each OCR line to the smallest interactive element whose frame contains its centre.
    static func attachVisibleText(_ boxes: [TextBox], to snap: inout Snapshot) {
        guard !boxes.isEmpty else { return }
        var texts: [Int: [TextBox]] = [:]
        for box in boxes where box.confidence >= 0.3 {
            let c = box.frame.center
            var best: (Int, Double)?
            for (i, el) in snap.elements.enumerated() where el.isInteractive {
                guard let f = el.frame, f.width > 0, f.height > 0, f.contains(c) else { continue }
                let area = f.width * f.height
                if best == nil || area < best!.1 { best = (i, area) }
            }
            if let (i, _) = best { texts[i, default: []].append(box) }
        }
        for (i, list) in texts {
            let text = list.sorted { ($0.frame.y, $0.frame.x) < ($1.frame.y, $1.frame.x) }.map(\.text).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { snap.elements[i].visibleText = text }
        }
    }

    /// Bounded in-memory ring buffer tracking recent `act` episodes per app for verified-only skill promotion.
    final class EpisodeBuffer: @unchecked Sendable {
        struct Entry: Sendable {
            var runId: String = UUID().uuidString.lowercased()
            var goal: String
            var appKey: String
            var program: Program
            var fingerprints: [Int: Fingerprint]
            var timestamp: Date
            var mined: Bool = false
        }

        private let lock = NSLock()
        private var entries: [Entry] = []
        static let maxTotal = 64
        static let maxPerApp = 16

        func append(_ entry: Entry) {
            lock.withLock {
                entries.append(entry)
                let perApp = entries.indices.filter { entries[$0].appKey == entry.appKey }
                if perApp.count > Self.maxPerApp, let drop = perApp.first {
                    entries.remove(at: drop)
                }
                if entries.count > Self.maxTotal {
                    entries.removeFirst(entries.count - Self.maxTotal)
                }
            }
        }

        func recent(for app: AppRef) -> [Entry] {
            let key = app.bundleId ?? app.name
            return lock.withLock { entries.filter { $0.appKey == key } }
        }

        /// Returns only episodes for `app` that have not yet been mined and marks them mined so subsequent runs
        /// cannot re-credit the same recorded episode to manufacture a second verified run.
        func takeUnmined(for app: AppRef) -> [Entry] {
            let key = app.bundleId ?? app.name
            return lock.withLock {
                var out: [Entry] = []
                for i in entries.indices where entries[i].appKey == key && !entries[i].mined {
                    entries[i].mined = true
                    out.append(entries[i])
                }
                return out
            }
        }
    }

    /// What a run leaves behind for its wrapper: the app(s) it worked in, keys its `keydown` steps still hold,
    /// and the observations the caller had before the run.
    final class TargetBox: @unchecked Sendable {
        struct LastActionInfo: Sendable {
            var mark: Int?
            var inputPending: Bool
            var mode: DeliveryMode?
            var verified: Bool
            var effectApplied: Bool = false
        }

        private let lock = NSLock()
        private var _app: AppRef?
        private var _touchedApps: [AppRef] = []
        private var _held: [KeyCombo] = []
        private var _shown: ShownStates.Record?
        private var _shownByPid: [Int32: ShownStates.Record] = [:]
        private var _lastAction = LastActionInfo(mark: nil, inputPending: false, mode: nil, verified: false)
        private var _lastActionByPid: [Int32: LastActionInfo] = [:]
        private var _showWhole = false

        var app: AppRef? {
            get { lock.withLock { _app } }
            set {
                lock.withLock {
                    _app = newValue
                    if let a = newValue, !_touchedApps.contains(where: { $0.pid == a.pid }) {
                        _touchedApps.append(a)
                    }
                }
            }
        }

        var touchedApps: [AppRef] { lock.withLock { _touchedApps } }

        func noteTouched(_ app: AppRef) {
            lock.withLock {
                if !_touchedApps.contains(where: { $0.pid == app.pid }) {
                    _touchedApps.append(app)
                }
            }
        }

        var held: [KeyCombo] { lock.withLock { _held } }
        func hold(_ combo: KeyCombo) { lock.withLock { if !_held.contains(combo) { _held.append(combo) } } }
        func release(_ combo: KeyCombo) { lock.withLock { _held.removeAll { $0 == combo } } }

        /// What the caller had last been shown of the primary app when the run began (nil: nothing yet).
        var shownRecord: ShownStates.Record? {
            get { lock.withLock { _shown } }
            set {
                lock.withLock {
                    _shown = newValue
                    if let r = newValue { _shownByPid[r.snapshot.app.pid] = r }
                }
            }
        }

        func recordShownBefore(_ record: ShownStates.Record?, for app: AppRef) {
            lock.withLock {
                if let record, _shownByPid[app.pid] == nil {
                    _shownByPid[app.pid] = record
                }
            }
        }

        func shownBefore(for app: AppRef) -> ShownStates.Record? {
            lock.withLock {
                if let r = _shownByPid[app.pid] { return r }
                if let s = _shown, s.snapshot.app.pid == app.pid { return s }
                return nil
            }
        }

        /// The caller named a ref it was never shown: the result shows the app whole, so that it has refs to go on with.
        var showWhole: Bool {
            get { lock.withLock { _showWhole } }
            set { lock.withLock { _showWhole = newValue } }
        }

        /// The app's notification count just before the run's last action, whether that action was queued input,
        /// its delivery mode, and whether its effect or `done:` check already held.
        var lastAction: LastActionInfo { lock.withLock { _lastAction } }

        func lastAction(for app: AppRef) -> LastActionInfo {
            lock.withLock {
                _lastActionByPid[app.pid] ?? (_app?.pid == app.pid ? _lastAction : LastActionInfo(mark: nil, inputPending: false, mode: nil, verified: false))
            }
        }

        func noteLastAction(mark: Int?, inputPending: Bool, mode: DeliveryMode? = nil, verified: Bool = false,
                            effectApplied: Bool = false, app: AppRef? = nil) {
            lock.withLock {
                let info = LastActionInfo(mark: mark, inputPending: inputPending, mode: mode, verified: verified, effectApplied: effectApplied)
                _lastAction = info
                if let a = app ?? _app {
                    _lastActionByPid[a.pid] = info
                }
            }
        }
    }

    final class Run {
        let request: GoalRequest
        /// When the run's time budget started counting (before the app was found or launched).
        let start: DispatchTime
        var timing = Timing()
        var records: [StepRecord] = []
        /// Each record's step as `comparable` writes it (by record index): what it acted on, not how its ref was spelled.
        var comparables: [Int: String] = [:]
        var app: AppRef
        var touchedApps: [AppRef] = []
        /// True after any `.app` or `.launch` step (even when targeting the same PID) so post-switch bare refs
        /// skipped by upfront validation are always verified against caller-visible state (R2-19).
        var hasSwitchedApp = false
        /// Step IDs verified on the main program path (excluding `on` handlers and `call` procedures), keyed by `run.pass`.
        var verifiedMainStepIds: [Int: Set<Int>] = [:]
        /// Main-program step ID currently executing (used to attribute nested failures to their enclosing macro — R7-04).
        var currentMainStepId: Int?
        /// Enclosing main-program step IDs that failed or stopped at a checkpoint, keyed by `run.pass` (R7-04, R8-02).
        var failedMainStepIds: [Int: Set<Int>] = [:]
        /// Main-program step IDs that completed cleanly on the main path, keyed by `run.pass` (R8-02).
        var completedMainStepIds: [Int: Set<Int>] = [:]
        /// True whenever any nested descendant (`if`, `ensure`, `call`, `on` handler) continued unverified (R10-02).
        var hasNestedUnverified = false
        /// Ordered typed branch decisions (`"\(step.id):run"` / `"\(step.id):skip"`) recorded as `if`/`ensure` execute (R3-03).
        var branchDecisions: [String] = []
        /// Per-execution-key branch outcome (`"run"` / `"skip"`) so renumbered learned steps derive matching branch signatures (R4-13).
        var stepBranchOutcomes: [Int: String] = [:]
        /// Complete resolved parameter environment (`program.params` merged with `request.inputs`) for the active scope (R4-16).
        var activeParams: [String: String] = [:]
        /// Predicted per-step branch decisions (`step.id -> "stepId:run"|"stepId:skip"`) verified at replay admission;
        /// enforced immediately before entering `if`/`ensure` during autonomous replay to prevent branch TOCTOU (R3-03).
        var expectedBranchDecisions: (decisions: [Int: String], label: String)?
        var snapshot: Snapshot?
        var stale = true
        var planningSnapshot: Snapshot?
        var fingerprints: [Int: Fingerprint] = [:]
        /// The last action used keyboard/mouse events (ordering barrier before the next accessibility action).
        var pendingInput = false
        /// True when the pending queued input was a multi-event burst or click (vs a single non-moving key).
        var pendingInputWasBurst = false
        /// Delivery mode and verification state of the most recent action on `app` (for adaptive `observeAfter`).
        var lastActionMode: DeliveryMode?
        var lastActionVerified = false
        var lastActionEffectApplied = false
        var unverifiedContinues = 0
        var lastShownValue: String?
        var nextStep: Step?
        /// The last step opened a file from a native open panel (the executor confirmed the panel itself).
        var openedThroughPanel = false
        /// A typing step's check that holds only once the edit is committed by the key that follows.
        var deferredCheck: Condition?
        /// The step being performed is a press that is delivered as a click, behind input the app has not handled yet.
        var pressThroughQueue = false
        /// When the run's last action was delivered, and the app's notification count just before it.
        var lastActionAt: DispatchTime?
        var lastActionEventMark: Int?
        /// The text input the last step resolved, and the one the previous click or focus step aimed typing at.
        var lastResolvedTextInput: Fingerprint?
        var typingTarget: Fingerprint?
        /// Resolved element label of the last step (used by `changedAfterSave` for ref-targeted buttons like `press e12`).
        var lastResolvedLabel: String?
        /// Exact stroke count of the current `draw` step (reset before each step).
        var lastDrawStrokeCount: Int?
        /// The visual judge failed for a reason that is not the screen (rejected key, outage, timeouts): replans avoid it.
        var visualUnavailable = false
        /// The element whose row highlight the last click confirmed.
        var confirmedRow: String?
        /// What the desktop reported about the last input it sent.
        var lastReceipt: DeliveryReceipt? {
            didSet { if lastReceipt == .uncertain { execution.hasUncertainReceipt = true } }
        }
        /// The kinds of event input the current attempt at a step sent in the background.
        var stepBackgroundKinds: Set<InputKind> = []
        /// The current attempt met an expectation that proves its effect.
        var stepEffectShown = false
        /// Per app process: the kinds of input this run proved the app does not take in the background. Later input of
        /// such a kind in the run goes as real input; nothing of it outlives the run.
        var realInputKinds: [Int32: Set<InputKind>] = [:]
        /// What the goal must achieve (set before planning).
        var contract: GoalContract?
        /// The focused editor whose text the last select-all is about to have replaced by typing.
        var replacing: Fingerprint?
        /// The same editor as the snapshot that found it names it, for reading it again by itself.
        var replacingHandle: ElementHandle?
        /// Notification count just before the last keyboard/mouse input, so the barrier can tell whether it was processed.
        var inputEventMark = 0
        /// The queued input still on its way may put the keyboard somewhere else (see `mayMoveKeyboard`).
        var keyboardMayMove = false
        /// The step before this one may open a field for what is typed next (see `awaitTextFocus`).
        var fieldMayOpen = false
        /// The step before this one may have opened an attached AXSheet / out-of-process file panel without emitting
        /// an app-level window event, so the next step must take a full snapshot rather than a target-scoped refresh.
        var lastStepMayOpenSheet = false
        /// Set by an action that was carried out whole and whose own check then missed: the step took effect and is
        /// told as unverified, never as one that failed and may be sent again.
        var appliedUnverified: String?
        /// Execution pass (the first plan is 0, each replan adds one); fingerprint keys are unique per pass.
        var pass = 0
        /// Template steps whose action took effect, paired with their immutable execution-time resolved step snapshot,
        /// in order, with their fingerprint keys: what a learned skill replays and replan prompts describe (R15-01, R15-04).
        var performed: [(step: Step, resolved: Step, key: Int, unverified: Bool)] = []
        /// Shared immutable per-`execute` resolved handler arrays plus the `(snapshot, index)` of each handler that
        /// fired, avoiding quadratic prefix copies when many handlers execute in one pass (R17-01, R18-01, R19-06).
        var executedHandlerSnapshots: [[Handler]] = []
        var executedHandlers: [(snapshot: Int, index: Int)] = []

        /// Lazily appends `handlers` once per execution pass and records `handlerIndex` against that shared snapshot (R19-06).
        func recordExecutedHandler(_ handlerIndex: Int, in handlers: [Handler], snapshotIndex: inout Int?) {
            let snapIdx: Int
            if let existing = snapshotIndex {
                snapIdx = existing
            } else {
                snapIdx = executedHandlerSnapshots.count
                executedHandlerSnapshots.append(handlers)
                snapshotIndex = snapIdx
            }
            executedHandlers.append((snapIdx, handlerIndex))
        }
        /// Procedures that failed in this run: not offered or run again (the UI they were recorded on has changed).
        var failedProcedures: Set<String> = []
        /// Window titles seen in any snapshot of the run (a document the goal opens shows its name in one), and those of
        /// the first snapshot (documents already open when the run began).
        var titlesSeen: Set<String> = []
        var initialTitles: Set<String>?
        /// The first snapshot of the run: the app before any of its actions.
        var initialSnapshot: Snapshot?
        /// The formatting of the text a goal formats part of, before the run, with the window that shows it.
        var styleBefore: (windowId: UInt32, style: TextStyle)?
        /// Every step that took effect (handlers and called procedures included) with the time it started and whether
        /// it acted inside a file panel or a dialog in front of the document.
        var timeline: [(step: Step, started: Date, inPanel: Bool)] = []
        /// Resolved target label per timeline index (so `press e12` resolved to "Save" isn't flagged as editing the document).
        var timelineLabels: [Int: String] = [:]
        /// Output file stamps observed immediately after each timeline entry (prevents APFS/HFS .000 mtime false positives).
        var outputStampsAfter: [Int: [String: FileStamp?]] = [:]
        /// The last step acted while a file panel, sheet or blocking dialog was in front.
        var lastStepInPanel = false
        /// Tainted values captured from UI via `read T -> {var}` (single-pass literal substitution only).
        var taintedVars: [String: String] = [:]
        /// Concise preview of the value captured by the current `.read` step (appended to StepRecord outcome).
        var lastReadPreview: String?
        /// The caller wrote the program (`act`): its steps are done as written. Guards that second-guess a planner's
        /// choice of field or key do not apply; ownership, focus, secure-field and risk checks always do.
        var explicit = false
        /// Where the run's wrapper reads what must be undone when the run ends.
        var target: TargetBox?
        /// The app's notification count when `snapshot` was taken: unchanged, the app has reported nothing since.
        var snapshotMark = 0
        /// Structural notification count when `snapshot` was taken via a full walk (unchanged => tree structure intact).
        var snapshotStructuralMark = 0
        /// Content notification count when `snapshot` was taken via a full walk (for exact pre-step `before` digests).
        var snapshotFullContentMark = 0
        /// True when `snapshot` is a complete full walk (false after target-scoped live splicing).
        var snapshotIsFullWalk = false
        /// The current snapshot was taken by the wait that found the last expectation met, the instant it held: a
        /// target missing from it may only not have appeared yet.
        var snapshotFromWait = false
        /// Per-run top-level menu bar titles and full menu index caches (invalidated on structural menu/window events).
        var cachedTopLevelMenus: (pid: Int32, structuralMark: Int, titles: [String])?
        var cachedMenuIndex: (pid: Int32, structuralMark: Int, commands: [MenuCommand])?
        /// Unique target -> resolved handle memo within the current structurally unchanged snapshot.
        var targetHandleCache: [String: (snapshotId: UInt64, handle: ElementHandle)] = [:]
        /// Active live-guarded `CanvasFrame` for the current run (initialized from `ShownStates` or updated by `frame canvas = ...`).
        var activeCanvas: CanvasFrame?
        /// Burst-local cache for `verifyCanvasBorder` across consecutive `draw` steps on the same unchanged canvas.
        var lastVerifiedCanvas: (windowId: UInt32, windowFrame: ScreenRect, at: DispatchTime, windowEventMark: Int)?
        /// Union screen-point bounding box and final point of pointer actions executed in this run (for `image: "fovea"`).
        var pointerBounds: ScreenRect?
        var strokeBounds: ScreenRect?
        var execution = ActionExecution()
        var lastPointerPoint: ScreenPoint?
        /// System cursor shape reported right after the most recent `hover` step (e.g. `"resizeLeftRight"`).
        var lastHoverCursorShape: String?
        let progress: (@Sendable (String) -> Void)?

        init(_ r: GoalRequest, app: AppRef, progress: (@Sendable (String) -> Void)?, start: DispatchTime = .now()) {
            request = r
            self.start = start
            self.app = app
            self.touchedApps = [app]
            self.progress = progress
        }

        /// Text the run typed, pasted, set, or filled itself, in every step that took effect.
        var enteredTexts: [String] {
            timeline.flatMap { entry -> [String] in
                if [.type, .paste, .set].contains(entry.step.action) {
                    return entry.step.text.map { [$0] } ?? []
                }
                if entry.step.action == .fill {
                    return entry.step.fillEntries?.map(\.value) ?? []
                }
                return []
            }
        }

        func recordDraw(_ strokes: [Stroke]) {
            execution.executedDrawStrokeCount += strokes.count
            for stroke in strokes { recordPointer(stroke.points, stroke: true) }
            guard strokes.count == 1, let points = strokes.first?.points, !points.isEmpty else {
                execution.lastDrawIntendedPoints = nil
                return
            }
            execution.lastDrawIntendedPoints = points.count <= 128 ? points
                : (0..<128).map { points[$0 * (points.count - 1) / 127] }
        }

        func recordPointer(_ points: [ScreenPoint], stroke: Bool = false) {
            guard let first = points.first else { return }
            var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
            for p in points.dropFirst() {
                minX = min(minX, p.x)
                maxX = max(maxX, p.x)
                minY = min(minY, p.y)
                maxY = max(maxY, p.y)
            }
            let rect = ScreenRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
            pointerBounds = pointerBounds?.union(rect) ?? rect
            if stroke {
                strokeBounds = strokeBounds?.union(rect) ?? rect
                execution.lastStrokeBounds = rect
            }
            lastPointerPoint = points.last
        }

        /// The steps that took effect, as `comparable` writes them; a step whose target cannot be identified matches nothing.
        var comparableDone: [String] {
            records.indices.filter { TaskEngine.tookEffect(records[$0]) }.map { comparables[$0] ?? "\u{1}unidentified step \($0)" }
        }

        /// The comparable form of the last attempt at `step`, or a form no other step has when it is unknown.
        func comparableAttempt(_ step: Step) -> String {
            let description = PlanDSL_describe(step)
            guard let i = records.lastIndex(where: { $0.id == step.id && $0.description == description }), let c = comparables[i] else {
                return "\u{1}unidentified attempt"
            }
            return c
        }

        var elapsedMs: Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 }
        var remainingMs: Int { max(0, request.timeBudgetMs - Int(elapsedMs)) }

        /// Elapsed time of the open spans' nested spans, innermost last.
        private var nested: [Double] = []

        /// Runs `body` as one span of the run; nested spans count in their own phase only, so phases never overlap.
        /// Returns the span's own (exclusive) time.
        func span<T>(_ body: () async throws -> T) async rethrows -> (T, Double) {
            let start = DispatchTime.now()
            nested.append(0)
            let value: T
            do {
                value = try await body()
            } catch {
                close(start)
                throw error
            }
            return (value, close(start))
        }

        @discardableResult
        private func close(_ start: DispatchTime) -> Double {
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
            let inner = nested.removeLast()
            if !nested.isEmpty { nested[nested.count - 1] += elapsed }
            return elapsed - inner
        }

        func measure<T>(_ phase: WritableKeyPath<Timing, Double>, _ body: () async throws -> T) async rethrows -> T {
            let (value, own) = try await span(body)
            timing[keyPath: phase] += own
            return value
        }

        /// A wait whose visual checks count as judging and the rest as waiting.
        func measureWait(_ body: () async -> WaitHub.Outcome) async -> WaitHub.Outcome {
            let (o, own) = await span(body)
            attributeVisual(own, o.usage, rest: \.waitMs)
            return o
        }

        /// Splits a span between the visual model (at most its answers' latency) and `rest` (nil: the engine's own time).
        func attributeVisual(_ own: Double, _ usage: [ModelUsage], rest: WritableKeyPath<Timing, Double>?) {
            let visual = min(own, usage.map(\.latencyMs).reduce(0, +))
            timing.judgeMs += visual
            if let rest { timing[keyPath: rest] += own - visual }
            for u in usage { timing.add(u, planning: false) }
        }
    }

    enum ExecOutcome {
        /// The run used up its step budget (no plan can go on from there).
        case outOfSteps(step: Step)
        case completed
        case failed(step: Step, reason: String)
        /// The step took effect and the app reacted, but into a screen the program did not foresee (its expectation
        /// missed and the next step's target is not there): the rest is planned from what the screen shows now.
        case checkpoint(step: Step, reason: String)
        case gated(step: Step, decision: SafetyGate.Decision)
        case escalated(step: Step, reason: String)
        case outOfTime(step: Step)
        /// Foreground input was held back or stopped because the person was using the mouse or keyboard.
        case userBusy(step: Step, reason: String)
        /// The operation lost its permission to act; no later step ran.
        case cancelled(step: Step, reason: String)
    }

    enum StepOutcome {
        case success
        /// `retryForeground` only when there is evidence the input had no effect at all, so repeating it cannot duplicate it.
        case failure(String, retryForeground: Bool)
        case gated(SafetyGate.Decision)
        case userBusy(String)
        case cancelled(String)
    }
}
