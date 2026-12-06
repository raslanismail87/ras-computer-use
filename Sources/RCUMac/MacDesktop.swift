import AppKit
@preconcurrency import ApplicationServices
import Foundation
import RCUCore

enum Toolkit: Equatable {
    case appKit, qt, electron, chromium, jvm, other

    nonisolated(unsafe) private static let cache = NSCache<NSNumber, NSString>()

    static func evict(pid: pid_t) {
        cache.removeObject(forKey: NSNumber(value: pid))
    }

    static func of(pid: pid_t) -> Toolkit {
        if let hit = cache.object(forKey: NSNumber(value: pid)) { return from(hit as String) }
        var kind = "appkit"
        let fm = FileManager.default
        if let bundle = NSRunningApplication(processIdentifier: pid)?.bundleURL {
            let frameworks = bundle.appendingPathComponent("Contents/Frameworks")
            if let items = try? fm.contentsOfDirectory(atPath: frameworks.path) {
                if items.contains(where: { $0.hasPrefix("QtCore") || $0.hasPrefix("libQt") || $0.hasPrefix("QtWidgets") || $0.hasPrefix("QtGui") }) {
                    kind = "qt"
                } else if items.contains(where: { $0.hasPrefix("Electron Framework") }) {
                    kind = "electron"
                } else if items.contains(where: { $0.contains("Chromium") || $0.contains("Chrome Framework") || $0.hasPrefix("libcef") }) {
                    kind = "chromium"
                }
            }
            if kind == "appkit" {
                let jbr = bundle.appendingPathComponent("Contents/jbr").path
                let homeJli = bundle.appendingPathComponent("Contents/Home/lib/libjli.dylib").path
                var hasJVM = fm.fileExists(atPath: jbr) || fm.fileExists(atPath: homeJli)
                if !hasJVM {
                    let plugins = bundle.appendingPathComponent("Contents/PlugIns")
                    if let items = try? fm.contentsOfDirectory(atPath: plugins.path) {
                        hasJVM = items.contains { item in
                            let base = plugins.appendingPathComponent(item)
                            return fm.fileExists(atPath: base.appendingPathComponent("Contents/Home/lib/libjli.dylib").path)
                                || fm.fileExists(atPath: base.appendingPathComponent("Contents/Home/jre/lib/libjli.dylib").path)
                        }
                    }
                }
                if !hasJVM, let info = Bundle(url: bundle)?.infoDictionary {
                    hasJVM = info["JVMRuntime"] != nil || info["JVMOptions"] != nil || info["JVMMainClassName"] != nil
                }
                if hasJVM { kind = "jvm" }
            }
        }
        cache.setObject(kind as NSString, forKey: NSNumber(value: pid))
        return from(kind)
    }

    private static func from(_ s: String) -> Toolkit {
        switch s {
        case "qt": return .qt
        case "electron": return .electron
        case "chromium": return .chromium
        case "jvm": return .jvm
        case "appkit": return .appKit
        default: return .other
        }
    }
}

/// macOS implementation of the engine's platform boundary.
public final class MacDesktop: DesktopIO, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshotCounter: UInt64 = 0
    private var registries: [UInt64: [String: AXUIElement]] = [:]
    private var registryOrder: [UInt64] = []
    /// Per app: whether its focused window changed since keystrokes were last made to reach it (see `ensureKeyWindow`).
    private var focusWatch: [pid_t: (task: Task<Void, Never>, changed: Bool)] = [:]
    /// Per app: live-fenced baseline for O(1) targeted refreshes across rapid observe-act loops.
    private var fastBaselines: [pid_t: AXSnapshotter.FastBaseline] = [:]
    /// Per app: whether RCU performed any action since `fastBaselines[pid]` was captured.
    private var actedSinceBaseline: [pid_t: Bool] = [:]
    /// Per app: whether the last action was a menu/command cue that could open a sheet or Powerbox panel.
    private var lastActionWasDialogCue: [pid_t: Bool] = [:]
    /// Per app: most recent snapshot (used by `visualScene` to subtract live interactive AX frames).
    private var latestSnapshots: [pid_t: Snapshot] = [:]
    /// Per app: recently observed unlisted on-screen windows (reused by `BackgroundFocus.engage` while no events intervened).
    private var lastUnlisted: [pid_t: (ids: Set<CGWindowID>, at: UInt64, events: Int)] = [:]
    /// Per app: cached `PathTextField` AX element from Go-to-folder sheets for ~0.3 ms dismissal checks.
    private var activePathField: [pid_t: AXUIElement] = [:]
    private let assistive = AssistiveClientTracker()
    private var assistiveSweeper: Task<Void, Never>?
    private var exitHookInstalled = false

    public init() {}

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
    private func freshUnlisted(pid: pid_t) -> Set<CGWindowID>? {
        guard AXEventCenter.shared.isObserved(pid: pid) else { return nil }
        let now = DispatchTime.now().uptimeNanoseconds
        let events = AXEventCenter.shared.eventCount(pid: pid)
        return lock.withLock {
            guard let hit = lastUnlisted[pid], hit.events == events, now >= hit.at, now - hit.at < 150_000_000 else { return nil }
            return hit.ids
        }
    }

    /// Returns the cached live `AXUIElement` for `windowId` when it matches the app's latest fast baseline.
    private func cachedWindowElement(pid: pid_t, id: CGWindowID) -> AXUIElement? {
        lock.withLock {
            guard let base = fastBaselines[pid], base.focusedWindowId == id else { return nil }
            return base.focusedWindowEl
        }
    }

    /// Guarded sheet check: skips walking window children only when `AXEventCenter` is observing `pid`, the baseline
    /// is `< 500 ms` old with no `AXSheet`, live WindowServer window IDs for `pid` are unchanged (catching out-of-process
    /// Powerbox sheets), structuralCount is unchanged, and the last action was not a menu/command/dialog cue.
    private func canSkipSheetCheck(pid: pid_t, window id: CGWindowID) -> Bool {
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

    private func sheet(of observed: CGWindowID, pid: pid_t) -> (id: CGWindowID, frame: ScreenRect?)? {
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

    public func launch(_ query: String) async throws -> AppRef {
        try ensureAccessibility()
        return try await Apps.launch(query)
    }

    public func activate(_ app: AppRef) async throws {
        try await yieldToUser()
        try await Apps.activate(app.pid)
        try await Spaces.follow(pid: app.pid, window: nil, name: app.name)
    }

    public func openFile(path: String, inApp app: AppRef) async throws {
        try ensureAccessibility()
        try live()
        installExitHookIfNeeded()
        try await Apps.openFile(path: path, inApp: app)
        lock.withLock { actedSinceBaseline[app.pid] = true }
    }

    public func windowExists(id: UInt32) async -> Bool? {
        WindowServer.windowExists(id: CGWindowID(id))
    }

    public func pathFieldClosed(pid: Int32) async -> Bool? {
        guard pid > 0, AXIsProcessTrusted() else { return nil }
        if let cached = lock.withLock({ activePathField[pid] }) {
            switch AX.answer(cached, [kAXRoleAttribute, "AXIdentifier", kAXPositionAttribute]) {
            case .gone:
                lock.withLock { activePathField[pid] = nil }
                return true
            case .stalled:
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
            case .stalled:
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
            case .stalled:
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
        try ensureAccessibility()
        installExitHookIfNeeded()
        // Ensure AXObserver is active before reading/capturing baselines so dirty-element incremental refresh works
        // from the very first `look` or `act` on this process.
        AXEventCenter.shared.ensureObserved(pid: app.pid)
        let id: UInt64 = lock.withLock { snapshotCounter += 1; return snapshotCounter }
        // Proactively announce assistive access on lazy-AX toolkits (Chromium, Electron, JVM) before the first walk
        // so the accessibility tree is materialized without wasting a hollow first pass.
        let proactiveAnnounced = (app.toolkit == "chromium" || app.toolkit == "electron" || app.toolkit == "jvm")
            ? announceAssistiveClient(app.pid, toolkit: app.toolkit) : false
        assistive.touch(pid: app.pid)

        // Attempt O(1) live-fenced dirty-element refresh before falling back to a full BFS walk.
        let (prevBaseline, acted) = lock.withLock { (fastBaselines[app.pid], actedSinceBaseline[app.pid] ?? true) }
        if !proactiveAnnounced, let prev = prevBaseline,
           let fast = AXSnapshotter.fastRefresh(app: app, id: id, options: options, baseline: prev, actedSinceBaseline: acted) {
            let events = AXEventCenter.shared.eventCount(pid: app.pid)
            let now = DispatchTime.now().uptimeNanoseconds
            lock.withLock {
                fastBaselines[app.pid] = fast.baseline
                actedSinceBaseline[app.pid] = false
                latestSnapshots[app.pid] = fast.result.snapshot
                lastUnlisted[app.pid] = (fast.unlisted, now, events)
                registries[id] = fast.result.registry
                registryOrder.append(id)
                while registryOrder.count > 24 { registries[registryOrder.removeFirst()] = nil }
            }
            return fast.result.snapshot
        }

        let refs = refTable(app.pid)
        let first = refs.isUnused
        var result = AXSnapshotter.snapshot(app: app, id: id, options: options, refs: refs)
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
                result = AXSnapshotter.snapshot(app: app, id: id, options: options, refs: refs)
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
            let cap = AXSnapshotter.captureBaseline(app: app, result: result, options: options, onScreenIds: onScreenIds)
            capturedBaseline = cap.baseline
            capturedUnlisted = cap.unlisted
        }
        let events = AXEventCenter.shared.eventCount(pid: app.pid)
        let now = DispatchTime.now().uptimeNanoseconds
        lock.withLock {
            if let capturedBaseline {
                fastBaselines[app.pid] = capturedBaseline
                actedSinceBaseline[app.pid] = false
                lastActionWasDialogCue[app.pid] = false
            } else if options.maxElements > 0 {
                fastBaselines[app.pid] = nil
            }
            if options.maxElements > 0 { latestSnapshots[app.pid] = result.snapshot }
            if let capturedUnlisted { lastUnlisted[app.pid] = (capturedUnlisted, now, events) }
            registries[id] = result.registry
            registryOrder.append(id)
            while registryOrder.count > 24 { registries[registryOrder.removeFirst()] = nil }
        }
        return result.snapshot
    }

    private static func waitForTreePopulation(pid: pid_t, withinMs ms: Int) async {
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
    /// escalating to `AXEnhancedUserInterface` only if `hollowContent` persists after 500 ms.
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
        try ensureAccessibility()
        return menuIndex(pid: app.pid, refresh: ProcessInfo.processInfo.environment["RCU_DEBUG_SELECTION"] == "1").commands
    }

    public func menuTopLevelTitles(_ app: AppRef) async throws -> [String] {
        try ensureAccessibility()
        return menuCache.topLevelTitles(pid: app.pid)
    }

    private let menuCache = MenuCache()

    private func menuIndex(pid: pid_t, refresh: Bool) -> MenuIndexer.Index { menuCache.index(pid: pid, refresh: refresh) }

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

    public func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox] {
        try ensureScreenRecording()
        guard let app else {
            let native = try await bounded(ms: 4000, "the screen capture") { try await Capture.rectCGImage(region) }
            return try OCR.recognize(cgImage: native.cgImage, frame: native.frame, accurate: true)
        }
        // The region's own window: a dialog is a window of its own, which a capture of the app's input window (often the
        // main window behind it) does not show. Crop directly on the GPU via `sourceRect` and pass CGImage zero-copy to Vision.
        let shown = WindowServer.windows(pid: app.pid)
        let (holderId, holderBounds): (CGWindowID?, CGRect?) = {
            if let id = Self.window(holding: region, among: shown) {
                return (id, shown.first { $0.id == id }?.bounds)
            }
            let popups = Background.onScreenWindows(pid: app.pid)
                .filter { $0.layer >= 0 && $0.bounds.width >= 16 && $0.bounds.height >= 16 }
                .map { WindowServer.Window(id: $0.id, title: "", layer: $0.layer, bounds: $0.bounds, placement: .onScreen) }
            if let popupId = Self.window(holding: region, among: popups) {
                return (popupId, popups.first { $0.id == popupId }?.bounds)
            }
            return (nil, nil)
        }()
        let normRect: ScreenRect?
        if let b = holderBounds, b.width > 0, b.height > 0 {
            let wf = ScreenRect(x: b.minX, y: b.minY, width: b.width, height: b.height)
            guard let hit = region.intersection(wf) else { return [] }
            normRect = ScreenRect(
                x: (hit.minX - wf.minX) / wf.width,
                y: (hit.minY - wf.minY) / wf.height,
                width: hit.width / wf.width,
                height: hit.height / wf.height
            )
        } else {
            normRect = nil
        }
        let native = try await bounded(ms: 4000, "the screen capture") {
            try await Capture.windowCGImage(pid: app.pid, windowId: holderId, normalizedRect: normRect)
        }
        if normRect != nil {
            return try OCR.recognize(cgImage: native.cgImage, frame: native.frame, accurate: true)
        }
        let full = Capture.pixels(from: native.cgImage, origin: native.origin, scale: native.scale)
        guard let cropped = Self.crop(full, to: region) else { return [] }
        return try OCR.recognize(cropped, accurate: true)
    }

    /// The shown window whose frame matches `region` best (it is usually one window's frame), else the front-most one
    /// holding most of it; nil when no shown window holds half of it. `windows` are front to back.
    static func window(holding region: ScreenRect, among windows: [WindowServer.Window]) -> CGWindowID? {
        let r = CGRect(x: region.x, y: region.y, width: region.width, height: region.height)
        guard r.width > 0, r.height > 0 else { return nil }
        func area(_ c: CGRect) -> Double { c.isNull ? 0 : Double(c.width * c.height) }
        let shown = windows.filter { $0.placement != .notShown }
        let overlap = shown.map { w -> (id: CGWindowID, held: Double, iou: Double) in
            let common = area(w.bounds.intersection(r))
            return (w.id, common / area(r), common / max(1, area(w.bounds) + area(r) - common))
        }
        if let best = overlap.max(by: { $0.iou < $1.iou }), best.iou >= 0.8 { return best.id }
        return overlap.first { $0.held >= 0.5 }?.id
    }

    static func crop(_ image: CapturedImage, to region: ScreenRect) -> CapturedImage? {
        guard let r = region.intersection(image.frame) else { return nil }
        let x0 = Int(((r.minX - image.origin.x) * image.scale).rounded(.down)), y0 = Int(((r.minY - image.origin.y) * image.scale).rounded(.down))
        let w = min(image.width - x0, Int((r.width * image.scale).rounded(.up))), h = min(image.height - y0, Int((r.height * image.scale).rounded(.up)))
        guard w > 0, h > 0 else { return nil }
        var out = [UInt8](repeating: 0, count: w * h * 4)
        image.pixels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for y in 0..<h {
                    let s = ((y0 + y) * image.width + x0) * 4
                    dst.baseAddress!.advanced(by: y * w * 4).update(from: src.baseAddress!.advanced(by: s), count: w * 4)
                }
            }
        }
        return CapturedImage(width: w, height: h, pixels: out,
                             origin: ScreenPoint(x: image.origin.x + Double(x0) / image.scale, y: image.origin.y + Double(y0) / image.scale),
                             scale: image.scale)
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

    /// Lightweight ~1–2 ms live window-header fence for `StepExecutor.targetScopedSnapshot`: verifies live WindowServer
    /// on-screen non-desktop windows, AX window list/focus/main IDs (matching `LiveAXSource.appHeader` focus semantics),
    /// window frames, and dialog/sheet presence without walking any elements.
    public func windowHeaderCheck(_ app: AppRef) async -> WindowHeaderCheck? {
        guard AXIsProcessTrusted() else { return nil }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        // Exclude negative-layer desktop windows (e.g. Finder Desktop layer=-2147483603) to match `WindowServer.windows`.
        let liveWS = Background.onScreenWindows(pid: app.pid).filter { $0.layer >= 0 }
        var wsById: [CGWindowID: Background.WindowRecord] = [:]
        wsById.reserveCapacity(liveWS.count)
        for w in liveWS { wsById[w.id] = w }
        let liveOnScreenIds = Set(liveWS.map(\.id))

        let appEl = AX.app(app.pid)
        guard case .values(let hv) = AX.answer(appEl, [kAXWindowsAttribute, kAXFocusedWindowAttribute, kAXMainWindowAttribute, kAXFocusedUIElementAttribute]) else {
            return nil
        }
        let axWins = (hv[0] as? [AXUIElement]) ?? []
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
           !dialogCue, !base.hasSheet,
           Set(compactAxIds) == Set(base.axWindowIds),
           liveOnScreenIds == base.onScreenWindowIds,
           AXEventCenter.shared.isObserved(pid: app.pid),
           AXEventCenter.shared.structuralCount(pid: app.pid) == base.structuralCount,
           nowNs >= base.capturedAtNs, nowNs - base.capturedAtNs < 2_000_000_000 {
            let entries: [WindowHeaderCheck.WindowEntry] = base.snapshot.windows.map { w in
                let liveRec = w.windowId.flatMap { wsById[$0] }
                let frame = liveRec.map { ScreenRect(x: $0.bounds.minX, y: $0.bounds.minY, width: $0.bounds.width, height: $0.bounds.height) } ?? w.frame
                let isDialog = w.role == "AXSheet" || w.subrole == "AXDialog" || w.subrole == "AXSystemDialog"
                let placement: WindowPlacement? = liveRec?.onScreen == true ? nil : w.placement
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
        var entries: [WindowHeaderCheck.WindowEntry] = []
        entries.reserveCapacity(axWins.count)
        var hasDialogOrSheet = false
        for (i, winEl) in axWins.enumerated() {
            let wid = axWinIds[i]
            let liveRec = wid.flatMap { wsById[$0] }
            var role = "AXWindow"
            var subrole: String?
            var isModal = false
            var axFrame: ScreenRect?
            if case .values(let v) = winAnswers[i] {
                role = AX.stringValue(v[0]) ?? "AXWindow"
                subrole = AX.stringValue(v[1])
                isModal = AX.boolValue(v[2]) == true
                axFrame = AX.frame(position: v[3], size: v[4])
            }
            let frame = liveRec.map { ScreenRect(x: $0.bounds.minX, y: $0.bounds.minY, width: $0.bounds.width, height: $0.bounds.height) } ?? axFrame
            let isDialog = isModal || role == "AXSheet" || subrole == "AXDialog" || subrole == "AXSystemDialog"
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

        // Detect newly appeared unlisted on-screen windows (e.g. out-of-process Powerbox Open/Save sheets or popovers),
        // ignoring already-known unlisted windows and tiny <60x40 helper/chrome windows.
        let liveUnlisted = liveOnScreenIds.subtracting(compactAxIds)
        if !liveUnlisted.isEmpty {
            let baselineUnlisted = prevBaseline.map { $0.onScreenWindowIds.subtracting($0.axWindowIds) } ?? knownUnlisted ?? []
            let freshUnlisted = liveUnlisted.subtracting(baselineUnlisted).filter { wid in
                guard let rec = wsById[wid] else { return false }
                return rec.bounds.width >= 60 && rec.bounds.height >= 40
            }
            if !freshUnlisted.isEmpty {
                hasDialogOrSheet = true
            }
        }
        if !hasDialogOrSheet, let fw = effectiveFocusedWin ?? axWins.first, let fwid = AX.windowId(fw),
           !canSkipSheetCheck(pid: app.pid, window: fwid) {
            if Background.sheet(ofWindowElement: fw, id: fwid) != nil {
                hasDialogOrSheet = true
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
        try ensureScreenRecording()
        return try await bounded(ms: 4000, "visual image comparison") {
            try await VisionPerception.compareImage(windowId: windowId, normalizedRect: normalizedRect, referencePath: referencePath, keyFiles: keyFiles)
        }
    }

    public func locatePopupItem(windowId: UInt32, text: String) async -> ScreenPoint? {
        guard (try? ensureScreenRecording()) != nil else { return nil }
        guard let native = try? await Capture.windowCGImage(windowId: windowId, maxSide: 800) else { return nil }
        let boxes = (try? OCR.recognize(cgImage: native.cgImage, frame: native.frame, accurate: true, splitTokens: false)) ?? []
        let want = Resolver.fold(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !want.isEmpty else { return nil }
        if let exact = boxes.first(where: { Resolver.fold($0.text).trimmingCharacters(in: .whitespacesAndNewlines) == want }) {
            return exact.frame.center
        }
        if let pref = boxes.first(where: { Resolver.fold($0.text).trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(want) }) {
            return pref.frame.center
        }
        if let contains = boxes.first(where: { Resolver.fold($0.text).trimmingCharacters(in: .whitespacesAndNewlines).contains(want) }) {
            return contains.frame.center
        }
        return nil
    }

    /// Captures a lightweight one-shot pre-step baseline (`maxSide: 960`) for `act(image: "diff")`,
    /// isolated from `WindowPulse` monitoring streams.
    public func captureDiffBaseline(app: AppRef, windowId: UInt32?) async throws -> VisualDiffBaseline {
        try ensureScreenRecording()
        return try await bounded(ms: 4000, "visual diff baseline") {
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
        quality: Double = 0.8
    ) async throws -> (summary: VisualDiffSummary, jpeg: Data?) {
        if mode == .none {
            return (VisualDiffSummary(changedFraction: 0, changedPixels: 0, meanDeltaE: 0, omittedImage: true, cropped: false), nil)
        }
        try ensureScreenRecording()
        return try await bounded(ms: 4000, "visual diff capture") {
            let effectiveId = windowId ?? baseline?.windowId
            let native = try await Capture.windowCGImage(pid: app.pid, windowId: effectiveId)
            let after = Capture.pixels(from: native.cgImage, origin: native.origin, scale: native.scale)
            let winRect = ScreenRect(
                x: Double(native.windowFrame.minX), y: Double(native.windowFrame.minY),
                width: Double(native.windowFrame.width), height: Double(native.windowFrame.height)
            )
            if let base = baseline {
                return try VisualDiffEngine.computeVisualDiff(
                    before: base.image, after: after, windowFrame: winRect,
                    canvasFrame: canvasFrame, mode: mode, roi: roi, quality: quality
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
            case .roi:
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
                changedFraction: 1.0, changedPixels: after.width * after.height, meanDeltaE: 0,
                windowBox: ScreenRect(x: 0, y: 0, width: 1, height: 1),
                canvasBox: canvasFrame.map { _ in ScreenRect(x: 0, y: 0, width: 1, height: 1) },
                omittedImage: false, cropped: cropped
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

    /// Whether `el` is a compact interactive unlabeled AX control eligible for an amber `[e#]` overlay badge.
    public static func isCompactUnlabeledControl(_ el: UIElement) -> Bool {
        guard !el.ref.isEmpty, el.isInteractive, let f = el.frame,
              f.width >= 6, f.width <= 260, f.height >= 6, f.height <= 68 else { return false }
        let hasLabel = !(el.label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasText = !(el.visibleText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return !hasLabel && !hasText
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
    private func live() throws { try OperationContext.checkLive() }

    public func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference, window: UInt32?) async throws -> ActionOutcome {
        try ensureAccessibility()
        installExitHookIfNeeded()
        if case .keyUp(let combo) = action {
            // A release is cleanup, allowed after cancellation; it goes wherever the key was pressed.
            let start = DispatchTime.now()
            try await EventPoster.shared.releaseKey(combo, fallback: Apps.isFrontmost(app.pid) ? .hid : .process(app.pid))
            return ActionOutcome(mode: Apps.isFrontmost(app.pid) ? .foreground : .background,
                                 durationMs: Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6)
        }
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
        await WindowStreamPool.shared.noteActionCompleted(windowId: window.map { CGWindowID($0) })
        return outcome
    }

    /// AppKit finishes at the end of an event what the event began: only then is a change taken into the document (its
    /// undo group closed, the document marked as edited, its first edit checked). An accessibility action runs outside
    /// any event, so what it changed waits for the app's next event, however much later that comes, and in a run that
    /// is the command which follows: a Save then starts while the edit before it is still being taken in, waits on the
    /// main thread for the document, and the document waits for the main thread (TextEdit hung for good in 17 of 56
    /// runs of "new document, type, Cmd+S"). An event that changes nothing lets the app finish at once, as it does
    /// after a keystroke. It goes to the app alone, and a call that was cancelled meanwhile sends none.
    private static func menuSnapshot(_ menu: AXUIElement?) -> [(String, String)]? {
        guard let menu else { return nil }
        let kids = AX.elements(menu, kAXChildrenAttribute)
        guard !kids.isEmpty else { return nil }
        let vals = AX.answers(kids, [kAXTitleAttribute, "AXMenuItemMarkChar"], workers: min(4, kids.count))
        var out: [(String, String)] = []
        out.reserveCapacity(vals.count)
        for ans in vals {
            guard case .values(let v) = ans else { return nil }
            out.append((AX.stringValue(v[0]) ?? "", AX.stringValue(v[1]) ?? ""))
        }
        return out
    }

    private func endEvent(_ pid: pid_t) async {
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
    private func holdFocus(for el: AXUIElement, app: AppRef, preference: DeliveryPreference, window: UInt32?) async throws {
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

    private func act(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference, window: UInt32?) async throws -> ActionOutcome {
        let start = DispatchTime.now()
        func done(_ mode: DeliveryMode, honored: Bool? = nil, note: String? = nil) -> ActionOutcome {
            ActionOutcome(mode: mode, honored: honored, durationMs: Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6, note: note)
        }
        switch action {
        case .press(let h):
            let el = try element(h)
            try live()
            try await holdFocus(for: el, app: app, preference: preference, window: window)
            if AX.actions(el).contains(kAXPressAction as String) {
                let result = AX.perform(el, kAXPressAction)
                if result == .success { return done(.accessibility) }
                // A press the app may still have performed (it answered late or not at all) is not repeated as a click.
                if !Self.surelyNotPerformed(result) {
                    var o = done(.accessibility, note: "the app did not confirm the press (\(result.rawValue))")
                    o.receipt = .uncertain
                    return o
                }
            }
            guard let f = AX.frame(el) else { throw DesktopError.unsupported("element has no press action and no frame") }
            return try await pointer(.click(f.center, button: .left, count: 1, modifiers: []), app: app, preference: preference,
                                     window: window ?? AX.element(el, kAXWindowAttribute).flatMap { AX.windowId($0) }, start: start)
        case .setValue(let h, let value) where (try? element(h)).flatMap({ AX.string($0, kAXRoleAttribute) }) == "AXPopUpButton":
            let el = try element(h)
            return try await choosePopupItem(value, in: el, app: app, preference: preference, window: window, start: start)
        case .setValue(let h, let value):
            let el = try element(h)
            if AX.string(el, "AXIdentifier") == "PathTextField" {
                lock.withLock { activePathField[app.pid] = el }
            }
            if let honored = try await Self.writeValue(value, into: el, prepare: {
                try live()
                try await holdFocus(for: el, app: app, preference: preference, window: window)
            }) {
                if honored { return done(.accessibility, honored: true) }
                // Non-editable AXComboBox (e.g. Qt QComboBox): fall back to popup selection when direct write fails.
                if AX.string(el, kAXRoleAttribute) == "AXComboBox" {
                    let picked = try await choosePopupItem(value, in: el, app: app, preference: preference, window: window, start: start)
                    if picked.honored == true { return picked }
                }
                return done(.accessibility, honored: false)
            }
            if AX.string(el, kAXRoleAttribute) == "AXComboBox" {
                return try await choosePopupItem(value, in: el, app: app, preference: preference, window: window, start: start)
            }
            return done(.accessibility, honored: false, note: "value not settable")
        case .focus(let h):
            let el = try element(h)
            if AX.string(el, "AXIdentifier") == "PathTextField" {
                lock.withLock { activePathField[app.pid] = el }
            }
            try live()
            // Keys go to the key window, so the element's own window (e.g. a non-modal dialog) is raised and focused too.
            if let window = AX.element(el, kAXWindowAttribute) {
                AX.perform(window, kAXRaiseAction)
                AX.set(window, kAXMainAttribute, kCFBooleanTrue)
                AX.set(AX.app(app.pid), kAXFocusedWindowAttribute, window)
            }
            AX.set(el, kAXFocusedAttribute, kCFBooleanTrue)
            // Honoured only when the app's keyboard focus really is the element (Qt may focus it inside a window that
            // is not key, and keystrokes would then reach another widget).
            let honored = AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute).map { CFEqual($0, el) } ?? false
            return done(.accessibility, honored: honored)
        case .selectText(let h, let text):
            let (el, ns, range) = try textRange(h, app: app, text: text)
            try Self.refuseSecure(el, "select text in")
            guard AX.isSettable(el, kAXSelectedTextRangeAttribute) else {
                throw DesktopError.unsupported("the element's selection cannot be set through accessibility; select with keys")
            }
            try live()
            // Commands such as Bold act on the first responder's selection, so the element must be focused.
            if AX.boolValue(AX.attribute(el, kAXFocusedAttribute)) != true { AX.set(el, kAXFocusedAttribute, kCFBooleanTrue) }
            var cf = CFRange(location: range.location, length: range.length)
            guard let axRange = AXValueCreate(.cfRange, &cf) else { throw DesktopError.failed("could not build the range") }
            AX.set(el, kAXSelectedTextRangeAttribute, axRange)
            let selected = AX.string(el, kAXSelectedTextAttribute)
            return done(.accessibility, honored: selected == ns.substring(with: range),
                        note: "selected \(range.length) characters at \(range.location)")
        case .raise(let h):
            let el = try element(h)
            try live()
            AX.perform(el, kAXRaiseAction)
            AX.set(el, kAXMainAttribute, kCFBooleanTrue)
            return done(.accessibility)
        case .scrollToVisible(let h):
            let el = try element(h)
            try live()
            try await holdFocus(for: el, app: app, preference: preference, window: window)
            let result = AX.perform(el, "AXScrollToVisible")
            return done(.accessibility, honored: result == .success)
        case .menu(let path):
            // 1. Check warm cached menu index (0 IPCs) if valid; 2. Else try lazy single-branch resolution (~1.5 ms,
            // 8–15 IPCs) distinguishing a confirmed branch miss (skipping 35–50 ms full menu-bar rebuild thrash) from
            // inconclusive suffix paths / stalls; 3. Fall back to full `MenuCache` rebuild only when inconclusive.
            var found: (MenuCommand, AXUIElement)?
            var confirmedBranchMiss = false
            if let warm = menuCache.cached(pid: app.pid), let hit = MenuIndexer.find(path, in: warm),
               MenuIndexer.leadsToMenuBar(hit.1, read: MenuIndexer.step) != false {
                found = hit
            }
            if found == nil {
                switch MenuIndexer.resolveDetailed(path: path, pid: app.pid) {
                case .found(let cmd, let el):
                    found = (cmd, el)
                case .branchCheckedNotFound:
                    confirmedBranchMiss = true
                case .inconclusive:
                    break
                }
            }
            if found == nil, !confirmedBranchMiss {
                let index = menuIndex(pid: app.pid, refresh: true)
                found = MenuIndexer.find(path, in: index)
            }
            guard let (cmd, el) = found else { throw DesktopError.failed("menu command not found: \(path.joined(separator: " › "))") }
            let pid = app.pid
            let frontmost = Apps.isFrontmost(pid)
            // Alternates, and commands of a background app that have a shortcut, go through the keyboard: key equivalents
            // are validated when dispatched, while an inactive app's menu items keep stale enabled states (pressing a
            // disabled item reports success and does nothing).
            func enabledNow() -> Bool { AX.boolValue(AX.attribute(el, kAXEnabledAttribute)) ?? cmd.enabled }
            // With no window there is nothing to make key, and app-level commands (New, Open) work through a plain press.
            let appLevel = !frontmost && !cmd.alternate && !Background.hasWindow(pid: pid) && enabledNow()
            try live()
            if appLevel, preference == .backgroundFirst, AX.perform(el, kAXPressAction) == .success {
                return done(.accessibility, note: cmd.displayPath)
            }
            if let combo = cmd.shortcut.flatMap(KeyCombo.init(parsing:)), cmd.alternate || (!frontmost && preference == .backgroundFirst) {
                var outcome = try await keyboard(app: app, preference: preference, window: window, start: start) { poster, target in
                    try poster.key(combo, target: target, phase: .press)
                }
                outcome.note = "\(cmd.displayPath) (sent as its shortcut \(combo))"
                return outcome
            }
            func press() throws {
                try live()
                let result = AX.perform(el, kAXPressAction)
                if result == .success { return }
                // Pressed again only when the first press certainly did not happen (a stale element), never on a late answer.
                guard Self.surelyNotPerformed(result) else { return }
                if let (_, again) = MenuIndexer.resolve(path: path, pid: pid), AX.perform(again, kAXPressAction) == .success {
                    return
                }
                let fresh = menuIndex(pid: pid, refresh: true)
                guard let (_, again) = MenuIndexer.find(path, in: fresh), AX.perform(again, kAXPressAction) == .success else {
                    throw DesktopError.failed("menu press failed: \(cmd.displayPath)")
                }
            }
            let note = cmd.displayPath
            if !frontmost {
                // Without a shortcut: the app takes its window for key (a background app has no key window, so
                // responder-chain commands would go nowhere), then the press, and a report whether something happened. A press
                // without a visible effect may still be on its way, so it is never repeated here.
                if preference == .backgroundFirst, Background.isAvailable, enabledNow(), let target = window ?? Background.focusedWindowId(pid: pid) {
                    let knownUnlisted = freshUnlisted(pid: pid)
                    guard DeliveryHints.effectEvidence else {
                        // The caller judges the effect itself: the app only has to have taken the window for key first.
                        await BackgroundFocus.shared.engage(pid: pid, window: target, knownUnlisted: knownUnlisted)
                        try press()
                        return done(.accessibility, note: note)
                    }
                    let stateBefore = AX.read(el, [kAXTitleAttribute, kAXEnabledAttribute, "AXMenuItemMarkChar", kAXParentAttribute])
                    let hadStateBefore = stateBefore != nil
                    let titleBefore = stateBefore.flatMap { AX.stringValue($0[0]) } ?? ""
                    let enabledBefore = stateBefore.flatMap { AX.boolValue($0[1]) }
                    let markBefore = stateBefore.flatMap { AX.stringValue($0[2]) } ?? ""
                    let parentMenu = stateBefore?[3].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
                    let siblingsBefore = Self.menuSnapshot(parentMenu)
                    let probe = await Self.keyedProbe(pid: pid, window: target, knownUnlisted: knownUnlisted)
                    defer { probe.cancel() }
                    try press()
                    // Flush AppKit's event boundary *before* reading toggle state or waiting on EffectProbe so
                    // responder-chain menu updates commit immediately instead of stalling until perform() returns.
                    if app.toolkit == "appkit" { await endEvent(pid) }
                    // Direct live evidence for toggle/checkable/renaming menu items (avoids waiting out EffectProbe when
                    // only the menu title, checkmark, or enabled state toggled without a visible canvas diff).
                    final class MenuElementBox: @unchecked Sendable {
                        let el: AXUIElement
                        let parent: AXUIElement?
                        init(_ el: AXUIElement, parent: AXUIElement?) {
                            self.el = el
                            self.parent = parent
                        }
                    }
                    let menuBox = MenuElementBox(el, parent: parentMenu)
                    let menuItemChanged: @Sendable () -> Bool = {
                        guard let stateAfter = AX.read(menuBox.el, [kAXTitleAttribute, kAXEnabledAttribute, "AXMenuItemMarkChar"]) else {
                            // Menu item was replaced/removed on toggle (e.g. "Show X" swapped for "Hide X").
                            return hadStateBefore
                        }
                        let titleAfter = AX.stringValue(stateAfter[0]) ?? ""
                        let enabledAfter = AX.boolValue(stateAfter[1])
                        let markAfter = AX.stringValue(stateAfter[2]) ?? ""
                        if titleAfter != titleBefore || markAfter != markBefore || enabledAfter != enabledBefore {
                            return true
                        }
                        if let beforeList = siblingsBefore, let afterList = Self.menuSnapshot(menuBox.parent) {
                            return beforeList.count != afterList.count
                                || zip(beforeList, afterList).contains { $0.0 != $1.0 || $0.1 != $1.1 }
                        }
                        return false
                    }
                    if menuItemChanged() {
                        var outcome = done(.accessibility, note: note)
                        outcome.receipt = .applied
                        return outcome
                    }
                    let probeTimeout = probe.noEffectTimeoutMs
                    let seen = await withTaskGroup(of: Bool?.self) { group in
                        group.addTask { await probe.observed(withinMs: probeTimeout) }
                        group.addTask {
                            for delayMs in [18, 27] {
                                try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
                                if Task.isCancelled { return nil }
                                if menuItemChanged() { return true }
                            }
                            return nil
                        }
                        var observed: Bool?
                        for await result in group {
                            if result == true {
                                group.cancelAll()
                                return true
                            }
                            if let result { observed = result }
                        }
                        return observed ?? false
                    }
                    var outcome = done(.accessibility, note: note + (seen ? "" : ": no effect seen yet in the background"))
                    outcome.receipt = seen ? .applied : .uncertain
                    return outcome
                }
                try await yieldToUser()
                try live()
                try await Apps.activate(pid)
                try await Spaces.follow(pid: pid, window: nil, name: app.name)
                _ = await Self.waitFocusedWindow(pid: pid, window: nil, timeoutMs: 300)
            }
            if enabledNow() {
                try press()
                return done(frontmost ? .accessibility : .foreground, note: note)
            }
            // A command the previous step makes possible (a document still opening) can lag it: wait briefly for it.
            for _ in 0..<50 where !enabledNow() {
                try? await Task.sleep(nanoseconds: 30_000_000)
                try live()
            }
            if enabledNow() {
                try press()
                return done(frontmost ? .accessibility : .foreground, note: note + " (enabled after waiting)")
            }
            // Opening the menus revalidates the item; it is pressed only if it is really enabled.
            try live()
            guard try await Self.pressThroughOpenMenu(cmd.path, pid: pid) else {
                throw DesktopError.failed("menu command is disabled: \(cmd.displayPath) (its precondition is not met, e.g. nothing is selected)")
            }
            return done(frontmost ? .accessibility : .foreground, note: note + " (revalidated by opening the menu)")
        case .click, .drag, .draw, .hover, .scroll:
            return try await pointer(action, app: app, preference: preference, window: window, start: start)
        case .paste(let text):
            let pasteFocusedEl = AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute)
            if let pasteFocusedEl, Self.isSecureField(pasteFocusedEl) { throw DesktopError.refused("will not paste into a secure (password) field") }
            try Self.validateFocusState(app: app, window: window, preference: preference, checkHidden: true, focusedElement: pasteFocusedEl)
            return try await performPaste(text, app: app, preference: preference, window: window, start: start)
        case .key(let combo), .keyDown(let combo), .keyUp(let combo):
            // A shortcut is the app's command wherever focus is; a plain key edits or moves in the focused element. A release
            // always goes out.
            var release = false
            if case .keyUp = action { release = true }
            let checkHidden = !release && !combo.modifiers.contains(.command)
            let keyFocusedEl: AXUIElement?
            if window != nil || checkHidden || (combo.modifiers == [.command] && combo.key.lowercased() == "a") {
                keyFocusedEl = AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute)
            } else {
                keyFocusedEl = nil
            }
            if window != nil || checkHidden {
                try Self.validateFocusState(app: app, window: window, preference: preference, checkHidden: checkHidden, focusedElement: keyFocusedEl)
            }
            if case .key = action, combo.modifiers == [.command], combo.key.lowercased() == "a",
               Self.selectAll(in: keyFocusedEl) {
                // Select-all inside a text input goes through accessibility, so a following accessibility insert replaces the
                // text instead of racing a keystroke that has not been handled yet.
                return done(.accessibility, note: "selected the focused field's text")
            }
            let phase: EventPoster.KeyPhase = {
                if case .keyDown = action { return .down }
                if case .keyUp = action { return .up }
                return .press
            }()
            return try await keyboard(app: app, preference: preference, window: window, start: start, aimedElement: keyFocusedEl) { poster, target in
                try poster.key(combo, target: target, phase: phase)
            }
        case .type(let text):
            let appEl = AX.app(app.pid)
            let focusedEl = AX.element(appEl, kAXFocusedUIElementAttribute)
            let focusedAttrs = focusedEl.flatMap { AX.read($0, [kAXRoleAttribute, kAXSubroleAttribute]) }
            let focusedRole = focusedAttrs.flatMap { AX.stringValue($0[0]) }
            let focusedSubrole = focusedAttrs.flatMap { AX.stringValue($0[1]) }
            if focusedEl != nil, Self.isSecure(role: focusedRole, subrole: focusedSubrole) {
                throw DesktopError.refused("will not type into a secure (password) field")
            }
            // Text goes to the focused element, also through accessibility: it must sit in the observed window.
            try Self.validateFocusState(app: app, window: window, preference: preference, checkHidden: true, focusedElement: focusedEl)
            // A tab, or a line break outside a multi-line text, is a key a person presses to move on (the next cell, the
            // next field, commit): such text is typed, never written into the field as characters.
            let navigates = text.contains("\t") || (text.contains(where: \.isNewline) && focusedRole != "AXTextArea")
            if Toolkit.of(pid: app.pid) == .appKit {
                if !navigates {
                    try live()
                    switch try Self.insert(text, into: focusedEl) {
                    case .applied: return done(.accessibility, honored: true, note: "inserted at the caret through accessibility")
                    case .mismatch(let shown):
                        // Something was written, but not the requested text: typing on top would duplicate it.
                        throw DesktopError.failed("the text field shows \"\(shown.prefix(80))\" after inserting \"\(text.prefix(80))\"")
                    case .unavailable: break
                    }
                } else if focusedRole != "AXTextArea", let body = Self.singleLineReturnBody(text) {
                    // Single-line AppKit field ending in a single Return: insert the body atomically through
                    // accessibility, flush AppKit's event boundary, then send Return so chunked keystrokes cannot
                    // trigger inline autocomplete (e.g. Safari Smart Search Field Top Hit) before commit.
                    try live()
                    switch try Self.insert(body, into: focusedEl) {
                    case .applied:
                        await endEvent(app.pid)
                        return try await keyboard(app: app, preference: preference, window: window, start: start, aimedElement: focusedEl) { poster, target in
                            try poster.key(KeyCombo(key: "return"), target: target)
                        }
                    case .mismatch(let shown):
                        // Something was written, but not the requested text: never press Return or type on top.
                        throw DesktopError.failed("the text field shows \"\(shown.prefix(80))\" after inserting \"\(body.prefix(80))\"")
                    case .unavailable: break
                    }
                }
            }
            // Narrow auto-paste: transparently use atomic `PasteLoan` paste ONLY for non-ASCII/emoji or >= 120-char
            // payloads (preserving secure-field refusal above, clipboard save/restore, and `RCU_NO_AUTO_PASTE=1`).
            if Pasteboard.shouldAutoPaste(text, navigates: navigates) {
                return try await performPaste(text, app: app, preference: preference, window: window, start: start)
            }
            // Text inputs take a burst of characters per key event; custom views (keypads, document views, games) read only
            // the first character of each event, so they get one character per event.
            let burst = focusedRole.map { ["AXTextField", "AXSearchField", "AXComboBox", "AXTextArea", "AXIncrementor"].contains($0) } ?? false
            let includeValue = focusedRole != "AXTextArea"
            // The keys go to the app's key window, which a toolkit can keep elsewhere while accessibility names this field
            // focused (Qt after one of its shortcuts took the keyboard): a field that can be read is read before and after,
            // and typing that left it as it was is reported, not trusted. Its first character goes alone and must arrive
            // before the rest is sent, so text aimed at the wrong window costs one stray key, not a line of shortcuts.
            let before = burst ? focusedEl.flatMap { Self.textReading(of: $0, includeValue: includeValue) } : nil
            let focusPoints = focusedEl.flatMap { AX.frame($0) }.map { [$0.center] } ?? []
            var outcome: ActionOutcome?
            for (index, (part, units)) in Self.typingParts(text, probing: before?.element != nil).enumerated() {
                let reading = index == 0 ? before : before?.element.flatMap { Self.textReading(of: $0, includeValue: includeValue) }
                let sent: ActionOutcome
                if index > 0, reading != nil, units > 0 {
                    // Part 0 already confirmed keyboard focus and Part 1 has exact `typedTaken` readback (and cannot retry).
                    sent = try await DeliveryHints.$effectEvidence.withValue(false) {
                        try await keyboard(app: app, preference: preference, window: window, start: start, text: true,
                                           aimedElement: focusedEl, around: focusPoints) { poster, target in
                            try poster.type(part, target: target, perEvent: burst ? 20 : 1)
                        }
                    }
                } else {
                    let early: (@Sendable () async -> Bool)?
                    if let base = reading, units > 0 {
                        early = { @Sendable in
                            await Self.typedTaken(after: base, inserted: units,
                                                  read: { base.element.flatMap { Self.textReading(of: $0, includeValue: includeValue) } },
                                                  timeoutMs: 350, pid: app.pid) == true
                        }
                    } else {
                        early = nil
                    }
                    sent = try await keyboard(app: app, preference: preference, window: window, start: start, text: true,
                                              aimedElement: focusedEl, around: focusPoints, earlyReceipt: early) { poster, target in
                        try poster.type(part, target: target, perEvent: burst ? 20 : 1)
                    }
                }
                outcome = outcome.map { o in var o = o; o.durationMs = sent.durationMs; return o } ?? sent
                guard let reading, units > 0 else { continue }
                switch await Self.typedTaken(after: reading, inserted: units, read: { reading.element.flatMap { Self.textReading(of: $0, includeValue: includeValue) } },
                                             timeoutMs: Self.typeReceiptMs, pid: app.pid) {
                case true?: outcome?.receipt = .applied
                case false?:
                    let sentSoFar = part.count < text.count && outcome?.receipt != .applied ? "only its first character was sent" : "it was sent"
                    // Only the first key alone can be sent again: once the first character showed, a repeat would retype it.
                    throw Self.unreceived("the \(focusedRole ?? "field") with keyboard focus still reads as before after typing \"\(text.prefix(60))\" "
                                          + "(\(sentSoFar)): the keys did not reach it; they may have reached another window of \(app.name)",
                                          mode: sent.mode, sawEffect: sent.receipt == .applied, oneKey: index == 0 && part.count == 1)
                case nil: break
                }
            }
            return outcome ?? done(.foreground)
        }
    }

    /// Selects an option matching `value` from an `AXPopUpButton` or non-editable `AXComboBox` (handling standard
    /// `AXMenu`→`AXMenuItem` popups, embedded `AXList`/`AXTable` rows, and Qt sibling popup `dialog` windows).
    private func choosePopupItem(_ value: String, in el: AXUIElement, app: AppRef, preference: DeliveryPreference,
                                 window: UInt32?, start: DispatchTime) async throws -> ActionOutcome {
        func done(_ mode: DeliveryMode, honored: Bool? = nil, note: String? = nil) -> ActionOutcome {
            ActionOutcome(mode: mode, honored: honored, durationMs: Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6, note: note)
        }
        try live()
        try await holdFocus(for: el, app: app, preference: preference, window: window)
        let appEl = AX.app(app.pid)
        let existingWindowIds = Set(AX.elements(appEl, kAXWindowsAttribute).compactMap { AX.windowId($0) })
        let comboFrame = AX.frame(el)
        let actions = AX.actions(el)
        var opened: Bool
        if actions.contains(kAXPressAction as String), AX.perform(el, kAXPressAction) == .success {
            opened = true
        } else if actions.contains(kAXShowMenuAction as String), AX.perform(el, kAXShowMenuAction) == .success {
            opened = true
        } else if let button = AX.elements(el, kAXChildrenAttribute).first(where: { AX.string($0, kAXRoleAttribute) == "AXButton" }),
                  AX.perform(button, kAXPressAction) == .success {
            opened = true
        } else if let f = comboFrame {
            _ = try? await pointer(.click(f.center, button: .left, count: 1, modifiers: []), app: app, preference: preference, window: window, start: start)
            opened = true
        } else {
            opened = false
        }
        guard opened else { return done(.accessibility, honored: false, note: "the pop-up did not open") }

        let want = value.lowercased().folding(options: [.diacriticInsensitive], locale: nil)
        let itemRoles: Set<String> = ["AXMenuItem", "AXStaticText", "AXRow", "AXCell"]
        func itemLabel(_ e: AXUIElement) -> String {
            (AX.string(e, kAXTitleAttribute) ?? AX.string(e, kAXValueAttribute) ?? "").trimmingCharacters(in: .whitespaces)
        }
        func collectPopupItems(from root: AXUIElement, maxDepth: Int = 5) -> [AXUIElement] {
            var out: [AXUIElement] = []
            func walk(_ node: AXUIElement, depth: Int) {
                guard depth <= maxDepth else { return }
                for child in AX.elements(node, kAXChildrenAttribute) {
                    let role = AX.string(child, kAXRoleAttribute) ?? ""
                    let kids = AX.elements(child, kAXChildrenAttribute)
                    if itemRoles.contains(role) || kids.isEmpty {
                        if !itemLabel(child).isEmpty { out.append(child) }
                    }
                    if !kids.isEmpty && depth < maxDepth {
                        walk(child, depth: depth + 1)
                    }
                }
            }
            walk(root, depth: 1)
            return out
        }
        func findPopupWindows() -> [AXUIElement] {
            AX.elements(appEl, kAXWindowsAttribute).filter { win in
                let wid = AX.windowId(win)
                if let wid, !existingWindowIds.contains(wid) { return true }
                if let wid, let mainWin = window, wid == mainWin { return false }
                guard let f = AX.frame(win), f.width > 0, f.height > 0, f.width <= 600, f.height <= 700 else { return false }
                let role = AX.string(win, kAXRoleAttribute) ?? ""
                let subrole = AX.string(win, kAXSubroleAttribute) ?? ""
                return subrole == "AXDialog" || subrole == "AXUnknown" || role == "AXPopover"
            }
        }
        func matchItem(in items: [AXUIElement]) -> AXUIElement? {
            if let exact = items.first(where: { itemLabel($0).lowercased().folding(options: [.diacriticInsensitive], locale: nil) == want }) {
                return exact
            }
            if let pref = items.first(where: { itemLabel($0).lowercased().folding(options: [.diacriticInsensitive], locale: nil).hasPrefix(want) }) {
                return pref
            }
            // A file pattern selects the most specific format item instead of an aggregate format list.
            if want.hasPrefix("*.") {
                func title(_ e: AXUIElement) -> String { itemLabel(e).lowercased() }
                return items.filter { title($0).contains(want) }.min { title($0).components(separatedBy: "*.").count < title($1).components(separatedBy: "*.").count }
            }
            return nil
        }

        var item: AXUIElement?
        var fromPopupWindow: AXUIElement?
        var openedPopupWindow = false
        var triedClickFallback = false
        for poll in 0..<20 where item == nil {
            let directItems = collectPopupItems(from: el)
            let popWins = findPopupWindows()
            if !popWins.isEmpty { openedPopupWindow = true }
            if let hit = matchItem(in: directItems) {
                item = hit
                fromPopupWindow = popWins.first
            } else {
                for popWin in popWins {
                    let winItems = collectPopupItems(from: popWin)
                    if let hit = matchItem(in: winItems) {
                        item = hit
                        fromPopupWindow = popWin
                        break
                    }
                }
            }
            if item == nil, poll == 3, !triedClickFallback, directItems.isEmpty, popWins.isEmpty, let f = comboFrame {
                triedClickFallback = true
                _ = try? await pointer(.click(f.center, button: .left, count: 1, modifiers: []), app: app, preference: preference, window: window, start: start)
            }
            if item == nil { try? await Task.sleep(nanoseconds: 25_000_000) }
            // A cancelled operation leaves the pop-up open: closing it would be another action.
            if let reason = OperationContext.current?.signal.revocationReason {
                throw DesktopError.cancelled("\(reason); the pop-up menu was left open")
            }
        }
        guard let item else {
            AX.perform(el, kAXCancelAction)
            if openedPopupWindow {
                for popWin in findPopupWindows() { AX.perform(popWin, kAXCancelAction) }
                _ = try? await keyboardBatch(app: app, preference: preference, window: window, start: start, text: false, { poster, target, _ in
                    try poster.key(KeyCombo(key: "escape"), target: target)
                })
            }
            return done(.accessibility, honored: false, note: "no item \(value) in the pop-up")
        }
        let chosen = itemLabel(item).lowercased().folding(options: [.diacriticInsensitive], locale: nil)
        let rawLabel = itemLabel(item)
        let popupWinId = fromPopupWindow.flatMap { AX.windowId($0) }
        func waitPopupClosed(id: UInt32, withinMs: Double) async -> Bool {
            let limit = DispatchTime.now().uptimeNanoseconds + UInt64(withinMs * 1_000_000)
            while DispatchTime.now().uptimeNanoseconds < limit {
                if WindowServer.windowExists(id: id) == false { return true }
                let cur = (AX.string(el, kAXValueAttribute) ?? AX.string(el, kAXTitleAttribute) ?? "").lowercased().folding(options: [.diacriticInsensitive], locale: nil)
                if cur.hasPrefix(want) || cur == chosen { return true }
                await Self.waitForTreePopulation(pid: app.pid, withinMs: 15)
            }
            return WindowServer.windowExists(id: id) == false
        }
        var clickedItem = false
        let liveItemFrame: ScreenRect? = {
            guard let f = AX.frame(item), !f.isEmpty else { return nil }
            if let popWin = fromPopupWindow, let popFrame = AX.frame(popWin), !popFrame.isEmpty {
                return popFrame.contains(f.center) ? f : nil
            }
            return f
        }()
        if fromPopupWindow != nil, let popId = popupWinId {
            // Qt/custom sibling popup dialogs: prefer exact Vision OCR row hit or live in-bounds frame before AXPress,
            // because AXPress on Qt AXStaticText often succeeds without closing the popup or shifts selection.
            if let f = liveItemFrame {
                _ = try? await pointer(.click(f.center, button: .left, count: 1, modifiers: []), app: app, preference: preference, window: popId, start: start)
                clickedItem = true
            } else if let ocrPt = await locatePopupItem(windowId: popId, text: rawLabel.isEmpty ? value : rawLabel) {
                _ = try? await pointer(.click(ocrPt, button: .left, count: 1, modifiers: []), app: app, preference: preference, window: popId, start: start)
                clickedItem = true
            }
        }
        if !clickedItem {
            if AX.perform(item, kAXPressAction) != .success {
                if AX.isSettable(item, kAXSelectedAttribute) {
                    AX.set(item, kAXSelectedAttribute, kCFBooleanTrue)
                } else if let f = liveItemFrame ?? AX.frame(item), !f.isEmpty {
                    _ = try? await pointer(.click(f.center, button: .left, count: 1, modifiers: []), app: app, preference: preference, window: popupWinId ?? window, start: start)
                    clickedItem = true
                }
            } else if let popId = popupWinId {
                let closed = await waitPopupClosed(id: popId, withinMs: 80)
                if !closed, let pt = await locatePopupItem(windowId: popId, text: rawLabel.isEmpty ? value : rawLabel) ?? liveItemFrame?.center {
                    _ = try? await pointer(.click(pt, button: .left, count: 1, modifiers: []), app: app, preference: preference, window: popId, start: start)
                    clickedItem = true
                }
            }
        }
        // Final fallback when a sibling popup dialog is still open and neither live item frames nor Vision OCR matched:
        // estimate the item's row center inside the inset popup dialog frame using visible sibling order.
        if !clickedItem, let popWin = fromPopupWindow, let popFrame = AX.frame(popWin), !popFrame.isEmpty {
            let stillOpen: Bool
            if let popId = popupWinId {
                stillOpen = !(await waitPopupClosed(id: popId, withinMs: 50))
            } else {
                stillOpen = false
            }
            if stillOpen {
                let allSiblings = collectPopupItems(from: el)
                let visibleSiblings = allSiblings.filter { AX.frame($0).map { !$0.isEmpty } ?? true }
                let siblings = visibleSiblings.contains(where: { itemLabel($0).lowercased().folding(options: [.diacriticInsensitive], locale: nil) == chosen }) ? visibleSiblings : allSiblings
                if !siblings.isEmpty, let idx = siblings.firstIndex(where: { itemLabel($0).lowercased().folding(options: [.diacriticInsensitive], locale: nil) == chosen }) {
                    let insetY = min(6.0, popFrame.height * 0.06)
                    let usableH = max(1.0, popFrame.height - 2.0 * insetY)
                    let rowY = popFrame.minY + insetY + usableH * (Double(idx) + 0.5) / Double(siblings.count)
                    _ = try? await pointer(.click(ScreenPoint(x: popFrame.center.x, y: rowY), button: .left, count: 1, modifiers: []),
                                           app: app, preference: preference, window: popupWinId ?? window, start: start)
                }
            }
        }
        // The pop-up shows the item once the app handled the press (Qt updates it a little later).
        var folded = ""
        let readbackDeadline = DispatchTime.now().uptimeNanoseconds + 600_000_000
        while true {
            folded = (AX.string(el, kAXValueAttribute) ?? AX.string(el, kAXTitleAttribute) ?? "").lowercased().folding(options: [.diacriticInsensitive], locale: nil)
            if folded.hasPrefix(want) || folded == chosen { break }
            if DispatchTime.now().uptimeNanoseconds >= readbackDeadline { break }
            await Self.waitForTreePopulation(pid: app.pid, withinMs: 30)
        }
        return done(.accessibility, honored: folded.hasPrefix(want) || want.hasPrefix("*.") && folded == chosen)
    }

    /// Atomic clipboard-preserving paste shared by `.paste` and narrow `.type` auto-paste.
    private func performPaste(_ text: String, app: AppRef, preference: DeliveryPreference, window: UInt32?,
                              start: DispatchTime) async throws -> ActionOutcome {
        try live()
        let pid = app.pid
        let saved = Pasteboard.save()
        let loan = PasteLoan<Pasteboard.Loan>(lend: { try Pasteboard.lend($0, over: saved) }, settle: { Pasteboard.settle($0) },
                                              mark: { Self.pasteFocus(pid: pid) })
        let outcome: ActionOutcome
        do {
            outcome = try await keyboardBatch(app: app, preference: preference, window: window, start: start, text: true,
                                              Self.pasteBatch(text, loan: loan))
        } catch {
            loan.settle()
            throw error
        }
        // The app reads the pasteboard when it handles the key: the earlier content goes back only after that.
        var taken = false
        if let mark = loan.mark {
            if mark.before != nil {
                taken = await Self.pasteTaken(after: mark.before, inserted: text.utf16.count, read: { Self.pasteFocus(pid: pid) },
                                              timeoutMs: Self.pasteReceiptCeilingMs, pid: pid)
            } else {
                // Nothing readable has the keyboard (a table cell, a canvas): the app's own reaction to the key is
                // the sign that it read the pasteboard, which it does before it changes anything.
                taken = await Self.pasteReaction(pid: pid, sawEffect: outcome.receipt == .applied)
            }
        }
        loan.settle()
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        if taken { return ActionOutcome(mode: outcome.mode, durationMs: ms, note: outcome.note, receipt: .applied) }
        // Text that read the same all along shows the paste did not land there: no success is claimed for it.
        if loan.mark?.before != nil {
            throw Self.unreceived("the paste key was sent, but the text with keyboard focus in \(app.name) still read as before "
                                  + "\(Self.pasteReceiptCeilingMs / 1000) s later (the keys may have reached another window); "
                                  + "the earlier clipboard content was put back",
                                  mode: outcome.mode, sawEffect: outcome.receipt == .applied, oneKey: true)
        }
        let unseen = "the paste key was sent, but \(app.name)'s focused text showed no sign of it yet; "
            + "the earlier clipboard content was put back"
        return ActionOutcome(mode: outcome.mode, durationMs: ms, note: [outcome.note, unseen].compactMap { $0 }.joined(separator: "; "),
                             receipt: .uncertain)
    }

    /// What writes into an element read and change through accessibility; replaced in tests.
    struct ElementAccess: Sendable {
        var isSecure: @Sendable (AXUIElement) -> Bool = { MacDesktop.isSecureField($0) }
        var role: @Sendable (AXUIElement) -> String? = { AX.string($0, kAXRoleAttribute) }
        var isSettable: @Sendable (AXUIElement, String) -> Bool = { AX.isSettable($0, $1) }
        var string: @Sendable (AXUIElement, String) -> String? = { AX.string($0, $1) }
        var selection: @Sendable (AXUIElement) -> NSRange? = { MacDesktop.selectedRange($0) }
        var set: @Sendable (AXUIElement, String, CFTypeRef) -> AXError = { AX.set($0, $1, $2) }
    }

    /// Refuses when `el`, the element a write would reach, is a secure (password) field.
    static func refuseSecure(_ el: AXUIElement, _ what: String, access: ElementAccess = ElementAccess()) throws {
        if access.isSecure(el) { throw DesktopError.refused("will not \(what) a secure (password) field") }
    }

    /// Writes `value` as the element's value; `prepare` runs right before the write. Nil when the value cannot be set,
    /// else whether it reads back as written. For numeric `AXIncrementor` / `AXSlider` controls, retries with a
    /// `CFNumber` when the initial `CFString` write fails or is coerced.
    static func writeValue(_ value: String, into el: AXUIElement, access: ElementAccess = ElementAccess(),
                           prepare: () async throws -> Void) async throws -> Bool? {
        try refuseSecure(el, "write into", access: access)
        guard access.isSettable(el, kAXValueAttribute) else { return nil }
        try await prepare()
        _ = access.set(el, kAXValueAttribute, value as CFString)
        let readBack = access.string(el, kAXValueAttribute) ?? ""
        if readBack == value { return true }
        if let role = access.role(el), ["AXIncrementor", "AXSlider"].contains(role),
           let parsed = Self.parseNumericValue(value) {
            if access.set(el, kAXValueAttribute, NSNumber(value: parsed)) == .success {
                let after = access.string(el, kAXValueAttribute) ?? ""
                if after == value || Self.numericMatches(after, expected: parsed) {
                    return true
                }
            }
        }
        return false
    }

    /// Parses a plain decimal number (`-12`, `3.5`, `3,5`) while rejecting versions/IPs/paths (`1.2.3`).
    static func parseNumericValue(_ raw: String) -> Double? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.range(of: #"^[-+]?\d+([.,]\d+)?$"#, options: .regularExpression) != nil else { return nil }
        return Double(s.replacingOccurrences(of: ",", with: "."))
    }

    /// Whether a formatted numeric UI string (e.g. `"3,50 px"`, `"3.5"`, `"12,5%"`) matches `expected`.
    static func numericMatches(_ raw: String, expected: Double) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let r = s.range(of: #"^[-+]?\d+([.,]\d+)?"#, options: .regularExpression),
              let actual = Double(s[r].replacingOccurrences(of: ",", with: ".")) else { return false }
        return abs(actual - expected) < 1e-4
    }

    /// Selects all text of a text field or area through accessibility. A secure field is left to the key.
    static func selectAll(in el: AXUIElement?, access: ElementAccess = ElementAccess()) -> Bool {
        guard let el, !access.isSecure(el),
              let role = access.role(el), ["AXTextField", "AXSearchField", "AXComboBox", "AXTextArea"].contains(role),
              access.isSettable(el, kAXSelectedTextRangeAttribute) else { return false }
        let length = (access.string(el, kAXValueAttribute) ?? "").utf16.count
        var range = CFRange(location: 0, length: length)
        guard let value = AXValueCreate(.cfRange, &range) else { return false }
        _ = access.set(el, kAXSelectedTextRangeAttribute, value)
        // Some fields accept the write and ignore it: only a read-back of the whole range counts.
        guard let back = access.selection(el) else { return false }
        return back.location == 0 && back.length == length
    }

    private func makeDragFeedback(pid: pid_t, windowId: CGWindowID?, background: Bool) async -> EventPoster.DragFeedback {
        let pulse = windowId != nil ? await WindowStreamPool.shared.existingPulse(windowId: windowId!) : nil
        let initialDrag = EventPoster.DragFeedback.dragPasteboardCount()
        return EventPoster.DragFeedback(
            isBackground: background,
            initialDragChangeCount: initialDrag,
            uiEventCount: { AXEventCenter.shared.eventCount(pid: pid) },
            frameSequence: { pulse?.frameSequence ?? 0 }
        )
    }

    private func makeDrawFeedback(strokes: [Stroke], pacing: Int?, pid: pid_t, windowId: CGWindowID,
                                  knownBounds: CGRect?) async -> EventPoster.DrawFeedback? {
        let nonEmpty = strokes.filter { !$0.points.isEmpty }
        guard let firstPts = nonEmpty.first?.points, !firstPts.isEmpty else { return nil }
        let totalPoints = nonEmpty.reduce(0) { $0 + $1.points.count }
        let stepUs = max(EventPoster.strokePacingMicros, pacing ?? 0)
        let estimatedMs = Double(totalPoints * stepUs) / 1000.0
        guard nonEmpty.count > 1 || estimatedMs > 600 else { return nil }
        guard let pulse = await WindowStreamPool.shared.pulse(pid: pid, window: windowId, knownBounds: knownBounds) else { return nil }
        let p0 = firstPts[0]
        let tailPts = firstPts.filter { hypot($0.x - p0.x, $0.y - p0.y) >= 24.0 }
        let startOrFullRect: ScreenRect
        let tailSampler: (@Sendable () -> [Float]?)?
        if !tailPts.isEmpty {
            // Separate start-dot box around `p0` from dragged tail (`>= 24 pt` from `p0`, padded `8 pt` so `p0` stays outside)
            // so canvases that stamp on `leftMouseDown` and drop `leftMouseDragged` are caught reliably.
            startOrFullRect = ScreenRect(x: p0.x - 14.0, y: p0.y - 14.0, width: 28.0, height: 28.0)
            let txs = tailPts.map(\.x), tys = tailPts.map(\.y)
            let tailPad = 8.0
            let tailRect = ScreenRect(
                x: txs.min()! - tailPad,
                y: tys.min()! - tailPad,
                width: max(16.0, (txs.max()! - txs.min()!) + tailPad * 2),
                height: max(16.0, (tys.max()! - tys.min()!) + tailPad * 2)
            )
            tailSampler = { pulse.fineTileMeans(in: tailRect) }
        } else {
            let xs = firstPts.map(\.x), ys = firstPts.map(\.y)
            let pad = 16.0
            startOrFullRect = ScreenRect(
                x: xs.min()! - pad,
                y: ys.min()! - pad,
                width: max(32.0, (xs.max()! - xs.min()!) + pad * 2),
                height: max(32.0, (ys.max()! - ys.min()!) + pad * 2)
            )
            tailSampler = nil
        }
        return EventPoster.DrawFeedback(
            samplePixels: { pulse.fineTileMeans(in: startOrFullRect) },
            sampleDragTailPixels: tailSampler,
            uiEventCount: { AXEventCenter.shared.eventCount(pid: pid) },
            windowTitle: { WindowServer.windowTitle(id: windowId) }
        )
    }

    private func pointer(_ action: PrimitiveAction, app: AppRef, preference: DeliveryPreference, window: UInt32?,
                         start: DispatchTime) async throws -> ActionOutcome {
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 }
        let points = Self.points(of: action)
        let kind = Self.pointerKind(action)
        let frontmost = Apps.isFrontmost(app.pid)
        let observed = preference == .backgroundFirst && kind != "hover" ? (window ?? Background.focusedWindowId(pid: app.pid)) : nil
        let observedRec = observed.flatMap { Background.window($0) }
        let shown = observedRec?.onScreen == true
        if Self.pointerRoute(preference: preference, canAddressWindows: Background.canAddressWindows, hover: kind == "hover", windowShown: shown) == .background,
           let observed {
            let sheet = self.sheet(of: observed, pid: app.pid)
            let target = sheet.flatMap { s in s.frame.map { f in !points.isEmpty && points.allSatisfy(f.contains) } == true ? s.id : nil } ?? observed
            let targetBounds = target == observed ? observedRec?.bounds : nil
            // A click acts on the key window of an active app (a first click on an inactive window is often only taken as
            // activation), so the app takes the window for key. A stroke goes to the window as it is: a canvas that
            // gains focus by the stroke's own press would take that press for the focus alone.
            let makeKey = !frontmost && kind != "draw"
            let dragFeedback = kind == "drag" ? await makeDragFeedback(pid: app.pid, windowId: target, background: true) : nil
            let drawFeedback: EventPoster.DrawFeedback?
            if case .draw(let strokes, let pacing, _) = action {
                drawFeedback = await makeDrawFeedback(strokes: strokes, pacing: pacing, pid: app.pid, windowId: target, knownBounds: targetBounds)
            } else {
                drawFeedback = nil
            }
            let unaddressedBefore = Background.unaddressedPosts
            let seen = try await inBackground(app, window: target, around: Self.sample(points), activate: makeKey, knownBounds: targetBounds) { poster, _ in
                try Self.deliver(action, poster: poster, target: .process(app.pid), windowId: target, dragFeedback: dragFeedback, drawFeedback: drawFeedback)
            }
            let unaddressed = Self.unaddressedNote(Background.unaddressedPosts - unaddressedBefore)
            if let unaddressed { Diagnostics.write("rcu: \(unaddressed) (\(app.name))\n") }
            guard let seen else { return ActionOutcome(mode: .background, durationMs: elapsed(), note: unaddressed) }
            let note = [seen ? nil : "no effect of the background pointer input seen yet", unaddressed].compactMap { $0 }.joined(separator: "; ")
            return ActionOutcome(mode: .background, durationMs: elapsed(), note: note.isEmpty ? nil : note, receipt: seen ? .applied : .uncertain)
        }
        try await yieldToUser()
        try live()
        let wasInFront = Apps.isFrontmost(app.pid)
        let shownWindow = window ?? Background.focusedWindowId(pid: app.pid)
        try await Apps.activate(app.pid)
        try await Spaces.follow(pid: app.pid, window: shownWindow, name: app.name)
        await Self.waitOnScreen(shownWindow)
        if !wasInFront { await Self.awaitInFront(pid: app.pid, window: shownWindow, at: Array(points.prefix(1))) }
        let dragFeedback = kind == "drag" ? await makeDragFeedback(pid: app.pid, windowId: shownWindow, background: false) : nil
        try await EventPoster.shared.run(validate: { try Self.validatePointer(points, app: app, window: window) }) { poster in
            try Self.deliver(action, poster: poster, target: .hid, windowId: nil, dragFeedback: dragFeedback)
        }
        return ActionOutcome(mode: .foreground, durationMs: elapsed())
    }

    /// The most the windows of an app brought to the front are waited for.
    static let inFrontCeilingMs = 1500

    /// Waits (bounded) until an app brought to the front has taken it in: the window server names it front at once, but
    /// the app orders its windows forward only once it has handled the activation, and a press that comes first lands on
    /// the window that was there (or is taken as the click that activates the app). So the app must report itself active
    /// and own the top window at every point, and the window's repaint in its active look must have gone quiet.
    static func awaitInFront(pid: pid_t, window: CGWindowID?, at points: [ScreenPoint]) async {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(inFrontCeilingMs) * 1_000_000
        // Judged as the last check before delivery judges it: the window at the point is the app's (or none is there).
        func ready() -> Bool {
            guard AX.boolValue(AX.attribute(AX.app(pid), kAXFrontmostAttribute)) == true else { return false }
            return points.allSatisfy { p in Background.topWindow(at: CGPoint(x: p.x, y: p.y)).map { $0.pid == pid } ?? true }
        }
        var waited = false
        while !ready(), DispatchTime.now().uptimeNanoseconds < deadline, (try? OperationContext.checkLive()) != nil {
            // An app slow to take the activation in (one the system let idle in the background) gets its window brought
            // forward by the window server, as a click on it would.
            if !waited, let window { Background.setFrontProcess(pid, window: window) }
            waited = true
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        guard waited, let window else { return }
        let quietEnd = DispatchTime.now().uptimeNanoseconds + UInt64(BackgroundFocus.repaintCeilingMs) * 1_000_000
        while DispatchTime.now().uptimeNanoseconds < quietEnd, (try? OperationContext.checkLive()) != nil {
            let probe = await EffectProbe.start(pid: pid, window: window, around: points)
            let changed = await probe.observed(withinMs: BackgroundFocus.repaintQuietMs)
            probe.cancel()
            if !changed { break }
        }
    }

    enum Route: Equatable { case background, frontmostHID, activate }

    /// How pointer input goes, from what is possible alone; nothing an earlier delivery showed or missed changes it.
    /// Addressed to the observed window, pointer input needs neither the cursor nor the front: the window may be covered,
    /// the person keeps their pointer, and a frontmost app is not interrupted either. A hover is the exception: what it
    /// reveals follows the real cursor. A window on another Space (or minimized) takes no such input: the app is brought
    /// forward, as a person would switch to it, and gets real input once the window shows.
    static func pointerRoute(preference: DeliveryPreference, canAddressWindows: Bool, hover: Bool, windowShown: Bool) -> Route {
        preference == .backgroundFirst && canAddressWindows && !hover && windowShown ? .background : .activate
    }

    /// How keys go: through the HID tap to an app that is already frontmost, else to its shown window in the background,
    /// else by bringing the app forward. Nothing an earlier delivery showed or missed changes it.
    static func keyRoute(preference: DeliveryPreference, available: Bool, frontmost: Bool, windowShown: Bool) -> Route {
        if frontmost { return .frontmostHID }
        return preference == .backgroundFirst && available && windowShown ? .background : .activate
    }

    /// Text sent in the background whose readable field still reads as before, while at most one key went out and
    /// nothing else showed, may never have arrived: the engine may send it once more as real input. Anything else
    /// (more keys went out, an effect showed, real input) is a plain failure, since a repeat could type it twice.
    static func unreceived(_ message: String, mode: DeliveryMode, sawEffect: Bool, oneKey: Bool) -> DesktopError {
        mode == .background && !sawEffect && oneKey ? .notDelivered(message) : .failed(message)
    }

    /// Pointer events that went to the process alone because their window could not be addressed, said in words.
    static func unaddressedNote(_ n: Int) -> String? {
        n > 0 ? "\(n) pointer event(s) could not be addressed to the window and went to the process alone, where apps drop button presses" : nil
    }

    static func pointerKind(_ action: PrimitiveAction) -> String {
        switch action {
        case .draw: return "draw"
        case .drag: return "drag"
        case .hover: return "hover"
        case .scroll: return "scroll"
        default: return "click"
        }
    }

    /// The points that say where an effect must show: all of a click, a spread of a long stroke.
    static func sample(_ points: [ScreenPoint]) -> [ScreenPoint] {
        guard points.count > 64 else { return points }
        let xs = points.map(\.x), ys = points.map(\.y)
        return [ScreenPoint(x: xs.min()!, y: ys.min()!), ScreenPoint(x: xs.max()!, y: ys.max()!)]
    }

    /// The longest a paste keeps the text on the pasteboard while it waits for the app to show it handled the key. The
    /// wait also ends when the operation loses its permission (its deadline). Without a sign by then the key was still
    /// sent: the outcome is uncertain, never an error.
    static let pasteReceiptCeilingMs = 3_000
    /// How long a paste into something without readable text waits for the app to report anything.
    static let pasteReactionMs = 600

    /// Whether the app reacted to the paste key: the effect its delivery already saw, or a report from the app within
    /// `pasteReactionMs`. A short margin follows either, for an app that reports before it has finished reading.
    static func pasteReaction(pid: pid_t, sawEffect: Bool) async -> Bool {
        var reacted = sawEffect
        if !reacted {
            let stream = AXEventCenter.shared.stream(pid: pid)
            reacted = await withTaskGroup(of: Bool.self) { group in
                group.addTask { for await _ in stream { return true }; return false }
                group.addTask { try? await Task.sleep(nanoseconds: UInt64(pasteReactionMs) * 1_000_000); return false }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
        }
        let marginNs: UInt64 = sawEffect ? 20_000_000 : 80_000_000
        try? await Task.sleep(nanoseconds: marginNs)
        return reacted
    }

    /// A batch that is handed the destination check, to run it again right before its key.
    typealias CheckedBatch = @Sendable (EventPoster, EventPoster.Target, _ recheck: @Sendable () throws -> Void) throws -> Void

    /// The paste key batch: the pasteboard is lent only here, after the destination checks that run right before it,
    /// so it holds the text neither while the engine waits for the person to pause nor when the checks refuse. Reading
    /// the focused text and lending take time, so the destination is checked again after them, right before the key.
    static func pasteBatch<L>(_ text: String, loan: PasteLoan<L>) -> CheckedBatch {
        { poster, target, recheck in
            try loan.lend(text)
            try recheck()
            try poster.key(KeyCombo(key: "v", modifiers: [.command]), target: target)
        }
    }

    /// The app's focused element with the caret, selection and length of its text, or nil when it shows none of them.
    static func pasteFocus(pid: pid_t) -> PasteFocus? {
        guard let el = AX.element(AX.app(pid), kAXFocusedUIElementAttribute) else { return nil }
        return textReading(of: el)
    }

    /// The caret, selection, length, and bounded value (<= 512 chars) of one element's text (batched in 1 IPC),
    /// or nil when it shows none (or is gone). Including `kAXValueAttribute` allows spinboxes, custom Qt fields,
    /// and Swing (`jvm`) editors that expose `AXValue` without `AXNumberOfCharacters` to read back cleanly even
    /// when buffer contents exceed 256 characters.
    static func textReading(of el: AXUIElement, includeValue: Bool = true) -> PasteFocus? {
        let attrs = includeValue
            ? [kAXSelectedTextRangeAttribute, kAXNumberOfCharactersAttribute, kAXValueAttribute]
            : [kAXSelectedTextRangeAttribute, kAXNumberOfCharactersAttribute]
        guard let v = AX.read(el, attrs) else { return nil }
        return textReading(from: v, includeValue: includeValue, element: el)
    }

    static func textReading(from values: [CFTypeRef?], includeValue: Bool = true, element: AXUIElement? = nil) -> PasteFocus? {
        guard values.count >= 2 else { return nil }
        var range: NSRange?
        if let raw = values[0], CFGetTypeID(raw) == AXValueGetTypeID() {
            var r = CFRange()
            if AXValueGetValue(raw as! AXValue, .cfRange, &r) { range = NSRange(location: r.location, length: r.length) }
        }
        let rawVal = (includeValue && values.count > 2) ? AX.stringValue(values[2]) : nil
        let count = AX.number(values[1]).map { Int($0) } ?? rawVal?.utf16.count
        let value = rawVal.map { String($0.prefix(512)) }
        guard range != nil || count != nil || value != nil else { return nil }
        return PasteFocus(location: range?.location, length: range?.length, characters: count, value: value, element: element)
    }

    /// How typing is sent: the first character alone when the field can be read back (`probing`), then the rest; each
    /// part with the UTF-16 units it inserts (tabs and line breaks are keys that insert nothing countable).
    static func typingParts(_ text: String, probing: Bool) -> [(String, Int)] {
        func units(_ s: Substring) -> Int { s.filter { $0 != "\t" && !$0.isNewline }.utf16.count }
        guard probing, let first = text.first, first != "\t", !first.isNewline, text.count > 1 else { return [(text, units(text[...]))] }
        let rest = text.dropFirst()
        return [(String(first), units(text.prefix(1))), (String(rest), units(rest))]
    }

    /// How long typed text may take to show in the field it was typed into before the typing counts as not delivered.
    static let typeReceiptMs = 1_500

    private static func waitForTextNotification(pid: pid_t, maxNs: UInt64) async {
        let stream = AXEventCenter.shared.stream(pid: pid)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await e in stream where e.kind == .valueChanged || e.kind == .selectionChanged {
                    return
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: maxNs)
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    /// Whether the field read as `before` shows the typed text: true once it does, false when it still reads as before at
    /// `timeoutMs`, nil when it can no longer be read (it closed with its dialog, or another element replaced it).
    static func typedTaken(after before: PasteFocus, inserted: Int, read: @Sendable () -> PasteFocus?, timeoutMs: Int,
                           revoked: @Sendable () -> Bool = { OperationContext.current?.signal.isRevoked == true },
                           pid: pid_t? = nil) async -> Bool? {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeoutMs)) * 1_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline, !revoked(), !Task.isCancelled {
            guard let now = read() else { return nil }
            if now.showsPaste(after: before, inserted: inserted) { return true }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let sliceNs = min(UInt64(15_000_000), deadline > nowNs ? deadline - nowNs : 0)
            guard sliceNs > 0 else { break }
            if let pid {
                await waitForTextNotification(pid: pid, maxNs: sliceNs)
            } else {
                try? await Task.sleep(nanoseconds: sliceNs)
            }
        }
        guard let now = read() else { return nil }
        return now.showsPaste(after: before, inserted: inserted) ? true : (revoked() || Task.isCancelled ? nil : false)
    }

    /// Waits for evidence that the app handled the paste key, and so has read the pasteboard: its focused text reads as
    /// the text pasted into what was read just before the key (see `PasteFocus.showsPaste`; each read is answered by the
    /// app's main thread). App-wide notifications are no evidence: they come from any element, also from earlier input.
    /// False once `timeoutMs` passes or `revoked` holds first; with nothing readable before the key that is the answer.
    static func pasteTaken(after before: PasteFocus?, inserted: Int, read: @Sendable () -> PasteFocus?, timeoutMs: Int,
                           revoked: @Sendable () -> Bool = { OperationContext.current?.signal.isRevoked == true },
                           pid: pid_t? = nil) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeoutMs)) * 1_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline, !revoked(), !Task.isCancelled {
            if let before, let now = read(), now.showsPaste(after: before, inserted: inserted) { return true }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let sliceNs = min(UInt64(15_000_000), deadline > nowNs ? deadline - nowNs : 0)
            guard sliceNs > 0 else { break }
            if let pid {
                await waitForTextNotification(pid: pid, maxNs: sliceNs)
            } else {
                try? await Task.sleep(nanoseconds: sliceNs)
            }
        }
        return false
    }

    /// Sends one batch to a background app's window, which the app takes for key from here until the run settles (see
    /// `BackgroundFocus`); the person's own app is not touched. `text` marks a batch that carries text (typing, a paste).
    /// Returns whether an effect showed within the probe interval. That is a report: nothing in the desktop routes
    /// later input on it.
    private func inBackground(_ app: AppRef, window target: CGWindowID, around points: [ScreenPoint] = [], activate: Bool = true,
                              text: Bool = false, knownBounds: CGRect? = nil,
                              earlyReceipt: (@Sendable () async -> Bool)? = nil,
                              _ body: @escaping @Sendable (EventPoster, _ recheck: @escaping @Sendable () throws -> Void) throws -> Void) async throws -> Bool? {
        let bounds: CGRect
        if let knownBounds {
            bounds = knownBounds
        } else {
            guard let rec = Background.window(target), rec.onScreen else {
                throw DesktopError.destinationChanged("the observed window of \(app.name) is no longer on screen")
            }
            bounds = rec.bounds
        }
        let front = activate ? FrontApp.pid() : nil
        let check: @Sendable () throws -> Void = {
            try Self.validateBackground(app: app, window: target, front: front, activated: activate, text: text)
        }
        let knownUnlisted = freshUnlisted(pid: app.pid)
        // The caller judges the effect itself: the input goes out without a probe, queued behind the records that make
        // the window key. Modifier restatement is coalesced into the same `EventPoster.run` batch ahead of validation so
        // Command from `makeKey` is always cleared even if `check()` refuses the batch.
        guard DeliveryHints.effectEvidence else {
            let engaged = activate ? await BackgroundFocus.shared.engage(pid: app.pid, window: target, wait: false,
                                                                         knownUnlisted: knownUnlisted, restateNow: false) : false
            try await EventPoster.shared.run { poster in
                if engaged { try poster.idle(target: .process(app.pid)) }
                try check()
                try body(poster, check)
            }
            return nil
        }
        let probe = activate ? await Self.keyedProbe(pid: app.pid, window: target, around: points,
                                                     knownBounds: bounds, knownUnlisted: knownUnlisted)
            : await EffectProbe.start(pid: app.pid, window: target, around: points, knownBounds: bounds)
        defer { probe.cancel() }
        try await EventPoster.shared.run(validate: check) { try body($0, check) }
        let probeTimeout = probe.noEffectTimeoutMs
        if let earlyReceipt {
            return await withTaskGroup(of: Bool?.self) { group in
                group.addTask { await probe.observed(withinMs: probeTimeout) }
                group.addTask { await earlyReceipt() ? true : nil }
                var observed: Bool?
                for await result in group {
                    if result == true {
                        group.cancelAll()
                        return true
                    }
                    if let result { observed = result }
                }
                return observed ?? false
            }
        }
        return await probe.observed(withinMs: probeTimeout)
    }

    /// The probe that judges input to a background window the app is to take for key, started once the window shows
    /// its key look (see `BackgroundFocus.engage(pid:window:baseline:quiet:)`).
    private static func keyedProbe(pid: pid_t, window: CGWindowID, around points: [ScreenPoint] = [],
                                   knownBounds: CGRect? = nil, knownUnlisted: Set<CGWindowID>? = nil) async -> EffectProbe {
        // Fast path: when this process already holds background focus on `window`, skip redundant `isAnimating` and
        // `BackgroundFocus.engage` IPCs and start the probe directly against the already-key window.
        if BackgroundFocus.shared.isHolding(pid: pid, window: window), !Apps.isFrontmost(pid) {
            return await EffectProbe.start(pid: pid, window: window, around: points, knownBounds: knownBounds)
        }
        let region: ScreenRect? = points.isEmpty ? nil : {
            let xs = points.map(\.x), ys = points.map(\.y)
            return ScreenRect(x: xs.min()! - 80, y: ys.min()! - 80, width: xs.max()! - xs.min()! + 160, height: ys.max()! - ys.min()! + 160)
        }()
        let animating = await WindowStreamPool.shared.isAnimating(windowId: window, in: region)
        final class ReusableProbe: @unchecked Sendable {
            var probe: EffectProbe?
        }
        let holder = ReusableProbe()
        return await BackgroundFocus.shared.engage(
            pid: pid,
            window: window,
            baseline: {
                if let existing = holder.probe {
                    existing.resetBaseline()
                    return existing
                }
                return await EffectProbe.start(pid: pid, window: window, around: points, knownBounds: knownBounds)
            },
            quiet: { ms in
                if let existing = holder.probe {
                    existing.resetBaseline()
                    return !(await existing.observed(withinMs: ms, keepAlive: true))
                }
                let p = await EffectProbe.start(pid: pid, window: window, around: points, knownBounds: knownBounds)
                if p.hasPulse {
                    holder.probe = p
                    return !(await p.observed(withinMs: ms, keepAlive: true))
                }
                defer { p.cancel() }
                return !(await p.observed(withinMs: ms))
            },
            knownUnlisted: knownUnlisted,
            alreadyAnimating: animating
        )
    }

    /// Background input goes to the app's process, which hands it to its key window. That window must still be on
    /// screen; when the app was made to take it for key, the person must not have switched apps since (what was
    /// arranged would no longer describe the screen, and the input would reach whatever window is key now). Text never
    /// goes to a secure field.
    static func validateBackground(app: AppRef, window: CGWindowID, front: pid_t?, activated: Bool, text: Bool,
                                   facts: WindowFacts = WindowFacts()) throws {
        guard facts.onScreen(window) else {
            throw DesktopError.destinationChanged("the observed window of \(app.name) closed before the input was sent")
        }
        if activated, facts.frontmostPid() != front {
            throw DesktopError.destinationChanged("another app came to the front before the input was sent")
        }
        if text, let now = facts.focusedElement(app.pid), facts.isSecure(now) {
            throw DesktopError.refused("will not send text to a secure (password) field")
        }
    }

    /// The window-server facts destination checks read; replaced in tests.
    struct WindowFacts: Sendable {
        var frontmostPid: @Sendable () -> pid_t? = { FrontApp.pid() }
        var focusedWindow: @Sendable (pid_t) -> CGWindowID? = { Background.focusedWindowId(pid: $0) }
        var owner: @Sendable (CGWindowID) -> pid_t? = { Background.window($0)?.pid }
        var topWindow: @Sendable (CGPoint) -> (id: CGWindowID, pid: pid_t)? = { p in Background.topWindow(at: p).map { ($0.id, $0.pid) } }
        var onScreen: @Sendable (CGWindowID) -> Bool = { Background.window($0)?.onScreen == true }
        var focusedElement: @Sendable (pid_t) -> AXUIElement? = { AX.element(AX.app($0), kAXFocusedUIElementAttribute) }
        var isSecure: @Sendable (AXUIElement) -> Bool = { MacDesktop.isSecureField($0) }
    }

    /// The window under the first point must belong to the app (or to the process that owns its windows): a click must
    /// not land in another app that moved in front. The observed window must be on screen: activation does not show a
    /// minimized window or one on another Space of the app, and the input would reach the app's other windows.
    static func validatePointer(_ points: [ScreenPoint], app: AppRef, window: CGWindowID?, facts: WindowFacts = WindowFacts()) throws {
        if let window, !facts.onScreen(window) {
            throw DesktopError.destinationChanged("the observed window of \(app.name) is not on screen")
        }
        guard let first = points.first, let top = facts.topWindow(CGPoint(x: first.x, y: first.y)) else { return }
        var owners: Set<pid_t> = [app.pid]
        for w in [window, facts.focusedWindow(app.pid)].compactMap({ $0 }) {
            if let pid = facts.owner(w) { owners.insert(pid) }
        }
        guard owners.contains(top.pid) else {
            let name = NSRunningApplication(processIdentifier: top.pid)?.localizedName ?? "pid \(top.pid)"
            throw DesktopError.destinationChanged("a window of \(name) is in front of \(app.name) at the target point")
        }
    }

    /// Accessibility errors that mean the action never ran (the element is gone or cannot do it). Others, such as
    /// "cannot complete" when the app answers late, leave it open whether the action happened.
    static func surelyNotPerformed(_ e: AXError) -> Bool {
        [.invalidUIElement, .actionUnsupported, .illegalArgument, .attributeUnsupported, .noValue].contains(e)
    }

    /// Coalesced focus validation: checks both `requireFocus` (when `window != nil`) and `refuseHiddenFocus` (when
    /// `checkHidden == true`) in a single batched app-header IPC instead of fetching `kAXWindowsAttribute` twice.
    static func validateFocusState(app: AppRef, window: CGWindowID?, preference: DeliveryPreference,
                                   checkHidden: Bool, focusedElement: AXUIElement? = nil) throws {
        let needHidden = checkHidden && preference == .backgroundFirst && Background.isAvailable && !Apps.isFrontmost(app.pid)
        guard window != nil || needHidden else { return }
        let appEl = AX.app(app.pid)
        let attrs = focusedElement == nil
            ? [kAXWindowsAttribute, kAXFocusedWindowAttribute, kAXFocusedUIElementAttribute]
            : [kAXWindowsAttribute, kAXFocusedWindowAttribute]
        let head = AX.read(appEl, attrs)
        let windows = (head?[0] as? [AXUIElement]) ?? []
        let focusedWin = head?[1].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        let el = focusedElement ?? (head != nil && head!.count > 2
            ? head![2].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
            : nil)

        if let window, let el {
            if let modal = Background.modalWindow(windows), let id = AX.windowId(modal), id != window,
               Background.sheet(of: window, pid: app.pid)?.id != id {
                throw DesktopError.destinationChanged("\(AX.string(modal, kAXTitleAttribute).map { "the window \"\($0)\"" } ?? "a modal window") of \(app.name) takes the keys")
            }
            let holding = Background.windowsHolding(el, among: windows)
            if holding.isEmpty {
                let focusWindow = focusedWin.flatMap { AX.windowId($0) } ?? Background.focusedWindowId(pid: app.pid)
                if let focusWindow, focusWindow != window {
                    throw DesktopError.destinationChanged("keyboard focus is in another window of \(app.name)")
                }
            } else if !holding.contains(window) {
                throw DesktopError.destinationChanged("keyboard focus is in another window of \(app.name)")
            }
        }

        if needHidden {
            let kbWindow = Background.keyboardWindow(among: windows, focusedElement: el, focusedWindow: focusedWin)
            if let kbWindow, let id = AX.windowId(kbWindow) {
                let shown = Background.window(id)?.onScreen ?? (WindowServer.orderedIn(id) == false ? false : nil)
                if shown == false {
                    let title = AX.string(kbWindow, kAXTitleAttribute)
                    throw DesktopError.destinationChanged(hiddenFocusReason(app: app.name, window: title))
                }
            }
        }
    }

    /// The app's keyboard focus must be inside `window` (a focused element in another document would receive the input).
    /// Keys sent to an app in the background reach the window it takes for key. When the window that holds keyboard
    /// focus is not shown (a tool panel hidden while its app is inactive, a window on another Space), that is another
    /// window, where letters and plain keys can be commands: text and plain keys are refused then, and nothing is sent.
    /// Shortcuts (with Command) are the app's commands wherever focus is and are not checked here.
    static func refuseHiddenFocus(app: AppRef, preference: DeliveryPreference, focusedElement: AXUIElement? = nil) throws {
        let appEl = AX.app(app.pid)
        var hiddenWindow: AXUIElement?
        guard refusesKeys(preference: preference, background: Background.isAvailable && !Apps.isFrontmost(app.pid), focusWindowShown: {
            let w: AXUIElement?
            if let focusedElement {
                let head = AX.read(appEl, [kAXWindowsAttribute, kAXFocusedWindowAttribute])
                let windows = (head?[0] as? [AXUIElement]) ?? []
                let focusedWin = head?[1].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
                w = Background.keyboardWindow(among: windows, focusedElement: focusedElement, focusedWindow: focusedWin)
            } else {
                w = Background.keyboardWindow(appEl, among: AX.elements(appEl, kAXWindowsAttribute))
            }
            hiddenWindow = w
            guard let w, let id = AX.windowId(w) else { return nil }
            // A window ordered out (a panel hidden with its inactive app) is not in the window server's list at all.
            return Background.window(id)?.onScreen ?? (WindowServer.orderedIn(id) == false ? false : nil)
        }) else { return }
        let title = hiddenWindow.flatMap { AX.string($0, kAXTitleAttribute) }
        throw DesktopError.destinationChanged(hiddenFocusReason(app: app.name, window: title))
    }

    /// Whether keys for an app delivered in the background would miss the window with keyboard focus: it is known and not
    /// shown. Foreground delivery shows it first.
    static func refusesKeys(preference: DeliveryPreference, background: Bool, focusWindowShown: () -> Bool?) -> Bool {
        preference == .backgroundFirst && background && focusWindowShown() == false
    }

    static func hiddenFocusReason(app: String, window title: String?) -> String {
        let window = title.flatMap { $0.isEmpty ? nil : "\"\($0)\"" } ?? "a window"
        return "keyboard focus is in \(window), which is not shown while \(app) is in the background (a panel that hides while "
            + "its app is inactive, or a window on another Space); the keys would reach another window, so nothing was sent. "
            + "Bring \(app) to the front (activate), click the field, then type"
    }

    /// The keyboard must be in `window`: the window the focused element sits in, found as a snapshot places it (Qt names
    /// its main window as focused while a control of a dialog has the keyboard). An app-modal window elsewhere takes the
    /// keys whatever has focus.
    static func requireFocus(in window: CGWindowID, app: AppRef, focusedElement: AXUIElement? = nil) throws {
        let appEl = AX.app(app.pid)
        guard let el = focusedElement ?? AX.element(appEl, kAXFocusedUIElementAttribute) else { return }
        let windows = AX.elements(appEl, kAXWindowsAttribute)
        if let modal = Background.modalWindow(windows), let id = AX.windowId(modal), id != window, Background.sheet(of: window, pid: app.pid)?.id != id {
            throw DesktopError.destinationChanged("\(AX.string(modal, kAXTitleAttribute).map { "the window \"\($0)\"" } ?? "a modal window") of \(app.name) takes the keys")
        }
        let holding = Background.windowsHolding(el, among: windows)
        if holding.isEmpty, let focusWindow = Background.focusedWindowId(pid: app.pid), focusWindow != window {
            throw DesktopError.destinationChanged("keyboard focus is in another window of \(app.name)")
        }
        if !holding.isEmpty, !holding.contains(window) {
            throw DesktopError.destinationChanged("keyboard focus is in another window of \(app.name)")
        }
    }

    /// What keys were aimed at when their action began.
    struct KeyAim: @unchecked Sendable {
        /// The app's focused element then.
        var element: AXUIElement?
        /// Whether the batch carries text (typing, a paste), which never goes to a secure field.
        var text: Bool
        /// Whether the focus must still be on `element`. Activating an app may move it legitimately.
        var sameElement: Bool
    }

    /// The focus must stay on the element read when the action began only across a wait for the person: their input may
    /// have moved it. Without that wait a change comes from rcu's own earlier input still being handled (a Tab, the click
    /// that focuses a field), and after activating the app the focus may move legitimately.
    static func keyAim(element: AXUIElement?, text: Bool, waited: Bool, activated: Bool) -> KeyAim {
        KeyAim(element: element, text: text, sameElement: waited && !activated)
    }

    /// Keystrokes reach the frontmost app's key window: both must still be the observed ones. After a wait for the person
    /// to pause, the focused element must also still be the one aimed at, and text never goes to a secure field.
    static func validateKeys(app: AppRef, window: CGWindowID?, aim: KeyAim? = nil, facts: WindowFacts = WindowFacts()) throws {
        guard facts.frontmostPid() == app.pid else {
            throw DesktopError.destinationChanged("\(app.name) is no longer the frontmost app")
        }
        if let window, let focused = facts.focusedWindow(app.pid), focused != window {
            throw DesktopError.destinationChanged("keyboard focus moved to another window of \(app.name)")
        }
        guard let aim else { return }
        let now = facts.focusedElement(app.pid)
        if aim.sameElement, let was = aim.element, let now, !CFEqual(was, now) {
            throw DesktopError.destinationChanged("keyboard focus moved to another element of \(app.name) before the keys were sent")
        }
        if aim.text, let now, facts.isSecure(now) {
            throw DesktopError.refused("will not send text to a secure (password) field")
        }
    }

    static func isSecureField(_ el: AXUIElement) -> Bool {
        guard let v = AX.read(el, [kAXRoleAttribute, kAXSubroleAttribute]) else { return false }
        return isSecure(role: AX.stringValue(v[0]), subrole: AX.stringValue(v[1]))
    }

    /// AppKit's secure field is a text field by role and tells itself apart by its subrole; other toolkits use the role.
    static func isSecure(role: String?, subrole: String?) -> Bool {
        subrole == "AXSecureTextField" || role == "AXSecureTextField"
    }

    static func points(of action: PrimitiveAction) -> [ScreenPoint] {
        switch action {
        case .click(let p, _, _, _), .hover(let p, _), .scroll(let p, _, _, _): return [p]
        case .drag(let pts, _, _, _): return pts
        case .draw(let strokes, _, _): return strokes.flatMap(\.points)
        default: return []
        }
    }

    private static func deliver(_ action: PrimitiveAction, poster: EventPoster, target: EventPoster.Target, windowId: CGWindowID?,
                                dragFeedback: EventPoster.DragFeedback? = nil,
                                drawFeedback: EventPoster.DrawFeedback? = nil) throws {
        switch action {
        case .click(let p, let button, let count, let mods):
            try poster.click(p, button: button, count: count, modifiers: Set(mods), target: target, windowId: windowId)
        case .drag(let points, let pacing, let button, let mods):
            try poster.drag(points, pacingMicros: pacing, button: button, modifiers: Set(mods), target: target, windowId: windowId, feedback: dragFeedback)
        case .draw(let strokes, let pacing, let mods):
            try poster.draw(strokes, pacingMicros: pacing, modifiers: Set(mods), target: target, windowId: windowId, feedback: drawFeedback)
        case .hover(let p, let dwell):
            try poster.move(p, target: target)
            if dwell > 0 { usleep(UInt32(dwell) * 1000) }
        case .scroll(let p, let dx, let dy, let mods):
            try poster.scroll(p, dx: dx, dy: dy, modifiers: Set(mods), target: target, windowId: windowId)
        default:
            break
        }
    }

    /// `text` marks a batch that carries text (typing, a paste).
    private func keyboard(app: AppRef, preference: DeliveryPreference, window: UInt32?, start: DispatchTime, text: Bool = false,
                          aimedElement: AXUIElement? = nil, around: [ScreenPoint] = [],
                          earlyReceipt: (@Sendable () async -> Bool)? = nil,
                          _ body: @escaping @Sendable (EventPoster, EventPoster.Target) throws -> Void) async throws -> ActionOutcome {
        try await keyboardBatch(app: app, preference: preference, window: window, start: start, text: text,
                                aimedElement: aimedElement, around: around, earlyReceipt: earlyReceipt) { poster, target, _ in
            try body(poster, target)
        }
    }

    private func keyboardBatch(app: AppRef, preference: DeliveryPreference, window: UInt32?, start: DispatchTime, text: Bool,
                               aimedElement: AXUIElement? = nil, around: [ScreenPoint] = [],
                               earlyReceipt: (@Sendable () async -> Bool)? = nil,
                               _ body: @escaping CheckedBatch) async throws -> ActionOutcome {
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 }
        let aimed = aimedElement ?? AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute)
        let frontmost = Apps.isFrontmost(app.pid)
        let observed = !frontmost && preference == .backgroundFirst ? (window ?? Background.focusedWindowId(pid: app.pid)) : nil
        let observedRec = observed.flatMap { Background.window($0) }
        let shown = observedRec?.onScreen == true
        let route = Self.keyRoute(preference: preference, available: Background.isAvailable, frontmost: frontmost, windowShown: shown)
        if route == .frontmostHID {
            let waited = try await yieldToUser()
            await ensureKeyWindow(app.pid)
            let aim = Self.keyAim(element: aimed, text: text, waited: waited, activated: false)
            let check: @Sendable () throws -> Void = { try Self.validateKeys(app: app, window: window, aim: aim) }
            try await EventPoster.shared.run(validate: check) { try body($0, .hid, check) }
            return ActionOutcome(mode: .foreground, durationMs: elapsed())
        }
        if route == .background, let observed {
            // Made key in the background, the window itself would take the keys its sheet is meant to get.
            let sheet = self.sheet(of: observed, pid: app.pid)
            let target = sheet?.id ?? observed
            let targetBounds = target == observed ? observedRec?.bounds : nil
            let seen = try await inBackground(app, window: target, around: around, text: text,
                                              knownBounds: targetBounds, earlyReceipt: earlyReceipt) { try body($0, .process(app.pid), $1) }
            guard let seen else { return ActionOutcome(mode: .background, durationMs: elapsed()) }
            return ActionOutcome(mode: .background, durationMs: elapsed(), note: seen ? nil : "no effect of the background keystrokes seen yet",
                                 receipt: seen ? .applied : .uncertain)
        }
        let waited = try await yieldToUser()
        try live()
        try await activateKeepingWindow(app.pid)
        await Self.waitOnScreen(window ?? Background.focusedWindowId(pid: app.pid))
        await ensureKeyWindow(app.pid)
        let aim = Self.keyAim(element: aimed, text: text, waited: waited, activated: true)
        let check: @Sendable () throws -> Void = { try Self.validateKeys(app: app, window: window, aim: aim) }
        try await EventPoster.shared.run(validate: check) { try body($0, .hid, check) }
        return ActionOutcome(mode: .foreground, durationMs: elapsed())
    }

    /// Activating an app whose window is on another Space switches to that Space with an animation; input waits (bounded)
    /// until the window is on screen.
    static func waitOnScreen(_ window: CGWindowID?, timeoutMs: Int = 1500) async {
        guard let window else { return }
        for _ in 0..<(timeoutMs / 10) {
            if Background.window(window)?.onScreen == true { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: Helpers

    func element(_ h: ElementHandle) throws -> AXUIElement {
        guard let el = lock.withLock({ registries[h.snapshotId]?[h.ref] }) else {
            throw DesktopError.elementGone("\(h.ref) from snapshot \(h.snapshotId)")
        }
        return el
    }

    enum Insertion: Equatable {
        case applied
        /// The value changed, but not into the requested result.
        case mismatch(String)
        /// Accessibility insertion is not possible here (no settable text element, or the write changed nothing).
        case unavailable
    }

    /// Returns the non-empty body when `text` ends with a single Return (`\n`, `\r`, or `\r\n`) and the body contains
    /// no tab or newline, allowing single-line AppKit fields to insert atomically via accessibility before pressing Return.
    static func singleLineReturnBody(_ text: String) -> String? {
        guard let tail = text.last, tail == "\n" || tail == "\r" || tail == "\r\n" else { return nil }
        let body = String(text.dropLast())
        guard !body.isEmpty, !body.contains("\t"), !body.contains(where: \.isNewline) else { return nil }
        return body
    }

    /// Inserts text at the caret of an AppKit text element, the app's focused one (exact: no autocorrect, works in the
    /// background).
    static func insert(_ text: String, into el: AXUIElement?, access: ElementAccess = ElementAccess()) throws -> Insertion {
        guard let el else { return .unavailable }
        try refuseSecure(el, "insert text into", access: access)
        guard let role = access.role(el), ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role),
              access.isSettable(el, kAXSelectedTextAttribute) else { return .unavailable }
        let before = access.string(el, kAXValueAttribute) ?? ""
        let selection = access.selection(el)
        guard access.set(el, kAXSelectedTextAttribute, text as CFString) == .success else { return .unavailable }
        let after = access.string(el, kAXValueAttribute) ?? ""
        return insertionResult(before: before, selection: selection, inserted: text, after: after)
    }

    static func selectedRange(_ el: AXUIElement) -> NSRange? {
        var r = CFRange()
        guard let raw = AX.attribute(el, kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID(),
              AXValueGetValue(raw as! AXValue, .cfRange, &r) else { return nil }
        return NSRange(location: r.location, length: r.length)
    }

    /// Compares the value after an insertion with the exact expected result: the selection (or caret) replaced by the
    /// text. Replacing a selection with identical text leaves the value unchanged and is still applied.
    static func insertionResult(before: String, selection: NSRange?, inserted: String, after: String) -> Insertion {
        let ns = before as NSString
        if let sel = selection, sel.location != NSNotFound, sel.location + sel.length <= ns.length {
            let expected = ns.replacingCharacters(in: sel, with: inserted)
            if after == expected { return .applied }
            return after == before ? .unavailable : .mismatch(after)
        }
        // Without a readable selection only an exact growth by the text counts.
        if after.count == before.count + inserted.count, after.contains(inserted) { return .applied }
        return after == before ? .unavailable : .mismatch(after)
    }

    /// Waits until the app reports `window` (or any window) as its focused window, i.e. its key-window change was processed.
    /// Activation makes Qt (and some other toolkits) re-key their main window; the window that was focused before (for
    /// example a dialog just raised for typing) is focused again so keystrokes reach it.
    func activateKeepingWindow(_ pid: pid_t) async throws {
        let appEl = AX.app(pid)
        let intended = AX.element(appEl, kAXFocusedWindowAttribute)
        try await Apps.activate(pid)
        try await Spaces.follow(pid: pid, window: intended.flatMap { AX.windowId($0) }, name: NSRunningApplication(processIdentifier: pid)?.localizedName ?? "the app")
        guard let intended, let id = AX.windowId(intended) else { return }
        if let now = AX.element(appEl, kAXFocusedWindowAttribute), AX.windowId(now) == id { return }
        AX.perform(intended, kAXRaiseAction)
        AX.set(intended, kAXMainAttribute, kCFBooleanTrue)
        AX.set(appEl, kAXFocusedWindowAttribute, intended)
        _ = await Self.waitFocusedWindow(pid: pid, window: id, timeoutMs: 300)
    }

    /// Keystrokes go to the key window. A dialog that a toolkit re-shows while its app is already active can be on top
    /// and focused for accessibility yet not key (Qt), so keys reach the main window instead. Re-activating the app
    /// makes the focused window key; it is done once each time the focused window changes to a non-main window.
    func ensureKeyWindow(_ pid: pid_t) async {
        let needsWatch = lock.withLock { focusWatch[pid] == nil }
        if needsWatch {
            let stream = AXEventCenter.shared.stream(pid: pid)
            let task = Task { [weak self] in
                for await e in stream where e.kind == .focusedWindowChanged || e.kind == .windowCreated {
                    self?.lock.withLock { self?.focusWatch[pid]?.changed = true }
                }
            }
            lock.withLock { focusWatch[pid] = (task, true) }
        }
        guard lock.withLock({ focusWatch[pid]?.changed ?? true }) else { return }
        let appEl = AX.app(pid)
        guard let focused = AX.element(appEl, kAXFocusedWindowAttribute), let fid = AX.windowId(focused) else { return }
        let main = AX.element(appEl, kAXMainWindowAttribute)
        lock.withLock { focusWatch[pid]?.changed = false }
        if let main, CFEqual(main, focused) { return }
        if Self.isPanel(subrole: AX.string(focused, kAXSubroleAttribute), level: Background.window(fid)?.layer) { return }
        // Only when the element that should receive the keys lives in that other window: re-activating the app while
        // an in-place editor in the main window has focus would close the editor and send the keys to the document.
        if let element = AX.element(appEl, kAXFocusedUIElementAttribute), let window = AX.element(element, kAXWindowAttribute),
           let main, CFEqual(window, main) { return }
        if let element = AX.element(appEl, kAXFocusedUIElementAttribute), AX.element(element, kAXWindowAttribute) == nil { return }
        guard let other = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else { return }
        other.activate()
        for _ in 0..<40 where Apps.isFrontmost(pid) { try? await Task.sleep(nanoseconds: 10_000_000) }
        try? await Apps.activate(pid)
        _ = await Self.waitFocusedWindow(pid: pid, window: fid, timeoutMs: 400)
        try? await Task.sleep(nanoseconds: 60_000_000)
        lock.withLock { focusWatch[pid]?.changed = false }
    }

    /// A floating panel (an inspector, the Colors or Fonts panel) takes keys without being the main window, and it hides
    /// while its app is inactive: the re-activation detour would hide it and send the keys elsewhere. Qt names its tool
    /// panels AXUnknown, so the window server's level (above the normal 0) tells them apart too.
    static func isPanel(subrole: String?, level: Int?) -> Bool {
        subrole == "AXFloatingWindow" || subrole == "AXSystemFloatingWindow" || (level ?? 0) != 0
    }

    /// Holds foreground input back until the person at the Mac has paused using the mouse and keyboard. Returns whether
    /// that took any waiting (they were using it when the input was due).
    @discardableResult
    func yieldToUser() async throws -> Bool {
        let (idle, waited) = await UserPresence.idleWait()
        guard idle else {
            throw DesktopError.userBusy("the mouse or keyboard stayed in use for \(Int(UserPresence.maxWait)) s, so no foreground input was sent")
        }
        return waited
    }

    static func waitFocusedWindow(pid: pid_t, window: CGWindowID?, timeoutMs: Double) async -> Bool {
        @Sendable func ready() -> Bool {
            let app = AX.app(pid)
            if let w = AX.element(app, kAXFocusedWindowAttribute), window == nil || AX.windowId(w) == window,
               AX.boolValue(AX.attribute(w, kAXMainAttribute)) ?? true {
                return true
            }
            return false
        }
        if ready() { return true }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeoutMs)) * 1_000_000
        let stream = AXEventCenter.shared.stream(pid: pid)
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await e in stream where e.kind == .focusedWindowChanged || e.kind == .appActivated || e.kind == .windowCreated {
                    if ready() { return true }
                }
                return false
            }
            group.addTask {
                while DispatchTime.now().uptimeNanoseconds < deadline, !Task.isCancelled {
                    if ready() { return true }
                    let now = DispatchTime.now().uptimeNanoseconds
                    let slice = min(UInt64(10_000_000), deadline > now ? deadline - now : 0)
                    guard slice > 0 else { break }
                    try? await Task.sleep(nanoseconds: slice)
                }
                return ready()
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// Presses a menu command by opening its menus through accessibility, which makes AppKit revalidate the items'
    /// enabled states (they are otherwise only refreshed on menu tracking or key equivalents). Returns false, with the
    /// menus closed again, when the command is still disabled.
    static func pressThroughOpenMenu(_ path: [String], pid: pid_t) async throws -> Bool {
        try await pressThroughOpenMenu(path, driver: AXMenuDriver(pid: pid))
    }

    /// Opens the menus of `path` one by one and presses its last item if it is enabled. On failure the opened menus are
    /// closed again (an open menu would turn the next Return into a menu choice), except after cancellation: then no
    /// item is pressed and no menu closed (that would be new input), and the error reports the menus left open.
    static func pressThroughOpenMenu<D: MenuDriver>(_ path: [String], driver: D) async throws -> Bool {
        guard var container = driver.menuBar() else { throw DesktopError.failed("the app has no menu bar") }
        var openedMenus: [D.Item] = []
        func closeMenus() async {
            if OperationContext.current?.signal.isRevoked == true { return }
            await Self.close(openedMenus, driver: driver)
        }
        func live() throws {
            if let reason = OperationContext.current?.signal.revocationReason {
                throw DesktopError.cancelled(openedMenus.isEmpty ? reason : "\(reason); \(openedMenus.count) open menu(s) were left open")
            }
        }
        for (i, title) in path.enumerated() {
            try live()
            let wanted = MenuIndexer.normalize(title)
            guard let item = driver.children(container).first(where: { MenuIndexer.normalize(driver.title($0) ?? "") == wanted }) else {
                await closeMenus()
                throw DesktopError.failed("menu item not found: \(title)")
            }
            if i == path.count - 1 {
                guard driver.isEnabled(item) else {
                    await closeMenus()
                    return false
                }
                try live()
                driver.press(item)
                return true
            }
            try live()
            driver.press(item)
            var menu: D.Item?
            for _ in 0..<40 {
                menu = driver.openedMenu(of: item)
                if menu != nil { break }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            guard let menu else {
                await closeMenus()
                throw DesktopError.failed("menu \(title) did not open")
            }
            openedMenus.append(menu)
            container = menu
        }
        return false
    }

    /// The text element (nil handle = focused element) and the UTF-16 range of the first occurrence of `text` in it.
    private func textRange(_ h: ElementHandle?, app: AppRef, text: String) throws -> (AXUIElement, NSString, NSRange) {
        guard let el = try h.map(element) ?? AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute) else {
            throw DesktopError.failed("no text element")
        }
        guard let value = AX.string(el, kAXValueAttribute) else { throw DesktopError.unsupported("the element has no text value") }
        let ns = value as NSString
        var range = ns.range(of: text)
        if range.location == NSNotFound { range = ns.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) }
        guard range.location != NSNotFound else { throw DesktopError.failed("\"\(text)\" is not in the element's text") }
        return (el, ns, range)
    }

    public func textStyle(_ app: AppRef, element h: ElementHandle?, text: String) async throws -> TextStyle {
        try ensureAccessibility()
        let (el, ns, range) = try textRange(h, app: app, text: text)
        var cf = CFRange(location: range.location, length: range.length)
        guard let axRange = AXValueCreate(.cfRange, &cf) else { throw DesktopError.failed("could not build the range") }
        guard let attributed = AX.parameterized(el, "AXAttributedStringForRange", axRange) as? NSAttributedString,
              attributed.length > 0 else {
            throw DesktopError.unsupported("the app does not expose text attributes through accessibility")
        }
        var style = TextStyle(bold: true, italic: true, underline: true, strikethrough: true)
        var runs = 0
        var alignmentRuns = 0
        let string = attributed.string as NSString
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attrs, r, _ in
            if string.substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
            let font = attrs[NSAttributedString.Key("AXFont")] as? [String: Any]
            let name = font?["AXFontName"] as? String
            let size = (font?["AXFontSize"] as? NSNumber)?.doubleValue
            let traits = name.flatMap { NSFont(name: $0, size: CGFloat(size ?? 12)) }?.fontDescriptor.symbolicTraits ?? []
            let lower = name?.lowercased() ?? ""
            let flag = { (key: String) in ((attrs[NSAttributedString.Key(key)] as? NSNumber)?.intValue ?? 0) != 0 }
            style.bold = style.bold && (traits.contains(.bold) || ["bold", "black", "heavy", "semibold", "demibold"].contains { lower.contains($0) })
            style.italic = style.italic && (traits.contains(.italic) || lower.contains("italic") || lower.contains("oblique"))
            style.underline = style.underline && flag("AXUnderline")
            style.strikethrough = style.strikethrough && flag("AXStrikethrough")
            // AppKit reports the paragraph alignment with the classic constants, whatever the processor.
            let reported = (attrs[NSAttributedString.Key("AXATextAlignmentValue")] ?? attrs[NSAttributedString.Key("AXTextAlignment")]) as? NSNumber
            if reported != nil { alignmentRuns += 1 }
            let alignment = reported.flatMap { [0: TextStyle.Alignment.left, 1: .right, 2: .center, 3: .justified][$0.intValue] }
            if runs == 0 {
                style.fontName = name
                style.size = size
                style.alignment = alignment
            } else {
                // What differs between runs is no property of the whole text.
                if style.fontName != name { style.fontName = nil }
                if style.size != size { style.size = nil }
                if style.alignment != alignment { style.alignment = nil }
            }
            runs += 1
        }
        guard runs > 0 else { return TextStyle() }
        // An app that reports no alignment (Pages) still tells where it draws each line.
        if alignmentRuns == 0 {
            switch Self.layoutAlignment(el, text: ns, range: range) {
            case .aligned(let a): style.alignment = a
            case .mixed: style.alignment = nil
            case .unknown: style.alignmentUnreported = true
            }
        }
        return style
    }

    enum LayoutReading { case aligned(TextStyle.Alignment), mixed, unknown }

    /// The alignment the paragraphs holding `range` show by where their lines are drawn in the element's frame, each
    /// paragraph read on its own (see `TextLayout`): `mixed` when they show different ones.
    /// Samples up to 4 representative lines per paragraph (first, up to 2 interior lines, last) with bounded AX timeouts.
    static func layoutAlignment(_ el: AXUIElement, text: NSString, range: NSRange) -> LayoutReading {
        guard let column = AX.frame(el), text.length > 0, NSMaxRange(range) <= text.length else { return .unknown }
        func parameter(_ name: String, _ value: CFTypeRef) -> CFTypeRef? {
            AX.parameterized(el, name, value)
        }
        func bounds(_ r: NSRange) -> ScreenRect? {
            var cf = CFRange(location: r.location, length: r.length)
            guard let v = AXValueCreate(.cfRange, &cf), let out = parameter("AXBoundsForRange", v) else { return nil }
            var rect = CGRect.zero
            guard CFGetTypeID(out) == AXValueGetTypeID(), AXValueGetValue(out as! AXValue, .cgRect, &rect) else { return nil }
            return ScreenRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
        }
        func line(of index: Int) -> Int? { (parameter("AXLineForIndex", NSNumber(value: index)) as? NSNumber)?.intValue }
        func lineRange(_ n: Int) -> NSRange? {
            guard let out = parameter("AXRangeForLine", NSNumber(value: n)), CFGetTypeID(out) == AXValueGetTypeID() else { return nil }
            var cf = CFRange()
            guard AXValueGetValue(out as! AXValue, .cfRange, &cf) else { return nil }
            return NSRange(location: cf.location, length: cf.length)
        }
        var found: TextStyle.Alignment?
        var paragraph = text.paragraphRange(for: NSRange(location: range.location, length: 0))
        for _ in 0..<16 {
            guard let first = line(of: paragraph.location), let last = line(of: max(paragraph.location, NSMaxRange(paragraph) - 1)),
                  last >= first, last - first < 64 else { return .unknown }
            let sampleLines: [Int]
            if last - first + 1 <= 4 {
                sampleLines = Array(first...last)
            } else {
                let mid1 = first + (last - first) / 3
                let mid2 = first + (2 * (last - first)) / 3
                var picks = [first]
                if mid1 > first && mid1 < last { picks.append(mid1) }
                if mid2 > mid1 && mid2 < last { picks.append(mid2) }
                picks.append(last)
                sampleLines = picks
            }
            var rects: [ScreenRect] = []
            for n in sampleLines {
                guard let r = lineRange(n) else { return .unknown }
                let part = NSIntersectionRange(r, paragraph)
                // Trailing spaces and the line break take no visible room; leading ones are part of where the text sits.
                var length = part.length
                while length > 0, let c = Unicode.Scalar(text.character(at: part.location + length - 1)), CharacterSet.whitespacesAndNewlines.contains(c) { length -= 1 }
                guard length > 0 else { continue }
                guard let b = bounds(NSRange(location: part.location, length: length)) else { return .unknown }
                rects.append(b)
            }
            guard let a = TextLayout.alignment(lines: rects, column: column) else { return .unknown }
            if let found, found != a { return .mixed }
            found = found ?? a
            let next = NSMaxRange(paragraph)
            guard next < NSMaxRange(range) else { break }
            paragraph = text.paragraphRange(for: NSRange(location: next, length: 0))
        }
        return found.map { .aligned($0) } ?? .unknown
    }

    private func focusedSecureField(_ app: AppRef) -> Bool? {
        AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute).map(Self.isSecureField)
    }

    private func ensureAccessibility() throws {
        guard AXIsProcessTrusted() else { throw DesktopError.permissionMissing("Accessibility for \(Permissions.responsibleHost())") }
    }

    private func ensureScreenRecording() throws {
        guard CGPreflightScreenCaptureAccess() else { throw DesktopError.permissionMissing("Screen Recording for \(Permissions.responsibleHost())") }
    }
}

/// The accessibility operations of opening a menu path, so the policy above can be checked without a real app.
protocol MenuDriver {
    associatedtype Item
    func menuBar() -> Item?
    func children(_ container: Item) -> [Item]
    func title(_ item: Item) -> String?
    func isEnabled(_ item: Item) -> Bool
    func press(_ item: Item)
    /// The item's submenu once it is open and laid out.
    func openedMenu(of item: Item) -> Item?
    /// Asks an open menu to close (the accessibility cancel).
    func cancel(_ menu: Item)
    /// Whether a menu that was opened is still open and laid out.
    func isOpen(_ menu: Item) -> Bool
    /// Presses Escape once for the app; false when the key cannot reach it (it is not frontmost).
    func escape() -> Bool
}

extension MacDesktop {
    /// Closes opened menus, innermost last in `menus`: the accessibility cancel first, then, once the menus had a moment
    /// (bounded) to close, Escape while some stay open. One Escape may end the whole menu tracking session, so each press
    /// is followed by the same bounded look at what is still open: an Escape after the menus closed would reach the key
    /// window instead and dismiss a sheet or discard an edit there.
    static func close<D: MenuDriver>(_ menus: [D.Item], driver: D) async {
        guard !menus.isEmpty else { return }
        for m in menus.reversed() { driver.cancel(m) }
        var open = await stillOpen(menus, driver: driver)
        while !open.isEmpty {
            if OperationContext.current?.signal.isRevoked == true { return }
            guard driver.escape() else { return }
            let left = await stillOpen(open, driver: driver)
            // An Escape that closed nothing gives no reason to expect the next one to.
            guard left.count < open.count else { return }
            open = left
        }
    }

    /// The menus that still report open after a bounded wait for them to close.
    private static func stillOpen<D: MenuDriver>(_ menus: [D.Item], driver: D) async -> [D.Item] {
        var open = menus.filter(driver.isOpen)
        for _ in 0..<40 where !open.isEmpty {
            try? await Task.sleep(nanoseconds: 5_000_000)
            open = open.filter(driver.isOpen)
        }
        return open
    }
}

struct AXMenuDriver: MenuDriver {
    let pid: pid_t
    func menuBar() -> AXUIElement? { AX.element(AX.app(pid, timeout: 1.0), kAXMenuBarAttribute) }
    func children(_ container: AXUIElement) -> [AXUIElement] { AX.elements(container, kAXChildrenAttribute) }
    func title(_ item: AXUIElement) -> String? { AX.string(item, kAXTitleAttribute) }
    func isEnabled(_ item: AXUIElement) -> Bool { AX.boolValue(AX.attribute(item, kAXEnabledAttribute)) ?? false }
    func press(_ item: AXUIElement) { AX.perform(item, kAXPressAction) }
    func openedMenu(of item: AXUIElement) -> AXUIElement? {
        guard let m = AX.elements(item, kAXChildrenAttribute).first(where: { AX.string($0, kAXRoleAttribute) == "AXMenu" }),
              !AX.elements(m, kAXChildrenAttribute).isEmpty, AX.frame(m).map({ $0.width > 0 }) ?? false else { return nil }
        return m
    }
    func cancel(_ menu: AXUIElement) { AX.perform(menu, kAXCancelAction) }
    func isOpen(_ menu: AXUIElement) -> Bool {
        !AX.elements(menu, kAXChildrenAttribute).isEmpty && (AX.frame(menu).map { $0.width > 0 } ?? false)
    }
    func escape() -> Bool {
        guard Apps.isFrontmost(pid) else { return false }
        let src = CGEventSource(stateID: .privateState)
        UserPresence.noteOwnInput()
        UserPresence.noteOwnKeyDown()
        for down in [true, false] { CGEvent(keyboardEventSource: src, virtualKey: KeyMap.named["escape"]!, keyDown: down)?.post(tap: .cghidEventTap) }
        usleep(20_000)
        return true
    }
}

/// Tracks per-PID assistive accessibility attributes (`AXManualAccessibility` / `AXEnhancedUserInterface`)
/// enabled by RCU vs. already enabled externally (e.g. VoiceOver or another assistive tool).
/// On Chromium/Electron, enables ONLY `AXManualAccessibility = true` initially and escalates to
/// `AXEnhancedUserInterface = true` only when `hollowContent` persists after 500 ms.
/// VoiceOver-safe cleanup unsets ONLY RCU-owned attributes and never touches anything while VoiceOver is active.
final class AssistiveClientTracker: @unchecked Sendable {
    enum Attribute: String, Hashable, Sendable {
        case manualAccessibility = "AXManualAccessibility"
        case enhancedUserInterface = "AXEnhancedUserInterface"
    }

    struct Record: Equatable, Sendable {
        var externallyOwned: Set<Attribute> = []
        var rcuOwned: Set<Attribute> = []
        var lastActiveNs: UInt64 = 0
    }

    struct Wiring: Sendable {
        var readBool: @Sendable (pid_t, String) -> Bool? = { pid, attr in
            AX.boolValue(AX.attribute(AX.app(pid), attr))
        }
        var writeBool: @Sendable (pid_t, String, Bool) -> Void = { pid, attr, value in
            AX.set(AX.app(pid), attr, value ? kCFBooleanTrue : kCFBooleanFalse)
        }
        var isVoiceOverEnabled: @Sendable () -> Bool = {
            NSWorkspace.shared.isVoiceOverEnabled
        }
        var nowNs: @Sendable () -> UInt64 = {
            DispatchTime.now().uptimeNanoseconds
        }
        var isProcessAlive: @Sendable (pid_t) -> Bool = { pid in
            pid > 0 && kill(pid, 0) == 0
        }
    }

    private let wiring: Wiring
    private let lock = NSLock()
    private var records: [pid_t: Record] = [:]

    init(wiring: Wiring = Wiring()) {
        self.wiring = wiring
    }

    var hasRCUOwned: Bool {
        lock.withLock { records.values.contains { !$0.rcuOwned.isEmpty } }
    }

    func record(for pid: pid_t) -> Record? {
        lock.withLock { records[pid] }
    }

    func touch(pid: pid_t) {
        let now = wiring.nowNs()
        lock.withLock {
            if records[pid] != nil {
                records[pid]?.lastActiveNs = now
            }
        }
    }

    func evict(pid: pid_t) {
        _ = lock.withLock { records.removeValue(forKey: pid) }
    }

    /// Announces assistive access once per PID. Returns true iff RCU newly set at least one attribute.
    /// On Chromium/Electron, checks existing attributes first (recording externally owned ones so RCU never unsets
    /// them) and sets ONLY `AXManualAccessibility = true` first.
    @discardableResult
    func announce(pid: pid_t, toolkit: String) -> Bool {
        let now = wiring.nowNs()
        let alreadyTracked = lock.withLock { () -> Bool in
            if records[pid] != nil {
                records[pid]?.lastActiveNs = now
                return true
            }
            return false
        }
        if alreadyTracked { return false }

        var rec = Record(lastActiveNs: now)
        let isChromiumFamily = (toolkit == "chromium" || toolkit == "electron")

        if wiring.readBool(pid, Attribute.manualAccessibility.rawValue) == true {
            rec.externallyOwned.insert(.manualAccessibility)
        } else {
            wiring.writeBool(pid, Attribute.manualAccessibility.rawValue, true)
            rec.rcuOwned.insert(.manualAccessibility)
        }

        if wiring.readBool(pid, Attribute.enhancedUserInterface.rawValue) == true {
            rec.externallyOwned.insert(.enhancedUserInterface)
        } else if !isChromiumFamily {
            wiring.writeBool(pid, Attribute.enhancedUserInterface.rawValue, true)
            rec.rcuOwned.insert(.enhancedUserInterface)
        }

        lock.withLock {
            if records[pid] == nil {
                records[pid] = rec
            }
        }
        return !rec.rcuOwned.isEmpty
    }

    /// Escalates a Chromium/Electron process to `AXEnhancedUserInterface = true` if `hollowContent` persists after
    /// 500 ms. Still respects externally owned attributes and never overwrites them.
    @discardableResult
    func escalateIfHollow(pid: pid_t, toolkit: String) -> Bool {
        guard toolkit == "chromium" || toolkit == "electron" else { return false }
        let now = wiring.nowNs()
        let alreadyHandled = lock.withLock { () -> Bool in
            guard let rec = records[pid] else { return false }
            return rec.externallyOwned.contains(.enhancedUserInterface) || rec.rcuOwned.contains(.enhancedUserInterface)
        }
        if alreadyHandled { return false }

        if wiring.readBool(pid, Attribute.enhancedUserInterface.rawValue) == true {
            lock.withLock {
                records[pid, default: Record(lastActiveNs: now)].externallyOwned.insert(.enhancedUserInterface)
                records[pid]?.lastActiveNs = now
            }
            return false
        }
        wiring.writeBool(pid, Attribute.enhancedUserInterface.rawValue, true)
        lock.withLock {
            records[pid, default: Record(lastActiveNs: now)].rcuOwned.insert(.enhancedUserInterface)
            records[pid]?.lastActiveNs = now
        }
        return true
    }

    /// Unsets RCU-owned attributes (never externally owned ones), guarded by `!isVoiceOverEnabled()`.
    /// When `idleOnly` is true, only cleans up PIDs idle for at least `idleTTLSeconds`.
    func cleanup(idleOnly: Bool = false, idleTTLSeconds: Double = 60.0) {
        guard !wiring.isVoiceOverEnabled() else { return }
        let now = wiring.nowNs()
        let ttlNs = UInt64(max(0, idleTTLSeconds) * 1_000_000_000)

        let doomed: [(pid: pid_t, attrs: [Attribute])] = lock.withLock {
            var out: [(pid_t, [Attribute])] = []
            for (pid, rec) in records {
                if !wiring.isProcessAlive(pid) {
                    records.removeValue(forKey: pid)
                    continue
                }
                if idleOnly, now >= rec.lastActiveNs, (now - rec.lastActiveNs) < ttlNs {
                    continue
                }
                let toUnset = rec.rcuOwned.filter { !rec.externallyOwned.contains($0) }
                records.removeValue(forKey: pid)
                if !toUnset.isEmpty {
                    out.append((pid, Array(toUnset)))
                }
            }
            return out
        }
        for (pid, attrs) in doomed {
            for attr in attrs {
                wiring.writeBool(pid, attr.rawValue, false)
            }
        }
    }
}
