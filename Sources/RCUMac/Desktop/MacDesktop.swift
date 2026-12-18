import AppKit
@preconcurrency import ApplicationServices
import Foundation
import RCUCore

public final class MacDesktop: DesktopIO, @unchecked Sendable {
    let lock = NSLock()
    private var snapshotCounter: UInt64 = 0
    private var registries: [UInt64: [String: AXUIElement]] = [:]
    private var registryOrder: [UInt64] = []
    /// Per app: whether its focused window changed since keystrokes were last made to reach it (see `ensureKeyWindow`).
    var focusWatch: [pid_t: (task: Task<Void, Never>, changed: Bool)] = [:]
    /// Per app: live-fenced baseline for O(1) targeted refreshes across rapid observe-act loops.
    private var fastBaselines: [pid_t: AXSnapshotter.FastBaseline] = [:]
    /// Per app: dirty-element generation acknowledged by `fastBaselines[pid]` (prevents stale concurrent publish — R2-13).
    private var baselineDirtyGen: [pid_t: UInt64] = [:]
    /// Per app: whether RCU performed any action since `fastBaselines[pid]` was captured.
    private var actedSinceBaseline: [pid_t: Bool] = [:]
    /// Per app: whether the last action was a menu/command cue that could open a sheet or Powerbox panel.
    private var lastActionWasDialogCue: [pid_t: Bool] = [:]
    /// Per app: most recent snapshot (used by `visualScene` to subtract live interactive AX frames).
    private var latestSnapshots: [pid_t: Snapshot] = [:]
    /// Per app: recently observed unlisted on-screen windows (reused by `BackgroundFocus.engage` while no events intervened).
    private var lastUnlisted: [pid_t: (ids: Set<CGWindowID>, at: UInt64, events: Int)] = [:]
    /// Per app: cached `PathTextField` AX element from Go-to-folder sheets for ~0.3 ms dismissal checks.
    var activePathField: [pid_t: AXUIElement] = [:]
    private let assistive = AssistiveClientTracker(lockDirectory: AssistiveClientTracker.defaultLockDirectory)
    private var assistiveSweeper: Task<Void, Never>?
    private var exitHookInstalled = false
    /// Supplies host-scoped protected secret/key file paths for inode-level exclusion during image reads (R3-15).
    private let protectedKeyFilesProvider: (@Sendable () -> [String])?
    /// Disabled on the shared XPC kernel until the bridge can supply host-scoped reference-file handling (R3-15).
    private let allowReferenceImageReads: Bool

    public init(protectedKeyFilesProvider: (@Sendable () -> [String])? = nil,
                allowReferenceImageReads: Bool = true) {
        self.protectedKeyFilesProvider = protectedKeyFilesProvider
        self.allowReferenceImageReads = allowReferenceImageReads
    }

    private func installExitHookIfNeeded() {
        let shouldInstall = lock.withLock { () -> Bool in
            if exitHookInstalled { return false }
            exitHookInstalled = true
            return true
        }
        guard shouldInstall else { return }
        AXEventCenter.shared.onProcessExit { [weak self] pid in
            self?.evictProcess(pid)
        }
    }

    private func evictProcess(_ pid: pid_t) {
        Toolkit.evict(pid: pid)
        assistive.evict(pid: pid)
        TaskEngine.ShownStates.RefCounterStore.shared.clear(pid: pid)
        let task: Task<Void, Never>? = lock.withLock {
            refTables[pid] = nil
            fastBaselines[pid] = nil
            baselineDirtyGen[pid] = nil
            actedSinceBaseline[pid] = nil
            lastActionWasDialogCue[pid] = nil
            latestSnapshots[pid] = nil
            lastUnlisted[pid] = nil
            activePathField[pid] = nil
            return focusWatch.removeValue(forKey: pid)?.task
        }
        task?.cancel()
    }

    /// Reuses Stage-3's unlisted on-screen window set when it was read < 150 ms ago and zero AX events intervened.
    func freshUnlisted(pid: pid_t) -> Set<CGWindowID>? {
        guard AXEventCenter.shared.isObserved(pid: pid) else { return nil }
        let now = DispatchTime.now().uptimeNanoseconds
        let events = AXEventCenter.shared.eventCount(pid: pid)
        return lock.withLock {
            guard let hit = lastUnlisted[pid], hit.events == events, now >= hit.at, now - hit.at < 150_000_000 else { return nil }
            return hit.ids
        }
    }

    /// Returns the cached live `AXUIElement` for `windowId` when it matches the app's latest fast baseline.
    func cachedWindowElement(pid: pid_t, id: CGWindowID) -> AXUIElement? {
        lock.withLock {
            guard let base = fastBaselines[pid], base.focusedWindowId == id else { return nil }
            return base.focusedWindowEl
        }
    }

    /// Guarded sheet check: skips walking window children only when `AXEventCenter` is observing `pid`, the baseline
    /// is `< 500 ms` old with no `AXSheet`, live WindowServer window IDs for `pid` are unchanged (catching out-of-process
    /// Powerbox sheets), structuralCount is unchanged, and the last action was not a menu/command/dialog cue.
    func canSkipSheetCheck(pid: pid_t, window id: CGWindowID) -> Bool {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let candidate: (onScreenIds: Set<CGWindowID>, structural: Int)? = lock.withLock {
            guard let base = fastBaselines[pid],
                  base.focusedWindowId == id,
                  !base.hasSheet,
                  lastActionWasDialogCue[pid] != true,
                  nowNs >= base.capturedAtNs,
                  nowNs - base.capturedAtNs < 500_000_000 else { return nil }
            return (base.onScreenWindowIds, base.structuralCount)
        }
        guard let candidate,
              AXEventCenter.shared.isObserved(pid: pid),
              AXEventCenter.shared.structuralCount(pid: pid) == candidate.structural else { return false }
        let liveIds = Set(Background.onScreenWindows(pid: pid).filter { $0.layer >= 0 }.map(\.id))
        return liveIds == candidate.onScreenIds
    }

    func sheet(of observed: CGWindowID, pid: pid_t) -> (id: CGWindowID, frame: ScreenRect?)? {
        if canSkipSheetCheck(pid: pid, window: observed) { return nil }
        if let winEl = cachedWindowElement(pid: pid, id: observed) {
            return Background.sheet(ofWindowElement: winEl, id: observed)
        }
        return Background.sheet(of: observed, pid: pid)
    }

    // MARK: Apps

    public func frontmostApp() async -> AppRef? { Apps.frontmost() }

    public func resolveApp(_ query: String?) async throws -> AppRef {
        try ensureAccessibility()
        return try Apps.resolve(query)
    }

    public func inspectApplication(_ query: String) -> (name: String, bundleId: String?)? {
        Apps.inspectApplication(query)
    }

    public func launch(_ query: String) async throws -> AppRef {
        try ensureAccessibility()
        try live()
        // Resolve the exact application target and authorize its identity BEFORE launching (R3-06).
        let target = try Apps.resolveForLaunch(query)
        let gate = SafetyGate()
        let identity = target.identity
        if gate.isDenied(name: query) || gate.isDenied(identity) {
            throw DesktopError.refused("\(identity.name) is on the deny list; drive it through the host's own tools")
        }
        if case .installed(let url, _, _) = target,
           AppNames.of(url).contains(where: { gate.isDenied(name: $0) }) {
            throw DesktopError.refused("\(identity.name) is on the deny list; drive it through the host's own tools")
        }
        if let signal = OperationContext.current?.signal {
            return try await signal.mutation { try await Apps.launch(target) }
        }
        return try await Apps.launch(target)
    }

    public func activate(_ app: AppRef) async throws {
        try await yieldToUser()
        try live()
        if let signal = OperationContext.current?.signal {
            try await signal.mutation {
                try await Apps.activate(app.pid)
                try await Spaces.follow(pid: app.pid, window: nil, name: app.name)
            }
        } else {
            try await Apps.activate(app.pid)
            try await Spaces.follow(pid: app.pid, window: nil, name: app.name)
        }
    }

    public func openFile(path: String, inApp app: AppRef) async throws {
        try ensureAccessibility()
        try live()
        installExitHookIfNeeded()
        if let signal = OperationContext.current?.signal {
            try await signal.mutation { try await Apps.openFile(path: path, inApp: app) }
        } else {
            try await Apps.openFile(path: path, inApp: app)
        }
        lock.withLock { actedSinceBaseline[app.pid] = true }
    }

    public func windowExists(id: UInt32) async -> Bool? {
        WindowServer.windowExists(id: CGWindowID(id))
    }

    public func pathFieldClosed(pid: Int32) async -> Bool? {
        guard pid > 0, Permissions.isAccessibilityTrusted() else { return nil }
        if let cached = lock.withLock({ activePathField[pid] }) {
            switch AX.answer(cached, [kAXRoleAttribute, "AXIdentifier", kAXPositionAttribute]) {
            case .gone:
                lock.withLock { activePathField[pid] = nil }
                return true
            case .stalled, .permissionDenied:
                return nil
            case .values(let v):
                if AX.stringValue(v[0]) == "AXTextField", AX.point(v[2]) != nil {
                    return false
                }
                lock.withLock { activePathField[pid] = nil }
                return true
            }
        }
        let appEl = AX.app(pid)
        guard case .values(let head) = AX.answer(appEl, [kAXFocusedUIElementAttribute, kAXFocusedWindowAttribute]) else {
            return nil
        }
        if let focused = head[0].flatMap({ CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }) {
            switch AX.answer(focused, [kAXRoleAttribute, "AXIdentifier"]) {
            case .values(let fv):
                if AX.stringValue(fv[0]) == "AXTextField", AX.stringValue(fv[1]) == "PathTextField" {
                    return false
                }
            case .stalled, .permissionDenied:
                return nil
            case .gone:
                break
            }
        }
        guard let win = head[1].flatMap({ CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }) else {
            return nil
        }
        return Self.searchPathFieldClosed(in: win)
    }

    /// Bounded (~1 ms) direct AX check on a focused panel/sheet for `PathTextField`.
    /// Returns `false` if present, `true` if absent after a clean walk, `nil` on AX stall.
    private static func searchPathFieldClosed(in window: AXUIElement) -> Bool? {
        var queue: [(el: AXUIElement, depth: Int)] = [(window, 0)]
        var visited = 0
        let maxNodes = 64
        let maxDepth = 4
        while !queue.isEmpty, visited < maxNodes {
            let (node, depth) = queue.removeFirst()
            visited += 1
            let attrs = depth < maxDepth ? [kAXRoleAttribute, "AXIdentifier", kAXChildrenAttribute] : [kAXRoleAttribute, "AXIdentifier"]
            switch AX.answer(node, attrs) {
            case .stalled, .permissionDenied:
                return nil
            case .gone:
                continue
            case .values(let v):
                let role = AX.stringValue(v[0])
                let id = AX.stringValue(v[1])
                if role == "AXTextField", id == "PathTextField" { return false }
                if depth < maxDepth, let children = v[2] as? [AXUIElement], !children.isEmpty {
                    // Prioritize sheets/popovers/groups/textfields over large browser/outline tables.
                    for ch in children.prefix(24) {
                        queue.append((ch, depth + 1))
                    }
                }
            }
        }
        return true
    }

    public func observeTransientPID(_ pid: Int32) async {
        AXEventCenter.shared.observeTransient(pid: pid)
    }

    public func unobserveTransientPID(_ pid: Int32) async {
        AXEventCenter.shared.unobserveTransient(pid: pid)
    }

    // MARK: Perception

    public func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot {
        try ensureAccessibility(for: app)
        installExitHookIfNeeded()
        // Ensure AXObserver is active before reading/capturing baselines so dirty-element incremental refresh works
        // from the very first `look` or `act` on this process.
        AXEventCenter.shared.ensureObserved(pid: app.pid)
        var id: UInt64 = lock.withLock { snapshotCounter += 1; return snapshotCounter }
        // Proactively announce assistive access on lazy-AX toolkits (Chromium, Electron, JVM) before the first walk
        // so the accessibility tree is materialized without wasting a hollow first pass.
        let proactiveAnnounced = (app.toolkit == "chromium" || app.toolkit == "electron" || app.toolkit == "jvm")
            ? announceAssistiveClient(app.pid, toolkit: app.toolkit) : false
        assistive.touch(pid: app.pid)

        // Attempt O(1) live-fenced dirty-element refresh before falling back to a full BFS walk.
        // Verify the input baseline identity (`prev.snapshot.id`) still matches at publication so a slower
        // concurrent refresh cannot overwrite a newer published baseline with stale data (R3-09).
        if TaskEngine.requiresFullAXWalk, AXSnapshotter.traceRefresh { Diagnostics.write("snapshot fastRefresh: fullWalkRequired\n") }
        if !proactiveAnnounced, !TaskEngine.requiresFullAXWalk {
            for attempt in 0..<2 {
                let (prevBaseline, acted) = lock.withLock { (fastBaselines[app.pid], actedSinceBaseline[app.pid] ?? true) }
                guard let prev = prevBaseline else { break }
                if attempt > 0 {
                    id = lock.withLock { snapshotCounter += 1; return snapshotCounter }
                }
                guard let fast = AXSnapshotter.fastRefresh(app: app, id: id, options: options, baseline: prev, actedSinceBaseline: acted) else {
                    break
                }
                let events = AXEventCenter.shared.eventCount(pid: app.pid)
                let now = DispatchTime.now().uptimeNanoseconds
                let published: Bool = lock.withLock {
                    guard let current = fastBaselines[app.pid], current.snapshot.id == prev.snapshot.id else {
                        return false
                    }
                    let prevGen = baselineDirtyGen[app.pid] ?? 0
                    guard id > current.snapshot.id && fast.dirtyGen >= prevGen else {
                        return false
                    }
                    fastBaselines[app.pid] = fast.baseline
                    baselineDirtyGen[app.pid] = fast.dirtyGen
                    actedSinceBaseline[app.pid] = false
                    latestSnapshots[app.pid] = fast.result.snapshot
                    lastUnlisted[app.pid] = (fast.unlisted, now, events)
                    AXEventCenter.shared.acknowledgeDirtyElements(pid: app.pid, generation: fast.dirtyGen)
                    registries[id] = fast.result.registry
                    registryOrder.append(id)
                    while registryOrder.count > 24 { registries[registryOrder.removeFirst()] = nil }
                    return true
                }
                if published { return fast.result.snapshot }
            }
            id = lock.withLock { snapshotCounter += 1; return snapshotCounter }
        }

        let refs = refTable(app.pid)
        let first = refs.isUnused
        var preWalkDirtyGen = AXEventCenter.shared.peekDirtyElements(pid: app.pid).generation
        var result = AXSnapshotter.snapshot(app: app, id: id, options: options, refs: refs)
        if result.permissionDenied {
            invalidatePermissionCaches(pid: app.pid)
            throw permissionDeniedError(for: app)
        }
        // Some apps build their document or DOM accessibility tree only for assistive technology that announces itself
        // (iWork document views show a hollow scroll area; Chromium/Electron/Java show a hollow web area or group):
        // announce once per process, then wait event-driven (bounded) for the tree to populate before re-reading.
        if Self.hollowContent(result.snapshot), proactiveAnnounced || announceAssistiveClient(app.pid, toolkit: app.toolkit) {
            let startWaitNs = DispatchTime.now().uptimeNanoseconds
            let deadline = Date().addingTimeInterval(first ? 2.0 : 1.5)
            var attempts = 0
            var escalated = false
            repeat {
                let remainingMs = max(1, Int(deadline.timeIntervalSinceNow * 1000))
                await Self.waitForTreePopulation(pid: app.pid, withinMs: min(120, remainingMs))
                // The hollow read's refs went to nobody: the full tree is numbered as a first read numbers it.
                if first { refs.reset() }
                preWalkDirtyGen = AXEventCenter.shared.peekDirtyElements(pid: app.pid).generation
                result = AXSnapshotter.snapshot(app: app, id: id, options: options, refs: refs)
                if result.permissionDenied {
                    invalidatePermissionCaches(pid: app.pid)
                    throw permissionDeniedError(for: app)
                }
                attempts += 1
                if !escalated, Self.hollowContent(result.snapshot),
                   (app.toolkit == "chromium" || app.toolkit == "electron"),
                   DispatchTime.now().uptimeNanoseconds - startWaitNs >= 1_200_000_000 {
                    escalated = true
                    if assistive.escalateIfHollow(pid: app.pid, toolkit: app.toolkit ?? "other") {
                        ensureAssistiveSweeper()
                    }
                }
            } while Self.hollowContent(result.snapshot) && Date() < deadline && attempts < 18
        }
        // Accessibility lists no window on another Space, and some apps list none at all: windows the app shows are still
        // listed, without elements, so that "no window" is never said of an app that has some.
        var capturedBaseline: AXSnapshotter.FastBaseline?
        var capturedUnlisted: Set<CGWindowID>?
        if !result.snapshot.unanswered {
            let shown = WindowServer.windows(pid: app.pid)
            if result.snapshot.windows.isEmpty {
                result.snapshot.windows = WindowServer.unlisted(shown, firstRef: 1, ref: { refs.window(nil, id: $0) })
                refs.syncCounters()
            } else {
                WindowServer.mark(&result.snapshot.windows, shown: shown)
            }
            let onScreenIds = Set(shown.filter { $0.placement == .onScreen }.map(\.id))
            let cap = AXSnapshotter.captureBaseline(app: app, result: result, options: options, onScreenIds: onScreenIds,
                                                    dirtyGenerationBeforeWalk: preWalkDirtyGen)
            capturedBaseline = cap.baseline
            capturedUnlisted = cap.unlisted
        }
        let events = AXEventCenter.shared.eventCount(pid: app.pid)
        let now = DispatchTime.now().uptimeNanoseconds
        lock.withLock {
            let prevId = fastBaselines[app.pid]?.snapshot.id ?? 0
            let prevGen = baselineDirtyGen[app.pid] ?? 0
            if let capturedBaseline {
                if id > prevId && preWalkDirtyGen >= prevGen {
                    fastBaselines[app.pid] = capturedBaseline
                    baselineDirtyGen[app.pid] = preWalkDirtyGen
                    actedSinceBaseline[app.pid] = false
                    lastActionWasDialogCue[app.pid] = false
                    AXEventCenter.shared.acknowledgeDirtyElements(pid: app.pid, generation: preWalkDirtyGen)
                }
            } else if options.maxElements > 0, id > prevId {
                fastBaselines[app.pid] = nil
                baselineDirtyGen[app.pid] = nil
            }
            if options.maxElements > 0, id >= (latestSnapshots[app.pid]?.id ?? 0) {
                latestSnapshots[app.pid] = result.snapshot
            }
            if let capturedUnlisted, id >= prevId { lastUnlisted[app.pid] = (capturedUnlisted, now, events) }
            registries[id] = result.registry
            registryOrder.append(id)
            while registryOrder.count > 24 { registries[registryOrder.removeFirst()] = nil }
        }
        return result.snapshot
    }

    static func waitForTreePopulation(pid: pid_t, withinMs ms: Int) async {
        let stream = AXEventCenter.shared.stream(pid: pid)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await e in stream where e.kind == .layoutChanged || e.kind == .focusedElementChanged || e.kind == .windowCreated || e.kind == .valueChanged {
                    return
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(1, ms)) * 1_000_000)
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    /// The refs of each app's elements and windows, kept for as long as this process lives (see `RefTable`).
    private var refTables: [pid_t: RefTable<AXUIElement>] = [:]

    private func refTable(_ pid: pid_t) -> RefTable<AXUIElement> {
        lock.withLock {
            if let table = refTables[pid] { return table }
            // The tables of apps that have quit go once there are many.
            if refTables.count >= 32 { refTables = refTables.filter { kill($0.key, 0) == 0 } }
            let seed = TaskEngine.ShownStates.RefCounterStore.shared.counters(for: pid)
            let table = RefTable<AXUIElement>(pid: pid, seed: seed)
            refTables[pid] = table
            return table
        }
    }

    /// Announces assistive access once per process. On Chromium/Electron, checks existing attributes first (recording
    /// externally owned flags so RCU never unsets them) and sets ONLY `AXManualAccessibility = true` initially,
    /// escalating to `AXEnhancedUserInterface` only if `hollowContent` persists after 1,200 ms.
    private func announceAssistiveClient(_ pid: pid_t, toolkit: String? = nil) -> Bool {
        let changed = assistive.announce(pid: pid, toolkit: toolkit ?? "other")
        if changed { ensureAssistiveSweeper() }
        return changed
    }

    private func ensureAssistiveSweeper() {
        let shouldStart = lock.withLock { () -> Bool in
            guard assistiveSweeper == nil, assistive.hasRCUOwned else { return false }
            assistiveSweeper = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    guard let self, !Task.isCancelled else { return }
                    self.assistive.cleanup(idleOnly: true, idleTTLSeconds: 60)
                    if !self.assistive.hasRCUOwned {
                        self.lock.withLock { self.assistiveSweeper = nil }
                        return
                    }
                }
            }
            return true
        }
        _ = shouldStart
    }

    /// Unsets any `AXManualAccessibility` / `AXEnhancedUserInterface` attributes that RCU itself enabled
    /// (guarded by `!NSWorkspace.shared.isVoiceOverEnabled` and never unsetting externally owned attributes).
    public func cleanupAssistiveClients() async {
        let task: Task<Void, Never>? = lock.withLock {
            defer { assistiveSweeper = nil }
            return assistiveSweeper
        }
        task?.cancel()
        assistive.cleanup(idleOnly: false)
    }

    /// Whether the focused window's main content is a hollow container that exposes nothing of its document or DOM
    /// (an iWork scroll area holding only scroll bars, or an unpopulated Chromium/Electron/Java web area or root group).
    static func hollowContent(_ s: Snapshot) -> Bool {
        guard let w = s.windows.first(where: \.isFocused) ?? s.windows.first, let wf = w.frame, wf.width * wf.height > 0 else { return false }
        let winArea = wf.width * wf.height
        return s.elements.contains { el in
            guard el.windowRef == w.ref, let f = el.frame, f.width * f.height >= 0.25 * winArea else { return false }
            if el.role == "AXScrollArea" {
                let content = s.elements.filter { $0.parentRef == el.ref && !["AXScrollBar", "AXValueIndicator"].contains($0.role) }
                return content.isEmpty && el.childCount <= 2
            }
            if el.role == "AXWebArea" || (el.role == "AXGroup" && ["chromium", "electron", "jvm"].contains(s.app.toolkit)) {
                let content = s.elements.filter { $0.parentRef == el.ref && !["AXScrollBar", "AXValueIndicator"].contains($0.role) }
                return content.isEmpty && el.childCount == 0
            }
            return false
        }
    }

    public func menuIndex(_ app: AppRef) async throws -> [MenuCommand] {
        try ensureAccessibility(for: app)
        return menuIndex(pid: app.pid, refresh: ProcessInfo.processInfo.environment["RCU_DEBUG_SELECTION"] == "1").commands
    }

    public func menuTopLevelTitles(_ app: AppRef) async throws -> [String] {
        try ensureAccessibility(for: app)
        return menuCache.topLevelTitles(pid: app.pid)
    }

    let menuCache = MenuCache()

    func menuIndex(pid: pid_t, refresh: Bool) -> MenuIndexer.Index { menuCache.index(pid: pid, refresh: refresh) }

    public func refresh(_ handle: ElementHandle, app: AppRef) async -> UIElement? {
        guard let el = lock.withLock({ registries[handle.snapshotId]?[handle.ref] }) else { return nil }
        return AXSnapshotter.read(el, ref: handle.ref)
    }

    public func focusedElement(_ app: AppRef) async -> UIElement? {
        guard let (node, read) = AXSnapshotter.focused(pid: app.pid) else { return nil }
        var element = read
        // Named by the app's newest snapshot alone (an older one numbers its elements differently); it has no ref
        // when that snapshot does not hold it (an editor opened since).
        element.ref = lock.withLock {
            AXSnapshotter.ref(of: node, pid: app.pid, newestFirst: registryOrder.reversed().compactMap { registries[$0] })
        } ?? ""
        return element
    }

    /// Loads what the first observation and the first input would otherwise wait for: the accessibility notification
    /// centre and the keyboard layout. Nothing of any app is read. ScreenCaptureKit is left alone until a capture: a
    /// connection to its daemon that it drops is retried nonstop for as long as the process lives (see `PrivateCopy`),
    /// and a server that never captures holds none.
    public func prepare() async {
        _ = AXEventCenter.shared
        installExitHookIfNeeded()
        KeyMap.shared.refreshIfNeeded()
        VisionPerception.warmUpAsync()
    }

    public func capture(_ target: CaptureTarget) async throws -> CapturedImage {
        try await capture(target, maxSide: nil)
    }

    public func capture(_ target: CaptureTarget, maxSide: Int?) async throws -> CapturedImage {
        try ensureScreenRecording()
        return try await bounded(ms: 4000, "the screen capture") {
            switch target {
            case .display: return try await Capture.display(maxSide: maxSide)
            case .rect(let r): return try await Capture.rect(r, maxSide: maxSide)
            case .window(let app, let windowId): return try await Capture.window(pid: app.pid, windowId: windowId, maxSide: maxSide)
            case .windowRegion(let app, let windowId, let norm):
                return try await Capture.windowRegion(pid: app.pid, windowId: windowId, normalizedRect: norm, maxSide: maxSide)
            }
        }
    }

    public func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data {
        try Capture.jpeg(image, maxSide: maxSide, quality: quality)
    }

    public func events(for app: AppRef) async -> AsyncStream<UIEvent> { AXEventCenter.shared.stream(pid: app.pid) }

    public func watchRegion(_ rect: ScreenRect) async throws -> any RegionWatch {
        try ensureScreenRecording()
        return try await bounded(ms: 3000, "the screen capture", orRelease: { await $0.stop() }) {
            try await FrameWatch.start(rect, displays: try await ShareableContentCache.shared.displays())
        }
    }

    public func watchRegion(_ rect: ScreenRect, app: AppRef?) async throws -> any RegionWatch {
        try await watchRegion(rect, app: app, window: nil)
    }

    public func watchRegion(_ rect: ScreenRect, app: AppRef?, window id: UInt32?) async throws -> any RegionWatch {
        try ensureScreenRecording()
        return try await bounded(ms: 3000, "the screen capture", orRelease: { await $0.stop() }) { () async throws -> any RegionWatch in
            if let app {
                if let wid = id.map({ CGWindowID($0) }) {
                    if Background.window(wid)?.onScreen == false {
                        throw DesktopError.failed("the window is not on screen")
                    }
                    if let pooled = await WindowStreamPool.shared.watchRegion(rect, pid: app.pid, window: wid) {
                        return pooled
                    }
                }
                if let window = try await ShareableContentCache.shared.window(pid: app.pid, id: id.map { CGWindowID($0) },
                                                                              containing: CGPoint(x: rect.center.x, y: rect.center.y)) {
                    if let pooled = await WindowStreamPool.shared.watchRegion(rect, pid: app.pid, window: window.windowID) {
                        return pooled
                    }
                    return try await FrameWatch.start(rect, window: window)
                }
            }
            return try await FrameWatch.start(rect, displays: try await ShareableContentCache.shared.displays())
        }
    }

    static func windowHeader(_ answer: AX.Answer) -> (isDialog: Bool, frame: ScreenRect?)? {
        guard case .values(let values) = answer, values.count == 5,
              let role = AX.stringValue(values[0]), role.hasPrefix("AX"), role != "AXUnknown", role.count > 2 else { return nil }
        let subrole = AX.stringValue(values[1])
        let dialog = AX.boolValue(values[2]) == true || role == "AXSheet" || subrole == "AXDialog" || subrole == "AXSystemDialog"
        return (dialog, AX.frame(position: values[3], size: values[4]))
    }

    /// Lightweight ~1–2 ms live window-header fence for `StepExecutor.targetScopedSnapshot`: verifies live WindowServer
    /// on-screen non-desktop windows, AX window list/focus/main IDs (matching `LiveAXSource.appHeader` focus semantics),
    /// window frames, and dialog/sheet presence without walking any elements.
    public func windowHeaderCheck(_ app: AppRef) async -> WindowHeaderCheck? {
        guard Permissions.isAccessibilityTrusted(bundleId: app.bundleId) else { return nil }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        // Exclude negative-layer desktop windows (e.g. Finder Desktop layer=-2147483603) to match `WindowServer.windows`.
        let liveWS = Background.onScreenWindows(pid: app.pid).filter { $0.layer >= 0 }
        var wsById: [CGWindowID: Background.WindowRecord] = [:]
        wsById.reserveCapacity(liveWS.count)
        for w in liveWS { wsById[w.id] = w }
        let liveOnScreenIds = Set(liveWS.map(\.id))

        let appEl = AX.app(app.pid)
        let headerAnswer = AX.answer(appEl, [kAXWindowsAttribute, kAXFocusedWindowAttribute, kAXMainWindowAttribute, kAXFocusedUIElementAttribute])
        if case .permissionDenied = headerAnswer {
            invalidatePermissionCaches(pid: app.pid)
            return nil
        }
        guard case .values(let hv) = headerAnswer, hv.count == 4, let axWins = hv[0] as? [AXUIElement] else { return nil }
        let rawFocusedWin = hv[1].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        let mainWin = hv[2].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        let focusedEl = hv[3].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        let effectiveFocusedWin = axWins.count <= 1 ? (rawFocusedWin ?? axWins.first)
            : Background.keyboardWindow(among: axWins, focusedElement: focusedEl, focusedWindow: rawFocusedWin)

        let axWinIds = axWins.map { AX.windowId($0) }
        let compactAxIds = axWinIds.compactMap { $0 }
        let focusedWinId = effectiveFocusedWin.flatMap { AX.windowId($0) }
        let mainWinId = mainWin.flatMap { AX.windowId($0) }

        let (prevBaseline, latestSnap, knownUnlisted, dialogCue) = lock.withLock {
            (fastBaselines[app.pid], latestSnapshots[app.pid], lastUnlisted[app.pid]?.ids, lastActionWasDialogCue[app.pid] ?? false)
        }

        // Zero-extra-AX-IPC fast path when a fresh baseline (< 2 s) already proved the window set & no sheet/dialog.
        if let base = prevBaseline,
           !dialogCue, !base.hasSheet, !base.snapshot.truncated, !base.snapshot.unanswered,
           focusedWinId == base.focusedWindowId, mainWinId == base.mainWindowId,
           compactAxIds.count == axWins.count,
           Set(compactAxIds) == Set(base.axWindowIds),
           liveOnScreenIds == base.onScreenWindowIds,
           AXEventCenter.shared.isObserved(pid: app.pid),
           AXEventCenter.shared.structuralCount(pid: app.pid) == base.structuralCount,
           nowNs >= base.capturedAtNs, nowNs - base.capturedAtNs < 2_000_000_000 {
            let entries: [WindowHeaderCheck.WindowEntry] = base.snapshot.windows.map { w in
                let liveRec = w.windowId.flatMap { wsById[$0] }
                let frame = liveRec.map { ScreenRect(x: $0.bounds.minX, y: $0.bounds.minY, width: $0.bounds.width, height: $0.bounds.height) } ?? w.frame
                let isDialog = w.role == "AXSheet" || w.subrole == "AXDialog" || w.subrole == "AXSystemDialog"
                let placement: WindowPlacement? = liveRec?.onScreen == true ? nil : (w.placement ?? .hidden)
                let isFocused: Bool
                if let wid = w.windowId, let fid = focusedWinId {
                    isFocused = wid == fid
                } else {
                    isFocused = w.isFocused
                }
                let isMain: Bool
                if let wid = w.windowId, let mid = mainWinId {
                    isMain = wid == mid
                } else {
                    isMain = w.isMain
                }
                return WindowHeaderCheck.WindowEntry(
                    windowId: w.windowId,
                    frame: frame,
                    isFocused: isFocused,
                    isMain: isMain,
                    isDialogOrSheet: isDialog,
                    placement: placement
                )
            }
            let hasDialog = entries.contains(where: \.isDialogOrSheet)
            return WindowHeaderCheck(windows: entries, hasDialogOrSheet: hasDialog,
                                     focusedWindowId: focusedWinId ?? base.focusedWindowId,
                                     mainWindowId: mainWinId ?? base.mainWindowId)
        }

        // General live path: 1 parallel batch across AX windows + unlisted WindowServer / sheet check.
        var prevPlacementById: [UInt32: WindowPlacement?] = [:]
        if let snap = latestSnap ?? prevBaseline?.snapshot {
            for w in snap.windows {
                if let wid = w.windowId { prevPlacementById[wid] = w.placement }
            }
        }
        let winAnswers = axWins.isEmpty ? [] : AX.answers(
            axWins,
            [kAXRoleAttribute, kAXSubroleAttribute, kAXModalAttribute, kAXPositionAttribute, kAXSizeAttribute],
            workers: min(4, axWins.count)
        )
        if winAnswers.contains(where: { if case .permissionDenied = $0 { return true }; return false }) {
            invalidatePermissionCaches(pid: app.pid)
            return nil
        }
        var entries: [WindowHeaderCheck.WindowEntry] = []
        entries.reserveCapacity(axWins.count)
        var hasDialogOrSheet = false
        for (i, winEl) in axWins.enumerated() {
            let wid = axWinIds[i]
            let liveRec = wid.flatMap { wsById[$0] }
            guard winAnswers.indices.contains(i), let (isDialog, axFrame) = Self.windowHeader(winAnswers[i]) else {
                if AXSnapshotter.traceRefresh { Diagnostics.write("snapshot header: unusableAXWindow\n") }
                lock.withLock {
                    if fastBaselines[app.pid]?.snapshot.id == prevBaseline?.snapshot.id {
                        fastBaselines[app.pid] = nil
                    }
                }
                return nil
            }
            let frame = liveRec.map { ScreenRect(x: $0.bounds.minX, y: $0.bounds.minY, width: $0.bounds.width, height: $0.bounds.height) } ?? axFrame
            if isDialog { hasDialogOrSheet = true }
            let isFocused = effectiveFocusedWin.map { CFEqual($0, winEl) } ?? (wid != nil && wid == focusedWinId)
            let isMain = mainWin.map { CFEqual($0, winEl) } ?? (wid != nil && wid == mainWinId)
            // Keep `nil` placement for windows with no CGWindowID (e.g. Finder's Desktop AXScrollArea) and preserve
            // prior `.otherSpace`/`.hidden` placement for off-screen windows instead of forcing `.hidden`.
            let placement: WindowPlacement?
            if wid == nil || liveRec?.onScreen == true {
                placement = nil
            } else if let wid, let known = prevPlacementById[wid], let offScreenPlacement = known {
                placement = offScreenPlacement
            } else {
                placement = .hidden
            }
            entries.append(WindowHeaderCheck.WindowEntry(
                windowId: wid, frame: frame, isFocused: isFocused, isMain: isMain,
                isDialogOrSheet: isDialog, placement: placement
            ))
        }

        let liveUnlisted = liveOnScreenIds.subtracting(compactAxIds)
        let baselineUnlisted = prevBaseline.map { $0.onScreenWindowIds.subtracting($0.axWindowIds) } ?? knownUnlisted ?? []
        if !liveUnlisted.isSubset(of: baselineUnlisted) { hasDialogOrSheet = true }
        if !hasDialogOrSheet, let fw = effectiveFocusedWin ?? axWins.first, let fwid = AX.windowId(fw),
           !canSkipSheetCheck(pid: app.pid, window: fwid) {
            guard let children = AX.listed(fw, kAXChildrenAttribute) else { return nil }
            let answers = AX.answers(children, [kAXRoleAttribute], workers: min(4, max(1, children.count)))
            for answer in answers {
                guard case .values(let values) = answer, let role = AX.stringValue(values[0]) else { return nil }
                if role == "AXSheet" { hasDialogOrSheet = true }
            }
        }
        return WindowHeaderCheck(windows: entries, hasDialogOrSheet: hasDialogOrSheet,
                                 focusedWindowId: focusedWinId, mainWindowId: mainWinId)
    }

    public func visualScene(_ app: AppRef, windowId: UInt32?, normalizedRect: ScreenRect?) async throws -> VisualScene {
        try ensureScreenRecording()
        let axFrames: [ScreenRect] = lock.withLock {
            guard let snap = latestSnapshots[app.pid] ?? fastBaselines[app.pid]?.snapshot else { return [] }
            let targetWRef: String? = windowId.flatMap { wid in snap.windows.first { $0.windowId == wid }?.ref }
                ?? (snap.windows.first(where: \.isFocused) ?? snap.windows.first)?.ref
            return Self.interactiveAXFrames(in: snap, windowRef: targetWRef)
        }
        return try await bounded(ms: 4000, "visual perception") {
            try await VisionPerception.perceive(pid: app.pid, windowId: windowId, normalizedRect: normalizedRect, axFrames: axFrames)
        }
    }

    public func canvasScene(_ app: AppRef, windowId: UInt32?, normalizedRect: ScreenRect?) async throws -> CanvasScene? {
        try ensureScreenRecording()
        let axFrames: [ScreenRect] = lock.withLock {
            guard let snap = latestSnapshots[app.pid] ?? fastBaselines[app.pid]?.snapshot else { return [] }
            let targetWRef: String? = windowId.flatMap { wid in snap.windows.first { $0.windowId == wid }?.ref }
                ?? (snap.windows.first(where: \.isFocused) ?? snap.windows.first)?.ref
            let passiveContainers: Set<String> = ["AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXWebArea", "AXUnknown"]
            return snap.elements.compactMap { el in
                if let targetWRef, el.windowRef != targetWRef { return nil }
                if passiveContainers.contains(el.role) && el.actions.isEmpty { return nil }
                return el.frame
            }
        }
        return try await bounded(ms: 4000, "canvas perception") {
            try await VisionPerception.analyzeCanvas(pid: app.pid, windowId: windowId, normalizedRect: normalizedRect, axFrames: axFrames)
        }
    }

    public func renderOverlay(_ image: CapturedImage, overlay: VisualOverlay, marks: [VisualMark], normalizedRegion: ScreenRect?) -> CapturedImage {
        VisionPerception.renderOverlay(image, overlay: overlay, marks: marks, normalizedRegion: normalizedRegion, canvasFrame: nil, unlabeledElements: [])
    }

    public func renderOverlay(_ image: CapturedImage, overlay: VisualOverlay, marks: [VisualMark],
                              normalizedRegion: ScreenRect?, canvasFrame: CanvasFrame?) -> CapturedImage {
        VisionPerception.renderOverlay(image, overlay: overlay, marks: marks, normalizedRegion: normalizedRegion, canvasFrame: canvasFrame, unlabeledElements: [])
    }

    public func renderOverlay(_ image: CapturedImage, overlay: VisualOverlay, marks: [VisualMark],
                              normalizedRegion: ScreenRect?, canvasFrame: CanvasFrame?,
                              unlabeledElements: [UIElement]) -> CapturedImage {
        VisionPerception.renderOverlay(image, overlay: overlay, marks: marks, normalizedRegion: normalizedRegion,
                                       canvasFrame: canvasFrame, unlabeledElements: unlabeledElements)
    }

    public func sampleColor(windowId: UInt32, normalizedRect: ScreenRect) async throws -> ColorProbeResult? {
        try ensureScreenRecording()
        return try await bounded(ms: 4000, "color probe") {
            try await Capture.sampleColor(windowId: windowId, normalizedRect: normalizedRect)
        }
    }

    public func detectCanvasFrame(windowId: UInt32, axFrames: [ScreenRect], explicitRect: ScreenRect?) async throws -> CanvasFrame? {
        try ensureScreenRecording()
        let resolvedAX: [ScreenRect] = if !axFrames.isEmpty {
            axFrames
        } else {
            interactiveAXFrames(forWindowId: windowId)
        }
        return try await bounded(ms: 4000, "canvas frame detection") {
            try await VisionPerception.detectCanvasFrame(windowId: windowId, axFrames: resolvedAX, explicitRect: explicitRect)
        }
    }

    public func verifyCanvasBorder(windowId: UInt32, frame: CanvasFrame) async -> Bool {
        if let live = Background.window(CGWindowID(windowId)) {
            if abs(Double(live.bounds.width) - frame.windowFrame.width) > 2.0
                || abs(Double(live.bounds.height) - frame.windowFrame.height) > 2.0 {
                return false
            }
            if VisionPerception.isUnborderedFallback(frame) { return true }
        }
        guard (try? ensureScreenRecording()) != nil else { return true }
        return await VisionPerception.verifyCanvasBorder(windowId: windowId, frame: frame)
    }

    public func refreshCanvasBorder(windowId: UInt32, frame: CanvasFrame) async -> CanvasFrame {
        guard (try? ensureScreenRecording()) != nil else { return frame }
        return await VisionPerception.refreshCanvasBorder(windowId: windowId, frame: frame)
    }

    public func analyzeCanvasTopology(windowId: UInt32, frame: CanvasFrame, gapPx: Int, previewFill: ScreenPoint?) async throws -> CanvasTopologyResult? {
        try ensureScreenRecording()
        return try await bounded(ms: 4000, "canvas topology") {
            try await VisionPerception.analyzeCanvasTopology(windowId: windowId, frame: frame, gapPx: gapPx, previewFill: previewFill)
        }
    }

    public func compareImage(windowId: UInt32, normalizedRect: ScreenRect?, referencePath: String, keyFiles: [String]) async throws -> VisualComparison {
        try await compare(windowId: windowId, normalizedRect: normalizedRect, referencePath: referencePath, keyFiles: keyFiles,
                          referenceROI: nil, preview: false, grid: false, flipHorizontal: false).comparison
    }

    public func comparePreview(windowId: UInt32, normalizedRect: ScreenRect?, referencePath: String, keyFiles: [String],
                               referenceROI: ScreenRect?, grid: Bool, flipHorizontal: Bool) async throws -> (comparison: VisualComparison, jpeg: Data?) {
        try await compare(windowId: windowId, normalizedRect: normalizedRect, referencePath: referencePath, keyFiles: keyFiles,
                          referenceROI: referenceROI, preview: true, grid: grid, flipHorizontal: flipHorizontal)
    }

    private func compare(windowId: UInt32, normalizedRect: ScreenRect?, referencePath: String, keyFiles: [String],
                         referenceROI: ScreenRect?, preview: Bool, grid: Bool, flipHorizontal: Bool) async throws -> (comparison: VisualComparison, jpeg: Data?) {
        guard allowReferenceImageReads else {
            throw DesktopError.refused("reference-image comparisons (`visual_match`) are disabled on this kernel boundary; use RCU_KERNEL=portable")
        }
        try ensureScreenRecording()
        let effectiveKeyFiles = keyFiles + (protectedKeyFilesProvider?() ?? [])
        return try await bounded(ms: 4000, "visual image comparison") {
            try await VisionPerception.compareCapture(windowId: windowId, normalizedRect: normalizedRect, referencePath: referencePath,
                                                       keyFiles: effectiveKeyFiles, referenceROI: referenceROI, preview: preview,
                                                       grid: grid, flipHorizontal: flipHorizontal)
        }
    }

    /// Captures a lightweight one-shot pre-step baseline (`maxSide: 960`) for `act(image: "diff")`,
    /// isolated from `WindowPulse` monitoring streams.
    public func captureDiffBaseline(app: AppRef, windowId: UInt32?, allowanceMs: Int = 4000) async throws -> VisualDiffBaseline {
        try ensureScreenRecording()
        return try await bounded(ms: min(4000, allowanceMs), "visual diff baseline") {
            try await VisualDiffEngine.captureDiffBaseline(pid: app.pid, windowId: windowId)
        }
    }

    /// Captures a lightweight one-shot pre-step baseline (`maxSide: 960`) directly by `windowId`.
    public func captureDiffBaseline(windowId: UInt32) async throws -> VisualDiffBaseline {
        try ensureScreenRecording()
        return try await bounded(ms: 4000, "visual diff baseline") {
            try await VisualDiffEngine.captureDiffBaseline(windowId: windowId)
        }
    }

    /// Post-step visual diff capture & adaptive Retina crop encoding (`act(image: "diff" | "canvas" | "roi" | "full" | "none")`).
    public func captureVisualDiff(
        baseline: VisualDiffBaseline?,
        app: AppRef,
        windowId: UInt32?,
        canvasFrame: CanvasFrame?,
        mode: ImageMode,
        roi: ScreenRect? = nil,
        quality: Double = 0.8,
        cursorPoint: ScreenPoint? = nil,
        measurement: ActCapture.StrokeMeasurement? = nil
    ) async throws -> (summary: VisualDiffSummary, jpeg: Data?) {
        if mode == .none {
            return (VisualDiffSummary(changedFraction: 0, changedPixels: 0, meanDeltaE: 0, omittedImage: true, cropped: false), nil)
        }
        try ensureScreenRecording()
        return try await bounded(ms: 4000, "visual diff capture") {
            let effectiveId = windowId ?? baseline?.windowId
            // Fast GPU-cropped fovea path: skips full-window screenshot and full CPU RGBA copy when no baseline diff is requested.
            if mode == .fovea, baseline == nil {
                let cropRect = roi ?? canvasFrame?.normalizedRect ?? ScreenRect(x: 0, y: 0, width: 1, height: 1)
                let zoom = cropRect.area < 0.08 ? 2 : 1
                let region = try await Capture.captureRegion(pid: app.pid, windowId: effectiveId, normalizedRect: cropRect, zoom: zoom, maxSide: 640)
                var img = region.image
                if let pt = cursorPoint { img = img.drawingCrosshair(at: pt) }
                let jpeg = try Capture.jpeg(img, maxSide: 640, quality: quality)
                let canvasBox: ScreenRect? = canvasFrame.map { cf in
                    let r = cf.canvasNormalized(fromWindowNormalizedRect: region.normalizedRect)
                    let x0 = max(0, min(1, r.x)), y0 = max(0, min(1, r.y))
                    return ScreenRect(x: x0, y: y0, width: max(0, min(1, r.maxX) - x0), height: max(0, min(1, r.maxY) - y0))
                }
                let summary = VisualDiffSummary(
                    changedFraction: 0, changedPixels: 0, meanDeltaE: 0,
                    windowBox: region.normalizedRect, canvasBox: canvasBox,
                    omittedImage: false, cropped: region.normalizedRect.area < 0.99, label: "fovea", measured: false
                )
                return (summary, jpeg)
            }
            let native = try await Capture.windowCGImage(pid: app.pid, windowId: effectiveId)
            let after = Capture.pixels(from: native.cgImage, origin: native.origin, scale: native.scale)
            let winRect = ScreenRect(
                x: Double(native.windowFrame.minX), y: Double(native.windowFrame.minY),
                width: Double(native.windowFrame.width), height: Double(native.windowFrame.height)
            )
            if let base = baseline {
                return try VisualDiffEngine.computeVisualDiff(
                    before: base.image, after: after, windowFrame: winRect,
                    canvasFrame: canvasFrame, mode: mode, roi: roi, quality: quality,
                    measurement: native.windowId == base.windowId && winRect == base.windowFrame ? measurement : nil
                )
            }
            // No baseline available (e.g. mode == .canvas/.roi/.full or newly opened window): encode directly.
            let targetImg: CapturedImage
            let maxSide: Int
            let cropped: Bool
            switch mode {
            case .canvas:
                if let cf = canvasFrame, cf.normalizedRect.area < 0.99 {
                    targetImg = VisualDiffEngine.cropNormalized(after, rect: cf.normalizedRect)
                    cropped = true
                } else {
                    targetImg = after
                    cropped = false
                }
                maxSide = 1024
            case .roi, .fovea:
                if let r = roi, r.area < 0.99 {
                    targetImg = VisualDiffEngine.cropNormalized(after, rect: r)
                    cropped = true
                    maxSide = 640
                } else {
                    targetImg = after
                    cropped = false
                    maxSide = 1024
                }
            case .diff, .full, .none:
                if mode == .diff, let cf = canvasFrame, cf.normalizedRect.area < 0.90 {
                    targetImg = VisualDiffEngine.cropNormalized(after, rect: cf.normalizedRect)
                    cropped = true
                } else {
                    targetImg = after
                    cropped = false
                }
                maxSide = 1024
            }
            let jpeg = try Capture.jpeg(targetImg, maxSide: maxSide, quality: quality)
            let summary = VisualDiffSummary(
                changedFraction: 0, changedPixels: 0, meanDeltaE: 0,
                windowBox: ScreenRect(x: 0, y: 0, width: 1, height: 1),
                canvasBox: canvasFrame.map { _ in ScreenRect(x: 0, y: 0, width: 1, height: 1) },
                omittedImage: false, cropped: cropped, measured: false
            )
            return (summary, jpeg)
        }
    }

    /// Native Retina GPU-cropped region capture (`look(region, zoom)`) preserving unzoomed window coordinate metadata.
    public func captureRegionZoom(
        app: AppRef,
        windowId: UInt32?,
        normalizedRect: ScreenRect,
        zoom: Int = 2,
        maxSide: Int? = nil
    ) async throws -> (image: CapturedImage, windowFrame: ScreenRect, normalizedRect: ScreenRect) {
        try ensureScreenRecording()
        return try await bounded(ms: 4000, "region zoom capture") {
            try await Capture.captureRegion(pid: app.pid, windowId: windowId, normalizedRect: normalizedRect, zoom: zoom, maxSide: maxSide)
        }
    }

    /// Detected main-display refresh rate in Hz (falls back to 60 Hz when headless/unavailable).
    public static var displayRefreshRateHz: Double { EventPoster.displayRefreshRateHz }

    /// Display-refresh-aligned interval between delivered stroke points, in seconds.
    public var preferredStrokeInterval: Double { Double(EventPoster.strokePacingMicros) / 1_000_000.0 }

    public func cursorPosition() async -> ScreenPoint? {
        UserPresence.cursor().map { ScreenPoint(x: $0.x, y: $0.y) }
    }

    public func snapToEdge(app: AppRef, windowId: UInt32?, near point: ScreenPoint, radiusPt: Double) async -> ScreenPoint? {
        guard radiusPt > 0, point.x.isFinite, point.y.isFinite else { return nil }
        guard (try? ensureScreenRecording()) != nil else { return nil }
        guard let wid = windowId ?? Background.focusedWindowId(pid: app.pid),
              let bounds = Background.window(wid)?.bounds,
              bounds.width > 1, bounds.height > 1 else { return nil }
        let pad = radiusPt + 8.0
        let x0 = max(0.0, (point.x - pad - Double(bounds.minX)) / Double(bounds.width))
        let y0 = max(0.0, (point.y - pad - Double(bounds.minY)) / Double(bounds.height))
        let x1 = min(1.0, (point.x + pad - Double(bounds.minX)) / Double(bounds.width))
        let y1 = min(1.0, (point.y + pad - Double(bounds.minY)) / Double(bounds.height))
        guard x1 > x0 + 1e-4, y1 > y0 + 1e-4 else { return nil }
        let norm = ScreenRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        guard let cap = try? await Capture.captureRegion(pid: app.pid, windowId: wid, normalizedRect: norm, zoom: 1, maxSide: 128) else {
            return nil
        }
        return EdgeSnapper.snap(near: point, in: cap.image, radiusPt: radiusPt)?.point
    }

    public func cursorShape() async -> String? {
        (try? await bounded(ms: 80, "cursor shape") {
            await MainActor.run { Self.readSystemCursorShape() }
        }) ?? nil
    }

    @MainActor
    private static let standardCursorHashes: [(UInt64, String)] = {
        let pairs: [(String, NSCursor)] = [
            ("arrow", .arrow), ("iBeam", .iBeam), ("pointingHand", .pointingHand),
            ("openHand", .openHand), ("closedHand", .closedHand), ("crosshair", .crosshair),
            ("resizeLeftRight", .columnResize), ("resizeUpDown", .rowResize),
            ("disappearingItem", .disappearingItem), ("operationNotAllowed", .operationNotAllowed),
            ("dragCopy", .dragCopy), ("dragLink", .dragLink), ("contextualMenu", .contextualMenu),
        ]
        return pairs.compactMap { name, cursor in
            guard let data = cursor.image.tiffRepresentation else { return nil }
            return (fnv1a64(data), name)
        }
    }()

    @MainActor
    private static func readSystemCursorShape() -> String? {
        guard let cur = NSCursor.currentSystem, let data = cur.image.tiffRepresentation else { return nil }
        let h = fnv1a64(data)
        if let hit = standardCursorHashes.first(where: { $0.0 == h }) { return hit.1 }
        return String(format: "custom:%08x", UInt32(truncatingIfNeeded: h))
    }

    private static func fnv1a64(_ data: Data) -> UInt64 {
        var h: UInt64 = 14_695_981_039_346_656_037
        for b in data { h = (h ^ UInt64(b)) &* 1_099_511_628_211 }
        return h
    }

    /// Whether `el` is a compact interactive unlabeled AX control eligible for an amber `[e#]` overlay badge.
    public static func isCompactUnlabeledControl(_ el: UIElement) -> Bool {
        el.isCompactUnlabeledControl
    }

    /// AX element frames on `windowRef` that suppress overlapping `m#` marks: only elements carrying a
    /// non-empty `label`/`visibleText`, or compact interactive unlabeled controls eligible for an `[e#]` badge.
    /// Oversized unlabeled containers/toolbars are excluded so borderless controls inside them still receive `m#`.
    static func interactiveAXFrames(in snap: Snapshot, windowRef: String?) -> [ScreenRect] {
        let passiveContainers: Set<String> = [
            "AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXWebArea", "AXUnknown", "AXToolbar"
        ]
        return snap.elements.compactMap { el in
            if let windowRef, el.windowRef != windowRef { return nil }
            if passiveContainers.contains(el.role) && !el.isInteractive { return nil }
            guard let frame = el.frame, frame.width > 0, frame.height > 0 else { return nil }
            let hasLabel = !(el.label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            let hasVisibleText = !(el.visibleText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            if hasLabel || hasVisibleText {
                return frame
            }
            return isCompactUnlabeledControl(el) ? frame : nil
        }
    }

    private func interactiveAXFrames(forWindowId windowId: UInt32) -> [ScreenRect] {
        lock.withLock {
            for snap in latestSnapshots.values {
                guard let win = snap.windows.first(where: { $0.windowId == windowId }) else { continue }
                return Self.interactiveAXFrames(in: snap, windowRef: win.ref)
            }
            for base in fastBaselines.values {
                let snap = base.snapshot
                guard let win = snap.windows.first(where: { $0.windowId == windowId }) else { continue }
                return Self.interactiveAXFrames(in: snap, windowRef: win.ref)
            }
            return []
        }
    }

    public func regionFreshness(app: AppRef, windowId: UInt32, normalizedRect: ScreenRect, sinceHostTime: UInt64,
                                epoch: UInt64?, streamInstanceId: UInt64?) async -> RegionFreshness {
        await WindowStreamPool.shared.regionFreshness(windowId: CGWindowID(windowId), normalizedRect: normalizedRect,
                                                      sinceHostTime: sinceHostTime, epoch: epoch,
                                                      streamInstanceId: streamInstanceId)
    }

    public func isRegionUnchanged(app: AppRef, windowId: UInt32, normalizedRect: ScreenRect, sinceHostTime: UInt64, epoch: UInt64?) async -> Bool {
        await WindowStreamPool.shared.isRegionUnchanged(windowId: CGWindowID(windowId), normalizedRect: normalizedRect, sinceHostTime: sinceHostTime, epoch: epoch)
    }

    public func settleAll() async {
        await BackgroundFocus.shared.settledAll()
        await WindowStreamPool.shared.stopAll()
    }

    public func fileExists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: (path as NSString).expandingTildeInPath)
    }

    // MARK: Actions

    public func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference) async throws -> ActionOutcome {
        try await perform(action, on: app, preference: preference, window: nil)
    }

    /// Fails with `cancelled` once the current operation may no longer act; checked before every accessibility action.
    func live() throws { try OperationContext.checkLive() }

    public func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference, window: UInt32?) async throws -> ActionOutcome {
        if case .keyUp(let combo) = action {
            // A release is cleanup, allowed even after cancellation or per-app accessibility loss; goes where pressed.
            let start = DispatchTime.now()
            try await EventPoster.shared.releaseKey(combo, fallback: Apps.isFrontmost(app.pid) ? .hid : .process(app.pid))
            return ActionOutcome(mode: Apps.isFrontmost(app.pid) ? .foreground : .background,
                                 durationMs: Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6)
        }
        try ensureAccessibility(for: app)
        installExitHookIfNeeded()
        // The whole action counts as one mutation of its operation: ownership is not handed on while it runs.
        let signal = OperationContext.current?.signal
        try live()
        try signal?.begin()
        defer { signal?.end() }
        assistive.touch(pid: app.pid)
        menuCache.noteUse(app.pid)
        let isDialogCue: Bool = {
            switch action {
            case .menu: return true
            case .key(let combo): return combo.modifiers.contains(.command)
            default: return false
            }
        }()
        lock.withLock {
            actedSinceBaseline[app.pid] = true
            if isDialogCue { lastActionWasDialogCue[app.pid] = true }
        }
        let outcome: ActionOutcome
        do {
            outcome = try await act(action, on: app, preference: preference, window: window)
        } catch {
            // An action that failed may have changed something before it did (text that went in and reads otherwise).
            if app.toolkit == "appkit" { await endEvent(app.pid) }
            throw error
        }
        if outcome.mode == .accessibility, app.toolkit == "appkit" { await endEvent(app.pid) }
        return outcome
    }

    func endEvent(_ pid: pid_t) async {
        let front = Apps.isFrontmost(pid)
        try? await EventPoster.shared.run { try $0.idle(target: .process(pid), physical: front) }
    }

    public func uncorrected(_ rgb: (r: Int, g: Int, b: Int)) -> (r: Int, g: Int, b: Int)? {
        guard let display = CGDisplayCopyColorSpace(CGMainDisplayID()) as CGColorSpace?, let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let color = CGColor(colorSpace: display, components: [CGFloat(rgb.r) / 255, CGFloat(rgb.g) / 255, CGFloat(rgb.b) / 255, 1]),
              let converted = color.converted(to: srgb, intent: .relativeColorimetric, options: nil),
              let c = converted.components, c.count >= 3 else { return nil }
        let out = (r: Int((min(max(c[0], 0), 1) * 255).rounded()), g: Int((min(max(c[1], 0), 1) * 255).rounded()), b: Int((min(max(c[2], 0), 1) * 255).rounded()))
        return out == rgb ? nil : out
    }

    /// An accessibility action on a Cocoa-backed app in the background runs while that app takes its window for key
    /// (see `BackgroundFocus`); `settle` ends it.
    func holdFocus(for el: AXUIElement, app: AppRef, preference: DeliveryPreference, window: UInt32?) async throws {
        guard preference == .backgroundFirst, app.toolkit != "qt", !Apps.isFrontmost(app.pid) else { return }
        let key: CGWindowID?
        if let window, canSkipSheetCheck(pid: app.pid, window: window) {
            key = window
        } else {
            key = AX.element(el, kAXWindowAttribute).flatMap({ AX.windowId($0) }) ?? window ?? Background.focusedWindowId(pid: app.pid)
        }
        guard let key, Background.window(key)?.onScreen == true else { return }
        await BackgroundFocus.shared.engage(pid: app.pid, window: key, knownUnlisted: freshUnlisted(pid: app.pid))
        try live()
    }

    public func settle(_ app: AppRef) async {
        await BackgroundFocus.shared.settled(pid: app.pid)
    }

    // MARK: Helpers

    func element(_ h: ElementHandle) throws -> AXUIElement {
        guard let el = lock.withLock({ registries[h.snapshotId]?[h.ref] }) else {
            throw DesktopError.elementGone("\(h.ref) from snapshot \(h.snapshotId)")
        }
        return el
    }

    private func invalidatePermissionCaches(pid: pid_t) {
        lock.withLock {
            fastBaselines[pid] = nil
            baselineDirtyGen[pid] = nil
            latestSnapshots[pid] = nil
            lastUnlisted[pid] = nil
            activePathField[pid] = nil
        }
        menuCache.evict(pid)
    }

    private func permissionDeniedError(for app: AppRef) -> DesktopError {
        let target = app.bundleId ?? app.name
        return .permissionMissing("Accessibility denied for \(app.name) (grant \(Permissions.responsibleHost()) access to \(target))")
    }

    func ensureAccessibility(for app: AppRef? = nil) throws {
        guard Permissions.isAccessibilityTrusted(bundleId: app?.bundleId) else {
            if let app {
                invalidatePermissionCaches(pid: app.pid)
                throw permissionDeniedError(for: app)
            }
            throw DesktopError.permissionMissing("Accessibility for \(Permissions.responsibleHost())")
        }
    }

    func ensureScreenRecording() throws {
        guard CGPreflightScreenCaptureAccess() else { throw DesktopError.permissionMissing("Screen Recording for \(Permissions.responsibleHost())") }
    }
}
