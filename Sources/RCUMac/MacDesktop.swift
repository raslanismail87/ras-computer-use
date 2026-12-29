import AppKit
@preconcurrency import ApplicationServices
import RCUCore

struct ViewState: Sendable {
    let scene: Scene
    let picture: Picture?
    let view: LiveView
    let catalog: Catalog
    let titles: [String]
    let commands: [MenuCommand]
    let focus: Control?
    let windowChoices: [CGWindowID]
    let detail: ScreenRect?

    func text(for app: AppRef) -> String {
        var header = app.name + " · " + (picture == nil ? "no window" : "\(view.width)×\(view.height)")
        if let surface = scene.surface {
            header += " · w\(surface.id)"
            if surface.dialog { header += " dialog" }
            if surface.floating { header += " menu" }
            if detail != nil { header += " zoom" }
        }
        if let p = Hand.cursor().flatMap(view.pixel) { header += " · cursor [\(Int(p.x)),\(Int(p.y))]" }
        if let focus, focus.text { header += " · \(focus.role.dropFirst(2)) focused" }
        var lines = [header]
        func clean(_ s: String) -> String { s.split(whereSeparator: \.isNewline).joined(separator: " ") }
        if !windowChoices.isEmpty {
            let other = windowChoices.compactMap { id -> String? in
                guard let window = scene.windows[id] else { return nil }
                let name = AX.string(window, kAXTitleAttribute) ?? ""
                return "w\(id) " + clean(String(name.prefix(72)))
            }
            lines.append("Windows · " + other.joined(separator: "  "))
        }
        if !titles.isEmpty {
            lines.append("Menu · " + titles.enumerated().map { "\($0.offset+1) " + clean($0.element) }.joined(separator: "  "))
        }
        if !commands.isEmpty {
            for (i, cmd) in commands.enumerated() {
                let key = cmd.shortcut.map { " [\($0)]" } ?? ""
                lines.append("\(i+1) " + clean(cmd.path.dropFirst().joined(separator: " › ")) + key +
                             (cmd.checked ? " ✓" : "") + (cmd.enabled && !cmd.alternate ? "" : " (unavailable)"))
            }
        }
        if !catalog.items.isEmpty {
            let entries = catalog.items.enumerated().compactMap { i, anchor -> String? in
                let l = anchor.landmark
                guard let p = view.pixel(l.frame.center) else { return nil }
                let state = l.state.map { "=" + clean(String($0.prefix(42))) } ?? ""
                let focusMark = anchor.control?.same(focus) == true ? "*" : ""
                return "@\(i+1)\(focusMark) \(l.role) \(clean(l.name))\(state) [\(Int(p.x)),\(Int(p.y))]"
            }
            lines.append(entries.joined(separator: "\n"))
        }
        if !catalog.hints.isEmpty {
            lines.append("Check visually · " + catalog.hints.joined(separator: "  ·  "))
        }
        if catalog.partial { lines.append("Partial control list. The picture may show more.") }
        return lines.joined(separator: "\n")
    }
}

package actor MacDesktop: DesktopIO {
    private var app: AppRef?
    private var watch: Watch?
    private var camera: Camera?
    private var shown: ViewState?
    private var editor: Control?
    private var lastInput: Double?
    private var lastCapture: Double?
    private var expected: Surface?
    private var menuIndex: [MenuCommand]?
    private var transition = false
    private var pendingSettle: (mark: UInt64, keyboard: Bool)?
    private var latestAction: Double?

    package init() {}

    package func begin(_ name: String?, stop: OperationSignal) async throws {
        guard CGPreflightScreenCaptureAccess(), CGPreflightPostEventAccess(), AXIsProcessTrusted() else {
            throw DesktopError.permissionMissing("Screen Recording and Accessibility are required")
        }
        try Watch.requireIdle()
        let input = Watch(stop: stop)
        watch = input
        try await input.start()
        try Watch.requireIdle()
        let app = try await Apps.acquire(name, events: input.events)
        self.app = app
        try OperationContext.checkLive()
        DispatchQueue.global(qos: .userInitiated).async { input.observe(app.pid) }
        if let running = NSRunningApplication(processIdentifier: app.pid), !running.isFinishedLaunching {
            guard try await input.events.until(ms: 6000, { running.isFinishedLaunching ? true : nil }) == true else {
                throw DesktopError.appNotReady("still launching")
            }
        }
    }

    package func end() async {
        watch?.finish()
        watch = nil
        camera?.close()
        camera = nil
        app = nil
        shown = nil
        expected = nil
        editor = nil
        menuIndex = nil
        lastCapture = nil
        lastInput = nil
        latestAction = nil
        pendingSettle = nil
        transition = false
    }

    private func image(_ surface: Surface, _ watch: Watch, detail: ScreenRect?, refresh: Bool) async throws -> Picture {
        if camera?.window != surface || camera?.detail != detail || camera?.active != true {
            camera?.close()
            lastCapture = nil
            camera = try await Camera.start(surface, lifetime: watch.stop, detail: detail)
        }
        guard let camera else { throw DesktopError.failed("no camera") }
        let fresh = lastCapture.map { refresh || (camera.time <= $0 && lastInput == nil) } ?? false
        let shot = try await camera.sample(since: lastInput, fresh: fresh)
        lastCapture = camera.time
        return shot
    }

    static func menu(_ title: String, pid: pid_t) throws -> MenuIndexer.Index {
        let index = MenuIndexer.buildMenus(pid: pid, onlyTopTitles: [MenuIndexer.normalize(title)], maxItems: 512)
        guard index.complete, !index.commands.isEmpty, index.commands.count < 512,
              index.commands.allSatisfy({ $0.path.first == title }) else {
            throw DesktopError.refused("menu unavailable or incomplete")
        }
        return index
    }

    package func inspect(_ turn: Turn) async throws -> Observation {
        guard let app, let watch else { throw DesktopError.refused("no active window") }
        if let id = turn.window {
            guard let shown, shown.windowChoices.contains(id) else { throw DesktopError.refused("window not offered") }
            let scene = try Scene.read(app.pid)
            guard scene.surface == shown.scene.surface, let prior = shown.scene.windows[id],
                  scene.windows[id].map({ CFEqual($0, prior) }) == true else { throw DesktopError.destinationChanged("window changed") }
            try scene.raise(id, pid: app.pid)
            try hand().finishAccessibilityEvent()
            guard try await watch.events.until(ms: 700, { (try? Scene.read(app.pid).surface?.logical) == id ? true : nil }) == true else {
                throw DesktopError.failed("window activation unconfirmed")
            }
        }
        var wait = Transition(turn.wait, previous: shown)
        var refresh = wait != nil
        if let pendingSettle, wait == nil {
            try await watch.events.settle(since: pendingSettle.mark, keyboard: pendingSettle.keyboard)
            refresh = watch.events.transition(since: pendingSettle.mark)
        }
        pendingSettle = nil
        let began = Clock.now
        let limit = max(began, wait?.deadline ?? began) + 0.8
        var zoomFailure: String?
        var settled = false
        while true {
            try OperationContext.checkLive()
            let mark = watch.events.mark
            do {
                let scene = try Scene.read(app.pid)
                let focus = try Control.focus(app.pid)
                let frames = wait?.condition == .regionChange ? camera?.frames : nil
                let frameMark = frames?.mark
                let currentPicture = frames == nil ? nil : camera?.snapshot(after: lastCapture ?? 0)?.picture
                switch wait?.probe(scene, focus: focus, picture: currentPicture) {
                case .poll(let ms):
                    if let frames, let frameMark { await frames.wait(after: frameMark, ms: ms) }
                    else { await watch.events.wait(after: mark, ms: ms) }
                    continue
                case .settle(let ms):
                    try await watch.events.quiet(since: mark, firstMs: min(24, ms), maxMs: ms)
                    continue
                case .capture, nil: break
                }
                let titles = MenuIndexer.topLevelTitles(pid: app.pid)
                var commands = [MenuCommand]()
                if let index = turn.menu {
                    guard scene.surface == shown?.scene.surface, titles == shown?.titles,
                          index > 0, index <= titles.count else { throw DesktopError.refused("menu list changed") }
                    commands = try Self.menu(titles[index-1], pid: app.pid).commands
                }
                var detail: ScreenRect?
                var raw: Picture?
                var display: Picture?
                var catalog = Catalog()
                if let surface = scene.surface {
                    if let p = turn.zoom, zoomFailure == nil {
                        guard let shown, shown.scene.surface == surface else { throw DesktopError.refused("zoom target changed") }
                        detail = try shown.view.detail(at: p, window: surface.rect)
                    } else if turn.keepZoom, zoomFailure == nil, shown?.scene.surface == surface {
                        if let prior = shown?.detail, let focus, focus.text,
                           !focus.isSameElement(as: shown?.focus), focus.frame?.intersection(prior) == nil {
                            zoomFailure = "focus moved outside the close-up"
                        } else {
                            detail = shown?.detail
                        }
                    }
                    let bounds = detail ?? surface.rect
                    let scanView = LiveView(bounds: bounds, width: 1, height: 1)
                    async let controls = Catalog.read(scene, view: scanView, find: turn.find)
                    do {
                        raw = try await image(surface, watch, detail: detail, refresh: refresh)
                    } catch DesktopError.unsupported(let why) where detail != nil {
                        zoomFailure = why
                        continue
                    }
                    display = try raw?.display(detail: detail)
                    catalog = await controls
                    if let query = turn.find, let raw {
                        let found = catalog
                        catalog.partial = true
                        catalog = (try? await Deadline.raceThrowing(nanoseconds: 500_000_000, timeoutError: DesktopError.timeout("local text recognition")) {
                            var list = found
                            try list.addWords(raw, matching: query, in: scene)
                            return list
                        }) ?? catalog
                    }
                    try surface.check()
                    guard try focus.matches(Control.focus(app.pid)) else {
                        throw DesktopError.destinationChanged("focus changed during capture")
                    }
                    if wait == nil, !turn.actions.isEmpty, !settled, watch.events.transition(since: mark), Clock.now < limit {
                        settled = true
                        refresh = true
                        try await watch.events.settle(since: mark, keyboard: false)
                        continue
                    }
                } else {
                    camera?.close()
                    camera = nil
                    if (transition && Clock.now < limit) || (shown == nil && Clock.now - began < 0.23) { throw DesktopError.appNotReady("waiting for new window") }
                }
                let view = display?.view ?? LiveView(bounds: ScreenRect(x: 0,y: 0,width: 0,height: 0), width: 0, height: 0)
                catalog.items.removeAll { view.pixel($0.landmark.frame.center) == nil }
                let blocked = scene.surface?.dialog == true || scene.surface?.floating == true
                let windows = blocked ? [] : scene.stack.filter { $0.pid == app.pid && $0.layer == 0 && $0.bounds.height > 64 && $0.bounds.width > 64 && $0.id != scene.surface?.logical &&
                    scene.windows[$0.id] != nil }.prefix(12).map(\.id)
                let state = ViewState(scene: scene, picture: raw, view: view, catalog: catalog, titles: titles,
                                      commands: commands, focus: focus, windowChoices: windows, detail: detail)
                var text = state.text(for: app)
                if let wait {
                    text += "\n" + wait.report(scene, focus: focus, picture: raw)
                }
                if let zoomFailure { text += "\nFull window · " + zoomFailure }
                if !turn.actions.isEmpty, scene.surface == shown?.scene.surface,
                   let prior = shown?.picture, let change = raw?.change(from: prior, in: view) {
                    text += "\n" + change
                }
                let result = try Observation(text, image: display?.jpeg(), view: view,
                                             controls: catalog.items.map(\.landmark), commands: commands)
                try OperationContext.checkLive()
                shown = state
                expected = scene.surface
                editor = focus?.text == true && focus?.frame?.intersection(view.bounds) != nil ? focus : nil
                lastInput = nil
                transition = false
                menuIndex = nil
                return result
            } catch let error as DesktopError {
                guard Clock.now < limit, Apps.isFrontmost(app.pid) else { throw error }
                switch error {
                case .destinationChanged, .appNotReady, .failed: break
                default: throw error
                }
                refresh = true
                await watch.events.wait(after: mark, ms: 65)
            }
        }
    }

    private func hand() throws -> Hand {
        guard let watch, let app, let signal = OperationContext.current?.signal else { throw DesktopError.refused("no lease") }
        return try Hand(signal: signal, authorize: {
            try watch.stop.check()
            guard watch.healthy else {
                watch.stop.revoke("input monitoring lost", interruption: .monitorLost)
                throw DesktopError.cancelled("input monitoring lost")
            }
            guard Apps.frontmostPid() == app.pid else {
                signal.revoke("window focus lost")
                throw DesktopError.cancelled("window focus lost")
            }
        })
    }

    package func admit(_ actions: [Action]) throws {
        guard let shown else { throw DesktopError.refused("missing observation") }
        for action in actions {
            if case .key(let combo) = action, KeyMap.shared.stroke(for: combo) == nil {
                throw DesktopError.unsupported("key unavailable on current keyboard layout")
            }
            if case .drag(let path, _, _, let duration, _) = action {
                let points = try path.map { t in
                    switch t {
                    case .point(let p): return try shown.view.screen(p)
                    case .name(let name): return shown.catalog.items[try Landmark.resolve(name, in: shown.catalog.items.map(\.landmark))].center
                    }
                }
                guard let start = points.first else { throw DesktopError.refused("missing start") }
                _ = try Motion.drag(points, durationMs: duration, hz: Hand.refresh(at: start))
            }
        }
    }
}

extension MacDesktop {
    package func perform(_ action: Action, next: Action?, allow: Set<RiskClass>) async throws -> String {
        let hand: Hand
        do { hand = try self.hand() }
        catch { throw ActionFailure(error, stage: .untouched) }
        defer {
            if let time = hand.sentAt {
                lastInput = time
                latestAction = time
            }
        }
        do {
            return try await dispatch(action, next: next, allow: allow, hand: hand)
        } catch {
            throw ActionFailure(error, stage: hand.stage)
        }
    }

    private func dispatch(_ action: Action, next: Action?, allow: Set<RiskClass>, hand: Hand) async throws -> String {
        guard let app, let watch, let shown else { throw DesktopError.refused("no visible frame") }
        let scene = try Scene.read(app.pid)
        guard scene.surface == expected else { throw DesktopError.destinationChanged("the active surface changed") }
        let surface = scene.surface
        let isDialog = surface?.dialog == true
        let focus = try Control.focus(app.pid)
        let context = isDialog ? Catalog.read(scene, view: shown.view, find: nil) : Catalog()
        let dialog = isDialog ? context.dialogText.joined(separator: " ") : nil
        let mark = watch.events.mark
        var receipt: String
        var keyboard = false
        if isDialog { try await pace(TaskEngine.confirmPacingMs) }
        switch action {
        case .key(let combo):
            keyboard = true
            guard focus?.secure != true else { throw DesktopError.refused("secure field") }
            if surface == nil, !combo.modifiers.contains(.command) { throw DesktopError.refused("no focused window") }
            let commands: [MenuCommand]
            if combo.modifiers.contains(.command) || combo.modifiers.contains(.control) {
                if menuIndex == nil { menuIndex = MenuIndexer.build(pid: app.pid).commands }
                commands = menuIndex ?? []
            } else { commands = [] }
            let key = SafetyGate.canonical(combo)
            let names = ["return", "space"].contains(key.key) && focus?.interactive == true && focus?.text == false
                ? (focus?.names ?? []) : []
            try SafetyGate.require(SafetyGate.risks(app: app, names: names, key: key, commands: commands, dialog: dialog,
                                                    buttons: context.buttons, multiline: focus?.role == "AXTextArea"), allow: allow)
            if TaskEngine.isDocumentCommand(key, commands: commands, headings: shown.titles) {
                try await pace(TaskEngine.commandPacingMs)
            }
            if key.editsFocusedText { _ = try Editor(expected: editor, scene: scene) }
            let check: Hand.Guard = {
                guard try Scene.read(app.pid).surface == scene.surface, try focus.matches(Control.focus(app.pid)) else {
                    throw DesktopError.destinationChanged("keyboard destination changed")
                }
            }
            let existing = action.createsDocument ? Set(Windows.known(app.pid).map(\.id)) : []
            try await hand.key(combo, check: check)
            hand.record(.sent)
            if action.createsDocument && next?.wantsEditor == true {
                try await followNewEditor(previous: scene, existing: existing, app: app, pulse: watch.events)
                return "new editor focused"
            }
            receipt = "key sent"
        case .choose(let number):
            keyboard = true
            guard !isDialog, surface?.floating != true, focus?.secure != true else { throw DesktopError.refused("menu blocked") }
            let item = shown.commands[number-1]
            guard let title = item.path.first else { throw DesktopError.refused("menu path unavailable") }
            let combo = item.shortcut.flatMap(KeyCombo.init(parsing:))
            try SafetyGate.require(SafetyGate.risks(app: app, key: combo, path: item.path), allow: allow)
            if combo?.editsFocusedText == true {
                _ = try Editor(expected: editor, scene: scene)
            }
            if shown.titles.prefix(2).contains(title) { try await pace(TaskEngine.commandPacingMs) }
            let idx = try Self.menu(title, pid: app.pid)
            guard idx.commands.filter({ $0.path == item.path }) == [item], let el = idx.items[MenuIndexer.key(item.path)],
                  AX.boolValue(AX.attribute(el, kAXEnabledAttribute)) == true,
                  try Scene.read(app.pid).surface == surface, try focus.matches(Control.focus(app.pid)) else {
                throw DesktopError.destinationChanged("ambiguous or changed menu item")
            }
            try OperationContext.checkLive()
            hand.record(.menu)
            let status = AX.perform(el, kAXPressAction)
            try hand.finishAccessibilityEvent()
            guard status == .success else { throw DesktopError.failed("menu result uncertain") }
            hand.record(.sent)
            receipt = "menu sent"
        case .type(let text):
            try SafetyGate.require(SafetyGate.risks(app: app), allow: allow)
            receipt = try await Editor(expected: editor, scene: scene).write(text, replacing: false, hand: hand, events: watch.events)
            return receipt
        default:
            guard let camera, let surface, surface == shown.scene.surface, camera.window == surface else {
                throw DesktopError.destinationChanged("gesture belongs to a different picture")
            }
            let gesture = try Gesture(action: action, shown: shown, surface: surface)
            let target = gesture.start.control
            if case .fill = action, target?.text != true { throw DesktopError.refused("fill requires an editable field") }
            if case .move = action {} else if case .scroll = action {} else {
                let names = gesture.start.words + (gesture.end?.words ?? [])
                try SafetyGate.require(SafetyGate.risks(app: app, names: names, dialog: dialog), allow: allow)
            }
            receipt = try await gesture.perform(hand, shown: shown, camera: camera) { words in
                try SafetyGate.require(SafetyGate.risks(app: app, names: words, dialog: dialog), allow: allow)
            }

            switch action {
            case .click(_, .left, _, let modifiers):
                editor = modifiers.isEmpty && target?.text == true ? target : nil
            case .click, .drag: editor = nil
            default: break
            }
            if case .fill(_, let text) = action {
                guard let target, try await watch.events.until(ms: 600, {
                    try target.same(Control.focus(app.pid)) ? true : nil
                }) == true else { throw DesktopError.destinationChanged("clicked field did not take focus") }
                editor = target
                receipt = try await Editor(expected: target, scene: scene).write(text, replacing: true, hand: hand, events: watch.events)
                return receipt
            }
            hand.record(.sent)
            if let target, let value = target.selected, case .click = action {
                if let new = try await watch.events.until(ms: 160, { () -> String? in
                    guard let next = try? target.refresh(), let changed = next.selected, changed != value else { return nil }
                    return changed
                }) {
                    receipt = "control changed to " + String(new.prefix(40))
                }
            }
        }
        if action.createsDocument {
            transition = true
        }
        if case .key(let key) = action, key.key == "tab" {
            editor = nil
        }
        if case .key(let key) = action, key.key == "tab", key.modifiers.allSatisfy({ $0 == .shift }),
           next?.requiresTextFocus(commands: shown.commands) == true {
            guard let nextField = try await watch.events.until(ms: 500, { () -> Control? in
                guard let f = try Control.focus(app.pid), f.text, f.enabled, !f.isSameElement(as: focus),
                      f.belongs(to: scene), f.frame?.intersection(shown.view.bounds) != nil else { return nil }
                return f
            }) else { throw DesktopError.destinationChanged("Tab did not reach a different text field") }
            editor = nextField
            return "next field focused"
        }
        if next == nil {
            pendingSettle = (mark, keyboard)
        } else if keyboard || next?.targets.isEmpty == true {
            try await watch.events.quiet(since: mark, firstMs: keyboard ? 100 : 48)
        }
        return receipt
    }


    private func pace(_ gap: Int) async throws {
        if let lastInput = latestAction {
            let remaining = Double(gap)/1000 - (Clock.now-lastInput)
            if remaining > 0 { try await Task.sleep(for: .seconds(remaining)) }
        }
        try OperationContext.checkLive()
    }

    private func followNewEditor(previous: Scene, existing: Set<UInt32>, app: AppRef, pulse: Pulse) async throws {
        guard let binding = try await pulse.until(ms: 1600, { () -> (Surface, Control)? in
            guard let live = try? Scene.read(app.pid), let surface = live.surface, !surface.dialog, !surface.floating,
                  surface.id != previous.surface?.id, !existing.contains(surface.logical), live.windowIDs.subtracting(previous.windowIDs).contains(surface.logical),
                  !previous.stack.contains(where: { $0.id == surface.id }), let root = live.root,
                  AX.string(root, kAXDocumentAttribute)?.isEmpty != false,
                  let field = try? Control.focus(app.pid), field.text, field.value == "",
                  field.belongs(to: live), let ax = AX.frame(root),
                  abs(ax.x - surface.bounds.minX) <= 1, abs(ax.y - surface.bounds.minY) <= 1,
                  abs(ax.width - surface.bounds.width) <= 1, abs(ax.height - surface.bounds.height) <= 1 else { return nil }
            let candidates = live.stack.filter { $0.pid == app.pid && $0.layer == 0 && !existing.contains($0.id)
                && $0.bounds.width > 80 && $0.bounds.height > 80 }
            guard candidates.count == 1, candidates.first?.id == surface.id else { return nil }
            return (surface, field)
        }) else { throw DesktopError.destinationChanged("no unique new empty editor. Inspect the next frame.") }
        guard let stable = try await pulse.until(ms: 800, { () -> Surface? in
            guard let scene = try? Scene.read(app.pid), let now = scene.surface,
                  now.id == binding.0.id, !now.dialog, !now.floating,
                  binding.1.same(try Control.focus(app.pid)), binding.1.value == "",
                  binding.1.belongs(to: scene) else { return nil }
            return now
        }) else { throw DesktopError.destinationChanged("new editor changed before it became ready") }
        expected = stable
        editor = binding.1
    }
}
