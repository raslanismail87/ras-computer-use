import Foundation

/// Evaluates conditions and waits for them event-first: an accessibility notification resumes the waiter at once, and a
/// slow poll only catches changes that emit no notification. There are no fixed sleeps.
public final class WaitHub: @unchecked Sendable {
    public struct Outcome: Sendable {
        public var satisfied: Bool
        public var ms: Double
        public var usage: [ModelUsage]
        public var detail: String?
        /// The full snapshot the condition was found to hold on (decorated like every snapshot taken here), so the
        /// caller can go on from it instead of walking the tree again. Nil when the wait needed no full snapshot, or
        /// went on waiting for pixels or a visual answer after taking it.
        public var snapshot: Snapshot? = nil
        /// True when the wait could not observe what it was asked about, so its result is evidence of nothing: neither
        /// of an effect nor of input that had none. For `changed` without a pixel watch and without a report from the
        /// app, `satisfied` is then true (nothing contradicts it, and a change proves no outcome anyway). For text that
        /// may lie beyond the readable part of a long value, and for a visual question there was no time to ask, it is
        /// false: those are asked for as proof, and there is none. `detail` says which.
        public var unobserved = false
        /// True when the visual judge itself failed (an error, or no answer in the time it had): that says nothing
        /// about the screen.
        public var judgeUnavailable = false
    }

    let desktop: DesktopIO
    let resolver: Resolver
    let checker: ScreenChecker?
    /// Applied to every snapshot taken here (the engine restores text that only OCR could read).
    var decorate: (@Sendable (inout Snapshot) -> Void)?
    /// Optional lookup for the active persisted `CanvasFrame` of an app (for `canvas`/`r#` color & OCR checks).
    var activeCanvas: (@Sendable (AppRef) -> CanvasFrame?)?
    /// Called once a watched file's fresh write (`FileStamp.written(before:now:)`) has settled.
    var onFileWriteVerified: (@Sendable (String, FileStamp) -> Void)?
    /// Lookup returning the last `FileStamp` proven written earlier on the same `TaskEngine` session (used only in `act` mode).
    var sessionWrittenFile: (@Sendable (String) -> FileStamp?)?
    private let lock = NSLock()
    private var eventCounts: [Int32: Int] = [:]
    /// Each app's notification count at its last notification of changed content, focus, and of a window coming or going.
    private var contentCounts: [Int32: Int] = [:]
    private var windowCounts: [Int32: Int] = [:]
    private var windowSetCounts: [Int32: Int] = [:]
    private var focusCounts: [Int32: Int] = [:]
    private var structuralCounts: [Int32: Int] = [:]
    private var windowStructuralCounts: [Int32: Int] = [:]
    private var lastEventTimes: [Int32: DispatchTime] = [:]
    private var listeners: [Int32: Task<Void, Never>] = [:]
    private var waiters: [Int32: [UInt64: Waiter]] = [:]
    private var lastWaiter: UInt64 = 0
    /// When each watched file was first seen with the stamp it has now.
    private var fileSeen: [String: (stamp: FileStamp, since: DispatchTime)] = [:]

    /// One suspended wait. Guarded by the hub's lock.
    private final class Waiter: @unchecked Sendable {
        var continuation: CheckedContinuation<Void, Never>?
        var done = false
        var filter: Set<UIEventKind>?
    }

    public init(desktop: DesktopIO, resolver: Resolver, checker: ScreenChecker?) {
        self.desktop = desktop
        self.resolver = resolver
        self.checker = checker
    }

    deinit { for t in listeners.values { t.cancel() } }

    /// Notifications that report changed content, as opposed to activation, focus and window moves (which input
    /// delivery itself causes).
    static let contentKinds: Set<UIEventKind> = [.valueChanged, .titleChanged, .windowCreated, .windowDestroyed, .sheetCreated,
                                                 .elementDestroyed, .menuOpened, .layoutChanged, .selectionChanged]
    static let windowKinds: Set<UIEventKind> = [.windowCreated, .windowDestroyed, .sheetCreated, .focusedWindowChanged]
    static let focusKinds: Set<UIEventKind> = [.focusedElementChanged, .focusedWindowChanged, .selectionChanged, .appActivated]
    /// A window or sheet that came or went, or a window that changed its size (a rotated picture, a pane that
    /// opened): unlike a change of the focused window or a move, input delivery does not cause these.
    static let windowSetKinds: Set<UIEventKind> = [.windowCreated, .windowDestroyed, .sheetCreated, .windowResized]
    /// Window/sheet/menu structural notifications (excludes `.elementDestroyed`, which Finder outline/list arrow
    /// navigation fires on every keystroke as ephemeral rows/previews recycle).
    static let windowStructuralKinds: Set<UIEventKind> = [.windowCreated, .windowDestroyed, .sheetCreated, .focusedWindowChanged,
                                                          .windowResized, .menuOpened, .menuClosed]
    /// Notifications that may add, remove, resize or reorder controls/windows (invalidating structural snapshot reuse).
    /// Excludes `.layoutChanged` because list/outline navigation (e.g. Finder arrow keys) fires `AXLayoutChanged`
    /// without altering windows or dialogs; Fence 1 (`windowHeaderCheck`) and Fence 2 (`refresh`/`focusedElement`)
    /// live-verify geometry, focus and target identity.
    static let structuralKinds: Set<UIEventKind> = windowStructuralKinds.union([.elementDestroyed])

    /// Starts counting accessibility notifications for the app (idempotent).
    public func listen(_ app: AppRef) async {
        let needs = lock.withLock { listeners[app.pid] == nil }
        guard needs else { return }
        let stream = await desktop.events(for: app)
        let pid = app.pid
        let task = Task { [weak self] in
            for await event in stream { self?.received(event, pid: pid) }
        }
        let extra: Task<Void, Never>? = lock.withLock {
            if listeners[pid] != nil { return task }
            listeners[pid] = task
            return nil
        }
        extra?.cancel()
    }

    private func received(_ event: UIEvent, pid: Int32) {
        let ready: [CheckedContinuation<Void, Never>] = lock.withLock {
            let count = (eventCounts[pid] ?? 0) + 1
            eventCounts[pid] = count
            lastEventTimes[pid] = DispatchTime.now()
            if Self.contentKinds.contains(event.kind) { contentCounts[pid] = count }
            if Self.windowKinds.contains(event.kind) { windowCounts[pid] = count }
            if Self.windowSetKinds.contains(event.kind) { windowSetCounts[pid] = count }
            if Self.focusKinds.contains(event.kind) { focusCounts[pid] = count }
            if Self.structuralKinds.contains(event.kind) { structuralCounts[pid] = count }
            if Self.windowStructuralKinds.contains(event.kind) { windowStructuralCounts[pid] = count }
            guard var bucket = waiters[pid], !bucket.isEmpty else { return [] }
            var wakeList: [CheckedContinuation<Void, Never>] = []
            for (id, w) in bucket {
                if let filter = w.filter, !filter.contains(event.kind) { continue }
                bucket.removeValue(forKey: id)
                w.done = true
                if let c = w.continuation {
                    w.continuation = nil
                    wakeList.append(c)
                }
            }
            if bucket.isEmpty { waiters.removeValue(forKey: pid) } else { waiters[pid] = bucket }
            return wakeList
        }
        for c in ready { c.resume() }
    }

    func events(_ app: AppRef) -> Int { lock.withLock { eventCounts[app.pid] ?? 0 } }

    /// Whether the app reported changed content (a value, title, selection, layout, window, sheet or menu) after `mark`.
    public func contentChanged(_ app: AppRef, since mark: Int) -> Bool {
        lock.withLock { (contentCounts[app.pid] ?? 0) > mark }
    }

    /// The notification count at the app's last notification of changed content (0 before any).
    func contentEvents(_ app: AppRef) -> Int { lock.withLock { contentCounts[app.pid] ?? 0 } }

    func windowsChanged(_ app: AppRef, since mark: Int) -> Bool {
        lock.withLock { (windowCounts[app.pid] ?? 0) > mark }
    }

    func windowCameOrWent(_ app: AppRef, since mark: Int) -> Bool {
        lock.withLock { (windowSetCounts[app.pid] ?? 0) > mark }
    }

    func focusChanged(_ app: AppRef, since mark: Int) -> Bool {
        lock.withLock { (focusCounts[app.pid] ?? 0) > mark }
    }

    func isListening(_ app: AppRef) -> Bool {
        lock.withLock { listeners[app.pid] != nil }
    }

    func structuralEvents(_ app: AppRef) -> Int {
        lock.withLock { structuralCounts[app.pid] ?? 0 }
    }

    func structuralChanged(_ app: AppRef, since mark: Int) -> Bool {
        lock.withLock { (structuralCounts[app.pid] ?? 0) > mark }
    }

    func windowStructuralChanged(_ app: AppRef, since mark: Int) -> Bool {
        lock.withLock { (windowStructuralCounts[app.pid] ?? 0) > mark }
    }

    func lastEventTime(_ app: AppRef) -> DispatchTime? {
        lock.withLock { lastEventTimes[app.pid] }
    }

    /// Slice interval for `RegionWatch` waits that lack a revocation callback.
    static let liveCheckMs = 100.0

    /// Exponential backoff polling schedule (ms) for full tree walks when an app posts no notifications.
    static let walkPollSchedule: [Double] = [15, 30, 60, 120, 250]

    /// Suspends until the app posts a matching notification after the count `seen`, until `ms` have passed,
    /// until the `OperationSignal` is revoked (push-woken immediately, zero polling), or until the task is cancelled.
    func wake(_ app: AppRef, after seen: Int, withinMs ms: Double, kinds: Set<UIEventKind>? = nil) async {
        guard ms > 0, !Self.stopped else { return }
        let pid = app.pid
        let waiter = Waiter()
        waiter.filter = kinds
        let id: UInt64? = lock.withLock {
            guard (eventCounts[pid] ?? 0) == seen else { return nil }
            lastWaiter += 1
            waiters[pid, default: [:]][lastWaiter] = waiter
            return lastWaiter
        }
        guard let id else { return }
        let signal = OperationContext.current?.signal
        let revokeToken = signal?.addRevocationWaiter { [weak self] in self?.finish(pid, id) }
        let timer = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(ms * 1_000_000)) } catch { return }
            self?.finish(pid, id)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let over: Bool = lock.withLock {
                    if waiter.done { return true }
                    waiter.continuation = c
                    return false
                }
                if over { c.resume() }
            }
        } onCancel: {
            self.finish(pid, id)
        }
        timer.cancel()
        signal?.removeRevocationWaiter(revokeToken)
    }

    private func finish(_ pid: Int32, _ id: UInt64) {
        let c: CheckedContinuation<Void, Never>? = lock.withLock {
            guard let w = waiters[pid]?.removeValue(forKey: id) else { return nil }
            w.done = true
            defer { w.continuation = nil }
            return w.continuation
        }
        c?.resume()
    }

    static func ms(since start: DispatchTime) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 }

    /// Input barrier: waits until the app has reacted to queued keyboard/mouse input and then stopped emitting
    /// notifications for `quietMs`, so an accessibility action cannot overtake events still queued in the app. With
    /// `since` (the notification count before the input), it first waits up to `firstEventMs` for any reaction; input
    /// that changes nothing observable costs that bound once.
    public func quiet(_ app: AppRef, since mark: Int? = nil, quietMs: Double = 30, minMs: Double = 15,
                      firstEventMs: Double = 200, maxMs: Double = 400) async -> Double {
        let start = DispatchTime.now()
        var last = events(app)
        let alreadyReacted = mark.map { last > $0 } ?? false
        var reacted = mark == nil || alreadyReacted
        var lastChange = 0.0
        var effectiveMinMs = minMs
        // When `since` is given and the app already emitted its reaction before `quiet` was called (e.g. during
        // resolution or `settle`), credit the silent time already elapsed since that event. Explicit pacing calls
        // (`mark == nil`, such as `confirmPacingMs` and `commandPacingMs`) never enter this fast-path.
        if alreadyReacted, let lastAt = lastEventTime(app) {
            let priorQuiet = Self.ms(since: lastAt)
            if priorQuiet >= max(quietMs, minMs) { return 0 }
            lastChange = -priorQuiet
            effectiveMinMs = max(0, minMs - priorQuiet)
        }
        while true {
            let now = Self.ms(since: start)
            let due = min(maxMs, reacted ? max(effectiveMinMs, lastChange + quietMs) : firstEventMs)
            if now >= due || Self.stopped { break }
            await wake(app, after: last, withinMs: due - now)
            let count = events(app)
            if count != last {
                last = count
                lastChange = Self.ms(since: start)
                reacted = true
            }
        }
        return Self.ms(since: start)
    }

    /// The waiting operation was cancelled or ran out of time: a wait ends instead of running to its timeout.
    static var stopped: Bool { Task.isCancelled || OperationContext.current?.signal.isRevoked == true }

    /// Waits up to `timeoutMs` for any notification from the app after `mark`; true when one arrived.
    public func reaction(_ app: AppRef, since mark: Int, timeoutMs: Double) async -> Bool {
        let start = DispatchTime.now()
        while true {
            let count = events(app)
            if count > mark { return true }
            let left = timeoutMs - Self.ms(since: start)
            if left <= 0 || Self.stopped { return false }
            await wake(app, after: count, withinMs: left)
        }
    }

    /// Waits up to `timeoutMs` for the app to report changed content after `mark`; true when it did. Activation and
    /// focus notifications, which delivering input causes by itself, are no reaction to that input.
    public func contentReaction(_ app: AppRef, since mark: Int, timeoutMs: Double) async -> Bool {
        let start = DispatchTime.now()
        while true {
            let count = events(app)
            if contentChanged(app, since: mark) { return true }
            let left = timeoutMs - Self.ms(since: start)
            if left <= 0 || Self.stopped { return false }
            await wake(app, after: count, withinMs: left)
        }
    }

    /// Reads the app until `find` succeeds: at once, then after each of its notifications, with a slow poll for changes
    /// that post none. Nil after `timeoutMs`; throws when the operation may no longer act.
    func until<T>(_ app: AppRef, timeoutMs: Double, options: SnapshotOptions = SnapshotOptions(), pollMs: Double = 100,
                  _ find: (Snapshot) -> T?) async throws -> (T, Snapshot)? {
        await listen(app)
        let start = DispatchTime.now()
        while true {
            let seen = events(app)
            let s = try await desktop.snapshot(app, options: options)
            if let found = find(s) { return (found, s) }
            let left = timeoutMs - Self.ms(since: start)
            guard left > 0 else { return nil }
            await wake(app, after: seen, withinMs: min(left, pollMs))
            try OperationContext.checkLive()
        }
    }

    static func needsElements(_ c: Condition) -> Bool {
        switch c {
        case .windowAppears, .windowGone, .frontmost, .fileExists, .fileContains, .check, .regionChanged: return false
        case .all(let cs), .any(let cs): return cs.contains(where: needsElements)
        case .not(let inner): return needsElements(inner)
        case .ocrContains, .regionColor, .visualMatch: return true
        default: return true
        }
    }

    /// Event kinds that can change whether `parts` hold; nil means wake on any notification.
    static func wakeFilter(for parts: [Condition], settleActive: Bool) -> Set<UIEventKind>? {
        // When settle is armed, content events must wake us to reset the settle timer.
        if settleActive { return nil }
        guard !parts.isEmpty else { return nil }
        if parts.allSatisfy(isWindowPart) { return windowKinds.union(windowSetKinds).union([.elementDestroyed]) }
        if parts.allSatisfy({ if case .focused = $0 { return true }; return false }) { return focusKinds.union(windowKinds) }
        return nil
    }

    // MARK: Evaluation

    /// What one look at a condition's deterministic parts found.
    struct Verdict {
        var met: Bool
        /// False when cheap evidence says "not yet" and a full snapshot could say otherwise: an element read again by
        /// itself, or a window missing from a list that may be incomplete.
        var firm = true
        var unmet: Condition?
        /// The full snapshot this look took, when it needed one.
        var snapshot: Snapshot?
        /// Set when "not met" only means "not readable": an element shows more text than a snapshot holds and the rest
        /// could not be read, rows lay out of view, or the app did not answer in full.
        var unreadable: String?
        /// What else the look found about the unmet part (a file that is still being written).
        var note: String?
    }

    /// Why absence read from a snapshot proves nothing: the app did not answer every read in time, or the walk stopped
    /// at its element limit, so what the snapshot lacks may still be there.
    static let partlyRead = "the app did not answer in full (part of its accessibility tree was not read)"
    static let partialRead = partlyRead + ", so absence is unproven"

    /// A part that holds on `snap` because something was not found in it.
    static func holdsByAbsence(_ c: Condition, _ snap: Snapshot) -> Bool {
        switch c {
        case .windowGone: return windowHolds(c, snap)
        case .gone(let t): return t.hasNoVisualQuery && evaluateElements(c, snap)
        case .not(let inner):
            switch inner {
            case .windowAppears: return !windowHolds(inner, snap)
            case .exists(let t): return t.hasNoVisualQuery && !evaluateElements(inner, snap)
            case .contains, .valueEquals, .focused: return !evaluateElements(inner, snap)
            case .ocrContains: return true
            case .all(let cs): return cs.contains { !evaluateElements($0, snap) }
            case .any(let cs): return cs.allSatisfy { !evaluateElements($0, snap) }
            default: return false
            }
        case .any(let cs): return cs.contains { holdsByAbsence($0, snap) }
        case .all(let cs): return cs.contains { holdsByAbsence($0, snap) }
        default: return false
        }
    }

    /// When a snapshot has culled collection rows (`hiddenRows > 0`), absence of an element cannot be proven.
    static func culledForAbsence(_ c: Condition, _ snap: Snapshot) -> String? {
        let target: Target?
        switch c {
        case .gone(let t):
            guard !isWindowPart(c), window(t, snap) == nil else { return nil }
            target = t
        case .not(let inner):
            switch inner {
            case .exists(let t):
                guard window(t, snap) == nil, !isWindowPart(inner) else { return nil }
                target = t
            case .contains(let t, _):
                if let why = unreadText(inner, snap) { return why }
                target = t
            default:
                return nil
            }
        default:
            return nil
        }
        guard let t = target else { return nil }
        let dialog = Resolver.blockingDialog(snap)
        let blocked = Resolver.blockedBySheet(snap)
        let windowRefs: Set<String>? = t.window.map(Resolver.matchers.matcher).map { m in
            Set(snap.windows.filter { m.score([$0.title]) != nil }.map(\.ref))
        }
        if let cut = snap.elements.first(where: { el in
            guard (el.hiddenRows ?? 0) > 0 else { return false }
            if let windowRefs, !windowRefs.isEmpty, let w = el.windowRef, !windowRefs.contains(w) { return false }
            if blocked.contains(el.ref) { return false }
            if let dialog, let w = el.windowRef, w != dialog,
               !Resolver.insideSheetShownAs(dialog, el, in: snap), !Resolver.isSheetShownAs(dialog, el, in: snap) { return false }
            return true
        }), let rows = cut.hiddenRows {
            return "\(rows) rows of \(cut.ref) are out of view and were not read, so absence is unproven"
        }
        return nil
    }

    /// How many elements a read that has to prove absence may hold, when a default read was cut at its limit.
    static let wideElements = SnapshotOptions().maxElements * 4

    /// Why a `contains` part that does not hold may still hold on what the snapshot did not read: rows of a long
    /// collection out of view, or a walk cut short. Nil when everything it reads was read.
    static func unreadText(_ c: Condition, _ snap: Snapshot) -> String? {
        guard case .contains(let t, _) = c else { return nil }
        let partial = snap.truncated ? partlyRead + ", so the text may be in what was not read" : nil
        let read: [UIElement]
        if let w = window(t, snap) {
            read = snap.elements.filter { $0.windowRef == w.ref }
        } else if let el = firstElement(t, snap) {
            read = inside(el, snap)
        } else {
            return partial
        }
        if let cut = read.first(where: { ($0.hiddenRows ?? 0) > 0 }), let rows = cut.hiddenRows {
            return "\(rows) rows of \(cut.ref) are out of view and were not read"
        }
        return partial
    }

    /// Three-state verdict for deterministic condition evaluation so unreadable UI never collapses into `false`.
    public enum ConditionVerdict: Equatable, Sendable {
        case `true`
        case `false`
        case unknown(String)
    }

    /// Evaluates a deterministic condition against the current UI, preserving `.unknown` when the UI was unreadable.
    public func evaluateVerdict(_ c: Condition, app: AppRef, canvas: CanvasFrame? = nil,
                                allowSessionWrittenFiles: Bool = false) async -> ConditionVerdict {
        guard c.isDeterministic else { return .unknown("condition is not deterministic") }
        var bound: [Int: ElementHandle] = [:]
        let verdict = await look(c.parts, app: app, bound: &bound, quick: true, everyWindow: false, canvas: canvas,
                                 allowSessionWrittenFiles: allowSessionWrittenFiles)
        if verdict.met { return .true }
        if let why = verdict.unreadable { return .unknown(why) }
        if !verdict.firm { return .unknown(Self.partialRead) }
        if let snap = verdict.snapshot {
            if snap.unanswered { return .unknown(Self.partialRead) }
            if snap.truncated, let unmet = verdict.unmet,
               let target = Self.elementTarget(unmet), Self.firstElement(target, snap) == nil {
                return .unknown(Self.partialRead)
            }
        }
        return .false
    }

    /// One evaluation of a deterministic condition against the current UI. A window missing from a window list that
    /// was cut short counts as absent only after a full snapshot confirmed it, when that absence would make the
    /// condition hold.
    public func evaluate(_ c: Condition, app: AppRef, canvas: CanvasFrame? = nil, allowSessionWrittenFiles: Bool = false) async -> Bool {
        await evaluateVerdict(c, app: app, canvas: canvas, allowSessionWrittenFiles: allowSessionWrittenFiles) == .true
    }

    /// Evaluates all parts at one instant on at most one snapshot. File and frontmost parts need no UI and go first.
    /// With `quick`, a part bound to an element reads that element alone and window parts read the window list alone;
    /// whatever that leaves undecided is settled on one full snapshot, which also binds the elements it finds.
    func look(_ parts: [Condition], app: AppRef, bound: inout [Int: ElementHandle], quick: Bool, everyWindow: Bool = false,
              goneWindowIds: [Int: [UInt32]] = [:], canvas: CanvasFrame? = nil, allowSessionWrittenFiles: Bool = false) async -> Verdict {
        var open: [Int] = []
        var notYet: Condition?
        var unreadablePart: (Condition, String)?
        func met(_ snap: Snapshot? = nil) -> Verdict {
            unreadablePart.map { Verdict(met: false, unmet: $0.0, snapshot: snap, unreadable: $0.1) } ?? Verdict(met: true, snapshot: snap)
        }
        for (i, part) in parts.enumerated() {
            switch part {
            case .fileExists, .fileContains, .frontmost:
                let file = await holdsWithoutUI(part, allowSessionWrittenFiles: allowSessionWrittenFiles)
                if !file.holds { return Verdict(met: false, unmet: part, note: file.note) }
            case .styled(.none, let text, let traits):
                do {
                    let style = try await desktop.textStyle(app, element: nil, text: text)
                    if style.matches(traits) { break }
                    // A trait that cannot be read is told only once every other part has been read: a part that fails wins.
                    if let why = style.unreadable(traits) { unreadablePart = unreadablePart ?? (part, why); break }
                    return Verdict(met: false, unmet: part)
                } catch {
                    unreadablePart = unreadablePart ?? (part, "could not read text style: \(error)")
                    break
                }
            case .check, .all:
                return Verdict(met: false, unmet: part)
            case .regionChanged:
                return Verdict(met: false, unmet: part, unreadable: "region_changed requires a pre-action baseline")
            case .valueEquals, .focused:
                guard quick, let handle = bound[i], let el = await desktop.refresh(handle, app: app) else {
                    open.append(i)
                    continue
                }
                if Self.holds(part, for: el) {
                    // A cell repeats the text of an editor open on it before the edit is committed.
                    guard case .valueEquals = part, el.role == "AXCell", let focused = await desktop.focusedElement(app),
                          Self.editing(focused, in: el) else { continue }
                    if notYet == nil { notYet = part }
                    continue
                }
                // A read of one element may not say that it has focus: the focused element, read alone too, decides.
                if case .focused = part, let focused = await desktop.focusedElement(app), Self.same(focused, el) { continue }
                if notYet == nil { notYet = part }
            default:
                open.append(i)
            }
        }
        if let notYet { return Verdict(met: false, firm: false, unmet: notYet) }
        if open.isEmpty { return met() }

        // Zero-IPC WindowServer fast-path for `.windowGone` / `gone w#`: while the closing window's CGWindowID is
        // still on screen in WindowServer (~0.2 ms), avoid stalling on slow AX window-list IPC during modal teardown.
        if quick {
            for i in open {
                guard let ids = goneWindowIds[i], !ids.isEmpty else { continue }
                for wid in ids {
                    if await desktop.windowExists(id: wid) == true {
                        return Verdict(met: false, firm: true, unmet: parts[i])
                    }
                }
            }
        }

        // The window list read by itself, once read (nil inside: it could not be read).
        var list: Snapshot??
        if quick, open.allSatisfy({ Self.isWindowPart(parts[$0]) }) {
            // A window that is listed is there; one that is not may be missing from a list that was cut short or could
            // not be read at all.
            let listed = try? await desktop.snapshot(app, options: SnapshotOptions(allWindows: true, maxElements: 0))
            list = .some(listed)
            let read = open.map { i -> (part: Condition, holds: Bool, firm: Bool) in
                let present = listed.map { Self.windowListed(parts[i], $0) } ?? false
                return (parts[i], present == Self.awaitsPresence(parts[i]), present || listed.map { !$0.truncated && !$0.unanswered } == true)
            }
            let missed = read.filter { !$0.holds }
            if let miss = missed.first(where: \.firm) ?? missed.first { return Verdict(met: false, firm: miss.firm, unmet: miss.part) }
            if read.allSatisfy(\.firm) { return met() }
            if listed?.unanswered == true {
                let unfirm = read.first(where: { !$0.firm })?.part ?? parts[open[0]]
                return Verdict(met: false, firm: false, unmet: unfirm, snapshot: listed, unreadable: Self.partialRead)
            }
        }

        guard var snap = try? await desktop.snapshot(app, options: SnapshotOptions(walkAllWindows: everyWindow)) else {
            return Verdict(met: false, firm: false, unmet: parts[open[0]], unreadable: "could not read the app snapshot")
        }
        // A default snapshot lists the app's other documents without reading them. An element named by its ref may
        // lie in one of them: absent from this read is then not gone, and not found is not missing, so every window
        // is read before either is concluded. An element named by role or label is looked for where the work is (the
        // window in use, the main window, dialogs and panels): a table of that name in another document is not it.
        if snap.windows.contains(where: { !$0.walked }), open.contains(where: { i in
            guard let target = Self.elementTarget(parts[i]), target.ref != nil else { return false }
            return Self.firstElement(target, snap) == nil
        }), let whole = try? await desktop.snapshot(app, options: SnapshotOptions(walkAllWindows: true)) {
            snap = whole
        }
        // Absence is concluded only from a read that holds everything: one cut at the element limit is read again
        // with room for more, and one the app did not finish answering proves nothing absent (below). A wider read of an
        // app that did not answer, or that did not even list its windows, would wait for it again.
        if snap.truncated, !snap.unanswered, !snap.windows.isEmpty, open.contains(where: { Self.holdsByAbsence(parts[$0], snap) }),
           let wide = try? await desktop.snapshot(app, options: SnapshotOptions(maxElements: Self.wideElements, walkAllWindows: true)),
           !wide.truncated || wide.elements.count > snap.elements.count {
            snap = wide
        }
        decorate?(&snap)
        for i in open {
            bound[i] = Self.refreshable(parts[i]).flatMap { Self.firstElement($0, snap) }.map { ElementHandle(snapshotId: snap.id, ref: $0.ref) }
        }
        let front = Self.frontWindowAlone(snap)
        var unproven: Condition?
        for i in open {
            let part = parts[i]
            let outcome = await evaluatePart(part, in: snap, front: front, app: app, list: &list, canvas: canvas,
                                             allowSessionWrittenFiles: allowSessionWrittenFiles)
            if outcome.holds { continue }
            if let why = outcome.unreadable {
                if outcome.deferUnreadable {
                    unreadablePart = unreadablePart ?? (part, why)
                    continue
                }
                return Verdict(met: false, firm: outcome.firm, unmet: part, snapshot: snap, unreadable: why)
            }
            if outcome.unproven {
                if unproven == nil { unproven = part }
                continue
            }
            return Verdict(met: false, unmet: part, snapshot: snap, note: outcome.note)
        }
        // Not firm: a later look may read the app in full.
        if let unproven { return Verdict(met: false, firm: false, unmet: unproven, snapshot: snap, unreadable: Self.partialRead) }
        return met(snap)
    }

    private struct PartOutcome {
        var holds: Bool
        var unproven = false
        var unreadable: String?
        var deferUnreadable = false
        var firm = true
        var note: String?
    }

    private func evaluatePart(_ part: Condition, in snap: Snapshot, front: Snapshot?, app: AppRef,
                              list: inout Snapshot??, canvas: CanvasFrame? = nil, allowSessionWrittenFiles: Bool = false) async -> PartOutcome {
        if (snap.truncated || snap.unanswered), Self.holdsByAbsence(part, snap) {
            // A window list read by itself is complete even when the element walk was cut.
            if Self.isWindowPart(part) {
                if list == nil { list = .some(try? await desktop.snapshot(app, options: SnapshotOptions(allWindows: true, maxElements: 0))) }
                if let listed = list ?? nil, !listed.truncated, !listed.unanswered, Self.windowHolds(part, listed) { return PartOutcome(holds: true) }
            } else if case .not(let inner) = part, Self.isWindowPart(inner) {
                if list == nil { list = .some(try? await desktop.snapshot(app, options: SnapshotOptions(allWindows: true, maxElements: 0))) }
                if let listed = list ?? nil, !listed.truncated, !listed.unanswered { return PartOutcome(holds: !Self.windowHolds(inner, listed)) }
            }
            return PartOutcome(holds: false, unproven: true, firm: false)
        }
        if let culled = Self.culledForAbsence(part, snap), Self.holdsByAbsence(part, snap) {
            return PartOutcome(holds: false, unreadable: culled, firm: false)
        }
        switch part {
        case .fileExists, .fileContains, .frontmost:
            let file = await holdsWithoutUI(part, allowSessionWrittenFiles: allowSessionWrittenFiles)
            return PartOutcome(holds: file.holds, note: file.note)
        case .windowAppears, .windowGone:
            return PartOutcome(holds: Self.windowHolds(part, snap))
        case .colorIs(let target, let spec):
            let res = await showsColour(target, spec, in: snap, app: app, canvas: canvas)
            return PartOutcome(holds: res.matched, unreadable: res.unreadable)
        case .regionColor(let target, let spec):
            let res = await showsRegionColour(target, spec, in: snap, app: app, canvas: canvas)
            return PartOutcome(holds: res.matched, unreadable: res.unreadable)
        case .ocrContains(let target, let text):
            let ocr = await checkOCRContains(target, text, in: snap, app: app, canvas: canvas)
            return PartOutcome(holds: ocr.matched, unreadable: ocr.unreadable)
        case .visualMatch(let target, let path, let minScore):
            let vm = await checkVisualMatch(target, path: path, minScore: minScore, in: snap, app: app, canvas: canvas)
            return PartOutcome(holds: vm.matched, unreadable: vm.unreadable, note: vm.note)
        case .styled(let target, let text, let traits):
            if let target {
                guard let el = Self.styleSubject(target, text: text, snap) else {
                    return PartOutcome(holds: false, unreadable: "could not resolve target \(target.description) for style check", deferUnreadable: true)
                }
                do {
                    let style = try await desktop.textStyle(app, element: ElementHandle(snapshotId: snap.id, ref: el.ref), text: text)
                    if style.matches(traits) { return PartOutcome(holds: true) }
                    if let why = style.unreadable(traits) { return PartOutcome(holds: false, unreadable: why, deferUnreadable: true) }
                    return PartOutcome(holds: false)
                } catch {
                    return PartOutcome(holds: false, unreadable: "could not read text style: \(error)", deferUnreadable: true)
                }
            } else {
                do {
                    let style = try await desktop.textStyle(app, element: nil, text: text)
                    if style.matches(traits) { return PartOutcome(holds: true) }
                    if let why = style.unreadable(traits) { return PartOutcome(holds: false, unreadable: why, deferUnreadable: true) }
                    return PartOutcome(holds: false)
                } catch {
                    return PartOutcome(holds: false, unreadable: "could not read text style: \(error)", deferUnreadable: true)
                }
            }
        case .all(let cs):
            for sub in cs {
                let r = await evaluatePart(sub, in: snap, front: front, app: app, list: &list, canvas: canvas,
                                           allowSessionWrittenFiles: allowSessionWrittenFiles)
                if !r.holds { return r }
            }
            return PartOutcome(holds: true)
        case .any(let cs):
            var firstUnproven: PartOutcome?
            var firstUnreadable: PartOutcome?
            for sub in cs {
                let r = await evaluatePart(sub, in: snap, front: front, app: app, list: &list, canvas: canvas,
                                           allowSessionWrittenFiles: allowSessionWrittenFiles)
                if r.holds { return PartOutcome(holds: true) }
                if r.unreadable != nil, firstUnreadable == nil { firstUnreadable = r }
                if r.unproven, firstUnproven == nil { firstUnproven = r }
            }
            return firstUnreadable ?? firstUnproven ?? PartOutcome(holds: false)
        case .not(let inner):
            // Negation of absence-sensitive checks requires complete observation (never satisfied on truncated/unanswered reads).
            if snap.unanswered {
                return PartOutcome(holds: false, unproven: true, unreadable: Self.partialRead, firm: false)
            }
            if case .ocrContains(let target, let text) = inner {
                let ocr = await checkOCRContains(target, text, in: snap, app: app, canvas: canvas)
                if let why = ocr.unreadable { return PartOutcome(holds: false, unreadable: why, firm: false) }
                return PartOutcome(holds: !ocr.matched)
            }
            if case .windowAppears = inner {
                if snap.truncated {
                    if list == nil { list = .some(try? await desktop.snapshot(app, options: SnapshotOptions(allWindows: true, maxElements: 0))) }
                    if let listed = list ?? nil, !listed.truncated, !listed.unanswered { return PartOutcome(holds: !Self.windowHolds(inner, listed)) }
                    return PartOutcome(holds: false, unproven: true, firm: false)
                }
                return PartOutcome(holds: !Self.windowHolds(inner, snap))
            }
            let r = await evaluatePart(inner, in: snap, front: front, app: app, list: &list, canvas: canvas,
                                       allowSessionWrittenFiles: allowSessionWrittenFiles)
            if r.unproven { return PartOutcome(holds: false, unproven: true, firm: false) }
            if let why = r.unreadable { return PartOutcome(holds: false, unreadable: why, firm: false) }
            return PartOutcome(holds: !r.holds)
        default:
            // With a dialog in front, its own window usually holds the answer.
            let holds = (Self.positive(part) && front.map { Self.evaluateElements(part, $0) } == true) || Self.evaluateElements(part, snap)
            if holds { return PartOutcome(holds: true) }
            let cut = Self.cutValues(part, snap)
            if !cut.isEmpty {
                let (whole, unread) = await uncut(cut, in: snap, app: app)
                if Self.evaluateElements(part, whole) { return PartOutcome(holds: true) }
                if let el = unread.first {
                    let why = "\(el.ref) shows only the first \(Self.shownValueLimit) characters of its text and the rest could not be read"
                    return PartOutcome(holds: false, unreadable: why)
                }
            }
            if let why = Self.unreadText(part, snap) {
                return PartOutcome(holds: false, unreadable: why)
            }
            return PartOutcome(holds: false)
        }
    }

    /// A snapshot shows at most this much of an element's value, followed by "…". The native snapshot cuts at exactly
    /// this length, which is how a cut value is told from text that happens to end in "…".
    public static let shownValueLimit = 20_000

    static func isCut(_ value: String?) -> Bool { value.map { $0.count == shownValueLimit + 1 && $0.hasSuffix("…") } ?? false }

    /// The elements a text condition reads whose value the snapshot shows only in part: text beyond that part cannot
    /// be found in the snapshot.
    static func cutValues(_ c: Condition, _ snap: Snapshot) -> [UIElement] {
        let read: [UIElement]
        switch c {
        case .valueEquals(let t, _): read = firstElement(t, snap).map { [$0] } ?? []
        case .contains(let t, _):
            if let w = window(t, snap) { read = snap.elements.filter { $0.windowRef == w.ref } } else { read = firstElement(t, snap).map { inside($0, snap) } ?? [] }
        default: read = []
        }
        return read.filter { isCut($0.value) }
    }

    /// How many long values one look reads again (text areas are few; a table has no cells that long).
    static let wholeValueReads = 6

    /// `snap` with the whole value of each of `cut`, read from the element itself, and the elements that could not
    /// be read whole.
    private func uncut(_ cut: [UIElement], in snap: Snapshot, app: AppRef) async -> (Snapshot, unread: [UIElement]) {
        var whole = snap
        var unread = Array(cut.dropFirst(Self.wholeValueReads))
        for el in cut.prefix(Self.wholeValueReads) {
            guard let value = await desktop.refresh(ElementHandle(snapshotId: snap.id, ref: el.ref), app: app)?.value, !Self.isCut(value),
                  let i = whole.elements.firstIndex(where: { $0.ref == el.ref }) else {
                unread.append(el)
                continue
            }
            whole.elements[i].value = value
        }
        return (whole, unread)
    }

    private func holdsWithoutUI(_ c: Condition, allowSessionWrittenFiles: Bool = false) async -> (holds: Bool, note: String?) {
        switch c {
        case .fileExists(let path):
            // A file the operation watches must have been written since it started; an older copy proves nothing. An
            // app that writes in place shows the file long before it is whole, so a write counts once it has stopped.
            if let before = OperationContext.current?.files.baseline(path) {
                guard let now = desktop.fileStamp(path) else { return (false, nil) }
                if FileStamp.written(before: before, now: now) {
                    if Self.writeSettled(now, quietMs: quietMs(path, now)) {
                        if (now.size ?? 0) > 0 { onFileWriteVerified?(path, now) }
                        return (true, nil)
                    }
                    return (false, "the file was still being written")
                }
                // Explicit `act` idempotence on no-op re-saves: only files whose fresh write was proven earlier on
                // this same `TaskEngine` instance (non-empty and matching exact stamp) may satisfy `fileExists`.
                if allowSessionWrittenFiles, let prior = sessionWrittenFile?(path), (now.size ?? 0) > 0, now == prior {
                    return (true, nil)
                }
                // An older copy is there: said so, since "no such file" is what the wait would otherwise seem to mean.
                return (false, "the file exists, but this call has not written it")
            }
            return (desktop.fileExists(path), nil)
        case .fileContains(let path, let text):
            // What an older copy holds proves nothing either: the file is read once the operation has written it.
            if OperationContext.current?.files.baseline(path) != nil {
                let written = await holdsWithoutUI(.fileExists(path), allowSessionWrittenFiles: allowSessionWrittenFiles)
                guard written.holds else { return written }
            }
            return (desktop.fileText(path).map { GoalContract.contains($0, text) } ?? false, nil)
        case .frontmost(let name):
            guard let f = await desktop.frontmostApp() else { return (false, nil) }
            return (Resolver.labelScore(pattern: name, names: [f.name, f.bundleId ?? ""]) != nil, nil)
        default:
            return (false, nil)
        }
    }

    /// How long a written file must go unchanged before it counts as the file: longer while it is still empty, which
    /// is how an in-place writer starts.
    static let writeQuietMs = 300.0
    static let emptyFileQuietMs = 1500.0

    static func writeSettled(_ stamp: FileStamp, quietMs: Double) -> Bool {
        quietMs >= (stamp.size == 0 ? emptyFileQuietMs : writeQuietMs)
    }

    /// How long the file has gone unchanged: since its modification time, or since this hub first saw its current
    /// stamp (which also holds when the modification time comes from a clock that is off), whichever is longer.
    private func quietMs(_ path: String, _ stamp: FileStamp) -> Double {
        let seen: Double = lock.withLock {
            if let s = fileSeen[path], s.stamp == stamp { return Self.ms(since: s.since) }
            fileSeen[path] = (stamp, .now())
            return 0
        }
        return max(seen, stamp.modified.map { Date().timeIntervalSince($0) * 1000 } ?? 0)
    }

    static func isWindowPart(_ c: Condition) -> Bool {
        switch c {
        case .windowAppears, .windowGone: return true
        // A window named by its ref is there while the window list holds it, however much of its content was read.
        case .exists(let t), .gone(let t): return windowRef(t) != nil
        default: return false
        }
    }

    /// The window a target names by its bare ref (`w2`), if it names one.
    static func windowRef(_ t: Target) -> String? {
        guard let ref = t.ref, t.relative == nil, t.role == nil, t.label == nil, t.identifier == nil, t.mark == nil,
              ref.hasPrefix("w"), ref.count > 1, ref.dropFirst().allSatisfy(\.isNumber) else { return nil }
        return ref
    }

    static func isFilePart(_ c: Condition?) -> Bool {
        switch c {
        case .fileExists?, .fileContains?: return true
        default: return false
        }
    }

    /// Matches a window against `pattern`, falling back to a direct unanchored case-insensitive regex match when
    /// `Resolver.foldPattern(pattern)` drops every character (e.g. a bare `"."` regex wildcard stripped by `edgeMarks`).
    static func windowMatches(_ pattern: String, _ w: WindowInfo) -> Bool {
        if Resolver.windowMatches(pattern, w) { return true }
        guard !pattern.isEmpty, Resolver.foldPattern(pattern).isEmpty,
              let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return false
        }
        let names = [w.title, w.subrole ?? "", w.role]
        return names.contains { name in
            !name.isEmpty && re.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
        }
    }

    static func windowListed(_ c: Condition, _ snap: Snapshot) -> Bool {
        switch c {
        case .windowAppears(let pattern), .windowGone(let pattern):
            return snap.windows.contains { Self.windowMatches(pattern, $0) }
        case .exists(let t), .gone(let t):
            return windowRef(t).map { ref in snap.windows.contains { $0.ref == ref } } ?? false
        default:
            return false
        }
    }

    static func awaitsPresence(_ c: Condition) -> Bool {
        switch c {
        case .windowAppears, .exists: return true
        default: return false
        }
    }

    /// WindowServer IDs of windows known from `seed` (or target anchor) that a `.windowGone` / `gone w#` part waits
    /// to close. Non-empty only when every matching window in `seed` has a concrete `windowId`.
    static func watchedGoneWindowIds(_ part: Condition, in seed: Snapshot?) -> [UInt32]? {
        switch part {
        case .windowGone(let pattern):
            guard let seed else { return nil }
            let matched = seed.windows.filter { Self.windowMatches(pattern, $0) }
            guard !matched.isEmpty else { return nil }
            let ids = matched.compactMap(\.windowId)
            return ids.count == matched.count ? ids : nil
        case .gone(let t):
            guard let ref = windowRef(t) else { return nil }
            if case .window(let id?, _, _)? = t.anchor { return [id] }
            if let id = seed?.window(ref)?.windowId { return [id] }
            return nil
        default:
            return nil
        }
    }

    static func windowHolds(_ c: Condition, _ snap: Snapshot) -> Bool { windowListed(c, snap) == awaitsPresence(c) }

    /// The focused window by itself when it is not the main window (a dialog or panel in front).
    static func frontWindowAlone(_ s: Snapshot) -> Snapshot? {
        guard s.windows.count > 1, let front = s.windows.first(where: \.isFocused), !front.isMain else { return nil }
        var alone = s
        alone.windows = [front]
        alone.elements = s.elements.filter { $0.windowRef == front.ref }
        return alone
    }

    /// The target of a part that one element's own attributes decide (its value, its focus), when it names that
    /// element by ref: such an element can be read again without walking the tree.
    /// The element a condition is about, for conditions that are decided by finding it (or by not finding it).
    static func elementTarget(_ c: Condition) -> Target? {
        switch c {
        case .exists(let t), .gone(let t), .valueEquals(let t, _), .focused(let t), .contains(let t, _): return t.mark == nil ? t : nil
        default: return nil
        }
    }

    static func refreshable(_ c: Condition) -> Target? {
        switch c {
        case .valueEquals(let t, _), .focused(let t):
            let bare = t.ref != nil && t.role == nil && t.label == nil && t.identifier == nil && t.text == nil
            return bare && t.mark == nil && t.relative == nil && t.point == nil ? t : nil
        default:
            return nil
        }
    }

    /// Whether two reads show one element: the same role at the same place, under the same identifier where both state one.
    static func same(_ a: UIElement, _ b: UIElement) -> Bool {
        guard a.role == b.role, let frame = a.frame, frame == b.frame else { return false }
        return a.identifier == nil || b.identifier == nil || a.identifier == b.identifier
    }

    /// Whether an element by itself satisfies a value or focus condition on it.
    static func holds(_ c: Condition, for el: UIElement) -> Bool {
        switch c {
        case .valueEquals(_, let v):
            return shows(el.value, v) || (el.value?.isEmpty ?? true) && shownInLabel(el, v)
        case .focused:
            // List rows and cells show the user's choice by selection; they rarely take keyboard focus themselves.
            return el.focused || (el.selected && !["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(el.role))
        default:
            return false
        }
    }

    private func showsColour(_ target: Target, _ spec: String, in snap: Snapshot, app: AppRef, canvas: CanvasFrame? = nil) async -> (matched: Bool, unreadable: String?) {
        guard let parsed = ColourSample.parseSpec(spec), let want = ColourSample.parse(parsed.hex) else { return (false, nil) }
        // A colour well states its colour exactly ("rgb 1 0 0 1"); its few pixels are drawn in the display's space.
        if target.relative == nil, target.canvasTarget == nil, let well = Self.firstElement(target, snap),
           well.role == "AXColorWell", let comp = ColourPanel.components(well.value) {
            if let tol = parsed.deltaE {
                return (ColourSample.matches((comp.r, comp.g, comp.b), want, deltaETolerance: tol) && comp.a > 0.99, nil)
            }
            return (Self.shows(well.value, parsed.hex), nil)
        }
        let resolvedCanvas = canvas ?? activeCanvas?(app)
        guard let region = Self.colourRegionInfo(target, snap, canvas: resolvedCanvas) else {
            return (false, "could not resolve target geometry for colour check")
        }
        // Fast path: GPU-cropped sampleColor when supported by the desktop.
        if let wid = region.windowId, let norm = region.normalizedRect,
           let probe = try? await desktop.sampleColor(windowId: wid, normalizedRect: norm) {
            return (matchesColour(probe.rgb, want, deltaE: parsed.deltaE), nil)
        }
        guard let c = await colour(region.rect, window: region.windowId, app: app) else {
            return (false, "could not capture pixels for colour check")
        }
        return (matchesColour(c, want, deltaE: parsed.deltaE), nil)
    }

    private func showsRegionColour(_ target: Target, _ spec: String, in snap: Snapshot, app: AppRef, canvas: CanvasFrame? = nil) async -> (matched: Bool, unreadable: String?) {
        guard let parsed = ColourSample.parseSpec(spec), let want = ColourSample.parse(parsed.hex) else { return (false, nil) }
        let resolvedCanvas = canvas ?? activeCanvas?(app)
        guard let region = Self.colourRegionInfo(target, snap, canvas: resolvedCanvas) else {
            return (false, "could not resolve target geometry for colour check")
        }
        // Fast path: GPU-cropped sampleColor when supported by the desktop.
        if let wid = region.windowId, let norm = region.normalizedRect,
           let probe = try? await desktop.sampleColor(windowId: wid, normalizedRect: norm) {
            return (matchesColour(probe.rgb, want, deltaE: parsed.deltaE), nil)
        }
        guard let image = try? await desktop.capture(.window(app, windowId: region.windowId)) else {
            return (false, "could not capture window pixels for region colour check")
        }
        let m = RowHighlight.mean(region.rect, image)
        if let m {
            let avg = (r: Int(m[0].rounded()), g: Int(m[1].rounded()), b: Int(m[2].rounded()))
            if matchesColour(avg, want, deltaE: parsed.deltaE) { return (true, nil) }
        }
        let med = ColourSample.median(in: image, rect: region.rect)
        if let med, matchesColour(med, want, deltaE: parsed.deltaE) { return (true, nil) }
        if m == nil && med == nil {
            return (false, "captured region contained no sampleable pixels")
        }
        return (false, nil)
    }

    private func checkOCRContains(_ target: Target?, _ text: String, in snap: Snapshot, app: AppRef, canvas: CanvasFrame? = nil) async -> (matched: Bool, unreadable: String?) {
        let resolvedCanvas = canvas ?? activeCanvas?(app)
        let region: ScreenRect?
        if let target {
            region = Self.colourRegionInfo(target, snap, canvas: resolvedCanvas)?.rect ?? Self.firstElement(target, snap)?.frame ?? Self.window(target, snap)?.frame
        } else {
            region = snap.windows.first(where: \.isFocused)?.frame ?? snap.windows.first?.frame
        }
        guard let region, !region.isEmpty else {
            return (false, "no readable window or target region for ocr_contains")
        }
        guard let boxes = try? await desktop.ocr(region, in: app) else {
            return (false, "text recognition could not read the region")
        }
        let wanted = Resolver.drawn(text)
        guard !wanted.isEmpty else { return (false, nil) }
        for box in boxes {
            if Self.mentions(box.text, text) || Resolver.drawn(box.text).contains(wanted) { return (true, nil) }
        }
        let joined = boxes.map(\.text).joined(separator: " ")
        return (Self.mentions(joined, text) || Resolver.drawn(joined).contains(wanted), nil)
    }

    private func checkVisualMatch(_ target: Target?, path: String, minScore: Double, in snap: Snapshot, app: AppRef, canvas: CanvasFrame? = nil) async -> (matched: Bool, note: String?, unreadable: String?) {
        let resolvedCanvas = canvas ?? activeCanvas?(app)
        let wid: UInt32?
        let norm: ScreenRect?
        if let target {
            if let info = Self.colourRegionInfo(target, snap, canvas: resolvedCanvas) {
                wid = info.windowId
                norm = info.normalizedRect
            } else if let w = Self.window(target, snap) {
                wid = w.windowId
                norm = nil
            } else {
                return (false, nil, "no readable target region for visual_match")
            }
        } else if let c = resolvedCanvas {
            wid = c.windowId
            norm = c.normalizedRect
        } else {
            wid = (snap.windows.first(where: \.isFocused) ?? snap.windows.first)?.windowId
            norm = nil
        }
        guard let wid else {
            return (false, nil, "no readable window for visual_match")
        }
        do {
            let cmp = try await desktop.compareImage(windowId: wid, normalizedRect: norm, referencePath: path, keyFiles: [])
            if cmp.score >= minScore {
                return (true, cmp.summaryLine, nil)
            }
            return (false, "\(cmp.summaryLine) (need >= \(PlanDSL.number(minScore)))", nil)
        } catch {
            return (false, nil, "visual_match failed: \(error)")
        }
    }

    /// Screen rect, windowId, and window-normalized `0..1` rect (when available) for pixel/color sampling.
    static func colourRegionInfo(_ t: Target, _ s: Snapshot, canvas: CanvasFrame? = nil) -> (rect: ScreenRect, windowId: UInt32?, normalizedRect: ScreenRect?)? {
        func normalize(_ rect: ScreenRect, in winFrame: ScreenRect?) -> ScreenRect? {
            guard let wf = winFrame, wf.width > 1, wf.height > 1 else { return nil }
            let x0 = max(0.0, min(1.0, (rect.minX - wf.minX) / wf.width))
            let y0 = max(0.0, min(1.0, (rect.minY - wf.minY) / wf.height))
            let x1 = max(x0, min(1.0, (rect.maxX - wf.minX) / wf.width))
            let y1 = max(y0, min(1.0, (rect.maxY - wf.minY) / wf.height))
            let w = max(1.0 / wf.width, x1 - x0)
            let h = max(1.0 / wf.height, y1 - y0)
            return ScreenRect(x: min(x0, max(0, 1 - w)), y: min(y0, max(0, 1 - h)), width: min(1.0, w), height: min(1.0, h))
        }
        if t.canvasTarget != nil {
            guard let canvas, let resolved = try? Resolver.resolveCanvasTarget(t, canvas: canvas, in: s),
                  let rect = resolved.frame else { return nil }
            let win = s.windows.first { $0.windowId == canvas.windowId }
            return (rect, canvas.windowId, normalize(rect, in: win?.frame ?? canvas.windowFrame))
        }
        guard let (rect, wid) = colourRegion(t, s) else { return nil }
        let win = wid.flatMap { id in s.windows.first { $0.windowId == id } }
            ?? s.windows.first { $0.frame?.contains(rect.center) == true }
        return (rect, wid ?? win?.windowId, normalize(rect, in: win?.frame))
    }

    /// Where a colour check reads pixels: a relative point's small area, or the inner part of an element or window.
    static func colourRegion(_ t: Target, _ s: Snapshot) -> (ScreenRect, UInt32?)? {
        guard let t = try? Resolver.rebound(t, in: s, planning: nil) else { return nil }
        if t.relative != nil {
            guard let r = try? Resolver.relative(t, in: s) else { return nil }
            return (r.area, s.windows.first { $0.frame?.contains(r.point) == true }?.windowId)
        }
        if let ref = t.ref, let w = s.window(ref), let f = w.frame { return (f, w.windowId) }
        guard let el = firstElement(t, s), let f = el.frame else { return nil }
        return (f, el.windowRef.flatMap { s.window($0)?.windowId })
    }

    /// The median colour of a screen area, read from the app's own window (works while it is covered).
    /// A captured colour shows `want` when it matches it, or matches it as an app rendering without colour management
    /// shows it (its UI controls put the numbers on a wide-gamut display unconverted).
    func shows(_ c: (r: Int, g: Int, b: Int), _ want: (r: Int, g: Int, b: Int)) -> Bool {
        ColourSample.matches(c, want) || desktop.uncorrected(want).map { ColourSample.matches(c, $0) } == true
    }

    /// Matches `c` against `want` using perceptual CIEDE2000 when `deltaE` is set, or the default RGB ±10 tolerance when nil.
    func matchesColour(_ c: (r: Int, g: Int, b: Int), _ want: (r: Int, g: Int, b: Int), deltaE: Double?) -> Bool {
        guard let tol = deltaE else { return shows(c, want) }
        return ColourSample.matches(c, want, deltaETolerance: tol)
            || desktop.uncorrected(want).map { ColourSample.matches(c, $0, deltaETolerance: tol) } == true
    }

    func colour(_ rect: ScreenRect, window: UInt32?, app: AppRef) async -> (r: Int, g: Int, b: Int)? {
        guard let image = try? await desktop.capture(.window(app, windowId: window)) else { return nil }
        return ColourSample.median(in: image, rect: rect)
    }

    /// The numbers a displayed string can mean under either grouping convention ("1.234" is 1234 or 1.234; "1.5" is
    /// only 1.5), with direction marks and spaces that apps insert around numbers removed.
    static func numberReadings(_ raw: String) -> Set<Decimal> {
        let ignored = CharacterSet(charactersIn: "\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}\u{00A0}\u{202F} '’")
        let s = String(String.UnicodeScalarView(raw.unicodeScalars.filter { !ignored.contains($0) })).replacingOccurrences(of: "−", with: "-")
        guard s.range(of: #"^-?[0-9.,]*[0-9][0-9.,]*$"#, options: .regularExpression) != nil else { return [] }
        let negative = s.hasPrefix("-")
        let body = negative ? String(s.dropFirst()) : s
        var out = Set<Decimal>()
        for (group, decimal) in [(".", ","), (",", ".")] {
            let parts = body.components(separatedBy: decimal)
            guard parts.count <= 2, !(parts.count == 2 && parts[1].contains(group)) else { continue }
            let groups = parts[0].components(separatedBy: group)
            if groups.count > 1, !(groups[0].count >= 1 && groups[0].count <= 3 && groups.dropFirst().allSatisfy { $0.count == 3 }) { continue }
            let text = (negative ? "-" : "") + groups.joined() + (parts.count == 2 ? "." + parts[1] : "")
            if let d = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) { out.insert(d) }
        }
        return out
    }

    /// True when the condition can only be confirmed by finding something (no `gone` or `!` part), so one window suffices.
    static func positive(_ c: Condition) -> Bool {
        switch c {
        case .gone, .not: return false
        case .all(let cs), .any(let cs): return cs.allSatisfy(positive)
        default: return true
        }
    }

    static func firstElement(_ t: Target, _ snap: Snapshot) -> UIElement? {
        if !t.fallbacks.isEmpty {
            var primary = t
            primary.fallbacks = []
            for alt in [primary] + t.fallbacks {
                if let hit = firstElement(alt, snap) { return hit }
            }
            return nil
        }
        guard t.mark == nil else { return nil }
        if let ref = t.ref, t.role == nil, t.label == nil, t.scope == nil {
            guard let anchor = t.anchor else { return snap.element(ref) }
            return Resolver.locate(anchor, ref: ref, in: snap).flatMap { snap.element($0) }
        }
        return Resolver.candidates(for: t, in: snap).first?.element
    }

    /// The window a bare ref names (`w1`; by its anchor when the plan recorded one), or the window a window kind names
    /// (`@AXDialog`, `@AXWindow"Resize"`). Nil when the target names an element.
    static func window(_ t: Target, _ snap: Snapshot) -> WindowInfo? {
        if Resolver.namesWindowKind(t) { return Resolver.windows(for: t, in: snap).first }
        guard t.mark == nil, t.relative == nil, let ref = t.ref, t.role == nil, t.label == nil, t.identifier == nil else { return nil }
        switch t.anchor {
        case .window?: return Resolver.locate(t.anchor!, ref: ref, in: snap).flatMap { snap.window($0) }
        case .element?, .visualMark?: return nil
        case nil: return snap.element(ref) == nil ? snap.window(ref) : nil
        }
    }

    /// Trailing display unit on a single-number readout ("120 px", "35%", "24 pt", "2.0 m"), never multi-number strings ("120 x 80").
    static let singleUnitSuffix = try! NSRegularExpression(
        pattern: #"(?i)\s*(%|px|pt|pts|points?|punkte?|mm|cm|in|inch(?:es)?|m|em|rem|vw|vh|deg|°[cf]?|ms|s|sec|hz|khz|dpi|ppi|db|kb|mb|gb)\.?\s*$"#)

    /// Parses a single number optionally followed by one measurement unit; returns empty set for multi-number strings.
    static func unitNumberReadings(_ raw: String) -> (readings: Set<Decimal>, unit: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let plain = numberReadings(trimmed)
        if !plain.isEmpty { return (plain, nil) }
        let ns = trimmed as NSString
        guard let m = singleUnitSuffix.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) else {
            return ([], nil)
        }
        let body = ns.substring(to: m.range.location).trimmingCharacters(in: .whitespacesAndNewlines)
        let readings = numberReadings(body)
        guard !readings.isEmpty else { return ([], nil) }
        var unit = ns.substring(with: m.range(at: 1)).lowercased()
        if ["pts", "point", "points", "punkt", "punkte"].contains(unit) { unit = "pt" }
        if ["inch", "inches"].contains(unit) { unit = "in" }
        if unit == "sec" { unit = "s" }
        return (readings, unit)
    }

    /// Whether a shown value is the wanted one. A number must be the shown number, never part of a longer one
    /// ("7.006.561" is not in "7.006.561.234"), in any grouping or decimal convention. Unit-suffixed single numbers
    /// ("120 px", "35%", "24 pt", "2.0 m") match their numeric value while multi-number strings ("120 x 80") do not.
    static func shows(_ shown: String?, _ wanted: String) -> Bool {
        // A colour well shows "rgb 1 0 0 1" for "#FF0000".
        if let rgb = ColourSample.parse(wanted), let c = ColourPanel.components(shown) {
            return ColourSample.matches((c.r, c.g, c.b), rgb, tolerance: 3) && c.a > 0.99
        }
        let want = Resolver.fold(wanted), have = Resolver.fold(shown ?? "")
        let b = unitNumberReadings(wanted)
        if !b.readings.isEmpty {
            let a = unitNumberReadings(shown ?? "")
            let unitsCompatible = a.unit == nil || b.unit == nil || a.unit == b.unit
            return have == want || (unitsCompatible && !a.readings.isEmpty && !a.readings.isDisjoint(with: b.readings))
        }
        if have == want || have.contains(want) { return true }
        // Observations show a value on one line, so an expectation written from one has spaces where the text breaks
        // lines: it matches when only the whitespace differs (an expectation with its own line breaks stays exact).
        guard !wanted.contains("\n") else { return false }
        let w = oneLine(want)
        return !w.isEmpty && oneLine(have).contains(w)
    }

    static func oneLine(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    /// The element a style check reads: the target, or among several of a named role (a document's body and its header
    /// and footer fields) the one that shows the text.
    static func styleSubject(_ t: Target, text: String, _ snap: Snapshot) -> UIElement? {
        guard t.ref == nil, t.mark == nil else { return firstElement(t, snap) }
        let candidates = Resolver.candidates(for: t, in: snap).map(\.element)
        let want = Resolver.fold(text)
        return candidates.first { Resolver.fold($0.value ?? "").contains(want) } ?? candidates.first
    }

    /// Controls without a value attribute (spreadsheet cells, custom views) often lead their label with what they show
    /// ("12, Table 1, Row: 2, Column: 2"): only that leading item counts, never numbers further in. A spreadsheet
    /// cell's title is what it shows, also when nothing follows it; a decimal comma ("1,25") separates no items.
    static func shownInLabel(_ el: UIElement, _ wanted: String) -> Bool {
        guard let label = el.title ?? el.description, label.contains(", ") || Resolver.isGridCell(el),
              let lead = label.components(separatedBy: ", ").first else { return false }
        return Resolver.fold(lead) == Resolver.fold(wanted) || numberReadings(lead) == numberReadings(wanted) && !numberReadings(wanted).isEmpty
    }

    /// The text editor that has the keyboard inside a table, and the cells holding it: what they show is an edit in
    /// progress, which the table holds only once Return, Tab or a click elsewhere committed it. Handles both nested
    /// editors (under `AXCell`/`AXRow`/`AXTable`) and sibling-floated editors geometrically overlaid on an `AXCell`.
    static func uncommitted(_ snap: Snapshot) -> Set<String> {
        guard let ref = snap.focusedRef ?? snap.elements.first(where: \.focused)?.ref, let editor = snap.element(ref),
              textRoles.contains(editor.role) else { return [] }
        var held: Set<String> = [ref]
        var seen: Set<String> = [ref]
        var parent = editor.parentRef
        while let p = parent, seen.insert(p).inserted, let el = snap.element(p) {
            if el.role == "AXCell" { held.insert(p) }
            if ["AXRow", "AXTable", "AXOutline"].contains(el.role) { return held }
            parent = el.parentRef
        }
        // Fallback: sibling-floated cell editors (Qt/LibreOffice/Electron/Numbers) whose frame sits inside an AXCell.
        var floated: Set<String> = []
        for el in snap.elements where el.role == "AXCell" && el.windowRef == editor.windowRef && editing(editor, in: el) {
            floated.insert(el.ref)
        }
        if !floated.isEmpty {
            floated.insert(ref)
            return floated
        }
        return []
    }

    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox"]

    /// Whether `focused`, read alone, is an editor open on `cell`: it lies within the cell's frame.
    static func editing(_ focused: UIElement, in cell: UIElement) -> Bool {
        guard textRoles.contains(focused.role), let f = focused.frame, let c = cell.frame else { return false }
        return f.minX >= c.minX - 2 && f.minY >= c.minY - 2 && f.maxX <= c.maxX + 2 && f.maxY <= c.maxY + 2
    }

    /// `el` and everything inside it. A toolkit that lists a table's cells beside the table instead of under it gives
    /// the table no descendants: then what lies within its frame in the same window is inside it.
    static func inside(_ el: UIElement, _ snap: Snapshot) -> [UIElement] {
        var children: [String: [Int]] = [:]
        for (i, e) in snap.elements.enumerated() { if let p = e.parentRef { children[p, default: []].append(i) } }
        var found: [Int] = []
        var seen: Set<String> = [el.ref]
        var queue = [el.ref]
        while let ref = queue.popLast() {
            for i in children[ref] ?? [] where seen.insert(snap.elements[i].ref).inserted {
                found.append(i)
                queue.append(snap.elements[i].ref)
            }
        }
        if found.isEmpty, let frame = el.frame, frame.width > 0, frame.height > 0 {
            var ancestors = Set<String>()
            var parent = el.parentRef
            while let p = parent, ancestors.insert(p).inserted { parent = snap.element(p)?.parentRef }
            let area = ScreenRect(x: frame.x - 1, y: frame.y - 1, width: frame.width + 2, height: frame.height + 2)
            found = snap.elements.indices.filter { i in
                let e = snap.elements[i]
                guard e.ref != el.ref, e.windowRef == el.windowRef, !ancestors.contains(e.ref), let f = e.frame else { return false }
                return f.minX >= area.minX && f.minY >= area.minY && f.maxX <= area.maxX && f.maxY <= area.maxY
            }
        }
        return [el] + found.sorted().map { snap.elements[$0] }
    }

    /// A test for text that shows `wanted` somewhere in it, given the text as shown and folded (nil when `wanted` is
    /// empty). A number counts only as a whole number (12 is not in 112 or in 1.12); other text matches by its
    /// letters, whatever spacing and line breaks separate its words.
    static func mention(of wanted: String) -> ((_ shown: String, _ folded: String) -> Bool)? {
        let want = Resolver.fold(wanted)
        guard !want.isEmpty else { return nil }
        let numbers = numberReadings(wanted)
        if !numbers.isEmpty {
            let whole = "(?<![\\p{N}.,])" + NSRegularExpression.escapedPattern(for: want) + "(?![\\p{N}]|[.,]\\p{N})"
            return { shown, folded in !numberReadings(shown).isDisjoint(with: numbers) || folded.range(of: whole, options: .regularExpression) != nil }
        }
        let line = oneLine(want)
        return { _, folded in folded.contains(want) || oneLine(folded).contains(line) }
    }

    static func mentions(_ text: String, _ wanted: String) -> Bool { mention(of: wanted)?(text, Resolver.fold(text)) ?? false }

    /// Whether the elements show `wanted`. Text with tabs or line breaks is a block of cells: every cell of it must be
    /// shown, each by some element (a table shows a pasted block cell by cell), unless one element shows it whole.
    static func show(_ elements: [UIElement], title: String? = nil, _ wanted: String) -> Bool {
        let texts = ([title].compactMap { $0 } + elements.flatMap { [$0.value, $0.title, $0.description, $0.visibleText].compactMap { $0 } })
            .filter { !$0.isEmpty }.map { (shown: $0, folded: Resolver.fold($0)) }
        func shown(_ text: String) -> Bool {
            guard let mentioned = mention(of: text) else { return false }
            return texts.contains { mentioned($0.shown, $0.folded) }
        }
        if shown(wanted) { return true }
        let cells = Set(wanted.split(whereSeparator: { $0 == "\t" || $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        return cells.count > 1 && cells.allSatisfy(shown)
    }

    static func evaluateElements(_ c: Condition, _ snap: Snapshot) -> Bool {
        func first(_ t: Target) -> UIElement? { firstElement(t, snap) }
        switch c {
        case .exists(let t): return t.mark == nil && (window(t, snap) != nil || first(t) != nil)
        case .gone(let t): return t.mark == nil && window(t, snap) == nil && first(t) == nil
        case .valueEquals(let t, _):
            guard let el = first(t) else { return false }
            if !textRoles.contains(el.role), uncommitted(snap).contains(el.ref) { return false }
            return holds(c, for: el)
        case .contains(let t, let v):
            let pending = uncommitted(snap)
            if let w = window(t, snap) {
                return show(snap.elements.filter { $0.windowRef == w.ref && !pending.contains($0.ref) }, title: w.title, v)
            }
            guard let el = first(t) else { return false }
            // The editor itself shows what was typed into it.
            if textRoles.contains(el.role) { return show(inside(el, snap), v) }
            return show(inside(el, snap).filter { !pending.contains($0.ref) }, v)
        case .focused(let t):
            if let w = window(t, snap) { return w.isFocused }
            guard let el = first(t) else { return false }
            return holds(c, for: el)
        case .all(let cs): return cs.allSatisfy { evaluateElements($0, snap) }
        case .any(let cs): return cs.contains { evaluateElements($0, snap) }
        case .not(let inner):
            guard !snap.truncated, !snap.unanswered else { return false }
            return !evaluateElements(inner, snap)
        default: return false
        }
    }

    // MARK: Waiting

    /// Which evidence a part of a condition waits for: the UI and files, the watched pixels, or the visual model.
    enum Stage { case state, pixels, visual }

    static func stage(_ c: Condition) -> Stage {
        switch c {
        case .regionChanged: return .pixels
        case .check: return .visual
        case .exists(let t), .gone(let t), .colorIs(let t, _), .regionColor(let t, _): return t.hasNoVisualQuery ? .state : .visual
        case .ocrContains(let t, _), .visualMatch(let t, _, _): return (t?.hasNoVisualQuery ?? true) ? .state : .visual
        case .all(let cs), .any(let cs):
            if cs.contains(where: { stage($0) == .visual }) { return .visual }
            if cs.contains(where: { stage($0) == .pixels }) { return .pixels }
            return .state
        case .not(let inner): return stage(inner)
        default: return .state
        }
    }

    /// How long a "not yet" from cheap evidence may stand before a full snapshot is taken to confirm it.
    static let confirmAfterMs = 500.0

    /// Waits for `c`. `regionWatch` must have been started before the action for `changed`. With `settleMs` and
    /// `since` (the notification count before the action), a wait whose app reacted and then stayed silent for
    /// `settleMs` ends early: the expected change is not coming. A file that is still missing is never given up on that
    /// way (an export writes it without any notification). `seed` is the caller's latest snapshot: the elements the
    /// condition names by ref are found in it once and then read again alone, without a walk, whenever the app reports
    /// a change.
    ///
    /// The parts of a condition are checked together on one snapshot per look; once they hold, watched pixels and then
    /// visual questions are awaited within the time that is left. What could not be observed at all is reported as
    /// such (`Outcome.unobserved`, `Outcome.judgeUnavailable`), not as a screen that does not show it.
    /// `otherWindowSettleMs`: a window expectation, which otherwise gets its whole timeout (a heavy dialog can open well
    /// after the app's first reaction), gives up once a window came after `mark` and the app then stayed silent this
    /// long: the window the input opened is there, and it is not the one expected.
    /// `everyWindow`: the step acted in a document that is not the one in use, so what it expects is looked for in
    /// every window, as its target was.
    /// `silentDropMs`: when non-nil (strictly gated by the engine to repeatable uncertain background steps), gives up
    /// early if the app emitted zero notifications for this duration and attaches a fresh complete snapshot to `Outcome`.
    public func wait(_ c: Condition, app: AppRef, timeoutMs: Int, regionWatch: (any RegionWatch)? = nil, unwatched: Unwatched? = nil,
                     gatesIrreversible: Bool = false, settleMs: Double? = nil, since mark: Int? = nil,
                     from seed: Snapshot? = nil, otherWindowSettleMs: Double? = nil, everyWindow: Bool = false,
                     silentDropMs: Double? = nil, canvas: CanvasFrame? = nil, allowSessionWrittenFiles: Bool = false) async -> Outcome {
        let start = DispatchTime.now()
        func elapsed() -> Double { Self.ms(since: start) }
        let parts = c.parts
        let state = parts.filter { Self.stage($0) == .state }
        let later = parts.filter { Self.stage($0) != .state }
        func missed(_ part: Condition, _ detail: String?, _ usage: [ModelUsage]) -> Outcome {
            let own = detail ?? "\(part) not met"
            return Outcome(satisfied: false, ms: elapsed(), usage: usage, detail: parts.count > 1 && detail != nil ? "\(part) not met: \(own)" : own)
        }
        var snapshot: Snapshot?
        if !state.isEmpty {
            let o = await awaitState(state, of: c, app: app, timeoutMs: timeoutMs, settleMs: settleMs, mark: mark, seed: seed, start: start,
                                     otherWindowSettleMs: otherWindowSettleMs, everyWindow: everyWindow, silentDropMs: silentDropMs,
                                     canvas: canvas, allowSessionWrittenFiles: allowSessionWrittenFiles)
            guard o.satisfied else { return o }
            snapshot = later.isEmpty ? o.snapshot : nil
        }
        var usage: [ModelUsage] = []
        var unseen: String?
        for part in later where Self.stage(part) == .pixels {
            if Self.stopped { return Outcome(satisfied: false, ms: elapsed(), usage: usage, detail: "cancelled while waiting for \(c)") }
            var anywhere = false
            if case .regionChanged(nil) = part { anywhere = true }
            switch await awaitChange(regionWatch, app: app, timeoutMs: max(50, Double(timeoutMs) - elapsed()), settleMs: settleMs, mark: mark,
                                     windowsCount: anywhere, unwatched: unwatched) {
            case .seen: break
            case .unseen(let detail): return missed(part, detail, usage)
            case .unobservable(let detail): unseen = detail
            }
        }
        for part in later where Self.stage(part) == .visual {
            if Self.stopped { return Outcome(satisfied: false, ms: elapsed(), usage: usage, detail: "cancelled while waiting for \(c)") }
            let left = timeoutMs - Int(elapsed())
            let answer: Judged
            switch part {
            case .check(let question):
                answer = await judge(question, app: app, gatesIrreversible: gatesIrreversible, timeoutMs: left)
            case .exists(let target):
                answer = await judge("Is the following visible on the screen: \(target.mark ?? "")?", app: app, gatesIrreversible: gatesIrreversible, timeoutMs: left)
            case .gone(let target):
                answer = await judge("Is the following absent from the screen: \(target.mark ?? "")?", app: app, gatesIrreversible: gatesIrreversible, timeoutMs: left)
            case .colorIs(let target, let hex), .regionColor(let target, let hex):
                answer = await awaitMarkColour(target, hex, app: app, timeoutMs: Double(left))
            default:
                answer = Judged(yes: false)
            }
            usage += answer.usage
            if !answer.yes {
                var o = missed(part, answer.detail, usage)
                o.unobserved = answer.unasked
                o.judgeUnavailable = answer.unavailable
                return o
            }
        }
        return Outcome(satisfied: true, ms: elapsed(), usage: usage, detail: unseen, snapshot: snapshot, unobserved: unseen != nil)
    }

    private func awaitState(_ parts: [Condition], of c: Condition, app: AppRef, timeoutMs: Int, settleMs: Double?, mark: Int?,
                            seed: Snapshot?, start: DispatchTime, otherWindowSettleMs: Double? = nil, everyWindow: Bool = false,
                            silentDropMs: Double? = nil, canvas: CanvasFrame? = nil, allowSessionWrittenFiles: Bool = false) async -> Outcome {
        func elapsed() -> Double { Self.ms(since: start) }
        func met(_ v: Verdict) -> Outcome { Outcome(satisfied: true, ms: elapsed(), usage: [], detail: nil, snapshot: v.snapshot) }
        await listen(app)
        var bound: [Int: ElementHandle] = [:]
        var goneWindowIds: [Int: [UInt32]] = [:]
        for (i, part) in parts.enumerated() {
            if let seed {
                bound[i] = Self.refreshable(part).flatMap { Self.firstElement($0, seed) }.map { ElementHandle(snapshotId: seed.id, ref: $0.ref) }
            }
            if let ids = Self.watchedGoneWindowIds(part, in: seed) {
                goneWindowIds[i] = ids
            }
        }
        var seen = events(app)
        var judged = seen
        // The settle clock runs from changed content only: activation and focus follow from delivering the input.
        var content = contentEvents(app)
        var lastChange: Double? = mark.map { content > $0 } == true ? 0 : nil
        var verdict = await look(parts, app: app, bound: &bound, quick: true, everyWindow: everyWindow, goneWindowIds: goneWindowIds,
                                 canvas: canvas, allowSessionWrittenFiles: allowSessionWrittenFiles)
        if verdict.met { return met(verdict) }
        var lastLook = elapsed()
        var lastFirm = verdict.firm ? lastLook : 0
        // The notification count the last firm verdict had seen: a window that came or went since then is news.
        var firmSeen = verdict.firm ? seen : mark ?? seen
        var walkPollIndex = 0
        let filter = Self.wakeFilter(for: parts, settleActive: settleMs != nil || otherWindowSettleMs != nil)
        // A "not yet" that rests on cheap evidence alone is confirmed on a full snapshot before the wait gives up.
        func gaveUp(attachFreshSnapshot: Bool = false, _ why: (Condition) -> String) async -> Outcome {
            if !verdict.firm {
                verdict = await look(parts, app: app, bound: &bound, quick: false, everyWindow: everyWindow,
                                     canvas: canvas, allowSessionWrittenFiles: allowSessionWrittenFiles)
                if verdict.met { return met(verdict) }
            }
            var detail = why(verdict.unmet ?? c)
            if let note = verdict.note { detail += " (\(note))" }
            // What the text shows instead tells a replan what is left to change.
            if verdict.unreadable == nil, case .styled(let target, let text, _)? = verdict.unmet {
                let subject = target.flatMap { t in verdict.snapshot.flatMap { snap in Self.styleSubject(t, text: text, snap).map { ElementHandle(snapshotId: snap.id, ref: $0.ref) } } }
                if target == nil || subject != nil, let style = try? await desktop.textStyle(app, element: subject, text: text) {
                    detail += " (the text is \(style.summary))"
                }
            }
            var postSnap: Snapshot? = nil
            if attachFreshSnapshot {
                if let s = verdict.snapshot, !s.truncated, !s.unanswered {
                    postSnap = s
                } else if var fresh = try? await desktop.snapshot(app, options: SnapshotOptions(walkAllWindows: everyWindow)) {
                    decorate?(&fresh)
                    postSnap = fresh
                }
            }
            return Outcome(satisfied: false, ms: elapsed(), usage: [], detail: verdict.unreadable.map { "\(detail): \($0)" } ?? detail,
                           snapshot: postSnap, unobserved: verdict.unreadable != nil)
        }
        while true {
            let now = elapsed()
            if now >= Double(timeoutMs) { return await gaveUp { "timed out after \(timeoutMs) ms waiting for \($0)" } }
            // A look that walked the tree uses exponential backoff (25 → 50 → 120 → 250 → 400 ms); a single-element or
            // window-list check is cheap and polls every 40 ms.
            let walked = verdict.snapshot != nil
            let pollMs = walked ? Self.walkPollSchedule[min(walkPollIndex, Self.walkPollSchedule.count - 1)] : 20.0
            let gapMs = walked ? 4.0 : 0.0
            let settles = settleMs.flatMap { ms in Self.isFilePart(verdict.unmet) ? nil : lastChange.map { $0 + ms } }
            let silentDue: Double? = silentDropMs.flatMap { ms in
                guard let mark, seen == mark, lastChange == nil, !Self.isFilePart(verdict.unmet) else { return nil }
                return ms
            }
            let due = min(Double(timeoutMs), lastLook + (seen != judged ? gapMs : pollMs), settles ?? .infinity, silentDue ?? .infinity)
            // A window missing from a list that may be cut short is looked for on a full snapshot as soon as the app
            // reports that a window came or went.
            let windowNews = !verdict.firm && verdict.unmet.map(Self.isWindowPart) == true && windowsChanged(app, since: firmSeen)
            if due > now, !windowNews { await wake(app, after: seen, withinMs: due - now, kinds: filter) }
            if Self.stopped { return Outcome(satisfied: false, ms: elapsed(), usage: [], detail: "cancelled while waiting for \(c)") }
            seen = events(app)
            let changed = contentEvents(app)
            if changed != content {
                content = changed
                lastChange = elapsed()
                walkPollIndex = 0
            }
            let sinceLook = elapsed() - lastLook
            let eventDriven = seen != judged
            if windowNews || (eventDriven && sinceLook >= gapMs) || sinceLook >= pollMs {
                judged = events(app)
                if eventDriven || windowNews { walkPollIndex = 0 } else if walked { walkPollIndex = min(walkPollIndex + 1, Self.walkPollSchedule.count - 1) }
                verdict = await look(parts, app: app, bound: &bound, quick: !windowNews && elapsed() - lastFirm < Self.confirmAfterMs, everyWindow: everyWindow,
                                     goneWindowIds: goneWindowIds, canvas: canvas, allowSessionWrittenFiles: allowSessionWrittenFiles)
                if verdict.met { return met(verdict) }
                lastLook = elapsed()
                if verdict.firm {
                    lastFirm = lastLook
                    firmSeen = judged
                }
            }
            if let settleMs, !Self.isFilePart(verdict.unmet), let lastChange, elapsed() - lastChange >= settleMs {
                return await gaveUp { "the UI settled without \($0)" }
            }
            if let ms = otherWindowSettleMs, let mark, let unmet = verdict.unmet, case .windowAppears = unmet, windowsChanged(app, since: mark),
               let lastChange, elapsed() - lastChange >= ms {
                return await gaveUp { "another window opened and the UI settled without \($0)" }
            }
            if let silentDropMs, let mark, seen == mark, lastChange == nil, !Self.isFilePart(verdict.unmet), elapsed() >= silentDropMs {
                // Take a fresh complete snapshot at/after tAct + 2000 ms for background-drop reuse.
                verdict = await look(parts, app: app, bound: &bound, quick: false, everyWindow: everyWindow,
                                     canvas: canvas, allowSessionWrittenFiles: allowSessionWrittenFiles)
                if verdict.met { return met(verdict) }
                return await gaveUp(attachFreshSnapshot: true) { "the app stayed silent for \(Int(silentDropMs)) ms without \($0)" }
            }
        }
    }

    /// What a wait for changed pixels found.
    enum Change {
        case seen
        case unseen(String)
        /// Nothing watched the pixels and the app reported nothing: whether anything changed cannot be told.
        case unobservable(String)
    }

    /// How long the app's own report of a change is waited for when no pixel watch exists.
    static let unwatchedReactionMs = 100.0

    /// Why a step's pixels were not watched.
    public enum Unwatched: Sendable {
        /// The app showed no window: a window it opens is the change there is to see.
        case noWindow
        /// The screen capture did not start.
        case failed(String)

        var reason: String {
            switch self {
            case .noWindow: return "the app had no window to watch"
            case .failed(let why): return "the window's pixels could not be watched (\(why))"
            }
        }
    }

    /// Waits for the watched pixels to change. Without a watch (no screen recording, or a stream that never started),
    /// only content the app itself reports as changed after `mark` can stand in for the pixels. Such a report gets a
    /// moment to arrive; its absence is not an unchanged screen (a canvas repaints without any notification), so it is
    /// never reported as input that had no effect. `windowsCount`: the change may be anywhere in the app (`changed`
    /// without a target, which asks for a reaction and proves no outcome). Then what the app itself reports after
    /// `mark` is one too: changed content, and a window that came, went or changed size, whatever the watched pixels
    /// (another window's, those of a frame the window has left, or of a covered window that was not drawn anew) show.
    private func awaitChange(_ watch: (any RegionWatch)?, app: AppRef, timeoutMs: Double, settleMs: Double?, mark: Int?,
                             windowsCount: Bool = false, unwatched: Unwatched? = nil) async -> Change {
        let start = DispatchTime.now()
        func windowNews() -> Bool { windowsCount && mark.map { windowCameOrWent(app, since: $0) || contentChanged(app, since: $0) } == true }
        guard let watch else {
            await listen(app)
            // Without a window, the window the input opens is the reaction, and it may take a while to come.
            var patience = min(timeoutMs, Self.unwatchedReactionMs)
            if case .noWindow? = unwatched { patience = timeoutMs }
            while let mark {
                let seen = events(app)
                if contentChanged(app, since: mark) || windowNews() { return .seen }
                if Self.stopped { return .unseen("cancelled") }
                let left = patience - Self.ms(since: start)
                if left <= 0 { break }
                await wake(app, after: seen, withinMs: left)
            }
            let why = unwatched?.reason ?? "no pixel watch could be started"
            return .unobservable("\(why) and the app reported no change, so whether anything changed could not be seen")
        }
        var content = contentEvents(app)
        var lastChange: Double? = mark.map { content > $0 } == true ? 0 : nil
        while true {
            if Self.stopped { return .unseen("cancelled") }
            let now = Self.ms(since: start)
            let settled = settleMs.flatMap { ms in lastChange.map { $0 + ms } } ?? .infinity
            if windowNews() { return .seen }
            if now >= settled { return .unseen("the UI settled with no visible change") }
            if now >= timeoutMs { return .unseen("no visible change within \(Int(timeoutMs)) ms") }
            // Short waits, so that a revoked operation, the app's news and the settle point are looked at in between.
            let slice = min(min(timeoutMs, settled) - now, Self.liveCheckMs)
            if await watch.wait(for: .changed, quietMs: 0, timeoutMs: max(1, Int(slice.rounded(.up)))) { return .seen }
            let changed = contentEvents(app)
            if changed != content {
                content = changed
                lastChange = Self.ms(since: start)
            }
        }
    }

    /// A visual control is located once (a model call, which has to answer within the time left), then its pixels are
    /// read until they show the colour.
    private func awaitMarkColour(_ target: Target, _ spec: String, app: AppRef, timeoutMs: Double) async -> Judged {
        let start = DispatchTime.now()
        guard let parsed = ColourSample.parseSpec(spec), let want = ColourSample.parse(parsed.hex) else {
            return Judged(yes: false, detail: "bad color spec \(spec)")
        }
        guard timeoutMs > 0, var taken = try? await desktop.snapshot(app, options: SnapshotOptions()) else { return Judged(yes: false, detail: "\(target) not found") }
        decorate?(&taken)
        let snap = taken, resolver = resolver
        let located = await Deadline.race(ms: Int(timeoutMs), { try? await resolver.resolve(target, in: snap, app: app) }, fallback: { nil })
        guard let (r, usage) = located, let rect = r.frame else { return Judged(yes: false, detail: "\(target) not found") }
        let win = snap.windows.first { $0.frame?.contains(rect.center) == true }
        let window = win?.windowId
        let normRect: ScreenRect? = win?.frame.flatMap { wf -> ScreenRect? in
            guard wf.width > 1, wf.height > 1 else { return nil }
            let x0 = max(0.0, min(1.0, (rect.minX - wf.minX) / wf.width))
            let y0 = max(0.0, min(1.0, (rect.minY - wf.minY) / wf.height))
            let x1 = max(x0, min(1.0, (rect.maxX - wf.minX) / wf.width))
            let y1 = max(y0, min(1.0, (rect.maxY - wf.minY) / wf.height))
            return ScreenRect(x: x0, y: y0, width: max(1.0 / wf.width, x1 - x0), height: max(1.0 / wf.height, y1 - y0))
        }
        var shown: String?
        while true {
            let seen = events(app)
            if let wid = window, let nr = normRect, let probe = try? await desktop.sampleColor(windowId: wid, normalizedRect: nr) {
                shown = probe.hex
                if matchesColour(probe.rgb, want, deltaE: parsed.deltaE) { return Judged(yes: true, usage: usage) }
            } else if let c = await colour(rect, window: window, app: app) {
                shown = ColourSample.hex(c)
                if matchesColour(c, want, deltaE: parsed.deltaE) { return Judged(yes: true, usage: usage) }
            }
            let left = timeoutMs - Self.ms(since: start)
            if left <= 0 || Self.stopped { break }
            await wake(app, after: seen, withinMs: min(left, 100))
        }
        return Judged(yes: false, usage: usage, detail: "\(target) shows \(shown ?? "no readable colour"), not \(parsed.hex)")
    }

    /// A visual answer and what it cost.
    struct Judged {
        var yes: Bool
        var usage: [ModelUsage] = []
        var detail: String?
        /// The judge failed (it reported an error, or gave no answer in the time it had).
        var unavailable = false
        /// Too little time was left to ask at all.
        var unasked = false
    }

    /// A visual answer takes about half a second, and a slow one twice that. With less time left the question is not
    /// asked: its answer would be paid for and thrown away. A judge that had this long and stayed silent has failed.
    static let judgeFloorMs = 1000

    /// Visual yes/no with the reaction policy: accept, re-check once with more detail, or reject. The answer has to
    /// arrive within `timeoutMs`. A question still open then is abandoned and counts as a failure of the judge, never
    /// as a statement about the screen; its cost is not known, that of answers already given is kept.
    func judge(_ question: String, app: AppRef, gatesIrreversible: Bool, timeoutMs: Int) async -> Judged {
        guard let checker else { return Judged(yes: false, detail: "no visual checker available") }
        let start = DispatchTime.now()
        var usage: [ModelUsage] = []
        for attempt in 1...2 {
            if Self.stopped { return Judged(yes: false, usage: usage, detail: "cancelled") }
            let left = timeoutMs - Int(Self.ms(since: start))
            guard left >= Self.judgeFloorMs else {
                let what = attempt == 2 ? "the visual check's closer look" : "a visual check"
                return Judged(yes: false, usage: usage, detail: "only \(max(0, left)) ms were left, too little for \(what)", unasked: true)
            }
            let answer: Result<(pYes: Double, usage: ModelUsage), Error>? = await Deadline.race(ms: left, {
                do { return .success(try await checker.check(question, app: app, detail: attempt == 2)) } catch { return .failure(error) }
            }, fallback: { nil })
            switch answer {
            case nil:
                return Judged(yes: false, usage: usage, detail: "visual check unavailable: no answer within \(left) ms", unavailable: true)
            case .failure(let error)?:
                return Judged(yes: false, usage: usage, detail: "visual check unavailable: \(error)", unavailable: true)
            case .success(let r)?:
                usage.append(r.usage)
                switch ReactionPolicy.verdict(pYes: r.pYes, attempt: attempt, gatesIrreversible: gatesIrreversible) {
                case .accept: return Judged(yes: true, usage: usage, detail: String(format: "p(yes)=%.2f", r.pYes))
                case .reject: return Judged(yes: false, usage: usage, detail: String(format: "p(yes)=%.2f", r.pYes))
                case .recheck: continue
                }
            }
        }
        return Judged(yes: false, usage: usage, detail: "uncertain after re-check")
    }
}
