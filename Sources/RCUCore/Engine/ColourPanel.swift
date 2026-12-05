import Foundation

/// Sets an AppKit colour well, whose value cannot be written, through the Colors panel every AppKit app shares: the well's
/// popover opens the panel, its sliders in RGB mode take an exact hex colour, and the well shows the result.
enum ColourPanel {
    static let showColours = ["show colors", "farben einblenden", "afficher les couleurs", "mostrar colores", "mostra colori",
                              "kleuren tonen", "показать цвета", "カラーを表示", "显示颜色", "إظهار الألوان"]
    static let sliders = ["color sliders", "farbregler", "curseurs de couleur", "controles deslizantes de color", "cursori colore",
                          "kleurschuifregelaars", "ползунки цвета", "カラースライダ", "颜色滑块", "منزلقات الألوان"]

    /// The panel's window: the one holding its opacity slider (AppKit's identifier, present in every pane).
    static func panelWindow(_ s: Snapshot) -> String? {
        s.elements.first { $0.identifier == "opacity" && $0.role == "AXSlider" }?.windowRef
    }

    static func field(_ id: String, _ s: Snapshot) -> UIElement? {
        guard let w = panelWindow(s) else { return nil }
        return s.elements.first { $0.windowRef == w && $0.role == "AXTextField" && $0.identifier == id }
    }

    static func named(_ words: [String], in s: Snapshot, window: String? = nil) -> UIElement? {
        s.elements.first { el in
            el.role == "AXButton" && (window == nil || el.windowRef == window)
                && (el.label.map { l in words.contains { Resolver.fold(l).hasPrefix($0) } } ?? false)
        }
    }

    /// "rgb 1 0 0 1" → components 0–255 (nil for "Klare Farbe" and other names).
    static func components(_ value: String?) -> (r: Int, g: Int, b: Int, a: Double)? {
        guard let parts = value?.split(separator: " "), parts.count >= 4, parts[0] == "rgb",
              let r = Double(parts[1]), let g = Double(parts[2]), let b = Double(parts[3]), let a = Double(parts[4...].first ?? "1") else { return nil }
        return (Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()), a)
    }

    static func set(well: UIElement, to rgb: (r: Int, g: Int, b: Int), engine: TaskEngine, run: TaskEngine.Run) async throws -> DeliveryMode {
        let desktop = engine.desktop, app = run.app
        let fingerprint = run.snapshot.map { Resolver.fingerprint(of: well, in: $0) }
        let waits = engine.waits
        func snap() async throws -> Snapshot { try await desktop.snapshot(app, options: SnapshotOptions()) }
        // The panel is a window of its own beside the well's, so every window is read: at once, then whenever the app
        // reports a change.
        func until<T>(_ ms: Double, _ find: (Snapshot) -> T?) async throws -> (T, Snapshot)? {
            try await waits.until(app, timeoutMs: ms, find)
        }
        func act(_ a: PrimitiveAction, _ s: Snapshot, in window: String?, _ pref: DeliveryPreference = .backgroundFirst) async throws {
            _ = try await desktop.perform(a, on: app, preference: pref, window: window.flatMap { s.window($0)?.windowId })
        }

        /// Opens the panel from the well (through its popover's "Show Colors…" where there is one). `stale` is a panel window
        /// accessibility lists although it is off screen: it does not count as open.
        func open(stale: UInt32? = nil) async throws -> Snapshot {
            func shown(_ s: Snapshot) -> String? {
                guard let p = panelWindow(s), stale == nil || s.window(p)?.windowId != stale else { return nil }
                return p
            }
            let s = try await snap()
            guard let w = fingerprint.flatMap({ Resolver.find($0, in: s) }) ?? s.elements.first(where: { $0.ref == well.ref && $0.role == "AXColorWell" }) else {
                throw DesktopError.failed("the colour well is gone")
            }
            try await act(.press(ElementHandle(snapshotId: s.id, ref: w.ref)), s, in: w.windowRef)
            guard let (_, s1) = try await until(2000, { s in named(showColours, in: s).map(\.ref) ?? shown(s) }) else {
                throw DesktopError.failed("the colour well opened neither a popover nor the Colors panel")
            }
            if let show = named(showColours, in: s1) {
                try await act(.press(ElementHandle(snapshotId: s1.id, ref: show.ref)), s1, in: show.windowRef)
                guard let (_, s2) = try await until(2000, { shown($0) }) else { throw DesktopError.failed("the Colors panel did not open") }
                return s2
            }
            return s1
        }

        /// The panel in RGB slider mode, which carries the hex field.
        func rgbMode(_ start: Snapshot) async throws -> Snapshot {
            var current = start
            guard let panel = panelWindow(current) else { throw DesktopError.failed("the Colors panel did not open") }
            if field("hex", current) == nil {
                let toolbar = current.elements.filter { $0.windowRef == panel && $0.role == "AXButton" && $0.subrole == nil && $0.frame != nil }
                let row = toolbar.min { $0.frame!.y < $1.frame!.y }.map { top in toolbar.filter { abs($0.frame!.y - top.frame!.y) < 4 }.sorted { $0.frame!.x < $1.frame!.x } } ?? []
                if let button = named(sliders, in: current, window: panel) ?? (row.count >= 5 ? row[1] : nil) {
                    try await act(.press(ElementHandle(snapshotId: current.id, ref: button.ref)), current, in: panel)
                    if let (_, s) = try await until(1500, { s in s.elements.first { $0.windowRef == panel && $0.role == "AXPopUpButton" } }) {
                        current = s
                    } else {
                        current = try await snap()
                    }
                }
                if field("hex", current) == nil, let mode = current.elements.first(where: { $0.windowRef == panel && $0.role == "AXPopUpButton" }) {
                    try await act(.setValue(ElementHandle(snapshotId: current.id, ref: mode.ref), "RGB"), current, in: panel)
                }
                guard let (_, s) = try await until(1500, { field("hex", $0) }) else { throw DesktopError.failed("the Colors panel shows no hex field") }
                current = s
            }
            return current
        }

        /// Real input into a panel field, only once it verifiably has focus: the panel acts on typed input, not value writes.
        func enter(_ id: String, _ text: String) async throws {
            let s = try await snap()
            guard let f = field(id, s), let frame = f.frame else { throw DesktopError.failed("the Colors panel has no \(id) field") }
            try await act(.click(frame.center), s, in: f.windowRef, .foreground)
            guard let (_, now) = try await until(1000, { s in TaskEngine.focusedElement(s).flatMap { $0.identifier == id ? $0 : nil } }) else {
                throw DesktopError.failed("the Colors panel's \(id) field did not take keyboard focus, so nothing was typed")
            }
            let window = field(id, now)?.windowRef
            try await act(.key(KeyCombo(key: "a", modifiers: [.command])), now, in: window, .foreground)
            try await act(.type(text), now, in: window, .foreground)
            try await act(.key(KeyCombo(key: "return")), now, in: window, .foreground)
        }

        // The panel hides whenever its app is not active (and applies colours to the active app's selection): this one
        // operation needs the app in front; the run restores the previous front app when it ends.
        if await desktop.frontmostApp()?.pid != app.pid {
            try await desktop.activate(app)
            await waits.listen(app)
            let start = DispatchTime.now()
            while await desktop.frontmostApp()?.pid != app.pid, WaitHub.ms(since: start) < 1500 {
                await waits.wake(app, after: waits.events(app), withinMs: 20)
                try OperationContext.checkLive()
            }
        }
        var current = try await snap()
        var stale: UInt32?
        for attempt in 0..<2 {
            do {
                if panelWindow(current) == nil || attempt > 0 { current = try await open(stale: stale) }
                current = try await rgbMode(current)
                if let opacity = field("opacity", current), !(opacity.value ?? "").hasPrefix("100") { try await enter("opacity", "100") }
                try await enter("hex", String(format: "%02X%02X%02X", rgb.r, rgb.g, rgb.b))
                break
            } catch DesktopError.destinationChanged where attempt == 0 {
                // Accessibility listed a panel that is not on screen: open it again from the well.
                stale = panelWindow(current).flatMap { current.window($0)?.windowId }
                current = try await snap()
            }
        }

        // The well must show the colour, fully opaque.
        let shown = try await until(1500, { s -> Bool? in
            let w = fingerprint.flatMap { Resolver.find($0, in: s) } ?? s.elements.first { $0.ref == well.ref }
            guard let c = components(w?.value), ColourSample.matches((c.r, c.g, c.b), rgb, tolerance: 3), c.a > 0.99 else { return nil }
            return true
        })
        run.stale = true
        guard shown != nil else {
            let now = try await snap()
            let w = fingerprint.flatMap { Resolver.find($0, in: now) }
            throw DesktopError.failed("the colour well shows \(w?.value ?? "nothing") after setting \(ColourSample.hex(rgb))")
        }
        return .foreground
    }
}
