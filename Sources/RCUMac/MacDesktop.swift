import AppKit
import ApplicationServices
import Foundation
import RCUCore

enum Toolkit {
    case appKit, qt, electron, other

    nonisolated(unsafe) private static let cache = NSCache<NSNumber, NSString>()

    static func of(pid: pid_t) -> Toolkit {
        if let hit = cache.object(forKey: NSNumber(value: pid)) { return from(hit as String) }
        var kind = "appkit"
        if let url = NSRunningApplication(processIdentifier: pid)?.bundleURL?.appendingPathComponent("Contents/Frameworks"),
           let items = try? FileManager.default.contentsOfDirectory(atPath: url.path) {
            if items.contains(where: { $0.hasPrefix("QtCore") || $0.hasPrefix("libQt") || $0.hasPrefix("QtWidgets") }) { kind = "qt" }
            else if items.contains(where: { $0.hasPrefix("Electron Framework") }) { kind = "electron" }
        }
        cache.setObject(kind as NSString, forKey: NSNumber(value: pid))
        return from(kind)
    }

    private static func from(_ s: String) -> Toolkit {
        switch s { case "qt": return .qt; case "electron": return .electron; case "appkit": return .appKit; default: return .other }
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
    private let shareable = ShareableContentCache()

    public init() {}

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

    // MARK: Perception

    public func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot {
        try ensureAccessibility()
        let id: UInt64 = lock.withLock { snapshotCounter += 1; return snapshotCounter }
        let refs = refTable(app.pid)
        let first = refs.isUnused
        var result = AXSnapshotter.snapshot(app: app, id: id, options: options, refs: refs)
        // Some apps build their document's accessibility tree only for assistive technology that announces itself (iWork
        // document views show a scroll area holding nothing but its scroll bars): announce once per process, then read again.
        if Self.hollowContent(result.snapshot), announceAssistiveClient(app.pid) {
            let deadline = Date().addingTimeInterval(1.5)
            repeat {
                try await Task.sleep(nanoseconds: 50_000_000)
                // The hollow read's refs went to nobody: the full tree is numbered as a first read numbers it.
                if first { refs.reset() }
                result = AXSnapshotter.snapshot(app: app, id: id, options: options, refs: refs)
            } while Self.hollowContent(result.snapshot) && Date() < deadline
        }
        // Accessibility lists no window on another Space, and some apps list none at all: windows the app shows are still
        // listed, without elements, so that "no window" is never said of an app that has some.
        if !result.snapshot.unanswered {
            let shown = WindowServer.windows(pid: app.pid)
            if result.snapshot.windows.isEmpty {
                result.snapshot.windows = WindowServer.unlisted(shown, firstRef: 1, ref: { refs.window(nil, id: $0) })
            } else {
                WindowServer.mark(&result.snapshot.windows, shown: shown)
            }
        }
        lock.withLock {
            registries[id] = result.registry
            registryOrder.append(id)
            while registryOrder.count > 24 { registries[registryOrder.removeFirst()] = nil }
        }
        return result.snapshot
    }

    private var announced: Set<pid_t> = []

    /// The refs of each app's elements and windows, kept for as long as this process lives (see `RefTable`).
    private var refTables: [pid_t: RefTable<AXUIElement>] = [:]

    private func refTable(_ pid: pid_t) -> RefTable<AXUIElement> {
        lock.withLock {
            if let table = refTables[pid] { return table }
            // The tables of apps that have quit go once there are many.
            if refTables.count >= 32 { refTables = refTables.filter { kill($0.key, 0) == 0 } }
            let table = RefTable<AXUIElement>()
            refTables[pid] = table
            return table
        }
    }

    /// Sets the attributes VoiceOver sets (`AXEnhancedUserInterface`; Chromium and Electron read `AXManualAccessibility`),
    /// once per process. True when this call announced it.
    private func announceAssistiveClient(_ pid: pid_t) -> Bool {
        guard lock.withLock({ announced.insert(pid).inserted }) else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return true
    }

    /// Whether the focused window's main content is a scroll area that exposes nothing but its scroll bars.
    static func hollowContent(_ s: Snapshot) -> Bool {
        guard let w = s.windows.first(where: \.isFocused) ?? s.windows.first, let wf = w.frame, wf.width * wf.height > 0 else { return false }
        return s.elements.contains { el in
            guard el.windowRef == w.ref, el.role == "AXScrollArea", let f = el.frame, f.width * f.height >= 0.25 * wf.width * wf.height else { return false }
            let content = s.elements.filter { $0.parentRef == el.ref && !["AXScrollBar", "AXValueIndicator"].contains($0.role) }
            return content.isEmpty && el.childCount <= 2
        }
    }

    public func menuIndex(_ app: AppRef) async throws -> [MenuCommand] {
        try ensureAccessibility()
        return menuIndex(pid: app.pid, refresh: ProcessInfo.processInfo.environment["RCU_DEBUG_SELECTION"] == "1").commands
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
        KeyMap.shared.refreshIfNeeded()
    }

    public func capture(_ target: CaptureTarget) async throws -> CapturedImage {
        try ensureScreenRecording()
        return try await bounded(ms: 4000, "the screen capture") {
            switch target {
            case .display: return try await Capture.display()
            case .rect(let r): return try await Capture.rect(r)
            case .window(let app, let windowId): return try await Capture.window(pid: app.pid, windowId: windowId)
            }
        }
    }

    public func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data {
        try Capture.jpeg(image, maxSide: maxSide, quality: quality)
    }

    public func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox] {
        guard let app else { return try OCR.recognize(try await capture(.rect(region))) }
        // The region's own window: a dialog is a window of its own, which a capture of the app's input window (often the
        // main window behind it) does not show.
        let holder = Self.window(holding: region, among: WindowServer.windows(pid: app.pid))
        let window = try await capture(.window(app, windowId: holder))
        guard let cropped = Self.crop(window, to: region) else { return [] }
        return try OCR.recognize(cropped)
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
        let shareable = self.shareable
        return try await bounded(ms: 3000, "the screen capture", orRelease: { await $0.stop() }) { try await FrameWatch.start(rect, displays: try await shareable.displays()) }
    }

    public func watchRegion(_ rect: ScreenRect, app: AppRef?) async throws -> any RegionWatch {
        try await watchRegion(rect, app: app, window: nil)
    }

    public func watchRegion(_ rect: ScreenRect, app: AppRef?, window id: UInt32?) async throws -> any RegionWatch {
        try ensureScreenRecording()
        let shareable = self.shareable
        return try await bounded(ms: 3000, "the screen capture", orRelease: { await $0.stop() }) {
            if let app, let window = try await shareable.window(pid: app.pid, id: id.map { CGWindowID($0) },
                                                                 containing: CGPoint(x: rect.center.x, y: rect.center.y)) {
                return try await FrameWatch.start(rect, window: window)
            }
            return try await FrameWatch.start(rect, displays: try await shareable.displays())
        }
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
        menuCache.noteUse(app.pid)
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

    /// AppKit finishes at the end of an event what the event began: only then is a change taken into the document (its
    /// undo group closed, the document marked as edited, its first edit checked). An accessibility action runs outside
    /// any event, so what it changed waits for the app's next event, however much later that comes, and in a run that
    /// is the command which follows: a Save then starts while the edit before it is still being taken in, waits on the
    /// main thread for the document, and the document waits for the main thread (TextEdit hung for good in 17 of 56
    /// runs of "new document, type, Cmd+S"). An event that changes nothing lets the app finish at once, as it does
    /// after a keystroke. It goes to the app alone, and a call that was cancelled meanwhile sends none.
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

    /// An accessibility action on an AppKit app in the background runs while that app takes its window for key (see
    /// `BackgroundFocus`); `settle` ends it.
    private func holdFocus(for el: AXUIElement, app: AppRef, preference: DeliveryPreference, window: UInt32?) async throws {
        guard preference == .backgroundFirst, app.toolkit == "appkit", !Apps.isFrontmost(app.pid),
              let key = AX.element(el, kAXWindowAttribute).flatMap({ AX.windowId($0) }) ?? window ?? Background.focusedWindowId(pid: app.pid),
              Background.window(key)?.onScreen == true else { return }
        await BackgroundFocus.shared.engage(pid: app.pid, window: key)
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
            // A pop-up button is set by choosing its menu item: open it, press the matching item, read the title back.
            let el = try element(h)
            try live()
            try await holdFocus(for: el, app: app, preference: preference, window: window)
            guard AX.perform(el, kAXPressAction) == .success else { return done(.accessibility, honored: false, note: "the pop-up did not open") }
            let want = value.lowercased().folding(options: [.diacriticInsensitive], locale: nil)
            var item: AXUIElement?
            for _ in 0..<20 where item == nil {
                let items = AX.elements(el, kAXChildrenAttribute).flatMap { AX.elements($0, kAXChildrenAttribute) }
                item = items.first { (AX.string($0, kAXTitleAttribute) ?? "").lowercased().folding(options: [.diacriticInsensitive], locale: nil) == want }
                    ?? items.first { (AX.string($0, kAXTitleAttribute) ?? "").lowercased().folding(options: [.diacriticInsensitive], locale: nil).hasPrefix(want) }
                // A file pattern selects the most specific format item instead of an aggregate format list.
                if item == nil, want.hasPrefix("*.") {
                    func title(_ e: AXUIElement) -> String { (AX.string(e, kAXTitleAttribute) ?? "").lowercased() }
                    item = items.filter { title($0).contains(want) }.min { title($0).components(separatedBy: "*.").count < title($1).components(separatedBy: "*.").count }
                }
                if item == nil { try? await Task.sleep(nanoseconds: 25_000_000) }
                // A cancelled operation leaves the pop-up open: closing it would be another action.
                if let reason = OperationContext.current?.signal.revocationReason {
                    throw DesktopError.cancelled("\(reason); the pop-up menu was left open")
                }
            }
            guard let item else {
                AX.perform(el, kAXCancelAction)
                return done(.accessibility, honored: false, note: "no item \(value) in the pop-up")
            }
            AX.perform(item, kAXPressAction)
            let chosen = (AX.string(item, kAXTitleAttribute) ?? "").lowercased().folding(options: [.diacriticInsensitive], locale: nil)
            // The pop-up shows the item once the app handled the press (Qt updates it a little later).
            var folded = ""
            for attempt in 0..<20 {
                if attempt > 0 { try? await Task.sleep(nanoseconds: 30_000_000) }
                folded = (AX.string(el, kAXValueAttribute) ?? AX.string(el, kAXTitleAttribute) ?? "").lowercased().folding(options: [.diacriticInsensitive], locale: nil)
                if folded.hasPrefix(want) || folded == chosen { break }
            }
            return done(.accessibility, honored: folded.hasPrefix(want) || want.hasPrefix("*.") && folded == chosen)
        case .setValue(let h, let value):
            let el = try element(h)
            guard let honored = try await Self.writeValue(value, into: el, prepare: {
                try live()
                try await holdFocus(for: el, app: app, preference: preference, window: window)
            }) else { return done(.accessibility, honored: false, note: "value not settable") }
            return done(.accessibility, honored: honored)
        case .focus(let h):
            let el = try element(h)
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
        case .menu(let path):
            var index = menuIndex(pid: app.pid, refresh: false)
            var found = MenuIndexer.find(path, in: index)
            // A cached item the app has since detached is read again; an app that does not answer keeps the cached one.
            if found == nil || found.map({ MenuIndexer.leadsToMenuBar($0.1, read: MenuIndexer.step) == false }) == true {
                index = menuIndex(pid: app.pid, refresh: true)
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
                    guard DeliveryHints.effectEvidence else {
                        // The caller judges the effect itself: the app only has to have taken the window for key first.
                        await BackgroundFocus.shared.engage(pid: pid, window: target)
                        try press()
                        return done(.accessibility, note: note)
                    }
                    let probe = await Self.keyedProbe(pid: pid, window: target)
                    defer { probe.cancel() }
                    try press()
                    let seen = await probe.observed(withinMs: 350)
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
            if let focused = focusedSecureField(app), focused { throw DesktopError.refused("will not paste into a secure (password) field") }
            if let window { try Self.requireFocus(in: window, app: app) }
            try Self.refuseHiddenFocus(app: app, preference: preference)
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
                                                  timeoutMs: Self.pasteReceiptCeilingMs)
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
        case .key(let combo), .keyDown(let combo), .keyUp(let combo):
            if let window { try Self.requireFocus(in: window, app: app) }
            // A shortcut is the app's command wherever focus is; a plain key edits or moves in the focused element. A release
            // always goes out.
            var release = false
            if case .keyUp = action { release = true }
            if !release, !combo.modifiers.contains(.command) {
                try Self.refuseHiddenFocus(app: app, preference: preference)
            }
            if case .key = action, combo.modifiers == [.command], combo.key.lowercased() == "a",
               Self.selectAll(in: AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute)) {
                // Select-all inside a text input goes through accessibility, so a following accessibility insert replaces the
                // text instead of racing a keystroke that has not been handled yet.
                return done(.accessibility, note: "selected the focused field's text")
            }
            let phase: EventPoster.KeyPhase = {
                if case .keyDown = action { return .down }
                if case .keyUp = action { return .up }
                return .press
            }()
            return try await keyboard(app: app, preference: preference, window: window, start: start) { poster, target in
                try poster.key(combo, target: target, phase: phase)
            }
        case .type(let text):
            if let focused = focusedSecureField(app), focused { throw DesktopError.refused("will not type into a secure (password) field") }
            // Text goes to the focused element, also through accessibility: it must sit in the observed window.
            if let window { try Self.requireFocus(in: window, app: app) }
            try Self.refuseHiddenFocus(app: app, preference: preference)
            // A tab, or a line break outside a multi-line text, is a key a person presses to move on (the next cell, the
            // next field, commit): such text is typed, never written into the field as characters.
            let focusedRoleNow = AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute).flatMap { AX.string($0, kAXRoleAttribute) }
            let navigates = text.contains("\t") || (text.contains(where: \.isNewline) && focusedRoleNow != "AXTextArea")
            if Toolkit.of(pid: app.pid) == .appKit, !navigates {
                try live()
                switch try Self.insert(text, into: AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute)) {
                case .applied: return done(.accessibility, honored: true, note: "inserted at the caret through accessibility")
                case .mismatch(let shown):
                    // Something was written, but not the requested text: typing on top would duplicate it.
                    throw DesktopError.failed("the text field shows \"\(shown.prefix(80))\" after inserting \"\(text.prefix(80))\"")
                case .unavailable: break
                }
            }
            // Text inputs take a burst of characters per key event; custom views (keypads, document views, games) read only
            // the first character of each event, so they get one character per event.
            let focusedEl = AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute)
            let focusedRole = focusedEl.flatMap { AX.string($0, kAXRoleAttribute) }
            let burst = focusedRole.map { ["AXTextField", "AXSearchField", "AXComboBox", "AXTextArea", "AXIncrementor"].contains($0) } ?? false
            // The keys go to the app's key window, which a toolkit can keep elsewhere while accessibility names this field
            // focused (Qt after one of its shortcuts took the keyboard): a field that can be read is read before and after,
            // and typing that left it as it was is reported, not trusted. Its first character goes alone and must arrive
            // before the rest is sent, so text aimed at the wrong window costs one stray key, not a line of shortcuts.
            let before = burst ? focusedEl.flatMap(Self.textReading) : nil
            var outcome: ActionOutcome?
            for (index, (part, units)) in Self.typingParts(text, probing: before?.element != nil).enumerated() {
                let reading = before?.element.flatMap(Self.textReading)
                let sent = try await keyboard(app: app, preference: preference, window: window, start: start, text: true) { poster, target in
                    try poster.type(part, target: target, perEvent: burst ? 20 : 1)
                }
                outcome = outcome.map { o in var o = o; o.durationMs = sent.durationMs; return o } ?? sent
                guard let reading, units > 0 else { continue }
                switch await Self.typedTaken(after: reading, inserted: units, read: { reading.element.flatMap(Self.textReading) },
                                             timeoutMs: Self.typeReceiptMs) {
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
    /// else whether it reads back as written.
    static func writeValue(_ value: String, into el: AXUIElement, access: ElementAccess = ElementAccess(),
                           prepare: () async throws -> Void) async throws -> Bool? {
        try refuseSecure(el, "write into", access: access)
        guard access.isSettable(el, kAXValueAttribute) else { return nil }
        try await prepare()
        _ = access.set(el, kAXValueAttribute, value as CFString)
        return (access.string(el, kAXValueAttribute) ?? "") == value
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

    private func pointer(_ action: PrimitiveAction, app: AppRef, preference: DeliveryPreference, window: UInt32?,
                         start: DispatchTime) async throws -> ActionOutcome {
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 }
        let points = Self.points(of: action)
        let kind = Self.pointerKind(action)
        let frontmost = Apps.isFrontmost(app.pid)
        let observed = preference == .backgroundFirst && kind != "hover" ? (window ?? Background.focusedWindowId(pid: app.pid)) : nil
        let shown = observed.map { Background.window($0)?.onScreen == true } ?? false
        if Self.pointerRoute(preference: preference, canAddressWindows: Background.canAddressWindows, hover: kind == "hover", windowShown: shown) == .background,
           let observed {
            let sheet = Background.sheet(of: observed, pid: app.pid)
            let target = sheet.flatMap { s in s.frame.map { f in !points.isEmpty && points.allSatisfy(f.contains) } == true ? s.id : nil } ?? observed
            // A click acts on the key window of an active app (a first click on an inactive window is often only taken as
            // activation), so the app takes the window for key. A stroke goes to the window as it is: a canvas that
            // gains focus by the stroke's own press would take that press for the focus alone.
            let makeKey = !frontmost && kind != "draw"
            let unaddressedBefore = Background.unaddressedPosts
            let seen = try await inBackground(app, window: target, around: Self.sample(points), activate: makeKey) { poster, _ in
                try Self.deliver(action, poster: poster, target: .process(app.pid), windowId: target)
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
        try await EventPoster.shared.run(validate: { try Self.validatePointer(points, app: app, window: window) }) { poster in
            try Self.deliver(action, poster: poster, target: .hid, windowId: nil)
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
        try? await Task.sleep(nanoseconds: 80_000_000)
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

    /// The caret, selection and length of one element's text, or nil when it shows none of them (or is gone).
    static func textReading(of el: AXUIElement) -> PasteFocus? {
        let range = selectedRange(el)
        let count = AX.number(AX.attribute(el, kAXNumberOfCharactersAttribute)).map { Int($0) }
        guard range != nil || count != nil else { return nil }
        return PasteFocus(location: range?.location, length: range?.length, characters: count, element: el)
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

    /// Whether the field read as `before` shows the typed text: true once it does, false when it still reads as before at
    /// `timeoutMs`, nil when it can no longer be read (it closed with its dialog, or another element replaced it).
    static func typedTaken(after before: PasteFocus, inserted: Int, read: @Sendable () -> PasteFocus?, timeoutMs: Int,
                           revoked: @Sendable () -> Bool = { OperationContext.current?.signal.isRevoked == true }) async -> Bool? {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeoutMs)) * 1_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline, !revoked(), !Task.isCancelled {
            guard let now = read() else { return nil }
            if now.showsPaste(after: before, inserted: inserted) { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        guard let now = read() else { return nil }
        return now.showsPaste(after: before, inserted: inserted) ? true : (revoked() || Task.isCancelled ? nil : false)
    }

    /// Waits for evidence that the app handled the paste key, and so has read the pasteboard: its focused text reads as
    /// the text pasted into what was read just before the key (see `PasteFocus.showsPaste`; each read is answered by the
    /// app's main thread). App-wide notifications are no evidence: they come from any element, also from earlier input.
    /// False once `timeoutMs` passes or `revoked` holds first; with nothing readable before the key that is the answer.
    static func pasteTaken(after before: PasteFocus?, inserted: Int, read: @Sendable () -> PasteFocus?, timeoutMs: Int,
                           revoked: @Sendable () -> Bool = { OperationContext.current?.signal.isRevoked == true }) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeoutMs)) * 1_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline, !revoked(), !Task.isCancelled {
            if let before, let now = read(), now.showsPaste(after: before, inserted: inserted) { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return false
    }

    /// Sends one batch to a background app's window, which the app takes for key from here until the run settles (see
    /// `BackgroundFocus`); the person's own app is not touched. `text` marks a batch that carries text (typing, a paste).
    /// Returns whether an effect showed within the probe interval. That is a report: nothing in the desktop routes
    /// later input on it.
    private func inBackground(_ app: AppRef, window target: CGWindowID, around points: [ScreenPoint] = [], activate: Bool = true,
                              text: Bool = false,
                              _ body: @escaping @Sendable (EventPoster, _ recheck: @escaping @Sendable () throws -> Void) throws -> Void) async throws -> Bool? {
        guard Background.window(target)?.onScreen == true else {
            throw DesktopError.destinationChanged("the observed window of \(app.name) is no longer on screen")
        }
        let front = activate ? FrontApp.pid() : nil
        let check: @Sendable () throws -> Void = {
            try Self.validateBackground(app: app, window: target, front: front, activated: activate, text: text)
        }
        // The caller judges the effect itself: the input goes out without a probe, queued behind the records that make
        // the window key. Nil: nothing is known about the effect here.
        guard DeliveryHints.effectEvidence else {
            if activate { await BackgroundFocus.shared.engage(pid: app.pid, window: target, wait: false) }
            try await EventPoster.shared.run(validate: check) { try body($0, check) }
            return nil
        }
        let probe = activate ? await Self.keyedProbe(pid: app.pid, window: target, around: points)
            : await EffectProbe.start(pid: app.pid, window: target, around: points)
        defer { probe.cancel() }
        try await EventPoster.shared.run(validate: check) { try body($0, check) }
        return await probe.observed(withinMs: 350)
    }

    /// The probe that judges input to a background window the app is to take for key, started once the window shows
    /// its key look (see `BackgroundFocus.engage(pid:window:baseline:quiet:)`).
    private static func keyedProbe(pid: pid_t, window: CGWindowID, around points: [ScreenPoint] = []) async -> EffectProbe {
        let start = { await EffectProbe.start(pid: pid, window: window, around: points) }
        return await BackgroundFocus.shared.engage(pid: pid, window: window, baseline: start, quiet: { ms in
            let probe = await start()
            defer { probe.cancel() }
            return !(await probe.observed(withinMs: ms))
        })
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

    /// The app's keyboard focus must be inside `window` (a focused element in another document would receive the input).
    /// Keys sent to an app in the background reach the window it takes for key. When the window that holds keyboard
    /// focus is not shown (a tool panel hidden while its app is inactive, a window on another Space), that is another
    /// window, where letters and plain keys can be commands: text and plain keys are refused then, and nothing is sent.
    /// Shortcuts (with Command) are the app's commands wherever focus is and are not checked here.
    static func refuseHiddenFocus(app: AppRef, preference: DeliveryPreference) throws {
        let appEl = AX.app(app.pid)
        guard refusesKeys(preference: preference, background: Background.isAvailable && !Apps.isFrontmost(app.pid), focusWindowShown: {
            guard let w = Background.keyboardWindow(appEl, among: AX.elements(appEl, kAXWindowsAttribute)), let id = AX.windowId(w) else { return nil }
            // A window ordered out (a panel hidden with its inactive app) is not in the window server's list at all.
            return Background.window(id)?.onScreen ?? (WindowServer.orderedIn(id) == false ? false : nil)
        }) else { return }
        let title = Background.keyboardWindow(appEl, among: AX.elements(appEl, kAXWindowsAttribute)).flatMap { AX.string($0, kAXTitleAttribute) }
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
    static func requireFocus(in window: CGWindowID, app: AppRef) throws {
        let appEl = AX.app(app.pid)
        guard let el = AX.element(appEl, kAXFocusedUIElementAttribute) else { return }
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
        isSecure(role: AX.string(el, kAXRoleAttribute), subrole: AX.string(el, kAXSubroleAttribute))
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

    private static func deliver(_ action: PrimitiveAction, poster: EventPoster, target: EventPoster.Target, windowId: CGWindowID?) throws {
        switch action {
        case .click(let p, let button, let count, let mods):
            try poster.click(p, button: button, count: count, modifiers: Set(mods), target: target, windowId: windowId)
        case .drag(let points, let pacing, let button, let mods):
            try poster.drag(points, pacingMicros: pacing, button: button, modifiers: Set(mods), target: target, windowId: windowId)
        case .draw(let strokes, let pacing, let mods):
            try poster.draw(strokes, pacingMicros: pacing, modifiers: Set(mods), target: target, windowId: windowId)
        case .hover(let p, let dwell):
            try poster.move(p, target: target)
            if dwell > 0 { usleep(UInt32(dwell) * 1000) }
        case .scroll(let p, let dx, let dy, let mods):
            try poster.scroll(p, dx: dx, dy: dy, modifiers: Set(mods), target: target)
        default:
            break
        }
    }

    /// `text` marks a batch that carries text (typing, a paste).
    private func keyboard(app: AppRef, preference: DeliveryPreference, window: UInt32?, start: DispatchTime, text: Bool = false,
                          _ body: @escaping @Sendable (EventPoster, EventPoster.Target) throws -> Void) async throws -> ActionOutcome {
        try await keyboardBatch(app: app, preference: preference, window: window, start: start, text: text) { poster, target, _ in
            try body(poster, target)
        }
    }

    private func keyboardBatch(app: AppRef, preference: DeliveryPreference, window: UInt32?, start: DispatchTime, text: Bool,
                               _ body: @escaping CheckedBatch) async throws -> ActionOutcome {
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 }
        let aimed = AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute)
        let frontmost = Apps.isFrontmost(app.pid)
        let observed = !frontmost && preference == .backgroundFirst ? (window ?? Background.focusedWindowId(pid: app.pid)) : nil
        let shown = observed.map { Background.window($0)?.onScreen == true } ?? false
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
            let target = Background.sheet(of: observed, pid: app.pid)?.id ?? observed
            let seen = try await inBackground(app, window: target, text: text) { try body($0, .process(app.pid), $1) }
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
        let start = DispatchTime.now()
        let app = AX.app(pid)
        while Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 < timeoutMs {
            if let w = AX.element(app, kAXFocusedWindowAttribute), window == nil || AX.windowId(w) == window,
               AX.boolValue(AX.attribute(w, kAXMainAttribute)) ?? true {
                return true
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return false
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
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, "AXAttributedStringForRange" as CFString, axRange, &out) == .success,
              let attributed = out as? NSAttributedString, attributed.length > 0 else {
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
    static func layoutAlignment(_ el: AXUIElement, text: NSString, range: NSRange) -> LayoutReading {
        guard let column = AX.frame(el), text.length > 0, NSMaxRange(range) <= text.length else { return .unknown }
        func parameter(_ name: String, _ value: CFTypeRef) -> CFTypeRef? {
            var out: CFTypeRef?
            return AXUIElementCopyParameterizedAttributeValue(el, name as CFString, value, &out) == .success ? out : nil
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
        var mixed = false
        var paragraph = text.paragraphRange(for: NSRange(location: range.location, length: 0))
        for _ in 0..<16 {
            guard let first = line(of: paragraph.location), let last = line(of: max(paragraph.location, NSMaxRange(paragraph) - 1)),
                  last >= first, last - first < 64 else { return .unknown }
            var rects: [ScreenRect] = []
            for n in first...last {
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
            if let found, found != a { mixed = true }
            found = found ?? a
            let next = NSMaxRange(paragraph)
            guard next < NSMaxRange(range) else { break }
            paragraph = text.paragraphRange(for: NSRange(location: next, length: 0))
        }
        return mixed ? .mixed : found.map { .aligned($0) } ?? .unknown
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
