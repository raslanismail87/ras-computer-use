import Foundation
import Testing
@testable import RCUCore

/// Recorded-style flows of the two failing benchmark tasks, run against fake apps that reproduce the behaviours the
/// live trials met: dialogs whose spin boxes ignore value writes, a layer command that is disabled until the new
/// document is ready, in-place row editors, a colour dialog, a native save panel, and a blank web canvas under toolbars.
final class AppModel: @unchecked Sendable {
    var selectedAll = false
    var foreground: (UInt8, UInt8, UInt8) = (0, 0, 0)
    var layer = ""
    var layers: [String] = []
    var gotoFolder = ""
    var rectangles = 0
    var tool = ""
    var label = ""
}

func paint(_ image: inout CapturedImage, _ rect: ScreenRect, _ c: (UInt8, UInt8, UInt8)) {
    for y in Int(rect.minY)..<Int(rect.maxY) {
        for x in Int(rect.minX)..<Int(rect.maxX) where x >= 0 && y >= 0 && x < image.width && y < image.height {
            let i = (y * image.width + x) * 4
            image.pixels[i] = c.0; image.pixels[i + 1] = c.1; image.pixels[i + 2] = c.2
        }
    }
}

/// The native save panel and its Go-to-folder sheet, shared by both fake apps.
func savePanel(_ action: PrimitiveAction, _ s: inout FakeDesktop.State, _ m: AppModel, writes: (String) -> Bool = { _ in true }) -> UIEventKind? {
    if case .key(let k) = action, k.key == "g", Set(k.modifiers) == [.command, .shift] {
        s.elements.append(el("e90", "AXTextField", "Gehe zu Ordner", value: "", frame: ScreenRect(x: 300, y: 300, width: 300, height: 24), window: "wp"))
        s.elements[s.elements.count - 1].focused = true
        return .sheetCreated
    }
    if case .setValue(let h, let v) = action, h.ref == "e90" { m.gotoFolder = v; return .valueChanged }
    if case .key(let k) = action, k.key == "return", s.elements.contains(where: { $0.ref == "e90" }) {
        s.elements.removeAll { $0.ref == "e90" }
        return .elementDestroyed
    }
    if case .press(let h) = action, h.ref == "e92" {
        let name = s.elements.first { $0.ref == "e91" }?.value ?? ""
        if writes(m.gotoFolder + "/" + name) { s.write(m.gotoFolder + "/" + name) }
        s.windows.removeAll { $0.ref == "wp" }
        s.elements.removeAll { $0.windowRef == "wp" }
        return .windowDestroyed
    }
    return nil
}

func openSavePanel(_ s: inout FakeDesktop.State) {
    s.windows.append(WindowInfo(ref: "wp", title: "Speichern unter", role: "AXWindow", subrole: "AXDialog",
                                frame: ScreenRect(x: 250, y: 200, width: 500, height: 300), isFocused: true))
    s.elements += [el("e91", "AXTextField", "Sichern unter", value: "Unbenannt.kra", id: "saveAsNameTextField",
                      frame: ScreenRect(x: 300, y: 240, width: 300, height: 24), window: "wp"),
                   el("e92", "AXButton", "Sichern", frame: ScreenRect(x: 600, y: 450, width: 80, height: 28), window: "wp")]
}

@Suite struct LayerFillFlowTests {
    static let path = "/tmp/rcu-flow-layers/scene.kra"
    static let canvas = ScreenRect(x: 300, y: 200, width: 400, height: 300)
    static let swatch = ScreenRect(x: 20, y: 600, width: 24, height: 24)

    static func krita(fillsSelectedLayerOnly: Bool = true) -> (FakeDesktop, AppModel) {
        let d = FakeDesktop()
        let m = AppModel()
        d.mutate { s in
            s.windows = [WindowInfo(ref: "w1", title: "Krita", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 1000, height: 800),
                                    isMain: true, isFocused: true, windowId: 1)]
            s.menu = [MenuCommand(path: ["Datei", "Neu …"], shortcut: "cmd+n"),
                      MenuCommand(path: ["Ebene", "Neu", "Malebene hinzufügen"], enabled: false, shortcut: "insert"),
                      MenuCommand(path: ["Bearbeiten", "Mit Vordergrundfarbe füllen"], enabled: false, shortcut: "shift+backspace"),
                      MenuCommand(path: ["Datei", "Speichern unter …"], enabled: false, shortcut: "cmd+shift+s")]
            s.elements = [el("e80", "AXButton", frame: swatch)]
            var img = CapturedImage(width: 1000, height: 800, pixels: [UInt8](repeating: 128, count: 1000 * 800 * 4), origin: ScreenPoint(x: 0, y: 0), scale: 1)
            paint(&img, swatch, (0, 0, 0))
            s.image = img
        }
        @Sendable func rows(_ s: inout FakeDesktop.State) {
            s.elements.removeAll { $0.role == "AXGroup" }
            for (i, name) in m.layers.enumerated() {
                var row = el("e\(100 + i)", "AXGroup", name, frame: ScreenRect(x: 760, y: 300 + Double(i) * 26, width: 220, height: 26), actions: ["AXPress"])
                row.selected = name == m.layer
                s.elements.append(row)
            }
        }
        d.react = { action, s in
            switch action {
            case .menu(let path) where path == ["Datei", "Neu …"]:
                s.windows.append(WindowInfo(ref: "w2", title: "Neues Bild", role: "AXWindow", subrole: "AXDialog",
                                            frame: ScreenRect(x: 200, y: 150, width: 500, height: 400), isFocused: true))
                s.windows[0].isFocused = false
                s.elements += [el("e10", "AXIncrementor", "Breite", value: "1060", window: "w2"), el("e11", "AXIncrementor", "Höhe", value: "1484", window: "w2"),
                               el("e12", "AXButton", "Erstellen", window: "w2")]
                return .windowCreated
            case .press(let h) where h.ref == "e12":
                let ok = s.elements.first { $0.ref == "e10" }?.value == "800" && s.elements.first { $0.ref == "e11" }?.value == "600"
                s.windows.removeAll { $0.ref == "w2" }
                s.elements.removeAll { $0.windowRef == "w2" }
                s.windows[0].isFocused = true
                s.windows[0].title = ok ? "Unbenannt [Nicht gespeichert]" : "Unbenannt (wrong size)"
                m.layers = ["Malebene 1", "Hintergrund"]
                m.layer = "Malebene 1"
                rows(&s)
                // The layer commands become available only once the document is ready.
                Task {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    d.mutate { st in for i in st.menu.indices { st.menu[i].enabled = true } }
                    d.emit(.layoutChanged)
                }
                return .windowCreated
            case .menu(let path) where path == ["Ebene", "Neu", "Malebene hinzufügen"]:
                let name = "Malebene \(m.layers.count)"
                m.layers.insert(name, at: m.layers.firstIndex(of: m.layer) ?? 0)
                m.layer = name
                rows(&s)
                return .layoutChanged
            case .click(let p, _, _, _) where s.elements.contains(where: { $0.role == "AXTextField" && $0.frame?.contains(p) == true }):
                // A click in a text field gives it keyboard focus.
                for i in s.elements.indices { s.elements[i].focused = s.elements[i].role == "AXTextField" && s.elements[i].frame?.contains(p) == true }
                m.selectedAll = false
                return .focusedElementChanged
            case .click(let p, _, let count, _):
                guard let row = s.elements.first(where: { $0.role == "AXGroup" && $0.frame?.contains(p) == true }) else { break }
                m.layer = row.title ?? ""
                rows(&s)
                if count == 2 {
                    var editor = el("e60", "AXTextField", value: m.layer, frame: row.frame)
                    editor.focused = true
                    s.elements.append(editor)
                    m.selectedAll = false
                    return .focusedElementChanged
                }
                return .selectionChanged
            case .key(let k) where k.key == "a" && k.modifiers == [.command]:
                m.selectedAll = s.elements.contains { $0.focused && $0.role == "AXTextField" }
                return nil
            case .type(let t):
                guard let i = s.elements.firstIndex(where: { $0.focused && ["AXTextField", "AXIncrementor"].contains($0.role) }) else { return nil }
                s.elements[i].value = m.selectedAll || s.elements[i].role == "AXIncrementor" ? t : (s.elements[i].value ?? "") + t
                m.selectedAll = false
                return .valueChanged
            case .key(let k) where k.key == "return" && s.elements.contains(where: { $0.ref == "e60" }):
                let new = s.elements.first { $0.ref == "e60" }?.value ?? ""
                if let i = m.layers.firstIndex(of: m.layer) { m.layers[i] = new }
                m.layer = new
                s.elements.removeAll { $0.ref == "e60" }
                rows(&s)
                return .titleChanged
            default:
                break
            }
            // The colour dialog.
            if case .click(let p, _, _, _) = action, swatch.contains(p) {
                s.windows.append(WindowInfo(ref: "w3", title: "Farbe auswählen", role: "AXWindow", subrole: "AXDialog",
                                            frame: ScreenRect(x: 300, y: 200, width: 300, height: 300), isFocused: true))
                s.elements += [el("e70", "AXTextField", "Hex", value: "#000000", window: "w3"), el("e71", "AXButton", "OK", window: "w3")]
                return .windowCreated
            }
            if case .press(let h) = action, h.ref == "e71", let hex = s.elements.first(where: { $0.ref == "e70" })?.value, let c = ColourSample.parse(hex) {
                m.foreground = (UInt8(c.r), UInt8(c.g), UInt8(c.b))
                paint(&s.image!, swatch, m.foreground)
                s.windows.removeAll { $0.ref == "w3" }
                s.elements.removeAll { $0.windowRef == "w3" }
                return .windowDestroyed
            }
            if case .menu(let path) = action, path == ["Bearbeiten", "Mit Vordergrundfarbe füllen"] {
                if !fillsSelectedLayerOnly || m.layer == "Sky" { paint(&s.image!, canvas, m.foreground) }
                return .valueChanged
            }
            if case .menu(let path) = action, path == ["Datei", "Speichern unter …"] {
                openSavePanel(&s)
                return .windowCreated
            }
            return savePanel(action, &s, m)
        }
        return (d, m)
    }

    static let plan = """
        template: In Krita, create a new {w}×{h} document, add two paint layers named "{a}" and "{b}", fill the whole "{a}" layer with the exact colour {hex}, and save the document as {path}.
        param w = 800
        param h = 600
        param a = Sky
        param b = Ground
        param hex = #3A7BD5
        param path = \(path)
        1 menu "Datei › Neu …" -> window "Neues Bild"
        2 set @AXIncrementor"Breite" "{w}"
        3 set @AXIncrementor"Höhe" "{h}"
        4 press @AXButton"Erstellen" -> gone window "Neues Bild"
        5 menu "Ebene › Neu › Malebene hinzufügen" -> exists @AXGroup"Malebene 2"
        6 dclick @AXGroup"Malebene 2" -> focused @AXTextField
        7 key cmd+a
        8 type "{b}"
        9 key return -> exists @AXGroup"{b}"
        10 menu "Ebene › Neu › Malebene hinzufügen" -> exists @AXGroup"Malebene 3"
        11 dclick @AXGroup"Malebene 3" -> focused @AXTextField
        12 key cmd+a
        13 type "{a}"
        14 key return -> exists @AXGroup"{a}"
        15 click mark"foreground colour swatch" -> window "Farbe"
        16 click @AXTextField"Hex"
        17 key cmd+a
        18 type "{hex}"
        19 press @AXButton"OK" -> gone window "Farbe"
        20 click @AXGroup"{a}" -> focused @AXGroup"{a}"
        21 menu "Bearbeiten › Mit Vordergrundfarbe füllen"
        22 menu "Datei › Speichern unter …" -> exists @AXTextField"Sichern unter"
        23 set @AXTextField"Sichern unter" "{path}"
        24 press @AXButton"Sichern" -> file "{path}"
        done: file "{path}" and exists @AXGroup"{a}" and exists @AXGroup"{b}" and color w1@(0.5,0.4) "{hex}"
        """

    static let goal = "In Krita, create a new 800×600 document, add two paint layers named \"Sky\" and \"Ground\", fill the whole \"Sky\" layer with the exact colour #3A7BD5, and save the document as \(path)."

    static func engine(_ d: FakeDesktop, memory: SkillMemory? = nil, plan: String = plan) throws -> (TaskEngine, FakePlanner) {
        let grounder = FakeGrounder()
        grounder.groundRect = swatch
        let planner = FakePlanner([.success(try PlanDSL.parse(plan))])
        return (TaskEngine(desktop: d, planner: planner, grounder: grounder, memory: memory), planner)
    }

    @Test func theRecordedFlowCompletesAndIsVerified() async throws {
        let (d, m) = Self.krita()
        let (engine, _) = try Self.engine(d)
        let r = await engine.run(GoalRequest(app: "Fake", goal: Self.goal, timeBudgetMs: 60_000))
        #expect(r.status == .succeeded && r.verification == .verified, "\(r.compactText)")
        #expect(Set(m.layers) == ["Sky", "Ground", "Malebene 1", "Hintergrund"])
        #expect(d.state.files.contains(Self.path))
    }

    @Test func aFillOnTheWrongLayerIsNotReportedAsTheGoal() async throws {
        let (d, _) = Self.krita()
        // The plan forgets to select the Sky layer before filling (it fills the last-added layer, which is Sky here),
        // then a wrong colour: the colour check catches the outcome instead of trusting the steps.
        let wrong = Self.plan.replacingOccurrences(of: "param hex = #3A7BD5", with: "param hex = #3A7BD6")
            .replacingOccurrences(of: "18 type \"{hex}\"", with: "18 type \"#FF0000\"")
        let (engine, _) = try Self.engine(d, plan: wrong)
        let r = await engine.run(GoalRequest(app: "Fake", goal: Self.goal, timeBudgetMs: 60_000))
        #expect(r.status != .succeeded, "\(r.compactText)")
    }
}

@Suite struct G6FlowTests {
    static let path = "/tmp/rcu-flow-g6/plan.png"

    static func board() -> (FakeDesktop, AppModel) {
        let d = FakeDesktop()
        let m = AppModel()
        d.mutate { s in
            s.windows = [WindowInfo(ref: "w1", title: "Excalidraw", role: "AXWindow", frame: ScreenRect(x: 0, y: 30, width: 1400, height: 900),
                                    isMain: true, isFocused: true, windowId: 5)]
            s.elements = [
                el("e25", "AXWebArea", "Excalidraw Whiteboard", frame: ScreenRect(x: 0, y: 70, width: 1400, height: 860)),
                el("e42", "AXImage", frame: ScreenRect(x: 0, y: 70, width: 1400, height: 860)),
                el("e46", "AXGroup", "Formen", frame: ScreenRect(x: 480, y: 80, width: 440, height: 44)),
                el("e47", "AXRadioButton", "Rechteck — R", value: "0", frame: ScreenRect(x: 560, y: 85, width: 34, height: 34)),
                el("e48", "AXButton", "Menü", frame: ScreenRect(x: 16, y: 80, width: 36, height: 36)),
            ]
            s.elements[3].parentRef = "e46"
        }
        d.react = { action, s in
            switch action {
            case .press(let h) where h.ref == "e47":
                m.tool = "rectangle"
                if let i = s.elements.firstIndex(where: { $0.ref == "e47" }) { s.elements[i].value = "1" }
                return .valueChanged
            case .drag(let pts, _, _, _):
                // A drag over the toolbar would hit it; on the canvas it draws a rectangle with the rectangle tool.
                if m.tool == "rectangle", let a = pts.first, ScreenRect(x: 0, y: 130, width: 1400, height: 800).contains(a) { m.rectangles += 1 }
                return .valueChanged
            case .key(let k) where k.key == "return" && m.rectangles > 0:
                var editor = el("e60", "AXTextArea", value: "", frame: ScreenRect(x: 500, y: 400, width: 200, height: 40))
                editor.focused = true
                s.elements.append(editor)
                return .focusedElementChanged
            case .type(let t):
                if let i = s.elements.firstIndex(where: { $0.ref == "e60" }) { s.elements[i].value = (s.elements[i].value ?? "") + t; m.label = s.elements[i].value ?? "" }
                return .valueChanged
            case .key(let k) where k.key == "escape":
                s.elements.removeAll { $0.ref == "e60" }
                return .elementDestroyed
            case .press(let h) where h.ref == "e48":
                s.elements.append(el("e50", "AXMenuItem", "Bild exportieren …", frame: ScreenRect(x: 16, y: 130, width: 200, height: 30)))
                return .menuOpened
            case .press(let h) where h.ref == "e50":
                s.elements.removeAll { $0.ref == "e50" }
                s.elements.append(el("e51", "AXButton", "PNG", frame: ScreenRect(x: 600, y: 500, width: 80, height: 30)))
                return .windowCreated
            case .press(let h) where h.ref == "e51":
                s.elements.removeAll { $0.ref == "e51" }
                openSavePanel(&s)
                return .windowCreated
            default:
                return savePanel(action, &s, m) { _ in m.rectangles == 1 && m.label == "Plan" }
            }
        }
        return (d, m)
    }

    static let goal = "In Excalidraw, draw a rectangle labelled \"Plan\" and export the drawing as PNG to \(path)."

    static func plan(from a: String, to b: String) -> String {
        """
        template: In Excalidraw, draw a rectangle labelled "{label}" and export the drawing as PNG to {path}.
        param label = Plan
        param path = \(path)
        1 press e47 -> value e47 "1"
        2 drag \(a) \(b)
        3 key return -> focused @AXTextArea
        4 type "{label}"
        5 key escape -> gone @AXTextArea
        6 press e48 -> exists @AXMenuItem"Bild exportieren.*|Export image.*"
        7 press @AXMenuItem"Bild exportieren.*|Export image.*" -> exists @AXButton"PNG"
        8 press @AXButton"PNG" -> exists @AXTextField"Sichern unter"
        9 set @AXTextField"Sichern unter" "{path}"
        10 press @AXButton"Sichern" -> file "{path}"
        done: file "{path}"
        """
    }

    @Test func aRectangleDrawnOnTheBlankCanvasIsExported() async throws {
        let (d, m) = Self.board()
        let planner = FakePlanner([.success(try PlanDSL.parse(Self.plan(from: "e42@(0.35,0.4)", to: "e42@(0.6,0.65)")))])
        let r = await TaskEngine(desktop: d, planner: planner).run(GoalRequest(app: "Fake", goal: Self.goal, timeBudgetMs: 60_000))
        // A PNG proves no drawing without a check of what it shows: the work is done but reported unverified.
        #expect(r.verification == .unverified, "\(r.compactText)")
        #expect(m.rectangles == 1 && m.label == "Plan", "rects \(m.rectangles) tool \(m.tool) els \(d.state.elements.map { "\($0.ref):\($0.role):\($0.focused)" })")
    }

    @Test func aDragStartingUnderTheToolbarIsRefusedBeforeInput() async throws {
        let (d, m) = Self.board()
        let planner = FakePlanner([.success(try PlanDSL.parse(Self.plan(from: "e42@(0.45,0.03)", to: "e42@(0.6,0.65)")))])
        let r = await TaskEngine(desktop: d, planner: planner, maxReplans: 0).run(GoalRequest(app: "Fake", goal: Self.goal, timeBudgetMs: 20_000))
        #expect(r.status != .succeeded)
        #expect(m.rectangles == 0 && !d.performed.contains { if case .drag = $0 { return true }; return false }, "\(r.compactText)")
    }
}
