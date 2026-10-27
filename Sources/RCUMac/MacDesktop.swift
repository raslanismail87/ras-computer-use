import AppKit
import ApplicationServices
import Foundation
import ImageIO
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
    private var menus: [pid_t: MenuIndexer.Index] = [:]
    /// Per-process memory of whether background delivery had an effect (nil = untested).
    private var backgroundTraits: [pid_t: [String: Bool]] = [:]
    /// Per app: whether its focused window changed since keystrokes were last made to reach it (see `ensureKeyWindow`).
    private var focusWatch: [pid_t: (task: Task<Void, Never>, changed: Bool)] = [:]

    private func trait(_ pid: pid_t, _ kind: String) -> Bool? { lock.withLock { backgroundTraits[pid]?[kind] } }
    private func setTrait(_ pid: pid_t, _ kind: String, _ value: Bool) { lock.withLock { backgroundTraits[pid, default: [:]][kind] = value } }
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
    }

    // MARK: Perception

    public func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot {
        try ensureAccessibility()
        let id: UInt64 = lock.withLock { snapshotCounter += 1; return snapshotCounter }
        var result = AXSnapshotter.snapshot(app: app, id: id, options: options)
        // Some apps build their document's accessibility tree only for assistive technology that announces itself (iWork
        // canvases show a scroll area holding nothing but its scroll bars): announce once per process, then read again.
        if Self.hollowContent(result.snapshot), announceAssistiveClient(app.pid) {
            let deadline = Date().addingTimeInterval(1.5)
            repeat {
                try await Task.sleep(nanoseconds: 50_000_000)
                result = AXSnapshotter.snapshot(app: app, id: id, options: options)
            } while Self.hollowContent(result.snapshot) && Date() < deadline
        }
        lock.withLock {
            registries[id] = result.registry
            registryOrder.append(id)
            while registryOrder.count > 24 { registries[registryOrder.removeFirst()] = nil }
        }
        return result.snapshot
    }

    private var announced: Set<pid_t> = []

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

    private func menuIndex(pid: pid_t, refresh: Bool) -> MenuIndexer.Index {
        if !refresh, let cached = lock.withLock({ menus[pid] }), Date().timeIntervalSince(cached.builtAt) < 30 { return cached }
        let index = MenuIndexer.build(pid: pid)
        lock.withLock { menus[pid] = index }
        return index
    }

    public func capture(_ target: CaptureTarget) async throws -> CapturedImage {
        try ensureScreenRecording()
        switch target {
        case .display: return try await Capture.display()
        case .rect(let r): return try await Capture.rect(r)
        case .window(let app, let windowId): return try await Capture.window(pid: app.pid, windowId: windowId)
        }
    }

    public func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data {
        try Capture.jpeg(image, maxSide: maxSide, quality: quality)
    }

    public func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox] {
        guard let app else { return try OCR.recognize(try await capture(.rect(region))) }
        let window = try await capture(.window(app, windowId: nil))
        guard let cropped = Self.crop(window, to: region) else { return [] }
        return try OCR.recognize(cropped)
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
        return try await FrameWatch.start(rect, displays: try await shareable.displays())
    }

    public func watchRegion(_ rect: ScreenRect, app: AppRef?) async throws -> any RegionWatch {
        try ensureScreenRecording()
        if let app, let window = try? await shareable.window(pid: app.pid, containing: CGPoint(x: rect.center.x, y: rect.center.y)) {
            return try await FrameWatch.start(rect, window: window)
        }
        return try await FrameWatch.start(rect, displays: try await shareable.displays())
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
        return try await act(action, on: app, preference: preference, window: window)
    }

    public func uncorrected(_ rgb: (r: Int, g: Int, b: Int)) -> (r: Int, g: Int, b: Int)? {
        guard let display = CGDisplayCopyColorSpace(CGMainDisplayID()) as CGColorSpace?, let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let color = CGColor(colorSpace: display, components: [CGFloat(rgb.r) / 255, CGFloat(rgb.g) / 255, CGFloat(rgb.b) / 255, 1]),
              let converted = color.converted(to: srgb, intent: .relativeColorimetric, options: nil),
              let c = converted.components, c.count >= 3 else { return nil }
        let out = (r: Int((min(max(c[0], 0), 1) * 255).rounded()), g: Int((min(max(c[1], 0), 1) * 255).rounded()), b: Int((min(max(c[2], 0), 1) * 255).rounded()))
        return out == rgb ? nil : out
    }

    public func imageSize(_ path: String) -> (width: Int, height: Int)? {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else { return nil }
        return (w, h)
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
            guard AX.perform(el, kAXPressAction) == .success else { return done(.accessibility, honored: false, note: "the pop-up did not open") }
            let want = value.lowercased().folding(options: [.diacriticInsensitive], locale: nil)
            var item: AXUIElement?
            for _ in 0..<20 where item == nil {
                let items = AX.elements(el, kAXChildrenAttribute).flatMap { AX.elements($0, kAXChildrenAttribute) }
                item = items.first { (AX.string($0, kAXTitleAttribute) ?? "").lowercased().folding(options: [.diacriticInsensitive], locale: nil) == want }
                    ?? items.first { (AX.string($0, kAXTitleAttribute) ?? "").lowercased().folding(options: [.diacriticInsensitive], locale: nil).hasPrefix(want) }
                // A file pattern ("*.kra") picks the most specific format item listing it ("Krita-Dokument ( *.kra )", not
                // "All supported formats ( *.kra *.png … )").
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
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 30_000_000)
                folded = (AX.string(el, kAXValueAttribute) ?? AX.string(el, kAXTitleAttribute) ?? "").lowercased().folding(options: [.diacriticInsensitive], locale: nil)
                if folded.hasPrefix(want) || folded == chosen { break }
            }
            return done(.accessibility, honored: folded.hasPrefix(want) || want.hasPrefix("*.") && folded == chosen)
        case .setValue(let h, let value):
            let el = try element(h)
            guard AX.isSettable(el, kAXValueAttribute) else { return done(.accessibility, honored: false, note: "value not settable") }
            try live()
            AX.set(el, kAXValueAttribute, value as CFString)
            let back = AX.string(el, kAXValueAttribute) ?? ""
            return done(.accessibility, honored: back == value)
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
            if found == nil {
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
                // Without a shortcut: make the window key through activation records (a background app has no key window,
                // so responder-chain commands would go nowhere), press, and report whether something happened. A press
                // without a visible effect may still be on its way, so it is never repeated here.
                if preference == .backgroundFirst, Background.isAvailable, enabledNow(), let target = window ?? Background.focusedWindowId(pid: pid) {
                    let probe = await EffectProbe.start(pid: pid, window: target)
                    defer { probe.cancel() }
                    let front = Apps.frontmost()
                    let frontWindow = front.flatMap { Background.focusedWindowId(pid: $0.pid) }
                    Background.activate(target: pid, targetWindow: target, front: front?.pid, frontWindow: frontWindow)
                    // The activation records are queued events; an accessibility press would overtake them.
                    _ = await Self.waitFocusedWindow(pid: pid, window: target, timeoutMs: 150)
                    let pressed = Result { try press() }
                    Background.restoreIfUnchanged(target: pid, targetWindow: target, front: front?.pid, frontWindow: frontWindow)
                    try pressed.get()
                    let seen = await probe.observed(withinMs: 350)
                    var outcome = done(.accessibility, note: note + (seen ? "" : ": no effect seen yet in the background"))
                    outcome.receipt = seen ? .applied : .uncertain
                    return outcome
                }
                try await yieldToUser()
                try live()
                try await Apps.activate(pid)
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
        case .click, .drag, .hover, .scroll:
            return try await pointer(action, app: app, preference: preference, window: window, start: start)
        case .key(let combo), .keyDown(let combo), .keyUp(let combo):
            if let window { try Self.requireFocus(in: window, app: app) }
            if case .key = action, combo.modifiers == [.command], combo.key.lowercased() == "a", selectAllInFocusedField(app) {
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
            if Toolkit.of(pid: app.pid) == .appKit {
                try live()
                switch insertViaAccessibility(text, app: app) {
                case .applied: return done(.accessibility, honored: true, note: "inserted at the caret through accessibility")
                case .mismatch(let shown):
                    // Something was written, but not the requested text: typing on top would duplicate it.
                    throw DesktopError.failed("the text field shows \"\(shown.prefix(80))\" after inserting \"\(text.prefix(80))\"")
                case .unavailable: break
                }
            }
            // Text inputs take a burst of characters per key event; custom views (keypads, canvases, games) read only
            // the first character of each event, so they get one character per event.
            let focusedRole = AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute).flatMap { AX.string($0, kAXRoleAttribute) }
            let burst = focusedRole.map { ["AXTextField", "AXSearchField", "AXComboBox", "AXTextArea", "AXIncrementor"].contains($0) } ?? false
            return try await keyboard(app: app, preference: preference, window: window, start: start) { poster, target in
                try poster.type(text, target: target, perEvent: burst ? 20 : 1)
            }
        }
    }

    /// Selects all text of the app's focused text field or area through accessibility.
    private func selectAllInFocusedField(_ app: AppRef) -> Bool {
        guard let el = AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute),
              let role = AX.string(el, kAXRoleAttribute), ["AXTextField", "AXSearchField", "AXComboBox", "AXTextArea"].contains(role),
              AX.isSettable(el, kAXSelectedTextRangeAttribute) else { return false }
        let length = (AX.string(el, kAXValueAttribute) ?? "").utf16.count
        var range = CFRange(location: 0, length: length)
        guard let value = AXValueCreate(.cfRange, &range) else { return false }
        AX.set(el, kAXSelectedTextRangeAttribute, value)
        // Some fields accept the write and ignore it: only a read-back of the whole range counts.
        var back = CFRange()
        guard let raw = AX.attribute(el, kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID(),
              AXValueGetValue(raw as! AXValue, .cfRange, &back) else { return false }
        return back.location == 0 && back.length == length
    }

    private func pointer(_ action: PrimitiveAction, app: AppRef, preference: DeliveryPreference, window: UInt32?,
                         start: DispatchTime) async throws -> ActionOutcome {
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 }
        let points = Self.points(of: action)
        let background = preference == .backgroundFirst && !Apps.isFrontmost(app.pid) && Background.isAvailable
            && trait(app.pid, "pointer") != false
        // A window on another Space (or minimized) takes no background input: the app is brought forward, as a person
        // would switch to it, and gets real input once the window shows.
        if background, let observed = window ?? Background.focusedWindowId(pid: app.pid), Background.window(observed)?.onScreen == true {
            let sheet = Background.sheet(of: observed, pid: app.pid)
            let target = sheet.flatMap { s in s.frame.map { f in !points.isEmpty && points.allSatisfy(f.contains) } == true ? s.id : nil } ?? observed
            let seen = try await inBackground(app, window: target, around: points) { poster in
                try Self.deliver(action, poster: poster, target: .process(app.pid), windowId: target)
            }
            setTrait(app.pid, "pointer", seen)
            return ActionOutcome(mode: .background, durationMs: elapsed(), note: seen ? nil : "no effect of the background pointer input seen yet",
                                 receipt: seen ? .applied : .uncertain)
        }
        try await yieldToUser()
        try live()
        try await Apps.activate(app.pid)
        await Self.waitOnScreen(window ?? Background.focusedWindowId(pid: app.pid))
        try await EventPoster.shared.run(validate: { try Self.validatePointer(points, app: app, window: window) }) { poster in
            try Self.deliver(action, poster: poster, target: .hid, windowId: nil)
        }
        return ActionOutcome(mode: .foreground, durationMs: elapsed())
    }

    /// Sends one batch to a background app's window through activation records, then restores the user's app (unless
    /// they switched apps meanwhile). Returns whether an effect showed within the probe interval.
    private func inBackground(_ app: AppRef, window target: CGWindowID, around points: [ScreenPoint] = [],
                              _ body: @escaping @Sendable (EventPoster) throws -> Void) async throws -> Bool {
        guard Background.window(target)?.onScreen == true else {
            throw DesktopError.destinationChanged("the observed window of \(app.name) is no longer on screen")
        }
        let probe = await EffectProbe.start(pid: app.pid, window: target, around: points)
        defer { probe.cancel() }
        let front = Apps.frontmost()
        let frontWindow = front.flatMap { Background.focusedWindowId(pid: $0.pid) }
        Background.activate(target: app.pid, targetWindow: target, front: front?.pid, frontWindow: frontWindow)
        var failure: Error?
        do {
            try await EventPoster.shared.run(validate: {
                guard Background.window(target)?.onScreen == true else {
                    throw DesktopError.destinationChanged("the observed window of \(app.name) closed before the input was sent")
                }
            }, body)
        } catch { failure = error }
        Background.restoreIfUnchanged(target: app.pid, targetWindow: target, front: front?.pid, frontWindow: frontWindow)
        if let failure { throw failure }
        return await probe.observed(withinMs: 350)
    }

    /// The window-server facts destination checks read; replaced in tests.
    struct WindowFacts: Sendable {
        var frontmostPid: @Sendable () -> pid_t? = { NSWorkspaceFront.pid() }
        var focusedWindow: @Sendable (pid_t) -> CGWindowID? = { Background.focusedWindowId(pid: $0) }
        var owner: @Sendable (CGWindowID) -> pid_t? = { Background.window($0)?.pid }
        var topWindow: @Sendable (CGPoint) -> (id: CGWindowID, pid: pid_t)? = { p in Background.topWindow(at: p).map { ($0.id, $0.pid) } }
    }

    /// The window under the first point must belong to the app (or to the process that owns its windows): a click must
    /// not land in another app that moved in front.
    static func validatePointer(_ points: [ScreenPoint], app: AppRef, window: CGWindowID?, facts: WindowFacts = WindowFacts()) throws {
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
    static func requireFocus(in window: CGWindowID, app: AppRef) throws {
        let appEl = AX.app(app.pid)
        guard let el = AX.element(appEl, kAXFocusedUIElementAttribute) else { return }
        let focusWindow = AX.element(el, kAXWindowAttribute).flatMap { AX.windowId($0) } ?? Background.focusedWindowId(pid: app.pid)
        if let focusWindow, focusWindow != window {
            throw DesktopError.destinationChanged("keyboard focus is in another window of \(app.name)")
        }
    }

    /// Keystrokes reach the frontmost app's key window: both must still be the observed ones.
    static func validateKeys(app: AppRef, window: CGWindowID?, facts: WindowFacts = WindowFacts()) throws {
        guard facts.frontmostPid() == app.pid else {
            throw DesktopError.destinationChanged("\(app.name) is no longer the frontmost app")
        }
        if let window, let focused = facts.focusedWindow(app.pid), focused != window {
            throw DesktopError.destinationChanged("keyboard focus moved to another window of \(app.name)")
        }
    }

    static func points(of action: PrimitiveAction) -> [ScreenPoint] {
        switch action {
        case .click(let p, _, _, _), .hover(let p, _), .scroll(let p, _, _): return [p]
        case .drag(let pts, _, _, _): return pts
        default: return []
        }
    }

    private static func deliver(_ action: PrimitiveAction, poster: EventPoster, target: EventPoster.Target, windowId: CGWindowID?) throws {
        switch action {
        case .click(let p, let button, let count, let mods):
            try poster.click(p, button: button, count: count, modifiers: Set(mods), target: target, windowId: windowId)
        case .drag(let points, let pacing, let button, let mods):
            try poster.drag(points, pacingMicros: pacing, button: button, modifiers: Set(mods), target: target, windowId: windowId)
        case .hover(let p, let dwell):
            try poster.move(p, target: target)
            if dwell > 0 { usleep(UInt32(dwell) * 1000) }
        case .scroll(let p, let dx, let dy):
            try poster.scroll(p, dx: dx, dy: dy, target: target)
        default:
            break
        }
    }

    private func keyboard(app: AppRef, preference: DeliveryPreference, window: UInt32?, start: DispatchTime,
                          _ body: @escaping @Sendable (EventPoster, EventPoster.Target) throws -> Void) async throws -> ActionOutcome {
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 }
        if Apps.isFrontmost(app.pid) {
            try await yieldToUser()
            await ensureKeyWindow(app.pid)
            try await EventPoster.shared.run(validate: { try Self.validateKeys(app: app, window: window) }) { try body($0, .hid) }
            return ActionOutcome(mode: .foreground, durationMs: elapsed())
        }
        if preference == .backgroundFirst, Background.isAvailable, trait(app.pid, "keys") != false,
           let observed = window ?? Background.focusedWindowId(pid: app.pid), Background.window(observed)?.onScreen == true {
            // Made key in the background, the window itself would take the keys its sheet is meant to get.
            let target = Background.sheet(of: observed, pid: app.pid)?.id ?? observed
            let seen = try await inBackground(app, window: target) { try body($0, .process(app.pid)) }
            setTrait(app.pid, "keys", seen)
            return ActionOutcome(mode: .background, durationMs: elapsed(), note: seen ? nil : "no effect of the background keystrokes seen yet",
                                 receipt: seen ? .applied : .uncertain)
        }
        try await yieldToUser()
        try live()
        try await activateKeepingWindow(app.pid)
        await Self.waitOnScreen(window ?? Background.focusedWindowId(pid: app.pid))
        await ensureKeyWindow(app.pid)
        try await EventPoster.shared.run(validate: { try Self.validateKeys(app: app, window: window) }) { try body($0, .hid) }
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

    // MARK: Experiments

    /// Diagnostic: presses a menu command in a background app via one delivery mode and logs each step.
    public func experimentalMenu(_ path: [String], app: AppRef, mode: String, delayMs: Int) async throws -> [String] {
        var log: [String] = []
        let pid = app.pid
        let appEl = AX.app(pid)
        func state(_ label: String) {
            let fw = AX.element(appEl, kAXFocusedWindowAttribute)
            log.append("\(label): frontmost=\(Apps.isFrontmost(pid)) focusedWindow=\(fw.flatMap { AX.windowId($0) }.map(String.init) ?? "nil") main=\(fw.flatMap { AX.boolValue(AX.attribute($0, kAXMainAttribute)) }.map(String.init) ?? "-")")
        }
        guard let (cmd, el) = MenuIndexer.find(path, in: menuIndex(pid: pid, refresh: true)) else { throw DesktopError.failed("menu not found") }
        log.append("item enabled (indexed)=\(cmd.enabled) now=\(AX.boolValue(AX.attribute(el, kAXEnabledAttribute)).map(String.init) ?? "nil")")
        state("before")
        let window = Background.focusedWindowId(pid: pid)
        let front = Apps.frontmost()
        let frontWindow = front.flatMap { Background.focusedWindowId(pid: $0.pid) }
        switch mode {
        case "bg":
            guard let window else { throw DesktopError.failed("no window") }
            Background.activate(target: pid, targetWindow: window, front: front?.pid, frontWindow: frontWindow)
        case "fg":
            try await Apps.activate(pid)
        case "open":
            try await Apps.activate(pid)
            let t = DispatchTime.now()
            let ok = try await Self.pressThroughOpenMenu(path, pid: pid)
            log.append("pressed through open menu: \(ok) in \(Double(DispatchTime.now().uptimeNanoseconds - t.uptimeNanoseconds) / 1e6) ms")
            state("after")
            return log
        default: break
        }
        state("after activation")
        if delayMs > 0 { try await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000) }
        state("after \(delayMs) ms")
        log.append("item enabled now=\(AX.boolValue(AX.attribute(el, kAXEnabledAttribute)).map(String.init) ?? "nil")")
        log.append("press -> \(AX.perform(el, kAXPressAction).rawValue)")
        if mode == "bg", let window { Background.restore(target: pid, targetWindow: window, front: front?.pid, frontWindow: frontWindow) }
        state("after press")
        return log
    }

    public static var refreshPacingMicros: Int { EventPoster.refreshPacingMicros }

    /// Delivery experiment: drag through `points` via a specific event path while the app is frontmost.
    public func experimentalDrag(_ points: [ScreenPoint], pacingMicros: Int, path: String, app: AppRef) async throws {
        try await Apps.activate(app.pid)
        let target: EventPoster.Target
        switch path {
        case "session": target = .session
        case "pid": target = .process(app.pid)
        case "cgpid": target = .process(app.pid)
        default: target = .hid
        }
        try await EventPoster.shared.run(signal: nil) { poster in
            try poster.drag(points, pacingMicros: pacingMicros, button: .left, modifiers: [], target: target, windowId: nil)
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

    /// Inserts text at the caret of the focused AppKit text element (exact: no autocorrect, works in the background).
    private func insertViaAccessibility(_ text: String, app: AppRef) -> Insertion {
        guard let el = AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute),
              let role = AX.string(el, kAXRoleAttribute),
              ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role),
              AX.isSettable(el, kAXSelectedTextAttribute) else { return .unavailable }
        let before = AX.string(el, kAXValueAttribute) ?? ""
        let selection = Self.selectedRange(el)
        guard AX.set(el, kAXSelectedTextAttribute, text as CFString) == .success else { return .unavailable }
        let after = AX.string(el, kAXValueAttribute) ?? ""
        return Self.insertionResult(before: before, selection: selection, inserted: text, after: after)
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
        // A floating panel (an inspector, the Colors or Fonts panel) takes keys without being the main window, and it hides
        // while its app is inactive: the re-activation detour would hide it and send the keys elsewhere.
        if let sub = AX.string(focused, kAXSubroleAttribute), sub == "AXFloatingWindow" || sub == "AXSystemFloatingWindow" { return }
        // Only when the element that should receive the keys lives in that other window: re-activating the app while
        // an in-place editor in the main window has focus would close the editor and send the keys to the canvas.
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

    /// Holds foreground input back until the person at the Mac has paused using the mouse and keyboard.
    func yieldToUser() async throws {
        guard await UserPresence.waitUntilIdle() else {
            throw DesktopError.userBusy("the mouse or keyboard stayed in use for \(Int(UserPresence.maxWait)) s, so no foreground input was sent")
        }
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
        func closeMenus() {
            if OperationContext.current?.signal.isRevoked == true { return }
            driver.close(openedMenus)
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
                closeMenus()
                throw DesktopError.failed("menu item not found: \(title)")
            }
            if i == path.count - 1 {
                guard driver.isEnabled(item) else {
                    closeMenus()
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
                closeMenus()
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
        let (el, _, range) = try textRange(h, app: app, text: text)
        var cf = CFRange(location: range.location, length: range.length)
        guard let axRange = AXValueCreate(.cfRange, &cf) else { throw DesktopError.failed("could not build the range") }
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, "AXAttributedStringForRange" as CFString, axRange, &out) == .success,
              let attributed = out as? NSAttributedString, attributed.length > 0 else {
            throw DesktopError.unsupported("the app does not expose text attributes through accessibility")
        }
        var style = TextStyle(bold: true, italic: true, underline: true, strikethrough: true)
        var runs = 0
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
            if runs == 0 {
                style.fontName = name
                style.size = size
            }
            runs += 1
        }
        return runs == 0 ? TextStyle() : style
    }

    private func focusedSecureField(_ app: AppRef) -> Bool? {
        guard let el = AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute) else { return nil }
        return AX.string(el, kAXSubroleAttribute) == "AXSecureTextField" || AX.string(el, kAXRoleAttribute) == "AXSecureTextField"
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
    /// Closes opened menus, innermost last in `menus`.
    func close(_ menus: [Item])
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
    /// The accessibility cancel, then Escape presses to make certain (only while the app is frontmost).
    func close(_ menus: [AXUIElement]) {
        for m in menus.reversed() { AX.perform(m, kAXCancelAction) }
        guard !menus.isEmpty, Apps.isFrontmost(pid) else { return }
        let src = CGEventSource(stateID: .privateState)
        for _ in menus {
            for down in [true, false] { CGEvent(keyboardEventSource: src, virtualKey: 53, keyDown: down)?.post(tap: .cghidEventTap) }
            usleep(20_000)
        }
    }
}
