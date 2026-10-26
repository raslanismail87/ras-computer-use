import Foundation
import RCUCore
import RCUPaint

/// Painting-app operations, each tried first as a generic UI recipe in the plan language (common conventions of
/// painting apps, verified by its own expectations) and then as a goal planned by the engine. State that is already
/// in place (colour, size, layer) is not set again.
public final class CanvasOps: @unchecked Sendable {
    let engine: TaskEngine
    let desktop: DesktopIO
    public private(set) var app: AppRef
    public private(set) var color: SRGB8?
    public private(set) var size: Double?
    public private(set) var layer: String?
    /// All layer names top first, once a full scan has seen them (lets one scroll reach any row).
    private(set) var layerOrder: [String] = []
    public var log: (@Sendable (String) -> Void)?

    public init(engine: TaskEngine, desktop: DesktopIO, app: AppRef) {
        self.engine = engine
        self.desktop = desktop
        self.app = app
    }

    // MARK: Running recipes and goals

    /// Runs a plan-language recipe with parameters; true when every step and its expectations held.
    func recipe(_ text: String, _ params: [String: String] = [:]) async -> Bool {
        guard var program = try? PlanDSL.parse(text) else { return false }
        program.params = params
        let start = DispatchTime.now()
        let trace = ProcessInfo.processInfo.environment["RCU_DEBUG_RECIPES"] != nil ? log : nil
        let r = await engine.run(program: program, request: GoalRequest(app: app.bundleId ?? app.name, goal: program.template ?? "canvas",
                                                                        delivery: .foreground, restoreFocus: false)) { message in
            trace?(String(format: "  %6.0f ms  %@", Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6, message))
        }
        log?("recipe \(program.template ?? "") → \(r.status.rawValue): \(r.summary)")
        if let trace {
            trace(String(format: "  total %.0f ms: observe %.0f, act %.0f, wait %.0f", r.timing.totalMs, r.timing.observeMs, r.timing.actionMs, r.timing.waitMs))
            for s in r.steps { trace(String(format: "  step %d %.0f ms %@ (%@)", s.id, s.ms, s.outcome, s.resolvedVia ?? "-")) }
        }
        return r.status == .succeeded
    }

    func goal(_ text: String) async -> Bool {
        let r = await engine.run(GoalRequest(app: app.bundleId ?? app.name, goal: text, delivery: .foreground, restoreFocus: false))
        log?("goal \(text) → \(r.status.rawValue): \(r.summary)")
        return r.status == .succeeded && !r.summary.contains("unverified")
    }

    /// Recipes in order, then the planned goal; `verify` has the last word when given.
    /// With `skipIfDone`, a state that already holds (the first recipe's completion check) is left alone: operating a
    /// control to set the value it already has can leave its popup open, swallowing the next click.
    func achieve(_ name: String, recipes: [String], params: [String: String], goal fallback: String,
                 verify: (() async -> Bool)? = nil, skipIfDone: Bool = false) async throws {
        if skipIfDone, let first = recipes.first, let done = (try? PlanDSL.parse(first))?.doneWhen?.substituting(params),
           await engine.holds(done, app: app) { return }
        for r in recipes {
            let ok = await recipe(r, params)
            // The capability's own check decides: a recipe can do the work and still miss one of its expectations.
            if let verify {
                if await verify() { return }
            } else if ok {
                return
            }
        }
        if await goal(fallback), await verify?() ?? true { return }
        throw CanvasError.capability("\(name) could not be done")
    }

    // MARK: Menu commands (found by meaning in the app's own menu index)

    /// The first menu command whose title matches one of the patterns (multilingual regexes).
    func menuPath(_ patterns: [String]) async throws -> [String] {
        let commands = try await desktop.menuIndex(app)
        for pattern in patterns {
            let re = try NSRegularExpression(pattern: "^(?:\(pattern))$", options: [.caseInsensitive])
            if let cmd = commands.first(where: { c in
                let leaf = (c.path.last ?? "").trimmingCharacters(in: CharacterSet(charactersIn: " .…"))
                return re.firstMatch(in: leaf, range: NSRange(leaf.startIndex..., in: leaf)) != nil
            }) { return cmd.path }
        }
        throw CanvasError.capability("no menu command matches \(patterns.joined(separator: " / "))")
    }

    func menu(_ patterns: [String]) async throws {
        _ = try await desktop.perform(.menu(try await menuPath(patterns)), on: app, preference: .foreground)
    }

    public func zoomTo100() async throws {
        try await menu(["Zoom to 100 ?%", "Zoom 100 ?%", "Actual Pixels", "Tatsächliche Pixel", "Originalgröße", "100 ?%"])
    }

    public func zoomIn() async throws { try await menu(["Zoom In", "Vergrößern", "Einzoomen", "Zoom avant"]) }

    public func fitToView() async throws { try await menu(["Fit to View", "An Ansicht anpassen", "Fit (to )?(Window|Screen)", "Ganze Seite"]) }

    public func resetView() async throws {
        try? await menu(["Anzeige zurücksetzen", "Reset (View|Display)", "Reset Canvas Rotation", "Leinwanddrehung zurücksetzen"])
    }

    /// Clears any selection, which would otherwise confine painting and draw marching ants over the page edges.
    public func deselect() async throws {
        try? await menu(["Auswahl aufheben", "Deselect", "Select None", "Keine auswählen", "Désélectionner", "Anular selección"])
    }

    public func undo() async throws {
        _ = try await desktop.perform(.key(KeyCombo(key: "z", modifiers: [.command])), on: app, preference: .foreground)
    }

    // MARK: Canvas navigation

    /// Pans the view so that the image moves by `delta` screen points: drags with the space bar held, the common
    /// "grab the canvas" convention, in steps that stay inside the viewport.
    public func pan(by delta: Point, viewport: ScreenRect) async throws {
        // Whole points throughout: a fractional chunk (a viewport 653.5 pt high) left ±0.5 pt that rounding flipped forever.
        var remaining = Point(x: delta.x.rounded(), y: delta.y.rounded())
        let inset = viewport.insetBy(40)
        let maxX = (inset.width - 1).rounded(.down), maxY = (inset.height - 1).rounded(.down)
        var drags = 0
        while remaining.x != 0 || remaining.y != 0 {
            drags += 1
            if drags > 24 { throw CanvasError.calibration(String(format: "a pan of %.0f×%.0f pt needs more than 24 drags", delta.x, delta.y)) }
            let dx = max(-maxX, min(maxX, remaining.x))
            let dy = max(-maxY, min(maxY, remaining.y))
            if dx == 0 && dy == 0 { break }
            let start = ScreenPoint(x: dx > 0 ? inset.x : inset.x + inset.width, y: dy > 0 ? inset.y : inset.y + inset.height)
            let startPoint = ScreenPoint(x: dx == 0 ? inset.center.x : start.x, y: dy == 0 ? inset.center.y : start.y)
            let end = ScreenPoint(x: startPoint.x + dx, y: startPoint.y + dy)
            // Ease out and hold still before releasing, so apps with kinetic panning do not keep the view moving.
            let n = max(4, Int(max(abs(dx), abs(dy)) / 6))
            let path = (0...n).map { i -> ScreenPoint in
                let t = Double(i) / Double(n)
                let e = 1 - (1 - t) * (1 - t)
                return ScreenPoint(x: startPoint.x + dx * e, y: startPoint.y + dy * e)
            } + Array(repeating: ScreenPoint(x: startPoint.x + dx, y: startPoint.y + dy), count: 18)
            _ = try await desktop.perform(.hover(startPoint, dwellMs: 80), on: app, preference: .foreground)
            _ = try await desktop.perform(.keyDown(KeyCombo(key: "space")), on: app, preference: .foreground)
            do {
                _ = try await desktop.perform(.drag(path + [end]), on: app, preference: .foreground)
            } catch {
                _ = try? await desktop.perform(.keyUp(KeyCombo(key: "space")), on: app, preference: .foreground)
                throw error
            }
            _ = try await desktop.perform(.keyUp(KeyCombo(key: "space")), on: app, preference: .foreground)
            remaining = Point(x: remaining.x - dx, y: remaining.y - dy)
        }
    }

    // MARK: Brush state

    public func selectBrushTool() async throws {
        try await achieve("selecting the brush tool", recipes: ["""
            template: select the freehand brush tool
            1 press @AXCheckBox"Freihandpinsel.*|Freehand Brush.*|Pinselwerkzeug.*|Brush Tool.*|Paintbrush.*" -> value @AXCheckBox"Freihandpinsel.*|Freehand Brush.*|Pinselwerkzeug.*|Brush Tool.*|Paintbrush.*" "1"
            done: value @AXCheckBox"Freihandpinsel.*|Freehand Brush.*|Pinselwerkzeug.*|Brush Tool.*|Paintbrush.*" "1"
            """], params: [:], goal: "Select the freehand brush tool")
    }

    /// Turns stroke smoothing/stabilizing off, so strokes follow the drag points exactly.
    public func setSmoothingOff() async throws {
        try await achieve("turning brush smoothing off", recipes: ["""
            template: turn brush smoothing off
            1 press @AXComboBox row"Glättung des Pinsels:?|Brush Smoothing:?|Smoothing:?|Lissage.*" -> exists @AXStaticText"Keine|None|Aucun|Ninguno|Nessuno"
            2 click @AXStaticText"Keine|None|Aucun|Ninguno|Nessuno" -> exists @AXComboBox"Keine|None|Aucun|Ninguno|Nessuno"
            done: exists @AXComboBox"Keine|None|Aucun|Ninguno|Nessuno"
            """], params: [:], goal: "Set the brush smoothing to none", skipIfDone: true)
    }

    /// Where the brush-size control is (role and frame), found once through its visible caption.
    private var sizeControl: (role: String, frame: ScreenRect)?
    private var sizeDecimalComma = false

    /// Brush diameter in image pixels. The size control is focused, the value typed and confirmed, and the control's
    /// value read back as a number. No select-all shortcut: painting apps bind it to selecting the whole canvas.
    public func setBrushSize(_ px: Double) async throws {
        if size == px { return }
        let text = px.rounded() == px ? String(Int(px)) : String(format: "%.1f", px)
        if sizeControl == nil {
            let (snap, _) = try await engine.observe(app, withMenu: false)
            let pattern = try NSRegularExpression(pattern: #"^(Größe|Size|Taille|Tamaño|Dimensione)\b"#, options: [.caseInsensitive])
            if let el = snap.elements.first(where: { e in
                guard e.role == "AXIncrementor" || e.role == "AXSlider", let t = e.visibleText ?? e.label else { return false }
                return pattern.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil
            }), let f = el.frame {
                sizeControl = (el.role, f)
                // The caption shows how the field writes decimals ("Größe: 18,00 px").
                sizeDecimalComma = (el.visibleText ?? el.label ?? "").range(of: #"\d,\d"#, options: .regularExpression) != nil
            }
        }
        guard let control = sizeControl else {
            try await achieve("setting the brush size to \(text) px", recipes: [], params: [:], goal: "Set the brush size to \(text) px")
            size = px
            return
        }
        func current() async throws -> (UIElement, Snapshot)? {
            let snap = try await desktop.snapshot(app, options: SnapshotOptions(allWindows: false))
            guard let el = snap.elements.first(where: { $0.role == control.role && $0.frame.map { abs($0.x - control.frame.x) < 2 && abs($0.y - control.frame.y) < 2 } == true })
            else { return nil }
            return (el, snap)
        }
        for _ in 0..<3 {
            guard let (el, snap) = try await current() else { sizeControl = nil; throw CanvasError.capability("the brush size control disappeared") }
            let handle = ElementHandle(snapshotId: snap.id, ref: el.ref)
            guard try await desktop.perform(.focus(handle), on: app, preference: .foreground).honored == true else { continue }
            // Type the decimal separator the field itself shows ("1,00 px" in German): the other one is rejected.
            let typed = sizeDecimalComma || (el.value ?? "").contains(",") ? text.replacingOccurrences(of: ".", with: ",") : text
            _ = try await desktop.perform(.type(typed), on: app, preference: .foreground)
            _ = try await desktop.perform(.key(KeyCombo(key: "return")), on: app, preference: .foreground)
            // The field shows the new size once the app took it.
            let typedAt = DispatchTime.now()
            var shown: String?
            repeat {
                shown = try await current()?.0.value
                if let v = Double((shown ?? "").replacingOccurrences(of: ",", with: ".")), abs(v - px) < 0.05 {
                    size = px
                    return
                }
            } while Double(DispatchTime.now().uptimeNanoseconds - typedAt.uptimeNanoseconds) / 1e6 < 600
            if ProcessInfo.processInfo.environment["RCU_DEBUG_SIZE"] != nil {
                log?("size field: was \(el.value ?? "nil"), typed \(typed), now \(shown ?? "nil")")
            }
        }
        throw CanvasError.capability("the brush size did not become \(text) px")
    }

    /// Forgets visually located controls and the colour state, e.g. when a probe shows the wrong swatch was used.
    public func forgetVisualTargets() {
        engine.resolver.forgetMarks(app: app)
        color = nil
    }

    public func setColor(_ c: SRGB8) async throws {
        if color == c { return }
        let hex = "#" + c.hex.uppercased().replacingOccurrences(of: "#", with: "")
        try await achieve("setting the colour to \(hex)", recipes: ["""
            template: set the brush colour to {hex}
            1 click mark"foreground colour swatch in the toolbar: the upper-left of the two overlapping colour squares" -> window "(.* )?(Farbe|Colou?r|Couleur)( .*)?"
            2 click @AXTextField"Farbname|Hex|HTML|#|Colou?r name|Hex.*"
            3 key cmd+a
            4 type "{hex}"
            5 key tab -> value @AXIncrementor"Rot:?|Red:?|R:?" "{r}" and value @AXIncrementor"Grün:?|Green:?|G:?" "{g}" and value @AXIncrementor"Blau:?|Blue:?|B:?" "{b}"
            6 press @AXButton"OK" -> gone window "(.* )?(Farbe|Colou?r|Couleur)( .*)?"
            done: color mark"foreground colour swatch in the toolbar: the upper-left of the two overlapping colour squares" "{hex}"
            """], params: ["hex": hex, "r": String(c.r), "g": String(c.g), "b": String(c.b)], goal: "Set the brush colour to \(hex)")
        // Cached only now: the swatch shows the colour (the probe dot later confirms the brush paints with it).
        color = c
    }

    // MARK: Documents

    /// Creates a new blank image of the given size through the app's New command and its dialog.
    public func newDocument(width: Int, height: Int) async throws {
        let new = try await menuPath(["Neu", "New", "Nouveau", "Nuevo", "New Image", "Neues Bild"])
        let cmd = new.joined(separator: " › ").replacingOccurrences(of: "\"", with: "\\\"")
        try await achieve("creating a \(width)×\(height) image", recipes: ["""
            template: create a new image of {width} by {height} pixels
            1 menu "\(cmd)" -> exists @AXIncrementor"Breite:?|Width:?|Largeur.*|Ancho.*"
            2 set @AXIncrementor"Breite:?|Width:?|Largeur.*|Ancho.*" "{width}" -> value @AXIncrementor"Breite:?|Width:?|Largeur.*|Ancho.*" "{width}"
            3 set @AXIncrementor"Höhe:?|Height:?|Hauteur.*|Alto.*" "{height}" -> value @AXIncrementor"Höhe:?|Height:?|Hauteur.*|Alto.*" "{height}" and value @AXIncrementor"Breite:?|Width:?|Largeur.*|Ancho.*" "{width}"
            4 click @AXButton"Erstellen|Create|Créer|Crear|OK" -> gone @AXIncrementor"Breite:?|Width:?|Largeur.*|Ancho.*"
            done: gone @AXIncrementor"Breite:?|Width:?|Largeur.*|Ancho.*"
            """], params: ["width": String(width), "height": String(height)], goal: "Create a new image that is \(width) pixels wide and \(height) pixels high",
            verify: { [self] in await showsSize(width, height) })
        color = nil
        size = nil
        layer = nil
    }

    /// Whether the app shows the document size somewhere (status bar, title) as "W x H"; true when it shows none.
    func showsSize(_ width: Int, _ height: Int) async -> Bool {
        // The status bar can still show the previous document for a moment after the new one opens.
        for _ in 0..<15 {
            switch await shownSize(width, height) {
            case true?, nil: return true
            case false?: break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    /// nil when the app shows no "W x H" text at all.
    func shownSize(_ width: Int, _ height: Int) async -> Bool? {
        guard let snap = try? await desktop.snapshot(app, options: SnapshotOptions(allWindows: false)) else { return false }
        let re = try! NSRegularExpression(pattern: #"(\d[\d.,\u202F ]*)\s?[x×]\s?(\d[\d.,\u202F ]*)"#)
        var sawAny = false
        for e in snap.elements {
            for text in [e.label, e.value].compactMap({ $0 }) {
                let ns = text as NSString
                for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                    let w = ns.substring(with: m.range(at: 1)).filter(\.isNumber), h = ns.substring(with: m.range(at: 2)).filter(\.isNumber)
                    guard !w.isEmpty, !h.isEmpty else { continue }
                    sawAny = true
                    if w == String(width), h == String(height) { return true }
                }
            }
        }
        return sawAny ? false : nil
    }

    /// What a saved document must contain to count as this job's document.
    public struct ExpectedDocument: Sendable {
        public var width: Int
        public var height: Int
        public var layers: [String]
        public init(width: Int, height: Int, layers: [String]) {
            self.width = width
            self.height = height
            self.layers = layers
        }
    }

    /// A save counts only when it wrote the file during this operation (an older file proves nothing, also when the save
    /// stopped at an overwrite question) and the file reads back as the intended document. An unchanged-content save
    /// still rewrites the file, so it passes without needing different bytes.
    static func saved(_ path: String, since before: FileStamp?, desktop: DesktopIO, document: ExpectedDocument?) -> Bool {
        guard FileStamp.written(before: before, now: desktop.fileStamp(path)) else { return false }
        guard let document, path.lowercased().hasSuffix(".kra") else { return true }
        guard let kra = try? KraDocument.open(URL(fileURLWithPath: path)) else { return false }
        let names = Set(kra.layers.map(\.name))
        return kra.width == document.width && kra.height == document.height && document.layers.allSatisfy(names.contains)
    }

    static func absolute(_ given: String) -> String {
        // A save panel takes a relative path as a file name (slashes become colons) in whatever folder it shows.
        let expanded = (given as NSString).expandingTildeInPath
        return expanded.hasPrefix("/") ? expanded : FileManager.default.currentDirectoryPath + "/" + expanded
    }

    /// Saves the document again under the path it already has (the app's Save command), verified like `save(to:)`.
    public func saveAgain(_ given: String, document: ExpectedDocument? = nil) async throws {
        let path = Self.absolute(given)
        let before = desktop.fileStamp(path)
        try await menu(["Speichern", "Save", "Sichern", "Enregistrer", "Guardar"])
        for _ in 0..<100 where !Self.saved(path, since: before, desktop: desktop, document: document) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard Self.saved(path, since: before, desktop: desktop, document: document) else {
            throw CanvasError.capability("saving \(path) again did not write a readable document")
        }
    }

    /// Saves the document under a new path through the app's Save As command and the native save panel.
    public func save(to given: String, document: ExpectedDocument? = nil) async throws {
        let path = Self.absolute(given)
        let before = desktop.fileStamp(path)
        let saveAs = try await menuPath(["Speichern unter", "Save As", "Enregistrer sous", "Guardar como", "Sichern unter"])
        // The native save panel's name field carries AppKit's standard identifier, so no loose label can match another field.
        try await achieve("saving \(path)", recipes: ["""
            template: save the document as {path}
            1 menu "\(saveAs.joined(separator: " › ").replacingOccurrences(of: "\"", with: "\\\""))" -> exists @AXTextField#saveAsNameTextField
            2 set @AXTextField#saveAsNameTextField "{path}"
            3 press @AXButton"Save|Sichern|Speichern|Enregistrer"#OKButton -> file "{path}"
            done: file "{path}"
            """], params: ["path": path], goal: "Save the document as \(path)",
            verify: { [desktop] in Self.saved(path, since: before, desktop: desktop, document: document) })
    }

    // MARK: Layers

    /// The layer panel as shown: the largest vertical stack of equally sized, labelled rows in one column (how layer
    /// panels present their entries), top first, and the view that clips them. Panels expose only the rows in view.
    struct LayerStack {
        var rows: [UIElement]
        var view: ScreenRect
        var snapshot: Snapshot
        var names: [String] {
            var seen = Set<String>()
            return rows.compactMap { $0.label ?? $0.value }.filter { seen.insert($0).inserted }
        }
        /// The part of a row the view shows.
        func visible(_ e: UIElement) -> ScreenRect? { e.frame?.intersection(view) }
        func fullyVisible(_ e: UIElement) -> Bool { (visible(e)?.height ?? 0) >= e.frame!.height - 1 }
    }

    func layerStack() async throws -> LayerStack? {
        let snap = try await desktop.snapshot(app, options: SnapshotOptions(allWindows: false))
        let rows = snap.elements.filter { e in
            guard let f = e.frame, ["AXGroup", "AXRow", "AXCell"].contains(e.role), e.isInteractive, let l = e.label ?? e.value,
                  !l.isEmpty, f.x >= 0, f.y >= 0, f.width >= 100, f.height >= 16, f.height <= 48 else { return false }
            return true
        }
        let columns = Dictionary(grouping: rows) { e in "\(Int(e.frame!.x / 2))|\(Int(e.frame!.width / 2))|\(Int(e.frame!.height))" }
        // Other panels can list the same layers (an animation timeline, which may show more rows): a list under a heading
        // that names layers wins and one under a timeline's heading loses before length counts.
        func headings(_ pattern: String) -> [ScreenRect] {
            snap.elements.filter { $0.role == "AXStaticText" && $0.frame != nil
                && ($0.value ?? $0.title ?? "").range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }.map { $0.frame! }
        }
        let layerHeadings = headings(#"^(Layers?|Ebenen?|Calques?|Capas?|Livelli|Lagen|Слои|レイヤー|图层)$"#)
        let otherHeadings = headings(#"(Timeline|Zeitleiste|Chronologie|Línea de tiempo|Animation)"#)
        func under(_ run: [UIElement], _ heads: [ScreenRect]) -> Bool {
            guard let top = run.first?.frame else { return false }
            return heads.contains { f in f.y < top.y && top.y - f.y < 260 && f.x < top.x + top.width && f.x + f.width > top.x - 60 }
        }
        func rank(_ run: [UIElement]) -> Int { (under(run, layerHeadings) ? 1 : 0) - (under(run, otherHeadings) ? 1 : 0) }
        var best: [UIElement] = []
        func consider(_ run: [UIElement]) {
            guard run.count >= 2 else { return }
            if best.isEmpty || (rank(run), run.count) > (rank(best), best.count) { best = run }
        }
        for (_, column) in columns.sorted(by: { $0.key < $1.key }) {
            let sorted = column.sorted { $0.frame!.y < $1.frame!.y }
            var run: [UIElement] = []
            for e in sorted {
                if let last = run.last, abs(e.frame!.y - last.frame!.y - last.frame!.height) > 3 {
                    consider(run)
                    run = []
                }
                run.append(e)
            }
            consider(run)
        }
        guard best.count >= 2 else { return nil }
        // The clipping view is the rows' common container; a row hanging past its edge is only partly visible.
        let frames = best.compactMap(\.frame)
        let span = ScreenRect(x: frames.map(\.x).min()!, y: frames.map(\.y).min()!,
                              width: frames.map { $0.x + $0.width }.max()! - frames.map(\.x).min()!,
                              height: frames.map { $0.y + $0.height }.max()! - frames.map(\.y).min()!)
        let view = best.first?.parentRef.flatMap { snap.element($0)?.frame } ?? span
        return LayerStack(rows: best, view: view, snapshot: snap)
    }

    /// Names of the layers in view, top first.
    public func layerNames() async throws -> [String] { try await layerStack()?.names ?? [] }

    /// Every layer, top first, scrolling the panel through its whole length when it does not show them all.
    public func allLayerNames() async throws -> [String] {
        layerOrder = try await scanLayerNames()
        return layerOrder
    }

    func scanLayerNames() async throws -> [String] {
        guard var stack = try await layerStack() else { return [] }
        var names = stack.names
        for direction in [-1.0, 1.0] {
            var unchanged = 0
            while unchanged < 2 {
                let before = stack.names
                try await scrollLayers(stack, by: direction * stack.view.height * 0.6)
                guard let now = try await layerStack() else { break }
                stack = now
                if now.names == before { unchanged += 1; continue }
                unchanged = 0
                names = Self.merge(names, now.names)
            }
        }
        return names
    }

    /// Joins the names seen so far with a newly scrolled window of the same top-first list.
    static func merge(_ a: [String], _ b: [String]) -> [String] {
        for k in Swift.stride(from: min(a.count, b.count), through: 1, by: -1) {
            if Array(a.suffix(k)) == Array(b.prefix(k)) { return a + b.dropFirst(k) }
            if Array(b.suffix(k)) == Array(a.prefix(k)) { return b + a.dropFirst(k) }
        }
        return a + b.filter { !a.contains($0) }
    }

    func scrollLayers(_ stack: LayerStack, by dy: Double) async throws {
        let c = ScreenPoint(x: stack.view.x + stack.view.width / 2, y: stack.view.y + stack.view.height / 2)
        _ = try await desktop.perform(.scroll(c, dx: 0, dy: dy), on: app, preference: .foreground)
        // The rows move once the panel scrolled (an end of the list does not move: the wait is bounded).
        let before = stack.rows.compactMap(\.frame).map(\.y)
        let start = DispatchTime.now()
        while Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 < 400 {
            if let now = try await layerStack(), now.rows.compactMap(\.frame).map(\.y) != before || now.names != stack.names { return }
        }
    }

    /// Hides a layer with its visibility toggle: the leftmost small control in the layer's row (the eye in layer panels).
    public func hideLayer(_ name: String) async throws {
        let row = try await layerRow(name)
        let rf = row.frame!
        let snap = try await desktop.snapshot(app, options: SnapshotOptions(allWindows: false))
        let toggles = snap.elements.filter { e in
            guard let f = e.frame, e.isInteractive, f.width < 40, f.height <= rf.height + 4, abs(f.center.y - rf.center.y) < rf.height / 2,
                  f.x < rf.x, f.x > rf.x - 120 else { return false }
            return true
        }.sorted { $0.frame!.x < $1.frame!.x }
        guard let eye = toggles.first else { throw CanvasError.capability("no visibility toggle next to layer \(name)") }
        _ = try await desktop.perform(.click(eye.frame!.center), on: app, preference: .foreground)
    }

    /// Adds a layer above the current one and names it; the new layer is found by comparing the list before and after.
    public func addLayer(named name: String) async throws {
        let before = Set(try await layerNames())
        try await menu(["Malebene hinzufügen", "(Add|New) Paint Layer", "Neue Ebene", "New Layer", "Nouveau calque", "Add Layer"])
        var added: String?
        for _ in 0..<20 {
            added = try await layerNames().first { !before.contains($0) }
            if added != nil { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard let added else { throw CanvasError.capability("adding a layer did not show a new layer") }
        layerOrder = []
        try await renameLayer(added, to: name)
        layer = name
    }

    /// The name area of a layer's row, scrolled fully into view: the stack's element with that label (rows also carry
    /// small toggles with the same label, such as the visibility eye, which must never be clicked by accident).
    func layerRow(_ name: String) async throws -> UIElement { try await layerRowInSnapshot(name).0 }

    /// The layer's row and the snapshot it was found in (needed to confirm the row's selection by its highlight).
    func layerRowInSnapshot(_ name: String) async throws -> (UIElement, Snapshot) {
        guard var stack = try await layerStack() else { throw CanvasError.capability("no layer panel found") }
        var tried: Set<Double> = []
        var direction = 1.0
        var guided = false
        for _ in 0..<40 {
            if let row = stack.rows.first(where: { ($0.label ?? $0.value) == name }) {
                if stack.fullyVisible(row) { return (row, stack.snapshot) }
                let f = row.frame!
                let dy = f.y < stack.view.y ? f.y - stack.view.y - 2 : f.y + f.height - (stack.view.y + stack.view.height) + 2
                try await scrollLayers(stack, by: dy)
            } else if let target = layerOrder.firstIndex(of: name), let top = stack.names.first.flatMap(layerOrder.firstIndex(of:)),
                      let rowHeight = stack.rows.first?.frame?.height, !guided {
                // The whole order is known: one scroll by the rows between the view and the target.
                let bottom = top + stack.names.count - 1
                try await scrollLayers(stack, by: target < top ? Double(target - top) * rowHeight - 4 : Double(target - bottom) * rowHeight + 4)
                guided = true
            } else {
                let before = stack.names
                try await scrollLayers(stack, by: direction * stack.view.height * 0.6)
                if let now = try await layerStack(), now.names == before {
                    tried.insert(direction)
                    if tried.count == 2 { break }
                    direction = -direction
                }
            }
            guard let now = try await layerStack() else { break }
            stack = now
        }
        layerOrder = []
        throw CanvasError.capability("layer \(name) not found")
    }

    public func renameLayer(_ old: String, to new: String) async throws {
        func done() async throws -> Bool {
            let names = try await layerNames()
            return names.contains(new) && (old == new || !names.contains(old))
        }
        /// The in-place editor while it holds keyboard focus and shows `text`.
        func editor(showing text: String) async throws -> (Snapshot, UIElement)? {
            let snap = try await desktop.snapshot(app, options: SnapshotOptions(allWindows: false, maxElements: 0))
            let full = snap.focusedRef == nil ? try await desktop.snapshot(app, options: SnapshotOptions(allWindows: false)) : snap
            guard let fr = full.focusedRef, let e = full.element(fr), e.role == "AXTextField", (e.value ?? "") == text else { return nil }
            return (full, e)
        }
        for _ in 0..<3 {
            let f = try await layerRow(old).frame!
            // Double-click the name text (the row's middle; its left end shows a thumbnail) to edit it in place.
            _ = try await desktop.perform(.click(f.center, count: 2), on: app, preference: .foreground)
            // Right after a zoom the app can be busy redrawing a large canvas for a second or more before the editor shows.
            var found: (Snapshot, UIElement)?
            let asked = DispatchTime.now()
            repeat {
                if let e = try await editor(showing: old) { found = e; break }
                try await Task.sleep(nanoseconds: 25_000_000)
            } while Double(DispatchTime.now().uptimeNanoseconds - asked.uptimeNanoseconds) / 1e6 < 3000
            log?("rename \(old) → \(new): editor \(found != nil ? "open" : "did not open")")
            guard let (snap, field) = found else { continue }
            // The name goes in through accessibility, never as keystrokes: if the editor closes on its own, letters
            // would reach the canvas as tool shortcuts and Cmd+A would select the whole image.
            let handle = ElementHandle(snapshotId: snap.id, ref: field.ref)
            let set = try await desktop.perform(.setValue(handle, new), on: app, preference: .backgroundFirst)
            if set.honored != true {
                guard try await editor(showing: old) != nil else { continue }
                _ = try await desktop.perform(.selectText(nil, old), on: app, preference: .backgroundFirst)
                guard try await editor(showing: old) != nil else { continue }
                _ = try await desktop.perform(.type(new), on: app, preference: .foreground)
            }
            // Commit only while the editor still has focus and shows the new name.
            guard try await editor(showing: new) != nil else { continue }
            _ = try await desktop.perform(.key(KeyCombo(key: "return")), on: app, preference: .foreground)
            for _ in 0..<30 {
                if try await done() { layer = new; return }
                try await Task.sleep(nanoseconds: 30_000_000)
            }
        }
        throw CanvasError.capability("could not rename layer \(old) to \(new)")
    }

    /// Selects a layer and caches it only when its row's highlight confirms the selection (layer panels report no
    /// selection through accessibility, and a click that missed would send the next strokes to the previous layer).
    public func selectLayer(_ name: String) async throws {
        if layer == name { return }
        layer = nil
        let (row, snap) = try await layerRowInSnapshot(name)
        let f = row.frame!
        _ = try await desktop.perform(.click(f.center), on: app, preference: .foreground)
        let check = try await VerifiedOps.confirmRowSelected(row, in: snap, app: app, desktop: desktop) { [desktop, app] in
            _ = try await desktop.perform(.click(f.center), on: app, preference: .foreground)
        }
        switch check {
        case .confirmed: layer = name
        case .notSelected: throw CanvasError.capability("layer \(name) did not become the selected layer")
        case .unreadable:
            // The list shows no readable highlight: the selection stays unproven, so it is not cached.
            unconfirmedLayer = name
        }
    }

    /// A layer selected by a click whose effect could not be read back (no readable highlight).
    public private(set) var unconfirmedLayer: String?

    /// Whether `name` is the selected layer, as far as was verified (or clicked where nothing can be verified).
    public func isSelected(_ name: String) -> Bool { layer == name || unconfirmedLayer == name }

    /// Forget cached state after anything that may have changed it outside this object (an interruption, a user action).
    public func invalidate() {
        color = nil
        size = nil
        layer = nil
        unconfirmedLayer = nil
    }
}
